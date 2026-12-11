import Combine
import SwiftUI

@MainActor
struct ListeningBrowser: View {
    let route: LibraryRoute
    let library: LibraryStore
    let playback: PlaybackController
    let history: HistoryStore
    let recentAlbums: [BrowseGroup]
    let navigate: (LibraryRoute) -> Void
    let back: () -> Void
    var playbackArtworkIsVisible = true

    @Environment(Preferences.self) private var preferences: Preferences?
    @State private var period = ListeningPeriod.all

    private static let homeSectionSpacing: CGFloat = 20
    private static let homeHeadingSpacing: CGFloat = 10

    var body: some View {
        if route == .home {
            listeningScroll
                .padding(.horizontal, 26)
                .browseScrollUnderHeader()
                .browseGlassHeader(spacing: BrowseLayout.headerSpacing) {
                    heading.padding(.horizontal, 26)
                }
                .task(id: history.homeRepeatRefreshDate) {
                    await history.waitForHomeRepeatRefresh()
                }
                .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)
                    .merge(with: NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange))) { _ in
                    history.systemTimeDidChange()
                }
        } else {
            VStack(spacing: 0) {
                heading
                listeningScroll
            }
            .padding(.horizontal, 26)
        }
    }

    private var heading: some View {
        BrowseHeading(title: route.title, back: route == .home ? nil : back) {
            if route == .statistics {
                Picker("Period", selection: $period) {
                    ForEach(ListeningPeriod.allCases) { period in
                        Text(period.displayTitle).tag(period)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }

    private var listeningScroll: some View {
        ScrollView {
            switch route {
            case .home: home.padding(.trailing, 26)
            case .history: timeline
            case .statistics:
                let start = period.start
                statistics(since: start, ranked: history.rankings(in: library.sessionTracks, since: start))
            case .rewind: rewind
            default: EmptyView()
            }
        }
        .browseHoverGutter(route == .home ? .leading : [.horizontal, .top])
    }

    private var home: some View {
        let available = library.sessionTracks
        let sections = history.homeSections(in: available)
        let recent = BrowseGroup.recentAlbumRepresentatives(sections.recent)
        let latest = recentAlbums
        let repeated = sections.repeated
        let resumable = playback.current.flatMap { current in available.first { $0.id == current.id } }
        return VStack(alignment: .leading, spacing: Self.homeSectionSpacing) {
            if !library.tracks.isEmpty {
                HomeShuffleButton(allowsMotion: playbackArtworkIsVisible) {
                    playback.play(library.tracks, shuffled: true)
                }
            }
            if !recent.isEmpty {
                VStack(alignment: .leading, spacing: Self.homeHeadingSpacing) {
                    HStack {
                        Label("Recently Played", systemImage: "clock")
                            .font(.title2.bold())
                            .accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button("Listening Statistics", systemImage: "chevron.right") { navigate(.statistics) }
                            .controlSize(.small)
                            .buttonStyle(GlassHoverButtonStyle.action())
                    }
                    BrowseSongGrid(
                        library: library, tracks: recent, playback: playback,
                        rows: .single, playbackOnly: true, showsPlaybackEffects: playbackArtworkIsVisible
                    )
                }
            } else if !sections.hasHistory, history.continueListening, let resumable {
                continueListening(resumable)
            }
            if !latest.isEmpty {
                VStack(alignment: .leading, spacing: Self.homeHeadingSpacing) {
                    HStack {
                        Text("Recently Added").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button("See All") { navigate(.recentlyAdded) }
                            .controlSize(.small)
                            .buttonStyle(GlassHoverButtonStyle.action())
                    }
                    BrowseGroupGrid(
                        groups: latest, library: library, playback: playback, open: navigate, rows: .compactSingle
                    )
                }
            }
            if !repeated.isEmpty {
                playbackSection("On Repeat", tracks: repeated, symbol: "repeat")
            }
            if recent.isEmpty, latest.isEmpty, resumable == nil {
                BrowseEmpty(
                    title: "Nothing Played Yet",
                    symbol: "clock",
                    detail: "Songs you play from your library will appear here."
                )
                .padding(.vertical, 12)
                Button("Browse Library", systemImage: "music.note.list") { navigate(.recentlyAdded) }
                    .buttonStyle(GlassHoverButtonStyle.action())
                    .frame(maxWidth: .infinity)
            }
            HStack(spacing: 12) {
                Button("Listening History", systemImage: LibraryRoute.history.symbol) { navigate(.history) }
                    .buttonStyle(GlassHoverButtonStyle.action())
                if recent.isEmpty {
                    Button("Listening Statistics", systemImage: LibraryRoute.statistics.symbol) { navigate(.statistics) }
                        .buttonStyle(GlassHoverButtonStyle.action())
                }
                Button("Listening Rewind", systemImage: LibraryRoute.rewind.symbol) { navigate(.rewind) }
                    .buttonStyle(GlassHoverButtonStyle.action())
                Spacer()
            }
        }
        .padding(.bottom, 24)
    }

    private func continueListening(_ last: AudioTrack) -> some View {
        HStack(spacing: 12) {
            BrowseArtwork(library: library, track: last, pixelSize: 160)
                .frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 4) {
                Text("Continue Listening").font(.headline)
                Text(verbatim: last.artist.isEmpty ? last.title : "\(last.title) · \(last.artist)")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button("Play", systemImage: "play.fill") {
                if playback.current?.id == last.id {
                    if !playback.playing { playback.togglePlayback() }
                } else {
                    playback.play(last, in: [last])
                }
            }
            .buttonStyle(GlassHoverButtonStyle.accent())
        }
        .padding(12)
        .background(.quaternary.opacity(0.7), in: .rect(cornerRadius: 10))
    }

    private func playbackSection(_ title: LocalizedStringResource, tracks: [AudioTrack], symbol: String) -> some View {
        VStack(alignment: .leading, spacing: Self.homeHeadingSpacing) {
            Label {
                Text(title)
            } icon: {
                Image(systemName: symbol)
            }
            .font(.title2.bold())
            .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                BrowseTrackRows(
                    library: library, tracks: tracks, playback: playback, limit: 6,
                    showsPlaybackEffects: playbackArtworkIsVisible
                )
            }
        }
    }

    @ViewBuilder
    private var timeline: some View {
        let available = library.sessionTracks
        let availableIDs = Set(available.map(\.id))
        let events = history.events.reversed().filter { availableIDs.contains($0.trackID) }
        if history.events.isEmpty {
            BrowseEmpty(title: "No Listening History", symbol: "clock.arrow.circlepath")
                .padding(.top, 22)
        } else if events.isEmpty {
            BrowseEmpty(title: "No Available Songs", symbol: "clock.arrow.circlepath").padding(.top, 22)
        } else if preferences?.historyGrid == true {
            BrowseSongGrid(library: library, tracks: history.recent(in: available), playback: playback)
                .padding(.bottom, 20)
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(events) { event in
                    if let track = library.track(id: event.trackID) {
                        Button {
                            playback.play(track, in: [track])
                        } label: {
                            eventRow(event)
                        }
                        .buttonStyle(.plain)
                        .buttonPointer()
                        .liquidGlassHover()
                        .contextMenu {
                            PlayTracksMenu(tracks: [track], playback: playback)
                        }
                        Divider()
                    }
                }
            }
            .padding(.bottom, 20)
        }
    }

    private func eventRow(_ event: ListeningEvent) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(event.title).fontWeight(.medium)
                Text(artistDisplayName(event.artist))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(event.timestamp, format: .dateTime.month(.abbreviated).day().hour().minute())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(timeLabel(event.seconds))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 45, alignment: .trailing)
        }
        .padding(.vertical, 9)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func statistics(since date: Date?, ranked: [TrackListening]) -> some View {
        let summary = history.summarize(since: date)
        if summary.count == 0 {
            BrowseEmpty(title: "No Listening Data", symbol: "chart.bar").padding(.top, 22)
        } else {
            VStack(alignment: .leading, spacing: 16) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 125), spacing: 10)], alignment: .leading, spacing: 10) {
                    statistic("Plays", value: summary.count.formatted(), symbol: "play")
                    statistic("Listening Time", value: timeLabel(summary.seconds), symbol: "timer")
                    statistic("Songs", value: summary.trackCount.formatted(), symbol: "music.note")
                    statistic("Artists", value: summary.artistCount.formatted(), symbol: "music.mic")
                }
                if !ranked.isEmpty {
                    let rankedTracks = ranked.map(\.track)
                    Text("Top Songs").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(ranked.prefix(50))) { result in
                            HStack {
                                Button {
                                    playback.play(result.track, in: rankedTracks)
                                } label: {
                                    BrowseTrackRow(library: library, track: result.track)
                                }
                                .buttonStyle(.plain)
                                .buttonPointer()
                                .modifier(ArtworkPlaybackModifier(
                                    library: library, target: .track(result.track, queue: rankedTracks),
                                    playback: playback, layout: .row, cardHoverOutset: BrowseTrackRow.hoverOutset
                                ))
                                Text("Plays: \(result.count)")
                                    .frame(minWidth: 60, alignment: .trailing)
                                    .foregroundStyle(.secondary)
                            }
                            Divider().padding(.leading, 46)
                        }
                    }
                }
            }
            .padding(.bottom, 24)
        }
    }

    private var rewind: some View {
        let start = Calendar.current.dateInterval(of: .year, for: .now)?.start
        let ranked = history.rankings(in: library.sessionTracks, since: start)
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Your Year in Music").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                if !ranked.isEmpty {
                    BrowsePlaybackButtons(tracks: ranked.map(\.track), playback: playback)
                }
            }
            statistics(since: start, ranked: ranked)
        }
    }

    private func statistic(_ title: LocalizedStringResource, value: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label {
                Text(title)
            } icon: {
                Image(systemName: symbol)
            }
            .foregroundStyle(.secondary)
            .lineLimit(1)
            Text(value).font(.title2.bold())
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary.opacity(0.7), in: .rect(cornerRadius: 10))
    }

    private enum ListeningPeriod: String, CaseIterable, Identifiable {
        case all = "All Time"
        case week = "Last 7 Days"
        case month = "Last 30 Days"
        case year = "This Year"
        var id: Self { self }

        var displayTitle: LocalizedStringResource {
            switch self {
            case .all: "All Time"
            case .week: "Last 7 Days"
            case .month: "Last 30 Days"
            case .year: "This Year"
            }
        }

        var start: Date? {
            let calendar = Calendar.current
            switch self {
            case .all: return nil
            case .week: return calendar.date(byAdding: .day, value: -7, to: .now)
            case .month: return calendar.date(byAdding: .day, value: -30, to: .now)
            case .year: return calendar.dateInterval(of: .year, for: .now)?.start
            }
        }
    }
}
