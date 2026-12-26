import CoreGraphics
import Foundation
import Observation

@MainActor
@Observable
final class LibraryArtworkCache {
    @ObservationIgnored private var data = ArtworkCache()
    private(set) var revision = 0
    private(set) var byteCount = 0
    private(set) var count = 0

    private let general = LibraryArtworkCache.makeCache(mebibytes: 20)
    private let songs = LibraryArtworkCache.makeCache(mebibytes: 4)

    func value(for id: String) -> Data? {
        data.value(for: id)
    }

    func insert(_ artwork: Data, for id: String) {
        data.insert(artwork, for: id)
        updateStats()
    }

    private func updateStats() {
        byteCount = data.byteCount
        count = data.ids.count
    }

    func image(for key: String, song: Bool) -> CGImage? {
        (song ? songs : general).object(forKey: key as NSString)
    }

    func insert(_ image: CGImage, for key: String, song: Bool) {
        (song ? songs : general).setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
    }

    func clear() {
        revision &+= 1
        data = ArtworkCache()
        updateStats()
        general.removeAllObjects()
        songs.removeAllObjects()
    }

    private static func makeCache(mebibytes: Int) -> NSCache<NSString, CGImage> {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = mebibytes * 1024 * 1024
        return cache
    }
}

private nonisolated struct ArtworkCache {
    private static let maxBytes = 24 * 1_024 * 1_024
    private static let maxCount = 192

    private var dataByID: [String: Data] = [:]
    private(set) var ids: [String] = []
    private(set) var byteCount = 0

    mutating func value(for id: String) -> Data? {
        guard let data = dataByID[id] else { return nil }
        ids.removeAll { $0 == id }
        ids.append(id)
        return data
    }

    mutating func insert(_ data: Data, for id: String) {
        guard !data.isEmpty, data.count <= Self.maxBytes else { return }
        remove(id)
        while let oldest = ids.first, ids.count >= Self.maxCount || byteCount + data.count > Self.maxBytes {
            remove(oldest)
        }
        dataByID[id] = data
        ids.append(id)
        byteCount += data.count
    }

    private mutating func remove(_ id: String) {
        guard let data = dataByID.removeValue(forKey: id) else { return }
        byteCount -= data.count
        ids.removeAll { $0 == id }
    }
}
