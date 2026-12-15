import AppKit
import QuartzCore
import SwiftUI

struct SmoothSeekSlider: NSViewRepresentable {
    let duration: Double
    let snapshot: Double
    let entryID: UUID?
    let playing: Bool
    let isVisible: Bool
    let reduceMotion: Bool
    let controlSize: ControlSize
    var seekRevision: UInt64 = 0
    let isRendering: @MainActor () -> Bool
    let livePosition: @MainActor () -> Double
    let preview: @MainActor (Double) -> Void
    let seek: @MainActor (Double) -> Void

    func makeNSView(context: Context) -> NativeSeekSlider {
        let slider = NativeSeekSlider(frame: .zero)
        slider.setAccessibilityLabel(String(localized: "Playback position"))
        return slider
    }

    func updateNSView(_ view: NativeSeekSlider, context: Context) { view.configure(self) }

    static func dismantleNSView(_ view: NativeSeekSlider, coordinator: ()) { view.stop() }
}

struct SeekDisplayClock {
    private var lastFrame: CFTimeInterval?
    private var lastSampleTime: CFTimeInterval = 0
    private var lastSample: Double = 0
    private var displayed: Double = 0
    private(set) var snapped = true

    mutating func reset() { lastFrame = nil }

    mutating func update(_ sample: Double, at time: CFTimeInterval) -> Double {
        guard let previousFrame = lastFrame, time >= previousFrame, time - previousFrame < 0.15,
              sample >= lastSample - 0.01, abs(sample - displayed) < 0.12 else {
            snapped = true
            lastFrame = time
            lastSampleTime = time
            lastSample = sample
            displayed = sample
            return sample
        }

        snapped = false
        let delta = time - previousFrame
        lastFrame = time
        if sample != lastSample {
            lastSampleTime = time
            lastSample = sample
        }

        let bound = sample + 0.065
        let expected = sample + min(0.065, time - lastSampleTime)
        let correction = min(delta * 0.25, max(-delta * 0.25, (expected - displayed - delta) * 0.18))
        displayed = max(displayed, min(bound, displayed + delta + correction))
        return displayed
    }
}

@MainActor
final class NativeSeekSlider: NSSlider {
    private var configuration: SmoothSeekSlider?
    private var clock = SeekDisplayClock()
    private var display: CADisplayLink?
    private var tracking = false
    private var changedWhileTracking = false
    private var interpolatedPosition: Double?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        cell = FractionalSeekCell()
        target = self
        action = #selector(positionChanged)
        isContinuous = true
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        synchronizeDisplay()
    }

    func configure(_ next: SmoothSeekSlider) {
        let changedEntry = configuration?.entryID != next.entryID
        let maximum = Self.maximum(for: next.duration)
        let size: NSControl.ControlSize = next.controlSize == .large || next.controlSize == .extraLarge ? .large : .regular
        let synchronizePosition = configuration == nil || changedEntry ||
            configuration?.seekRevision != next.seekRevision || configuration?.playing != next.playing ||
            configuration?.reduceMotion != next.reduceMotion || maxValue != maximum || controlSize != size
        if changedEntry { changedWhileTracking = false }
        configuration = next
        if maxValue != maximum { maxValue = maximum }
        if controlSize != size { controlSize = size }
        if !tracking {
            if synchronizePosition {
                clock.reset()
                displayImmediately(boundedPosition(next.snapshot))
            } else {
                redrawPosition()
            }
        }
        synchronizeDisplay()
    }

    func stop() {
        display?.invalidate()
        display = nil
        clock.reset()
    }

    override func mouseDown(with event: NSEvent) {
        synchronizeInteraction()
        tracking = true
        changedWhileTracking = false
        stop()
        super.mouseDown(with: event)
        tracking = false
        if changedWhileTracking { configuration?.seek(doubleValue) }
        synchronizeDisplay()
    }

    override func keyDown(with event: NSEvent) {
        guard isEnabled, event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let key = event.charactersIgnoringModifiers?.unicodeScalars.first?.value else {
            super.keyDown(with: event)
            return
        }
        let direction: Double
        switch Int(key) {
        case NSLeftArrowFunctionKey:
            direction = userInterfaceLayoutDirection == .rightToLeft ? 1 : -1
        case NSRightArrowFunctionKey:
            direction = userInterfaceLayoutDirection == .rightToLeft ? -1 : 1
        case NSDownArrowFunctionKey:
            direction = -1
        case NSUpArrowFunctionKey:
            direction = 1
        default:
            super.keyDown(with: event)
            return
        }
        synchronizeInteraction()
        let step = (maxValue - minValue) / 100
        doubleValue = min(maxValue, max(minValue, doubleValue + direction * step))
        positionChanged()
    }

    override func accessibilityValue() -> Any? {
        NSNumber(value: interpolatedPosition ?? doubleValue)
    }

    override func setAccessibilityValue(_ accessibilityValue: Any?) {
        synchronizeInteraction()
        if let value = accessibilityValue as? NSNumber { super.setAccessibilityValue(value) }
        else if let value = accessibilityValue as? String { super.setAccessibilityValue(value) }
        else if accessibilityValue == nil { super.setAccessibilityValue(nil) }
    }

    override func accessibilityPerformIncrement() -> Bool {
        synchronizeInteraction()
        return super.accessibilityPerformIncrement()
    }

    override func accessibilityPerformDecrement() -> Bool {
        synchronizeInteraction()
        return super.accessibilityPerformDecrement()
    }

    private func synchronizeInteraction() {
        if let interpolatedPosition { displayImmediately(interpolatedPosition) }
    }

    private func synchronizeDisplay() {
        let shouldRun = (unsafe window) != nil && !tracking && configuration?.playing == true &&
            configuration?.isVisible == true && configuration?.reduceMotion == false
        if shouldRun, display == nil {
            let link = displayLink(target: self, selector: #selector(redrawPosition))
            display = link
            link.add(to: .main, forMode: .common)
        } else if !shouldRun {
            stop()
        }
    }


    @objc private func redrawPosition() {
        refreshPosition(at: CACurrentMediaTime())
    }

    @discardableResult
    func refreshPosition(at time: CFTimeInterval) -> NSRect? {
        guard !tracking, let configuration else { return nil }
        if configuration.playing, configuration.isVisible, !configuration.reduceMotion, configuration.isRendering() {
            let sample = configuration.livePosition()
            if sample.isFinite {
                let position = boundedPosition(clock.update(sample, at: time))
                if !clock.snapped, let seekCell = cell as? FractionalSeekCell {
                    interpolatedPosition = position
                    if let damage = seekCell.moveDrawing(to: position, in: self) {
                        setNeedsDisplay(damage)
                        return damage
                    }
                    return nil
                }
                displayImmediately(position)
                return nil
            }
        }
        clock.reset()
        displayImmediately(boundedPosition(configuration.snapshot))
        return nil
    }

    private func boundedPosition(_ position: Double) -> Double {
        position.isFinite ? min(max(minValue, position), maxValue) : minValue
    }

    private func displayImmediately(_ position: Double) {
        interpolatedPosition = nil
        let seekCell = cell as? FractionalSeekCell
        let oldDrawing = seekCell?.playbackDrawingValue
        seekCell?.playbackDrawingValue = nil
        if doubleValue != position {
            doubleValue = position
        } else if let oldDrawing, oldDrawing != position {
            needsDisplay = true
        }
    }

    @objc private func positionChanged() {
        displayImmediately(doubleValue)
        clock.reset()
        if tracking {
            changedWhileTracking = true
            configuration?.preview(doubleValue)
        } else {
            configuration?.seek(doubleValue)
        }
    }

    private static func maximum(for duration: Double) -> Double {
        duration.isFinite ? max(0.01, duration) : 0.01
    }
}

@MainActor
private final class FractionalSeekCell: NSSliderCell {
    var playbackDrawingValue: Double?
    private var positionForDrawing: Double { playbackDrawingValue ?? doubleValue }

    override func knobRect(flipped: Bool) -> NSRect {
        guard let view = unsafe controlView else { return super.knobRect(flipped: flipped) }
        return knobRect(at: positionForDrawing, in: view)
    }

    private func knobRect(at position: Double, in view: NSView) -> NSRect {
        let thumb = controlSize == .large ? CGSize(width: 24, height: 20) : CGSize(width: 20, height: 16)
        let progress = (position - minValue) / (maxValue - minValue)
        let fraction = view.userInterfaceLayoutDirection == .rightToLeft ? 1 - progress : progress
        let offset = max(0, view.bounds.width - thumb.width) * fraction
        return NSRect(x: view.bounds.minX + offset, y: view.bounds.midY - thumb.height / 2,
                      width: thumb.width, height: thumb.height)
    }

    func moveDrawing(to position: Double, in view: NSView) -> NSRect? {
        let previous = positionForDrawing
        guard previous != position else { return nil }
        let oldThumb = knobRect(at: previous, in: view)
        let newThumb = knobRect(at: position, in: view)
        let togglesFill = (previous > minValue) != (position > minValue)
        let changesTerminal = (previous == maxValue) != (position == maxValue)
        let scale = (unsafe view.window)?.backingScaleFactor ?? 1
        guard togglesFill || changesTerminal || abs(newThumb.midX - oldThumb.midX) * scale >= 1 else { return nil }

        playbackDrawingValue = position
        let bar = barRect(flipped: view.isFlipped)
        let start = view.userInterfaceLayoutDirection == .rightToLeft ? bar.maxX : bar.minX
        let leadingEdge = togglesFill ? start : oldThumb.midX
        let trailingEdge = togglesFill && position == minValue ? oldThumb.midX : newThumb.midX
        let fill = NSRect(x: min(leadingEdge, trailingEdge), y: bar.minY,
                          width: abs(trailingEdge - leadingEdge), height: bar.height)
        return oldThumb.union(newThumb).union(fill).insetBy(dx: -1, dy: -1).intersection(view.bounds)
    }

    override func barRect(flipped: Bool) -> NSRect {
        guard let view = unsafe controlView else { return super.barRect(flipped: flipped) }
        return NSRect(x: view.bounds.minX, y: view.bounds.midY - 3, width: view.bounds.width, height: 6)
    }

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        guard let view = unsafe controlView else { return }
        let bar = barRect(flipped: flipped)
        NSColor.white.withAlphaComponent(0.24).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 3, yRadius: 3).fill()
        let center = knobRect(flipped: flipped).midX
        let rtl = view.userInterfaceLayoutDirection == .rightToLeft
        let length = rtl ? bar.maxX - center : center - bar.minX
        guard positionForDrawing > minValue, length > 0 else { return }
        let filled = NSRect(x: rtl ? center : bar.minX, y: bar.minY, width: length, height: bar.height)
        let tint = (unsafe view.window)?.isKeyWindow == true ? NSColor.controlAccentColor : NSColor.white.withAlphaComponent(0.45)
        tint.setFill()
        NSBezierPath(roundedRect: filled, xRadius: 3, yRadius: 3).fill()
    }

    override func drawKnob(_ rect: NSRect) {
        NSColor.white.setFill()
        NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
    }
}
