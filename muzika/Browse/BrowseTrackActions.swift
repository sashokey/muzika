import AppKit
import SwiftUI

@MainActor
struct PlayTracksMenu: View {
    let tracks: [AudioTrack]
    let playback: PlaybackController
    var allowsPlayback = true

    var body: some View {
        if allowsPlayback {
            Button("Play", systemImage: "play") { playback.play(tracks, shuffled: false) }
            if tracks.count > 1 {
                Button("Shuffle", systemImage: "shuffle") { playback.play(tracks, shuffled: true) }
            }
        }
        Button("Play Next", systemImage: "text.insert") { playback.addToQueue(tracks, next: true) }
        Button("Add to Queue", systemImage: "text.append") { playback.addToQueue(tracks, next: false) }
        if tracks.count == 1, let track = tracks.first {
            Divider()
            Button("Show in Finder", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([track.url])
            }
        }
    }
}

extension BrowseHeaderMenu {
    static func trackSort(_ sort: Binding<TrackSortOrder>) -> Self {
        Self(id: .sort, title: "Sort", symbol: "arrow.up.arrow.down", entries: [
            .choices(BrowseSort.allCases, selection: sort.key, submenu: "Sort By") { Text($0.displayTitle) },
            .separator,
            .toggle(Text("Reverse Order"), sort.descending)
        ])
    }

    static func trackFilters(_ filters: Binding<OfflineTrackFilters>, tracks: [AudioTrack]) -> Self {
        let value = filters.wrappedValue
        let formats = Set(tracks.map { $0.url.pathExtension.lowercased() })
            .union(value.format.map { [$0] } ?? []).filter { !$0.isEmpty }.sorted()
        return Self(
            id: .filters, title: "Filters",
            symbol: value == .init() ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill",
            entries: [
                .choices(OfflineTrackFilters.Quality.allCases, selection: filters.quality, submenu: "Quality") {
                    Text($0.displayTitle)
                },
                .choices([nil] + formats.map(Optional.some), selection: filters.format, submenu: "Format") {
                    if let format = $0 { Text(format.uppercased()) } else { Text("All") }
                },
                .choices(OfflineTrackFilters.Metadata.allCases, selection: filters.metadata, submenu: "Metadata") {
                    Text($0.displayTitle)
                },
                .separator,
                .command(Text("Reset"), enabled: value != .init()) { filters.wrappedValue = .init() }
            ]
        )
    }
}

@MainActor
struct BrowsePlaybackButtons: View {
    let tracks: [AudioTrack]
    let playback: PlaybackController
    var spacing: CGFloat = 10

    var body: some View {
        HStack(spacing: spacing) {
            Button("Play", systemImage: "play.fill") { playback.play(tracks, shuffled: false) }
                .buttonStyle(GlassHoverButtonStyle.accent())
            Button("Shuffle", systemImage: "shuffle") { playback.play(tracks, shuffled: true) }
                .buttonStyle(GlassHoverButtonStyle.action())
        }
        .disabled(tracks.isEmpty)
    }
}
