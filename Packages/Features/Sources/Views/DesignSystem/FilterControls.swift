#if canImport(UIKit)
import SwiftUI

/// Apply the filter's shape to the native menu too, so its border and presentation preview match its label. Pickers in it list their
/// options in the menu itself rather than behind a submenu (the default on Mac), so one tap opens the choices.
struct FilterMenu<Content: View, Label: View>: View {
    @Environment(\.layoutMetrics) private var metrics
    var minHeight: CGFloat = 44
    @ViewBuilder let content: Content
    @ViewBuilder let label: Label

    var body: some View {
        let radius = minHeight / 2 * metrics.cornerScale(for: .filters)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Menu { content.pickerStyle(.inline) } label: { label }
            .buttonStyle(.hoverPlain)
            .buttonBorderShape(.roundedRectangle(radius: radius))
            .contentShape(shape)
            .contentShape(.contextMenuPreview, shape)
            .clipShape(shape)
    }
}

/// The label of a filter menu: a Liquid Glass capsule with a chevron, tinted when a filter in it is active. Used by the Library and
/// Discover, so their filter rows look the same.
struct FilterMenuLabel: View {
    @Environment(\.layoutMetrics) private var metrics
    let title: String
    let systemImage: String?
    let tint: Color
    let isActive: Bool
    let minHeight: CGFloat

    init(_ title: String, systemImage: String? = nil, tint: Color = .primary, isActive: Bool = false, minHeight: CGFloat = 44) {
        self.title = title
        self.systemImage = systemImage
        self.tint = tint
        self.isActive = isActive
        self.minHeight = minHeight
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: minHeight / 2 * metrics.cornerScale(for: .filters), style: .continuous)
        HStack(spacing: 5) {
            if let systemImage { Image(systemName: systemImage).font(Theme.Typography.caption) }
            Text(title).lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            Image(systemName: "chevron.down").font(Theme.Typography.microStrong)
        }
        .appFont(.mediumStrong)
        .foregroundStyle(tint)
        .padding(.horizontal, Theme.Spacing.m)
        .frame(maxWidth: .infinity, minHeight: minHeight)
        .contentShape(shape)
        .contentShape(.contextMenuPreview, shape)
        .buttonSurface(.regular.tint(tint.opacity(isActive ? 0.25 : 0.08)).interactive(), in: shape)
        .clipShape(shape)
        .glassHover(shape)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

/// One active filter shown as a removable chip. Tapping it calls `remove`.
struct ActiveFilterChip: Identifiable {
    let id: String
    let label: String
    let remove: () -> Void
}

/// The active filters as removable chips, wrapped left-aligned, with a "Clear all" chip after the last one. Each chip's identifier is
/// `<identifier>.chip.<id>`, and the clear chip's is `<identifier>.chip.clear`.
struct ActiveFilterChips: View {
    let chips: [ActiveFilterChip]
    let identifier: String
    let clearAll: () -> Void
    @Environment(\.layoutMetrics) private var metrics

    var body: some View {
        FlowLayout(spacing: metrics.cardSpacing) {
            ForEach(chips) { chip in
                GlassChip(chip.label, systemImage: "xmark", isCompact: true, action: chip.remove)
                    .accessibilityIdentifier("\(identifier).chip.\(chip.id)")
            }
            GlassChip("Clear all", systemImage: "xmark.circle", isCompact: true, action: clearAll)
                .accessibilityIdentifier("\(identifier).chip.clear")
        }
    }
}

#if !targetEnvironment(macCatalyst)
/// Discover's and the Library's own large title, as on the category pages, without the empty navigation bar row above it. The Mac's pages
/// draw their heading in the menus' row instead (see `BrowseFilterBar`).
struct BrowsePageHeading: View {
    let title: String
    let isPhoneInLandscape: Bool
    @Environment(\.layoutMetrics) private var metrics

    var body: some View {
        Text(title)
            .appFont(.largeTitle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, isPhoneInLandscape ? metrics.pageMargin : Theme.Spacing.l)
            .padding(.bottom, isPhoneInLandscape ? Theme.Spacing.l : Theme.Spacing.m)
            .accessibilityAddTraits(.isHeader)
    }
}

extension View {
    /// The scrolling, margins and bars of a page with a `BrowsePageHeading`.
    func browsePage(title: String, isPhoneInLandscape: Bool) -> some View {
        scrollIndicators(.visible, axes: .vertical)
            .scrollIndicatorsFlash(onAppear: true)
            .trackLandscapeTabScroll()
            .screenBackground()
            .browsePageTopMargin()
            .navigationTitle(isPhoneInLandscape ? "" : title)
            .pageTabBar(hidden: isPhoneInLandscape)
            // The page draws its own title, so the gaps above and below it match.
            .toolbar(.hidden, for: .navigationBar)
    }
}
#endif

/// The filter block the Library and Discover share, so the two pages look the same and differ only in their options: the type selector,
/// menus that wrap on iPhone, then a removable chip for each active filter. The menus sit midway between the selector and the grid;
/// chips under them keep their own padding, and go with the last chip so clearing every filter leaves no gap. On Mac the menus share
/// one row with the page's heading: the heading at the leading margin, the menus at their own widths ending on the trailing margin, where
/// the grid's last column ends.
struct BrowseFilterBar<Menus: View>: View {
    /// The type selector. Nil hides it (a source with one type has nothing to choose).
    let kinds: Kinds?
    let chips: [ActiveFilterChip]
    /// Names the chips: each is "<identifier>.chip.<id>".
    let identifier: String
    let clearAll: () -> Void
    /// Mac only: the page's heading, drawn at the start of the menus' row. iPhone pages draw their own title above the bar.
    var heading: Text?
    /// Mac only: a mark before the heading, such as a streaming service's logo.
    var headingMark: AnyView?
    /// Mac Search can fold away the menus while keeping the scope selector and applied filters in view.
    var showsMenus = true
    @ViewBuilder let menus: Menus
    @Environment(\.layoutMetrics) private var metrics

    /// The type selector's titles (the first is "All"), the index it shows, and its identifier. `symbols` go with the titles in order.
    struct Kinds {
        let titles: [String]
        let selection: Binding<Int>
        let identifier: String
        var symbols: [String] = ["square.grid.2x2", "film", "tv"]
    }

    /// The height of a menu's label in the bar.
    static var menuHeight: CGFloat { 34 }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.cardSpacing) {
            if let kinds {
                QualitySelector(titles: kinds.titles, selection: kinds.selection, symbols: kinds.symbols,
                                accessibilityID: kinds.identifier)
                    .navigationAlignedWidth(margin: metrics.gridPageMargin)
            }
            #if targetEnvironment(macCatalyst)
            // As wide as the type selector above it, so the heading starts under "All" and the menus end under the selector's trailing edge.
            if showsMenus {
                macRow
                    .navigationAlignedWidth(margin: metrics.gridPageMargin)
            }
            #else
            GlassEffectContainer(spacing: metrics.cardSpacing) {
                ViewThatFits(in: .horizontal) {
                    menuGrid(columns: 4)
                        .frame(minWidth: 4 * 140 + 3 * metrics.cardSpacing)
                    menuGrid(columns: 2)
                }
                // Match the floating landscape Back button's row so the shorter menu capsules share its vertical centreline.
                .frame(minHeight: 44, alignment: .center)
            }
            .padding(.horizontal, metrics.gridPageMargin)
            #endif
            if !chips.isEmpty {
                ActiveFilterChips(chips: chips, identifier: identifier, clearAll: clearAll)
                    .padding(.horizontal, metrics.gridPageMargin)
            }
        }
        .padding(.bottom, metrics.cardSpacing)
        .buttonStyle(.hoverPlain)
        .buttonBorderShape(.roundedRectangle(radius: Self.menuHeight / 2 * metrics.cornerScale(for: .filters)))
    }

    #if targetEnvironment(macCatalyst)
    /// One row on every grid page: the heading at the leading margin, and the menus, each at its own width, ending on the trailing margin
    /// where the grid's last column ends. They stay there on a page without a heading. A heading too long to share the row takes its own
    /// above the menus; menus too many for the window's width scroll.
    private var macRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.l) {
                if heading != nil {
                    macHeading.frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Spacer(minLength: 0)
                }
                macMenus
            }
            VStack(alignment: .leading, spacing: metrics.cardSpacing) {
                macHeading
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        macMenus
                    }
                    ScrollView(.horizontal) { macMenus }
                        .scrollIndicators(.hidden)
                        .scrollClipDisabled()
                }
            }
        }
    }

    @ViewBuilder
    private var macHeading: some View {
        if let heading {
            HStack(spacing: Theme.Spacing.m) {
                headingMark
                heading
                    .headingStyle()
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        }
    }

    private var macMenus: some View {
        GlassEffectContainer(spacing: metrics.cardSpacing) {
            HStack(spacing: metrics.cardSpacing) { menus }
                .fixedSize()
        }
    }
    #endif

    private func menuGrid(columns: Int) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: metrics.cardSpacing), count: columns),
                  alignment: .leading, spacing: metrics.cardSpacing) {
            menus
        }
    }
}

/// The minimum rating, shown out of 100. Each title is rated by its best available score, so the menu names no site.
struct RatingPicker: View {
    @Binding var threshold: Double?

    var body: some View {
        Picker("At least", selection: $threshold) {
            Text("Any").tag(Double?.none)
            ForEach([5.0, 6, 7, 8, 9, 10], id: \.self) { value in
                Text(LibraryFiltering.minimumRatingText(value)).tag(Double?.some(value))
            }
        }
        .buttonCursor()
        .accessibilityIdentifier("library.filter.rating.threshold")
    }
}

/// Shared release windows, individual years and decades. One Any choice clears both bounds.
struct ReleaseYearOptions: View {
    @Binding var minimumYear: Int?
    @Binding var maximumYear: Int?
    let identifier: String

    var body: some View {
        Button {
            minimumYear = nil
            maximumYear = nil
        } label: {
            choice("Any", isOn: minimumYear == nil && maximumYear == nil)
        }
        Section {
            ForEach(CatalogListRecent.allCases) { recent in
                let range = recent.years()
                Button {
                    minimumYear = range.lowerBound
                    maximumYear = range.upperBound
                } label: {
                    choice(recent.title, isOn: minimumYear == range.lowerBound && maximumYear == range.upperBound)
                }
                .accessibilityIdentifier("\(identifier).recent.\(recent.rawValue)")
            }
        }
        Menu("Individual Year") {
            ForEach(Array(stride(from: Calendar.current.component(.year, from: Date()), through: 1920, by: -1)), id: \.self) { year in
                Button {
                    minimumYear = year
                    maximumYear = year
                } label: {
                    choice(String(year), isOn: minimumYear == year && maximumYear == year)
                }
            }
        }
        Section("Decades") {
            ForEach(Array(stride(from: 2020, through: 1920, by: -10)), id: \.self) { start in
                Button {
                    minimumYear = start
                    maximumYear = start + 9
                } label: {
                    choice("\(start)–\(start + 9)", isOn: minimumYear == start && maximumYear == start + 9)
                }
                .accessibilityIdentifier("\(identifier).\(start)")
            }
        }
    }

    @ViewBuilder private func choice(_ title: String, isOn: Bool) -> some View {
        if isOn { Label(title, systemImage: "checkmark") } else { Text(title) }
    }
}
#endif
