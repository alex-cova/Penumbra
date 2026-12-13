import Foundation
import Metal
import simd

/// One coverage or color glyph quad in content coordinates.
struct GlyphInstance {
    /// Content-space top-left of the padded quad, in points.
    var origin: SIMD2<Float>
    var size: SIMD2<Float>
    var uvOrigin: SIMD2<Float>
    var uvSize: SIMD2<Float>
    /// Premultiplied sRGB. Alpha includes focus dimming.
    var color: SIMD4<Float>
    var atlasPage: UInt32
}

extension GlyphInstance: Equatable, Sendable {}

typealias InstanceBufferAllocator = (MTLDevice, Int) -> MTLBuffer?

func makeSharedInstanceBuffer(device: MTLDevice, length: Int) -> MTLBuffer? {
    device.makeBuffer(length: length, options: .storageModeShared)
}

/// Shared-storage instance buffer. Grows 16k → 128k by doubling; `compact()` returns to 16k.
/// `count` is the number of instances copied to GPU memory. Overflow past 128k uses extra buffers
/// so glyphs are not dropped. Draw `metalBuffer` with `instanceCount: primaryCount`, not `count`.
@MainActor
final class GlyphInstanceBuffer {
    nonisolated static let minimumCapacity = 16_384
    nonisolated static let maximumCapacity = 131_072

    private let allocate: InstanceBufferAllocator
    private let device: MTLDevice
    private(set) var metalBuffer: MTLBuffer
    private(set) var overflowBuffers: [MTLBuffer] = []
    private(set) var capacity: Int
    /// Instances copied into `metalBuffer` + `overflowBuffers`.
    private(set) var count = 0
    /// Instances in `metalBuffer`. Use this as `instanceCount` when drawing the primary buffer.
    private(set) var primaryCount = 0
    /// Last `write` payload. Not truncated when `count` exceeds `maximumCapacity`.
    private(set) var instances: [GlyphInstance] = []

    init?(device: MTLDevice, allocate: @escaping InstanceBufferAllocator = makeSharedInstanceBuffer) {
        self.allocate = allocate
        self.device = device
        self.capacity = Self.minimumCapacity
        let length = Self.minimumCapacity * MemoryLayout<GlyphInstance>.stride
        guard let buffer = allocate(device, length) else {
            return nil
        }
        self.metalBuffer = buffer
    }

    /// Allocate everything before replacing the slot payload. A failed write
    /// leaves the prior counts and contents intact for a later retry.
    @discardableResult
    func write(_ instances: [GlyphInstance]) -> Bool {
        let stride = MemoryLayout<GlyphInstance>.stride
        let needed = Self.capacity(forCount: min(instances.count, Self.maximumCapacity))
        let newCapacity = max(needed, capacity)
        let primary = min(instances.count, newCapacity)
        var extras: [MTLBuffer] = []
        if instances.count > primary {
            guard let extra = allocate(device, (instances.count - primary) * stride) else { return false }
            extras.append(extra)
        }
        if newCapacity > capacity {
            guard let replacement = allocate(device, newCapacity * stride) else { return false }
            metalBuffer = replacement
            capacity = newCapacity
        }
        copy(instances, start: 0, count: primary, to: metalBuffer)
        if let extra = extras.first {
            copy(instances, start: primary, count: instances.count - primary, to: extra)
        }
        self.instances = instances
        overflowBuffers = extras
        primaryCount = primary
        count = instances.count
        return true
    }

    func compact() {
        instances = []
        count = 0
        primaryCount = 0
        overflowBuffers = []
        guard capacity != Self.minimumCapacity else {
            return
        }
        let length = Self.minimumCapacity * MemoryLayout<GlyphInstance>.stride
        guard let buffer = allocate(device, length) else {
            return
        }
        metalBuffer = buffer
        capacity = Self.minimumCapacity
    }

    nonisolated static func capacity(forCount count: Int) -> Int {
        var capacity = minimumCapacity
        while capacity < count && capacity < maximumCapacity {
            let doubled = capacity * 2
            if doubled <= capacity {
                break
            }
            capacity = doubled
        }
        return min(capacity, maximumCapacity)
    }

    private func copy(_ instances: [GlyphInstance], start: Int, count: Int, to buffer: MTLBuffer) {
        guard count > 0 else {
            return
        }
        let stride = MemoryLayout<GlyphInstance>.stride
        instances.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else {
                return
            }
            buffer.contents().copyMemory(
                from: base.advanced(by: start * stride),
                byteCount: count * stride
            )
        }
    }
}
