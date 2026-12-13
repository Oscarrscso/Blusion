import Foundation
import PlayerKit

/// A request from Siri, Shortcuts, Spotlight or Control Center. The running app applies it on its existing tabs.
public enum AppShortcutRequest: Sendable, Equatable {
    /// Continue the newest item Continue Watching would offer.
    case resumeLatest
    /// Open Search. An empty query opens the field without searching.
    case search(String)
    case openLibrary
    case openBlusionTV
    /// Open a saved title from Spotlight.
    case openDetail(type: String, contentID: String)
    /// Play a finished download opened from its notification.
    case openDownload(UUID)
}

/// The item Resume opens in the stream picker. Chosen with the same rules as Continue Watching.
public struct ResumeCandidate: Sendable, Equatable {
    public var type: String
    public var contentID: String
    public var title: String
    public var poster: URL?
    public var season: Int?
    public var episode: Int?

    public init(type: String, contentID: String, title: String, poster: URL? = nil, season: Int? = nil, episode: Int? = nil) {
        self.type = type
        self.contentID = contentID
        self.title = title
        self.poster = poster
        self.season = season
        self.episode = episode
    }
}

public enum ResumeSelection {
    /// The newest local item Continue Watching would show. Watched, barely started and nearly finished items are left out.
    public static func latest(in records: [WatchProgress]) -> ResumeCandidate? {
        guard let request = ContinueWatchingEntry.merge(local: records, remote: []).first?.request else { return nil }
        return ResumeCandidate(type: request.type, contentID: request.id, title: request.title, poster: request.poster,
                               season: request.season, episode: request.episode)
    }
}

/// Holds shortcut requests until the interface is on screen, including a request that arrives before the tabs exist.
public actor AppShortcutInbox {
    public static let shared = AppShortcutInbox()
    public static let didReceive = Notification.Name("app.blusion.player.shortcut")

    private var pending: [AppShortcutRequest] = []

    public init() {}

    public func submit(_ request: AppShortcutRequest) {
        pending.append(request)
        let name = Self.didReceive
        Task { @MainActor in
            NotificationCenter.default.post(name: name, object: nil)
        }
    }

    public func drain() -> [AppShortcutRequest] {
        defer { pending.removeAll() }
        return pending
    }
}
