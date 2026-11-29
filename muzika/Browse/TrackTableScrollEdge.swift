import AppKit
import QuartzCore
import SwiftUI

extension View {
    func trackTableScrollEdge(underGlassHeader: Bool = true) -> some View {
        background {
            BrowseNativeScrollEdge(underGlassHeader: underGlassHeader)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    func hideTitlebarScrollEdge(enabled: Bool = true) -> some View {
        background {
            if enabled {
                BrowseNativeScrollEdge(hidesTitlebarBackdrop: true)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct BrowseNativeScrollEdge: NSViewRepresentable {
    var underGlassHeader = false
    var hidesTitlebarBackdrop = false

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.controlSize) private var controlSize

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ view: Anchor, context: Context) {
        view.hidesTitlebarBackdrop = hidesTitlebarBackdrop
        view.masksTableBackdrop = underGlassHeader && !reduceTransparency
        view.useUniformRows = dynamicTypeSize == .large && controlSize == .regular
        view.updateMasks()
    }

    static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        view.dismantle()
    }

    final class Anchor: NSView {
        var masksTableBackdrop = false
        var useUniformRows = false
        var hidesTitlebarBackdrop = false
        private weak var scroll: NSScrollView?
        private var masks: [ObjectIdentifier: RectangularLayerMask] = [:]
        private weak var rowSizingTable: NSTableView?
        private var rowHeightOverride: (original: CGFloat, uniform: CGFloat)?
        private var rowSizingTask: Task<Void, Never>?
        private var isDismantled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                releaseScroll()
            }
            else { Task { @MainActor [weak self] in self?.updateMasks() } }
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            releaseScroll()
            if !isDismantled, superview != nil { needsLayout = true }
        }

        override func layout() {
            super.layout()
            updateMasks()
        }

        func dismantle() {
            isDismantled = true
            releaseScroll()
        }

        func updateMasks() {
            guard !isDismantled, let window, !bounds.isEmpty else {
                releaseScroll()
                return
            }
            if scroll?.window !== window {
                releaseScroll()
                let region = convert(bounds, to: nil)
                var ancestor = superview
                while let view = ancestor, scroll == nil {
                    scroll = findScroll(in: view, region: region)
                    ancestor = view.superview
                }
            }
            guard let scroll else { return }
            if hidesTitlebarBackdrop {
                setRowSizingTable(nil)
                updateMasks(in: scroll, retaining: nil, titlebarBottom: window.contentLayoutRect.maxY)
                return
            }
            guard let table = scroll.documentView as? NSTableView else {
                releaseScroll()
                return
            }
            updateRowSizing(for: table)
            guard masksTableBackdrop, let header = table.headerView, header.window === window else {
                for mask in masks.values { mask.restore() }
                masks.removeAll()
                return
            }
            let frame = scroll.convert(scroll.bounds, to: nil)
            let top = header.convert(header.bounds, to: nil).maxY + BrowseLayout.headerSpacing
            let band = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: top - frame.minY)
            guard !band.isEmpty, band.maxY < frame.maxY else {
                releaseScroll()
                return
            }
            updateMasks(in: scroll, retaining: band)
        }

        private func updateMasks(in scroll: NSScrollView, retaining band: CGRect?, titlebarBottom: CGFloat? = nil) {
            let frame = scroll.convert(scroll.bounds, to: nil)
            var active: Set<ObjectIdentifier> = []
            for view in scroll.subviews {
                let name = String(describing: type(of: view))
                let backdropFrame = view.convert(view.bounds, to: nil)
                guard name == "BackdropView" || name == "NSScrollPocket",
                      abs(backdropFrame.maxY - frame.maxY) < 1,
                      !backdropFrame.isEmpty,
                      let layer = view.layer else { continue }
                if let titlebarBottom, backdropFrame.minY < titlebarBottom - 1 { continue }
                let rect = band.map { view.convert($0, from: nil).intersection(view.bounds) } ?? .zero
                guard band == nil || !rect.isEmpty else { continue }
                let id = ObjectIdentifier(layer)
                active.insert(id)
                let mask = masks[id] ?? RectangularLayerMask(layer: layer)
                mask.update(rect)
                masks[id] = mask
            }
            for id in Array(masks.keys) where !active.contains(id) {
                masks.removeValue(forKey: id)?.restore()
            }
        }

        private func releaseScroll() {
            scroll = nil
            for mask in masks.values { mask.restore() }
            masks.removeAll()
            setRowSizingTable(nil)
        }

        private func updateRowSizing(for table: NSTableView) {
            setRowSizingTable(table)
            if useUniformRows {
                guard rowHeightOverride == nil, table.usesAutomaticRowHeights, table.numberOfRows >= 2 else { return }
            } else if rowHeightOverride == nil {
                return
            }
            guard rowSizingTask == nil else { return }
            rowSizingTask = Task { @MainActor [weak self, weak table] in
                guard !Task.isCancelled, let self else { return }
                self.rowSizingTask = nil
                guard let table, let window = self.window, !self.bounds.isEmpty,
                      self.scroll?.window === window, self.scroll?.documentView === table else { return }
                if self.useUniformRows { self.fixRowHeight(in: table) }
                else { self.restoreRowSizing(in: table) }
            }
        }

        private func fixRowHeight(in table: NSTableView) {
            guard rowHeightOverride == nil, table.usesAutomaticRowHeights else { return }
            var lower = CGFloat.infinity
            var upper = CGFloat.zero
            var count = 0
            table.enumerateAvailableRowViews { row, _ in
                let height = row.frame.height
                guard height > 0 else { return }
                lower = min(lower, height)
                upper = max(upper, height)
                count += 1
            }
            guard count >= 2, upper - lower < 0.5, lower > table.intercellSpacing.height else { return }
            let height = lower - table.intercellSpacing.height
            let originalHeight = table.rowHeight
            if originalHeight != height { table.rowHeight = height }
            rowHeightOverride = (original: originalHeight, uniform: table.rowHeight)
            table.usesAutomaticRowHeights = false
        }

        private func setRowSizingTable(_ table: NSTableView?) {
            if let table, rowSizingTable === table { return }
            let previousTable = rowSizingTable
            rowSizingTable = table
            rowSizingTask?.cancel()
            rowSizingTask = nil
            restoreRowSizing(in: previousTable)
        }

        private func restoreRowSizing(in table: NSTableView?) {
            guard let height = rowHeightOverride else { return }
            rowHeightOverride = nil
            guard let table, !table.usesAutomaticRowHeights else { return }
            if table.rowHeight == height.uniform, height.original != height.uniform {
                table.rowHeight = height.original
            }
            table.usesAutomaticRowHeights = true
        }

        private func findScroll(in view: NSView, region: CGRect) -> NSScrollView? {
            if let scroll = view as? NSScrollView, hidesTitlebarBackdrop || scroll.documentView is NSTableView {
                let frame = scroll.convert(scroll.bounds, to: nil)
                let matchesWidth = abs(frame.minX - region.minX) < 1 && abs(frame.width - region.width) < 1
                let fitsPaddedRegion = hidesTitlebarBackdrop && frame.minX >= region.minX - 1
                    && frame.maxX <= region.maxX + 1
                if matchesWidth || fitsPaddedRegion,
                   frame.minY - 1 <= region.minY, frame.maxY + 1 >= region.maxY {
                    return scroll
                }
            }
            for child in view.subviews.reversed() {
                if let scroll = findScroll(in: child, region: region) { return scroll }
            }
            return nil
        }
    }
}
