import SwiftUI

struct HomeArtworkPlaybackState {
    let isCurrent: Bool
    let isPlaying: Bool

    var showsPlaying: Bool { isCurrent && isPlaying }
    var symbol: String { showsPlaying ? "pause.fill" : "play.fill" }
}

enum ArtworkPlaybackTarget {
    case track(AudioTrack, queue: [AudioTrack])
    case gridTrack(AudioTrack, queue: () -> [AudioTrack])
    case group([AudioTrack])

    func contains(_ track: AudioTrack?) -> Bool {
        guard let track else { return false }
        switch self {
        case .track(let song, _), .gridTrack(let song, _):
            return song.id == track.id
        case .group(let tracks):
            return tracks.contains { $0.id == track.id }
        }
    }

    @MainActor
    func playOrPause(using playback: PlaybackController, beforePlay: (AudioTrack) -> Void) {
        if contains(playback.current) {
            playback.togglePlayback()
            return
        }
        switch self {
        case .track(let track, let queue):
            beforePlay(track)
            playback.play(track, in: queue)
        case .gridTrack(let track, let queue):
            beforePlay(track)
            playback.play(track, in: queue())
        case .group(let tracks):
            playback.play(tracks, shuffled: false)
        }
    }
}

enum ArtworkPlaybackLayout {
    case grid
    case row
    case song

    static let songArtworkSize: CGFloat = 22
    static let songArtworkGap: CGFloat = 7
    static let songArtworkCornerRadius: CGFloat = 2

    var artworkSize: CGFloat? {
        switch self {
        case .grid: nil
        case .row: 36
        case .song: Self.songArtworkSize
        }
    }

    var buttonSize: CGFloat {
        switch self {
        case .grid: 34
        case .row: 28
        case .song: Self.songArtworkSize
        }
    }

    var buttonCornerRadius: CGFloat? {
        switch self {
        case .grid: nil
        case .row: 5
        case .song: Self.songArtworkCornerRadius
        }
    }

    var symbolSize: CGFloat {
        switch self {
        case .grid: 14
        case .row: 12
        case .song: 10
        }
    }

    var spectrumSize: CGFloat { self == .row ? 16 : 22 }
    var spectrumInset: CGFloat { self == .row ? 2 : 6 }

    func buttonFrame(in artwork: CGRect) -> CGRect {
        CGRect(x: artwork.midX - buttonSize / 2, y: artwork.midY - buttonSize / 2,
               width: buttonSize, height: buttonSize)
    }

    func containsButton(at point: CGPoint, in artwork: CGRect) -> Bool {
        let frame = buttonFrame(in: artwork)
        guard buttonCornerRadius == nil else { return frame.contains(point) }
        let dx = point.x - frame.midX
        let dy = point.y - frame.midY
        let radius = frame.width / 2
        return dx * dx + dy * dy <= radius * radius
    }
}

struct ArtworkPlaybackEffectVisibility: Equatable {
    let wave: Bool
    let spectrum: Bool

    static let hidden = Self(wave: false, spectrum: false)

    private init(wave: Bool, spectrum: Bool) {
        self.wave = wave
        self.spectrum = spectrum
    }

    init(artwork: CGRect, viewport: CGRect, rightToLeft: Bool) {
        let layout = ArtworkPlaybackLayout.grid
        let inset = layout.spectrumInset
        let size = layout.spectrumSize
        let badgeX = rightToLeft ? artwork.minX + inset : artwork.maxX - inset - size
        let badge = CGRect(x: badgeX, y: artwork.maxY - inset - size, width: size, height: size)
        wave = Self.visibleFraction(of: artwork, in: viewport) >= 0.2
        spectrum = Self.visibleFraction(of: badge, in: viewport) >= 0.4
    }

    private static func visibleFraction(of frame: CGRect, in viewport: CGRect) -> CGFloat {
        let intersection = frame.intersection(viewport)
        guard !frame.isEmpty, !intersection.isEmpty else { return 0 }
        return (intersection.width * intersection.height) / (frame.width * frame.height)
    }
}

@MainActor
struct ArtworkPlaybackModifier: ViewModifier {
    let library: LibraryStore
    let target: ArtworkPlaybackTarget
    let playback: PlaybackController
    let layout: ArtworkPlaybackLayout
    var effectsTrack: AudioTrack? = nil
    var beforePlay: (AudioTrack) -> Void = { _ in }
    let cardHoverOutset: CGSize?
    var hoverOverride: Bool?
    var buttonHoverOverride: Bool?
    var gridArtworkHover = false
    var showsButton = true
    var effectsVisibilityOverride: ArtworkPlaybackEffectVisibility?

    @State private var cardHovered = false
    @State private var artworkHovered = false

    @Environment(\.libraryPlaybackEffectsVisible) private var effectsVisible

    @ViewBuilder
    func body(content: Content) -> some View {
        let hovered = hoverOverride ?? cardHovered
        let card = playbackOverlay(for: cardSurface(for: content, hovered: hovered), hovered: hovered)
        if hoverOverride == nil, cardHoverOutset != nil {
            card.stableHover { cardHovered = $0 }
        } else {
            card
        }
    }

    @ViewBuilder
    private func cardSurface(for content: Content, hovered: Bool) -> some View {
        if let cardHoverOutset {
            content.liquidGlassHover(outset: cardHoverOutset, hovered: hovered)
        } else {
            content
        }
    }

    @ViewBuilder
    private func playbackOverlay(for content: some View, hovered: Bool) -> some View {
        if effectsVisible {
            let isCurrent = target.contains(playback.current)
            let state = HomeArtworkPlaybackState(isCurrent: isCurrent, isPlaying: isCurrent && playback.playing)
            let title: LocalizedStringResource = state.showsPlaying ? "Pause" : "Play"
            content
                .overlay(alignment: layout == .grid ? .top : .leading) {
                    let artwork = ArtworkPlaybackControl(
                        library: library, effectsTrack: effectsTrack, playback: playback, state: state,
                        title: title, layout: layout,
                        hoverOverride: controlHover(cardHovered: hovered), showsButton: showsButton,
                        effectsVisibilityOverride: effectsVisibilityOverride, action: playOrPause
                    )
                    if let size = layout.artworkSize {
                        artwork.frame(width: size, height: size)
                    } else {
                        gridArtwork(artwork)
                            .frame(maxHeight: .infinity, alignment: .top)
                    }
                }
                .accessibilityAction(named: Text(title), playOrPause)
        } else {
            content
        }
    }

    @ViewBuilder
    private func gridArtwork(_ artwork: ArtworkPlaybackControl) -> some View {
        let square = artwork.aspectRatio(1, contentMode: .fit)
        if gridArtworkHover && hoverOverride == nil {
            square.stableHover { artworkHovered = $0 }
        } else {
            square
        }
    }

    private func controlHover(cardHovered: Bool) -> Bool? {
        if layout != .grid || buttonHoverOverride != nil { return buttonHoverOverride }
        return gridArtworkHover ? artworkHovered : cardHovered
    }

    private func playOrPause() {
        target.playOrPause(using: playback, beforePlay: beforePlay)
    }
}

@MainActor
private struct ArtworkPlaybackControl: View {
    let library: LibraryStore
    let effectsTrack: AudioTrack?
    let playback: PlaybackController
    let state: HomeArtworkPlaybackState
    let title: LocalizedStringResource
    let layout: ArtworkPlaybackLayout
    let hoverOverride: Bool?
    let showsButton: Bool
    let effectsVisibilityOverride: ArtworkPlaybackEffectVisibility?
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var buttonHovered = false
    @State private var visible = false
    @State private var palette = WavePalette.defaultPalette
    @FocusState private var focused: Bool

    @ViewBuilder
    var body: some View {
        if effectsTrack != nil && effectsVisibilityOverride == nil {
            controls.onScrollVisibilityChange(threshold: 0.2) { visible = $0 }
        } else {
            controls
        }
    }

    private var controls: some View {
        let showsControl = (hoverOverride ?? buttonHovered) || focused
        return ZStack(alignment: .center) {
            Color.clear.allowsHitTesting(false)
            if let track = effectsTrack, state.isCurrent, effectsVisibilityOverride?.wave ?? visible, !reduceMotion {
                WaveBackground(
                    palette: palette, activity: state.showsPlaying ? .playing : .paused, playback: playback,
                    framesPerSecond: WaveClock.artworkFramesPerSecond
                )
                    .clipShape(.rect(cornerRadius: 9))
                    .opacity(0.75)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .task(id: track.id) {
                        palette = .defaultPalette
                        if let artwork = await library.artwork(for: track) {
                            let loaded = await WavePalette.fromArtwork(artwork)
                            if !Task.isCancelled { palette = loaded }
                        }
                    }
            }
            if layout == .song, state.isCurrent, !showsControl {
                ArtworkSpectrumBadge(playback: playback, diameter: layout.buttonSize, style: .songs)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if effectsTrack != nil, effectsVisibilityOverride?.spectrum ?? true, state.showsPlaying, !showsControl {
                ArtworkSpectrumBadge(playback: playback, diameter: layout.spectrumSize,
                                     scrollVisibilityOverride: effectsVisibilityOverride?.spectrum)
                    .padding(layout.spectrumInset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
            if showsButton {
                playbackButton(showsControl: showsControl)
            }
        }
        .animation(reduceMotion ? nil : GlassHoverMotion.appearance, value: showsControl)
    }

    @ViewBuilder
    private func playbackButton(showsControl: Bool) -> some View {
        let size = layout.buttonSize
        let button = Button(action: action) {
            Group {
                if showsControl {
                    let glass = Glass.regular.interactive()
                    let symbol = CenteredControlSymbol(name: state.symbol, size: CGSize(width: size, height: size),
                                                       pointSize: layout.symbolSize)
                    if let radius = layout.buttonCornerRadius {
                        let outline = RoundedRectangle(cornerRadius: radius)
                        symbol.glassEffect(glass, in: outline)
                            .clipShape(outline)
                            .contentShape(Rectangle())
                    } else {
                        symbol.glassEffect(glass, in: Circle())
                            .contentShape(Circle())
                    }
                } else {
                    Color.clear.frame(width: size, height: size)
                }
            }
            .scaleEffect(reduceMotion || showsControl ? 1 : GlassHoverMotion.initialScale)
        }
        .buttonStyle(.plain)
        .buttonPointer(when: showsControl)
        .focused($focused)
        .accessibilityLabel(Text(title))
        .opacity(showsControl ? 1 : 0)
        .allowsHitTesting(showsControl)
        .accessibilityHidden(!showsControl)
        if hoverOverride == nil {
            button.stableHover { inside in
                buttonHovered = inside
            }
        } else {
            button
        }
    }

}
