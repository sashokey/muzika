import AppKit
import QuartzCore
import SwiftUI

enum BrowseGroupPresentation {
    case grid
    case list

    @MainActor var hoverOutset: CGSize {
        self == .list ? BrowseTrackRow.hoverOutset : BrowseArtwork.cardHoverOutset
    }

    var dividerHeight: CGFloat { self == .list ? 1 : 0 }
}

enum GroupGridRows: Equatable {
    case multiple
    case single
    case compactSingle

    var minimumWidth: CGFloat { self == .compactSingle ? 108 : 132 }
    var maximumWidth: CGFloat { self == .compactSingle ? 128 : 208 }
}

enum BrowseGridItem {
    enum ID: Equatable {
        case group(LibraryRoute)
        case track(String)
    }

    case group(BrowseGroup)
    case track(AudioTrack)

    var id: ID {
        switch self {
        case .group(let group): .group(group.id)
        case .track(let track): .track(track.id)
        }
    }

    var title: String {
        switch self {
        case .group(let group): group.title
        case .track(let track): track.title
        }
    }

    var subtitle: String {
        switch self {
        case .group(let group): group.subtitle
        case .track(let track): artistDisplayName(track.artist)
        }
    }

    var symbol: String {
        switch self {
        case .group(let group): group.route.symbol
        case .track: LibraryRoute.songs.symbol
        }
    }

    var artworkTrack: AudioTrack? {
        switch self {
        case .group(let group): group.artworkTrack
        case .track(let track): track
        }
    }

    var menuTracks: [AudioTrack] {
        switch self {
        case .group(let group): group.tracks
        case .track(let track): [track]
        }
    }
}

private enum BrowseGridItems {
    case groups([BrowseGroup])
    case tracks([AudioTrack], limit: Int?)

    var count: Int {
        switch self {
        case .groups(let groups): groups.count
        case .tracks(let tracks, let limit): min(limit ?? tracks.count, tracks.count)
        }
    }

    subscript(index: Int) -> BrowseGridItem {
        switch self {
        case .groups(let groups): .group(groups[index])
        case .tracks(let tracks, _): .track(tracks[index])
        }
    }

    func hasSameRenderedItems(as other: Self, in indices: Range<Int>) -> Bool {
        switch (self, other) {
        case (.groups(let lhs), .groups(let rhs)):
            return Self.sameStorage(lhs, rhs)
        case (.tracks(let lhs, _), .tracks(let rhs, _)):
            guard indices.upperBound <= min(count, other.count) else { return false }
            return Self.sameStorage(lhs, rhs) || lhs[indices].elementsEqual(rhs[indices])
        default:
            return false
        }
    }

    private static func sameStorage<Item>(_ lhs: [Item], _ rhs: [Item]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return lhs.withUnsafeBufferPointer { left in
            rhs.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }
}

struct BrowseGridTrackActions {
    let select: ((AudioTrack) -> Void)?
    let getInfo: (AudioTrack) -> Void
    let beforePlay: (AudioTrack) -> Void
}

@MainActor
struct BrowseGroupGrid: View {
    private let items: BrowseGridItems
    private let library: LibraryStore
    private let playback: PlaybackController
    private let open: ((LibraryRoute) -> Void)?
    private let trackActions: BrowseGridTrackActions?
    private let circular: Bool
    private let presentation: BrowseGroupPresentation
    private let rows: GroupGridRows
    private let showsPlaybackEffects: Bool

    init(groups: [BrowseGroup], library: LibraryStore, playback: PlaybackController, open: @escaping (LibraryRoute) -> Void,
         circular: Bool = false, presentation: BrowseGroupPresentation = .grid, rows: GroupGridRows = .multiple) {
        items = .groups(groups)
        self.library = library
        self.playback = playback
        self.open = open
        self.circular = circular
        self.presentation = presentation
        self.rows = rows
        trackActions = nil
        showsPlaybackEffects = false
    }

    init(tracks: [AudioTrack], library: LibraryStore, playback: PlaybackController, actions: BrowseGridTrackActions,
         limit: Int? = nil, rows: GroupGridRows = .multiple, showsPlaybackEffects: Bool = false) {
        items = .tracks(tracks, limit: limit)
        self.library = library
        self.playback = playback
        self.rows = rows
        self.showsPlaybackEffects = showsPlaybackEffects
        trackActions = actions
        open = nil
        circular = false
        presentation = .grid
    }

    @State private var labelHeight: CGFloat = 33
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.controlSize) private var controlSize
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.libraryPlaybackEffectsVisible) private var playbackEffectsVisible

    var body: some View {
        GroupGridSurface(
            items: items, library: library, artworkRevision: library.artworkRevision,
            playback: playback, open: open, trackActions: trackActions,
            circular: circular, presentation: presentation, rows: rows, labelHeight: labelHeight,
            showsPlaybackEffects: showsPlaybackEffects,
            currentEffectTrack: showsPlaybackEffects && playbackEffectsVisible ? playback.current : nil,
            appearance: GroupGridAppearance(
                displayScale: displayScale, dynamicTypeSize: dynamicTypeSize, controlSize: controlSize,
                layoutDirection: layoutDirection, colorScheme: colorScheme, reduceMotion: reduceMotion,
                voiceOver: voiceOver, playbackEffectsVisible: playbackEffectsVisible
            )
        )
        .background(alignment: .topLeading) {
            Group {
                if presentation == .grid {
                    GroupGridLabel(title: "M", subtitle: "M")
                } else {
                    Text("M").lineLimit(1)
                }
            }
                .fixedSize()
                .hidden()
                .accessibilityHidden(true)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { labelHeight = $0 }
        }
    }
}

private struct GroupGridAppearance: Equatable {
    let displayScale: CGFloat
    let dynamicTypeSize: DynamicTypeSize
    let controlSize: ControlSize
    let layoutDirection: LayoutDirection
    let colorScheme: ColorScheme
    let reduceMotion: Bool
    let voiceOver: Bool
    let playbackEffectsVisible: Bool

    var usesNativeCards: Bool { dynamicTypeSize == .large && layoutDirection == .leftToRight && !voiceOver }
}

private struct GroupGridLabel: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .fontWeight(.medium)
                .lineLimit(1, reservesSpace: true)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1, reservesSpace: true)
        }
    }
}

@MainActor
private struct GroupGridCard: View {
    let item: BrowseGridItem?
    let library: LibraryStore
    let playback: PlaybackController
    let width: CGFloat
    let circular: Bool
    let presentation: BrowseGroupPresentation
    let appearance: GroupGridAppearance
    let primaryAction: (() -> Void)?
    let getInfo: (() -> Void)?
    let playbackTarget: ArtworkPlaybackTarget?
    let beforePlay: (AudioTrack) -> Void
    let effectsTrack: AudioTrack?
    var nativeCardHeight: CGFloat?
    var nativeButtonHovered: Bool?
    var effectsOnly = false
    var effectVisibility = ArtworkPlaybackEffectVisibility.hidden

    private var isPlaybackOnly: Bool { primaryAction == nil }

    var body: some View {
        if let item, let playbackTarget {
            let isList = presentation == .list
            VStack(spacing: 0) {
                primaryContent(item)
                    .modifier(ArtworkPlaybackModifier(
                        library: library, target: playbackTarget, playback: playback, layout: isList ? .row : .grid,
                        effectsTrack: effectsTrack, beforePlay: beforePlay,
                        cardHoverOutset: nativeCardHeight == nil && !isPlaybackOnly ? presentation.hoverOutset : nil,
                        hoverOverride: nativeCardHeight.map { _ in true }, buttonHoverOverride: nativeButtonHovered,
                        gridArtworkHover: isPlaybackOnly, showsButton: !effectsOnly,
                        effectsVisibilityOverride: effectsTrack == nil ? nil : effectVisibility
                    ))
                    .contextMenu {
                        if case .group = item, let primaryAction {
                            Button("Open", systemImage: "arrow.right", action: primaryAction)
                            Divider()
                        }
                        PlayTracksMenu(tracks: item.menuTracks, playback: playback, allowsPlayback: !isPlaybackOnly)
                        if let getInfo {
                            Button("Get Info", systemImage: "info.circle", action: getInfo)
                        }
                    }
                if isList && nativeCardHeight == nil {
                    Divider().padding(.leading, 46)
                }
            }
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .environment(\.dynamicTypeSize, appearance.dynamicTypeSize)
            .environment(\.controlSize, appearance.controlSize)
            .environment(\.layoutDirection, appearance.layoutDirection)
            .environment(\.colorScheme, appearance.colorScheme)
            .environment(\.libraryPlaybackEffectsVisible, appearance.playbackEffectsVisible)
            .accessibilityHidden(nativeCardHeight != nil)
        }
    }

    @ViewBuilder
    private func primaryContent(_ item: BrowseGridItem) -> some View {
        if let primaryAction {
            Button(action: primaryAction) {
                cardContent(item)
                    .frame(width: width, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .buttonPointer()
            .accessibilityLabel(item.title)
            .accessibilityHint(item.subtitle)
        } else {
            cardContent(item)
                .frame(width: width, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(item.title)
                .accessibilityHint(item.subtitle)
        }
    }

    @ViewBuilder
    private func cardContent(_ item: BrowseGridItem) -> some View {
        if let nativeCardHeight {
            Color.clear.frame(width: width, height: nativeCardHeight - presentation.dividerHeight)
        } else if presentation == .list {
            HStack(spacing: 10) {
                BrowseArtwork(library: library, track: item.artworkTrack, symbol: item.symbol,
                              pixelSize: BrowseArtwork.smallThumbnailPixels, circular: circular)
                    .frame(width: 36, height: 36)
                Text(item.title).lineLimit(1)
                Spacer()
                Text(item.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Image(systemName: "chevron.forward").foregroundStyle(.tertiary)
            }
            .padding(.vertical, BrowseGroupList.rowVerticalPadding)
        } else {
            let pixels = Int(ceil(width * appearance.displayScale / 32)) * 32
            VStack(alignment: .leading, spacing: 4) {
                BrowseArtwork(library: library, track: item.artworkTrack, symbol: item.symbol,
                              pixelSize: min(320, max(96, pixels)), circular: circular)
                GroupGridLabel(title: item.title, subtitle: item.subtitle)
            }
        }
    }
}

private struct GroupGridHoverBackdrop: View {
    let outset: CGSize

    var body: some View {
        Color.clear
            .liquidGlassHover(outset: outset, hovered: true)
            .padding(.horizontal, outset.width)
            .padding(.vertical, outset.height)
    }
}

private final class GroupGridHoverBackdropHost: NSHostingView<GroupGridHoverBackdrop> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class GroupGridEffectsHost: NSHostingView<GroupGridCard> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class GroupGridInteractionHost: NSHostingView<GroupGridCard> {
    var restrictsHitToPlayButton = false
    private var fade: Task<Void, Never>?

    var isFading: Bool { fade != nil }

    isolated deinit { fade?.cancel() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isFading else { return nil }
        if restrictsHitToPlayButton {
            let artwork = CGRect(x: bounds.minX, y: isFlipped ? bounds.minY : bounds.maxY - bounds.width,
                                 width: bounds.width, height: bounds.width)
            guard ArtworkPlaybackLayout.grid.containsButton(at: convert(point, from: superview), in: artwork) else {
                return nil
            }
        }
        return super.hitTest(point)
    }

    func present(_ root: GroupGridCard, in frame: CGRect, animated: Bool, startsHidden: Bool = false) {
        cancelFade()
        rootView = root
        self.frame = frame
        isHidden = false
        setGroupHoverOpacity(true, animated: animated, startsHidden: startsHidden)
    }

    func conceal(with root: GroupGridCard) {
        cancelFade()
        isHidden = true
        rootView = root
    }

    func fadeOut(animated: Bool, completion: @escaping @MainActor () -> Void) {
        cancelFade()
        let duration = setGroupHoverOpacity(false, animated: animated)
        guard duration > 0 else {
            completion()
            return
        }
        fade = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(duration)) }
            catch { return }
            self?.fade = nil
            completion()
        }
    }

    private func cancelFade() {
        fade?.cancel()
        fade = nil
    }
}

private extension NSView {
    @discardableResult
    func setGroupHoverOpacity(_ highlighted: Bool, animated: Bool, startsHidden: Bool = false) -> TimeInterval {
        wantsLayer = true
        guard let layer else { return 0 }
        let opacityKey = "group-hover-opacity"
        let target: Float = highlighted ? 1 : 0
        let active = layer.animation(forKey: opacityKey) as? CABasicAnimation
        let start = startsHidden ? 0 : layer.presentation()?.opacity ?? (active?.fromValue as? NSNumber)?.floatValue ?? layer.opacity

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer.opacity = target
        layer.removeAnimation(forKey: opacityKey)
        guard animated, start != target else { return 0 }

        let animation = CASpringAnimation(perceptualDuration: GlassHoverMotion.duration, bounce: 0)
        animation.keyPath = "opacity"
        animation.fromValue = start
        animation.toValue = target
        animation.duration = animation.settlingDuration
        layer.add(animation, forKey: opacityKey)
        return animation.duration
    }
}

private struct GroupGridLayout: Equatable {
    private static let columnSpacing: CGFloat = 16
    private static let rowSpacing: CGFloat = 19

    let width: CGFloat
    let itemCount: Int
    let columns: Int
    let itemWidth: CGFloat
    let rowHeight: CGFloat
    let presentation: BrowseGroupPresentation

    init(width: CGFloat, labelHeight: CGFloat, itemCount: Int, presentation: BrowseGroupPresentation,
         rows: GroupGridRows = .multiple) {
        self.width = width
        self.presentation = presentation
        if presentation == .list {
            columns = 1
            self.itemCount = itemCount
            itemWidth = width
            rowHeight = max(36, labelHeight) + BrowseGroupList.rowVerticalPadding * 2 + presentation.dividerHeight
        } else {
            columns = max(1, Int((width + Self.columnSpacing) / (rows.minimumWidth + Self.columnSpacing)))
            self.itemCount = rows == .multiple ? itemCount : min(itemCount, columns)
            let availableWidth = width - CGFloat(columns - 1) * Self.columnSpacing
            itemWidth = min(rows.maximumWidth, max(0, availableWidth / CGFloat(columns)))
            rowHeight = itemWidth + 4 + labelHeight
        }
    }

    private var rowCount: Int { (itemCount + columns - 1) / columns }
    private var rowSpacing: CGFloat { presentation == .list ? 0 : Self.rowSpacing }
    private var rowStride: CGFloat { rowHeight + rowSpacing }
    var totalHeight: CGFloat { max(0, CGFloat(rowCount) * rowStride - rowSpacing) }

    func items(in rect: CGRect) -> Range<Int> {
        let reserve = 2
        let firstRow = Int(floor(rect.minY / rowStride)) - reserve
        let endRow = Int(ceil(rect.maxY / rowStride)) + reserve
        let rows = (firstRow..<max(firstRow, endRow)).clamped(to: 0..<rowCount)
        return min(itemCount, rows.lowerBound * columns)..<min(itemCount, rows.upperBound * columns)
    }

    func frame(for index: Int, rightToLeft: Bool) -> CGRect {
        let x = CGFloat(index % columns) * (itemWidth + Self.columnSpacing)
        return CGRect(x: rightToLeft ? width - x - itemWidth : x, y: CGFloat(index / columns) * rowStride,
                      width: itemWidth, height: rowHeight)
    }
}

private struct GroupGridSurface: NSViewRepresentable {
    let items: BrowseGridItems
    let library: LibraryStore
    let artworkRevision: Int
    let playback: PlaybackController
    let open: ((LibraryRoute) -> Void)?
    let trackActions: BrowseGridTrackActions?
    let circular: Bool
    let presentation: BrowseGroupPresentation
    let rows: GroupGridRows
    let labelHeight: CGFloat
    let showsPlaybackEffects: Bool
    let currentEffectTrack: AudioTrack?
    let appearance: GroupGridAppearance

    private var isPlaybackOnly: Bool { open == nil && trackActions?.select == nil }

    func makeNSView(context: Context) -> Viewport { Viewport() }

    func updateNSView(_ view: Viewport, context: Context) { view.configure(self) }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Viewport, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: max(1, layout(width: width).totalHeight))
    }

    private func layout(width: CGFloat) -> GroupGridLayout {
        GroupGridLayout(width: width, labelHeight: labelHeight, itemCount: items.count, presentation: presentation, rows: rows)
    }

    final class Viewport: NSView {
        private typealias CardHost = NSHostingView<GroupGridCard>

        private weak var clip: NSClipView?
        private var configuration: GroupGridSurface?
        private var cards: [Int: NSView] = [:]
        private var spare: [NSView] = []
        private var currentLayout: GroupGridLayout?
        private var currentItems: Range<Int> = 0..<0
        private var requiresRefresh = false
        private var nativeCards = false
        private var tracking: NSTrackingArea?
        private var interaction: GroupGridInteractionHost?
        private var effects: GroupGridEffectsHost?
        private var renderedEffects: (id: String, frame: CGRect, buttonHovered: Bool,
                                      visibility: ArtworkPlaybackEffectVisibility)?
        private var hoverBackdrop: GroupGridHoverBackdropHost?
        private var fadingBackdrop: GroupGridHoverBackdropHost?
        private var fadeRemoval: Task<Void, Never>?
        private var interactionIndex: Int?
        private var interactionButtonHovered: Bool?

        override var isFlipped: Bool { true }

        isolated deinit {
            fadeRemoval?.cancel()
            NotificationCenter.default.removeObserver(self)
        }

        func configure(_ next: GroupGridSurface) {
            let previous = configuration
            configuration = next
            let useNative = next.appearance.usesNativeCards
            if useNative != nativeCards {
                clearInteraction()
                clearPlaybackEffects()
                for view in cards.values { view.removeFromSuperview() }
                for view in spare { view.removeFromSuperview() }
                cards.removeAll()
                spare.removeAll()
                requiresRefresh = true
                nativeCards = useNative
            }
            requiresRefresh = requiresRefresh || previous.map {
                $0.library !== next.library || $0.artworkRevision != next.artworkRevision
                    || $0.playback !== next.playback || $0.circular != next.circular
                    || $0.presentation != next.presentation || $0.rows != next.rows
                    || $0.isPlaybackOnly != next.isPlaybackOnly || $0.showsPlaybackEffects != next.showsPlaybackEffects
                    || $0.appearance != next.appearance
                    || !$0.items.hasSameRenderedItems(as: next.items, in: currentItems)
            } ?? true
            connectToScrollView()
            needsLayout = true
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let window, window !== newWindow {
                for name in [NSWindow.didResignKeyNotification, NSWindow.didBecomeKeyNotification] {
                    NotificationCenter.default.removeObserver(self, name: name, object: window)
                }
                clearInteraction()
                clearPlaybackEffects()
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                for name in [NSWindow.didResignKeyNotification, NSWindow.didBecomeKeyNotification] {
                    NotificationCenter.default.addObserver(self, selector: #selector(keyWindowChanged), name: name, object: window)
                }
            }
            connectToScrollView()
            needsLayout = true
        }

        override func layout() {
            super.layout()
            connectToScrollView()
            reconcileCards()
            updateInteraction()
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: .zero,
                                      options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }

        override func mouseEntered(with event: NSEvent) { updateInteraction(at: event.locationInWindow) }
        override func mouseMoved(with event: NSEvent) { updateInteraction(at: event.locationInWindow) }
        override func mouseExited(with event: NSEvent) {
            clearInteraction(animateButton: true)
            reconcilePlaybackEffects()
        }
        @objc private func keyWindowChanged() { updateInteraction() }

        private func connectToScrollView() {
            let next = window == nil ? nil : enclosingScrollView?.contentView
            guard clip !== next else { return }
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: clip)
            clip = next
            if let next {
                next.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(
                    self, selector: #selector(scrollBoundsChanged), name: NSView.boundsDidChangeNotification, object: next
                )
            }
        }

        @objc private func scrollBoundsChanged() {
            reconcileCards()
            updateInteraction()
        }

        private func reconcileCards() {
            guard let configuration, let clip, bounds.width > 0 else { return }
            let layout = configuration.layout(width: bounds.width)
            let items = layout.items(in: clip.convert(clip.bounds, to: self))
            let changedLayout = currentLayout != layout
            let refresh = requiresRefresh || changedLayout
            guard refresh || items != currentItems else { return }
            currentItems = items
            currentLayout = layout
            requiresRefresh = false

            if refresh { clearPlaybackEffects() }
            if refresh || interactionIndex.map({ !items.contains($0) }) == true { clearInteraction() }
            for index in Array(cards.keys) where !items.contains(index) {
                guard let view = cards.removeValue(forKey: index) else { continue }
                view.isHidden = true
                spare.append(view)
            }

            for index in items {
                if let view = cards[index] {
                    if refresh { render(view, index: index, layout: layout, configuration: configuration) }
                } else if let view = spare.popLast() {
                    render(view, index: index, layout: layout, configuration: configuration)
                    view.isHidden = false
                    cards[index] = view
                } else {
                    let view: NSView
                    if nativeCards {
                        view = NativeGroupCard()
                        render(view, index: index, layout: layout, configuration: configuration)
                    } else {
                        let host = NSHostingView(rootView: card(configuration, index: index, width: layout.itemWidth))
                        host.sizingOptions = []
                        host.frame = layout.frame(for: index, rightToLeft: configuration.appearance.layoutDirection == .rightToLeft)
                        view = host
                    }
                    if let interaction { addSubview(view, positioned: .below, relativeTo: interaction) }
                    else { addSubview(view) }
                    cards[index] = view
                }
            }

            for view in spare {
                if let native = view as? NativeGroupCard {
                    native.releaseContent()
                } else if let host = view as? CardHost, host.rootView.item != nil {
                    host.prepareForReuse()
                    host.rootView = card(configuration, index: nil, width: layout.itemWidth)
                }
            }
            while spare.count > items.count, let unused = spare.popLast() {
                unused.removeFromSuperview()
            }
        }

        private func render(_ view: NSView, index: Int, layout: GroupGridLayout, configuration: GroupGridSurface) {
            let item = configuration.items[index]
            let frame = layout.frame(for: index, rightToLeft: configuration.appearance.layoutDirection == .rightToLeft)
            if let native = view as? NativeGroupCard {
                native.configure(item: item, library: configuration.library, playback: configuration.playback,
                                 presentation: configuration.presentation, circular: configuration.circular,
                                 frame: frame, displayScale: configuration.appearance.displayScale,
                                 select: primaryAction(for: item, in: configuration), getInfo: getInfo(for: item),
                                 playArtwork: configuration.isPlaybackOnly && configuration.appearance.playbackEffectsVisible
                                    ? artworkAction(for: item) : nil)
            } else if let host = view as? CardHost {
                if let previous = host.rootView.item, previous.id != item.id { host.prepareForReuse() }
                host.rootView = card(configuration, index: index, width: layout.itemWidth)
                host.frame = frame
            }
        }

        private func primaryAction(for item: BrowseGridItem, in configuration: GroupGridSurface) -> (() -> Void)? {
            switch item {
            case .group(let group):
                let route = group.route
                return { [weak self] in self?.configuration?.open?(route) }
            case .track(let track):
                guard configuration.trackActions?.select != nil else { return nil }
                return { [weak self] in self?.configuration?.trackActions?.select?(track) }
            }
        }

        private func getInfo(for item: BrowseGridItem) -> (() -> Void)? {
            guard case .track(let track) = item else { return nil }
            return { [weak self] in self?.configuration?.trackActions?.getInfo(track) }
        }

        private func playbackTarget(for item: BrowseGridItem) -> ArtworkPlaybackTarget {
            switch item {
            case .group(let group):
                return .group(group.tracks)
            case .track(let track):
                return .gridTrack(track) { [weak self] in
                    guard case .tracks(let tracks, _)? = self?.configuration?.items else { return [] }
                    return tracks
                }
            }
        }

        private func artworkAction(for item: BrowseGridItem) -> () -> Void {
            let target = playbackTarget(for: item)
            return { [weak self] in
                guard let configuration = self?.configuration else { return }
                target.playOrPause(using: configuration.playback) { configuration.trackActions?.beforePlay($0) }
            }
        }

        private func card(_ configuration: GroupGridSurface, index: Int?, width: CGFloat,
                          nativeCardHeight: CGFloat? = nil, nativeButtonHovered: Bool? = nil,
                          effectsOnly: Bool = false) -> GroupGridCard {
            let item = index.map { configuration.items[$0] }
            let effectsTrack: AudioTrack?
            if case .track(let track)? = item, configuration.showsPlaybackEffects, nativeCardHeight == nil || effectsOnly {
                effectsTrack = track
            } else {
                effectsTrack = nil
            }
            return GroupGridCard(
                item: item, library: configuration.library, playback: configuration.playback,
                width: width, circular: configuration.circular, presentation: configuration.presentation,
                appearance: configuration.appearance,
                primaryAction: item.flatMap { primaryAction(for: $0, in: configuration) },
                getInfo: item.flatMap(getInfo(for:)), playbackTarget: item.map(playbackTarget(for:)),
                beforePlay: { [weak self] track in self?.configuration?.trackActions?.beforePlay(track) },
                effectsTrack: effectsTrack, nativeCardHeight: nativeCardHeight,
                nativeButtonHovered: nativeButtonHovered, effectsOnly: effectsOnly
            )
        }

        private func reconcilePlaybackEffects() {
            guard !requiresRefresh, let configuration, let track = configuration.currentEffectTrack,
                  let (index, view) = cards.first(where: { configuration.items[$0.key].id == .track(track.id) }) else {
                clearPlaybackEffects()
                return
            }
            let frame = view.frame
            let artwork = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.width)
            let visibility = ArtworkPlaybackEffectVisibility(
                artwork: artwork, viewport: visibleRect,
                rightToLeft: configuration.appearance.layoutDirection == .rightToLeft
            )
            if let host = view as? CardHost {
                var card = host.rootView
                if card.effectVisibility != visibility {
                    card.effectVisibility = visibility
                    host.rootView = card
                }
                return
            }
            guard visibility.wave || visibility.spectrum else {
                clearPlaybackEffects()
                return
            }
            let buttonHovered = interactionIndex == index
            guard renderedEffects?.id != track.id || renderedEffects?.frame != frame
                    || renderedEffects?.buttonHovered != buttonHovered
                    || renderedEffects?.visibility != visibility else { return }
            var root = card(configuration, index: index, width: frame.width, nativeCardHeight: frame.height,
                            nativeButtonHovered: buttonHovered, effectsOnly: true)
            root.effectVisibility = visibility
            let host = effects ?? GroupGridEffectsHost(rootView: root)
            host.sizingOptions = []
            host.rootView = root
            host.frame = frame
            host.isHidden = false
            addSubview(host, positioned: .above, relativeTo: view)
            effects = host
            renderedEffects = (track.id, frame, buttonHovered, visibility)
        }

        private func clearPlaybackEffects() {
            guard renderedEffects != nil, let effects, let configuration else { return }
            effects.isHidden = true
            effects.rootView = card(configuration, index: nil, width: 0)
            renderedEffects = nil
        }

        private func updateInteraction(at location: NSPoint? = nil) {
            let previousIndex = interactionIndex
            defer {
                if location == nil || previousIndex != interactionIndex {
                    reconcilePlaybackEffects()
                }
            }
            guard nativeCards, !requiresRefresh, let configuration, let window, window.isKeyWindow else {
                clearInteraction()
                return
            }
            let point = convert(location ?? window.mouseLocationOutsideOfEventStream, from: nil)
            guard visibleRect.contains(point),
                  let (index, view) = cards.first(where: { $0.value.frame.contains(point) }) else {
                clearInteraction(animateButton: true)
                return
            }
            let frame = view.frame
            let buttonHovered: Bool?
            if configuration.isPlaybackOnly {
                let artwork = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.width)
                guard configuration.appearance.playbackEffectsVisible, artwork.contains(point) else {
                    clearInteraction(animateButton: true)
                    return
                }
                buttonHovered = true
            } else if configuration.presentation == .list, let size = ArtworkPlaybackLayout.row.artworkSize {
                let artwork = CGRect(x: frame.minX, y: frame.minY + BrowseGroupList.rowVerticalPadding,
                                     width: size, height: size)
                buttonHovered = ArtworkPlaybackLayout.row.buttonFrame(in: artwork).contains(point)
            } else {
                buttonHovered = nil
            }
            guard interactionIndex != index || interactionButtonHovered != buttonHovered else { return }
            let root = card(configuration, index: index, width: frame.width, nativeCardHeight: frame.height,
                            nativeButtonHovered: buttonHovered)
            let entersRow = interactionIndex != index
            let animated = !configuration.appearance.reduceMotion
            let fadesButton = !entersRow && interactionButtonHovered == true && buttonHovered == false
            let reversesFade = !entersRow && interaction?.isFading == true && buttonHovered == true
            if entersRow {
                clearInteraction()
                interactionIndex = index
                if !configuration.isPlaybackOnly {
                    placeHoverBackdrop(behind: view, presentation: configuration.presentation, animated: animated)
                }
            }
            interactionButtonHovered = buttonHovered
            if interaction == nil {
                let host = GroupGridInteractionHost(rootView: root)
                host.sizingOptions = []
                host.frame = frame
                addSubview(host, positioned: .above, relativeTo: nil)
                interaction = host
            }
            guard let interaction else { return }
            interaction.restrictsHitToPlayButton = configuration.isPlaybackOnly
            if fadesButton {
                interaction.fadeOut(animated: animated) { [weak interaction] in
                    interaction?.present(root, in: frame, animated: false)
                }
            } else {
                let fadesIn = entersRow && buttonHovered == true
                interaction.present(root, in: frame, animated: animated && (fadesIn || reversesFade), startsHidden: fadesIn)
            }
        }

        private func placeHoverBackdrop(behind card: NSView, presentation: BrowseGroupPresentation, animated: Bool) {
            let outset = presentation.hoverOutset
            var content = card.frame
            content.size.height -= presentation.dividerHeight
            let frame = content.insetBy(dx: -outset.width, dy: -outset.height)
            if let fadingBackdrop, fadingBackdrop.superview === self, fadingBackdrop.frame == frame {
                fadeRemoval?.cancel()
                self.fadingBackdrop = hoverBackdrop
                hoverBackdrop = fadingBackdrop
                fadingBackdrop.setGroupHoverOpacity(true, animated: animated)
                return
            }
            let backdrop = GroupGridHoverBackdrop(outset: outset)
            let host = hoverBackdrop ?? GroupGridHoverBackdropHost(rootView: backdrop)
            if host.rootView.outset != outset { host.rootView = backdrop }
            host.sizingOptions = []
            host.frame = frame
            addSubview(host, positioned: .below, relativeTo: card)
            host.setGroupHoverOpacity(true, animated: animated, startsHidden: true)
            hoverBackdrop = host
        }

        private func clearInteraction(animateButton: Bool = false) {
            guard interactionIndex != nil else {
                if !animateButton, let interaction, interaction.isFading, let configuration {
                    interaction.conceal(with: card(configuration, index: nil, width: 0))
                }
                return
            }
            fadeRemoval?.cancel()
            let spare = fadingBackdrop
            spare?.removeFromSuperview()
            fadingBackdrop = hoverBackdrop
            hoverBackdrop = spare
            if let fadingBackdrop {
                let duration = fadingBackdrop.setGroupHoverOpacity(false, animated: configuration?.appearance.reduceMotion == false)
                if duration == 0 {
                    fadingBackdrop.removeFromSuperview()
                } else {
                    fadeRemoval = Task { @MainActor [weak fadingBackdrop] in
                        do { try await Task.sleep(for: .seconds(duration)) }
                        catch { return }
                        fadingBackdrop?.removeFromSuperview()
                    }
                }
            }
            let buttonWasVisible = interactionButtonHovered == true || interaction?.isFading == true
            interactionIndex = nil
            interactionButtonHovered = nil
            if let interaction, let configuration {
                let empty = card(configuration, index: nil, width: 0)
                if animateButton, buttonWasVisible, configuration.presentation == .list || configuration.isPlaybackOnly {
                    interaction.fadeOut(animated: !configuration.appearance.reduceMotion) { [weak interaction] in
                        interaction?.conceal(with: empty)
                    }
                } else {
                    interaction.conceal(with: empty)
                }
            }
        }
    }
}
