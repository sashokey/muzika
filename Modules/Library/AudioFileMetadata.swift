import AudioToolbox
import AVFoundation
import Foundation

nonisolated enum AudioFileMetadata {
    static let supportedExtensions = AudioCodec.pcmExtensions.union([
        "aac", "ac3", "eac3", "flac", "m4a", "m4b", "mp2", "mp3", "mp4"
    ])

    enum ReadError: LocalizedError {
        case unreadable(OSStatus)
        case empty
        case offline

        var errorDescription: String? { LibraryScanIssue.localize(message) }

        var message: String {
            switch self {
            case .unreadable(let status): "The audio file could not be opened (\(status))."
            case .empty: "The file does not contain a playable audio stream."
            case .offline: "The item is not available offline."
            }
        }
    }

    static func read(_ url: URL, addedAt: Date, isTemporary: Bool) async throws -> AudioTrack {
        try Task.checkCancellation()
        guard !url.needsDownload else { throw ReadError.offline }
        var handle: AudioFileID?
        let status = unsafe AudioFileOpenURL(url as CFURL, .readPermission, 0, &handle)
        guard status == noErr, let handle = unsafe handle else { throw ReadError.unreadable(status) }
        defer { unsafe AudioFileClose(handle) }

        guard let stream = unsafe property(handle, kAudioFilePropertyDataFormat, default: AudioStreamBasicDescription()),
              stream.mSampleRate.isFinite, stream.mSampleRate > 0,
              stream.mChannelsPerFrame > 0 else { throw ReadError.empty }
        let duration = unsafe property(handle, kAudioFilePropertyEstimatedDuration, default: 0.0)
        guard let duration, duration.isFinite, duration > 0 else { throw ReadError.empty }
        let bitrate = unsafe property(handle, kAudioFilePropertyBitRate, default: UInt32(0)).flatMap(positive)
        let info = unsafe infoDictionary(handle)
        let codec = AudioCodec(formatID: stream.mFormatID)
        let flac = codec == .flac ? try? FLACMetadata.load(url) : nil
        let items = flac == nil ? await metadata(at: url) : []

        func value(_ tags: [String], metadata identifiers: [String], info key: String? = nil) async -> String? {
            for tag in tags {
                if let value = flac?[tag] { return value }
            }
            if let value = await text(in: items, identifiers) { return value }
            return key.flatMap { info[$0] }
        }

        let title = await value(["TITLE"], metadata: ["common/title", "id3/TIT2", "itsk/©nam"], info: "title")
        let artist = await value(["ARTIST"], metadata: ["common/artist", "id3/TPE1", "itsk/©ART"], info: "artist") ?? ""
        let album = await value(["ALBUM"], metadata: ["common/albumName", "id3/TALB", "itsk/©alb"], info: "album") ?? ""
        let albumArtist = await value(["ALBUMARTIST"], metadata: ["itsk/aART", "id3/TPE2"]) ?? ""
        let genre = await value(["GENRE"], metadata: ["id3/TCON", "itsk/©gen"], info: "genre") ?? ""
        let date = await value(["DATE", "YEAR", "ORIGINALDATE"], metadata: ["itsk/©day", "id3/TDRC", "id3/TYER", "common/creationDate"], info: "year")
            ?? info["recorded date"]
        let disc = position(flac?["DISCNUMBER"] ?? flac?["DISC"])
        let track = position(flac?["TRACKNUMBER"] ?? flac?["TRACK"])
        let nativeDisc = await position(in: items, ["itsk/disk", "id3/TPOS"])
        let nativeTrack = await position(in: items, ["itsk/trkn", "id3/TRCK"])
        let fileTrack = position(info["track number"])
        return AudioTrack(
            id: url.path,
            url: url,
            title: title ?? url.deletingPathExtension().lastPathComponent,
            artist: artist,
            album: album,
            albumArtist: albumArtist,
            genre: genre,
            discNumber: disc.number ?? nativeDisc.number ?? 0,
            trackNumber: track.number ?? nativeTrack.number ?? fileTrack.number ?? 0,
            year: date.flatMap(releaseYear),
            duration: duration,
            codec: codec.storedName(fileExtension: url.pathExtension),
            bitDepth: flac?.bitsPerSample ?? bitDepth(of: stream),
            sampleRate: stream.mSampleRate,
            bitrate: bitrate,
            channels: Int(stream.mChannelsPerFrame),
            addedAt: addedAt,
            isTemporary: isTemporary,
            trackTotal: positiveTag(flac?["TRACKTOTAL"] ?? flac?["TOTALTRACKS"]) ?? track.total ?? nativeTrack.total ?? fileTrack.total,
            discTotal: positiveTag(flac?["DISCTOTAL"] ?? flac?["TOTALDISCS"]) ?? disc.total ?? nativeDisc.total,
            artistTags: flac?.repeatedValues(for: "ARTIST"),
            albumArtistTags: flac?.repeatedValues(for: "ALBUMARTIST")
        )
    }

    @concurrent
    static func embeddedLyrics(at url: URL) async throws -> String? {
        guard !url.needsDownload else { return nil }
        if url.pathExtension.lowercased() == "flac" {
            let tags = try FLACMetadata.load(url)
            if let lyrics = tags["LYRICS"] ?? tags["UNSYNCEDLYRICS"] ?? tags["UNSYNCHRONIZEDLYRICS"] {
                return lyrics
            }
        }
        let items = await metadata(at: url)
        return await text(in: items, ["itsk/©lyr", "id3/USLT", "id3/ULT"])
    }

    static let artworkFilenames = ["cover", "folder", "front", "Cover", "Folder", "Front"].flatMap { name in
        ["jpg", "jpeg", "png"].map { "\(name).\($0)" }
    }

    struct Artwork: Sendable {
        let data: Data?
        var sidecars: [LibrarySidecars.Item] = []
    }

    @concurrent
    static func artwork(at url: URL) async -> Artwork? {
        guard !url.needsDownload else { return nil }
        if url.pathExtension.lowercased() == "flac",
           let image = try? FLACMetadata.load(url, includeArtwork: true).artwork {
            return Artwork(data: image)
        }
        let items = await metadata(at: url)
        for item in items where item.commonKey == .commonKeyArtwork ||
            ["itsk/covr", "id3/APIC", "id3/PIC"].contains(item.identifier?.rawValue ?? "") {
            if let image = try? await item.load(.dataValue), !image.isEmpty { return Artwork(data: image) }
        }
        let parent = url.deletingLastPathComponent()
        var checked: [LibrarySidecars.Item] = []
        for name in artworkFilenames {
            let file = parent.appending(path: name, directoryHint: .notDirectory)
            let info = try? file.resourceValues(forKeys: [.nameKey, .fileSizeKey, .contentModificationDateKey, .fileIdentifierKey])
            checked.append(LibrarySidecars.Item(file, values: info))
            guard let size = info?.fileSize, size > 0, size <= 32 * 1024 * 1024, !file.needsDownload else { continue }
            if let image = try? Data(contentsOf: file, options: .mappedIfSafe) {
                return Artwork(data: image, sidecars: checked)
            }
        }
        return Artwork(data: nil, sidecars: checked)
    }

    private static func property<T: BitwiseCopyable>(_ file: AudioFileID, _ key: AudioFilePropertyID, default value: T) -> T? {
        var result = value
        guard var size = UInt32(exactly: MemoryLayout<T>.size), size > 0 else { return nil }
        let status = withUnsafeMutablePointer(to: &result) {
            unsafe AudioFileGetProperty(file, key, &size, $0)
        }
        return status == noErr && size == MemoryLayout<T>.size ? result : nil
    }

    private static func infoDictionary(_ file: AudioFileID) -> [String: String] {
        let value: Unmanaged<CFDictionary>? = nil
        guard let result = unsafe property(file, kAudioFilePropertyInfoDictionary, default: value),
              let dictionary = unsafe result?.takeRetainedValue() else { return [:] }
        let info = dictionary as NSDictionary
        var tags = [String: String]()
        for key in ["title", "artist", "album", "genre", "year", "recorded date", "track number"] {
            if let text = info[key] as? String {
                tags[key] = clean(text)
            } else if let number = info[key] as? NSNumber {
                tags[key] = number.stringValue
            }
        }
        return tags
    }

    private static func metadata(at url: URL) async -> [AVMetadataItem] {
        let asset = AVURLAsset(url: url)
        let all = (try? await asset.load(.metadata)) ?? []
        let common = (try? await asset.load(.commonMetadata)) ?? []
        return all + common
    }

    private static func text(in items: [AVMetadataItem], _ identifiers: [String]) async -> String? {
        for identifier in identifiers {
            for item in items where item.identifier?.rawValue == identifier {
                if let value = try? await item.load(.stringValue), let value = clean(value) { return value }
            }
        }
        return nil
    }

    private struct Position {
        var number: Int?
        var total: Int?
    }

    private static func position(in items: [AVMetadataItem], _ identifiers: [String]) async -> Position {
        for identifier in identifiers {
            for item in items where item.identifier?.rawValue == identifier {
                if identifier.hasPrefix("itsk/"),
                   let bytes = try? await item.load(.dataValue), bytes.count >= 6 {
                    func field(at offset: Int) -> Int? {
                        let index = bytes.startIndex + offset
                        let value = Int(bytes[index]) << 8 | Int(bytes[index + 1])
                        return value > 0 ? value : nil
                    }
                    let result = Position(number: field(at: 2), total: field(at: 4))
                    if result.number != nil || result.total != nil { return result }
                }
                if let value = try? await item.load(.stringValue) {
                    let result = position(value)
                    if result.number != nil || result.total != nil { return result }
                }
                if let value = try? await item.load(.numberValue), value.intValue > 0 {
                    return Position(number: value.intValue)
                }
            }
        }
        return Position()
    }

    private static func clean(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func positive(_ value: UInt32) -> Int? { value > 0 ? Int(value) : nil }

    private static func positiveTag(_ value: String?) -> Int? {
        guard let value, let number = Int(value.trimmingCharacters(in: .whitespaces)),
              number > 0 else { return nil }
        return number
    }

    private static func position(_ value: String?) -> Position {
        let parts = value?.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false) ?? []
        return Position(number: positiveTag(parts.first.map(String.init)),
                        total: parts.count > 1 ? positiveTag(String(parts[1])) : nil)
    }

    private static func releaseYear(_ value: String) -> Int? {
        guard let year = Int(value.prefix(4)), (1...9_999).contains(year) else { return nil }
        return year
    }

    private static func bitDepth(of stream: AudioStreamBasicDescription) -> Int? {
        if stream.mFormatID == kAudioFormatAppleLossless {
            return switch stream.mFormatFlags {
            case kAppleLosslessFormatFlag_16BitSourceData: 16
            case kAppleLosslessFormatFlag_20BitSourceData: 20
            case kAppleLosslessFormatFlag_24BitSourceData: 24
            case kAppleLosslessFormatFlag_32BitSourceData: 32
            default: nil
            }
        }
        return positive(stream.mBitsPerChannel)
    }
}
