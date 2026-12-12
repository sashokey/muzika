import AppKit
import SwiftUI

struct NowPlayingView: View {
    @Bindable var state: AppState
    var openingAnimation: Animation?
    var reserveLibraryToolbar: (CGFloat?) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.scenePhase) private var scenePhase
    @State private var lyricsLoad: LyricsLoad?
    @State private var palette = WavePalette.defaultPalette
    @State private var paletteTrackID: AudioTrack.ID?
    @State private var editingTime: Double?
    @State private var windowPrepared = false
    @State private var visibleWindow = false
    @State private var fullscreenTopPadding: CGFloat?
    @State private var presentingAudioInfo = false
    @MainActor
    private enum PanelControlsLayout {
        static let spacing: CGFloat = 6
        static let padding: CGFloat = 6
        static let width = 3 * PlayerIcon.size.width + 2 * spacing + 2 * padding
    }

    private let panelControlsHeight: CGFloat = 40

    var body: some View {
        if let track = state.playback.current {
            let presentation = PlaybackPresentation(
                trackID: track.id, panel: state.panel, lyricsRevision: state.library.lyricsRevision
            )
            GeometryReader { proxy in
                if windowPrepared {
                    ZStack {
                        background(track: track)
                        playerLayout(track, size: proxy.size, windowTopInset: proxy.safeAreaInsets.top)
                    }
                    .transition(.opacity)
                }
            }
            .animation(openingAnimation, value: windowPrepared)
            .environment(\.colorScheme, .dark)
            .foregroundStyle(.white)
            .onChange(of: state.playback.currentEntryID) { _, _ in editingTime = nil }
            .background {
                PlayerWindowProbe(
                    visibility: { visibleWindow = $0 }, topPadding: { fullscreenTopPadding = $0 },
                    reserveLibraryToolbar: reserveLibraryToolbar,
                    prepared: {
                        guard state.showingPlayer else { return false }
                        windowPrepared = true
                        return true
                    }
                )
            }
            .task(id: TrackResourceKey(trackID: track.id, revision: state.library.artworkRevision)) {
                var value = WavePalette.defaultPalette
                if let cover = await state.library.artwork(for: track) {
                    value = await WavePalette.fromArtwork(cover)
                }
                guard !Task.isCancelled else { return }
                palette = value
                paletteTrackID = track.id
            }
            .task(id: presentation) {
                guard presentation.panel == .lyrics else { return }
                if lyricsLoad?.trackID != track.id {
                    lyricsLoad = LyricsLoad(trackID: track.id, status: .loading)
                }
                do {
                    let document = try await state.library.lyrics(for: track)
                    if !Task.isCancelled { lyricsLoad = LyricsLoad(trackID: track.id, status: .ready(document)) }
                } catch {
                    if !Task.isCancelled { lyricsLoad = LyricsLoad(trackID: track.id, status: .failed) }
                }
            }
            .sheet(isPresented: $state.showingInfo) {
                TrackInfoView(library: state.library, track: track)
            }
        }
    }

    private var waveActivity: WaveActivity {
        guard visibleWindow, scenePhase != .background, !reduceMotion else { return .inactive }
        return state.playback.playing ? .playing : .paused
    }

    private func background(track: AudioTrack) -> some View {
        let fullScreen = state.preferences.coverStyle == .fullscreen
        let softenedArtwork = state.preferences.forceBlur
        let scrim = reduceTransparency && !state.preferences.forceBlur ? 0.56 : 0.26
        return ZStack {
            Color.black
            if fullScreen || softenedArtwork {
                PlayingCover(library: state.library, track: track, maxPixels: 768)
                    .blur(radius: softenedArtwork ? 24 : 0, opaque: true)
                    .clipped()
                    .opacity(0.46)
            }
            LinearGradient(colors: [Color(palette.highlight), Color(palette.shadow)], startPoint: .topLeading, endPoint: .bottomTrailing)
                .opacity(fullScreen || softenedArtwork ? 0.5 : 1)
                .animation(panelAnimation, value: palette)
            WaveBackground(palette: palette, activity: paletteTrackID == track.id ? waveActivity : .inactive, playback: state.playback)
                .opacity(fullScreen ? 0.50 : 0.86)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            Color.black.opacity(state.panel == .lyrics ? max(0.48, scrim + 0.11) : scrim)
                .animation(panelAnimation, value: state.panel == .lyrics)
        }
        .ignoresSafeArea()
    }

    private var panelAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.22)
    }

    private func playerLayout(_ track: AudioTrack, size: CGSize, windowTopInset: CGFloat) -> some View {
        let horizontalInset: CGFloat = 23
        let topInset = 15 + (fullscreenTopPadding ?? 0)
        let usableWidth = max(0, size.width - horizontalInset * 2)
        let splitWidth = max(0, usableWidth - 32)
        let leftWidth = splitWidth * 5 / 11
        let hasPanel = state.panel != nil
        let artworkHeight = max(0, size.height - (fullscreenTopPadding ?? 0))
        let preferredArtworkSize = hasPanel
            ? max(126, min(size.width * 0.39 - 24, artworkHeight * 0.54, leftWidth))
            : min(max(210, artworkHeight * 0.53), max(220, size.width * 0.48))
        let artworkSize = min(preferredArtworkSize, max(126, artworkHeight - 300))

        return ZStack(alignment: .leading) {
            playerColumn(track: track, artworkSize: artworkSize)
                .frame(width: hasPanel ? leftWidth : usableWidth)
                .frame(maxHeight: .infinity)
                .padding(.top, topInset + 46)
                .padding(.bottom, 15)
            ZStack {
                if let panel = state.panel {
                    detailPanel(panel, trackID: track.id, windowTopInset: windowTopInset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .id(panel)
                        .transition(.opacity)
                }
            }
            .frame(width: splitWidth - leftWidth)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, horizontalInset)
        .overlay(alignment: .topLeading) {
            PlayerIcon("Close Now Playing", symbol: "xmark", action: state.closePlayer)
                .padding(5)
                .padding(.leading, horizontalInset)
                .padding(.top, topInset)
        }
        .overlay(alignment: .bottomTrailing) {
            panelControls
                .padding(.trailing, horizontalInset)
                .padding(.bottom, 15)
        }
        .animation(panelAnimation, value: state.panel)
    }

    private func playerColumn(track: AudioTrack, artworkSize: CGFloat) -> some View {
        let spacing: CGFloat = 13
        return VStack(alignment: .leading, spacing: spacing) {
            PlayingCover(library: state.library, track: track, maxPixels: 960)
                .frame(width: artworkSize, height: artworkSize)
                .shadow(color: .black.opacity(0.26), radius: 22, y: 10)
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(track.title)
                        .font(.title2.bold())
                        .lineLimit(2)
                    PlayingTrackCredits(track: track, showsAlbum: state.preferences.showsNowPlayingAlbum,
                                        showsReleaseYear: state.preferences.showsNowPlayingReleaseYear,
                                        navigate: state.navigate)
                }
                Spacer(minLength: 0)
                Menu {
                    Button("Get Info") { state.showingInfo = true }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([track.url]) }
                    Divider()
                    Button("Go to Album") { state.navigate(BrowseGroup.albumRoute(track.albumKey)) }
                        .disabled(track.isTemporary)
                    Button("Go to Artist") {
                        let artist = BrowseGroup.artistCredits(track).first ?? ""
                        state.navigate(.artist(AudioTrack.artistKey(artist)))
                    }
                    .disabled(track.isTemporary)
                } label: {
                    CenteredControlSymbol(name: "ellipsis", size: PlayerIcon.size, pointSize: 16)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .buttonPointer()
                .menuIndicator(.hidden)
                .frame(width: PlayerIcon.size.width, height: PlayerIcon.size.height)
                .liquidGlassHover(in: Circle())
                .help("More")
                .accessibilityLabel("More")
            }
            Scrubber(
                playback: state.playback, duration: track.duration, editingTime: $editingTime,
                followsPlaybackClock: true, isVisible: visibleWindow
            )
            fullTimeAndFormat(track)
            TransportControls(playback: state.playback, compact: false)
                .padding(.top, 4)
        }
        .padding(.bottom, panelControlsHeight + spacing)
        .frame(width: artworkSize)
        .frame(maxWidth: .infinity)
    }

    private func fullTimeAndFormat(_ track: AudioTrack) -> some View {
        let labels = state.playback.timeLabels
        let elapsedPreview = editingTime.map(PlaybackTimeLabels.displayedSecond)
        let remainingPreview = editingTime.map { PlaybackTimeLabels.displayedSecond(track.duration - $0) }
        let hoverOutset = CGSize(width: 6, height: 3)
        return HStack {
            NowPlayingTimeLabel(labels: labels, remaining: false, preview: elapsedPreview)
            Spacer(minLength: 2)
            Button {
                presentingAudioInfo.toggle()
            } label: {
                Label {
                    Text(track.quality)
                } icon: {
                    Group {
                        if state.preferences.showsNowPlayingAudioSpectrum {
                            ArtworkSpectrumBadge(
                                playback: state.playback, diameter: PlayerIcon.glyphSize,
                                style: .audioInfo, isPresented: visibleWindow, width: PanelControlsLayout.width,
                                verticalOutset: hoverOutset.height
                            )
                        } else {
                            Image(systemName: "waveform")
                        }
                    }
                    .accessibilityHidden(true)
                }
                .lineLimit(1)
                .padding(.horizontal, hoverOutset.width)
                .padding(.vertical, hoverOutset.height)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .buttonPointer()
            .liquidGlassHover(in: Capsule(), outset: .zero)
            .help("Audio info")
            .accessibilityLabel("Audio info, \(track.quality)")
            .popover(isPresented: $presentingAudioInfo) {
                VStack(alignment: .leading, spacing: 9) {
                    Text("Audio info").font(.headline)
                    Text(track.quality)
                    if let bitrate = track.bitrate, track.bitDepth != nil { Text("\(bitrate / 1_000) kbps") }
                    if let channels = track.channels { Text("\(channels) channels") }
                    Button("Get Info") {
                        presentingAudioInfo = false
                        state.showingInfo = true
                    }
                    .buttonStyle(GlassHoverButtonStyle())
                }
                .padding(15)
                .frame(minWidth: 180)
            }
            .padding(.horizontal, -hoverOutset.width)
            .padding(.vertical, -hoverOutset.height)
            Spacer(minLength: 2)
            NowPlayingTimeLabel(labels: labels, remaining: true, preview: remainingPreview)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func detailPanel(_ panel: PlayerPanel, trackID: AudioTrack.ID, windowTopInset: CGFloat) -> some View {
        switch panel {
        case .lyrics:
            let clearance: CGFloat = windowTopInset > 0 ? 1 : 0
            lyricsPane(trackID: trackID, topOverflow: windowTopInset + clearance)
                .padding(.top, clearance)
                .ignoresSafeArea(.container, edges: .bottom)
        case .queue:
            QueuePanel(playback: state.playback, library: state.library)
                .environment(\.libraryPlaybackEffectsVisible, visibleWindow)
                .padding(.top, 15 + (fullscreenTopPadding ?? 0))
                .padding(.bottom, 15 + panelControlsHeight + 8)
        }
    }

    private func lyricsPane(trackID: AudioTrack.ID, topOverflow: CGFloat) -> some View {
        let status = lyricsLoad?.trackID == trackID ? lyricsLoad?.status ?? .loading : .loading
        return ZStack {
            switch status {
            case .loading:
                ProgressView("Loading lyrics…").transition(.opacity)
            case .ready(let document):
                if let document {
                    LyricsPanel(
                        document: document, position: { state.playback.livePosition }, playing: state.playback.playing,
                        offset: state.preferences.lyricsOffset, textSize: state.preferences.lyricsSize,
                        blur: state.preferences.lyricsBlur && (!reduceTransparency || state.preferences.forceBlur),
                        highlighting: state.preferences.animatesWordHighlighting ? .progressive : .immediate,
                        automaticallyScrollsUntimedLyrics: state.preferences.automaticallyScrollsUntimedLyrics,
                        seek: state.playback.seek(to:), topOverflow: topOverflow,
                        positionSnapshot: { state.playback.position }, duration: state.playback.current?.duration,
                        bottomClearance: panelControlsHeight + 12, isWindowVisible: visibleWindow,
                        untimedPlacement: .init(firstLine: state.preferences.untimedFirstLine,
                                                lastLine: state.preferences.untimedLastLine)
                    )
                    .id(trackID)
                    .transition(.opacity)
                } else {
                    ContentUnavailableView("No Lyrics", systemImage: "quote.bubble", description: Text("No local lyrics were found for this song."))
                        .transition(.opacity)
                }
            case .failed:
                ContentUnavailableView("Lyrics Unavailable", systemImage: "quote.bubble", description: Text("The local lyrics could not be read."))
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(panelAnimation, value: status)
    }

    private var panelControls: some View {
        HStack(spacing: PanelControlsLayout.spacing) {
            PlayerVolumeButton(state: state, acceptsWheel: { state.showingPlayer })
            PlayerIcon("Lyrics", symbol: "quote.bubble", highlighted: state.panel == .lyrics) { state.togglePanel(.lyrics) }
            PlayerIcon("Up Next", symbol: "list.bullet", highlighted: state.panel == .queue) { state.togglePanel(.queue) }
        }
        .padding(PanelControlsLayout.padding)
        .frame(width: PanelControlsLayout.width, height: panelControlsHeight)
        .glassEffect(.regular, in: .capsule)
    }

    private enum LyricsStatus: Equatable {
        case loading, ready(LyricsDocument?), failed
    }

    private struct LyricsLoad {
        let trackID: AudioTrack.ID
        let status: LyricsStatus
    }

    private struct PlaybackPresentation: Hashable {
        let trackID: String
        let panel: PlayerPanel?
        let lyricsRevision: Int
    }
}

private struct NowPlayingTimeLabel: View {
    let labels: PlaybackTimeLabels
    let remaining: Bool
    let preview: Int?

    var body: some View {
        let seconds = preview ?? (remaining ? labels.remainingSecond : labels.elapsedSecond)
        Text((remaining ? "-" : "") + elapsedLabel(seconds)).monospacedDigit()
    }
}
