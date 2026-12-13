import Foundation
import StremioKit

/// What Spotlight can show for a saved title. The library does not keep a synopsis, so none is indexed.
public struct LibrarySpotlightEntry: Sendable, Equatable {
    public var identifier: String
    public var title: String
    public var type: String
    public var contentID: String
    public var year: String?
    public var poster: URL?
    public var genres: [String]

    public init(identifier: String, title: String, type: String, contentID: String, year: String? = nil, poster: URL? = nil,
                genres: [String] = []) {
        self.identifier = identifier
        self.title = title
        self.type = type
        self.contentID = contentID
        self.year = year
        self.poster = poster
        self.genres = genres
    }
}

/// The saved title a Spotlight result should open.
public struct SpotlightTitleRef: Sendable, Equatable {
    public var type: String
    public var contentID: String

    public init(type: String, contentID: String) {
        self.type = type
        self.contentID = contentID
    }
}

public enum LibrarySpotlightCatalog {
    /// One entry per saved title that has a name, type and id. The identifier is a `detail:` launch route.
    public static func entries(for items: [LibraryItem]) -> [LibrarySpotlightEntry] {
        items.compactMap { item in
            let type = item.type.trimmingCharacters(in: .whitespacesAndNewlines)
            let contentID = item.contentID.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !type.isEmpty, !contentID.isEmpty, !title.isEmpty else { return nil }
            let year = item.releaseInfo?.trimmingCharacters(in: .whitespacesAndNewlines)
            return LibrarySpotlightEntry(identifier: "detail:\(type):\(contentID)", title: title, type: type, contentID: contentID,
                                        year: year?.isEmpty == false ? year : nil, poster: item.poster, genres: item.genres)
        }
    }

    /// The title encoded in a Spotlight identifier. nil when it is not a detail route.
    public static func detail(for identifier: String) -> SpotlightTitleRef? {
        guard let detail = LaunchRoute.parse(identifier)?.detail, !detail.type.isEmpty, !detail.id.isEmpty else { return nil }
        return SpotlightTitleRef(type: detail.type, contentID: detail.id)
    }
}
