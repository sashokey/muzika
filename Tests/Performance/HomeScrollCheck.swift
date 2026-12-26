import AppKit
import QuartzCore

@MainActor
enum HomeScrollCheck {
    static func run(host: NSView, down: Bool) throws -> PerformanceScenario {
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }

        let views = descendants(host)
        guard let glow = views.first(where: { String(describing: type(of: $0)) == "GlowView" }),
              let layers = glow.layer?.sublayers, !layers.isEmpty else {
            throw Failure("Home Shuffle glow is missing")
        }
        var ancestor = unsafe glow.superview
        while let view = ancestor, !(view is NSScrollView) {
            ancestor = unsafe view.superview
        }
        guard let scroll = ancestor as? NSScrollView else {
            throw Failure("Home Shuffle is outside the scroll view")
        }
        let start = scroll.contentView.bounds.origin
        let distance = min(96, glow.bounds.height / 3)
        let endY = start.y + (down ? distance : -distance)
        guard distance > 50 else { throw Failure("Home Shuffle has no laid-out content") }

        let clip = scroll.contentView
        let target = CGPoint(x: start.x, y: endY)
        try checkGlow(in: clip, glow: glow, layers: layers)
        clip.scroll(to: target)
        scroll.reflectScrolledClipView(clip)
        host.layoutSubtreeIfNeeded()
        guard abs(clip.bounds.minY - endY) < 1,
              abs(clip.bounds.minY - start.y) > 50 else {
            throw Failure("Home did not scroll \(down ? "down" : "back up")")
        }
        try checkGlow(in: clip, glow: glow, layers: layers)
        return down ? .scrollDown : .scrollUp
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String

        init(_ description: String) { self.description = description }
    }

    private static func checkGlow(in clip: NSClipView, glow: NSView, layers: [CALayer]) throws {
        let bounds = glow.convert(glow.bounds, to: clip)
        guard bounds.intersection(clip.bounds).height >= bounds.height * 0.5 else {
            throw Failure("Home Shuffle left the scroll viewport")
        }
        let lobes = ShuffleGlowMotion.lobes
        guard layers.count == lobes.count, layers.allSatisfy({ $0.contents != nil && !$0.bounds.isEmpty }),
              lobes.allSatisfy({ Set($0.frames.map { $0.scale.width / $0.scale.height }).count > 2 }) else {
            throw Failure("Home Shuffle did not lay out its changing glow")
        }
    }
}
