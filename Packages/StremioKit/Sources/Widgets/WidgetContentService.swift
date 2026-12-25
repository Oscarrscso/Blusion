import Foundation

/// Why a widget's source cannot load. `message` is one plain sentence for the user.
public enum WidgetSourceError: Error, Equatable, Sendable {
    /// No installed, enabled addon has this catalog.
    case addonMissing(host: String?)
    /// A Trakt list or feed without a user-configured Trakt client ID.
    case needsTraktClientID
    /// One of the user's private Trakt lists, but they are not signed in to Trakt.
    case needsTraktSignIn
    /// A TMDb discover list, but no TMDb Read Access Token is set in Settings.
    case needsTMDbToken
    case unsupported(kind: String)
    /// The request itself failed.
    case addon(AddonError)

    public var message: String {
        switch self {
        case .addonMissing(let host?): return "The addon for this row (\(host)) isn't installed or is turned off."
        case .addonMissing(nil): return "The addon for this row isn't installed or is turned off."
        case .needsTraktClientID: return "Add a Trakt client ID in Settings to show Trakt lists."
        case .needsTraktSignIn: return "Sign in to Trakt to show this private list."
        case .needsTMDbToken: return "Add a TMDB Read Access Token in Settings to show this row."
        case .unsupported: return "Blusion can't show this kind of row yet."
        case .addon(let error): return "The addon couldn't load this row: \(error.shortDescription.lowercased())."
        }
    }
}

/// Loads the items of widget sources. Results are cached in memory; a source that cannot load fails with a `WidgetSourceError`.
/// The first page of each source is also kept in `snapshots` (when given), so Home can show it again on the next launch.
public final class WidgetContentService: Sendable {
    private let registry: AddonRegistry
    private let client: AddonClient
    private let browse: BrowseService
    private let settings: any SettingsStore
    private let trakt: TraktClient
    private let account: TraktAccount?
    private let snapshots: (any WidgetSnapshotStore)?
    private let now: @Sendable () -> Date
    /// The country TMDb watch providers are looked up in when a discover list names none.
    private let region: @Sendable () -> String
    private let cache = WidgetItemCache()
    /// IMDb's ratings on the device, which a discover widget's votes, and its score without `ratingJudge`, are checked against.
    private let imdb: (any IMDbDataset)?
    /// The app's rating of a title, which a discover list's score bounds are held to when given.
    private let ratingJudge: TitleRatingJudge?

    public init(registry: AddonRegistry, client: AddonClient, settings: any SettingsStore,
                trakt: TraktClient? = nil, account: TraktAccount? = nil, snapshots: (any WidgetSnapshotStore)? = nil,
                imdb: (any IMDbDataset)? = nil, now: @escaping @Sendable () -> Date = { Date() },
                region: @escaping @Sendable () -> String = { Locale.current.region?.identifier ?? "US" }, browse: BrowseService? = nil,
                ratingJudge: TitleRatingJudge? = nil) {
        self.ratingJudge = ratingJudge
        self.registry = registry
        self.client = client
        self.browse = browse ?? BrowseService(registry: registry, client: client)
        self.settings = settings
        self.account = account
        self.trakt = trakt ?? TraktClient(client: client, account: account)
        self.snapshots = snapshots
        self.imdb = imdb
        self.now = now
        self.region = region
    }

    /// Items of one source. Addon pages share display limits; Trakt pages keep their server limit.
    /// `cacheTTL` is in seconds; 0 bypasses saved pages. A loaded first page replaces the source's snapshot.
    public func items(for source: WidgetSource, limit: Int = 20, skip: Int = 0, cacheTTL: Int = 3600) async throws -> [MetaPreview] {
        let page = try await page(for: source, limit: limit, skip: skip, cacheTTL: cacheTTL, servesRest: false)
        if skip == 0, !source.requiresAccount, let snapshots {
            let isPart = page.hasMore || page.items.count >= limit
            let known = isPart ? await snapshots.items(for: source) ?? [] : []
            await snapshots.save(Self.extending(page.items, with: known), for: source)
        }
        return page.items
    }

    /// `items`, then the titles of `known` they lack, up to as many as `known` has. A spotlight or a widget's card asks for a few titles of
    /// a source a row shows more of, and must not leave the row only those few for its next launch.
    private static func extending(_ items: [MetaPreview], with known: [MetaPreview]) -> [MetaPreview] {
        guard known.count > items.count else { return items }
        let shown = Set(items.map(\.identity))
        return items + known.filter { !shown.contains($0.identity) }.prefix(known.count - items.count)
    }

    public struct Page: Sendable {
        public let items: [MetaPreview]
        /// Offset in the source's unfiltered list, including rejected titles.
        public let nextSkip: Int
        public let hasMore: Bool
    }

    /// Filtered items and their raw cursor travel together, so rejected titles never corrupt the next page. An addon can answer with more
    /// titles than `limit`: the pages after it are that answer's rest, and only then is the addon asked for more. Asked for a skip inside
    /// a page it already sent, an addon with fixed pages sends that page again, and a catalog that cannot page sends nothing.
    public func page(for source: WidgetSource, limit: Int = 20, skip: Int = 0, cacheTTL: Int = 3600) async throws -> Page {
        try await page(for: source, limit: limit, skip: skip, cacheTTL: cacheTTL, servesRest: true)
    }

    private func page(for source: WidgetSource, limit: Int, skip: Int, cacheTTL: Int, servesRest: Bool) async throws -> Page {
        var offset = max(0, skip)
        guard limit > 0 else { return Page(items: [], nextSkip: offset, hasMore: false) }
        let required: [String]
        let excluded: [String]
        let canPage: Bool
        switch source {
        case .addonCatalog(let reference):
            let addons = await registry.addons
            guard let match = reference.resolve(in: addons) else { throw WidgetSourceError.addonMissing(host: reference.host) }
            required = reference.genre.flatMap { MediaGenres.isKnown($0) ? [$0] : nil } ?? []
            excluded = []
            canPage = match.catalog.supportsSkip
        case .tmdbDiscover(let query):
            required = query.genres.map(\.name)
            excluded = query.effectiveExcludedGenres.map(\.name)
            canPage = true
        default:
            required = []
            excluded = []
            canPage = true
        }
        var seen = Set<String>()
        var emptied = 0
        var unread = 0
        while true {
            try Task.checkCancellation()
            let answer = try await rawItems(for: source, limit: limit, skip: offset, cacheTTL: cacheTTL, servesRest: servesRest)
            let raw = answer.items
            // A page of a Trakt list can hold only people, episodes or titles without an IMDb id; the ones after it may not.
            if raw.isEmpty, answer.hadEntries, emptied < Self.emptiedPagesInARow {
                emptied += 1
                offset += limit
                continue
            }
            guard !raw.isEmpty else { return Page(items: [], nextSkip: offset, hasMore: false) }
            let fresh = raw.filter { seen.insert($0.identity).inserted }
            // Trakt's and TMDb's skip counts the entries left out for having no IMDb id, which `raw` lacks.
            offset += source.countsEntriesLeftOut ? limit : raw.count
            guard !fresh.isEmpty else { return Page(items: [], nextSkip: offset, hasMore: false) }
            let titles = fresh.filter { !$0.hasReleaseFilename }
            let resolved = required.isEmpty && excluded.isEmpty ? titles : await browse.resolvingGenres(in: titles)
            try Task.checkCancellation()
            let kept = resolved.filter { item in
                required.allSatisfy { MediaGenres.contains($0, in: item.genres) }
                    && !excluded.contains { MediaGenres.contains($0, in: item.genres) }
            }.map { item -> MetaPreview in
                // A title shown for a genre leads with it on its card and its page.
                var copy = item
                copy.genres = MediaGenres.leading(required, in: item.genres)
                return copy
            }
            var hasMore = canPage
            if !hasMore, servesRest { hasMore = await cache.rest(of: source, from: offset, at: now()) != nil }
            if !kept.isEmpty || !hasMore { return Page(items: kept, nextSkip: offset, hasMore: hasMore) }
            // Without an answer from the addon that knows the titles' genres, no page would ever have a title to keep.
            unread = resolved.filter(\.genres.isEmpty).count * 2 > resolved.count ? unread + 1 : 0
            if unread == Self.unreadPagesInARow { throw WidgetSourceError.addon(.network("genres")) }
            emptied += 1
            if emptied == Self.emptiedPagesInARow { return Page(items: [], nextSkip: offset, hasMore: false) }
        }
    }

    /// How many pages in a row with nothing to show are read past before the source counts as finished.
    private static let emptiedPagesInARow = 20
    /// How many pages in a row whose titles' genres could not be read are asked for before the load fails.
    private static let unreadPagesInARow = 5

    private func rawItems(for source: WidgetSource, limit: Int, skip: Int, cacheTTL: Int, servesRest: Bool) async throws -> Answer {
        guard limit > 0 else { return Answer(items: []) }
        let offset = max(skip, 0)
        if source.requiresAccount { return try await fetch(source, limit: limit, skip: offset).prefix(limit) }
        let ttl = max(cacheTTL, 0)
        if servesRest, ttl > 0, offset > 0, let rest = await cache.rest(of: source, from: offset, at: now()) {
            return Answer(items: Array(rest.prefix(limit)))
        }
        let items = try await cache.load(source: source, limit: limit, skip: offset, ttl: TimeInterval(ttl), at: now()) { [self] in
            let items = try await fetch(source, limit: limit, skip: offset)
            try Task.checkCancellation()
            return items
        }
        return items.prefix(limit)
    }

    /// The items most recently loaded for a source, however old, so Home can show them while it loads again. The in-memory cache is
    /// asked first, then the snapshot store. Nothing is requested from an addon; nil when the source was never loaded.
    public func lastKnownItems(for source: WidgetSource, limit: Int = 20) async -> [MetaPreview]? {
        guard !source.requiresAccount else { return nil }
        // Old snapshots and raw cached pages may predate genre validation. Do not flash unverified titles in a genre shelf.
        switch source {
        case .addonCatalog(let reference) where reference.genre.map(MediaGenres.isKnown) == true: return nil
        case .tmdbDiscover(let query) where !query.genres.isEmpty || !query.effectiveExcludedGenres.isEmpty: return nil
        default: break
        }
        let known: [MetaPreview]?
        if let inMemory = await cache.latestFirstPage(for: source) {
            known = inMemory
        } else {
            known = await snapshots?.items(for: source)
        }
        // An addon can list a title twice, and a row keys its cards by title.
        var seen = Set<String>()
        return known.map { Array($0.filter { !$0.hasReleaseFilename && seen.insert($0.identity).inserted }.prefix(max(limit, 0))) }
    }

    /// Several sources as one list, for a collection tile. Sources load concurrently and are interleaved round-robin; an item
    /// with the same type and id as one already taken is dropped. A failing source is skipped, and the call throws only when
    /// every source failed (with the first source's error).
    public func items(for sources: [WidgetSource], limit: Int = 40, cacheTTL: Int = 3600) async throws -> [MetaPreview] {
        guard !sources.isEmpty, limit > 0 else { return [] }
        let outcomes = await withTaskGroup(of: (Int, Result<[MetaPreview], WidgetSourceError>).self,
                                           returning: [Result<[MetaPreview], WidgetSourceError>].self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask {
                    do {
                        let items = try await self.items(for: source, limit: limit, skip: 0, cacheTTL: cacheTTL)
                        return (index, .success(items))
                    } catch let error as WidgetSourceError {
                        return (index, .failure(error))
                    } catch {
                        return (index, .failure(.addon(AddonError.from(error))))
                    }
                }
            }
            var collected: [(Int, Result<[MetaPreview], WidgetSourceError>)] = []
            for await outcome in group { collected.append(outcome) }
            return collected.sorted { $0.0 < $1.0 }.map(\.1)
        }
        var lists: [[MetaPreview]] = []
        var firstError: WidgetSourceError?
        for outcome in outcomes {
            switch outcome {
            case .success(let items): lists.append(items)
            case .failure(let error): firstError = firstError ?? error
            }
        }
        if lists.isEmpty, let firstError { throw firstError }
        return Self.interleave(lists, limit: limit)
    }

    /// Why a source cannot load right now, decided without any network request; nil when it can.
    public func issue(with source: WidgetSource) async -> WidgetSourceError? {
        switch source {
        case .addonCatalog(let reference):
            let addons = await registry.addons
            return reference.resolve(in: addons) == nil ? .addonMissing(host: reference.host) : nil
        case .traktList(let list):
            guard !(await traktClientID()).isEmpty else { return .needsTraktClientID }
            guard list.needsAccount else { return nil }
            return await account?.isSignedIn() == true ? nil : .needsTraktSignIn
        case .traktFeed:
            return (await traktClientID()).isEmpty ? .needsTraktClientID : nil
        case .tmdbDiscover:
            return await tmdbReadToken() == nil ? .needsTMDbToken : nil
        case .unsupported(let kind):
            return .unsupported(kind: kind)
        }
    }

    /// Forgets every cached page so the next load asks again. The snapshots stay, so last-known items remain available while the reload runs.
    public func invalidate() async {
        await cache.removeAll()
    }

    /// Forgets everything the service remembers, cached pages and snapshots alike: the rows of a removed addon or a reset Home must not linger.
    public func forgetEverything() async {
        await cache.removeAll(waitForPending: true)
        await snapshots?.clear()
    }

    private func fetch(_ source: WidgetSource, limit: Int, skip: Int) async throws -> Answer {
        switch source {
        case .addonCatalog(let reference):
            let addons = await registry.addons
            guard let match = reference.resolve(in: addons) else { throw WidgetSourceError.addonMissing(host: reference.host) }
            var extras: [ExtraParam] = []
            if let genre = reference.genre, !genre.isEmpty, match.catalog.extra(named: "genre") != nil {
                if let option = MediaGenres.option(genre, in: match.catalog) {
                    extras.append(ExtraParam("genre", option))
                } else if match.catalog.genreOptions.isEmpty || !MediaGenres.isKnown(genre) {
                    extras.append(ExtraParam("genre", genre))
                }
            }
            if skip > 0 {
                // A catalog that cannot page has nothing beyond its first page.
                guard match.catalog.supportsSkip else { return Answer(items: []) }
                extras.append(ExtraParam("skip", String(skip)))
            }
            do {
                let items = try await client.catalog(base: match.addon.baseURL, type: match.catalog.type, id: match.catalog.id, extras: extras)
                return Answer(items: items)
            } catch {
                throw WidgetSourceError.addon(AddonError.from(error))
            }
        case .traktList(let list):
            let clientID = await traktClientID()
            guard !clientID.isEmpty else { throw WidgetSourceError.needsTraktClientID }
            do {
                // This service keeps its own pages, so a refresh or an expired page must not be answered from the browser's responses.
                let page = try await trakt.listPage(list, clientID: clientID, page: skip / limit + 1, limit: limit, refresh: true)
                return Answer(items: Array(page.items.prefix(limit)), hadEntries: page.entries > 0)
            } catch TraktAccountError.needsSignIn {
                throw WidgetSourceError.needsTraktSignIn
            } catch {
                throw WidgetSourceError.addon(AddonError.from(error))
            }
        case .traktFeed(let feed):
            let clientID = await traktClientID()
            guard !clientID.isEmpty else { throw WidgetSourceError.needsTraktClientID }
            do {
                let page = try await trakt.feedPage(feed, clientID: clientID, page: skip / limit + 1, limit: limit)
                return Answer(items: Array(page.items.prefix(limit)), hadEntries: page.entries > 0)
            } catch {
                throw WidgetSourceError.addon(AddonError.from(error))
            }
        case .tmdbDiscover(let query):
            guard let token = await tmdbReadToken() else { throw WidgetSourceError.needsTMDbToken }
            do {
                return Answer(items: try await TMDbRatings(client: client, readAccessToken: token)
                    .discoverItems(query, limit: limit, skip: skip, defaultRegion: region(), today: now(), imdb: imdb, judge: ratingJudge))
            } catch {
                throw WidgetSourceError.addon(AddonError.from(error))
            }
        case .unsupported(let kind):
            throw WidgetSourceError.unsupported(kind: kind)
        }
    }

    /// The user-configured Trakt API client ID, or empty when not configured.
    private func traktClientID() async -> String {
        await TraktClient.clientID(in: settings)
    }

    /// The TMDb Read Access Token in Settings, trimmed; nil when none is set.
    private func tmdbReadToken() async -> String? {
        await settings.load().tmdbReadToken?.nonBlank
    }

    private static func interleave(_ lists: [[MetaPreview]], limit: Int) -> [MetaPreview] {
        var seen = Set<[String]>()
        var merged: [MetaPreview] = []
        let longest = lists.map(\.count).max() ?? 0
        for position in 0..<longest {
            for list in lists where position < list.count {
                let item = list[position]
                guard seen.insert([item.type, item.id]).inserted else { continue }
                merged.append(item)
                if merged.count == limit { return merged }
            }
        }
        return merged
    }
}

/// What a source sent for one request.
private struct Answer: Sendable {
    var items: [MetaPreview]
    /// True when it sent entries, even if none of them is a title a row can show.
    var hadEntries = false

    func prefix(_ limit: Int) -> Answer { Answer(items: Array(items.prefix(limit)), hadEntries: hadEntries) }
}

/// Pages loaded recently, keyed by source, limit and skip. Each entry expires at the TTL it was stored with.
private actor WidgetItemCache {
    private struct Key: Hashable {
        let source: WidgetSource
        let limit: Int
        let skip: Int
    }

    private struct Entry {
        let answer: Answer
        let expiresAt: Date
        let storedAt: Date
    }

    /// Bounds memory during a long session of paging. Expired entries stay until then, because they are the last-known items.
    private static let capacity = 200

    private var entries: [Key: Entry] = [:]
    private struct Pending {
        let task: Task<Answer, Error>
        var consumers: Set<UUID>
    }
    private var pending: [Key: Pending] = [:]

    func load(source: WidgetSource, limit: Int, skip: Int, ttl: TimeInterval, at date: Date,
              fetch: @escaping @Sendable () async throws -> Answer) async throws -> Answer {
        // An addon's display limit does not change its HTTP request; Trakt's limit does.
        let requestLimit: Int
        if case .addonCatalog = source { requestLimit = 0 } else { requestLimit = limit }
        let key = Key(source: source, limit: requestLimit, skip: skip)
        if ttl > 0, let entry = entries[key], entry.expiresAt > date { return entry.answer }
        try Task.checkCancellation()
        let consumer = UUID()
        let task: Task<Answer, Error>
        if var request = pending[key] {
            request.consumers.insert(consumer)
            pending[key] = request
            task = request.task
        } else {
            task = Task { try await fetch() }
            pending[key] = Pending(task: task, consumers: [consumer])
        }
        return try await withTaskCancellationHandler {
            defer { releaseConsumer(consumer, for: key) }
            let answer = try await task.value
            try Task.checkCancellation()
            if pending[key]?.task == task, ttl > 0 {
                store(answer, for: source, limit: requestLimit, skip: skip, ttl: ttl, at: date)
            }
            return answer
        } onCancel: {
            Task { await self.releaseConsumer(consumer, for: key) }
        }
    }

    private func releaseConsumer(_ consumer: UUID, for key: Key) {
        guard var request = pending[key], request.consumers.remove(consumer) != nil else { return }
        if request.consumers.isEmpty {
            request.task.cancel()
            pending[key] = nil
        } else { pending[key] = request }
    }

    /// The first page stored most recently for a source, whatever its limit and whether it has expired.
    func latestFirstPage(for source: WidgetSource) -> [MetaPreview]? {
        entries.filter { $0.key.source == source && $0.key.skip == 0 }
            .max { $0.value.storedAt < $1.value.storedAt }?
            .value.answer.items
    }

    /// What is left from `offset` on of an addon's answer that began before it and is still fresh; nil when none reaches that far.
    func rest(of source: WidgetSource, from offset: Int, at date: Date) -> [MetaPreview]? {
        guard case .addonCatalog = source else { return nil }
        let covering = entries.filter {
            $0.key.source == source && $0.key.skip < offset && $0.key.skip + $0.value.answer.items.count > offset && $0.value.expiresAt > date
        }
        guard let nearest = covering.max(by: { $0.key.skip < $1.key.skip }) else { return nil }
        return Array(nearest.value.answer.items.dropFirst(offset - nearest.key.skip))
    }

    func store(_ answer: Answer, for source: WidgetSource, limit: Int, skip: Int, ttl: TimeInterval, at date: Date) {
        let key = Key(source: source, limit: limit, skip: skip)
        entries[key] = Entry(answer: answer, expiresAt: date.addingTimeInterval(ttl), storedAt: date)
        guard entries.count > Self.capacity else { return }
        // The least recently stored entries go first; the one just stored is never the one removed.
        let oldestFirst = entries.filter { $0.key != key }.sorted { $0.value.storedAt < $1.value.storedAt }
        for evicted in oldestFirst.prefix(entries.count - Self.capacity) {
            entries[evicted.key] = nil
        }
    }

    func removeAll(waitForPending: Bool = false) async {
        entries = [:]
        let tasks = pending.values.map(\.task)
        pending.removeAll()
        for task in tasks { task.cancel() }
        if waitForPending { for task in tasks { _ = await task.result } }
    }
}

private extension WidgetSource {
    /// Whether the source's `skip` counts entries it does not send on, so a page moves it by the whole limit.
    var countsEntriesLeftOut: Bool {
        if case .tmdbDiscover = self { return true }
        return usesTrakt
    }
}
