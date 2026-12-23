import Foundation

/// Fans a query out to every registered ``SearchEverywhereProvider`` concurrently, debounces
/// keystrokes, cancels superseded runs, and returns the merged, section-grouped result.
@MainActor
public final class SearchEverywhereEngine {
    public private(set) var providers: [SearchEverywhereProvider]
    /// Debounce applied before a query is dispatched, in milliseconds.
    public var debounceMilliseconds: UInt64 = 120
    /// Max rows requested from each provider per query.
    public var perProviderLimit = 15

    private var runToken = 0
    private var pendingTask: Task<Void, Never>?

    public init(providers: [SearchEverywhereProvider] = []) {
        self.providers = providers
    }

    public func setProviders(_ providers: [SearchEverywhereProvider]) {
        self.providers = providers
    }

    public func addProvider(_ provider: SearchEverywhereProvider) {
        providers.append(provider)
    }

    public func cancel() {
        pendingTask?.cancel()
        pendingTask = nil
        runToken += 1
    }

    /// Runs `query` after the debounce and delivers grouped results to `completion` on the main
    /// actor. A newer call supersedes an older one; the superseded call never calls back.
    /// - Parameters:
    ///   - debounceMilliseconds: Overrides ``debounceMilliseconds`` for this call (index-backed
    ///     sources are cheap enough to run almost immediately).
    ///   - limit: Overrides ``perProviderLimit`` for this call.
    public func search(
        _ query: String,
        debounceMilliseconds: UInt64? = nil,
        limit: Int? = nil,
        completion: @escaping @MainActor ([PaletteSection]) -> Void
    ) {
        runToken += 1
        let token = runToken
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingTask?.cancel()
        let providers = self.providers
        let limit = limit ?? perProviderLimit
        let delay = debounceMilliseconds ?? self.debounceMilliseconds
        pendingTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay * 1_000_000)
            guard !Task.isCancelled else { return }
            let sections = await Self.collect(providers: providers, query: trimmed, limit: limit)
            guard !Task.isCancelled, let self, token == self.runToken else { return }
            completion(sections)
        }
    }

    /// Synchronous single-shot for tests and non-debounced callers.
    public func sectionsNow(for query: String) async -> [PaletteSection] {
        await Self.collect(
            providers: providers,
            query: query.trimmingCharacters(in: .whitespacesAndNewlines),
            limit: perProviderLimit
        )
    }

    /// Whether a title holds the query as typed. Providers score on their own scales, so this is what tells a
    /// section that found the thing from one whose letters only happen to occur in order ("order" in
    /// "Open Recent Folder"); such a section goes below, and the sections keep their order otherwise.
    private static func hasDirectMatch(_ items: [PaletteItem], query: String) -> Bool {
        guard !query.isEmpty else { return false }
        return items.contains { $0.title.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    private static func collect(providers: [SearchEverywhereProvider], query: String, limit: Int) async -> [PaletteSection] {
        let collected: [(order: Int, title: String, items: [PaletteItem])] = await withTaskGroup(
            of: (Int, String, [PaletteItem]).self
        ) { group in
            for provider in providers {
                group.addTask {
                    let items = await provider.items(matching: query, limit: limit)
                    return (provider.sectionOrder, provider.sectionTitle, items)
                }
            }
            var results: [(Int, String, [PaletteItem])] = []
            for await result in group {
                results.append(result)
            }
            return results
        }
        return collected
            .filter { !$0.items.isEmpty }
            .map { (order: $0.order, title: $0.title, items: $0.items, isDirect: Self.hasDirectMatch($0.items, query: query)) }
            .sorted { lhs, rhs in
                if lhs.isDirect != rhs.isDirect { return lhs.isDirect }
                return lhs.order != rhs.order ? lhs.order < rhs.order : lhs.title < rhs.title
            }
            .map { entry in
                // `sorted` isn't stable, so break score ties on the provider's own order.
                let ordered = entry.items.enumerated().sorted { lhs, rhs in
                    lhs.element.score != rhs.element.score
                        ? lhs.element.score > rhs.element.score
                        : lhs.offset < rhs.offset
                }
                return PaletteSection(title: entry.title, items: ordered.map(\.element))
            }
    }
}
