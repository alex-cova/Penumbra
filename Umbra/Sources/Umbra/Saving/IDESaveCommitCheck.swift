import Foundation
import os

/// The file stopped being what the save was allowed to replace while the save was on its way:
/// written, created, deleted or renamed by something else. Nothing was written.
struct IDEDiskChangedDuringSave: Error {}

/// The last look at the disk before a save replaces a file. The conflict question is answered
/// before the actions on save run and the text is written, which can take seconds; whatever another
/// program does in between would be overwritten unseen. It runs on the writer's thread, and also
/// keeps the snapshot of the bytes about to be written: read from the file afterwards, they could
/// already be someone else's.
final class IDESaveCommitCheck: Sendable {
    /// What the disk held when the save was allowed. Nil when there was no file.
    private let expected: DiskSnapshot?
    private let staged = OSAllocatedUnfairLock<DiskSnapshot?>(initialState: nil)

    /// What the save wrote, once it has landed.
    var written: DiskSnapshot? { staged.withLock { $0 } }

    init(expected: DiskSnapshot?) {
        self.expected = expected
    }

    @Sendable func check(staged url: URL, destination: URL) throws {
        let current = DiskSnapshot.captureNow(url: destination)
        switch (expected, current) {
        case (nil, nil):
            break
        case let (expected?, current?) where expected.sameContent(as: current):
            break
        default:
            throw IDEDiskChangedDuringSave()
        }
        let snapshot = DiskSnapshot.captureNow(url: url)
        staged.withLock { $0 = snapshot }
    }
}
