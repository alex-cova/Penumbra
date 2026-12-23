import Darwin
import Foundation

/// A process of this user that the Swift debugger could attach to.
struct IDEProcessInfo: Equatable, Sendable {
    let processID: Int32
    let path: String

    var name: String { (path as NSString).lastPathComponent }
}

enum IDEProcessList {
    /// This user's processes, newest first, without Umbra itself. Other users' processes and
    /// those whose path cannot be read are left out: they cannot be attached to either.
    static func current() -> [IDEProcessInfo] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var ids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = proc_listallpids(&ids, Int32(ids.count * MemoryLayout<pid_t>.stride))
        guard filled > 0 else { return [] }
        return ids.prefix(Int(filled)).sorted(by: >).compactMap(info)
    }

    private static func info(_ processID: pid_t) -> IDEProcessInfo? {
        guard processID > 0, processID != getpid() else { return nil }
        var details = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.stride)
        guard proc_pidinfo(processID, PROC_PIDT_SHORTBSDINFO, 0, &details, size) == size,
              details.pbsi_uid == getuid() else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(processID, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let path = String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return IDEProcessInfo(processID: processID, path: path)
    }
}
