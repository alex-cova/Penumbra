import Foundation

/// Sendable bounded reader for document text that does not require a full UTF-16 copy.
///
/// File-backed snapshots install a reader over the piece tree so EIP services can substring
/// around the cursor or walk the file in chunks without materializing `text`.
public final class TextRangeReader: @unchecked Sendable {
    /// Past this many UTF-16 units a full copy is built for the caller alone and not pinned on
    /// the reader, matching `TextView.maximumSharedMaterializedUnits`.
    public static let maximumCachedUTF16Length = 4_000_000

    public let utf16Length: Int
    private let impl: @Sendable (Int, Int) -> String
    private let lock = NSLock()
    private var cachedFullText: String?

    public init(utf16Length: Int, substring: @escaping @Sendable (Int, Int) -> String) {
        self.utf16Length = utf16Length
        self.impl = substring
    }

    public func substring(utf16Offset: Int, length: Int) -> String {
        let location = max(0, utf16Offset)
        guard location < utf16Length else {
            return ""
        }
        let take = max(0, min(length, utf16Length - location))
        guard take > 0 else {
            return ""
        }
        return impl(location, take)
    }

    /// Full text of this reader, materialized at most once and shared across providers inspecting
    /// the same snapshot. Readers larger than ``maximumCachedUTF16Length`` build without retaining.
    public func fullText() -> String {
        guard utf16Length > 0 else { return "" }
        if utf16Length > Self.maximumCachedUTF16Length {
            return impl(0, utf16Length)
        }
        lock.lock()
        if let cachedFullText {
            lock.unlock()
            return cachedFullText
        }
        lock.unlock()
        let built = impl(0, utf16Length)
        lock.lock()
        if let existing = cachedFullText {
            lock.unlock()
            return existing
        }
        cachedFullText = built
        lock.unlock()
        return built
    }
}
