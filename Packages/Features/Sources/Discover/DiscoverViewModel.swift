import Foundation
import Observation
import PlayerKit
import StremioKit

/// Discover: mix TMDb recommendations for a shuffled sample of the library, filter and sort locally, and paginate.
@MainActor
@Observable
final class DiscoverViewModel {
    enum State: Equatable {
        case idle
        case loadingFirstPage
        case loaded
        case loadingMore
        case failed(AddonError)
    }

    /// One library title chosen as a recommendation seed.
    struct Seed: Equatable, Hashable, Sendable {
        let id: String
        let type: String

        init(id: String, type: String) {
            self.id = id
            self.type = type
        }
    }

    static let windowSize = 24
    static let seedLimit = 6
    static let keywordPageLimit = 4
    private static let imdbBatchSize = 6
    private static let discoverPageSize = 20

    /// Nil combines movies and series.
    private(set) var selectedType: String?
    private(set) var selectedGenre: String?
    var showsAllTypes: Bool { selectedType == nil }
    private(set) var items: [MetaPreview] = []
    private(set) var state: State = .idle
    private(set) var canLoadMore = false
    var isOffline: Bool { state == .failed(.offline) }
    var sort: CatalogListSort = .original
    var minimumRating: Double?

    /// The release-year span the Year menu chose, inclusive bounds. Titles outside it are hidden from `visibleItems`; nothing is fetched again.
    var minimumYear: Int?
    var maximumYear: Int?

    /// The library seeds chosen on the latest reload, kept across `loadMore()`.
    private(set) var seeds: [Seed] = []

    /// The year span as a filter chip words it, the same as the Library's chips ("1990–1999"); nil when no span is set.
    var yearSpanLabel: String? {
        minimumYear == nil && maximumYear == nil ? nil : LibraryFiltering.yearSpanLabel(from: minimumYear, to: maximumYear)
    }

    private let services: AppServices
    private let shuffleSeeds: ([Seed]) -> [Seed]
    private let titleIDs = TMDbTitleIDCache()
    private let imdbIDs = TMDbIMDbIDCache()
    private var generation = 0
    private var libraryIdentities: Set<String> = []
    private var knownIdentities: Set<String> = []
    private var seenTMDb: Set<String> = []
    private var candidates: [TMDbRelatedTitle] = []
    private var overflow: [MetaPreview] = []
    private var activeSeedIndices: [Int] = []
    private var recommendationPage = 1
    private var keywordQueries: [TMDbDiscoverQuery]?
    private var keywordSkip = 0
    private var hasMoreKeywords = true
    /// How far each kind's popular titles were read. A kind whose page failed is asked for that page again.
    private var popularSkips: [TMDbDiscoverQuery.Kind: Int] = [:]
    /// What stopped the window being loaded: nothing it had yet to read is given up, so the next `loadMore()` asks for it again.
    private var windowError: (any Error)?

    init(services: AppServices, shuffle: @escaping ([Seed]) -> [Seed] = { $0.shuffled() }) {
        self.services = services
        self.shuffleSeeds = shuffle
    }

    /// The Genre menu's choices: the genres the loaded titles list, named as title pages name them, one of each, A to Z.
    var genres: [String] { MediaGenres.choices(in: items.flatMap(\.genres)) }

    static func genres(of catalogs: [CatalogDescriptor]) -> [String] {
        MediaGenres.choices(in: catalogs.flatMap(genreOptions(of:)))
    }

    /// The same recognised genre options as Search, excluding orders, years and curated topics.
    static func genreOptions(of catalog: CatalogDescriptor) -> [String] {
        MediaGenres.options(of: catalog)
    }

    /// "2024", "1990s" or "1990's".
    static func isYear(_ option: String) -> Bool {
        option.range(of: #"^\s*\d{4}'?s?\s*$"#, options: .regularExpression) != nil
    }

    /// An option that orders or narrows the catalog rather than naming a genre: "Recently Added", "Release Date (Newest)", "Title Z-A",
    /// "Top Rated", "Shortest", "Random", "Not Watched".
    static func isOrder(_ option: String) -> Bool {
        let text = option.lowercased()
        if text.unicodeScalars.contains(where: { "↑↓⬆⬇▲▼".unicodeScalars.contains($0) }) { return true }
        if text.range(of: #"\b[az]\s*[-–—]\s*[az]\b"#, options: .regularExpression) != nil { return true }
        let orderWords: Set<Substring> = ["added", "newest", "oldest", "latest", "recent", "recently", "release", "released", "date", "year",
                                          "title", "name", "alphabetical", "ascending", "descending", "asc", "desc", "sort", "rated",
                                          "rating", "popularity", "shortest", "longest", "random", "shuffle", "shuffled", "watched",
                                          "unwatched", "runtime", "duration", "length"]
        return text.split(whereSeparator: { !$0.isLetter }).contains { orderWords.contains($0) }
    }

    /// Sort and filter the loaded titles locally using the same rules as a catalog's See All page. Under a rating threshold or Top Rated,
    /// each title's scores come from the rating store, and a view reading this draws again as each one arrives.
    var visibleItems: [MetaPreview] {
        let filter = CatalogListFilter(sort: sort, type: selectedType, genre: selectedGenre, minimumYear: minimumYear,
                                       maximumYear: maximumYear, minimumRating: minimumRating)
        guard filter.minimumRating != nil || filter.sort == .rating else { return CatalogListFiltering.apply(filter, to: items) }
        let store = services.posterRatings
        return CatalogListFiltering.apply(filter, to: items, rating: { item in store.judgedRating(for: item) ?? JudgedRating.catalogue(item) })
    }

    /// Discover's content types on both platforms.
    var types: [String] { ["movie", "series"] }

    /// Starts the initial load without touching addon catalogs. An empty page is asked for again each time it is shown: it may have been
    /// offline, or without a TMDb token, when it last loaded.
    func loadSources() async {
        if state == .idle || state == .loadingFirstPage || items.isEmpty {
            await reload()
        }
    }

    /// Changing type reloads the library seeds for that type.
    func select(type: String) async {
        let normalized = type.lowercased()
        guard types.contains(normalized) else { return }
        selectedType = normalized
        await reload()
    }

    func selectAllTypes() async {
        selectedType = nil
        await reload()
    }

    /// `nil` clears the filter. Genre filters the loaded titles locally without reloading the seeds.
    func select(genre: String?) async {
        selectedGenre = genre
    }

    func reload() async {
        guard !Task.isCancelled else { return }
        generation += 1
        let current = generation
        items = []
        canLoadMore = false
        seeds = []
        libraryIdentities = []
        knownIdentities = []
        seenTMDb = []
        candidates = []
        overflow = []
        activeSeedIndices = []
        recommendationPage = 1
        keywordQueries = nil
        keywordSkip = 0
        hasMoreKeywords = true
        popularSkips = [:]

        let rawToken = await services.settings.load().tmdbReadToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Task.isCancelled, current == generation else { return }
        guard let token = rawToken, !token.isEmpty else {
            state = .loaded
            return
        }

        state = .loadingFirstPage
        let (pool, known) = await loadLibraryPool(for: selectedType)
        guard current == generation else { return }
        guard !Task.isCancelled else {
            state = items.isEmpty ? .idle : .loaded
            return
        }
        libraryIdentities = known
        seeds = Array(shuffleSeeds(pool).prefix(Self.seedLimit))
        activeSeedIndices = Array(seeds.indices)

        let tmdb = makeTMDb(token: token)
        if seeds.isEmpty {
            await loadPopularPage(tmdb: tmdb, generation: current)
        } else {
            await loadSeededWindow(tmdb: tmdb, generation: current)
        }
    }

    func loadMore() async {
        guard canLoadMore, state == .loaded else { return }
        let current = generation
        let rawToken = await services.settings.load().tmdbReadToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Task.isCancelled, current == generation, let token = rawToken, !token.isEmpty else { return }
        state = .loadingMore
        let tmdb = makeTMDb(token: token)
        if seeds.isEmpty {
            await loadPopularPage(tmdb: tmdb, generation: current)
        } else {
            await loadSeededWindow(tmdb: tmdb, generation: current)
        }
    }

    private func makeTMDb(token: String) -> TMDbRatings {
        TMDbRatings(client: services.client, readAccessToken: token, titleIDs: titleIDs, imdbIDs: imdbIDs)
    }

    /// Reads the saved and watched titles from the library stores. `known` holds every library title's identity so recommendations skip
    /// them; `pool` holds the eligible IMDb seeds for `type` (`nil` keeps both movies and series).
    private func loadLibraryPool(for type: String?) async -> (pool: [Seed], known: Set<String>) {
        let saved = await services.library.all()
        let progress = await services.progress.all()
        var known: Set<String> = []
        var seenSeeds: Set<Seed> = []
        var pool: [Seed] = []

        func consider(id: String, rawType: String) {
            let kind = rawType.lowercased()
            let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty else { return }
            known.insert("\(kind)/\(trimmedID)")
            guard ["movie", "series"].contains(kind), LetterboxdRatings.isIMDbID(trimmedID) else { return }
            if let type, kind != type { return }
            let seed = Seed(id: trimmedID, type: kind)
            if seenSeeds.insert(seed).inserted {
                pool.append(seed)
            }
        }

        for item in saved {
            consider(id: item.contentID, rawType: item.type)
        }
        for record in progress where record.isWatched {
            consider(id: record.seriesID ?? record.contentID, rawType: record.type)
        }
        return (pool, known)
    }

    /// Empty-library fallback: one popular movie page and one popular series page interleaved on All, or one popular page of the selected
    /// type when narrowed.
    private func loadPopularPage(tmdb: TMDbRatings, generation current: Int) async {
        let region = Locale.current.region?.identifier ?? "US"
        let kinds: [TMDbDiscoverQuery.Kind]
        switch selectedType {
        case "movie": kinds = [.movie]
        case "series": kinds = [.series]
        default: kinds = [.movie, .series]
        }
        let skips = popularSkips
        let outcomes = await withTaskGroup(of: (Int, Result<[MetaPreview], Error>).self,
                                           returning: [(Int, Result<[MetaPreview], Error>)].self) { group in
            for (index, kind) in kinds.enumerated() {
                let query = TMDbDiscoverQuery(kind: kind, ordering: .popular)
                let skip = skips[kind, default: 0]
                group.addTask {
                    do {
                        let page = try await tmdb.discoverItems(query, limit: Self.discoverPageSize, skip: skip, defaultRegion: region)
                        return (index, .success(page))
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }
            var collected: [(Int, Result<[MetaPreview], Error>)] = []
            for await outcome in group { collected.append(outcome) }
            return collected.sorted { $0.0 < $1.0 }
        }
        guard current == generation else { return }
        guard !Task.isCancelled else {
            state = items.isEmpty ? .idle : .loaded
            return
        }
        var pages: [[MetaPreview]] = []
        var firstError: Error?
        for (index, result) in outcomes {
            switch result {
            case .success(let page):
                pages.append(page)
                popularSkips[kinds[index], default: 0] += Self.discoverPageSize
            case .failure(let error): firstError = firstError ?? error
            }
        }
        if pages.isEmpty, let firstError {
            finishWithError(firstError)
            return
        }
        let merged = Self.interleave(pages).filter { item in
            !libraryIdentities.contains(item.identity) && knownIdentities.insert(item.identity).inserted
        }
        items.append(contentsOf: merged)
        canLoadMore = !merged.isEmpty || (firstError != nil && !items.isEmpty)
        state = .loaded
    }

    /// Loads the next 24-title window from the current seeds' recommendation pages, resolving IMDb ids six at a time, and tops up from
    /// up to 4 keyword discover pages when the window is still short.
    private func loadSeededWindow(tmdb: TMDbRatings, generation current: Int) async {
        windowError = nil
        var added: [MetaPreview] = []
        if !overflow.isEmpty {
            let take = min(Self.windowSize, overflow.count)
            added.append(contentsOf: overflow.prefix(take))
            overflow.removeFirst(take)
        }

        if added.count < Self.windowSize, !candidates.isEmpty {
            let resolved = await resolveNextCandidates(tmdb: tmdb, needed: Self.windowSize - added.count, generation: current)
            guard current == generation, !Task.isCancelled else {
                if current == generation { state = items.isEmpty ? .idle : .loaded }
                return
            }
            added.append(contentsOf: resolved)
        }

        if added.count < Self.windowSize, windowError == nil, !activeSeedIndices.isEmpty {
            let page = recommendationPage
            let pending = activeSeedIndices
            let currentSeeds = seeds
            let outcomes = await withTaskGroup(of: (Int, Result<[TMDbRelatedTitle], Error>).self,
                                               returning: [(Int, Result<[TMDbRelatedTitle], Error>)].self) { group in
                for index in pending {
                    let seed = currentSeeds[index]
                    group.addTask {
                        do {
                            let list = try await tmdb.relatedTitles(imdbID: seed.id, type: seed.type, page: page)
                            return (index, .success(list))
                        } catch {
                            return (index, .failure(error))
                        }
                    }
                }
                var collected: [(Int, Result<[TMDbRelatedTitle], Error>)] = []
                for await outcome in group { collected.append(outcome) }
                return collected.sorted { $0.0 < $1.0 }
            }
            guard current == generation else { return }
            guard !Task.isCancelled else {
                state = items.isEmpty ? .idle : .loaded
                return
            }

            var lists: [[TMDbRelatedTitle]] = []
            var nextActive: [Int] = []
            for case (let index, .success(let list)) in outcomes where !list.isEmpty {
                lists.append(list)
                nextActive.append(index)
            }
            if let error = Self.failure(of: outcomes.map(\.1)) {
                // Not one seed answered: the same page is asked for again next time.
                windowError = error
            } else {
                recommendationPage += 1
                activeSeedIndices = nextActive
            }

            for title in Self.interleave(lists) where seenTMDb.insert(title.id).inserted {
                candidates.append(title)
            }

            let resolved = await resolveNextCandidates(tmdb: tmdb, needed: Self.windowSize - added.count, generation: current)
            guard current == generation, !Task.isCancelled else {
                if current == generation { state = items.isEmpty ? .idle : .loaded }
                return
            }
            added.append(contentsOf: resolved)
        }

        if added.count < Self.windowSize {
            let filled = await fillWithKeywords(tmdb: tmdb, needed: Self.windowSize - added.count, generation: current)
            guard current == generation, !Task.isCancelled else {
                if current == generation { state = items.isEmpty ? .idle : .loaded }
                return
            }
            added.append(contentsOf: filled)
        }

        items.append(contentsOf: added)
        if added.isEmpty, let windowError {
            canLoadMore = !items.isEmpty
            finishWithError(windowError)
            return
        }
        // Keywords not looked up yet are more to load too: a window the recommendations filled exactly has not needed them.
        let hasMoreSeedWork = !overflow.isEmpty || !candidates.isEmpty || !activeSeedIndices.isEmpty
            || (hasMoreKeywords && keywordQueries?.isEmpty != true)
        canLoadMore = !added.isEmpty && hasMoreSeedWork
        state = .loaded
    }

    /// Resolves IMDb ids for `candidates` six at a time until `needed` valid titles are kept or `candidates` is empty. Any extra valid
    /// titles from the final batch of six are kept in `overflow` for the next page.
    private func resolveNextCandidates(tmdb: TMDbRatings, needed: Int, generation current: Int) async -> [MetaPreview] {
        var kept: [MetaPreview] = []
        while kept.count < needed, !candidates.isEmpty {
            guard current == generation, !Task.isCancelled else { return kept }
            let count = min(Self.imdbBatchSize, candidates.count)
            let batch = Array(candidates.prefix(count))
            candidates.removeFirst(count)
            let answers = await withTaskGroup(of: (Int, Result<String?, any Error>).self,
                                              returning: [Result<String?, any Error>].self) { group in
                for (offset, title) in batch.enumerated() {
                    group.addTask {
                        do { return (offset, .success(try await tmdb.imdbID(tmdbID: title.tmdbID, mediaType: title.mediaType))) } catch {
                            return (offset, .failure(error))
                        }
                    }
                }
                var resolved = [Result<String?, any Error>](repeating: .success(nil), count: batch.count)
                for await (offset, answer) in group { resolved[offset] = answer }
                return resolved
            }
            guard current == generation, !Task.isCancelled else { return kept }
            // Not one title could be looked up: they wait for the next window rather than being lost with every one after them.
            if let error = Self.failure(of: answers) {
                candidates.insert(contentsOf: batch, at: 0)
                windowError = error
                return kept
            }
            let ids = answers.map { try? $0.get() }
            for (title, imdbID) in zip(batch, ids) {
                guard let imdbID else { continue }
                let preview = title.preview(imdbID: imdbID)
                guard !libraryIdentities.contains(preview.identity), knownIdentities.insert(preview.identity).inserted else { continue }
                if kept.count < needed {
                    kept.append(preview)
                } else {
                    overflow.append(preview)
                }
            }
        }
        return kept
    }

    /// Looks up keywords on the current seeds when the 24-title window is short and mixes in up to 4 discover pages, one keyword each.
    private func fillWithKeywords(tmdb: TMDbRatings, needed: Int, generation current: Int) async -> [MetaPreview] {
        guard needed > 0, hasMoreKeywords, !seeds.isEmpty else { return [] }
        if keywordQueries == nil {
            let currentSeeds = seeds
            let answers = await withTaskGroup(of: (Int, Result<[TMDbDiscoverQuery.Named], any Error>).self,
                                              returning: [Result<[TMDbDiscoverQuery.Named], any Error>].self) { group in
                for (index, seed) in currentSeeds.enumerated() {
                    group.addTask {
                        do { return (index, .success(try await tmdb.titleKeywords(imdbID: seed.id, type: seed.type))) } catch {
                            return (index, .failure(error))
                        }
                    }
                }
                var bySeed = [Result<[TMDbDiscoverQuery.Named], any Error>](repeating: .success([]), count: currentSeeds.count)
                for await (index, answer) in group { bySeed[index] = answer }
                return bySeed
            }
            guard current == generation, !Task.isCancelled else { return [] }
            // No answer at all is a failure, not titles without keywords: they are looked up again for the next window.
            if let error = Self.failure(of: answers) {
                windowError = windowError ?? error
                return []
            }
            let lists = answers.map { (try? $0.get()) ?? [] }
            var seenKeywords: Set<Int> = []
            var queries: [TMDbDiscoverQuery] = []
            let longest = lists.map(\.count).max() ?? 0
            outer: for position in 0..<longest {
                for (seedIndex, list) in lists.enumerated() where position < list.count {
                    let keyword = list[position]
                    guard seenKeywords.insert(keyword.id).inserted else { continue }
                    let kind: TMDbDiscoverQuery.Kind = currentSeeds[seedIndex].type == "series" ? .series : .movie
                    queries.append(TMDbDiscoverQuery(kind: kind, ordering: .popular, keywords: [keyword]))
                    if queries.count == Self.keywordPageLimit { break outer }
                }
            }
            keywordQueries = queries
        }

        guard let queries = keywordQueries, !queries.isEmpty else {
            hasMoreKeywords = false
            return []
        }

        let region = Locale.current.region?.identifier ?? "US"
        let skip = keywordSkip
        let answers = await withTaskGroup(of: (Int, Result<[MetaPreview], any Error>).self,
                                          returning: [Result<[MetaPreview], any Error>].self) { group in
            for (index, query) in queries.enumerated() {
                group.addTask {
                    do {
                        return (index, .success(try await tmdb.discoverItems(query, limit: Self.discoverPageSize, skip: skip,
                                                                             defaultRegion: region)))
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }
            var ordered = [Result<[MetaPreview], any Error>](repeating: .success([]), count: queries.count)
            for await (index, answer) in group { ordered[index] = answer }
            return ordered
        }
        guard current == generation, !Task.isCancelled else { return [] }
        if let error = Self.failure(of: answers) {
            windowError = windowError ?? error
            return []
        }
        let pages = answers.map { (try? $0.get()) ?? [] }
        keywordSkip += Self.discoverPageSize
        let interleaved = Self.interleave(pages)
        if interleaved.isEmpty {
            hasMoreKeywords = false
            return []
        }
        var kept: [MetaPreview] = []
        for item in interleaved {
            guard !libraryIdentities.contains(item.identity), knownIdentities.insert(item.identity).inserted else { continue }
            if kept.count < needed {
                kept.append(item)
            } else {
                overflow.append(item)
            }
        }
        return kept
    }

    private func finishWithError(_ error: Error) {
        let addonError = AddonError.from(error)
        if Task.isCancelled || addonError == .cancelled {
            state = items.isEmpty ? .idle : .loaded
        } else {
            state = items.isEmpty ? .failed(addonError) : .loaded
        }
    }

    /// The first error when every request failed; nil when any of them answered, or none was made.
    private static func failure<Value>(of answers: [Result<Value, any Error>]) -> (any Error)? {
        var first: (any Error)?
        for answer in answers {
            guard case .failure(let error) = answer else { return nil }
            first = first ?? error
        }
        return first
    }

    private static func interleave<Element>(_ lists: [[Element]]) -> [Element] {
        var merged: [Element] = []
        let longest = lists.map(\.count).max() ?? 0
        for position in 0..<longest {
            for list in lists where position < list.count {
                merged.append(list[position])
            }
        }
        return merged
    }
}
