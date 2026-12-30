import Foundation

/// A dependency jar's JPMS identity: from its `module-info.class`, its manifest's
/// `Automatic-Module-Name`, or the jar's file name (the automatic module rule, simplified).
/// Used by `import module M;` (JEP 511) so a module import can name a library module, not only
/// a JDK one.
struct JavaJarModuleDescriptor: Sendable, Equatable {
    let name: String
    /// Modules this jar's module requires transitively.
    let requiresTransitive: [String]
    /// Exported packages, or `nil` for an automatic module (which exports every package).
    let exports: Set<String>?
}

enum JavaJarModuleCatalog {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: JavaJarModuleDescriptor?] = [:]

    static func descriptor(for jarURL: URL) -> JavaJarModuleDescriptor? {
        let key = jarURL.standardizedFileURL.path
        lock.lock()
        if let cached = cache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let found = read(jarURL)
        lock.lock()
        cache[key] = found
        lock.unlock()
        return found
    }

    private static func read(_ jarURL: URL) -> JavaJarModuleDescriptor? {
        guard let archive = try? ZipArchive(url: jarURL) else { return nil }
        // A named module has module-info.class at the root.
        if let infoEntry = archive.entriesByName["module-info.class"],
           let data = try? archive.data(for: infoEntry),
           let info = try? ClassFileReader.moduleInfo(ofModuleInfo: data) {
            return JavaJarModuleDescriptor(
                name: info.name, requiresTransitive: info.requiresTransitive, exports: info.exports
            )
        }
        // An automatic module can name itself in the manifest.
        if let manifestEntry = archive.entriesByName["META-INF/MANIFEST.MF"],
           let data = try? archive.data(for: manifestEntry),
           let manifest = String(data: data, encoding: .utf8),
           let name = automaticName(inManifest: manifest) {
            return JavaJarModuleDescriptor(name: name, requiresTransitive: [], exports: nil)
        }
        // Otherwise the jar's file name derives the automatic module name.
        let file = jarURL.deletingPathExtension().lastPathComponent
        return JavaJarModuleDescriptor(
            name: automaticName(fromFileName: file), requiresTransitive: [], exports: nil
        )
    }

    private static func automaticName(inManifest manifest: String) -> String? {
        for line in manifest.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix("automatic-module-name:") else { continue }
            let value = trimmed.dropFirst("automatic-module-name:".count).trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
        return nil
    }

    static func automaticName(fromFileName fileName: String) -> String {
        // Version suffix: the first `-` followed by a digit (e.g. guava-33.0.0).
        var base = fileName
        if let dash = base.range(of: #"-\d"#, options: .regularExpression) {
            base = String(base[..<dash.lowerBound])
        }
        var result = ""
        var lastWasDot = true
        for scalar in base.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                result.unicodeScalars.append(scalar)
                lastWasDot = false
            } else if !lastWasDot {
                result.append(".")
                lastWasDot = true
            }
        }
        while result.hasSuffix(".") { result.removeLast() }
        if let first = result.unicodeScalars.first, CharacterSet.decimalDigits.contains(first) {
            result = "_" + result
        }
        return result.isEmpty ? "_" : result
    }
}
