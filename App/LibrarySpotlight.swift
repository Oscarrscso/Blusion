import CoreSpotlight
import Features
import StremioKit
import UniformTypeIdentifiers

/// Writes the saved library into Spotlight and removes entries that are no longer saved.
enum LibrarySpotlightIndexer {
    private static let domain = "app.blusion.library"

    static func sync(_ items: [LibraryItem]) async {
        let searchable = LibrarySpotlightCatalog.entries(for: items).map { entry in
            let kind = UTType(entry.type == "series" ? "public.tv-show" : "public.movie") ?? .content
            let attributes = CSSearchableItemAttributeSet(contentType: kind)
            attributes.title = entry.title
            attributes.thumbnailURL = entry.poster
            attributes.keywords = entry.genres
            if let year = entry.year { attributes.contentDescription = year }
            return CSSearchableItem(uniqueIdentifier: entry.identifier, domainIdentifier: domain, attributeSet: attributes)
        }
        let index = CSSearchableIndex.default()
        do {
            try await index.deleteSearchableItems(withDomainIdentifiers: [domain])
            if !searchable.isEmpty { try await index.indexSearchableItems(searchable) }
        } catch {
            // Spotlight can refuse a write. The library itself is already saved.
        }
    }
}

/// Reindexes Spotlight after each library change. Reads pass through.
actor SpotlightIndexingLibrary: LibraryStore {
    private let base: any LibraryStore

    init(_ base: any LibraryStore) {
        self.base = base
    }

    func all() async -> [LibraryItem] { await base.all() }

    func contains(_ id: String) async -> Bool { await base.contains(id) }

    func add(_ item: LibraryItem) async {
        await base.add(item)
        await LibrarySpotlightIndexer.sync(await base.all())
    }

    func add(_ items: [LibraryItem]) async {
        await base.add(items)
        await LibrarySpotlightIndexer.sync(await base.all())
    }

    func remove(_ id: String) async {
        await base.remove(id)
        await LibrarySpotlightIndexer.sync(await base.all())
    }

    func clear() async {
        await base.clear()
        await LibrarySpotlightIndexer.sync([])
    }
}
