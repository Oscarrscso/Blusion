import Foundation
import Observation
import PlayerKit
import StremioKit

/// Which titles are saved and where each series resumes, kept current so screens and card menus can read them without waiting.
@MainActor
@Observable
final class TitleActions {
    /// `type/id` of every saved title.
    private(set) var savedIdentities: Set<String> = []
    /// Home, Library and the resume bar need to refresh even when only an episode changed.
    private(set) var progressDates: [String: Date] = [:]
    /// `type/id` of every series in progress, with what Play resumes there: "S2E4 | 23m left", or the episode alone before it is started.
    private(set) var resumeLines: [String: String] = [:]

    private let services: AppServices

    init(services: AppServices) {
        self.services = services
    }

    /// Reads the library and the watch history again. Call when a screen appears, since other screens change them too.
    func refresh(progress: [WatchProgress]? = nil) async {
        savedIdentities = Set(await services.library.all().map(\.id))
        let records: [WatchProgress]
        if let progress { records = progress } else { records = await services.progress.all() }
        progressDates = Dictionary(records.map { ($0.id, $0.updatedAt) }, uniquingKeysWith: max)
        resumeLines = Self.resumeLines(from: records)
    }

    /// The episode a series resumes at and the time left on it, as Play's second line gives them on the title's page.
    func resumeLine(for item: MetaPreview) -> String? {
        resumeLines[LibraryItem.identity(type: item.type, contentID: item.id)]
    }

    /// Each series' most recent unfinished episode: one partly played, or the next one queued after a completion.
    static func resumeLines(from records: [WatchProgress]) -> [String: String] {
        var latest: [String: WatchProgress] = [:]
        for record in records where !record.isWatched {
            let isStarted = record.duration > 0 && record.position > 0
            guard isStarted || record.isQueuedForContinue, record.season != nil, record.episode != nil,
                  let show = showID(of: record) else { continue }
            let key = LibraryItem.identity(type: "series", contentID: show)
            if let current = latest[key], current.updatedAt >= record.updatedAt { continue }
            latest[key] = record
        }
        return latest.compactMapValues { record in
            guard let season = record.season, let episode = record.episode else { return nil }
            let code = "S\(season)E\(episode)"
            guard record.duration > 0, record.position > 0, record.position.isFinite, record.duration.isFinite else { return code }
            let minutes = max(1, ((record.duration - record.position) / 60).rounded(.up))
            return "\(code) | \(minutes.formatted(.number.precision(.fractionLength(0))))m left"
        }
    }

    /// The show an episode record belongs to. An episode's id is its show's id plus `:season:episode`, whatever the addon's id scheme
    /// (`ContentID` only understands IMDb ones), so the suffix comes off by what the record says it is.
    private static func showID(of record: WatchProgress) -> String? {
        guard record.type == "series" else { return nil }
        if let season = record.season, let episode = record.episode {
            let suffix = ":\(season):\(episode)"
            if record.contentID.hasSuffix(suffix), record.contentID.count > suffix.count { return String(record.contentID.dropLast(suffix.count)) }
        }
        return record.seriesID
    }
}
