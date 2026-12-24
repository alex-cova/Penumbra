import Foundation
@preconcurrency import AppKit

final class LineMovementController {
    var lineManager: LineManager
    var stringView: StringView
    let lineControllerStorage: LineControllerStorage
    weak var foldingModel: FoldingModel?

    init(lineManager: LineManager, stringView: StringView, lineControllerStorage: LineControllerStorage) {
        self.lineManager = lineManager
        self.stringView = stringView
        self.lineControllerStorage = lineControllerStorage
    }

    /// Goal x: where a caret was across its line fragment before a run of vertical moves, keyed by where the last
    /// move left it. A move up or down from a caret that is still where the previous move put it aims for that x
    /// instead of its current one, so passing through a short line does not lose it, and tabs and wide glyphs line
    /// up. A caret anywhere else (moved sideways, clicked, edited) starts again from its own x.
    private var goals: [Int: CGFloat] = [:]
    private var pendingGoals: [Int: CGFloat] = [:]

    /// Call when the text or its layout changes: an x measured before means nothing after.
    func forgetGoals() {
        goals.removeAll()
    }

    /// The goal x of a caret that is still where a vertical move left it.
    func goal(at location: Int) -> CGFloat? {
        goals[location]
    }

    /// Records the goals of moves made elsewhere (Page Up and Page Down).
    func setGoals(_ goals: [Int: CGFloat]) {
        self.goals = goals
    }

    /// Call before a batch of vertical moves (one per caret) with the carets' current active locations; keeps
    /// the goals of the carets that have not moved since.
    func beginVerticalMoves(from carets: [Int]) {
        let live = Set(carets)
        goals = goals.filter { live.contains($0.key) }
        pendingGoals = [:]
    }

    /// Call after the batch: the results of these moves become the goals of the next one.
    func endVerticalMoves() {
        goals = pendingGoals
        pendingGoals = [:]
    }

    func location(from location: Int, in direction: EditorTextLayoutDirection, offset: Int) -> Int? {
        let newLocation: Int?
        switch direction {
        case .left:
            newLocation = locationForMoving(fromLocation: location, by: offset * -1)
        case .right:
            newLocation = locationForMoving(fromLocation: location, by: offset)
        case .up:
            newLocation = startOfComposedCharacterSequence(containing: locationForMoving(lineOffset: offset * -1, fromLineContainingCharacterAt: location))
            recordGoal(from: location, to: newLocation)
        case .down:
            newLocation = startOfComposedCharacterSequence(containing: locationForMoving(lineOffset: offset, fromLineContainingCharacterAt: location))
            recordGoal(from: location, to: newLocation)
        @unknown default:
            newLocation = nil
        }
        if let newLocation = newLocation, newLocation >= 0 && newLocation <= stringView.length {
            return newLocation
        } else {
            return nil
        }
    }

    /// The caret location closest to `x` in the fragment of `row` at `y`, both without the text container's
    /// insets. For Page Up and Page Down, whose target can be any fragment of a wrapped line.
    func location(closestToX x: CGFloat, y: CGFloat, inLineAtRow row: Int) -> Int {
        let line = lineManager.line(atRow: row)
        let lineController = typesetLineController(for: line, toLocation: line.data.totalLength)
        guard let fragment = lineController.lineFragment(closestTo: CGPoint(x: x, y: y - line.yPosition)) else {
            return line.location
        }
        return location(closestToX: x, inLineFragmentAt: fragment.index, of: line)
    }
}

private extension LineMovementController {
    /// Vertical moves keep the UTF-16 column, which can fall inside a grapheme cluster or between
    /// the halves of a surrogate pair; a caret there splits the character on the next edit.
    private func startOfComposedCharacterSequence(containing location: Int) -> Int {
        guard location > 0 && location < stringView.length else {
            return location
        }
        let range = stringView.rangeOfComposedCharacterSequence(at: location)
        return location > range.location && location < range.location + range.length ? range.location : location
    }

    private func locationForMoving(fromLocation location: Int, by offset: Int) -> Int {
        let naiveNewLocation = location + offset
        guard naiveNewLocation >= 0 && naiveNewLocation <= stringView.length else {
            return location
        }
        // Skip over an entire folded (hidden) region in one step, the same way real editors treat
        // a collapsed fold as a single atomic unit for arrow-key movement, rather than letting the
        // caret tunnel through its individually-hidden characters one grapheme at a time.
        if let foldingModel,
           let hiddenLine = lineManager.line(containingCharacterAt: naiveNewLocation),
           foldingModel.isLineHidden(hiddenLine.id),
           let fold = foldingModel.collapsedFold(hidingLineID: hiddenLine.id) {
            if offset < 0 {
                let headerLine = lineManager.line(atRow: fold.lineRange.lowerBound)
                return headerLine.location + headerLine.data.length
            } else {
                let afterRow = fold.lineRange.upperBound + 1
                if afterRow < lineManager.lineCount {
                    return lineManager.line(atRow: afterRow).location
                } else {
                    return stringView.length
                }
            }
        }
        guard naiveNewLocation > 0 && naiveNewLocation < stringView.length else {
            return naiveNewLocation
        }
        let range = stringView.rangeOfComposedCharacterSequence(at: naiveNewLocation)
        guard naiveNewLocation > range.location && naiveNewLocation < range.location + range.length else {
            return naiveNewLocation
        }
        if offset < 0 {
            return location - range.length
        } else {
            return location + range.length
        }
    }

    private func recordGoal(from location: Int, to newLocation: Int?) {
        guard let newLocation, let goal = goals[location] ?? fragmentX(at: location) else { return }
        pendingGoals[newLocation] = goal
    }

    /// The x of a caret at `location` within its line fragment.
    private func fragmentX(at location: Int) -> CGFloat? {
        guard let line = lineManager.line(containingCharacterAt: location) else { return nil }
        let localLocation = max(min(location - line.location, line.data.totalLength), 0)
        let lineController = typesetLineController(for: line, toLocation: localLocation)
        guard let fragment = lineController.lineFragmentNode(containingCharacterAt: localLocation)?.data.lineFragment else { return nil }
        return lineController.caretX(in: fragment, atLocalOffset: min(localLocation, line.data.length), beforeInlayHint: false)
    }

    private func locationForMoving(lineOffset: Int, fromLineContainingCharacterAt location: Int) -> Int {
        guard let line = lineManager.line(containingCharacterAt: location) else {
            return location
        }
        let localLocation = max(min(location - line.location, line.data.totalLength), 0)
        let lineController = typesetLineController(for: line, toLocation: localLocation)
        guard let fragmentNode = lineController.lineFragmentNode(containingCharacterAt: localLocation),
              let x = goals[location] ?? fragmentX(at: location) else {
            return location
        }
        if lineOffset < 0 {
            return locationForMovingUpwards(lineOffset: -lineOffset, toX: x, inLineFragmentAt: fragmentNode.index, of: line)
        } else if lineOffset > 0 {
            return locationForMovingDownwards(lineOffset: lineOffset, toX: x, inLineFragmentAt: fragmentNode.index, of: line)
        } else {
            return location
        }
    }

    /// The caret location closest to `x` in one fragment of `line`. In a wrapped line the end of a fragment is
    /// drawn as the start of the next, so a caret aimed past the end stops before the fragment's last character.
    private func location(closestToX x: CGFloat, inLineFragmentAt index: Int, of line: DocumentLineNode) -> Int {
        let lineController = typesetLineController(for: line, toLocation: line.data.totalLength)
        guard let fragment = lineController.lineFragmentNode(atIndex: index).data.lineFragment else {
            return line.location
        }
        let location = lineController.closestIndex(toX: x, in: fragment)
        let end = line.location + fragment.range.upperBound
        guard index < lineController.numberOfLineFragments - 1, location >= end, fragment.range.length > 0 else {
            return min(location, line.location + line.data.length)
        }
        return stringView.rangeOfComposedCharacterSequence(at: end - 1).location
    }

    private func locationForMovingUpwards(lineOffset: Int,
                                          toX x: CGFloat,
                                          inLineFragmentAt lineFragmentIndex: Int,
                                          of line: DocumentLineNode) -> Int {
        let takeLineCount = min(lineFragmentIndex, lineOffset)
        let remainingLineOffset = lineOffset - takeLineCount
        guard remainingLineOffset > 0 else {
            return location(closestToX: x, inLineFragmentAt: lineFragmentIndex - takeLineCount, of: line)
        }
        let lineIndex = line.index
        guard lineIndex > 0 else {
            // We've reached the beginning of the document so we move to the first character.
            return 0
        }
        var previousLine = lineManager.line(atRow: lineIndex - 1)
        while let foldingModel, foldingModel.isLineHidden(previousLine.id), previousLine.index > 0 {
            previousLine = lineManager.line(atRow: previousLine.index - 1)
        }
        let numberOfLineFragments = numberOfLineFragments(in: previousLine)
        let newLineFragmentIndex = numberOfLineFragments - 1
        return locationForMovingUpwards(lineOffset: remainingLineOffset - 1,
                                        toX: x,
                                        inLineFragmentAt: newLineFragmentIndex,
                                        of: previousLine)
    }

    private func locationForMovingDownwards(lineOffset: Int,
                                            toX x: CGFloat,
                                            inLineFragmentAt lineFragmentIndex: Int,
                                            of line: DocumentLineNode) -> Int {
        let numberOfLineFragments = numberOfLineFragments(in: line)
        let takeLineCount = min(numberOfLineFragments - lineFragmentIndex - 1, lineOffset)
        let remainingLineOffset = lineOffset - takeLineCount
        guard remainingLineOffset > 0 else {
            return location(closestToX: x, inLineFragmentAt: lineFragmentIndex + takeLineCount, of: line)
        }
        let lineIndex = line.index
        guard lineIndex < lineManager.lineCount - 1 else {
            // We've reached the end of the document so we move to the last character.
            return line.location + line.data.totalLength
        }
        var nextLine = lineManager.line(atRow: lineIndex + 1)
        while let foldingModel, foldingModel.isLineHidden(nextLine.id), nextLine.index < lineManager.lineCount - 1 {
            nextLine = lineManager.line(atRow: nextLine.index + 1)
        }
        return locationForMovingDownwards(lineOffset: remainingLineOffset - 1, toX: x, inLineFragmentAt: 0, of: nextLine)
    }

    private func numberOfLineFragments(in line: DocumentLineNode) -> Int {
        typesetLineController(for: line, toLocation: line.data.totalLength).numberOfLineFragments
    }

    /// The controller for `line`, typeset through line-local `location`. Layout evicts controllers
    /// far from the viewport (`LineControllerStorage.evictLineControllers`), and lines outside the
    /// laid-out band were never typeset, so a caret line or a line moved into may need laying out
    /// here; an untypeset controller reports no line fragments.
    private func typesetLineController(for line: DocumentLineNode, toLocation location: Int) -> LineController {
        let lineController = lineControllerStorage.getOrCreateLineController(for: line)
        // A new controller reports finished typesetting with no fragments until it's prepared.
        if lineController.numberOfLineFragments == 0 || !lineController.isFinishedTypesetting {
            lineController.prepareToDisplayString(toLocation: location, syntaxHighlightAsynchronously: true)
        }
        return lineController
    }
}
