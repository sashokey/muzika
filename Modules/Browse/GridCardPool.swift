import AppKit

@MainActor
final class GridCardPool {
    private(set) var visible: [Int: NSView] = [:]
    private var spare: [NSView] = []

    func reset() {
        for view in visible.values { view.removeFromSuperview() }
        for view in spare { view.removeFromSuperview() }
        visible.removeAll()
        spare.removeAll()
    }

    func display(_ indices: Range<Int>, refresh: Bool, create: (Int) -> NSView,
                 update: (NSView, Int) -> Void, release: (NSView) -> Void) {
        for index in Array(visible.keys) where !indices.contains(index) {
            guard let view = visible.removeValue(forKey: index) else { continue }
            view.isHidden = true
            spare.append(view)
        }
        for index in indices {
            if let view = visible[index] {
                if refresh { update(view, index) }
            } else if let view = spare.popLast() {
                update(view, index)
                view.isHidden = false
                visible[index] = view
            } else {
                visible[index] = create(index)
            }
        }
        for view in spare { release(view) }
        while spare.count > indices.count { spare.removeLast().removeFromSuperview() }
    }
}
