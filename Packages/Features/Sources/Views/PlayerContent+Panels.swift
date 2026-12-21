#if canImport(UIKit)
import Persistence
import PlayerKit
import StremioKit
import SwiftUI

extension PlayerContent {
    /// The episodes, hanging from the Episodes button.
    var episodePanel: some View {
        sidePanel(isShown: showsEpisodes) { height in
            PlayerEpisodePicker(current: model.plan.request, services: services,
                                prepare: { await model.prepareEpisode($0) }, onPlay: playChosenEpisode,
                                onClose: closeEpisodes)
                .frame(maxHeight: height)
        }
    }

    var streamPanel: some View {
        sidePanel(isShown: showsStreams) { height in
            PlayerStreamPicker(candidates: model.plan.candidates, currentIndex: model.currentStreamIndex,
                               onSelect: { index in
                                   closeMenus()
                                   Task { await model.selectStream(at: index) }
                               }, onClose: closeMenus)
                .frame(height: height)
        }
    }

    /// A glass panel like the options menu, at the top trailing corner. It sits under the top bar and takes the height down to the screen's
    /// bottom margin, with the transport and timeline hidden behind it. `panel` is given the height it may take.
    private func sidePanel(isShown: Bool, @ViewBuilder panel: @escaping (CGFloat) -> some View) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .topTrailing) {
                if isShown && model.failureMessage == nil {
                    panel(min(Self.episodePanelHeight, max(0, proxy.size.height - Self.episodePanelTop - 12)))
                        .frame(width: min(Self.episodePanelWidth, max(0, proxy.size.width - 40)))
                        .padding(.top, Self.episodePanelTop)
                        .padding(.trailing, 20)
                        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .topTrailing)))
                }
            }
            #if targetEnvironment(macCatalyst)
            // The controls are at most 900 wide on Mac, so the panel lines up with their trailing edge.
            .frame(maxWidth: 900, maxHeight: .infinity, alignment: .topTrailing)
            #endif
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topTrailing)
        }
        .animation(.snappy(duration: 0.24), value: isShown)
    }

    private static let episodePanelWidth: CGFloat = 360

    private static let episodePanelHeight: CGFloat = 560

    /// Below the top bar: its 12 pt margin, the 44 pt buttons and a small gap.
    private static let episodePanelTop: CGFloat = 12 + 44 + 8

    func toggleEpisodes() {
        guard !model.plan.isOffline else { return }
        if showsEpisodes {
            closeEpisodes()
        } else {
            popOut = .episodes
        }
    }

    func closeEpisodes() {
        guard showsEpisodes else { return }
        popOut = .closed
        model.showControls()
    }

    func closeMenus() {
        popOut = .closed
        model.showControls()
    }
}

/// A player panel's title, or the menu in its place, and its close button.
struct PlayerPanelHeader<Title: View>: View {
    let closeID: String
    let onClose: () -> Void
    @ViewBuilder let title: Title
    @Environment(\.layoutMetrics) private var metrics

    var body: some View {
        HStack {
            title
            Spacer(minLength: 12)
            Button { Haptics.play(.playerControls); onClose() } label: {
                Image(systemName: "xmark").frame(width: 32, height: 32)
            }
            .buttonStyle(.hoverGlass)
            .buttonBorderShape(metrics.roundButtonBorder(for: .playerControls))
            #if !targetEnvironment(macCatalyst)
            .keyboardShortcut(.escape, modifiers: [])
            #endif
            .accessibilityLabel("Close")
            .accessibilityIdentifier(closeID)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }
}

struct PlayerPanelTitle: View {
    let text: String

    var body: some View {
        Text(text)
            .appFont(.headline)
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The dark glass of the player's panels, with white text and controls.
struct PlayerPanelSurface: ViewModifier {
    @Environment(\.layoutMetrics) private var metrics

    func body(content: Content) -> some View {
        let radius = 24 * metrics.cornerScale(for: .playerControls)
        content
            .clipShape(.rect(cornerRadius: radius))
            .glassEffect(.regular.tint(.black.opacity(0.32)), in: .rect(cornerRadius: radius))
            .foregroundStyle(.white)
            .tint(.white)
    }
}
#endif
