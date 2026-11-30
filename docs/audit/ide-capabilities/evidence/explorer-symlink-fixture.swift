import Foundation
let fm = FileManager.default
let base = fm.temporaryDirectory.appendingPathComponent("umbra-audit-" + UUID().uuidString, isDirectory: true)
let root = base.appendingPathComponent("project", isDirectory: true)
let outside = base.appendingPathComponent("outside", isDirectory: true)
try fm.createDirectory(at: root, withIntermediateDirectories: true)
try fm.createDirectory(at: outside, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: base) }
let link = root.appendingPathComponent("link")
try fm.createSymbolicLink(at: link, withDestinationURL: outside)
let target = try IDEFileOperations(rootURL: root).createFile(in: link, name: "audit-only.txt")
print("Returned path:", target.path)
print("Created outside project:", fm.fileExists(atPath: outside.appendingPathComponent("audit-only.txt").path))
