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
