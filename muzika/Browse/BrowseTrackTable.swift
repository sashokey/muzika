import AppKit
import SwiftUI

@MainActor
struct BrowseTrackTable: View {
    let library: LibraryStore
    let tracks: [AudioTrack]
    let playback: PlaybackController
    var sorting: Binding<TrackSortOrder>? = nil
    var navigate: ((LibraryRoute) -> Void)? = nil
    var beforePlay: (AudioTrack) -> Void = { _ in }

    @Environment(Preferences.self) private var preferences: Preferences?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.controlSize) private var controlSize
    @State private var selection: Set<String> = []
    @State private var details: AudioTrack?
    @State private var ownSorting: TrackSortOrder?

    var body: some View {
        let qualityDisplay = preferences?.audioQuality ?? .fileFormat
        let rows = sorting == nil ? ownSorting?.displaying(qualityDisplay).sorted(tracks) ?? tracks : tracks
        Table(rows, selection: $selection, sortOrder: headerSorting) {
            TableColumn(BrowseSort.title.displayTitle, sortUsing: TrackSortOrder(key: .title)) { track in
                HStack(spacing: ArtworkPlaybackLayout.songArtworkGap) {
                    trackArtwork(track, in: rows)
                    Text(track.title).lineLimit(1)
                }
            }
            .width(min: 105, ideal: 164)

            TableColumn(BrowseSort.artist.displayTitle, sortUsing: TrackSortOrder(key: .artist)) { track in
                Text(artistDisplayName(track.artist)).lineLimit(1)
            }
            .width(min: 67, ideal: 107)

            TableColumn(BrowseSort.album.displayTitle, sortUsing: TrackSortOrder(key: .album)) { track in
                Text(albumDisplayName(track.album)).lineLimit(1)
            }
            .width(min: 67, ideal: 112)

            TableColumn(qualityDisplay.title, sortUsing: TrackSortOrder(key: .quality, quality: qualityDisplay)) { track in
                Text(qualityDisplay.value(for: track)).lineLimit(1)
            }
            .width(min: 76, ideal: 90)

            TableColumn(BrowseSort.duration.displayTitle, sortUsing: TrackSortOrder(key: .duration)) { track in
                Text(timeLabel(track.duration)).monospacedDigit()
            }
            .width(min: 62, ideal: 69, max: 86)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .transformEnvironment(\.defaultMinListRowHeight) { height in
            if dynamicTypeSize == .large && controlSize == .regular {
                height = max(height, 30)
            }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if !ids.isEmpty {
                PlayTracksMenu(tracks: rows.filter { ids.contains($0.id) }, playback: playback)
                if ids.count == 1, let track = rows.first(where: { ids.contains($0.id) }) {
                    Button("Get Info", systemImage: "info.circle") { showDetails(track) }
                    if let navigate, let name = BrowseGroup.artistCredits(track).first, !name.isEmpty {
                        Button("Go to Artist", systemImage: "music.mic") {
                            navigate(.artist(AudioTrack.artistKey(name)))
                        }
                    }
                    if let navigate, !track.album.isEmpty {
                        Button("Go to Album", systemImage: "square.stack") {
                            navigate(BrowseGroup.albumRoute(track.albumKey))
                        }
                    }
                }
            }
        } primaryAction: { ids in
            playSelection(ids, in: rows)
        }
        .onKeyPress(.return) {
            guard !selection.isEmpty else { return .ignored }
            playSelection(selection, in: rows)
            return .handled
        }
        .onChange(of: selection.isEmpty ? [] : rows.map(\.id)) { _, ids in selection.formIntersection(ids) }
        .sheet(item: $details) { TrackInfoView(library: library, track: $0) }
    }

    private func trackArtwork(_ track: AudioTrack, in rows: [AudioTrack]) -> some View {
        let size = ArtworkPlaybackLayout.songArtworkSize
        return BrowseArtwork(
            library: library, track: track, pixelSize: BrowseArtwork.songThumbnailPixels,
            cornerRadius: ArtworkPlaybackLayout.songArtworkCornerRadius
        )
        .frame(width: size, height: size)
        .modifier(ArtworkPlaybackModifier(
            library: library, target: .track(track, queue: rows), playback: playback,
            layout: .song, beforePlay: beforePlay, cardHoverOutset: nil
        ))
    }

    private var headerSorting: Binding<[TrackSortOrder]> {
        Binding {
            (sorting?.wrappedValue ?? ownSorting).map { [$0.displaying(preferences?.audioQuality ?? .fileFormat)] } ?? []
        } set: { descriptors in
            guard let first = descriptors.first else { return }
            if let sorting { sorting.wrappedValue = first }
            else { ownSorting = first }
        }
    }

    private func playSelection(_ selection: Set<String>, in tracks: [AudioTrack]) {
        let selected = tracks.filter { selection.contains($0.id) }
        if selected.count == 1, let track = selected.first {
            if preferences?.songTap == .details {
                showDetails(track)
            } else {
                beforePlay(track)
                playback.play(track, in: tracks)
            }
        } else if let first = selected.first {
            beforePlay(first)
            playback.play(selected, shuffled: false)
        }
    }

    private func showDetails(_ track: AudioTrack) {
        beforePlay(track)
        details = track
    }
}

nonisolated struct TrackSortOrder: SortComparator {
    var key: BrowseSort
    var order: SortOrder = .forward
    var quality: QualityDisplay = .fileFormat

    func displaying(_ display: QualityDisplay) -> Self {
        Self(key: key, order: order, quality: key == .quality ? display : .fileFormat)
    }

    var descending: Bool {
        get { order == .reverse }
        set { order = newValue ? .reverse : .forward }
    }

    func compare(_ lhs: AudioTrack, _ rhs: AudioTrack) -> ComparisonResult {
        descending ? key.compare(rhs, lhs, quality: quality) : key.compare(lhs, rhs, quality: quality)
    }

    func sorted(_ tracks: [AudioTrack]) -> [AudioTrack] {
        key.sorted(tracks, descending: descending, quality: quality)
    }
}
