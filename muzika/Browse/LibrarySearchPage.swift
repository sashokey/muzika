import SwiftUI

enum BrowseSearchScope: String, CaseIterable, Identifiable {
    case all = "All"
    case artists = "Artists"
    case albums = "Albums"
    case songs = "Songs"
    case lyrics = "Lyrics"

    var id: Self { self }

    var displayTitle: LocalizedStringResource {
        switch self {
        case .all: "All"
        case .artists: "Artists"
        case .albums: "Albums"
        case .songs: "Songs"
        case .lyrics: "Lyrics"
        }
    }
}

@MainActor
struct LibrarySearchPage: View {
    private static let contentInset: CGFloat = 26

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var query: String
    @Binding var scope: BrowseSearchScope
    @Binding var lyricIndex: BrowseLyricsIndex
    let library: LibraryStore
    let playback: PlaybackController
    let groupIndex: LibraryGroupIndex
    let navigate: (LibraryRoute) -> Void

    @AppStorage("search.recentQueries") private var recentData = Data()
    @AppStorage("search.recentDestinations") private var recentDestinationsData = Data()
    @AppStorage("search.resultsAsGrid") private var resultsAsGrid = true
    @Environment(Preferences.self) private var preferences: Preferences?
    @FocusState private var focused: Bool
    @State private var lyricMatches: [AudioTrack] = []
    @State private var searchingLyrics = false
    @State private var indexedCount = 0
    @State private var refresh = 0
    @State private var details: AudioTrack?

    private var terms: [String] { BrowseSearch.terms(query) }

    private var recent: [String] {
        (try? JSONDecoder().decode([String].self, from: recentData)) ?? []
    }

    private var recentDestinations: [BrowseSearchDestination] {
        (try? JSONDecoder().decode([BrowseSearchDestination].self, from: recentDestinationsData)) ?? []
    }

    var body: some View {
        VStack(spacing: 0) {
            BrowseHeading(title: LibraryRoute.search.title) {
                if scope == .lyrics {
                    Button("Refresh lyrics search", systemImage: "arrow.clockwise", action: refreshLyrics)
                        .buttonStyle(GlassHoverButtonStyle.action())
                }
                if !terms.isEmpty {
                    Picker("Result View", selection: $resultsAsGrid) {
                        Image(systemName: "list.bullet").accessibilityLabel("List").tag(false)
                        Image(systemName: "square.grid.2x2").accessibilityLabel("Grid").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
            }
            LibrarySearchField(
                title: "Search Library", clearTitle: "Clear Search", query: $query, focused: $focused,
                showsClearHelp: true, onSubmit: rememberQuery
            )
            Picker("Search Scope", selection: $scope) {
                ForEach(BrowseSearchScope.allCases) { item in
                    Text(item.displayTitle).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.vertical, 12)

            if terms.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        recentSearches
                    }
                    .padding(.bottom, 16)
                }
                .browseHoverGutter()
                if scope == .lyrics && searchingLyrics { lyricsProgress }
            } else if scope == .lyrics {
                if searchingLyrics { lyricsProgress }
                if !lyricMatches.isEmpty {
                    songResults(lyricMatches)
                } else if !searchingLyrics {
                    BrowseEmpty(title: "No Matching Lyrics", symbol: "quote.bubble")
                } else {
                    Spacer()
                }
            } else {
                searchResults
            }
        }
        .padding(.horizontal, Self.contentInset)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: resultsAsGrid)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: scope)
        .onAppear { focused = true }
        .onReceive(NotificationCenter.default.publisher(for: .focusLibrarySearch)) { _ in
            focused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .refreshLibraryPage)) { _ in
            if scope == .lyrics { refreshLyrics() }
        }
        .task(id: LyricQuery(scope: scope, terms: terms, revision: library.lyricsRevision, refresh: refresh)) {
            await findLyrics()
        }
        .sheet(item: $details) { TrackInfoView(library: library, track: $0) }
    }

    private var lyricsProgress: some View {
        ProgressView(
            "Indexing Local Lyrics… \(indexedCount) of \(library.tracks.count)",
            value: Double(indexedCount), total: Double(max(1, library.tracks.count))
        )
        .controlSize(.small)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private var recentSearches: some View {
        let destinations = recentDestinations.filter(destinationAvailable)
        if recent.isEmpty, destinations.isEmpty {
            BrowseEmpty(
                title: "Search Your Library",
                symbol: "magnifyingglass",
                detail: "Find artists, albums, songs, and local lyrics."
            )
            .padding(.top, 22)
        } else {
            HStack {
                sectionHeading("Recent Searches")
                Spacer()
                Button("Clear") {
                    recentData = Data()
                    recentDestinationsData = Data()
                }
                .buttonStyle(GlassHoverButtonStyle.action())
            }
            .padding(.vertical, 9)

            ForEach(recent, id: \.self) { item in
                Button {
                    query = item
                    focused = true
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "clock").foregroundStyle(.secondary)
                        Text(item).lineLimit(1)
                        Spacer()
                    }
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .buttonPointer()
                .liquidGlassHover()
                Divider()
            }
            if !destinations.isEmpty {
                sectionHeading("Recently Opened")
                    .padding(.top, 14)
                ForEach(destinations, id: \.self) { item in
                    Button {
                        openRecent(item)
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: item.symbol).foregroundStyle(.secondary)
                            Text(item.displayTitle).lineLimit(1)
                            Spacer()
                            Image(systemName: "chevron.forward").foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .buttonPointer()
                    .liquidGlassHover()
                    Divider()
                }
            }
        }
    }

    private func sectionHeading(_ title: LocalizedStringResource) -> some View {
        Text(title)
            .font(.title2.bold())
            .accessibilityAddTraits(.isHeader)
    }

    private var searchResults: some View {
        let terms = terms
        let songs = scope == .all || scope == .songs ? groupIndex.tracksMatching(query, in: library) : []
        let artists = scope == .all || scope == .artists ? groupIndex.groups(for: .artists, in: library).filter {
            BrowseSearch.matches(terms, fields: [$0.title])
        } : []
        let albums = scope == .all || scope == .albums ? groupIndex.groups(for: .albums, in: library).filter {
            BrowseSearch.matches(terms, fields: [$0.title, $0.subtitle])
        } : []
        let showSongs = !songs.isEmpty
        return Group {
            if artists.isEmpty, albums.isEmpty, !showSongs {
                BrowseEmpty(title: "No Results", symbol: "magnifyingglass", detail: "Try a different search.")
            } else if scope == .songs {
                songResults(songs)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if !artists.isEmpty {
                            resultHeading(.artists, overflow: scope == .all && artists.count > 6)
                            groupResults(Array(artists.prefix(scope == .all ? 6 : artists.count)), circular: true)
                        }
                        if !albums.isEmpty {
                            resultHeading(.albums, overflow: scope == .all && albums.count > 6)
                            groupResults(Array(albums.prefix(scope == .all ? 6 : albums.count)))
                        }
                        if showSongs {
                            resultHeading(.songs, overflow: songs.count > 12)
                            if resultsAsGrid {
                                BrowseSongGrid(
                                    library: library, tracks: songs, playback: playback,
                                    limit: 12, beforePlay: recordSong
                                )
                            } else {
                                LazyVStack(spacing: 0) {
                                    BrowseTrackRows(
                                        library: library, tracks: songs, playback: playback,
                                        limit: 12, beforePlay: recordSong
                                    )
                                }
                            }
                        }
                    }
                    .padding(.bottom, 22)
                }
                .browseHoverGutter()
            }
        }
    }

    @ViewBuilder
    private func groupResults(_ groups: [BrowseGroup], circular: Bool = false) -> some View {
        if resultsAsGrid {
            BrowseGroupGrid(groups: groups, library: library, playback: playback, open: open, circular: circular)
        } else {
            BrowseGroupList(groups: groups, library: library, playback: playback, open: open, circular: circular)
        }
    }

    @ViewBuilder
    private func songResults(_ songs: [AudioTrack]) -> some View {
        if resultsAsGrid {
            ScrollView {
                BrowseSongGrid(
                    library: library, tracks: songs, playback: playback,
                    beforePlay: recordSong
                )
            }
            .browseHoverGutter([.horizontal, .top])
        } else {
            BrowseTrackTable(library: library, tracks: songs, playback: playback, navigate: open, beforePlay: recordSong)
                .trackTableScrollEdge(underGlassHeader: false)
                .padding(.horizontal, -Self.contentInset)
        }
    }

    private func resultHeading(_ destination: BrowseSearchScope, overflow: Bool) -> some View {
        HStack {
            sectionHeading(destination.displayTitle)
            Spacer()
            if overflow {
                Button("See All") {
                    rememberQuery()
                    scope = destination
                }
                .buttonStyle(.plain)
                .buttonPointer()
                .foregroundStyle(.tint)
                .liquidGlassHover(in: .capsule, outset: CGSize(width: 6, height: 3))
            }
        }
    }

    private func rememberQuery() {
        let queries = BrowseSearch.record(query, in: recent)
        if let data = try? JSONEncoder().encode(queries) {
            recentData = data
        }
    }

    private func open(_ route: LibraryRoute) {
        rememberQuery()
        switch route {
        case .artist(let key):
            if let group = groupIndex.groups(for: .artists, in: library).first(where: { $0.route == route }) {
                record(.init(kind: .artist, key: key, title: group.title))
            }
        case .album(let key):
            if let group = groupIndex.groups(for: .albums, in: library).first(where: { $0.route == route }) {
                record(.init(kind: .album, key: key, title: group.title))
            }
        default:
            break
        }
        navigate(route)
    }

    private func recordSong(_ track: AudioTrack) {
        rememberQuery()
        record(.init(kind: .song, key: track.id, title: track.title))
    }

    private func record(_ item: BrowseSearchDestination) {
        let next = [item] + recentDestinations.filter { $0.kind != item.kind || $0.key != item.key }
        if let data = try? JSONEncoder().encode(Array(next.prefix(12))) {
            recentDestinationsData = data
        }
    }

    private func destinationAvailable(_ item: BrowseSearchDestination) -> Bool {
        switch item.kind {
        case .artist:
            return library.tracks.contains { track in
                BrowseGroup.artistNames(track.artist.isEmpty ? track.albumArtist : track.artist)
                    .contains { AudioTrack.artistKey($0) == item.key }
            }
        case .album:
            return library.tracks.contains { BrowseGroup.albumRoute($0.albumKey) == .album(item.key) }
        case .song:
            return library.availableTrack(id: item.key) != nil
        }
    }

    private func openRecent(_ item: BrowseSearchDestination) {
        record(item)
        switch item.kind {
        case .artist: navigate(.artist(item.key))
        case .album: navigate(.album(item.key))
        case .song:
            if let track = library.availableTrack(id: item.key) {
                if preferences?.songTap == .details { details = track }
                else { playback.play(track, in: [track]) }
            }
        }
    }

    private func refreshLyrics() {
        lyricIndex = BrowseLyricsIndex()
        refresh += 1
    }

    private func findLyrics() async {
        guard !Task.isCancelled else { return }
        searchingLyrics = false
        lyricMatches = []
        indexedCount = 0
        let terms = terms
        guard scope == .lyrics, !terms.isEmpty || refresh > 0 else { return }
        lyricIndex.useRevision(library.lyricsRevision)
        searchingLyrics = true
        do {
            try await Task.sleep(for: .milliseconds(160))
        } catch {
            return
        }

        var batch: [AudioTrack] = []
        for (index, track) in library.tracks.enumerated() {
            guard !Task.isCancelled else { return }
            let lyrics: String
            if let cached = lyricIndex[track.id] {
                lyrics = cached
            } else {
                let lines = await library.rawLyrics(for: track)
                guard !Task.isCancelled else { return }
                lyrics = lyricIndex.add(lines, for: track.id)
            }
            if !terms.isEmpty, terms.allSatisfy({ lyrics.contains($0) }) {
                batch.append(track)
                if batch.count == 12 {
                    lyricMatches.append(contentsOf: batch)
                    batch.removeAll(keepingCapacity: true)
                }
            }
            if (index + 1).isMultiple(of: 8) {
                indexedCount = index + 1
                await Task.yield()
            }
        }
        guard !Task.isCancelled else { return }
        indexedCount = library.tracks.count
        lyricMatches.append(contentsOf: batch)
        searchingLyrics = false
    }

    private struct LyricQuery: Equatable {
        let scope: BrowseSearchScope
        let terms: [String]
        let revision: Int
        let refresh: Int
    }
}
