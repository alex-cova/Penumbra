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

    /// Goal column: the column a caret had before a run of vertical moves, keyed by where the last move left it.
    /// A move up or down from a caret that is still where the previous move put it uses that column instead of
    /// the column it is at now, so passing through a short line does not lose it. A caret anywhere else (moved
    /// sideways, clicked, edited) starts again from its own column. The columns are UTF-16 offsets within the
    /// line fragment, like the movement itself.
    private var goalColumns: [Int: Int] = [:]
    private var pendingGoalColumns: [Int: Int] = [:]

    /// Call before a batch of vertical moves (one per caret) with the carets' current active locations; keeps
    /// the goals of the carets that have not moved since.
    func beginVerticalMoves(from carets: [Int]) {
        let live = Set(carets)
        goalColumns = goalColumns.filter { live.contains($0.key) }
        pendingGoalColumns = [:]
    }

    /// Call after the batch: the results of these moves become the goals of the next one.
    func endVerticalMoves() {
        goalColumns = pendingGoalColumns
        pendingGoalColumns = [:]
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
        guard let newLocation, let goal = goalColumns[location] ?? fragmentColumn(at: location) else { return }
        pendingGoalColumns[newLocation] = goal
    }

    /// The offset of `location` within its line fragment.
    private func fragmentColumn(at location: Int) -> Int? {
        guard let line = lineManager.line(containingCharacterAt: location) else { return nil }
        let lineLocalLocation = max(min(location - line.location, line.data.totalLength), 0)
        let lineController = typesetLineController(for: line, toLocation: lineLocalLocation)
        guard let node = lineController.lineFragmentNode(containingCharacterAt: lineLocalLocation) else { return nil }
        return lineLocalLocation - node.location
    }

    private func locationForMoving(lineOffset: Int, fromLineContainingCharacterAt location: Int) -> Int {
        guard let line = lineManager.line(containingCharacterAt: location) else {
            return location
        }
        let lineLocalLocation = max(min(location - line.location, line.data.totalLength), 0)
        let lineController = typesetLineController(for: line, toLocation: lineLocalLocation)
        guard let lineFragmentNode = lineController.lineFragmentNode(containingCharacterAt: lineLocalLocation) else {
            return location
        }
        let lineFragmentLocalLocation = goalColumns[location] ?? (lineLocalLocation - lineFragmentNode.location)
        return locationForMoving(lineOffset: lineOffset, fromLocation: lineFragmentLocalLocation, inLineFragmentAt: lineFragmentNode.index, of: line)
    }

    private func locationForMoving(lineOffset: Int,
                                   fromLocation location: Int,
                                   inLineFragmentAt lineFragmentIndex: Int,
                                   of line: DocumentLineNode) -> Int {
        if lineOffset < 0 {
            return locationForMovingUpwards(lineOffset: abs(lineOffset), fromLocation: location, inLineFragmentAt: lineFragmentIndex, of: line)
        } else if lineOffset > 0 {
            return locationForMovingDownwards(lineOffset: lineOffset, fromLocation: location, inLineFragmentAt: lineFragmentIndex, of: line)
        } else {
            // lineOffset is 0 so we shouldn't change the line
            let lineController = typesetLineController(for: line, toLocation: line.data.totalLength)
            let destinationLineFragmentNode = lineController.lineFragmentNode(atIndex: lineFragmentIndex)
            let lineLocation = line.location
            let preferredLocation = lineLocation + destinationLineFragmentNode.location + location
            let lineFragmentMaximumLocation = lineLocation + destinationLineFragmentNode.location + destinationLineFragmentNode.value
            let lineMaximumLocation = lineLocation + line.data.length
            let maximumLocation = min(lineFragmentMaximumLocation, lineMaximumLocation)
            return min(preferredLocation, maximumLocation)
        }
    }

    private func locationForMovingUpwards(lineOffset: Int,
                                          fromLocation location: Int,
                                          inLineFragmentAt lineFragmentIndex: Int,
                                          of line: DocumentLineNode) -> Int {
        let takeLineCount = min(lineFragmentIndex, lineOffset)
        let remainingLineOffset = lineOffset - takeLineCount
        guard remainingLineOffset > 0 else {
            return locationForMoving(lineOffset: 0, fromLocation: location, inLineFragmentAt: lineFragmentIndex - takeLineCount, of: line)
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
                                        fromLocation: location,
                                        inLineFragmentAt: newLineFragmentIndex,
                                        of: previousLine)
    }

    private func locationForMovingDownwards(lineOffset: Int,
                                            fromLocation location: Int,
                                            inLineFragmentAt lineFragmentIndex: Int,
                                            of line: DocumentLineNode) -> Int {
        let numberOfLineFragments = numberOfLineFragments(in: line)
        let takeLineCount = min(numberOfLineFragments - lineFragmentIndex - 1, lineOffset)
        let remainingLineOffset = lineOffset - takeLineCount
        guard remainingLineOffset > 0 else {
            return locationForMoving(lineOffset: 0, fromLocation: location, inLineFragmentAt: lineFragmentIndex + takeLineCount, of: line)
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
        return locationForMovingDownwards(lineOffset: remainingLineOffset - 1, fromLocation: location, inLineFragmentAt: 0, of: nextLine)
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
