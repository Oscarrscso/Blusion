import CoreSpotlight
import Features
import StremioKit
import UniformTypeIdentifiers

/// Writes saved titles into Spotlight and removes those that are no longer saved. Spotlight can refuse a write: the library itself is
/// already saved.
private enum LibrarySpotlightIndexer {
    private static let domain = "app.blusion.library"

    static func add(_ items: [LibraryItem]) async {
        let searchable = LibrarySpotlightCatalog.entries(for: items).map { entry in
            let kind = UTType(entry.type == "series" ? "public.tv-show" : "public.movie") ?? .content
            let attributes = CSSearchableItemAttributeSet(contentType: kind)
            attributes.title = entry.title
            attributes.thumbnailURL = entry.poster
            attributes.keywords = entry.genres
            if let year = entry.year { attributes.contentDescription = year }
            return CSSearchableItem(uniqueIdentifier: entry.identifier, domainIdentifier: domain, attributeSet: attributes)
        }
        if !searchable.isEmpty { try? await CSSearchableIndex.default().indexSearchableItems(searchable) }
    }

    static func remove(_ items: [LibraryItem]) async {
        let identifiers = LibrarySpotlightCatalog.entries(for: items).map(\.identifier)
        if !identifiers.isEmpty { try? await CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: identifiers) }
    }

    static func removeAll() async {
        try? await CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [domain])
    }
}

/// Keeps Spotlight in step with the library. A change writes only the titles it touched and does not wait for Spotlight. Reads pass through.
actor SpotlightIndexingLibrary: LibraryStore {
    private let base: any LibraryStore
    private var lastWrite: Task<Void, Never>?

    init(_ base: any LibraryStore) {
        self.base = base
    }

    /// Indexes the whole library again, for titles saved on another device and writes Spotlight refused.
    func reindex() {
        write { [base] in
            let saved = await base.all()
            await LibrarySpotlightIndexer.removeAll()
            await LibrarySpotlightIndexer.add(saved)
        }
    }

    func all() async -> [LibraryItem] { await base.all() }

    func contains(_ id: String) async -> Bool { await base.contains(id) }

    func add(_ item: LibraryItem) async {
        await add([item])
    }

    func add(_ items: [LibraryItem]) async {
        guard !items.isEmpty else { return }
        await base.add(items)
        write { await LibrarySpotlightIndexer.add(items) }
    }

    func remove(_ id: String) async {
        let removed = await base.all().filter { $0.id == id }
        await base.remove(id)
        write { await LibrarySpotlightIndexer.remove(removed) }
    }

    /// Waits for Spotlight, so a reset leaves nothing behind.
    func clear() async {
        await base.clear()
        write { await LibrarySpotlightIndexer.removeAll() }
        await lastWrite?.value
    }

    /// Spotlight writes run one at a time, in the order the library changed.
    private func write(_ work: @escaping @Sendable () async -> Void) {
        lastWrite = Task(priority: .utility) { [lastWrite] in
            await lastWrite?.value
            await work()
        }
    }
}
