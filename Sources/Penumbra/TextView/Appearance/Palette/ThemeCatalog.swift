import Foundation
import os

/// The syntax themes: the ones shipped with Penumbra and any a host loads from a folder.
///
/// The shipped themes are JSON files in the library's resources (`Resources/Themes`, format in
/// ``ThemePalette``'s `Codable` conformance). `hextech-light` is the default light palette;
/// `armada-dark` is the default dark palette. The rest are ported from Runestone's original example
/// themes or well-known published schemes (Solarized, Dracula, Nord, GitHub, Monokai). Armada Dark is
/// ported from a JetBrains `.icls` scheme; Hextech Dark remains available as an alternate dark theme.
///
/// A host adds its own with ``load(contentsOf:)``; the library never looks for a folder by itself.
public enum ThemeCatalog {
    public static let defaultLightID = "hextech-light"
    public static let defaultDarkID = "armada-dark"

    /// The shipped themes, in the order they are listed. Each is `Resources/Themes/<id>.json`.
    static let bundledIDs = [
        "hextech-light", "hextech-dark",
        "tomorrow", "tomorrow-night", "one-dark",
        "solarized-light", "solarized-dark",
        "dracula", "nord",
        "github-light", "github-dark",
        "monokai",
        "armada-dark"
    ]

    /// Theme files larger than this are refused rather than read.
    static let maximumFileSize = 256 * 1024

    /// A theme file that could not be loaded.
    public struct ThemeLoadError: Error, Sendable, CustomStringConvertible {
        public let file: URL
        public let reason: String

        public var description: String { "\(file.lastPathComponent): \(reason)" }
    }

    /// `nil` until something is loaded on top of the shipped themes.
    private static let loaded = OSAllocatedUnfairLock<[ThemePalette]?>(initialState: nil)

    private static let bundled: [ThemePalette] = bundledIDs.compactMap { id in
        guard let url = Bundle.module.url(forResource: id, withExtension: "json", subdirectory: "Themes"),
              case .success(let palette) = read(url)
        else {
            Logger(subsystem: "Penumbra", category: "ThemeCatalog")
                .error("Missing or unreadable bundled theme \(id, privacy: .public)")
            return nil
        }
        return palette
    }

    /// Every available theme: the shipped ones, then those a host loaded.
    public static var all: [ThemePalette] {
        loaded.withLock { $0 } ?? bundled
    }

    /// Looks up a palette by ID, falling back to the default palette for `fallbackDark`
    /// when the ID is unknown (e.g. a theme removed in a later build).
    public static func palette(id: String, fallbackDark: Bool) -> ThemePalette {
        let palettes = all
        let fallbackID = fallbackDark ? defaultDarkID : defaultLightID
        return palettes.first { $0.id == id }
            ?? palettes.first { $0.id == fallbackID }
            ?? lastResortPalette(isDark: fallbackDark)
    }

    /// All palettes, with those suited to `isDark` listed first. Every palette is still
    /// included for either appearance — nothing is unreachable.
    public static func palettes(preferring isDark: Bool) -> [ThemePalette] {
        let palettes = all
        return palettes.filter { $0.isDark == isDark } + palettes.filter { $0.isDark != isDark }
    }

    /// Adds the `*.json` themes in `directory`, in file name order. A theme with the id of one
    /// already in the catalog replaces it in place; the rest are appended. A missing folder adds
    /// nothing. Returns the files that could not be loaded.
    @discardableResult
    public static func load(contentsOf directory: URL) -> [ThemeLoadError] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        )) ?? []

        var added: [ThemePalette] = []
        var errors: [ThemeLoadError] = []
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where file.pathExtension.lowercased() == "json" {
            switch read(file) {
            case .success(let palette): added.append(palette)
            case .failure(let error): errors.append(error)
            }
        }
        guard !added.isEmpty else { return errors }

        let shipped = bundled
        loaded.withLock { [added] current in
            var palettes = current ?? shipped
            for palette in added {
                if let index = palettes.firstIndex(where: { $0.id == palette.id }) {
                    palettes[index] = palette
                } else {
                    palettes.append(palette)
                }
            }
            current = palettes
        }
        return errors
    }

    /// Drops everything ``load(contentsOf:)`` added.
    public static func resetToBundled() {
        loaded.withLock { $0 = nil }
    }

    private static func read(_ file: URL) -> Result<ThemePalette, ThemeLoadError> {
        func failure(_ reason: String) -> Result<ThemePalette, ThemeLoadError> {
            .failure(ThemeLoadError(file: file, reason: reason))
        }
        do {
            let resolved = file.resolvingSymlinksInPath()
            let values = try resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else { return failure("not a file") }
            guard (values.fileSize ?? 0) <= maximumFileSize else { return failure("file is too large") }
            return .success(try JSONDecoder().decode(ThemePalette.self, from: Data(contentsOf: resolved)))
        } catch let error as DecodingError {
            return failure(describe(error))
        } catch {
            return failure(error.localizedDescription)
        }
    }

    private static func describe(_ error: DecodingError) -> String {
        switch error {
        case .keyNotFound(let key, _):
            return "missing \"\(key.stringValue)\""
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            guard let key = context.codingPath.last?.stringValue else { return context.debugDescription }
            return "\"\(key)\": \(context.debugDescription)"
        @unknown default:
            return "unreadable"
        }
    }

    /// Only reached when the resource bundle is damaged, so the editor never comes up uncoloured.
    private static func lastResortPalette(isDark: Bool) -> ThemePalette {
        let background: UInt32 = isDark ? 0x1E1E1E : 0xFFFFFF
        let text: UInt32 = isDark ? 0xE6E6E6 : 0x1A1A1A
        let comment: UInt32 = 0x808080
        let defaults = ThemePalette.Defaults(isDark: isDark, background: background, text: text, comment: comment)
        return ThemePalette(
            id: isDark ? defaultDarkID : defaultLightID, name: "Default", isDark: isDark,
            background: background, text: text,
            gutterBackground: defaults.gutterBackground, gutterHairline: defaults.gutterHairline,
            lineNumber: defaults.lineNumber,
            selectedLineBackground: defaults.selectedLineBackground,
            selectedLinesLineNumber: defaults.selectedLinesLineNumber,
            selectedLinesGutterBackground: defaults.selectedLinesGutterBackground,
            invisibleCharacters: defaults.invisibleCharacters,
            pageGuideHairline: defaults.pageGuideHairline, pageGuideBackground: defaults.selectedLineBackground,
            markedTextBackground: defaults.markedTextBackground,
            comment: comment, constant: text, type: text, function: text,
            keyword: isDark ? 0xFC6C85 : 0x9B229C, number: text, property: text,
            string: isDark ? 0xFC9A5D : 0xA31515, variableBuiltin: text, punctuation: defaults.punctuation
        )
    }
}
