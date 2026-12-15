import AppKit
import QuartzCore
import SwiftUI

struct HomeShuffleButton: View {
    let allowsMotion: Bool
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focused: Bool
    @State private var visible = false

    var body: some View {
        let animates = allowsMotion && visible && scenePhase == .active && !reduceMotion

        ZStack {
            ShuffleGlow(animates: animates)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            Button(action: action) {
                Label("Shuffle", systemImage: "shuffle")
                    .font(.largeTitle.weight(.semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.65), radius: 8, y: 1)
                    .padding(.horizontal, 24)
                    .frame(minHeight: 58)
                    .overlay {
                        if focused {
                            Capsule().strokeBorder(.white.opacity(0.78), lineWidth: 2)
                                .allowsHitTesting(false)
                        }
                    }
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .buttonPointer()
            .focused($focused)
            .liquidGlassHover(in: Capsule(), outset: .zero, stableTracking: true)
        }
        .frame(maxWidth: 620)
        .frame(height: 218)
        .onScrollVisibilityChange(threshold: 0.25) { visible = $0 }
        .frame(maxWidth: .infinity)
    }
}

enum ShuffleGlowMotion {
    struct Sample: Sendable {
        let position: CGPoint
        let scale: CGSize
        let opacity: Float
    }

    struct Lobe: Sendable {
        let center: CGPoint
        let size: CGSize
        let color: UInt32
        let frames: [Sample]

        init(center: CGPoint, size: CGSize, color: UInt32, phase: Double) {
            self.center = center
            self.size = size
            self.color = color
            frames = (0..<steps).map { step in
                let angle = 2 * .pi * Double(step) / Double(steps) + phase
                return Sample(
                    position: CGPoint(x: 0.014 * sin(angle), y: 0.034 * cos(angle)),
                    scale: CGSize(width: 1 + 0.14 * sin(angle + 0.7), height: 1 + 0.17 * cos(angle + 0.35)),
                    opacity: Float(0.77 + 0.18 * cos(angle + 1.3))
                )
            }
        }
    }

    static let framesPerSecond = 20
    static let cycle = 7
    static let steps = framesPerSecond * cycle
    static let lobes = [
        Lobe(center: CGPoint(x: -0.136, y: -0.024), size: CGSize(width: 0.40, height: 0.51), color: 0x315CFF, phase: 0),
        Lobe(center: CGPoint(x: 0, y: 0.035), size: CGSize(width: 0.42, height: 0.57), color: 0x923BFF, phase: 2 * .pi / 3),
        Lobe(center: CGPoint(x: 0.136, y: -0.011), size: CGSize(width: 0.39, height: 0.47), color: 0x28C9EB, phase: 4 * .pi / 3)
    ]
}

private struct ShuffleGlow: NSViewRepresentable {
    let animates: Bool

    func makeNSView(context: Context) -> GlowView { GlowView() }

    func updateNSView(_ view: GlowView, context: Context) {
        view.setAnimating(animates)
    }

    final class GlowView: NSView {
        private static let keyTimes = (0...ShuffleGlowMotion.steps).map {
            NSNumber(value: Double($0) / Double(ShuffleGlowMotion.steps))
        }
        private static let textures = ShuffleGlowMotion.lobes.map { texture(color: $0.color) }
        private let glowLayers = ShuffleGlowMotion.lobes.map { _ in CALayer() }
        private var animates = false
        private var animationBounds = CGRect.zero

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            layerContentsRedrawPolicy = .onSetNeedsDisplay
            for (glow, texture) in zip(glowLayers, Self.textures) {
                glow.contents = texture
                layer?.addSublayer(glow)
            }
        }

        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            guard bounds != animationBounds else { return }
            animationBounds = bounds
            let field = fieldSize
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (glow, lobe) in zip(glowLayers, ShuffleGlowMotion.lobes) {
                guard let pose = lobe.frames.first else { continue }
                glow.removeAnimation(forKey: "glow")
                glow.bounds = CGRect(origin: .zero, size: CGSize(width: field.width * lobe.size.width,
                                                                  height: field.height * lobe.size.height))
                glow.position = position(pose, in: lobe)
                glow.transform = transform(pose)
                glow.opacity = pose.opacity
            }
            CATransaction.commit()
            updateAnimation()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateAnimation()
        }

        func setAnimating(_ animates: Bool) {
            guard self.animates != animates else { return }
            self.animates = animates
            updateAnimation()
        }

        private func updateAnimation() {
            for (glow, lobe) in zip(glowLayers, ShuffleGlowMotion.lobes) {
                if animates, unsafe window != nil, !animationBounds.isEmpty, glow.contents != nil {
                    if glow.animation(forKey: "glow") == nil {
                        glow.add(animation(for: lobe), forKey: "glow")
                    }
                } else {
                    glow.removeAnimation(forKey: "glow")
                }
            }
        }

        private var fieldSize: CGSize {
            CGSize(width: min(animationBounds.width, animationBounds.height * 2.25), height: animationBounds.height)
        }

        private func position(_ pose: ShuffleGlowMotion.Sample, in lobe: ShuffleGlowMotion.Lobe) -> CGPoint {
            let field = fieldSize
            return CGPoint(x: animationBounds.midX + (lobe.center.x + pose.position.x) * field.width,
                           y: animationBounds.midY + (lobe.center.y + pose.position.y) * field.height)
        }

        private func transform(_ pose: ShuffleGlowMotion.Sample) -> CATransform3D {
            CATransform3DMakeScale(pose.scale.width, pose.scale.height, 1)
        }

        private func animation(for lobe: ShuffleGlowMotion.Lobe) -> CAAnimationGroup {
            let group = CAAnimationGroup()
            group.animations = [
                keyframes("position", lobe.frames.map { NSValue(point: position($0, in: lobe)) }),
                keyframes("transform", lobe.frames.map { NSValue(caTransform3D: transform($0)) }),
                keyframes("opacity", lobe.frames.map { NSNumber(value: $0.opacity) })
            ]
            group.duration = Double(ShuffleGlowMotion.cycle)
            let rate = Float(ShuffleGlowMotion.framesPerSecond)
            group.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: rate, preferred: rate)
            group.repeatCount = .infinity
            return group
        }

        private func keyframes(_ property: String, _ values: [NSValue]) -> CAKeyframeAnimation {
            let animation = CAKeyframeAnimation(keyPath: property)
            animation.values = values
            animation.keyTimes = Self.keyTimes
            animation.calculationMode = .discrete
            animation.duration = Double(ShuffleGlowMotion.cycle)
            return animation
        }

        private static func texture(color: UInt32) -> CGImage? {
            let size = 64
            let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            guard let context = unsafe CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            let red = CGFloat((color >> 16) & 255) / 255
            let green = CGFloat((color >> 8) & 255) / 255
            let blue = CGFloat(color & 255) / 255
            let colors: [CGColor] = [1.0, 0.89, 0.29, 0].map {
                CGColor(red: red, green: green, blue: blue, alpha: $0)
            }
            guard let gradient = unsafe CGGradient(colorsSpace: space, colors: colors as CFArray,
                                            locations: [0, 0.37, 0.69, 1]) else { return nil }
            let radius = CGFloat(size) / 2
            let center = CGPoint(x: radius, y: radius)
            context.drawRadialGradient(gradient, startCenter: center, startRadius: 0,
                                       endCenter: center, endRadius: radius, options: [])
            return context.makeImage()
        }
    }
}
