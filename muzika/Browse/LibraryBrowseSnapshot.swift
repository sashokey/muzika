import Foundation
import Observation

nonisolated struct LibraryBrowseSnapshot: Sendable {
    let artists: [BrowseGroup]
    let albums: [BrowseGroup]
    let genres: [BrowseGroup]
    let songs: [AudioTrack]
    let recentAlbums: [BrowseGroup]
    private let groupsByRoute: [LibraryRoute: BrowseGroup]

    init?(tracks: [AudioTrack]) {
        guard !Task.isCancelled else { return nil }
        albums = BrowseGroup.albums(tracks)
        guard !Task.isCancelled else { return nil }
        artists = BrowseGroup.artists(tracks)
        guard !Task.isCancelled else { return nil }
        songs = BrowseSort.title.sorted(tracks)
        guard !Task.isCancelled else { return nil }
        genres = BrowseGroup.genres(tracks)
        guard !Task.isCancelled else { return nil }
        recentAlbums = albums.sorted { $0.latest > $1.latest }
        var index: [LibraryRoute: BrowseGroup] = [:]
        index.reserveCapacity(artists.count + albums.count + genres.count)
        for category in [artists, albums, genres] {
            for group in category { index[group.route] = group }
        }
        groupsByRoute = index
    }

    func groups(for category: LibraryRoute) -> [BrowseGroup] {
        switch category {
        case .artists: artists
        case .albums: albums
        case .genres: genres
        default: []
        }
    }

    func group(for route: LibraryRoute) -> BrowseGroup? {
        groupsByRoute[route]
    }
}

@MainActor
@Observable
final class LibraryGroupIndex {
    struct Revision: Hashable {
        let library: ObjectIdentifier
        let number: Int

        @MainActor
        init(of library: LibraryStore) {
            self.library = ObjectIdentifier(library)
            number = library.revision
        }
    }

    private var prepared: (revision: Revision, snapshot: LibraryBrowseSnapshot)?
    @ObservationIgnored private var lastSearch: (revision: Revision, query: String, tracks: [AudioTrack])?

    func prepare(_ library: LibraryStore, revision: Revision) async {
        guard !Task.isCancelled, prepared?.revision != revision, Revision(of: library) == revision else { return }
        let tracks = library.tracks
        let worker = Task.detached(priority: .userInitiated) {
            LibraryBrowseSnapshot(tracks: tracks)
        }
        let snapshot = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled, Revision(of: library) == revision, let snapshot else { return }
        prepared = (revision, snapshot)
    }

    func snapshot(for revision: Revision) -> LibraryBrowseSnapshot? {
        guard let prepared, prepared.revision == revision else { return nil }
        return prepared.snapshot
    }

    func groups(for category: LibraryRoute, in library: LibraryStore) -> [BrowseGroup] {
        snapshot(for: Revision(of: library))?.groups(for: category) ?? []
    }

    func tracksMatching(_ query: String, in library: LibraryStore) -> [AudioTrack] {
        let revision = Revision(of: library)
        if let lastSearch, lastSearch.revision == revision, lastSearch.query == query { return lastSearch.tracks }
        let tracks = library.matchingTracks(query)
        lastSearch = (revision, query, tracks)
        return tracks
    }
}
