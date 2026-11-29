import AppKit
import SwiftUI

struct QueuePanel: View {
    @Bindable var playback: PlaybackController
    let library: LibraryStore
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.pixelLength) private var pixelLength
    @ScaledMetric(relativeTo: .caption) private var headerHeight = 28.0
    @State private var artworkPage = 0

    private static let artworkPageSize = 8
    private static let artworkLookahead = 32

    private var leadingListInset: CGFloat { layoutDirection == .leftToRight ? 8 : 9 }
    private var trailingListInset: CGFloat { layoutDirection == .leftToRight ? 9 : 8 }

    var body: some View {
        let upcoming = visibleQueue
        let prefetch = artworkWindow(in: upcoming)
        let hasCurrent = playback.current != nil
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Up Next")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                PlayerIcon("Lock Queue", symbol: playback.queueLocked ? "lock.fill" : "lock.open", highlighted: playback.queueLocked) {
                    playback.queueLocked.toggle()
                }
            }
            ScrollViewReader { proxy in
                List {
                    if let current = playback.current {
                        Section {
                            QueueTrackLabel(
                                library: library, track: current,
                                currentPlayback: playback
                            )
                                .id(playback.currentEntryID)
                        } header: {
                            sectionHeader("Now Playing")
                        }
                    }
                    Section {
                        ForEach(upcoming) { entry in
                            QueueTrackRow(library: library, track: entry.track) {
                                playback.select(entry)
                            }
                            .listRowInsets(.leading, -leadingListInset)
                            .listRowInsets(.trailing, -trailingListInset)
                            .contextMenu {
                                Button("Play") { playback.select(entry) }
                                Button("Move up") { move(entry, delta: -1) }
                                    .disabled(playback.queueLocked || entry.id == upcoming.first?.id)
                                Button("Move down") { move(entry, delta: 1) }
                                    .disabled(playback.queueLocked || entry.id == upcoming.last?.id)
                                Button("Remove from Queue", role: .destructive) { playback.remove(entry) }
                                    .disabled(playback.queueLocked)
                            }
                        }
                        .onMove { offsets, destination in
                            guard !playback.queueLocked else { return }
                            let positions = QueueOffsets(indices: visibleQueue.indices)
                            let global = IndexSet(offsets.compactMap(positions.index))
                            guard global.count == offsets.count, let target = positions.insertionIndex(destination) else {
                                return
                            }
                            playback.move(from: global, to: target)
                        }
                        .onDelete { offsets in
                            guard !playback.queueLocked else { return }
                            let rows = visibleQueue
                            let positions = QueueOffsets(indices: rows.indices)
                            let entries = offsets.compactMap { positions.index($0).map { rows[$0] } }
                            entries.forEach { playback.remove($0) }
                        }
                        if upcoming.isEmpty {
                            Text("No upcoming tracks").foregroundStyle(.secondary)
                        }
                    } header: {
                        sectionHeader("Queue")
                    }
                }
                .onScrollGeometryChange(for: Int.self) { geometry in
                    let headerSpace = headerHeight * (hasCurrent ? 2 : 1)
                    let rowCount = upcoming.count + (hasCurrent ? 1 : 0)
                    guard rowCount > 0, geometry.contentSize.height > headerSpace else { return 0 }
                    let rowHeight = (geometry.contentSize.height - headerSpace) / CGFloat(rowCount)
                    let queueOffset = geometry.contentOffset.y + geometry.contentInsets.top - headerSpace
                        - (hasCurrent ? rowHeight : 0)
                    let first = min(max(0, upcoming.count - 1), Int(max(0, queueOffset / rowHeight)))
                    return first / Self.artworkPageSize
                } action: { _, page in
                    artworkPage = page
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListHeaderHeight, headerHeight)
                .compositingGroup()
                .mask {
                    HStack(spacing: 0) {
                        VStack(spacing: 0) {
                            Rectangle().frame(height: headerHeight)
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0),
                                    .init(color: .clear, location: 0.45),
                                    .init(color: .black, location: 1)
                                ], startPoint: .top, endPoint: .bottom
                            )
                            .frame(height: 12)
                            Rectangle()
                        }
                        Rectangle().frame(width: NSScroller.scrollerWidth(for: .regular, scrollerStyle: NSScroller.preferredScrollerStyle))
                    }
                }
            }
        }
        .padding(16)
        .background(.black.opacity(0.23), in: .rect(cornerRadius: 16))
        .task(id: prefetch.map(\.id), priority: .utility) {
            await prefetchArtwork(prefetch)
        }
    }

    private func artworkWindow(in upcoming: ArraySlice<QueueEntry>) -> [AudioTrack] {
        guard !upcoming.isEmpty else { return [] }
        let lastPage = (upcoming.count - 1) / Self.artworkPageSize
        let first = upcoming.startIndex + min(artworkPage, lastPage) * Self.artworkPageSize
        let end = min(upcoming.endIndex, first + Self.artworkLookahead)
        let behind = max(upcoming.startIndex, first - Self.artworkPageSize * 2)
        var seen = Set<AudioTrack.ID>()
        return (upcoming[first..<end].map(\.track) + upcoming[behind..<first].map(\.track))
            .filter { seen.insert($0.id).inserted }
    }

    private func prefetchArtwork(_ tracks: [AudioTrack]) async {
        let library = library
        for start in stride(from: 0, to: tracks.count, by: 4) {
            guard !Task.isCancelled else { return }
            await withTaskGroup(of: Void.self) { group in
                for track in tracks[start..<min(start + 4, tracks.count)] {
                    group.addTask {
                        _ = await BrowseArtwork.loadThumbnail(for: track, in: library, pixelSize: BrowseArtwork.smallThumbnailPixels)
                    }
                }
            }
        }
    }

    private var visibleQueue: ArraySlice<QueueEntry> {
        let queue = playback.queue
        guard let index = queue.firstIndex(where: { $0.id == playback.currentEntryID }) else { return queue[...] }
        return queue.suffix(from: index + 1)
    }

    private func sectionHeader(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background {
                Rectangle()
                    .fill(.black)
                    .padding(.vertical, -4)
                    .padding(.leading, -leadingListInset - pixelLength)
                    .padding(.trailing, -trailingListInset - pixelLength)
                    .blendMode(.destinationOut)
            }
    }

    private func move(_ entry: QueueEntry, delta: Int) {
        let rows = visibleQueue
        guard let index = rows.firstIndex(of: entry), rows.indices.contains(index + delta) else { return }
        playback.move(from: IndexSet(integer: index), to: index + (delta > 0 ? 2 : -1))
    }
}

private struct QueueTrackRow: View {
    let library: LibraryStore
    let track: AudioTrack
    let play: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: play) {
                QueueTrackLabel(library: library, track: track)
                    .padding(.horizontal, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .buttonPointer()
            .liquidGlassHover(
                in: RoundedRectangle(cornerRadius: 8),
                outset: CGSize(width: 0, height: 1),
                stableTracking: true
            )
        }
    }
}

private struct QueueTrackLabel: View {
    let library: LibraryStore
    let track: AudioTrack
    var currentPlayback: PlaybackController?

    var body: some View {
        HStack(spacing: 10) {
            BrowseArtwork(library: library, track: track, pixelSize: BrowseArtwork.smallThumbnailPixels, cornerRadius: 4)
                .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(track.title).font(.subheadline.weight(.medium)).lineLimit(1)
                Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let currentPlayback {
                ArtworkSpectrumBadge(playback: currentPlayback, diameter: 18, style: .songs)
            }
            Text(elapsedLabel(track.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 3)
    }
}

nonisolated struct QueueOffsets: Sendable {
    let indices: Range<Int>

    func index(_ offset: Int) -> Int? {
        guard offset >= 0, offset < indices.count else { return nil }
        return indices.lowerBound + offset
    }

    func insertionIndex(_ offset: Int) -> Int? {
        offset == indices.count ? indices.upperBound : index(offset)
    }
}
