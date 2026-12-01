import Foundation

/// Moves a UTF-16 range onto grapheme-cluster boundaries.
///
/// A caret that falls inside a cluster moves to the cluster's start, matching arrow-key
/// movement. A non-empty range expands until both ends are boundaries. An offset that is
/// already a boundary stays put, so a caret between two clusters does not swallow the next one.
enum GraphemeBoundary {
    static func snap(_ range: NSRange, utf16Length: Int, clusterAt: (Int) -> NSRange) -> NSRange {
        guard utf16Length > 0 else {
            return NSRange(location: 0, length: 0)
        }
        let location = min(max(range.location, 0), utf16Length)
        let end = min(max(location + max(range.length, 0), location), utf16Length)
        // Length zero stays a caret: it moves to the cluster start and does not select the cluster.
        if location == end {
            let start = boundary(location, utf16Length: utf16Length, preferEnd: false, clusterAt: clusterAt)
            return NSRange(location: start, length: 0)
        }
        let start = boundary(location, utf16Length: utf16Length, preferEnd: false, clusterAt: clusterAt)
        let snappedEnd = boundary(end, utf16Length: utf16Length, preferEnd: true, clusterAt: clusterAt)
        let lower = min(start, snappedEnd)
        let upper = max(start, snappedEnd)
        return NSRange(location: lower, length: upper - lower)
    }

    private static func boundary(
        _ index: Int,
        utf16Length: Int,
        preferEnd: Bool,
        clusterAt: (Int) -> NSRange
    ) -> Int {
        guard index > 0, index < utf16Length else {
            return min(max(index, 0), utf16Length)
        }
        let cluster = clusterAt(index)
        guard cluster.location != NSNotFound,
              cluster.length > 0,
              cluster.location >= 0,
              cluster.upperBound <= utf16Length,
              index > cluster.location,
              index < cluster.upperBound else {
            return index
        }
        return preferEnd ? cluster.upperBound : cluster.location
    }
}

extension GraphemeBoundary {
    /// Moves the ends of an edit range off the middle of a surrogate pair, and nowhere else.
    ///
    /// Edits use this instead of ``snap(_:utf16Length:clusterAt:)``: a replacement names exact
    /// units (a find match, a language-server edit, a CR to drop from CRLF), and widening it to
    /// whole clusters would delete text it did not match, such as the base letter of a combining
    /// accent. Splitting a surrogate pair is the only edit that corrupts the text, so that is the
    /// only one this prevents. Selections still snap to clusters, so typing never needs it.
    static func snapToScalars(_ range: NSRange, utf16Length: Int, unitsAround: (NSRange) -> String?) -> NSRange {
        let location = min(max(range.location, 0), utf16Length)
        let end = min(max(location + max(range.length, 0), location), utf16Length)
        func splitsPair(_ index: Int) -> Bool {
            guard index > 0, index < utf16Length,
                  let units = unitsAround(NSRange(location: index - 1, length: 2)) else {
                return false
            }
            let pair = Array(units.utf16)
            return pair.count == 2 && UTF16.isLeadSurrogate(pair[0]) && UTF16.isTrailSurrogate(pair[1])
        }
        let start = splitsPair(location) ? location - 1 : location
        let snappedEnd = end == location ? start : (splitsPair(end) ? end + 1 : end)
        return NSRange(location: start, length: snappedEnd - start)
    }
}
