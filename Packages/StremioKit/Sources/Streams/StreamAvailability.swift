import Foundation

/// Cache readiness reported by an addon's display metadata, or `.unknown` when the stream carries no cache marker.
public enum StreamCacheStatus: String, Sendable, Equatable, Hashable, Codable {
    case cached
    case uncached
    case unknown
}

/// Addons report cache readiness in their display metadata. Unmarked HTTP streams
/// remain usable; HTTP download placeholders block automatic starts. Torrents need a playable server route.
public enum StreamAvailability {
    public static func canStartAutomatically(_ item: RankedStream) -> Bool {
        item.route.isWatchable && (item.cacheStatus != .uncached || isTorrent(item.stream))
    }

    public static func automaticCandidates(from items: [RankedStream]) -> [RankedStream] {
        items.filter(canStartAutomatically)
    }

    /// Read from the stream's text: `RankedStream.cacheStatus` keeps the answer, so a ranking does not read it again.
    public static func cacheStatus(for stream: AddonStream) -> StreamCacheStatus {
        switch stream.source {
        case .direct, .torrent:
            let text = [stream.name, stream.description].compactMap { $0 }.joined(separator: "\n")
            let torBox = TorBoxCache.detect(in: stream)
            if torBox == .notCached || text.unicodeScalars.contains("\u{23F3}") || text.unicodeScalars.contains("\u{231B}")
                || StreamDelivery.matches(uncachedMark, in: text) { return .uncached }
            if torBox == .cached || text.unicodeScalars.contains("\u{26A1}") || StreamDelivery.matches(cachedMark, in: text) { return .cached }
            return .unknown
        case .youtube, .external, .archive:
            return .unknown
        }
    }

    /// An uncached torrent can play through the configured streaming server; an HTTP download placeholder cannot.
    private static func isTorrent(_ stream: AddonStream) -> Bool {
        if case .torrent = stream.source { return true }
        return false
    }

    private static let uncachedMark = try? NSRegularExpression(
        pattern: #"\b(?:uncached|not[ _-]?cached)\b|\bcached\s*[:=]\s*(?:no|false|0)\b|\[(?:TB|RD|AD|PM|TRB|TORBOX)\s+download\]"#,
        options: .caseInsensitive)
    private static let cachedMark = try? NSRegularExpression(pattern: #"\bcached\b|\[(?:TB|RD|AD|PM|TRB|TORBOX)\+\]"#, options: .caseInsensitive)
}
