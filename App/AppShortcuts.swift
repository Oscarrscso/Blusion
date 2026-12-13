import AppIntents
import Features

/// Shortcuts the system offers in Siri, the Shortcuts app, Spotlight and Control Center without extra setup.
struct BlusionShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ResumeBlusionIntent(), phrases: [
            "Resume in \(.applicationName)",
            "Continue watching in \(.applicationName)",
        ], shortTitle: "Resume", systemImageName: "play.fill")
        AppShortcut(intent: SearchBlusionIntent(), phrases: [
            "Search in \(.applicationName)",
            "Search \(.applicationName)",
        ], shortTitle: "Search", systemImageName: "magnifyingglass")
        AppShortcut(intent: OpenLibraryIntent(), phrases: [
            "Open Library in \(.applicationName)",
            "Open my library in \(.applicationName)",
        ], shortTitle: "Library", systemImageName: "books.vertical")
        AppShortcut(intent: OpenBlusionTVIntent(), phrases: [
            "Open \(.applicationName) TV",
            "Open TV in \(.applicationName)",
        ], shortTitle: "Blusion TV", systemImageName: "tv")
    }
}

struct ResumeBlusionIntent: AppIntent {
    static let title: LocalizedStringResource = "Resume in Blusion"
    static let description = IntentDescription("Continues the last item from Continue Watching.")
    static let supportedModes: IntentModes = .foreground

    func perform() async throws -> some IntentResult {
        await AppShortcutInbox.shared.submit(.resumeLatest)
        return .result()
    }
}

struct SearchBlusionIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Blusion"
    static let description = IntentDescription("Opens Blusion search.")
    static let supportedModes: IntentModes = .foreground

    @Parameter(title: "Query", default: "")
    var query: String

    func perform() async throws -> some IntentResult {
        await AppShortcutInbox.shared.submit(.search(query))
        return .result()
    }
}

struct OpenLibraryIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Library"
    static let description = IntentDescription("Opens the Library tab.")
    static let supportedModes: IntentModes = .foreground

    func perform() async throws -> some IntentResult {
        await AppShortcutInbox.shared.submit(.openLibrary)
        return .result()
    }
}

struct OpenBlusionTVIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Blusion TV"
    static let description = IntentDescription("Opens the Blusion TV guide.")
    static let supportedModes: IntentModes = .foreground

    func perform() async throws -> some IntentResult {
        await AppShortcutInbox.shared.submit(.openBlusionTV)
        return .result()
    }
}
