import AppKit
import Darwin
import Penumbra
import XCTest

enum Fixtures {
    static let auditDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // AuditProbes
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // probes
        .deletingLastPathComponent() // audit
    static let directory = auditDirectory.appendingPathComponent("fixtures")

    static func url(_ name: String) -> URL {
        directory.appendingPathComponent(name)
    }

    /// A private copy in a fresh temp folder, so probes never touch the fixtures.
    static func scratchCopy(of name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("audit-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent(URL(fileURLWithPath: name).lastPathComponent)
        try FileManager.default.copyItem(at: url(name), to: destination)
        return destination
    }
}

func probe(_ name: String, _ message: String) {
    print("PROBE \(name): \(message)")
}

@MainActor
func makeWindowedTextView(
    origin: CGPoint = CGPoint(x: 300, y: 200),
    size: CGSize = CGSize(width: 1000, height: 760),
    umbraDefaults: Bool = false
) -> (NSWindow, TextView) {
    let window = NSWindow(
        contentRect: CGRect(origin: origin, size: size),
        styleMask: [.titled, .resizable],
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    let textView = TextView(frame: CGRect(origin: .zero, size: size))
    textView.isEditable = true
    textView.isSelectable = true
    if umbraDefaults {
        textView.showLineNumbers = true
        textView.isLineFoldingEnabled = true
        textView.showMinimap = true
        textView.showMethodSeparators = true
        textView.showsStickyLines = true
        textView.isMetalRenderingEnabled = true
    }
    window.contentView = textView
    window.makeKeyAndOrderFront(nil)
    return (window, textView)
}

@MainActor
func install(_ text: String, in textView: TextView) {
    textView.setState(TextViewState(text: text, theme: DefaultTheme()))
    textView.layoutIfNeeded()
    _ = textView.focusTextInput()
}

@MainActor
func keyEvent(
    keyCode: UInt16,
    characters: String = "",
    ignoringModifiers: String? = nil,
    flags: NSEvent.ModifierFlags = [],
    window: NSWindow?
) -> NSEvent {
    NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: flags,
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window?.windowNumber ?? 0,
        context: nil,
        characters: characters,
        charactersIgnoringModifiers: ignoringModifiers ?? characters,
        isARepeat: false,
        keyCode: keyCode
    )!
}

@MainActor
func send(
    _ keyCode: UInt16,
    _ characters: String = "",
    ignoring: String? = nil,
    flags: NSEvent.ModifierFlags = [],
    to textView: TextView
) {
    let event = keyEvent(
        keyCode: keyCode, characters: characters, ignoringModifiers: ignoring, flags: flags, window: textView.window
    )
    textView.window?.sendEvent(event)
}

func pump(_ seconds: TimeInterval = 0.02) {
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

/// UTF-16 offsets that start or end an extended grapheme cluster.
func graphemeBoundaries(of text: String) -> Set<Int> {
    var result: Set<Int> = [0]
    var offset = 0
    for character in text {
        offset += character.utf16.count
        result.insert(offset)
    }
    return result
}

func hasLoneSurrogate(_ text: String) -> Bool {
    let units = Array(text.utf16)
    var index = 0
    while index < units.count {
        let unit = units[index]
        if UTF16.isLeadSurrogate(unit) {
            if index + 1 >= units.count || !UTF16.isTrailSurrogate(units[index + 1]) { return true }
            index += 2
            continue
        }
        if UTF16.isTrailSurrogate(unit) { return true }
        index += 1
    }
    return false
}

/// Physical footprint (what Activity Monitor's "Memory" column shows), in bytes.
func physicalFootprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : 0
}

func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

func milliseconds(since start: UInt64) -> Double {
    Double(now() &- start) / 1_000_000
}

struct Stats {
    let samples: [Double]
    var sorted: [Double] { samples.sorted() }
    func percentile(_ p: Double) -> Double {
        let values = sorted
        guard !values.isEmpty else { return .nan }
        let index = Swift.min(values.count - 1, Swift.max(0, Int((p / 100) * Double(values.count - 1) + 0.5)))
        return values[index]
    }
    var maximum: Double { samples.max() ?? .nan }
    var mean: Double { samples.isEmpty ? .nan : samples.reduce(0, +) / Double(samples.count) }
    var summary: String {
        String(format: "n=%d p50=%.2fms p95=%.2fms max=%.2fms mean=%.2fms", samples.count, percentile(50), percentile(95), maximum, mean)
    }
}

enum Keys {
    static let a: UInt16 = 0x00
    static let b: UInt16 = 0x0B
    static let d: UInt16 = 0x02
    static let e: UInt16 = 0x0E
    static let f: UInt16 = 0x03
    static let h: UInt16 = 0x04
    static let k: UInt16 = 0x28
    static let n: UInt16 = 0x2D
    static let p: UInt16 = 0x23
    static let t: UInt16 = 0x11
    static let x: UInt16 = 0x07
    static let y: UInt16 = 0x10
    static let z: UInt16 = 0x06
    static let returnKey: UInt16 = 0x24
    static let delete: UInt16 = 0x33
    static let left: UInt16 = 0x7B
    static let right: UInt16 = 0x7C
    static let down: UInt16 = 0x7D
    static let up: UInt16 = 0x7E
}
