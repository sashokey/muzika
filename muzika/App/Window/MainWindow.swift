import AppKit
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

struct MainWindow: View {
    let state: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.controlSize) private var controlSize
    @State private var shortcutMonitor: (@MainActor () -> Void)?
    @State private var showDrop = false
    @State private var libraryToolbarInset: CGFloat?
    @State private var visibleWindow = false

    var body: some View {
        let scanSchedule = state.scanSchedule
        let playerAnimation: Animation? = reduceMotion ? nil : .easeInOut(duration: state.preferences.heroAnimations ? 0.22 : 0.14)
        ZStack {
            GeometryReader { geometry in
                let inset = geometry.safeAreaInsets.top
                LibraryShell(
                    state: state, playbackArtworkIsVisible: visibleWindow && !state.showingPlayer,
                    titlebarInset: state.showingPlayer ? 0 : inset,
                    detailWidth: max(0, geometry.size.width - BrowseLayout.detailLeadingInset),
                    onRouteChange: {
                        if libraryToolbarInset != nil { libraryToolbarInset = nil }
                    }
                ) {
                    PlayerCapsule(state: state)
                } settings: {
                    PreferencesView(state: state)
                }
                .environment(state.preferences)
                .padding(.top, max(0, (libraryToolbarInset ?? inset) - inset))
            }
            .accessibilityHidden(state.showingPlayer)
            .allowsHitTesting(!state.showingPlayer)

            if state.showingPlayer, state.playback.current != nil {
                NowPlayingView(state: state, visibleWindow: visibleWindow, openingAnimation: playerAnimation) { inset in
                    if inset != nil || !state.showingPlayer { libraryToolbarInset = inset }
                }
                    .transition(.asymmetric(insertion: .identity, removal: unsafe .opacity))
                    .zIndex(1)
            }
        }
        .toolbar(removing: .title)
        .animation(playerAnimation, value: state.showingPlayer)
        .dynamicTypeSize(state.preferences.largerInterface ? max(typeSize, .xxLarge) : typeSize)
        .controlSize(state.preferences.largerInterface ? .large : controlSize)
        .frame(minWidth: 690, minHeight: 520)
        .libraryWindowTitlebar(showsTitle: !state.showingPlayer)
        .background {
            WindowVisibilityReader { visibleWindow = $0 }
        }
        .onChange(of: visibleWindow, initial: true) {
            state.playback.setProgressUpdatesEnabled(visibleWindow)
        }
        .overlay(alignment: .topTrailing) {
            if state.importing {
                ProgressView("Opening audio…")
                    .controlSize(.small)
                    .padding(12)
                    .glassEffect(.regular, in: .rect(cornerRadius: 12))
                    .padding(18)
            }
        }
        .overlay {
            if showDrop {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $showDrop, perform: receive)
        .task { state.start() }
        .task(id: scanSchedule) { await state.runScheduledScans(scanSchedule) }
        .onAppear { installKeyboard() }
        .onDisappear {
            state.playback.setProgressUpdatesEnabled(false)
            shortcutMonitor?()
            shortcutMonitor = nil
        }
        .onChange(of: state.playback.current == nil) { _, empty in
            if empty { state.closePlayer() }
        }
        .onChange(of: state.playback.playbackError) { _, message in
            if let message { state.message = message }
        }
        .alert("Audio files", isPresented: Binding(
            get: { state.message != nil },
            set: { if !$0 { state.message = nil } }
        )) {
            Button("OK", role: .cancel) { state.message = nil }
        } message: {
            Text(state.message ?? "")
        }
        .alert("Confirm loud volume", isPresented: Binding(
            get: { state.pendingVolume != nil },
            set: { if !$0 { state.pendingVolume = nil } }
        )) {
            Button("Cancel", role: .cancel) { state.pendingVolume = nil }
            Button("Increase volume") { state.acceptVolume() }
        } message: {
            if let value = state.pendingVolume { Text("Increase the volume to \(value.formatted(.percent))?") }
        }
    }

    private func installKeyboard() {
        guard shortcutMonitor == nil else { return }
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak state] event in
            guard let state, event.window == NSApp.keyWindow, let window = event.window,
                  window.attachedSheet == nil,
                  let shortcut = AppShortcut.local(keyCode: event.keyCode, flags: event.modifierFlags),
                  shortcut.enabled(in: state)
            else { return event }
            if shortcut != .fullscreen, window.firstResponder is NSTextView { return event }
            if shortcut == .playPause {
                if NSApp.isFullKeyboardAccessEnabled || window.firstResponder is NSControl { return event }
                if event.isARepeat { return nil }
            }
            shortcut.perform(in: state)
            return nil
        }.map { token -> @MainActor () -> Void in
            { NSEvent.removeMonitor(token) }
        }
    }

    private func receive(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else { return false }
        let group = DispatchGroup()
        let results = Mutex(Array<URL?>(repeating: nil, count: providers.count))
        for (index, provider) in providers.enumerated() {
            group.enter()
            _ = provider.loadObject(ofClass: NSURL.self) { value, _ in
                defer { group.leave() }
                if let url = value as? NSURL {
                    results.withLock { $0[index] = url as URL }
                }
            }
        }
        group.notify(queue: .main) { [state] in
            state.open(results.withLock { $0.compactMap { $0 } })
        }
        return true
    }
}

private struct WindowVisibilityReader: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> Observer { Observer() }

    func updateNSView(_ view: Observer, context: Context) {
        view.onChange = onChange
    }

    final class Observer: NSView {
        var onChange: ((Bool) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window = unsafe window {
                center.addObserver(self, selector: #selector(reportVisibility),
                                   name: NSWindow.didChangeOcclusionStateNotification, object: window)
            }
            DispatchQueue.main.async { [weak self] in self?.reportVisibility() }
        }

        @objc private func reportVisibility() {
            onChange?((unsafe window)?.occlusionState.contains(.visible) == true)
        }
    }
}
