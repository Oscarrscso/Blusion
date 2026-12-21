#if canImport(UIKit)
import SwiftUI
import StremioKit
import PlayerKit

/// Library shows transfers and saved titles. A pushed show reads its episodes from the same local queue.
struct DownloadsView: View {
    let services: AppServices
    let filter: DownloadFilter
    /// Clears the Downloads filter, for when it hides every download.
    let clearFilters: () -> Void
    var show: DownloadedShow?
    @Environment(\.dismiss) private var dismiss
    @State private var details: DownloadItem?
    @State private var plan: PlaybackPlan?
    @State private var progress: [String: WatchProgress] = [:]
    @State private var addonNames: [UUID: String] = [:]
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.layoutMetrics) private var metrics
    @Environment(\.isLandscape) private var isLandscape

    var body: some View {
        content
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                await services.downloads?.start()
                await loadDetails()
            }
            .fullScreenCover(item: $plan, onDismiss: { Task { await loadDetails() } }) {
                PlayerScreen(plan: $0, services: services)
            }
            .sheet(item: $details) { item in
                NavigationStack {
                    ScrollView {
                        DownloadFileDetails(item: item, progress: progress[item.request.identity], addonName: addonNames[item.addonID])
                            .padding(metrics.pageMargin)
                    }
                    .screenBackground(reservesNavigationSpace: false)
                    .navigationTitle(item.request.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { details = nil } }
                    }
                }
            }
            .downloadErrors(services.downloads)
    }

    @ViewBuilder private var content: some View {
        if let manager = services.downloads {
            let visible = manager.items.filter { $0.pendingDeletion != true }
            let shown = DownloadFiltering.apply(filter, to: visible)
            if let show {
                episodePage(show, items: DownloadFiltering.episodes(of: show, in: shown), manager: manager)
            } else if visible.isEmpty {
                EmptyStateLayout(title: "No Downloads", systemImage: "arrow.down.circle", message: nil) { EmptyView() }
                    .accessibilityIdentifier("library.downloads.empty")
            } else if shown.isEmpty {
                EmptyStateLayout(title: "No downloads match", systemImage: "line.3.horizontal.decrease.circle", message: "Try removing a filter.") {
                    Button("Clear Filters", action: clearFilters)
                        .buttonStyle(.primaryActionCompact)
                        .accessibilityIdentifier("library.downloads.noMatches.clear")
                }
                .accessibilityIdentifier("library.downloads.noMatches")
            } else {
                let transfers = shown.filter { $0.state != .complete }
                let titles = DownloadFiltering.titles(from: shown)
                VStack(alignment: .leading, spacing: metrics.shelfSpacing) {
                    if !transfers.isEmpty { fileRows(transfers, manager: manager) }
                    if !titles.isEmpty {
                        VStack(alignment: .leading, spacing: metrics.headerSpacing) {
                            if !transfers.isEmpty { SectionHeader("Downloaded") }
                            LazyVGrid(columns: GridFill.filling(metrics.gridColumns(for: .poster, inLandscape: isLandscape)),
                                      spacing: metrics.cardSpacing) {
                                ForEach(titles) { title in
                                    DownloadPoster(title: title, manager: manager, play: { play(title.item, manager: manager) },
                                                   details: { details = title.item })
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, metrics.gridPageMargin)
            }
        }
    }

    private func episodePage(_ show: DownloadedShow, items: [DownloadItem], manager: DownloadManager) -> some View {
        let seasons = Dictionary(grouping: items) { $0.request.season ?? -1 }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: metrics.shelfSpacing) {
                Text(show.name)
                    .appFont(.largeTitle)
                    .accessibilityAddTraits(.isHeader)
                ForEach(seasons.keys.sorted(), id: \.self) { season in
                    VStack(alignment: .leading, spacing: metrics.headerSpacing) {
                        SectionHeader(season < 0 ? "Episodes" : season == 0 ? "Specials" : "Season \(season)")
                        fileRows(seasons[season] ?? [], manager: manager)
                    }
                }
            }
            .padding(.horizontal, metrics.gridPageMargin)
            .padding(.bottom, Theme.Spacing.l)
        }
        .scrollIndicators(.visible, axes: .vertical)
        .scrollIndicatorsFlash(onAppear: true)
        .trackLandscapeTabScroll()
        .screenBackground()
        .browsePageTopMargin()
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: manager.isReady && items.isEmpty && plan == nil, initial: true) { _, empty in
            if empty { dismiss() }
        }
        .accessibilityIdentifier("downloads.show.\(show.id)")
    }

    private func fileRows(_ items: [DownloadItem], manager: DownloadManager) -> some View {
        LazyVGrid(columns: columns, spacing: metrics.cardSpacing) {
            ForEach(items) { item in
                DownloadCard(item: item, manager: manager, progress: progress[item.request.identity],
                             addonName: addonNames[item.addonID], thumbnailWidth: thumbnailWidth) {
                    play(item, manager: manager)
                }
            }
        }
    }

    private func play(_ item: DownloadItem, manager: DownloadManager) {
        Haptics.play(.buttons)
        Task { plan = await manager.plan(for: item.id) }
    }

    /// A phone in portrait lists one card across. Turned sideways, or on a Mac or iPad, cards sit in as many columns as fit, so each is wide
    /// enough for its thumbnail and text, and the extra width is used rather than left empty.
    private var columns: [GridItem] {
        let wide = metrics.isRegular || isLandscape
        let size: GridItem.Size = wide ? .adaptive(minimum: metrics.isRegular ? 440 : 340) : .flexible()
        return [GridItem(size, spacing: metrics.cardSpacing, alignment: .top)]
    }

    /// The transfer thumbnail grows with its card.
    private var thumbnailWidth: CGFloat {
        metrics.isRegular ? 200 : isLandscape ? 160 : 132
    }

    private func loadDetails() async {
        let records = await services.progress.all()
        progress = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { $0.updatedAt > $1.updatedAt ? $0 : $1 })
        addonNames = Dictionary(await services.registry.addons.map { ($0.id, Redactor.redact(text: $0.name)) },
                               uniquingKeysWith: { first, _ in first })
    }
}

private struct DownloadPoster: View {
    let title: DownloadTitle
    let manager: DownloadManager
    let play: () -> Void
    let details: () -> Void
    @Environment(AppRouter.self) private var router
    @Environment(\.layoutMetrics) private var metrics

    private var item: DownloadItem { title.item }

    private var artwork: MetaPreview {
        var preview = item.titlePreview
        if let file = title.files.lazy.compactMap({ manager.artworkURL(for: $0) }).first {
            preview.background = file
        }
        return preview
    }

    var body: some View {
        if let show = title.show {
            let count = title.episodeCount
            let label = count == 1 ? "1 episode" : "\(count) episodes"
            NavigationLink(value: show) {
                MediaCard(item: artwork, showsTitle: true, showsRating: false, subtitle: label)
                    .stretched()
                    .overlay(alignment: .topTrailing) {
                        Badge("\(count)", systemImage: "square.stack.fill")
                            .background(.black.opacity(0.55), in: ScaledCapsule(scale: metrics.cornerScale(for: .filters)))
                            .padding(Theme.Spacing.s)
                    }
            }
            .buttonStyle(PressableCardStyle.poster)
            .simultaneousGesture(TapGesture().onEnded { Haptics.play(.titles) })
            .accessibilityLabel("\(show.name), \(label)")
            .accessibilityIdentifier("download.show.\(show.id)")
            .contextMenu { openTitle }
        } else {
            Button(action: play) {
                MediaCard(item: artwork, showsTitle: true, showsRating: false,
                          subtitle: item.episodeNumber ?? item.mediaDetails?["Resolution"] ?? item.fileFormat)
                    .stretched()
            }
            .buttonStyle(PressableCardStyle.poster)
            .accessibilityLabel("Play \(item.titlePreview.name) \(item.episodeNumber ?? "")")
            .accessibilityIdentifier("download.\(item.id.uuidString)")
            .contextMenu { actions }
            .overlay(alignment: .topTrailing) {
                Menu { actions } label: {
                    let shape = ScaledCapsule(scale: metrics.circularButtonScale(for: .actionButtons))
                    Image(systemName: "ellipsis")
                        .appFont(.smallStrong)
                        .foregroundStyle(.white)
                        .frame(width: Theme.Spacing.xxl, height: Theme.Spacing.xxl)
                        .buttonSurface(CircleActionButton.glass, in: shape)
                        .glassHover(shape)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.hoverPlain)
                .accessibilityLabel("Download options")
            }
        }
    }

    private var openTitle: some View {
        Button("Open Title", systemImage: "info.circle") {
            Haptics.play(.titles)
            router.libraryPath.append(item.titlePreview)
        }
    }

    @ViewBuilder private var actions: some View {
        Button("Play", systemImage: "play.fill", action: play)
        Button("Delete", systemImage: "trash", role: .destructive) {
            Haptics.play(.buttons)
            Task { await manager.delete(item.id) }
        }
        Button("Details", systemImage: "list.bullet", action: details)
        openTitle
    }
}

/// Settings → Downloads: which app downloads, episodes apart from everything else, when downloads may run and be removed, and the space
/// they take.
struct DownloadSettingsPage: View {
    let services: AppServices
    @State private var app: DownloadApp = .blusion
    @State private var episodeApp: DownloadApp = .blusion
    @State private var quality: PlayQuality = .dataSaver
    @State private var cellular = false
    @State private var deleteWatched = false
    @State private var confirmsDelete = false
    var body: some View {
        SettingsList {
            SettingsSection("Download With") {
                appChoice("Movies & More", id: "settings.downloads.app", selection: Binding(get: { app }, set: { value in
                    Haptics.play(.choices)
                    app = value
                    Task { _ = await services.settings.update { $0.downloadApp = value } }
                }))
                appChoice("Episodes", id: "settings.downloads.episodeApp", selection: Binding(get: { episodeApp }, set: { value in
                    Haptics.play(.choices)
                    episodeApp = value
                    Task { _ = await services.settings.update { $0.episodeDownloadApp = value } }
                }))
            }
            Section {
                Picker("Download Quality", selection: Binding(get: { quality }, set: { value in
                    Haptics.play(.choices)
                    quality = value
                    Task { _ = await services.settings.update { $0.downloadQuality = value } }
                })) {
                    Text(PlayQualityMenu.highestTitle).tag(PlayQuality.highest)
                    Text(PlayQualityMenu.dataSaverTitle).tag(PlayQuality.dataSaver)
                    Text(PlayQualityMenu.ultraSaverTitle).tag(PlayQuality.ultraSaver)
                }
                .settingsHover()
                .accessibilityIdentifier("settings.downloads.quality")
                // A Mac has no cellular connection to allow.
                #if !targetEnvironment(macCatalyst)
                Toggle("Use cellular data", isOn: Binding(get: { cellular }, set: { value in
                    Haptics.play(.choices)
                    cellular = value
                    Task {
                        _ = await services.settings.update { $0.downloadsAllowCellular = value }
                        await services.downloads?.preferencesChanged()
                    }
                }))
                .accessibilityIdentifier("settings.downloads.cellular")
                #endif
                Toggle("Delete after watching", isOn: Binding(get: { deleteWatched }, set: { value in
                    Haptics.play(.choices)
                    deleteWatched = value
                    Task {
                        _ = await services.settings.update { $0.downloadsDeleteWhenWatched = value }
                    }
                }))
                .accessibilityIdentifier("settings.downloads.deleteWatched")
            }
            Section {
                LabeledContent("Storage used", value: storageText)
                    .accessibilityIdentifier("settings.downloads.storage")
                Button("Delete All Downloads", role: .destructive) { confirmsDelete = true }
                    .accessibilityIdentifier("settings.downloads.deleteAll")
            }
        }
        .scrollIndicators(.visible, axes: .vertical)
        .scrollIndicatorsFlash(onAppear: true)
        .settingsPage("Downloads")
        .task {
            let settings = await services.settings.load()
            app = settings.downloadApp; episodeApp = settings.episodeDownloadApp
            quality = settings.downloadQuality
            cellular = settings.downloadsAllowCellular; deleteWatched = settings.downloadsDeleteWhenWatched
            await services.downloads?.start()
        }
        .confirmationDialog("Delete all downloads?", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("Delete All Downloads", role: .destructive) { Task { await services.downloads?.deleteAll() } }
            Button("Cancel", role: .cancel) {}
        }
        .downloadErrors(services.downloads)
    }

    /// One kind of download and the app it goes to: its name over both apps side by side, as Streams' Prefer is.
    private func appChoice(_ title: String, id: String, selection: Binding<DownloadApp>) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            Text(title)
            CornerSegmentedPicker(title, options: DownloadApp.allCases, selection: selection) { $0.title }
                .accessibilityIdentifier(id)
        }
    }

    private var storageText: String {
        let bytes = services.downloads?.storageBytes ?? 0
        return bytes > 0 ? ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) : "None"
    }
}

private struct DownloadErrors: ViewModifier {
    let manager: DownloadManager?
    func body(content: Content) -> some View {
        content.alert("Downloads", isPresented: Binding(get: { manager?.errorMessage != nil }, set: { if !$0 { manager?.clearError() } })) {
            Button("OK") { manager?.clearError() }
        } message: { Text(manager?.errorMessage ?? "") }
    }
}
extension View {
    func downloadErrors(_ manager: DownloadManager?) -> some View { modifier(DownloadErrors(manager: manager)) }
}
#endif
