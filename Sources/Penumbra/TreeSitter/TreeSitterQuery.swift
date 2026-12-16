import Foundation
import TreeSitter

enum TreeSitterQueryError: Error {
    case syntax(offset: UInt32)
    case nodeType(offset: UInt32)
    case field(offset: UInt32)
    case capture(offset: UInt32)
    case structure(offset: UInt32)
    case unknown
}

final class TreeSitterQuery {
    // Only this immutable metadata travels with captures. It does not retain a parser or syntax tree.
    final class CaptureCatalog: Sendable {
        let language: String?
        let names: [String]
        let componentCounts: [Int]

        init(language: String?, names: [String]) {
            self.language = language
            self.names = names
            componentCounts = names.map { $0.split(separator: ".").count }
        }
    }

    let catalog: CaptureCatalog
    var themeLanguage: String? { catalog.language }
    let pointer: OpaquePointer

    private let language: TreeSitterLanguagePointer
    private let cacheLock = NSLock()
    private var cachedPredicates: [UInt32: [TreeSitterPredicate]] = [:]
    private var cachedMappedPredicates: [UInt32: TreeSitterPredicateMapper.MapResult] = [:]
    private var patternCount: UInt32 {
        ts_query_pattern_count(pointer)
    }

    init(source: String, language: TreeSitterLanguagePointer) throws {
        let marker = "; theme-language: "
        // Combined TypeScript queries include the JavaScript patterns first.
        let themeLanguage = source.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix(marker) })
            .map { String($0.dropFirst(marker.count)) }
        let errorOffset = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
        let errorType = UnsafeMutablePointer<TSQueryError>.allocate(capacity: 1)
        let pointer = source.withCString { cstr in
            ts_query_new(language, cstr, UInt32(source.utf8.count), errorOffset, errorType)
        }
        defer {
            errorOffset.deallocate()
            errorType.deallocate()
        }
        switch errorType.pointee.rawValue {
        case 1:
            throw TreeSitterQueryError.syntax(offset: errorOffset.pointee)
        case 2:
            throw TreeSitterQueryError.nodeType(offset: errorOffset.pointee)
        case 3:
            throw TreeSitterQueryError.field(offset: errorOffset.pointee)
        case 4:
            throw TreeSitterQueryError.capture(offset: errorOffset.pointee)
        case 5:
            throw TreeSitterQueryError.structure(offset: errorOffset.pointee)
        default:
            if let pointer = pointer {
                self.language = language
                self.pointer = pointer
                let names = (0..<ts_query_capture_count(pointer)).map { index in
                    var length: UInt32 = 0
                    return String(cString: ts_query_capture_name_for_id(pointer, index, &length)!)
                }
                catalog = CaptureCatalog(language: themeLanguage, names: names)
            } else {
                throw TreeSitterQueryError.unknown
            }
        }
    }

    deinit {
        ts_query_delete(pointer)
    }

    func predicates(forPatternIndex index: UInt32) -> [TreeSitterPredicate] {
        cacheLock.lock()
        if let cached = cachedPredicates[index] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()
        let predicates = loadPredicates(forPatternIndex: index)
        cacheLock.lock()
        cachedPredicates[index] = predicates
        cacheLock.unlock()
        return predicates
    }

    func mappedPredicates(forPatternIndex index: UInt32) -> TreeSitterPredicateMapper.MapResult {
        cacheLock.lock()
        if let cached = cachedMappedPredicates[index] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()
        let mapped = TreeSitterPredicateMapper.map(predicates(forPatternIndex: index))
        cacheLock.lock()
        cachedMappedPredicates[index] = mapped
        cacheLock.unlock()
        return mapped
    }
}

private extension TreeSitterQuery {
    private func loadPredicates(forPatternIndex index: UInt32) -> [TreeSitterPredicate] {
        let lengthPointer = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
        defer {
            lengthPointer.deallocate()
        }
        guard let rawSteps = ts_query_predicates_for_pattern(pointer, index, lengthPointer) else {
            return []
        }
        // A pattern may list several predicates. Each one starts with its name and ends at
        // Done; reading every predicate from the start of the list kept only the first and
        // dropped a following `#set!` (so an injection lost its language).
        let count = Int(lengthPointer.pointee)
        var predicates: [TreeSitterPredicate] = []
        var offset = 0
        while offset < count {
            let nameStep = rawSteps[offset]
            guard nameStep.type == TSQueryPredicateStepTypeString else {
                break
            }
            let name = stringValue(forId: nameStep.value_id)
            offset += 1
            var steps: [TreeSitterPredicate.Step] = []
            while offset < count {
                let step = rawSteps[offset]
                offset += 1
                if step.type == TSQueryPredicateStepTypeCapture {
                    steps.append(.capture(step.value_id))
                } else if step.type == TSQueryPredicateStepTypeString {
                    steps.append(.string(stringValue(forId: step.value_id)))
                } else if step.type == TSQueryPredicateStepTypeDone {
                    break
                }
            }
            predicates.append(TreeSitterPredicate(name: name, steps: steps))
        }
        return predicates
    }

    private func stringValue(forId id: uint) -> String {
        let lengthPointer = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
        defer {
            lengthPointer.deallocate()
        }
        let cString = ts_query_string_value_for_id(pointer, id, lengthPointer)
        return String(cString: cString!)
    }
}
