@preconcurrency import AppKit
import CoreText
import Foundation
import Metal
import simd

/// `LinePaintBackend` that paints visible line fragments with a `CAMetalLayer`.
///
/// `LayoutManager` drives it with `upsertFragment` per visible fragment,
/// `removeFragments` for the ones that scrolled out, `setViewport` once per layout pass.
///
/// Per fragment it keeps:
/// - text glyph instances from `GlyphRunExtractor` (re-extracted only when the `CTLine` identity or
///   the cull rect changed), and
/// - decoration geometry from `MetalDecorationBuilder` (cached by decoration inputs): rounded/stroked
///   `SolidInstance`s, squiggle `DecorationVertex` triangles, and invisible-character / fold-text
///   glyphs.
///
/// `encode(into:)` draws one pass, in Core Graphics order: highlight & marked fills, squiggles,
/// text + invisibles, then warning borders / fold chips / fold text on top.
@MainActor
final class MetalRenderer: LinePaintBackend, MetalCanvasGlyphEncoding {
    static func deterministicPageOrder(_ pageIDs: [UInt32]) -> [UInt32] {
        pageIDs.sorted()
    }

    private struct GPUFragment {
        var frame: CGRect
        var lineID: DocumentLineNodeID
        var cacheKey: GlyphExtractCacheKey?
        /// Content-space instances as extracted, when the fragment's origin was `glyphsOrigin`. A
        /// fragment that later moves vertically keeps them; `alignedGlyphs` applies the offset in
        /// one step, so repeated moves don't accumulate `Float` rounding.
        var glyphs: [GlyphInstance]
        var glyphsOrigin: CGPoint = .zero
        /// The typeset width of the line, which bounds the glyphs (`relevantEmitRect`).
        var glyphWidth: CGFloat?
        var alignedGlyphs: [GlyphInstance]?
        var colorSamples: [GlyphColorSample]
        var decorations: MetalDecorationGeometry
        /// Keep the build-time coordinates so repeated vertical moves never accumulate rounding.
        var builtDecorations = MetalDecorationGeometry()
        var decorationOriginY: CGFloat = 0
        var decorationKey: DecorationBuildKey?
        var decorationNeedsRetry = false
    }

    /// A vertical move repositions the cached geometry. Horizontal moves rebuild because text
    /// glyphs use the absolute X position to select an atlas subpixel bucket.
    private struct DecorationBuildKey: Equatable {
        var frameSize: CGSize
        var lineRevision: UInt64
        var decorations: LineFragmentDecorations
        var scale: CGFloat
        var appearanceName: NSAppearance.Name?
        var usesDisplayP3: Bool
    }

    /// Triple-buffered per-atlas-page glyph instances.
    /// Internal (not private) so `InstanceSlotTests` can pin the no-block contract: a frame
    /// whose slots are all still in flight is dropped, never waited on.
    final class PageBucket: @unchecked Sendable {
        var buffers: [GlyphInstanceBuffer]
        var cursor = 0
        private let slotCondition = NSCondition()
        private var inFlightCounts = [0, 0, 0]

        init(buffers: [GlyphInstanceBuffer]) {
            self.buffers = buffers
        }

        var current: GlyphInstanceBuffer {
            buffers[cursor]
        }

        /// Moves to a free slot. Returns false when every slot is still in flight: the caller
        /// skips the write and presents again later. There is no blocking wait — it used to
        /// sleep the main thread on `slotCondition` whenever a caller had not checked
        /// ``canAcquireWriteSlot()`` first.
        @discardableResult
        func advanceForWrite() -> Bool {
            tryAdvanceForWrite()
        }

        func canAcquireWriteSlot() -> Bool {
            slotCondition.lock()
            defer { slotCondition.unlock() }
            for offset in 1...buffers.count {
                let candidate = (cursor + offset) % buffers.count
                if inFlightCounts[candidate] == 0 {
                    return true
                }
            }
            return false
        }

        @discardableResult
        func tryAdvanceForWrite() -> Bool {
            slotCondition.lock()
            defer { slotCondition.unlock() }
            for offset in 1...buffers.count {
                let candidate = (cursor + offset) % buffers.count
                if inFlightCounts[candidate] == 0 {
                    cursor = candidate
                    return true
                }
            }
            return false
        }

        func markCurrentInFlight(on commandBuffer: MTLCommandBuffer) {
            let slot = cursor
            slotCondition.lock()
            inFlightCounts[slot] += 1
            slotCondition.unlock()
            commandBuffer.addCompletedHandler { [slotCondition] _ in
                slotCondition.lock()
                self.inFlightCounts[slot] -= 1
                slotCondition.broadcast()
                slotCondition.unlock()
            }
        }
    }

    /// Triple-buffered raw struct array (`SolidInstance` or `DecorationVertex`).
    /// Internal (not private) for the same `InstanceSlotTests` no-block contract as `PageBucket`.
    final class DecorationBuffer: @unchecked Sendable {
        private let device: MTLDevice
        private let allocate: InstanceBufferAllocator
        private let stride: Int
        private var buffers: [MTLBuffer?] = [nil, nil, nil]
        private var capacities = [0, 0, 0]
        private var cursor = 0
        private let slotCondition = NSCondition()
        private var inFlightCounts = [0, 0, 0]
        private(set) var count = 0

        init(device: MTLDevice, stride: Int, allocate: @escaping InstanceBufferAllocator = makeSharedInstanceBuffer) {
            self.allocate = allocate
            self.device = device
            self.stride = stride
        }

        var current: MTLBuffer? {
            buffers[cursor]
        }

        /// Writes `items` into a free slot. Returns false without touching the buffers when
        /// every slot is still in flight, so a GPU frame can never be overwritten and the
        /// caller can retry.
        @discardableResult
        func write<T>(_ items: [T]) -> Bool {
            let previous = cursor
            guard advanceForWrite() else { return false }
            guard !items.isEmpty else {
                count = 0
                return true
            }
            let needed = items.count * stride
            if capacities[cursor] < needed {
                let capacity = max(needed, 4096)
                guard let buffer = allocate(device, capacity) else {
                    cursor = previous
                    return false
                }
                buffers[cursor] = buffer
                capacities[cursor] = capacity
            }
            guard let buffer = buffers[cursor] else { return false }
            count = items.count
            items.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    buffer.contents().copyMemory(from: base, byteCount: needed)
                }
            }
            return true
        }

        var allocatedBytes: Int { capacities.reduce(0, +) }

        func compact() {
            buffers = [nil, nil, nil]
            capacities = [0, 0, 0]
            count = 0
        }

        func markCurrentInFlight(on commandBuffer: MTLCommandBuffer) {
            guard count > 0, current != nil else {
                return
            }
            let slot = cursor
            slotCondition.lock()
            inFlightCounts[slot] += 1
            slotCondition.unlock()
            commandBuffer.addCompletedHandler { [slotCondition] _ in
                slotCondition.lock()
                self.inFlightCounts[slot] -= 1
                slotCondition.broadcast()
                slotCondition.unlock()
            }
        }

        /// Moves to a free slot. Returns false when every slot is still in flight. Same rule
        /// as ``PageBucket/advanceForWrite()``: the main thread never waits here.
        @discardableResult
        private func advanceForWrite() -> Bool {
            tryAdvanceForWrite()
        }

        func canAcquireWriteSlot() -> Bool {
            slotCondition.lock()
            defer { slotCondition.unlock() }
            for offset in 1...buffers.count {
                let candidate = (cursor + offset) % buffers.count
                if inFlightCounts[candidate] == 0 {
                    return true
                }
            }
            return false
        }

        @discardableResult
        func tryAdvanceForWrite() -> Bool {
            slotCondition.lock()
            defer { slotCondition.unlock() }
            for offset in 1...buffers.count {
                let candidate = (cursor + offset) % buffers.count
                if inFlightCounts[candidate] == 0 {
                    cursor = candidate
                    return true
                }
            }
            return false
        }
    }

    private weak var canvasView: MetalTextCanvasView?
    private let device: MTLDevice
    private let allocate: InstanceBufferAllocator
    private let atlas: GlyphAtlas
    private let coveragePipeline: MTLRenderPipelineState
    private let colorPipeline: MTLRenderPipelineState
    private let solidPipeline: MTLRenderPipelineState
    private let linePipeline: MTLRenderPipelineState
    private let sampler: MTLSamplerState

    private var fragments: [LineFragmentID: GPUFragment] = [:]
    private var textPageBuckets: [UInt32: PageBucket] = [:]
    private var textPageOrder: [UInt32] = []
    private var overlayPageBuckets: [UInt32: PageBucket] = [:]
    private var overlayPageOrder: [UInt32] = []
    private lazy var underlaySolidBuffer = DecorationBuffer(device: device, stride: MemoryLayout<SolidInstance>.stride, allocate: allocate)
    private lazy var overlaySolidBuffer = DecorationBuffer(device: device, stride: MemoryLayout<SolidInstance>.stride, allocate: allocate)
    private lazy var underlayLineBuffer = DecorationBuffer(device: device, stride: MemoryLayout<DecorationVertex>.stride, allocate: allocate)
    private struct DecorationChanges: OptionSet {
        let rawValue: UInt8
        static let underlay = Self(rawValue: 1)
        static let overlay = Self(rawValue: 2)
        static let lines = Self(rawValue: 4)
        static let all: Self = [.underlay, .overlay, .lines]

        init(rawValue: UInt8) { self.rawValue = rawValue }

        init(from old: MetalDecorationGeometry, to new: MetalDecorationGeometry) {
            self = []
            if old.underlaySolids != new.underlaySolids { insert(.underlay) }
            if old.overlaySolids != new.overlaySolids { insert(.overlay) }
            if old.underlayTriangles != new.underlayTriangles { insert(.lines) }
        }
    }

    private var dirtyDecorations: DecorationChanges = []
    private var dirtyTextPages = Set<UInt32>()
    private var dirtyOverlayPages = Set<UInt32>()
    private var needsGlyphBufferRebuild: Bool {
        needsFullGlyphRebuild || !dirtyTextPages.isEmpty || !dirtyOverlayPages.isEmpty
    }
    private var textPageContributions: Contributions = [:]
    private var overlayPageContributions: Contributions = [:]
    private var canvasUnderlaySolids: [SolidInstance] = []
    private var needsFullGlyphRebuild = false
    private var rasterBudget = GlyphRasterBudget()
    /// `true` when the last extract hit the per-pass raster cap — some emit-band glyphs are not yet
    /// on screen. `LayoutManager` re-drives layout (bounded) so they fill in over a few passes.
    private(set) var pendingRasterRetry = false
    /// Set by `LayoutManager`; invoked after an async atlas pre-warm finishes so a relayout picks up
    /// the now-resident tiles.
    var onAtlasWarmed: (() -> Void)?
    private var didPrewarm = Set<UInt64>()

    private var viewport: CGRect = .zero
    private var canvasFrame: CGRect = .zero
    private var emitRect: CGRect = MetalProjection.emitRect(canvasFrame: .zero)
    private var scale: CGFloat = 2
    private var renderColorSpace: NSColorSpace = .sRGB

    /// Debug/PerfHarness snapshot (see `TextView.metal*` accessors and Observability in the design).
    struct DebugStats {
        var textBucketCount = 0
        var overlayBucketCount = 0
        var allocatedInstanceBytes = 0
        var glyphUploadBytes = 0
        var glyphPageWriteCount = 0
        var bufferAllocationFailureCount = 0
        var fragmentCount = 0
        var glyphInstanceCount = 0
        var solidInstanceCount = 0
        var coverageAtlasBytes = 0
        var colorAtlasBytes = 0
        var drawNanosP95: Double = 0
        var glyphInstanceSize = 0
        var glyphInstanceStride = 0
        var glyphInstanceAlignment = 0
        var solidInstanceStride = 0
        var rasterCapSkipCount = 0
        var instanceRebuildNanos = 0
        var decorationBuildCount = 0
        var glyphBufferRebuildCount = 0
        var solidBufferRebuildCount = 0
        var dirtyGlyphRebuildCount = 0
        var glyphExtractCount = 0
        var atlasCoverageNonZeroTexels = 0
        var atlasCoverageTexelCount = 0
        var atlasCoveragePages = 0
        var atlasReadbackFailed = false
    }

    private var recentDrawNanos: [UInt64] = []
    private var lastInstanceCounts = (glyphs: 0, solids: 0)
    private var rasterCapSkipCount = 0
    private var lastInstanceRebuildNanos = 0
    private var decorationBuildCount = 0
    private var glyphBufferRebuildCount = 0
    private var solidBufferRebuildCount = 0
    private var dirtyGlyphRebuildCount = 0
    private var glyphExtractCount = 0
    private(set) var paintGeneration: UInt64 = 0

    private var glyphUploadBytes = 0
    private var glyphPageWriteCount = 0
    private var bufferAllocationFailureCount = 0

    private func allocatedBytes(_ buckets: [UInt32: PageBucket]) -> Int {
        var bytes = 0
        for bucket in buckets.values {
            for slot in bucket.buffers {
                bytes += slot.metalBuffer.length
                for extra in slot.overflowBuffers { bytes += extra.length }
            }
        }
        return bytes
    }

    var debugStats: DebugStats {
        return DebugStats(
            textBucketCount: textPageBuckets.count,
            overlayBucketCount: overlayPageBuckets.count,
            allocatedInstanceBytes: allocatedBytes(textPageBuckets) + allocatedBytes(overlayPageBuckets)
                + underlaySolidBuffer.allocatedBytes + overlaySolidBuffer.allocatedBytes + underlayLineBuffer.allocatedBytes,
            glyphUploadBytes: glyphUploadBytes,
            glyphPageWriteCount: glyphPageWriteCount,
            bufferAllocationFailureCount: bufferAllocationFailureCount,
            fragmentCount: fragments.count,
            glyphInstanceCount: lastInstanceCounts.glyphs,
            solidInstanceCount: lastInstanceCounts.solids,
            coverageAtlasBytes: atlas.coverageBytes,
            colorAtlasBytes: atlas.colorBytes,
            drawNanosP95: percentile(recentDrawNanos, 0.95),
            glyphInstanceSize: MemoryLayout<GlyphInstance>.size,
            glyphInstanceStride: MemoryLayout<GlyphInstance>.stride,
            glyphInstanceAlignment: MemoryLayout<GlyphInstance>.alignment,
            solidInstanceStride: MemoryLayout<SolidInstance>.stride,
            rasterCapSkipCount: rasterCapSkipCount,
            instanceRebuildNanos: lastInstanceRebuildNanos,
            decorationBuildCount: decorationBuildCount,
            glyphBufferRebuildCount: glyphBufferRebuildCount,
            solidBufferRebuildCount: solidBufferRebuildCount,
            dirtyGlyphRebuildCount: dirtyGlyphRebuildCount,
            glyphExtractCount: glyphExtractCount
        )
    }

    /// Explicitly performs the expensive GPU readback used by atlas diagnostics. This is kept out
    /// of `debugStats` because every individual metric accessor may request that snapshot.
    func atlasCensus() -> (nonzero: Int, total: Int, pages: Int)? {
        atlas.debugCoverageTexelCensus()
    }

    func debugUploadedTextGlyphs() -> [GlyphInstance] {
        textPageOrder.flatMap { textPageBuckets[$0]?.current.instances ?? [] }
    }

    /// Glyph instance colors currently held for `lineID` (all fragments of that line), or every
    /// fragment's colors when `lineID` is `nil`. Debug/test only — used to assert the white-flash
    /// regression directly instead of inferring it from pixel counts.
    func debugGlyphColors(forLineID lineID: DocumentLineNodeID? = nil) -> [SIMD4<Float>] {
        fragments.values
            .filter { lineID == nil || $0.lineID == lineID }
            .flatMap { $0.glyphs.map(\.color) }
    }

    func debugGlyphOrigins(forLineID lineID: DocumentLineNodeID? = nil) -> [SIMD2<Float>] {
        fragments.values
            .filter { lineID == nil || $0.lineID == lineID }
            .flatMap { fragment in
                let offset = Self.glyphOffset(of: fragment)
                return fragment.glyphs.map { $0.origin + offset }
            }
    }

    /// How far `fragment` moved since its glyphs were extracted (vertical only; see `upsertFragment`).
    private static func glyphOffset(of fragment: GPUFragment) -> SIMD2<Float> {
        SIMD2(0, Float(fragment.frame.minY - fragment.glyphsOrigin.y))
    }

    init?(
        canvasView: MetalTextCanvasView,
        context: MetalContext = .shared,
        atlas: GlyphAtlas? = nil,
        allocate: @escaping InstanceBufferAllocator = makeSharedInstanceBuffer
    ) {
        self.allocate = allocate
        guard context.isAvailable,
              let device = context.device,
              let library = context.library else {
            return nil
        }
        // Process-wide shared atlas (one budget across every `TextView`); tests may inject one.
        guard let providedAtlas = atlas ?? context.glyphAtlas else {
            return nil
        }
        guard let coverage = Self.makePipeline(device: device, library: library,
                                               vertexFunction: "penumbra_glyph_vertex",
                                               fragmentFunction: "penumbra_glyph_coverage_fragment"),
              let color = Self.makePipeline(device: device, library: library,
                                            vertexFunction: "penumbra_glyph_vertex",
                                            fragmentFunction: "penumbra_glyph_color_fragment"),
              let solid = Self.makePipeline(device: device, library: library,
                                            vertexFunction: "penumbra_solid_vertex",
                                            fragmentFunction: "penumbra_solid_fragment"),
              let line = Self.makePipeline(device: device, library: library,
                                           vertexFunction: "penumbra_decoration_line_vertex",
                                           fragmentFunction: "penumbra_decoration_line_fragment") else {
            return nil
        }
        let samplerDescriptor = MTLSamplerDescriptor()
        // Atlas texels map 1:1 to device pixels. Linear filtering would blur Core Text's
        // already-antialiased coverage mask, especially at small editor font sizes.
        samplerDescriptor.minFilter = .nearest
        samplerDescriptor.magFilter = .nearest
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: samplerDescriptor) else {
            return nil
        }
        self.canvasView = canvasView
        self.device = device
        self.atlas = providedAtlas
        self.coveragePipeline = coverage
        self.colorPipeline = color
        self.solidPipeline = solid
        self.linePipeline = line
        self.sampler = sampler
        canvasView.glyphEncoder = self
    }

    // MARK: - LinePaintBackend

    var trackedFragmentIDs: Set<LineFragmentID> {
        Set(fragments.keys)
    }

    func upsertFragment(_ spec: LineFragmentPaintSpec) {
        let glyphWidth = CGFloat(CTLineGetTypographicBounds(spec.line, nil, nil, nil))
        let keyEmitRect = GlyphExtractCacheKey.relevantEmitRect(
            emitRect, fragmentFrame: spec.frame, glyphWidth: glyphWidth, scale: scale
        )
        let keyFocus = GlyphExtractCacheKey.Focus(
            unfocusedAlpha: spec.decorations.unfocusedAlpha,
            focusedRanges: spec.decorations.focusedRanges
        )
        let decorationKey = DecorationBuildKey(
            frameSize: spec.frame.size,
            lineRevision: spec.lineRevision,
            decorations: spec.decorations,
            scale: scale,
            appearanceName: spec.appearance?.name,
            usesDisplayP3: spec.colorSpace == .displayP3
        )
        if let existing = fragments[spec.id],
           existing.frame == spec.frame,
           existing.cacheKey != nil,
           !existing.decorationNeedsRetry,
           !GlyphExtractCacheKey.shouldRebuild(
               previous: existing.cacheKey,
               revision: spec.lineRevision,
               emitRect: keyEmitRect,
               isPending: spec.isSyntaxHighlightPending,
               focus: keyFocus
           ),
           existing.decorationKey == decorationKey {
            return
        }
        var fragment = fragments[spec.id] ?? GPUFragment(
            frame: spec.frame,
            lineID: spec.lineID,
            cacheKey: nil,
            glyphs: [],
            alignedGlyphs: nil,
            colorSamples: [],
            decorations: MetalDecorationGeometry(),
            decorationKey: nil
        )
        // `LayoutManager` re-upserts every visible fragment on every layout pass (it's how
        // display-only invalidation — marked text, invisibles — gets a fresh spec; see the design
        // notes on "no ID-only decoration invalidate"), so most calls here are for fragments whose
        // rendered output hasn't actually changed. Compare before/after and only pay for a full
        // viewport instance-buffer rebuild (`rebuildInstanceBuffers`, below) when this fragment's
        // glyphs or decorations actually differ — not merely because it was touched again.
        let previousGlyphs = fragment.glyphs
        let previousDecorations = fragment.decorations
        let previousFrame = fragment.frame
        let frameChanged = previousFrame != spec.frame
        fragment.frame = spec.frame
        fragment.lineID = spec.lineID
        fragment.glyphWidth = glyphWidth
        // A vertical move (every line below a Return) reuses the glyphs: the key's emit rect is
        // fragment-relative. That holds while highlighting is pending too: an equal key means the
        // same typeset and the same carried-over `colorSamples` (only a non-pending extract
        // updates them). A horizontal move re-extracts, since glyphs are binned by their absolute
        // subpixel X.
        let shouldExtract = GlyphExtractCacheKey.shouldRebuild(
            previous: fragment.cacheKey,
            revision: spec.lineRevision,
            emitRect: keyEmitRect,
            isPending: spec.isSyntaxHighlightPending,
            focus: keyFocus
        ) || spec.frame.minX != fragment.glyphsOrigin.x
        if shouldExtract {
            let request = GlyphExtractRequest(
                line: spec.line,
                fragmentFrame: spec.frame,
                descent: spec.descent,
                baseSize: spec.baseSize,
                scaledSize: spec.scaledSize,
                unfocusedAlpha: spec.decorations.unfocusedAlpha,
                focusedRanges: spec.decorations.focusedRanges,
                scale: scale,
                emitRect: emitRect,
                atlasWarmRect: MetalProjection.atlasWarmRect(canvasFrame: canvasFrame),
                fallbackFont: spec.fallbackFont,
                fallbackColor: spec.fallbackColor,
                appearance: spec.appearance,
                colorSpace: spec.colorSpace,
                previousColors: spec.isSyntaxHighlightPending ? fragment.colorSamples : []
            )
            glyphExtractCount += 1
            var fragmentDeferred: [GlyphWarmRequest] = []
            let result = GlyphRunExtractor.extract(
                request, atlas: atlas, budget: &rasterBudget, deferMisses: true, deferred: &fragmentDeferred
            )
            fragment.glyphs = result.instances
            fragment.glyphsOrigin = spec.frame.origin
            // F-12: misses extract left unrasterized go to the background queue; the upload
            // completion re-drives layout, and the retry extract picks them up as hits.
            if !result.deferred.isEmpty {
                atlas.warm(result.deferred) { [weak self] in self?.onAtlasWarmed?() }
            }
            if result.skips.contains(where: { $0.reason == .rasterCap }) || result.pendingCount > 0 {
                rasterCapSkipCount += 1
                // Budget ran out mid-fragment, or emit glyphs are still warming in the
                // background; leave the cache key unset so the next layout pass re-extracts
                // with a fresh budget and fills in the rest.
                fragment.cacheKey = nil
                pendingRasterRetry = true
            } else {
                fragment.cacheKey = GlyphExtractCacheKey(
                    revision: spec.lineRevision,
                    emitRect: keyEmitRect,
                    isPending: spec.isSyntaxHighlightPending,
                    focus: keyFocus
                )
            }
            if !spec.isSyntaxHighlightPending {
                fragment.colorSamples = result.glyphs.map {
                    GlyphColorSample(stringIndex: $0.stringIndex, color: $0.undimmedColor)
                }
            }
        }
        let realign = fragment.alignedGlyphs == nil || frameChanged || fragment.glyphs != previousGlyphs
        if realign {
            let offset = Self.glyphOffset(of: fragment)
            fragment.alignedGlyphs = fragment.glyphs.map { instance in
                var aligned = instance
                aligned.origin = MetalProjection.pixelAligned(
                    instance.origin + offset,
                    canvasFrame: canvasFrame,
                    scale: scale
                )
                return aligned
            }
        }
        if fragment.decorationKey != decorationKey
            || (previousFrame.minX != spec.frame.minX && !fragment.builtDecorations.isEmpty)
            || (fragment.decorationNeedsRetry && rasterBudget.hasRemaining) {
            decorationBuildCount += 1
            fragment.builtDecorations = MetalDecorationBuilder.build(
                spec: spec,
                atlas: atlas,
                scale: scale,
                budget: &rasterBudget
            )
            fragment.decorations = fragment.builtDecorations
            fragment.decorationOriginY = spec.frame.minY
            fragment.decorationKey = decorationKey
            fragment.decorationNeedsRetry = rasterBudget.remaining == 0
        } else if previousFrame.minY != spec.frame.minY {
            fragment.decorations = fragment.builtDecorations.shiftedVertically(by: spec.frame.minY - fragment.decorationOriginY)
        }
        let geometry = fragment.decorations
        let textChanged = realign || geometry.symbolGlyphs != previousDecorations.symbolGlyphs
        let overlayChanged = geometry.overlayGlyphs != previousDecorations.overlayGlyphs
            || (frameChanged && !geometry.overlayGlyphs.isEmpty)
        let changes = DecorationChanges(from: previousDecorations, to: geometry)
        dirtyDecorations.formUnion(changes)
        fragments[spec.id] = fragment
        if textChanged {
            var pages: [UInt32: [GlyphInstance]] = [:]
            for glyph in fragment.alignedGlyphs ?? fragment.glyphs where glyph.atlasPage != 0 {
                pages[glyph.atlasPage, default: []].append(glyph)
            }
            for glyph in geometry.symbolGlyphs where glyph.atlasPage != 0 {
                pages[glyph.atlasPage, default: []].append(pixelAligned(glyph))
            }
            Self.replaceContributions(spec.id, origin: spec.frame.origin, with: pages, in: &textPageContributions, dirty: &dirtyTextPages)
        }
        if overlayChanged {
            var pages: [UInt32: [GlyphInstance]] = [:]
            for glyph in geometry.overlayGlyphs where glyph.atlasPage != 0 {
                pages[glyph.atlasPage, default: []].append(pixelAligned(glyph))
            }
            Self.replaceContributions(spec.id, origin: spec.frame.origin, with: pages, in: &overlayPageContributions, dirty: &dirtyOverlayPages)
        }
        if textChanged || overlayChanged || !changes.isEmpty {
            canvasView?.setNeedsDisplay()
        }
    }

    func canReuseOnScroll(_ fragment: LineFragment) -> Bool {
        guard let painted = fragments[fragment.id],
              painted.cacheKey?.revision == fragment.revision else { return false }
        return isPaintCurrent(painted)
    }

    func isPaintCurrent(for ids: [LineFragmentID]) -> Bool {
        ids.allSatisfy { id in
            guard let fragment = fragments[id] else { return false }
            return isPaintCurrent(fragment)
        }
    }

    private func isPaintCurrent(_ fragment: GPUFragment) -> Bool {
        guard let key = fragment.cacheKey, !key.isPending, !fragment.decorationNeedsRetry else { return false }
        return key.emitRect == GlyphExtractCacheKey.relevantEmitRect(
            emitRect, fragmentFrame: fragment.frame, glyphWidth: fragment.glyphWidth, scale: scale
        )
    }

    func removeFragments(ids: Set<LineFragmentID>) {
        guard !ids.isEmpty else {
            return
        }
        for id in ids {
            guard let removed = fragments.removeValue(forKey: id) else { continue }
            dirtyDecorations.formUnion(DecorationChanges(from: removed.decorations, to: MetalDecorationGeometry()))
            Self.replaceContributions(id, origin: removed.frame.origin, with: [:], in: &textPageContributions, dirty: &dirtyTextPages)
            Self.replaceContributions(id, origin: removed.frame.origin, with: [:], in: &overlayPageContributions, dirty: &dirtyOverlayPages)
        }
        canvasView?.setNeedsDisplay()
    }

    func invalidateGlyphs(forLineIDs ids: Set<DocumentLineNodeID>) {
        guard !ids.isEmpty else {
            return
        }
        // Only drop the cache key, keeping `glyphs` in place. `upsertFragment`'s hold-previous
        // policy relies on these being the last *fully highlighted* glyphs so the frame between
        // this invalidation and the next highlighted re-upsert still presents real syntax colors
        // instead of a blank gap or `theme.textColor` (the white flash).
        // The next upsert dirties only pages whose instances actually changed.
        // By index: iterating the pairs copies every fragment, and this runs once per caret of an edit.
        for index in fragments.values.indices where ids.contains(fragments.values[index].lineID) {
            fragments.values[index].cacheKey = nil
        }
        // Do not `setNeedsDisplay` here — a deferred present would encode this pass's stale
        // frame/decorations before layout/upsert rebuilds them.
    }

    func canAcquireWriteSlots() -> Bool {
        if needsFullGlyphRebuild {
            guard textPageBuckets.values.allSatisfy({ $0.canAcquireWriteSlot() }),
                  overlayPageBuckets.values.allSatisfy({ $0.canAcquireWriteSlot() }) else { return false }
        } else {
            for page in dirtyTextPages where textPageContributions[page] != nil {
                if textPageBuckets[page]?.canAcquireWriteSlot() == false { return false }
            }
            for page in dirtyOverlayPages where overlayPageContributions[page] != nil {
                if overlayPageBuckets[page]?.canAcquireWriteSlot() == false { return false }
            }
        }
        return (!dirtyDecorations.contains(.underlay) || underlaySolidBuffer.canAcquireWriteSlot())
            && (!dirtyDecorations.contains(.overlay) || overlaySolidBuffer.canAcquireWriteSlot())
            && (!dirtyDecorations.contains(.lines) || underlayLineBuffer.canAcquireWriteSlot())
    }

    func notePaintCommitted() {
        paintGeneration &+= 1
    }

    func setViewport(_ viewport: CGRect, canvasFrame: CGRect, scale: CGFloat, colorSpace: NSColorSpace = .sRGB) {
        // Invalidate before layout decides which fragments can skip their upsert.
        updateRenderColorSpace(colorSpace)
        let scaleChanged = abs(scale - self.scale) > 0.001
        let viewportUnchanged = self.viewport == viewport
            && self.canvasFrame == canvasFrame
            && !scaleChanged
        // Keep a small band of already-emitted glyphs across nearby vertical
        // steps. Projection still follows the exact viewport on every present.
        let visible = MetalProjection.emitRect(canvasFrame: canvasFrame)
        if scaleChanged || canvasFrame.size != self.canvasFrame.size || canvasFrame.minX != self.canvasFrame.minX {
            emitRect = visible
        } else if !emitRect.contains(visible) {
            let padding = min(48, canvasFrame.height / 4)
            emitRect = abs(canvasFrame.minY - self.canvasFrame.minY) <= padding
                ? visible.insetBy(dx: 0, dy: -padding) : visible
        }
        self.viewport = viewport
        self.canvasFrame = canvasFrame
        self.scale = max(scale, 0.001)
        // `setViewport` runs once at the top of every `layoutLinesInViewport`, before any
        // `upsertFragment`. Reset the per-pass raster budget here so glyph extraction makes
        // progress even when no on-screen `draw(_:)` (which also resets it) has happened yet.
        rasterBudget = GlyphRasterBudget()
        if scaleChanged {
            // `GlyphKey` embeds the scale bucket, so a scale change only means this view must
            // re-extract at the new keys; the old-scale tiles age out via the shared atlas's LRU.
            // Never `removeAll()` here — other `TextView`s may still need those pages.
            for id in fragments.keys {
                fragments[id]?.cacheKey = nil
                fragments[id]?.alignedGlyphs = nil
            }
            markAllContributionPagesDirty()
            dirtyDecorations = .all
        }
        guard !viewportUnchanged else {
            return
        }
        canvasView?.setNeedsDisplay()
    }

    private func updateRenderColorSpace(_ colorSpace: NSColorSpace) {
        if renderColorSpace != colorSpace {
            renderColorSpace = colorSpace
            for id in fragments.keys {
                fragments[id]?.cacheKey = nil
                fragments[id]?.decorationKey = nil
            }
            markAllContributionPagesDirty()
            dirtyDecorations = .all
            canvasView?.setNeedsDisplay()
        }
    }

    func setCanvasPaintSpec(_ spec: CanvasPaintSpec) {
        updateRenderColorSpace(spec.colorSpace)
        canvasView?.setOpaqueBackgroundColor(
            spec.backgroundColor,
            appearance: spec.appearance,
            colorSpace: spec.colorSpace
        )
        func solid(_ rect: CGRect, _ color: NSColor) -> SolidInstance {
            SolidInstance(
                origin: SIMD2(Float(rect.minX), Float(rect.minY)),
                size: SIMD2(Float(rect.width), Float(rect.height)),
                fillColor: MetalColor.premultiplied(
                    color,
                    appearance: spec.appearance,
                    colorSpace: spec.colorSpace
                ),
                strokeColor: SolidInstance.noColor,
                cornerRadius: 0,
                strokeWidth: 0,
                roundedCornersMask: 0
            )
        }
        // Both presentation and capture clear the entire attachment to this
        // background. A viewport-sized quad would force an upload on every scroll.
        var updated: [SolidInstance] = []
        if let frame = spec.pageGuideFrame {
            let hairlineWidth = min(max(spec.pageGuideHairlineWidth, 0), frame.width)
            if spec.showsPageGuideShading, frame.width > hairlineWidth {
                updated.append(solid(
                    CGRect(
                        x: frame.minX + hairlineWidth,
                        y: frame.minY,
                        width: frame.width - hairlineWidth,
                        height: frame.height
                    ),
                    spec.pageGuideShadingColor
                ))
            }
            if hairlineWidth > 0 {
                updated.append(solid(
                    CGRect(x: frame.minX, y: frame.minY, width: hairlineWidth, height: frame.height),
                    spec.pageGuideHairlineColor
                ))
            }
        }
        if let lineSelectionRect = spec.lineSelectionRect {
            updated.append(solid(lineSelectionRect, spec.lineSelectionColor))
        }
        for fill in spec.lineBackgroundFills where fill.frame.width > 0 && fill.frame.height > 0 {
            updated.append(solid(fill.frame, NSColor(cgColor: fill.color) ?? .clear))
        }
        // Same stroke as the page-guide hairline, drawn across the text column.
        for frame in spec.methodSeparatorFrames where frame.width > 0 && frame.height > 0 {
            updated.append(solid(frame, spec.methodSeparatorColor))
        }
        for frame in spec.indentGuideFrames where frame.width > 0 && frame.height > 0 {
            updated.append(solid(frame, spec.indentGuideColor))
        }
        guard updated != canvasUnderlaySolids else {
            return
        }
        canvasUnderlaySolids = updated
        dirtyDecorations.insert(.underlay)
        canvasView?.setNeedsDisplay()
    }

    func setNeedsDisplay() {
        canvasView?.setNeedsDisplay()
    }

    func invalidateForLineStructureChange() {
        markAllContributionPagesDirty()
        dirtyDecorations = .all
        canvasView?.setNeedsDisplay()
    }

    func compactInstanceBuffers() {
        for bucket in textPageBuckets.values {
            bucket.buffers.forEach { $0.compact() }
        }
        for bucket in overlayPageBuckets.values {
            bucket.buffers.forEach { $0.compact() }
        }
        underlaySolidBuffer.compact()
        overlaySolidBuffer.compact()
        underlayLineBuffer.compact()
        needsFullGlyphRebuild = true
        dirtyDecorations = .all
    }

    // MARK: - MetalCanvasGlyphEncoding

    @discardableResult
    func encode(
        into encoder: MTLRenderCommandEncoder,
        commandBuffer: MTLCommandBuffer,
        drawableSize: CGSize
    ) -> Bool {
        let start = DispatchTime.now().uptimeNanoseconds
        var didDraw = false
        // A rebuild that cannot take a free slot leaves the previous buffers in place and
        // reports false. The canvas keeps the display dirty and tries again; it does not wait.
        var appliedRebuild = true
        PenumbraSignposts.interval("MetalRenderer.draw") {
            if needsGlyphBufferRebuild || !dirtyDecorations.isEmpty {
                let rebuildStart = DispatchTime.now().uptimeNanoseconds
                appliedRebuild = rebuildInstanceBuffers()
                lastInstanceRebuildNanos = Int(DispatchTime.now().uptimeNanoseconds &- rebuildStart)
            }
            // Drawing marks the current slot in flight. Skip it when the rebuild could not
            // take a free slot: the buffers still belong to a frame on the GPU, and marking
            // them again on a command buffer the caller may discard would leak the slot.
            guard appliedRebuild, canvasFrame.width > 0, canvasFrame.height > 0 else {
                return
            }
            var uniforms = MetalProjection.uniforms(canvasFrame: canvasFrame, scale: scale)
            drawSolids(underlaySolidBuffer, encoder: encoder, commandBuffer: commandBuffer, uniforms: &uniforms)
            drawLines(underlayLineBuffer, encoder: encoder, commandBuffer: commandBuffer, uniforms: &uniforms)
            drawGlyphBuckets(
                textPageBuckets,
                order: textPageOrder,
                encoder: encoder,
                commandBuffer: commandBuffer,
                uniforms: &uniforms
            )
            drawSolids(overlaySolidBuffer, encoder: encoder, commandBuffer: commandBuffer, uniforms: &uniforms)
            drawGlyphBuckets(
                overlayPageBuckets,
                order: overlayPageOrder,
                encoder: encoder,
                commandBuffer: commandBuffer,
                uniforms: &uniforms
            )
            didDraw = true
        }
        recordDrawNanos(DispatchTime.now().uptimeNanoseconds &- start)
        if didDraw, appliedRebuild {
            dirtyDecorations = []
            dirtyTextPages.removeAll(keepingCapacity: true)
            dirtyOverlayPages.removeAll(keepingCapacity: true)
            needsFullGlyphRebuild = false
            rasterBudget = GlyphRasterBudget()
        }
        return appliedRebuild
    }

    @discardableResult
    func encodeForCapture(
        into encoder: MTLRenderCommandEncoder,
        commandBuffer: MTLCommandBuffer,
        drawableSize: CGSize
    ) -> Bool {
        needsFullGlyphRebuild = true
        dirtyDecorations = .all
        return encode(into: encoder, commandBuffer: commandBuffer, drawableSize: drawableSize)
    }

    /// `true` (once) when the last extract capped and needs another layout pass to finish.
    func consumePendingRasterRetry() -> Bool {
        defer { pendingRasterRetry = false }
        return pendingRasterRetry
    }

    /// Pre-rasterize Latin-1 + digits for `font` at `scale` so ASCII code never misses at extract
    /// time (idempotent per font/scale). Runs the raster off-main, uploads + relayouts on main.
    func prewarm(font: CTFont, scale: CGFloat) {
        let key = GlyphKey.matrixHash(fontMatrix: CTFontGetMatrix(font), runMatrix: .identity)
            ^ UInt64(bitPattern: Int64(CTFontGetSize(font) * scale * 64))
        guard didPrewarm.insert(key).inserted else {
            return
        }
        atlas.prewarm(font: font, scale: scale) { [weak self] in
            self?.pendingRasterRetry = true
            self?.onAtlasWarmed?()
        }
    }

    /// Called by `MetalTextCanvasView` when it leaves the window: give the grown instance buffers
    /// back so `EditorHostCache`'s off-screen hosts do not each pin ~24 MB.
    func hostDidLeaveWindow() {
        PenumbraSignposts.event("MetalRenderer.skippedOffscreen")
        compactInstanceBuffers()
    }

    /// `theme.font` changed: drop the old face's shared-atlas tiles and force a re-extract of every
    /// visible fragment (the layout pass that follows re-typesets with the new font).
    func handleThemeFontChange(previousFont: CTFont) {
        atlas.invalidate(for: previousFont)
        for id in fragments.keys {
            fragments[id]?.cacheKey = nil
        }
        markAllContributionPagesDirty()
        dirtyDecorations = .all
        canvasView?.setNeedsDisplay()
    }
}

private extension MetalRenderer {
    // Store the ordering key with the page payload so typing can flatten a
    // page without looking up each fragment again in two dictionaries.
    private struct PageContribution {
        let origin: CGPoint
        let instances: [GlyphInstance]
    }

    private typealias Contributions = [UInt32: [LineFragmentID: PageContribution]]

    private static func replaceContributions(
        _ id: LineFragmentID,
        origin: CGPoint,
        with pages: [UInt32: [GlyphInstance]],
        in contributions: inout Contributions,
        dirty: inout Set<UInt32>
    ) {
        // Keep removed pages dirty until their old GPU buckets have been retired.
        for page in Array(contributions.keys) where pages[page] == nil {
            guard contributions[page]?.removeValue(forKey: id) != nil else { continue }
            if contributions[page]?.isEmpty == true { contributions.removeValue(forKey: page) }
            dirty.insert(page)
        }
        for (page, instances) in pages {
            contributions[page, default: [:]][id] = PageContribution(origin: origin, instances: instances)
            dirty.insert(page)
        }
    }

    private func markAllContributionPagesDirty() {
        dirtyTextPages.formUnion(textPageContributions.keys)
        dirtyOverlayPages.formUnion(overlayPageContributions.keys)
    }

    /// Full rebuilds replay every contribution through the same ordering and
    /// upload path as incremental edits. Completion handlers retain retired buckets.
    private func writeGlyphPages(
        _ pages: Set<UInt32>,
        contributions: Contributions,
        buckets: inout [UInt32: PageBucket],
        order: inout [UInt32]
    ) -> Bool {
        guard !pages.isEmpty else { return true }
        for page in pages {
            guard let entries = contributions[page], !entries.isEmpty, atlas.pageTexture(id: page) != nil else {
                buckets.removeValue(forKey: page)
                continue
            }
            guard let bucket = buckets[page] ?? makeBucket() else { return false }
            guard bucket.advanceForWrite() else { return false }
            let ordered = entries.sorted { lhs, rhs in
                Self.precedes(lhs.value.origin, lhs.key, rhs.value.origin, rhs.key)
            }
            var instances: [GlyphInstance] = []
            instances.reserveCapacity(ordered.reduce(0) { $0 + $1.value.instances.count })
            for entry in ordered { instances.append(contentsOf: entry.value.instances) }
            guard bucket.current.write(instances) else { return false }
            buckets[page] = bucket
            glyphPageWriteCount += 1
            glyphUploadBytes += instances.count * MemoryLayout<GlyphInstance>.stride
        }
        order = Self.deterministicPageOrder(Array(buckets.keys))
        return true
    }

    static func makePipeline(
        device: MTLDevice,
        library: MTLLibrary,
        vertexFunction: String,
        fragmentFunction: String
    ) -> MTLRenderPipelineState? {
        guard let vertex = library.makeFunction(name: vertexFunction),
              let fragment = library.makeFunction(name: fragmentFunction) else {
            return nil
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        let attachment = descriptor.colorAttachments[0]
        attachment?.pixelFormat = .bgra8Unorm
        attachment?.isBlendingEnabled = true
        attachment?.rgbBlendOperation = .add
        attachment?.alphaBlendOperation = .add
        // Premultiplied source-over.
        attachment?.sourceRGBBlendFactor = .one
        attachment?.sourceAlphaBlendFactor = .one
        attachment?.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment?.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try? device.makeRenderPipelineState(descriptor: descriptor)
    }

    private func rebuildInstanceBuffers() -> Bool {
        guard canAcquireWriteSlots() else { return false }
        // Only GPU completions can change slot availability during this synchronous
        // main-actor pass, and they can only free slots. A failed write here is an
        // allocation failure. Leave all dirty flags set until a complete draw.
        if needsGlyphBufferRebuild {
            if needsFullGlyphRebuild {
                PenumbraSignposts.event("MetalRenderer.fullGlyphRebuild")
                markAllContributionPagesDirty()
                dirtyTextPages.formUnion(textPageBuckets.keys)
                dirtyOverlayPages.formUnion(overlayPageBuckets.keys)
                glyphBufferRebuildCount += 1
            } else {
                PenumbraSignposts.event("MetalRenderer.dirtyPageRebuild")
                dirtyGlyphRebuildCount += 1
            }
            guard writeGlyphPages(dirtyTextPages, contributions: textPageContributions,
                                  buckets: &textPageBuckets, order: &textPageOrder),
                  writeGlyphPages(dirtyOverlayPages, contributions: overlayPageContributions,
                                  buckets: &overlayPageBuckets, order: &overlayPageOrder) else {
                bufferAllocationFailureCount += 1
                return false
            }
            lastInstanceCounts.glyphs = textPageBuckets.values.reduce(0) { $0 + $1.current.count }
                + overlayPageBuckets.values.reduce(0) { $0 + $1.current.count }
        }
        if !dirtyDecorations.isEmpty, !writeDecorationBuffers() {
            bufferAllocationFailureCount += 1
            return false
        }
        PenumbraSignposts.event("MetalRenderer.instanceCount")
        return true
    }

    private func writeDecorationBuffers() -> Bool {
        var underlay = canvasUnderlaySolids
        var overlay: [SolidInstance] = []
        var lines: [DecorationVertex] = []
        var ordered = fragments.compactMap { id, fragment -> (LineFragmentID, CGPoint, MetalDecorationGeometry)? in
            let geometry = fragment.decorations
            guard (dirtyDecorations.contains(.underlay) && !geometry.underlaySolids.isEmpty)
                || (dirtyDecorations.contains(.overlay) && !geometry.overlaySolids.isEmpty)
                || (dirtyDecorations.contains(.lines) && !geometry.underlayTriangles.isEmpty) else { return nil }
            return (id, fragment.frame.origin, geometry)
        }
        ordered.sort { lhs, rhs in
            Self.precedes(lhs.1, lhs.0, rhs.1, rhs.0)
        }
        for (_, _, geometry) in ordered {
            if dirtyDecorations.contains(.underlay) { underlay.append(contentsOf: geometry.underlaySolids) }
            if dirtyDecorations.contains(.overlay) { overlay.append(contentsOf: geometry.overlaySolids) }
            if dirtyDecorations.contains(.lines) { lines.append(contentsOf: geometry.underlayTriangles) }
        }
        guard !dirtyDecorations.contains(.underlay) || underlaySolidBuffer.write(underlay),
              !dirtyDecorations.contains(.overlay) || overlaySolidBuffer.write(overlay),
              !dirtyDecorations.contains(.lines) || underlayLineBuffer.write(lines) else { return false }
        solidBufferRebuildCount += 1
        lastInstanceCounts.solids = underlaySolidBuffer.count + overlaySolidBuffer.count
        return true
    }

    private static func precedes(_ left: CGPoint, _ lhs: LineFragmentID, _ right: CGPoint, _ rhs: LineFragmentID) -> Bool {
        if left.y != right.y { return left.y < right.y }
        if left.x != right.x { return left.x < right.x }
        return lhs.id < rhs.id
    }

    private func recordDrawNanos(_ nanos: UInt64) {
        recentDrawNanos.append(nanos)
        if recentDrawNanos.count > 120 {
            recentDrawNanos.removeFirst(recentDrawNanos.count - 120)
        }
    }

    private func percentile(_ samples: [UInt64], _ fraction: Double) -> Double {
        guard !samples.isEmpty else {
            return 0
        }
        let sorted = samples.sorted()
        let index = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * fraction).rounded())))
        return Double(sorted[index])
    }

    private func pixelAligned(_ instance: GlyphInstance) -> GlyphInstance {
        var aligned = instance
        aligned.origin = MetalProjection.pixelAligned(
            instance.origin,
            canvasFrame: canvasFrame,
            scale: scale
        )
        return aligned
    }

    private func drawGlyphBuckets(
        _ buckets: [UInt32: PageBucket],
        order: [UInt32],
        encoder: MTLRenderCommandEncoder,
        commandBuffer: MTLCommandBuffer,
        uniforms: inout MetalProjectionUniforms
    ) {
        let stride = MemoryLayout<GlyphInstance>.stride
        for pageID in order {
            guard let bucket = buckets[pageID], let texture = atlas.pageTexture(id: pageID) else {
                continue
            }
            let buffer = bucket.current
            guard buffer.primaryCount > 0 || !buffer.overflowBuffers.isEmpty else {
                continue
            }
            bucket.markCurrentInFlight(on: commandBuffer)
            encoder.setRenderPipelineState(atlas.isColorPage(id: pageID) ? colorPipeline : coveragePipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<MetalProjectionUniforms>.stride, index: 1)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.setFragmentSamplerState(sampler, index: 0)
            if buffer.primaryCount > 0 {
                encoder.setVertexBuffer(buffer.metalBuffer, offset: 0, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: buffer.primaryCount)
            }
            for overflow in buffer.overflowBuffers {
                let overflowCount = overflow.length / stride
                guard overflowCount > 0 else {
                    continue
                }
                encoder.setVertexBuffer(overflow, offset: 0, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: overflowCount)
            }
        }
    }

    private func drawSolids(
        _ buffer: DecorationBuffer,
        encoder: MTLRenderCommandEncoder,
        commandBuffer: MTLCommandBuffer,
        uniforms: inout MetalProjectionUniforms
    ) {
        guard buffer.count > 0, let mtlBuffer = buffer.current else {
            return
        }
        buffer.markCurrentInFlight(on: commandBuffer)
        encoder.setRenderPipelineState(solidPipeline)
        encoder.setVertexBuffer(mtlBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<MetalProjectionUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: buffer.count)
    }

    private func drawLines(
        _ buffer: DecorationBuffer,
        encoder: MTLRenderCommandEncoder,
        commandBuffer: MTLCommandBuffer,
        uniforms: inout MetalProjectionUniforms
    ) {
        guard buffer.count > 0, let mtlBuffer = buffer.current else {
            return
        }
        buffer.markCurrentInFlight(on: commandBuffer)
        encoder.setRenderPipelineState(linePipeline)
        encoder.setVertexBuffer(mtlBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<MetalProjectionUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: buffer.count)
    }

    private func makeBucket() -> PageBucket? {
        var buffers: [GlyphInstanceBuffer] = []
        buffers.reserveCapacity(3)
        for _ in 0..<3 {
            guard let buffer = GlyphInstanceBuffer(device: device, allocate: allocate) else {
                return nil
            }
            buffers.append(buffer)
        }
        return PageBucket(buffers: buffers)
    }
}
