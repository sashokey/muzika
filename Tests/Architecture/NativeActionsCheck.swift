import AppKit
import SwiftUI

@MainActor
enum NativeActionsCheck {
    static func run(_ root: URL) throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let frame = CGRect(x: 0, y: 0, width: 900, height: 600)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
        window.ignoresMouseEvents = true
        let host = NSHostingView(rootView: Color.clear.libraryWindowTitlebar(showsTitle: true))
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        guard !window.isVisible, !window.isKeyWindow else { throw Failure.unexpectedWindow }
        try checkRecycling()
        let library = LibraryStore(storageURL: root.appending(path: "card.json"))
        let playback = PlaybackController(library: library, defaults: MemoryDefaults(), mode: .offline)
        let first = ArchitectureCheck.track("first")
        let middle = ArchitectureCheck.track("middle")
        let last = ArchitectureCheck.track("last")
        playback.addToQueue([first, last], next: false)
        let card = NativeGroupCard()
        card.configure(item: .track(middle), library: library, playback: playback, presentation: .grid,
                       circular: false, frame: CGRect(x: 0, y: 0, width: 150, height: 200), displayScale: 1,
                       select: nil, getInfo: nil, playArtwork: {})
        defer { card.releaseContent() }
        guard let click = NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                              windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0),
              let menu = card.menu(for: click), menu.items.count == 4, menu.items[2].isSeparatorItem else {
            throw Failure.menu
        }
        menu.performActionForItem(at: 0)
        guard playback.queue.map(\.track) == [first, middle, last] else { throw Failure.playNext }
        menu.performActionForItem(at: 1)
        guard playback.queue.map(\.track) == [first, middle, last, middle] else { throw Failure.append }
        guard window.titlebarAppearsTransparent else { throw Failure.opaqueTitlebar }
    }

    private static func checkRecycling() throws {
        let container = NSView()
        let pool = GridCardPool()
        func display(_ indices: Range<Int>) {
            pool.display(indices, refresh: false, create: { index in
                let view = NSTextField(labelWithString: String(index))
                container.addSubview(view)
                return view
            }, update: { view, index in
                (view as? NSTextField)?.stringValue = String(index)
            }, release: { view in
                (view as? NSTextField)?.stringValue = ""
            })
        }
        display(0..<3)
        let first = pool.visible[0]
        display(1..<4)
        guard first === pool.visible[3], (first as? NSTextField)?.stringValue == "3",
              container.subviews.count == 3 else { throw Failure.reuse }
        display(1..<3)
        guard first?.isHidden == true, (first as? NSTextField)?.stringValue == "" else { throw Failure.release }
        pool.reset()
        guard container.subviews.isEmpty else { throw Failure.release }
    }

    private enum Failure: Error {
        case unexpectedWindow, opaqueTitlebar, menu, playNext, append, reuse, release
    }
}
