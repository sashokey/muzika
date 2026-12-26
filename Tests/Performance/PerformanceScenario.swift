enum PerformanceScenario: String, CaseIterable {
    case home = "navigate.home"
    case search = "navigate.search"
    case recentlyAdded = "navigate.recently_added"
    case artists = "navigate.artists"
    case albums = "navigate.albums"
    case songs = "navigate.songs"
    case genres = "navigate.genres"
    case folders = "navigate.folders"
    case history = "navigate.history"
    case statistics = "navigate.statistics"
    case rewind = "navigate.rewind"
    case settings = "navigate.settings"
    case appearanceSettings = "settings.Appearance"
    case playbackSettings = "settings.Playback"
    case lyricsSettings = "settings.Lyrics"
    case librarySettings = "settings.Local Library"
    case keyboardSettings = "settings.Keyboard Shortcuts"
    case storageSettings = "settings.Storage & Cache"
    case aboutSettings = "settings.About"
    case artistAlbums = "navigate.artist_albums"
    case genreHover = "genres.artwork_hover"
    case songArtwork = "songs.artwork_cache_size"
    case sharedThumbnail = "artwork.shared_thumbnail_cache"
    case queueRaster = "queue.header_and_current_track_raster"
    case back = "navigation.back"
    case forward = "navigation.forward"
    case query = "search.query"
    case sortDuration = "sort.duration"
    case sortDurationReverse = "sort.duration_reverse"
    case filterMetadata = "filter.metadata"
    case queueAdd = "queue.add"
    case queueNext = "queue.play_next"
    case queueMove = "queue.move"
    case queueRemove = "queue.remove"
    case queueLock = "queue.lock"
    case play = "playback.play"
    case seek = "playback.seek"
    case pause = "playback.pause"
    case resume = "playback.resume"
    case next = "playback.next"
    case previous = "playback.previous"
    case shuffle = "playback.shuffle"
    case repeatAll = "playback.repeat"
    case volume = "playback.volume"
    case openPlayer = "player.open"
    case spectrumWidth = "player.audio_info_spectrum_width"
    case spectrumAttack = "player.audio_info_spectrum_hold_attack"
    case spectrumTiming = "player.audio_info_spectrum_timing"
    case highRateSpectrum = "player.audio_info_spectrum_high_sample_rate"
    case nativeSeek = "player.time_labels_and_native_seek"
    case credits = "player.track_credit_visibility"
    case showLyrics = "player.lyrics"
    case autoFollow = "lyrics.auto_follow"
    case visibleLine = "lyrics.visible_active_line"
    case followPlayback = "lyrics.follow_during_playback"
    case manualScroll = "lyrics.manual_scroll"
    case refreshLyrics = "lyrics.refresh_open_panel"
    case showQueue = "player.queue"
    case closePlayer = "player.close"
    case lookup = "lyrics.lookup"
    case decode = "artwork.decode"
    case waveFrame = "waves.frame"
    case reusableMaps = "waves.reusable_maps"
    case scan = "library.scan"
    case clearArtwork = "cache.artwork_clear"
    case dismiss = "playback.dismiss"
    case scrollDown = "home.shuffle_scroll_down"
    case scrollUp = "home.shuffle_scroll_up"

    init?(route: LibraryRoute) {
        switch route {
        case .home: self = .home
        case .search: self = .search
        case .recentlyAdded: self = .recentlyAdded
        case .artists: self = .artists
        case .albums: self = .albums
        case .songs: self = .songs
        case .genres: self = .genres
        case .folders: self = .folders
        case .history: self = .history
        case .statistics: self = .statistics
        case .rewind: self = .rewind
        case .settings: self = .settings
        case .artist, .album, .folder, .genre: return nil
        }
    }

    enum Mode: String {
        case suite, home
    }

    var mode: Mode {
        switch self {
        case .scrollDown, .scrollUp: .home
        default: .suite
        }
    }

    static func required(for mode: Mode) -> [Self] {
        allCases.filter { $0.mode == mode }
    }
}
