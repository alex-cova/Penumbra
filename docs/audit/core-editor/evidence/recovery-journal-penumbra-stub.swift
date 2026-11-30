// Minimal stand-in for Penumbra, used only to compile the production recovery journal in isolation.
import Foundation
public let auditExportStarted = DispatchSemaphore(value: 0)
public let auditExportContinue = DispatchSemaphore(value: 0)
public struct DocumentTextExport: Sendable {
    public let block: Bool
    public init(block: Bool = false) { self.block = block }
    public func materializeUTF16Text() -> String {
        if block { auditExportStarted.signal(); auditExportContinue.wait() }
        return "discarded unsaved text\n"
    }
}
