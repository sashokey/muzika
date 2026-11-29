import SwiftUI

@MainActor
struct BrowseTrackRows: View {
    let library: LibraryStore
    let tracks: [AudioTrack]
    let playback: PlaybackController
    var limit: Int? = nil
    var showsPlaybackEffects = false
    var beforePlay: (AudioTrack) -> Void = { _ in }

    @Environment(Preferences.self) private var preferences: Preferences?
    @State private var details: AudioTrack?

    var body: some View {
        ForEach(tracks.prefix(limit ?? tracks.count)) { track in
            Button {
                beforePlay(track)
                if preferences?.songTap == .details {
                    details = track
                } else {
                    playback.play(track, in: tracks)
                }
            } label: {
                BrowseTrackRow(library: library, track: track)
            }
            .buttonStyle(.plain)
            .buttonPointer()
            .modifier(ArtworkPlaybackModifier(
                library: library, target: .track(track, queue: tracks), playback: playback,
                layout: .row, effectsTrack: showsPlaybackEffects ? track : nil, beforePlay: beforePlay,
                cardHoverOutset: BrowseTrackRow.hoverOutset
            ))
            .contextMenu {
                PlayTracksMenu(tracks: [track], playback: playback)
                Button("Get Info", systemImage: "info.circle") {
                    beforePlay(track)
                    details = track
                }
            }
            Divider().padding(.leading, 46)
        }
        .sheet(item: $details) { TrackInfoView(library: library, track: $0) }
    }
}

@MainActor
struct BrowseTrackRow: View {
    static let hoverOutset = CGSize(width: 6, height: 1)

    let library: LibraryStore
    let track: AudioTrack

    var body: some View {
        HStack(spacing: 10) {
            BrowseArtwork(library: library, track: track, pixelSize: BrowseArtwork.smallThumbnailPixels)
                .frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(track.title).fontWeight(.medium).lineLimit(1)
                Text(artistDisplayName(track.artist))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text(timeLabel(track.duration)).foregroundStyle(.secondary).monospacedDigit()
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

@MainActor
struct BrowseSongGrid: View {
    let library: LibraryStore
    let tracks: [AudioTrack]
    let playback: PlaybackController
    var limit: Int? = nil
    var rows: GroupGridRows = .multiple
    var playbackOnly = false
    var showsPlaybackEffects = false
    var beforePlay: (AudioTrack) -> Void = { _ in }

    @Environment(Preferences.self) private var preferences: Preferences?
    @State private var details: AudioTrack?

    var body: some View {
        let primaryAction: ((AudioTrack) -> Void)? = playbackOnly ? nil : { select($0) }
        let actions = BrowseGridTrackActions(select: primaryAction, getInfo: showDetails, beforePlay: beforePlay)
        BrowseGroupGrid(
            tracks: tracks, library: library, playback: playback, actions: actions,
            limit: limit, rows: rows, showsPlaybackEffects: showsPlaybackEffects
        )
        .sheet(item: $details) { TrackInfoView(library: library, track: $0) }
    }

    private func select(_ track: AudioTrack) {
        if preferences?.songTap == .details {
            showDetails(track)
        } else {
            beforePlay(track)
            playback.play(track, in: tracks)
        }
    }

    private func showDetails(_ track: AudioTrack) {
        beforePlay(track)
        details = track
    }
}
