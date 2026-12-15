import Foundation
import StremioKit

/// Where a download stands, for the Downloads page's status menu. Queued transfers count as downloading.
enum DownloadStatusFilter: String, CaseIterable, Sendable, Identifiable {
    case all, downloaded, downloading, paused, failed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "All"
        case .downloaded: "Downloaded"
        case .downloading: "Downloading"
        case .paused: "Paused"
        case .failed: "Failed"
        }
    }

    func matches(_ item: DownloadItem) -> Bool {
        switch self {
        case .all: true
        case .downloaded: item.state == .complete
        case .downloading: item.state == .downloading || item.state == .queued
        case .paused: item.state == .paused
        case .failed: item.state == .failed
        }
    }
}

enum DownloadSort: String, CaseIterable, Sendable, Identifiable {
    case recentlyAdded, title, year

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recentlyAdded: "Recently added"
        case .title: "A–Z"
        case .year: "Newest"
        }
    }
}

/// One active filter on the Downloads page, as a chip. `target` is what removing it clears.
struct DownloadFilterChip: Identifiable, Equatable, Sendable {
    enum Target: Equatable, Sendable { case kind, status, years }

    let target: Target
    let label: String

    var id: String {
        switch target {
        case .kind: "kind"
        case .status: "status"
        case .years: "years"
        }
    }
}

/// The Downloads page's filters and sort. It is kept apart from the Library's `LibraryFilter`, so each page keeps its own selection.
struct DownloadFilter: Equatable, Sendable {
    /// Movies or series; nil shows both.
    var kind: LibraryKind?
    var status: DownloadStatusFilter = .all
    /// Inclusive bounds on the release year. A download with no known year is excluded while either bound is set.
    var minimumYear: Int?
    var maximumYear: Int?
    var sort: DownloadSort = .recentlyAdded

    init() {}

    /// Removes every filter and keeps the sort.
    mutating func clearFilters() {
        kind = nil
        status = .all
        minimumYear = nil
        maximumYear = nil
    }

    mutating func remove(_ target: DownloadFilterChip.Target) {
        switch target {
        case .kind: kind = nil
        case .status: status = .all
        case .years:
            minimumYear = nil
            maximumYear = nil
        }
    }

    /// One chip per active filter: the type, the status, then the year span.
    var chips: [DownloadFilterChip] {
        var chips: [DownloadFilterChip] = []
        if let kind { chips.append(DownloadFilterChip(target: .kind, label: kind.title)) }
        if status != .all { chips.append(DownloadFilterChip(target: .status, label: status.title)) }
        if minimumYear != nil || maximumYear != nil {
            chips.append(DownloadFilterChip(target: .years, label: LibraryFiltering.yearSpanLabel(from: minimumYear, to: maximumYear)))
        }
        return chips
    }
}

/// A navigation value stays valid when files finish downloading or are deleted while the show is open.
struct DownloadedShow: Hashable {
    let id: String
    let name: String
}

extension DownloadItem {
    var downloadedShow: DownloadedShow? {
        guard request.type == "series" || request.episode != nil || request.seriesName != nil else { return nil }
        let id = ContentID.seriesID(of: request.id, season: request.season, episode: request.episode)
        return DownloadedShow(id: LibraryItem.identity(type: request.type, contentID: id),
                              name: request.seriesName ?? WatchedCards.showName(in: request.title))
    }

    var episodeNumber: String? {
        guard let episode = request.episode else { return nil }
        return request.season.map { "S\($0)E\(episode)" } ?? "E\(episode)"
    }
}

/// One poster per show. Different copies of a movie keep their own playback and deletion targets.
struct DownloadTitle: Identifiable {
    let id: String
    let item: DownloadItem
    var files: [DownloadItem]

    var show: DownloadedShow? { files.count > 1 ? item.downloadedShow : nil }
    var episodeCount: Int { Set(files.map { $0.episodeNumber ?? $0.request.identity }).count }
}

/// Pure functions behind the Downloads page's filter and sort, so they can be tested without a view.
enum DownloadFiltering {
    /// Keep the order of the filtered results. Transfers remain individually controllable above the poster grid.
    static func titles(from items: [DownloadItem]) -> [DownloadTitle] {
        var titles: [DownloadTitle] = []
        var indices: [String: Int] = [:]
        for item in items where item.state == .complete && item.pendingDeletion != true {
            let key = item.downloadedShow?.id ?? item.id.uuidString
            if let index = indices[key] {
                titles[index].files.append(item)
            } else {
                indices[key] = titles.count
                titles.append(DownloadTitle(id: key, item: item, files: [item]))
            }
        }
        return titles
    }

    static func episodes(of show: DownloadedShow, in items: [DownloadItem]) -> [DownloadItem] {
        items.filter { $0.state == .complete && $0.pendingDeletion != true && $0.downloadedShow?.id == show.id }
            .sorted { lhs, rhs in
                let left = (lhs.request.season ?? 0, lhs.request.episode ?? 0)
                let right = (rhs.request.season ?? 0, rhs.request.episode ?? 0)
                return left < right
            }
    }

    /// The year a download's title was released in, from the request's release string.
    static func year(of item: DownloadItem) -> Int? {
        LibraryFiltering.year(from: item.request.year)
    }

    static func apply(_ filter: DownloadFilter, to items: [DownloadItem]) -> [DownloadItem] {
        sorted(items.filter { matches($0, filter) }, by: filter.sort)
    }

    static func matches(_ item: DownloadItem, _ filter: DownloadFilter) -> Bool {
        if let kind = filter.kind, LibraryKind(type: item.request.type) != kind { return false }
        guard filter.status.matches(item) else { return false }
        if filter.minimumYear != nil || filter.maximumYear != nil {
            guard let released = year(of: item) else { return false }
            if let low = filter.minimumYear, released < low { return false }
            if let high = filter.maximumYear, released > high { return false }
        }
        return true
    }

    /// Sorts by one key. Titles group an episodes' show together in episode order; a missing year sorts last.
    static func sorted(_ items: [DownloadItem], by sort: DownloadSort) -> [DownloadItem] {
        items.sorted { lhs, rhs in
            switch sort {
            case .recentlyAdded:
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            case .year:
                let (left, right) = (year(of: lhs) ?? Int.min, year(of: rhs) ?? Int.min)
                if left != right { return left > right }
            case .title:
                break
            }
            let byTitle = sortTitle(lhs.request).localizedStandardCompare(sortTitle(rhs.request))
            if byTitle != .orderedSame { return byTitle == .orderedAscending }
            let (leftSeason, rightSeason) = (lhs.request.season ?? 0, rhs.request.season ?? 0)
            if leftSeason != rightSeason { return leftSeason < rightSeason }
            let (leftEpisode, rightEpisode) = (lhs.request.episode ?? 0, rhs.request.episode ?? 0)
            if leftEpisode != rightEpisode { return leftEpisode < rightEpisode }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private static func sortTitle(_ request: StreamRequest) -> String {
        guard request.type == "series" else { return request.title }
        return request.seriesName ?? WatchedCards.showName(in: request.title)
    }
}
