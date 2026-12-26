import AppKit
import QuartzCore
import SwiftUI

@MainActor
private final class CheckPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override var occlusionState: NSWindow.OcclusionState { simulatesVisibility ? .visible : [] }

    var simulatesVisibility = false {
        didSet { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self) }
    }
}

@main
@MainActor
private struct InstrumentalTransitionCheck {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() async {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        do {
            try await InstrumentalTransitionCheck().run()
            if let folder = ProcessInfo.processInfo.environment["MUZIKA_TEST_RUN"] {
                let run = URL(filePath: folder, directoryHint: .isDirectory)
                try Data(run.lastPathComponent.utf8).write(to: run.appending(path: "Lyrics"), options: .withoutOverwriting)
            }
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }
    }

    private func run() async throws {
        try checkTaggedLyrics()
        try checkSpacePolicy()
        try checkSequentialTiming()
        try checkMixedParallelTiming()
        try await checkLoading()
        for stagger in [false, true] {
            try await checkAnimatedTargets(stagger: stagger, reduceMotion: false)
            try await checkAnimatedTargets(stagger: stagger, reduceMotion: true)
        }
        try await checkAnimatedTargets(stagger: true, reduceMotion: false, upperEdge: true)
        let rect = CGRect(x: 0, y: 0, width: 460, height: 400)
        let window = CheckPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        try await checkReplacedDocument(in: window, frame: rect)
        let view = TimedLyricsScrollView(frame: rect)
        window.contentView = view
        defer { view.stop(); window.contentView = nil }
        let document = LyricsDocument(lines: [
            LyricsLine(id: 0, text: "First vocal line", start: 5, end: 6),
            LyricsLine(id: 1, text: "Second vocal line", start: 6, end: 7),
            LyricsLine(id: 2, text: "Vocal line after the break", start: 10, end: 11),
            LyricsLine(id: 3, text: "Last vocal line", start: 11, end: 12),
        ])
        func apply(_ time: Double, reduceMotion: Bool = false, lyrics: LyricsDocument? = nil, playing: Bool = false,
                   animatesWordHighlighting: Bool = true) {
            view.configure(TimedLyricsConfiguration(document: lyrics ?? document, position: { time },
                                                    pausedPosition: playing ? nil : time, playing: playing, offset: 0, textSize: 1, blur: false,
                                                    reduceMotion: reduceMotion, topOverflow: 0, seek: { _ in },
                                                    highlighting: animatesWordHighlighting ? .progressive : .immediate))
        }

        for (time, index) in [(5.0, 0), (10.0, 2)] {
            apply(time - 0.1)
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(400))
            let tiles = try require(view.documentView?.layer?.sublayers?.first, "Lyrics did not lay out")
            let rows = tiles.sublayers?.filter { $0.bounds.width == 416 }.sorted { $0.frame.minY < $1.frame.minY } ?? []
            try expect(rows.count == document.lines.count, "Expected all four rows in the viewport reserve")
            let line = rows[index]
            let ink = try require(line.sublayers?.first?.sublayers?.first, "Missing text layer")
            let countdown = try require(tiles.sublayers?.first { $0.bounds.height == 28 && $0.bounds.width < 416 }, "Missing countdown")
            let before = screenY(line, in: view)
            let countdownY = screenY(countdown, in: view)
            let anchor = view.contentSize.height * 0.36
            apply(time)

            let scroll = try require(tiles.animation(forKey: "lyrics-scroll") as? CABasicAnimation, "Missing scroll easing")
            let start = screenY(line, in: view) + number(scroll.fromValue as? NSNumber)
            try expect(abs(start - before) < 0.75, "Incoming line jumped by \(start - before) pt")
            try expect(countdown.superlayer === tiles, "Countdown vanished in one frame")
            try expect(abs(screenY(countdown, in: view) - countdownY) < 0.75, "Countdown moved before fading")
            try expect(countdown.opacity == 0 && ink.opacity == 0.65, "The next lyric must start at its unfilled brightness")

            try expect(abs(screenY(line, in: view) + number(scroll.toValue as? NSNumber) - anchor) < 0.75,
                       "Incoming line must target the 36% anchor")
            apply(time, reduceMotion: true)
            try expect(countdown.superlayer == nil, "The countdown remained after the transition was canceled")
        }
        apply(9.9, reduceMotion: true)
        let tiles = try require(view.documentView?.layer?.sublayers?.first, "Missing lyrics layers")
        let countdown = try require(tiles.sublayers?.first { $0.bounds.height == 28 && $0.bounds.width < 416 }, "Missing Reduce Motion countdown")
        apply(10, reduceMotion: true)
        try expect(countdown.superlayer == nil && tiles.animation(forKey: "lyrics-scroll") == nil, "Reduce Motion must follow immediately")

        apply(9.9)
        apply(10)
        apply(9.9)
        try expect(countdown.superlayer === tiles && countdown.opacity == 1, "Seeking into Instrumental did not restore the countdown")

        let leadIn = LyricsDocument(lines: [
            LyricsLine(id: 0, text: "First vocal line", start: 1, end: 2),
            LyricsLine(id: 1, text: "Next vocal line", start: 2, end: 3),
        ])
        func rowOpacities() -> [Float] {
            (tiles.sublayers ?? []).sorted { $0.frame.minY < $1.frame.minY }.compactMap {
                $0.sublayers?.first?.sublayers?.first?.opacity
            }
        }
        apply(0, reduceMotion: true, lyrics: leadIn)
        for _ in 0..<40 where rowOpacities().isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        try expect(rowOpacities() == [0.5, 0.5], "The first lead-in frame must show both inactive rows dimmed")
        apply(1, reduceMotion: true, lyrics: leadIn)
        try expect(rowOpacities() == [1, 0.5], "Only the first row should brighten at its cue")

        for (word, growsLeft) in [("Melody", false), ("מנגינה", true), ("א", true), ("e\u{301}🎶", false)] {
            let lyrics = LyricsDocument(lines: [
                LyricsLine(id: 0, text: word, start: 0, end: 1,
                           words: [LyricsWord(id: 0, start: 0, end: 1, range: 0..<word.count)]),
            ])
            func accentMask() throws -> CAShapeLayer {
                let block = try require(tiles.sublayers?.first?.sublayers?.first, "Missing timed word block")
                return try require(block.sublayers?.last?.mask as? CAShapeLayer, "Missing word accent mask")
            }
            func accentBounds() throws -> CGRect {
                try require(accentMask().path?.boundingBox, "Missing word accent geometry")
            }
            apply(0.2, lyrics: lyrics)
            for _ in 0..<40 {
                if (try? accentBounds()) != nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let start = try accentBounds()
            apply(0.8, lyrics: lyrics)
            let later = try accentBounds()
            let block = try require(tiles.sublayers?.first?.sublayers?.first, "Missing word raster")
            let base = try require(block.sublayers?.first, "Missing base text")
            try checkInkOverlap(base, mask: try require(accentMask().path, "Missing accent path"))
            try expect(start.width > 0 && later.width > start.width, "Accent must grow within the same word")
            try expect(growsLeft ? later.maxX == start.maxX : later.minX == start.minX,
                       "Accent starts from the wrong edge")
            apply(0.3, lyrics: lyrics)
            let rewound = try accentBounds()
            try expect(rewound.width < later.width, "Seeking back must restore the word's earlier progress")
            apply(0.2, reduceMotion: true, lyrics: lyrics)
            let still = try accentBounds()
            apply(0.8, reduceMotion: true, lyrics: lyrics)
            let stillLater = try accentBounds()
            try expect(stillLater == still && still.width >= later.width,
                       "Reduce Motion must keep the active word uniformly accented")

            apply(0.25, lyrics: lyrics, playing: true)
            let mask = try accentMask()
            let target = try accentBounds()
            try expect(target == still, "The sweep target should include the complete word")
            apply(0.65, lyrics: lyrics, playing: true)
            apply(0.66, lyrics: lyrics, playing: true, animatesWordHighlighting: false)
            let liveWholeWord = try accentBounds()
            try expect(liveWholeWord == still && mask.animation(forKey: "lyrics-accent-sweep") == nil,
                       "Turning word animation off during playback must cancel the sweep and fill the word")
            apply(0.67, lyrics: lyrics, playing: true)
            apply(0.5, lyrics: lyrics)
            try expect(mask.animation(forKey: "lyrics-accent-sweep") == nil, "Pausing must cancel the live sweep")

            apply(0.5, lyrics: lyrics, animatesWordHighlighting: false)
            let wholeWord = try accentBounds()
            try expect(wholeWord == still, "Turning word animation off must immediately highlight the full active word")
            apply(0.8, lyrics: lyrics, playing: true, animatesWordHighlighting: false)
            let laterWholeWord = try accentBounds()
            try expect(laterWholeWord == wholeWord && mask.animation(forKey: "lyrics-accent-sweep") == nil,
                       "With word animation off, the highlight must stay full while playing")
            apply(0.8, lyrics: lyrics)
            let resumedSweep = try accentBounds()
            try expect(resumedSweep.width < wholeWord.width, "Restoring word animation must recover the current word fraction")
        }

        let wrappedWord = String(repeating: "W", count: 42)
        let wrapped = LyricsDocument(lines: [
            LyricsLine(id: 0, text: wrappedWord, start: 0, end: 1,
                       words: [LyricsWord(id: 0, start: 0, end: 1, range: 0..<wrappedWord.count)]),
        ])
        func wrappedMask() -> CGPath? {
            let block = tiles.sublayers?.first?.sublayers?.first
            return (block?.sublayers?.last?.mask as? CAShapeLayer)?.path
        }
        apply(0.25, lyrics: wrapped)
        for _ in 0..<40 where wrappedMask() == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let firstPart = try require(wrappedMask(), "Missing wrapped accent")
        apply(0.99, lyrics: wrapped)
        let almostComplete = try require(wrappedMask(), "Missing wrapped continuation")
        let lastRow = almostComplete.boundingBox.maxY - 1
        let spans = stride(from: 3.0, to: almostComplete.boundingBox.maxX, by: 3)
        let lowerRowAccented = spans.contains { almostComplete.contains(CGPoint(x: $0, y: lastRow)) }
        let lowerRowTooEarly = spans.contains { firstPart.contains(CGPoint(x: $0, y: lastRow)) }
        try expect(lowerRowAccented && !lowerRowTooEarly, "A wrapped word must finish its first row before lighting the continuation")

        let phrases = LyricsDocument(lines: (0..<4).map { index in
            LyricsLine(id: index, text: "Vocal phrase", start: Double(index), end: Double(index + 1))
        })
        apply(0.5, reduceMotion: true, lyrics: phrases)
        for _ in 0..<40 where rowOpacities().count != 4 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let gradient = rowOpacities()
        try expect(gradient == [1, 0.5, 0.46, 0.42], "Distant phrases should recede without changing cue selection")
        let rows = (tiles.sublayers ?? []).sorted { $0.frame.minY < $1.frame.minY }
        try expect(rows.count == 4, "Missing lyric rows in emphasis check")
        let activeBlock = try require(rows[0].sublayers?.first, "Missing the active phrase")
        let base = try require(activeBlock.sublayers?.first, "Missing the phrase text")
        let fill = try require(activeBlock.sublayers?.last, "Missing the phrase fill")
        let fillMask = try require(fill.mask as? CAShapeLayer, "Missing the phrase fill mask")
        apply(0.25, lyrics: phrases)
        let initialFill = try require(fillMask.path, "On must start filling the phrase at its cue")
        apply(0.65, lyrics: phrases)
        let laterFill = try require(fillMask.path, "On must fill the phrase as playback advances")
        try expect(!fill.isHidden && initialFill.boundingBox.width > 0 &&
                   laterFill.boundingBox.width > initialFill.boundingBox.width,
                   "On must gradually fill an active line with line-level timing")
        apply(0.65, lyrics: phrases, animatesWordHighlighting: false)
        try expect(base.opacity == 1 && fill.isHidden && fillMask.path == nil,
                   "Off must highlight the whole active line immediately at the same playback position")
        apply(0.88, lyrics: phrases, animatesWordHighlighting: false)
        try expect(base.opacity == 1 && fill.isHidden,
                   "Off must keep the whole active line highlighted while position advances")
        apply(0.88, lyrics: phrases)
        try expect(base.opacity == 0.65 && !fill.isHidden && fillMask.path != nil,
                   "On must restore progress for the current line at the same playback position")
        let ink = try require(rows[1].sublayers?.first, "Missing primary lyric ink")
        try expect(ink.transform.m11 < 1, "An upcoming line without word timings should be slightly smaller")
        apply(0.96, lyrics: phrases, playing: true)
        apply(1.01, lyrics: phrases, playing: true)
        try expect(ink.transform.m11 == 1, "The active line should grow to its full size")
        apply(1.01, reduceMotion: true, lyrics: phrases)
        try expect(ink.animation(forKey: "lyrics-emphasis-scale") == nil, "Reduce Motion must stop the scale animation")
        try expect(rows.allSatisfy { $0.animation(forKey: "lyrics-row-stagger") == nil },
                   "Reduce Motion must stop the scroll stagger")
        try await checkPlaybackClock(view, in: window, lyrics: phrases)
        try checkCenteredInsets()
        try await checkTimedAnchors()
        try await checkUntimedScroll()
    }

    private func checkAnimatedTargets(stagger: Bool, reduceMotion: Bool, upperEdge: Bool = false) async throws {
        let frame = CGRect(x: 0, y: 0, width: 460, height: 640)
        let window = CheckPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        @MainActor final class Presentation {
            var layers: [ObjectIdentifier: CALayer] = [:]
        }
        let presented = Presentation()
        let view = TimedLyricsScrollView(frame: frame, presentation: { presented.layers[ObjectIdentifier($0)] })
        window.contentView = view
        defer { view.stop(); window.contentView = nil }
        let canvas = try require(view.documentView, "Missing lyrics canvas")
        let starts: [Double] = stagger ? [0, 1, 2, 3, 4, 5, 6, 7] : [0, 5, 6, 7]
        let document = LyricsDocument(lines: starts.enumerated().map { index, start in
            LyricsLine(id: index, text: "Row \(index)", start: start, end: start + 1)
        })
        var seeks: [Double] = []
        func apply(_ time: Double, reduced: Bool = false) {
            view.configure(TimedLyricsConfiguration(
                document: document, position: { time }, pausedPosition: nil, playing: true, offset: 0,
                textSize: 1.4, blur: false, reduceMotion: reduced, topOverflow: 0, seek: { seeks.append($0) }
            ))
            view.layoutSubtreeIfNeeded()
        }
        apply(starts[1] - 0.02)
        let tiles = try require(canvas.layer?.sublayers?.first, "Missing lyrics layers")
        func rows() -> [CALayer] {
            (tiles.sublayers ?? []).filter { $0.bounds.width == 416 }.sorted { $0.frame.minY < $1.frame.minY }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while rows().count < starts.count && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try expect(rows().count == starts.count, "Missing rows before the transition")
        CATransaction.begin()
        defer { CATransaction.commit() }
        apply(starts[1] + 0.02)
        let index = stagger ? 5 : 0
        let row = rows()[index]
        let animation = stagger ? "lyrics-row-stagger" : "lyrics-gap-position"
        try expect(row.animation(forKey: animation) != nil && tiles.animation(forKey: "lyrics-scroll") != nil,
                   "Missing row or container motion for \(animation)")
        let items = try require(canvas.accessibilityChildren() as? [NSAccessibilityElement], "Missing accessibility rows")
        let button = try require(items.first { $0.accessibilityLabel() == "Row \(index)" }, "Missing animated button")
        func buttonFrame() -> CGRect {
            canvas.convert(window.convertFromScreen(button.accessibilityFrame()), from: nil)
        }
        let common: CGFloat = -31
        let shifts: [CGFloat] = stagger ? [0, 0, 5, 10, 15, 20, 20, 20] : [-18, 0, 0, 0]
        let shift = shifts[index]
        let container = CALayer()
        container.transform = CATransform3DMakeTranslation(0, common, 0)
        presented.layers[ObjectIdentifier(tiles)] = container
        try expect(abs(buttonFrame().minY - row.frame.minY - common) < 0.01, "Missing model frame fallback")
        for (model, offset) in zip(rows(), shifts) {
            let moving = CALayer()
            moving.frame = model.frame.offsetBy(dx: 0, dy: offset)
            presented.layers[ObjectIdentifier(model)] = moving
        }
        if reduceMotion { apply(starts[1] + 0.02, reduced: true) }
        let expected = row.frame.offsetBy(dx: 0, dy: reduceMotion ? 0 : common + shift)
        let hitY = stagger && !upperEdge ? expected.maxY - 1 : expected.minY + 1
        let point = canvas.convert(CGPoint(x: expected.midX, y: hitY), to: nil)
        let accessible = buttonFrame()
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: point))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: point))
        try expect(seeks == [starts[index]], "\(animation) missed the displayed row")
        try expect(abs(accessible.minY - expected.minY) < 0.01 && abs(accessible.minX - expected.minX) < 0.01 &&
                   accessible.size == expected.size,
                   "\(animation) placed the button at \(accessible) instead of \(expected), reduced = \(reduceMotion)")
    }

    private func mouse(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
        try require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                       windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1,
                                       pressure: type == .leftMouseDown ? 1 : 0), "Missing lyric mouse event")
    }

    private func checkReplacedDocument(in window: CheckPanel, frame: CGRect) async throws {
        let view = TimedLyricsScrollView(frame: frame)
        defer { view.stop(); window.contentView = nil }
        let canvas = try require(view.documentView, "Missing lyrics canvas")
        var seeks: [Double] = []
        func show(_ text: String, start: Double, time: Double) {
            let document = LyricsDocument(lines: [LyricsLine(id: 0, text: text, start: start, end: start + 1)])
            view.configure(TimedLyricsConfiguration(
                document: document, position: { time }, pausedPosition: time, playing: false, offset: 0,
                textSize: 1, blur: false, reduceMotion: true, topOverflow: 0, seek: { seeks.append($0) }
            ))
            view.layoutSubtreeIfNeeded()
        }
        func firstItem() throws -> NSAccessibilityElement {
            let items = canvas.accessibilityChildren() as? [NSAccessibilityElement]
            return try require(items?.first, "Missing accessible lyric")
        }
        func laidOutItem() async throws -> NSAccessibilityElement {
            let deadline = ContinuousClock.now + .seconds(2)
            while .now < deadline {
                let item = try firstItem()
                if !item.accessibilityFrame().isEmpty { return item }
                try await Task.sleep(for: .milliseconds(5))
            }
            throw Failure(description: "Missing accessible lyric frame")
        }

        show("A", start: 1, time: 1)
        let old = try firstItem()
        show("B", start: 8, time: 8)
        try expect(!old.accessibilityPerformPress() && seeks.isEmpty, "A stale button sought into the replacement lyrics")
        window.contentView = view
        let current = try await laidOutItem()
        try expect(current.isAccessibilitySelected() && !old.isAccessibilitySelected() && old.accessibilityFrame() == .zero,
                   "A stale lyric borrowed the replacement's selection or frame")
        show("B", start: 8, time: 8.5)
        try expect(current.accessibilityPerformPress() && seeks == [8], "Updating time invalidated the current button")
        show("B", start: 8, time: 0)
        let countdown = try await laidOutItem()
        try expect(countdown.accessibilityValue() != nil, "Missing accessible countdown")
        show("C", start: 9, time: 0)
        let nextCountdown = try await laidOutItem()
        try expect(nextCountdown.accessibilityValue() != nil && countdown.accessibilityValue() == nil &&
                   countdown.accessibilityFrame() == .zero, "An old countdown described a different gap")

        for replacements in [0, 1, 2] {
            show("A", start: 1, time: 1)
            let row = try await laidOutItem()
            let bounds = window.convertFromScreen(row.accessibilityFrame())
            let point = NSPoint(x: bounds.midX, y: bounds.midY)
            seeks.removeAll()
            try expect(!old.accessibilityPerformPress() && seeks.isEmpty, "Returning to the first document revived a button")
            canvas.mouseDown(with: try mouse(.leftMouseDown, at: point))
            if replacements > 0 { show("B", start: 2, time: 2) }
            if replacements != 1 { show("A", start: 1, time: 1) }
            let target = try await laidOutItem()
            try expect(window.convertFromScreen(target.accessibilityFrame()).contains(point), "The target row moved")
            canvas.mouseUp(with: try mouse(.leftMouseUp, at: point))
            try expect(seeks == (replacements == 0 ? [1] : []), "Unexpected seek after \(replacements) replacements")
        }
    }

    private func checkPlaybackClock(_ view: TimedLyricsScrollView, in window: CheckPanel, lyrics: LyricsDocument) async throws {
        var reads = 0
        view.configure(TimedLyricsConfiguration(
            document: lyrics, position: { reads += 1; return 0.5 }, pausedPosition: nil, playing: true,
            offset: 0, textSize: 1, blur: false, reduceMotion: false, topOverflow: 0, seek: { _ in }
        ))
        func check(_ running: Bool, _ message: String) async throws {
            let before = reads
            try await Task.sleep(for: .milliseconds(160))
            try expect(running ? reads - before >= 2 : reads == before, message)
        }
        try await check(false, "An occluded window polled playback")
        window.simulatesVisibility = true
        try await check(true, "Revealing the window did not restart playback updates")
        window.simulatesVisibility = false
        try await check(false, "Hiding the window did not stop playback updates")
        window.simulatesVisibility = true
        view.isHidden = true
        try await check(false, "A hidden lyrics view polled playback")
        view.isHidden = false
        try await check(true, "Revealing the lyrics view did not restart playback updates")
        view.stop()
        try await check(false, "Dismantled lyrics still polled playback")

        func panel(visible: Bool, phase: ScenePhase) -> some View {
            LyricsPanel(document: lyrics, position: { reads += 1; return 0.5 }, playing: true, offset: 0,
                        textSize: 1, blur: false, highlighting: .progressive, automaticallyScrollsUntimedLyrics: false,
                        seek: { _ in }, isWindowVisible: visible)
                .environment(\.scenePhase, phase)
        }
        let host = NSHostingView(rootView: panel(visible: true, phase: .active))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await check(true, "Active timed lyrics never read playback")
        for (visible, phase) in [(false, ScenePhase.active), (true, .background)] {
            host.rootView = panel(visible: visible, phase: phase)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            try await check(false, "Timed lyrics ignored window or scene visibility")
        }
        host.rootView = panel(visible: true, phase: .active)
        host.layoutSubtreeIfNeeded()
        try await check(true, "Reactivating timed lyrics did not restart playback updates")
    }

    private func checkTaggedLyrics() throws {
        let source = """
        [Ti:Track]
        [OFFSET:+250]
        [00:01,25]<00:01.25>V2: One <00:02:250>🎶<00:03.250>
        [x-translation:1250:SGVsbG8=]
        [x-romaji:1250:SGk=]
        [00:04][00:06]Again
        """
        let lines = try require(LyricsParser.parse(source)?.lines, "Failed enhanced LRC")
        try expect(lines.map(\.text) == ["One 🎶", "Again", "Again"], "Metadata or voice entered lyrics")
        try expect(lines.map(\.start) == [1, 3.75, 5.75], "Offset or repeat changed cue times")
        let first = try require(lines.first, "Lost first line")
        try expect(first.words.map(\.start) == [1, 2] && first.end == 3 && first.words.last?.range == 4..<5,
                   "Word stamps shifted a Unicode word")
        try expect(first.translation == "Hello" && first.pronunciation == "Hi", "Missing saved text")
    }

    private func checkInkOverlap(_ layer: CALayer, mask: CGPath) throws {
        let scale = layer.contentsScale
        let width = Int(ceil(layer.bounds.width * scale))
        let height = Int(ceil(layer.bounds.height * scale))
        guard width > 0, height > 0, width <= Int.max / 4 / height,
              let context = unsafe CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = unsafe context.data else { throw Failure(description: "No text bitmap") }
        context.scaleBy(x: scale, y: scale)
        context.addPath(mask)
        context.clip()
        layer.render(in: context)
        defer { withExtendedLifetime(context) {} }
        let bytes = unsafe Span(_unsafeStart: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4)
        try expect(stride(from: 3, to: bytes.count, by: 4).contains { bytes[$0] > 16 }, "Highlight misses the rendered word")
    }

    private func checkSpacePolicy() throws {
        let xml = """
        <tt xmlns="http://www.w3.org/ns/ttml" xml:space="preserve"><body><div>
        <p>  One  two&#10;Three&#9; </p>
        <p><span xml:space="default">One     two</span>  three</p>
        <p xml:space="default">  Four    five  </p>
        <p xml:space="default"><span xml:space="preserve" begin="1s" dur="2s">  🎶  </span>six</p>
        </div></body></tt>
        """
        let lines = try require(LyricsParser.parse(xml)?.lines, "Missing TTML whitespace sample")
        try expect(lines.map(\.text) == ["  One  two\nThree  ", "One two  three", "Four five", "  🎶  six"],
                   "TTML ignored xml:space inheritance or normalization")
        try expect(lines.last?.words.first?.range == 2..<3, "Preserved spaces shifted a timed Unicode word")
        let timed = """
        <tt xmlns:itunes="http://music.apple.com/lyric-ttml-internal"><body><div>
        <p xml:space="preserve"><span begin="1s" dur="1s">🎶  </span></p>
        <p begin="6s" dur="1s">Next</p>
        </div></body></tt>
        """
        let result = try require(LyricsParser.parse(timed), "Missing spaced timing fixture")
        let nested = #"<tt xml:space="preserve"><body><div><p>A&#10;<span xml:space="default">  🎶  </span>&#10;B</p></div></body></tt>"#
        let actual = try LyricsParser.parse(nested)?.lines.first?.text
        try expect(result.lines.first?.end == 2 && result.activeLine(at: 3) == nil &&
                   result.gap(at: 3)?.start == 2 && actual == "A\n🎶\nB",
                   "Incorrect timing or mixed whitespace: end=\(String(describing: result.lines.first?.end)), text=\(String(reflecting: actual))")
    }

    private func checkSequentialTiming() throws {
        let cases: [(String, Double)] = [
            (#"<p><span dur="2s">One</span></p>"#, 2),
            (#"<p dur="3s"><span dur="2s">One</span></p>"#, 3),
            (#"<p timeContainer="seq"><span>Intro</span><span dur="1s">One</span></p>"#, 1),
            (#"<div><p dur="2s">One</p><p begin="1s" dur="3s">Two</p></div>"#, 4),
            (#"<div timeContainer="seq"><p dur="1s">One</p><p><span dur="2s">Two</span></p></div>"#, 3),
        ]
        for (first, end) in cases {
            let source = #"<tt><body dur="10s"><div timeContainer="seq">\#(first)<p dur="1s">Next</p></div></body></tt>"#
            let document = try require(LyricsParser.parse(source), "Missing sequential lines")
            try expect(document.lines.last?.start == end && document.activeLine(at: end + 0.5)?.text == "Next",
                       "Expected the next line at \(end)s after \(first), got \(String(describing: document.lines.last?.start))")
        }

        let spans = """
        <tt><body><div timeContainer="seq">
          <p timeContainer="seq"><span><span dur="2s">One</span></span> <span dur="1s">Two</span></p>
          <p begin="1s" dur="1s">Three</p>
        </div></body></tt>
        """
        let document = try require(LyricsParser.parse(spans), "Missing sequential words")
        try expect(document.lines.first?.words.map(\.start) == [0, 2] && document.lines.first?.end == 3,
                   "A nested span did not advance the next word")
        try expect(document.lines.last?.start == 4 && document.lines.last?.end == 5,
                   "The next paragraph did not start relative to the preceding words")

        let mixed = #"<tt><body dur="10s"><p><span dur="2s">One</span> Two</p></body></tt>"#
        let parallel = try require(LyricsParser.parse(mixed), "Missing mixed lyrics")
        try expect(parallel.lines.first?.end == 10, "A timed word shortened an untimed parallel phrase")

        let absolute = """
        <tt xmlns:itunes="http://music.apple.com/lyric-ttml-internal"><body><div timeContainer="seq">
          <p begin="2s" dur="2s"><span begin="3s" dur="1s">One</span></p><p begin="5s" dur="1s">Two</p>
        </div></body></tt>
        """
        let apple = try require(LyricsParser.parse(absolute), "Missing absolute lyrics")
        try expect(apple.lines.first?.words.first?.start == 3 && apple.lines.last?.start == 5,
                   "Apple lyrics must keep absolute timestamps")
    }

    private func checkMixedParallelTiming() throws {
        func parse(_ p: String) throws -> LyricsDocument {
            let xml = #"<tt><body><div dur="10s">\#(p)</div><div begin="12s" dur="2s"><p>Next</p></div></body></tt>"#
            return try require(LyricsParser.parse(xml), "Could not parse \(p)")
        }

        let word = #"<span dur="2s">word</span>"#
        let cases = [
            ("prefix", "First \(word)"),
            ("middle", #"<span dur="1s">One</span> and <span begin="1s" dur="1s">two</span>"#),
            ("nested", "<span>First</span> \(word)"),
            ("suffix", "\(word) last")
        ]
        for (name, body) in cases {
            let doc = try parse("<p>\(body)</p>")
            let line = try require(doc.lines.first, name)
            try expect(line.start == 0 && line.end == 10, "Premature end for \(name)")
            try expect(line.words.last?.end == 2, "Word retimed in \(name)")
            try expect(doc.activeLine(at: 3)?.id == line.id && doc.gap(at: 3) == nil, "False gap in \(name)")
            try expect(doc.activeLine(at: 10) == nil && doc.activeLine(at: 12)?.text == "Next", "Boundary in \(name)")
        }

        for intro in ["Intro", "<span>Intro</span>"] {
            let sequence = #"<span timeContainer="seq">\#(intro) \#(word)</span>"#
            let translation = #"<span role="x-translation">T</span>"#
            let nested = try parse("<p>\(sequence)\(translation)</p>")
            try expect(nested.lines.first?.end == 2 && nested.gap(at: 3)?.start == 2,
                       "Nested sequence lost its gap for \(intro)")
            let parallel = try parse("<p>First \(sequence)\(translation)</p>")
            try expect(parallel.lines.first?.end == 10, "Nested sequence covered a sibling for \(intro)")
        }

        let openXML = #"<tt><body><div><p begin="0s">First \#(word)</p></div></body></tt>"#
        let open = try require(LyricsParser.parse(openXML)?.lines.first, "Open interval")
        try expect(open.end == nil, "Invented a finite end")
        let explicit = try parse(#"<p end="6s">First \#(word)</p>"#)
        let clipped = try parse(#"<p dur="14s">First \#(word)</p>"#)
        try expect(explicit.lines.first?.end == 6 && clipped.lines.first?.end == 10, "Explicit bounds")

        let spaced = try parse(#"<p xml:space="preserve">  <span dur="2s">🎶</span><br/>  </p>"#)
        try expect(spaced.lines.first?.words.first?.range == 2..<3, "Unicode range")
        try expect(spaced.lines.first?.end == 2 && spaced.gap(at: 3)?.start == 2, "Lost real gap")
        let covered = try parse(#"<p><span dur="4s">First \#(word)</span><span role="x-translation" dur="5s">T</span></p>"#)
        try expect(covered.lines.first?.end == 4, "Timed ancestor failed to cover its text")

        let parts = try parse(#"<p>\#(word)<span role="x-translation">T</span><span role="x-roman">R</span><span role="x-bg">Echo \#(word)</span></p>"#)
        let lead = try require(parts.lines.first, "Lead")
        try expect(lead.end == 2 && lead.translation == "T" && lead.pronunciation == "R", "Role leakage")
        let backing = try require(parts.activeLine(at: 3), "Missing backing vocal")
        try expect(backing.isBackground && backing.end == 10, "Backing vocal")
    }

    private func checkLoading() async throws {
        let files = FileManager.default
        let directory = URL(filePath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let silentFLAC = try require(Data(base64Encoded:
            "ZkxhQ4AAACIEAAQAAAAOAAAQCsRC8AAABAAAAAAAAAAAAAAAAAAAAAAA//ipGAAHAAAAAAAAdkY="
        ), "Invalid silent FLAC fixture")
        let track = directory.appending(path: "Track.flac")
        try silentFLAC.write(to: track)

        let missing = try await LyricsLoader.load(audioURL: track)
        try expect(missing == nil, "An untagged track with no sidecars must report missing lyrics")

        let cancelled = Task { @MainActor in try await LyricsLoader.load(audioURL: track) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            throw Failure(description: "A cancelled lookup completed")
        } catch is CancellationError {}

        let sidecar = directory.appending(path: "Track.lrc")
        let xml = """
        <?xml version="1.0" encoding = 'UTF-16' standalone="yes"?>
        <tt xmlns="http://www.w3.org/ns/ttml" xml:lang="fr"><body><div>
          <p begin="1s" dur="1s">Été</p>
        </div></body></tt>
        """
        try xml.write(to: sidecar, atomically: true, encoding: .utf16)
        let timed = try? await LyricsLoader.load(audioURL: track)
        try expect(timed?.activeLine(at: 1.5)?.text == "Été", "UTF-16 TTML lost its text or timing")
        let unsafe = #"<?xml version="1.0" encoding="UTF-16"?><!DOCTYPE tt><tt><body><p>Text</p></body></tt>"#
        let rejected = try LyricsParser.parse(unsafe)
        try expect(rejected == nil, "An XML declaration bypassed the TTML doctype restriction")
        try Data("<tt><body><p>Unclosed".utf8).write(to: sidecar)
        try await expectReadFailure(track, "Malformed TTML must report a read failure")
        let saved = directory.appending(path: "Track.MLRC")
        try Data([0, 1, 0, 2]).write(to: saved)
        try await expectReadFailure(track, "Binary sidecar contents were displayed as lyrics")
        try Data("[00:01.00]Saved".utf8).write(to: saved)
        let fallback = try await LyricsLoader.load(audioURL: track)
        try expect(fallback?.activeLine(at: 1.5)?.text == "Saved", "A malformed sidecar blocked saved lyrics")

        let other = directory.appending(path: "Other.flac")
        try silentFLAC.write(to: other)
        try files.createDirectory(at: directory.appending(path: "Other.mlrc"), withIntermediateDirectories: false)
        try await expectReadFailure(other, "An unreadable sidecar was reported as missing")
        try Data("Local".utf8).write(to: directory.appending(path: "Other.lrc"))
        let local = try await LyricsLoader.load(audioURL: other)
        try expect(local?.lines.first?.text == "Local", "An unreadable supplement hid valid base lyrics")
        try await expectReadFailure(directory.appending(path: "Missing.flac"), "An unavailable track was reported as untagged")
    }

    private func expectReadFailure(_ url: URL, _ message: String) async throws {
        do {
            _ = try await LyricsLoader.load(audioURL: url)
        } catch is CancellationError {
            throw Failure(description: "A read failure was reported as cancellation")
        } catch {
            return
        }
        throw Failure(description: message)
    }

    private func checkUntimedScroll() async throws {
        let document = LyricsDocument(lines: (0..<50).map {
            LyricsLine(id: $0, text: "Untimed lyric \($0)", start: nil, end: nil)
        })
        let topOverflow: CGFloat = 36
        func panel(position: Double, autoScroll: Bool, placement: UntimedLyricsPlacement = .init()) -> some View {
            LyricsPanel(document: document, position: { position }, playing: false, offset: 0, textSize: 1,
                        blur: false, highlighting: .progressive, automaticallyScrollsUntimedLyrics: autoScroll,
                        seek: { _ in }, topOverflow: topOverflow, duration: 1, bottomClearance: 52,
                        untimedPlacement: placement)
                .environment(\.scenePhase, .active)
                .environment(\.colorScheme, .dark)
                .background(.black)
        }
        let window = CheckPanel(contentRect: CGRect(x: 0, y: 0, width: 460, height: 400),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        let host = NSHostingView(rootView: panel(position: 0, autoScroll: true))
        window.contentView = host
        window.setContentSize(NSSize(width: 460, height: 400))
        defer { window.contentView = nil }

        func findScroll(in view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap { findScroll(in: $0) }.first
        }
        func scrollOrigin(_ fraction: CGFloat, in clip: NSClipView) -> CGFloat {
            let extent = clip.documentRect.height - clip.bounds.height
            return clip.documentRect.minY + (clip.isFlipped ? fraction : 1 - fraction) * extent
        }
        func waitForScroll(to fraction: CGFloat) async throws -> NSScrollView {
            for _ in 0..<40 {
                host.layoutSubtreeIfNeeded()
                if let scroll = findScroll(in: host) {
                    let clip = scroll.contentView
                    if clip.documentRect.height > clip.bounds.height,
                       abs(clip.bounds.minY - scrollOrigin(fraction, in: clip)) < 1 { return scroll }
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw Failure(description: "Untimed lyrics did not scroll to \(fraction)")
        }

        _ = try await waitForScroll(to: 0)
        host.rootView = panel(position: 0.25, autoScroll: true)
        _ = try await waitForScroll(to: 0.25)
        host.rootView = panel(position: 0.25, autoScroll: false)
        let scroll = try await waitForScroll(to: 0.25)
        let clip = scroll.contentView
        let manualOrigin = scrollOrigin(0.4, in: clip)
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: manualOrigin))
        scroll.reflectScrolledClipView(clip)
        host.rootView = panel(position: 0.75, autoScroll: false)
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        try expect(abs(clip.bounds.minY - manualOrigin) < 1,
                   "Disabling untimed auto-scroll must preserve the manually scrolled position after a seek")
        host.rootView = panel(position: 0.75, autoScroll: true)
        _ = try await waitForScroll(to: 0.75)

        let placements: [(UntimedLyricsPlacement, CGFloat, CGFloat)] = [
            (.init(), 120.96, 156.96),
            (.init(firstLine: .top), 0, 156.96),
            (.init(lastLine: .bottom), 120.96, 52),
            (.init(firstLine: .top, lastLine: .bottom), 0, 52)
        ]
        for (placement, top, bottom) in placements {
            for (position, edge, inset) in [(0.0, VerticalEdge.top, top), (1.0, .bottom, bottom)] {
                host.rootView = panel(position: position, autoScroll: true, placement: placement)
                let automatic = try await waitForScroll(to: position)
                let origin = automatic.contentView.bounds.minY
                try checkInkInset(edge, expected: inset, in: automatic, host: host)
                host.rootView = panel(position: position, autoScroll: false, placement: placement)
                let manual = try await waitForScroll(to: position)
                try expect(abs(manual.contentView.bounds.minY - origin) < 1,
                           "Disabling auto-scroll moved the \(edge) edge for \(placement)")
                try checkInkInset(edge, expected: inset, in: manual, host: host)
            }
        }

        host.rootView = panel(position: 1, autoScroll: true)
        window.setContentSize(NSSize(width: 460, height: 564))
        let resized = try await waitForScroll(to: 1)
        try checkInkInset(.bottom, expected: 216, in: resized, host: host)
    }

    private func checkTimedAnchors() async throws {
        let cases: [(overflow: CGFloat, start: Double, scale: Double, last: String)] = [
            (0, 0, 1, "Last"), (0, 5, 0.8, "Last"), (52, 0, 1, "Last"),
            (52, 5, 0.8, "Last"), (52, 5, 1.4, "Last\nline")
        ]
        for sample in cases {
            let view = TimedLyricsScrollView(frame: CGRect(x: 0, y: 0, width: 460, height: 400))
            defer { view.stop() }
            let document = LyricsDocument(lines: (0..<3).map { index in
                let start = sample.start + Double(index)
                return LyricsLine(id: index, text: index == 2 ? sample.last : "Row", start: start, end: start + 1)
            })
            func apply(_ time: Double) {
                view.configure(TimedLyricsConfiguration(
                    document: document, position: { time }, pausedPosition: time, playing: false, offset: 0,
                    textSize: sample.scale, blur: false, reduceMotion: true, topOverflow: sample.overflow, seek: { _ in }
                ))
                view.layoutSubtreeIfNeeded()
            }
            func layers() -> [CALayer] {
                (view.documentView?.layer?.sublayers?.first?.sublayers ?? []).sorted { $0.frame.minY < $1.frame.minY }
            }
            func check(_ layer: CALayer?, _ name: String) throws {
                let y = screenY(try require(layer, "Missing \(name)"), in: view)
                let anchor = (view.contentSize.height + sample.overflow) * 0.36 - sample.overflow
                try expect(abs(y - anchor) < 0.75, "\(name) at \(y) cannot reach \(anchor) for \(sample)")
            }

            apply(0)
            let deadline = ContinuousClock.now + .seconds(2)
            let count = sample.start > 0 ? 4 : 3
            while layers().count < count && .now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try expect(layers().count == count, "Missing initial lyrics or countdown")
            if sample.start > 0 { try check(layers().first, "Initial countdown") }
            apply(sample.start)
            try check(layers().first, "First line")
            apply(sample.start + 2)
            try check(layers().last, "Last line")
            for height: CGFloat in [520, 280] {
                view.setFrameSize(NSSize(width: 460, height: height))
                apply(sample.start + 2)
                try expect(view.contentSize.height == height, "Lyrics viewport did not resize")
                try check(layers().last, "Last line after resizing")
            }
        }

        let ranges: [(overflow: CGFloat, lastHeight: CGFloat, extra: CGFloat)] = [(0, 26, 26), (52, 26, 0), (52, 84, 32)]
        for sample in ranges {
            let geometry = LyricsScrollGeometry(heights: [26, 26, sample.lastHeight], spacing: 15, viewportHeight: 400,
                                                topOverflow: sample.overflow, hasLeadingGap: false)
            let maximum = geometry.contentHeight(gapBefore: nil) - 400
            let extra = maximum - geometry.offset(forRow: 2, gapBefore: nil)
            try expect(abs(extra - sample.extra) < 0.01, "Unexpected manual scroll range after the last line for \(sample)")
        }
    }

    private func checkCenteredInsets() throws {
        let placement = UntimedLyricsPlacement()
        let sizes: [(CGFloat, CGFloat, CGFloat)] = [(400, 120.96, 156.96), (564, 180, 216)]
        for (height, top, bottom) in sizes {
            let insets = placement.insets(viewportHeight: height, topOverflow: 36, bottomClearance: 52)
            try expect(abs(insets.top - top) < 0.01 && abs(insets.bottom - bottom) < 0.01,
                       "Center must use 36% of the full height including the title bar at \(height) pt")
        }
        let small = placement.insets(viewportHeight: 100, topOverflow: 0, bottomClearance: 52)
        try expect(small.bottom == 52, "The centered last line must clear the playback controls")
    }

    private func checkInkInset(_ edge: VerticalEdge, expected: CGFloat, in scroll: NSScrollView, host: NSView) throws {
        let bounds = scroll.convert(scroll.bounds, to: host)
        let bitmap = try require(host.bitmapImageRepForCachingDisplay(in: bounds), "Could not rasterize untimed lyrics")
        host.cacheDisplay(in: bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsHigh) / bounds.height
        let distance = (0..<bitmap.pixelsHigh).first { offset in
            let y = edge == .top ? offset : bitmap.pixelsHigh - 1 - offset
            return stride(from: 0, to: bitmap.pixelsWide, by: 4).contains { x in
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return min(color.redComponent, color.greenComponent, color.blueComponent) >= 0.65
            }
        }
        let inset = CGFloat(try require(distance, "Untimed lyric ink was missing")) / scale
        try expect(abs(inset - expected) <= 18, "Untimed lyrics inset at \(edge) was \(inset) pt, expected \(expected) pt")
    }

    private func screenY(_ layer: CALayer, in view: TimedLyricsScrollView) -> CGFloat {
        layer.frame.minY - view.contentView.bounds.minY
    }

    private func number(_ value: NSNumber?) -> CGFloat {
        CGFloat(value?.doubleValue ?? .nan)
    }

    private func expect(_ result: @autoclosure () -> Bool, _ message: String) throws {
        if !result() { throw Failure(description: message) }
    }

    private func require<Value>(_ value: Value?, _ message: String) throws -> Value {
        guard let value else { throw Failure(description: message) }
        return value
    }
}
