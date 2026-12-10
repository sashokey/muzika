import AppKit
import SwiftUI

enum PlayerFullscreenChrome {
    static func padding(menuBar: CGFloat, screenInset: CGFloat, titleBar: CGFloat, alreadyReserved: CGFloat) -> CGFloat {
        max(0, max(menuBar, screenInset) + titleBar - max(0, alreadyReserved))
    }
}

@MainActor
final class PlayerWindowToolbar {
    private struct ToolbarState {
        weak var toolbar: NSToolbar?
        let wasVisible: Bool
        let autosaved: Bool
        let topInset: CGFloat
    }

    private weak var window: NSWindow?
    private var toolbarState: ToolbarState?

    func hide(in window: NSWindow?) -> CGFloat? {
        guard let window else {
            restore()
            return nil
        }
        if self.window !== window {
            restore()
            self.window = window
        }

        let toolbar = window.toolbar
        if toolbarState?.toolbar !== toolbar {
            restoreToolbar()
            if let toolbar {
                toolbarState = ToolbarState(
                    toolbar: toolbar, wasVisible: toolbar.isVisible, autosaved: toolbar.autosavesConfiguration,
                    topInset: window.frame.height - window.contentLayoutRect.maxY
                )
            }
        }
        if let toolbar, toolbar.isVisible {
            toolbar.autosavesConfiguration = false
            toolbar.isVisible = false
        }
        return toolbarState.flatMap { $0.wasVisible ? $0.topInset : nil }
    }

    func restore() {
        restoreToolbar()
        window = nil
    }

    private func restoreToolbar() {
        defer { toolbarState = nil }
        guard let state = toolbarState, let toolbar = state.toolbar else { return }
        if toolbar.isVisible != state.wasVisible {
            toolbar.autosavesConfiguration = false
            toolbar.isVisible = state.wasVisible
        }
        if toolbar.autosavesConfiguration != state.autosaved {
            toolbar.autosavesConfiguration = state.autosaved
        }
    }
}

struct PlayerWindowProbe: NSViewRepresentable {
    var visibility: (Bool) -> Void
    var topPadding: (CGFloat?) -> Void
    var reserveLibraryToolbar: (CGFloat?) -> Void
    var prepared: () -> Bool

    func makeNSView(context: Context) -> PlayerWindowProbeView { PlayerWindowProbeView() }

    func updateNSView(_ view: PlayerWindowProbeView, context: Context) {
        view.visibility = visibility
        view.topPadding = topPadding
        view.reserveLibraryToolbar = reserveLibraryToolbar
        view.prepared = prepared
        view.updateChrome()
    }

    static func dismantleNSView(_ view: PlayerWindowProbeView, coordinator: ()) {
        view.detach()
    }
}

final class PlayerWindowProbeView: NSView {
    private static let titleBarHeight = NSWindow.frameRect(
        forContentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable]
    ).height

    var visibility: ((Bool) -> Void)?
    var topPadding: ((CGFloat?) -> Void)?
    var reserveLibraryToolbar: ((CGFloat?) -> Void)?
    var prepared: (() -> Bool)?
    private var lastTopPadding: CGFloat?
    private var lastLibraryToolbarInset: CGFloat?
    private var layoutObservation: NSKeyValueObservation?
    private var updatingChrome = false
    private var didPrepareWindow = false
    private let toolbar = PlayerWindowToolbar()

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        layoutObservation = nil
        guard let window else {
            toolbar.restore()
            return
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateVisibility),
            name: NSWindow.didChangeOcclusionStateNotification, object: window
        )
        DispatchQueue.main.async { [weak self] in self?.updateVisibility() }

        let changes = [
            NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
            NSWindow.didChangeScreenNotification, NSWindow.didMoveNotification
        ]
        for name in changes {
            NotificationCenter.default.addObserver(self, selector: #selector(windowGeometryChanged(_:)), name: name, object: window)
        }
        layoutObservation = window.observe(\.contentLayoutRect) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.updateChrome() }
        }
        updateChrome()
    }

    override func layout() {
        super.layout()
        updateChrome()
    }

    func detach() {
        let releaseReservation = reserveLibraryToolbar
        visibility = nil
        topPadding = nil
        reserveLibraryToolbar = nil
        prepared = nil
        layoutObservation = nil
        NotificationCenter.default.removeObserver(self)
        toolbar.restore()
        DispatchQueue.main.async { releaseReservation?(nil) }
    }

    @objc private func updateVisibility() {
        visibility?(window?.occlusionState.contains(.visible) == true)
    }

    @objc private func windowGeometryChanged(_ notification: Notification) {
        updateChrome()
    }

    func updateChrome() {
        guard !updatingChrome else { return }
        updatingChrome = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updatingChrome = false
            guard let topPadding = self.topPadding else { return }
            let toolbarInset = self.toolbar.hide(in: self.window)
            if self.lastLibraryToolbarInset != toolbarInset {
                self.lastLibraryToolbarInset = toolbarInset
                self.reserveLibraryToolbar?(toolbarInset)
            }
            let padding = self.fullscreenPadding
            if self.lastTopPadding != padding {
                self.lastTopPadding = padding
                topPadding(padding)
            }
            guard !self.didPrepareWindow, let window = self.window, !self.bounds.isEmpty else { return }
            let viewTop = self.convert(self.bounds, to: nil).maxY
            guard toolbarInset == nil || abs(viewTop - window.contentLayoutRect.maxY) <= 1 else { return }
            self.didPrepareWindow = self.prepared?() == true
        }
    }

    private var fullscreenPadding: CGFloat? {
        guard let window, window.styleMask.contains(.fullScreen), let screen = window.screen else { return nil }
        let content = bounds.isEmpty ? window.contentLayoutRect : convert(bounds, to: nil)
        let top = window.convertToScreen(content).maxY
        return PlayerFullscreenChrome.padding(
            menuBar: max(NSApp.mainMenu?.menuBarHeight ?? 0, NSStatusBar.system.thickness),
            screenInset: screen.safeAreaInsets.top,
            titleBar: Self.titleBarHeight,
            alreadyReserved: screen.frame.maxY - top
        )
    }
}
