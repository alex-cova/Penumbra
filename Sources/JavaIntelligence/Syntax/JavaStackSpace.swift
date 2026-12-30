import Darwin

/// Whether the current thread has stack left, for code that recurses over a syntax tree. Deeply nested source (a long
/// concatenation, an `else if` ladder) can outgrow any stack; stopping loses one result, overflowing loses the process.
enum JavaStackSpace {
    static func hasRoom(_ bytes: Int = 96 * 1_024) -> Bool {
        let thread = pthread_self()
        let base = UInt(bitPattern: pthread_get_stackaddr_np(thread))
        let size = UInt(pthread_get_stacksize_np(thread))
        var marker: UInt8 = 0
        let here = withUnsafeMutablePointer(to: &marker) { UInt(bitPattern: $0) }
        return here > base - size + UInt(bytes)
    }
}
