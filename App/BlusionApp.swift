import CoreSpotlight
import SwiftUI
import UserNotifications
import Features
import StremioKit
import UIKit
import SafariServices

@main
struct BlusionApp: App {
    @UIApplicationDelegateAdaptor(DownloadAppDelegate.self) private var appDelegate
    @State private var environment = AppEnvironment.make()

    init() {
        // Before any view reads the look, so poster choices saved under their old keys carry over.
        AppearancePreferences.migratePosterArtwork()
        #if targetEnvironment(macCatalyst)
        // Sheets with Save/Cancel still need their native controls, without a grey background or separator.
        let appearance = UINavigationBarAppearance()
        appearance.configureWithTransparentBackground()
        appearance.shadowColor = .clear
        let navigationBar = UINavigationBar.appearance()
        navigationBar.standardAppearance = appearance
        navigationBar.scrollEdgeAppearance = appearance
        navigationBar.compactAppearance = appearance
        navigationBar.compactScrollEdgeAppearance = appearance
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView(environment: environment)
        }
        .defaultSize(Self.defaultWindowSize)
        .commands { BlusionCommands() }
    }

    /// 1280x800 where it fits. The Mac trims a new window that is too tall for the screen but not one that is too wide, and
    /// a Dock at the side takes some of the width: nine tenths of the screen leaves room for it.
    // Xcode 27.2's SDK deprecates UIScreen.main on Mac Catalyst too, and warnings are errors; compilers without @diagnose
    // (Xcode 26) never warn about it there.
    #if hasAttribute(diagnose)
    @diagnose(DeprecatedDeclaration, as: ignored)
    #endif
    private static var defaultWindowSize: CGSize {
        #if targetEnvironment(macCatalyst)
        // No scene is connected this early, so there is no screen to reach through one: UIScreen.main is the only way to ask.
        let screen = UIScreen.main.bounds.size
        return CGSize(width: min(1280, screen.width * 0.9), height: min(800, screen.height * 0.9))
        #else
        return CGSize(width: 1280, height: 800)
        #endif
    }
}

/// Loads installed addons before showing the tabs, so the first screen never flashes an empty state.
struct RootView: View {
    let environment: AppEnvironment
    @State private var isReady = false
    @State private var addonLink: String?
    @State private var userStateRevision = 0
    @State private var pendingPlayerURLs: [URL] = []
    @State private var showsSplash = true
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The OMDb and TMDb review services from the saved keys. Run at launch, and again when settings or secrets change on another device.
    private func reloadReviewServices() async {
        let settings = await environment.services.settings.load()
        await environment.services.posterRatings.setReviewServices(
            omdb: settings.omdbAPIKey.map { OMDbRatings(client: environment.services.client, apiKey: $0) },
            tmdb: settings.tmdbReadToken.map { TMDbRatings(client: environment.services.client, readAccessToken: $0) })
    }

    /// Starts the daily IMDb ratings check without waiting for it: the download and the import run off the main actor, and a check that
    /// is not due (the last one was under 24 hours ago) returns at once. At launch it waits for Home's rows first (at most 30 seconds),
    /// so on a fresh install the large download does not slow Home's first load.
    private func refreshIMDbDataset() {
        let ratings = environment.services.posterRatings
        Task(priority: .utility) {
            await HomeStartup.shared.waitUntilSettled()
            await ratings.refreshIMDbDataset()
        }
    }

    /// Brings Spotlight up to date with the saved library once Home's rows are in, so it holds up neither them nor the splash. UI tests have
    /// no index.
    private func reindexLibrary() {
        guard let library = environment.services.library as? SpotlightIndexingLibrary else { return }
        Task(priority: .utility) {
            await HomeStartup.shared.waitUntilSettled()
            await library.reindex()
        }
    }

    /// Holds the logo over the tabs until Home's first row has answered (at most 1.5 s), so what shows past it is content, then lets it
    /// go at the Appearance animation speed. A launch that opens on another tab lets it go at once.
    private func hideSplash() async {
        let appearance = AppearancePreferences.saved()
        if environment.launchRoute == .home, appearance.startTab == .home {
            let deadline = ContinuousClock.now + .milliseconds(1500)
            while !HomeStartup.shared.isSettled, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        let speed = appearance.animationSpeed.factor
        withAnimation(speed == 0 ? nil : .easeOut(duration: 0.3).speed(speed)) { showsSplash = false }
    }

    var body: some View {
        ZStack {
            if isReady {
                RootTabView(services: environment.services, route: environment.launchRoute,
                            addonLink: $addonLink, userStateRevision: userStateRevision)
                    .environment(environment.services.downloads!)
            }
            if showsSplash {
                LaunchSplash()
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 1.15)))
                    .zIndex(1)
            }
        }
        #if targetEnvironment(macCatalyst)
        .modifier(MacWindowSize())
        .background(MacTitlebar())
        #else
        // Portrait Orientation Lock lifted while the app is open: each turn of the device asks iOS to read its orientation again.
        .onAppear { UIDevice.current.beginGeneratingDeviceOrientationNotifications() }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            InterfaceRotation.refresh()
        }
        #endif
        .environment(\.openURL, OpenURLAction { url in
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return .systemAction }
            // Present over the current screen, including links inside an existing sheet.
            guard var presenter = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive })?
                .windows.first(where: \.isKeyWindow)?.rootViewController else { return .systemAction }
            while let presented = presenter.presentedViewController {
                presenter = presented
            }
            let browser = SFSafariViewController(url: url)
            browser.modalPresentationStyle = .pageSheet
            presenter.present(browser, animated: true)
            return .handled
        })
        .task {
            try? await environment.services.registry.load()
            environment.services.posterRatings.apply(AppearancePreferences.saved())
            await reloadReviewServices()
            await environment.seedDefaultAddons()
            isReady = true
            Task { await hideSplash() }
            refreshIMDbDataset()
            reindexLibrary()
            #if targetEnvironment(macCatalyst)
            if ProcessInfo.processInfo.environment["BLUSION_WINDOW_SIZE"] == nil {
                for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                    scene.sizeRestrictions?.minimumSize = CGSize(width: 800, height: 600)
                }
            }
            #endif
        }
        // An app left open for days is still checked once a day: coming back to the front asks again, and the 24-hour rule decides.
        .onChange(of: scenePhase) { _, phase in
            #if !targetEnvironment(macCatalyst)
            // Back from Control Center, where the lock may just have been turned off.
            if phase == .active { InterfaceRotation.refresh() }
            #endif
            if phase == .active, isReady { refreshIMDbDataset() }
            guard isReady else { return }
            let sync = environment.services.traktSync
            if phase == .background {
                // Playback positions wait before being sent; leaving the app would otherwise strand them until it is next opened.
                let task = BackgroundFlushTask()
                Task {
                    await sync.flush()
                    task.end()
                }
            } else if phase == .active {
                Task { await sync.resume() }
            }
        }
        .onChange(of: isReady) { _, ready in
            guard ready else { return }
            let callbacks = pendingPlayerURLs
            pendingPlayerURLs = []
            for url in callbacks { handlePlayerCallback(url) }
        }
        // Settings or secrets changed on the user's other device (iCloud): reread them here.
        .onReceive(NotificationCenter.default.publisher(for: .cloudSecretsDidChange)) { _ in
            userStateRevision += 1
            Task {
                await environment.services.traktAccount.credentialsDidChangeElsewhere()
                await environment.services.trakt.clearCache()
                await environment.services.widgetContent.forgetEverything()
                await reloadReviewServices()
                environment.services.posterRatings.settingsDidChangeElsewhere()
            }
        }
        // The player app calls back here with where the viewer stopped (blusion://x-callback-url/handoff/...).
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            guard let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                  let title = LibrarySpotlightCatalog.detail(for: identifier) else { return }
            Task { await AppShortcutInbox.shared.submit(.openDetail(type: title.type, contentID: title.contentID)) }
        }
        .onOpenURL { url in
            if let link = AddonLink.installText(from: url) {
                addonLink = link
                return
            }
            if isReady { handlePlayerCallback(url) } else { pendingPlayerURLs.append(url) }
        }
    }

    private func handlePlayerCallback(_ url: URL) {
        Task {
            // Let the tabs register their result observers when a callback cold-launches Blusion.
            await Task.yield()
            if await PlaybackHandoffCenter(services: environment.services).handle(url) { userStateRevision += 1 }
        }
    }
}

@MainActor
private final class BackgroundFlushTask {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    init() {
        identifier = UIApplication.shared.beginBackgroundTask { [weak self] in self?.end() }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

/// The launch screen carried on in SwiftUI while the app loads: the same colour and the same logo at its own size, centred on the whole
/// window as the system centres it, so the handoff from the launch screen does not move a pixel.
private struct LaunchSplash: View {
    var body: some View {
        ZStack {
            Color("LaunchBackground")
            Image("LaunchLogo")
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityElement()
        .accessibilityLabel("Loading")
        .accessibilityIdentifier("root.loading")
    }
}

#if targetEnvironment(macCatalyst)
private struct MacTitlebar: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { TitlebarView() }
    func updateUIView(_ view: UIView, context: Context) {}

    private final class TitlebarView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // SwiftUI can recreate the Catalyst toolbar when a tab's controls change.
            window?.windowScene?.titlebar?.titleVisibility = .hidden
            if window?.windowScene?.titlebar?.toolbar != nil {
                window?.windowScene?.titlebar?.toolbar = nil
            }
            hideNativeTabs(in: window?.rootViewController)
        }

        private func hideNativeTabs(in controller: UIViewController?) {
            guard let controller else { return }
            if let tabs = controller as? UITabBarController, !tabs.isTabBarHidden {
                tabs.setTabBarHidden(true, animated: false)
            }
            for child in controller.children { hideNativeTabs(in: child) }
        }
    }
}

/// A Mac window can be no larger than what it shows, and the first thing this app shows is the launch splash: without room
/// to grow the window opens 16 points wide and ignores the default size. A snapshot run sets its own size (`DebugSnapshot`).
private struct MacWindowSize: ViewModifier {
    private let applies = ProcessInfo.processInfo.environment["BLUSION_WINDOW_SIZE"] == nil

    func body(content: Content) -> some View {
        if applies {
            content.frame(minWidth: 800, maxWidth: .infinity, minHeight: 600, maxHeight: .infinity)
        } else {
            content
        }
    }
}
#endif

#if !targetEnvironment(macCatalyst)
/// Asks iOS to check the window's orientation against the device's again. iOS does not always do so when Portrait Orientation Lock is
/// turned off while the app is open, which left the app upright until it was reopened. This never overrides the lock: with it on, the
/// system keeps the window as it is. A Mac window does not rotate, so this is iPhone and iPad only.
@MainActor
enum InterfaceRotation {
    static func refresh() {
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                var controller = window.rootViewController
                while let current = controller {
                    current.setNeedsUpdateOfSupportedInterfaceOrientations()
                    controller = current.presentedViewController
                }
            }
        }
    }
}
#endif

/// UIKit reconnects the same URLSession after a system relaunch; its completion is released after the event stream drains.
@MainActor
enum DownloadBackgroundEvents {
    static var pending: (() -> Void)?
    static weak var manager: DownloadManager? {
        didSet { if let pending, let manager { manager.backgroundCompletion = pending; self.pending = nil } }
    }
}

final class DownloadAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    // The completion-handler forms, not the async ones: the async forms finish off the main thread, and UserNotifications then
    // stops the app with "Call must be made on main thread" when a notification is tapped.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let raw = response.notification.request.content.userInfo["download"] as? String
        completionHandler()
        guard let raw, let id = UUID(uuidString: raw) else { return }
        Task { await AppShortcutInbox.shared.submit(.openDownload(id)) }
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == DownloadSession.identifier else { completionHandler(); return }
        if let manager = DownloadBackgroundEvents.manager {
            manager.backgroundCompletion = completionHandler
            Task { await manager.start() }
        } else { DownloadBackgroundEvents.pending = completionHandler }
    }
}
