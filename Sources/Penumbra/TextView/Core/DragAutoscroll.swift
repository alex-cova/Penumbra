import Foundation

/// How far to scroll per tick while a mouse drag selects text and the pointer is outside the viewport.
enum DragAutoscroll {
    /// Timer period (60 Hz).
    static let interval: TimeInterval = 1.0 / 60.0
    static let maximumStep: CGFloat = 40

    /// Points to scroll this tick: 0 while the pointer is inside `minY...maxY`, otherwise a step in the pointer's
    /// direction that grows with its distance past the edge (2 points just outside, capped at ``maximumStep``).
    static func delta(pointerY: CGFloat, minY: CGFloat, maxY: CGFloat) -> CGFloat {
        if pointerY < minY {
            return -step(forDistance: minY - pointerY)
        }
        if pointerY > maxY {
            return step(forDistance: pointerY - maxY)
        }
        return 0
    }

    private static func step(forDistance distance: CGFloat) -> CGFloat {
        min(2 + distance * 0.3, maximumStep)
    }
}
