import AppKit
import SwiftUI

enum TrackMenuAction: Hashable {
    case play, shuffle, next, append, reveal

    static func actions(count: Int, allowsPlayback: Bool) -> [Self] {
        guard count > 0 else { return [] }
        var result: [Self] = []
        if allowsPlayback {
            result.append(.play)
            if count > 1 { result.append(.shuffle) }
        }
        result += [.next, .append]
        if count == 1 { result.append(.reveal) }
        return result
    }

    var title: String {
        switch self {
        case .play: String(localized: "Play")
        case .shuffle: String(localized: "Shuffle")
        case .next: String(localized: "Play Next")
        case .append: String(localized: "Add to Queue")
        case .reveal: String(localized: "Show in Finder")
        }
    }

    var symbol: String {
        switch self {
        case .play: "play"
        case .shuffle: "shuffle"
        case .next: "text.insert"
        case .append: "text.append"
        case .reveal: "folder"
        }
    }

    @MainActor
    func perform(on tracks: [AudioTrack], playback: PlaybackController) {
        switch self {
        case .play: playback.play(tracks, shuffled: false)
        case .shuffle: playback.play(tracks, shuffled: true)
        case .next: playback.addToQueue(tracks, next: true)
        case .append: playback.addToQueue(tracks, next: false)
        case .reveal:
            if let track = tracks.first {
                NSWorkspace.shared.activateFileViewerSelecting([track.url])
            }
        }
    }
}

@MainActor
struct PlayTracksMenu: View {
    let tracks: [AudioTrack]
    let playback: PlaybackController
    var allowsPlayback = true

    var body: some View {
        ForEach(TrackMenuAction.actions(count: tracks.count, allowsPlayback: allowsPlayback), id: \.self) { action in
            if action == .reveal { Divider() }
            Button(action.title, systemImage: action.symbol) {
                action.perform(on: tracks, playback: playback)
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
