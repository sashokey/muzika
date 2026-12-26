import AppKit
import QuartzCore
import SwiftUI

@MainActor
final class GroupGridHover {
    private var interaction: GroupGridInteractionHost?
    var overlay: NSView? { interaction }
    var index: Int? { interactionIndex }
    private var hoverBackdrop: GroupGridHoverBackdropHost?
    private var fadingBackdrop: GroupGridHoverBackdropHost?
    private var fadeRemoval: Task<Void, Never>?
    private var interactionIndex: Int?
    private var interactionButtonHovered: Bool?

    isolated deinit { fadeRemoval?.cancel() }

    func update(at point: NSPoint, index: Int, above view: NSView, presentation: BrowseGroupPresentation,
                playbackOnly: Bool, appearance: GroupGridAppearance, build: (Int, CGRect, Bool?) -> GroupGridCard) {
        guard let viewport = unsafe view.superview else { return }
        let frame = view.frame
        let buttonHovered: Bool?
        if playbackOnly {
            let artwork = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.width)
            guard appearance.playbackEffectsVisible, artwork.contains(point) else {
                clear(animateButton: true)
                return
            }
            buttonHovered = true
        } else if presentation == .list, let size = ArtworkPlaybackLayout.row.artworkSize {
            let artwork = CGRect(x: frame.minX, y: frame.minY + BrowseGroupList.rowVerticalPadding,
                                 width: size, height: size)
            buttonHovered = ArtworkPlaybackLayout.row.buttonFrame(in: artwork).contains(point)
        } else {
            buttonHovered = nil
        }
        guard interactionIndex != index || interactionButtonHovered != buttonHovered else { return }
        let root = build(index, frame, buttonHovered)
        let entersRow = interactionIndex != index
        let animated = !appearance.reduceMotion
        let fadesButton = !entersRow && interactionButtonHovered == true && buttonHovered == false
        let reversesFade = !entersRow && interaction?.isFading == true && buttonHovered == true
        if entersRow {
            clear()
            interactionIndex = index
            if !playbackOnly {
                placeHoverBackdrop(behind: view, in: viewport, presentation: presentation, animated: animated)
            }
        }
        interactionButtonHovered = buttonHovered
        if interaction == nil {
            let host = GroupGridInteractionHost(rootView: root)
            host.sizingOptions = []
            host.frame = frame
            viewport.addSubview(host, positioned: .above, relativeTo: nil)
            interaction = host
        }
        guard let interaction else { return }
        interaction.restrictsHitToPlayButton = playbackOnly
        if fadesButton {
            interaction.fadeOut(animated: animated) { [weak interaction] in
                interaction?.present(root, in: frame, animated: false)
            }
        } else {
            let fadesIn = entersRow && buttonHovered == true
            interaction.present(root, in: frame, animated: animated && (fadesIn || reversesFade), startsHidden: fadesIn)
        }
    }

    private func placeHoverBackdrop(behind card: NSView, in viewport: NSView, presentation: BrowseGroupPresentation, animated: Bool) {
        let outset = presentation.hoverOutset
        var content = card.frame
        content.size.height -= presentation.dividerHeight
        let frame = content.insetBy(dx: -outset.width, dy: -outset.height)
        if let fadingBackdrop, unsafe fadingBackdrop.superview === viewport, fadingBackdrop.frame == frame {
            fadeRemoval?.cancel()
            self.fadingBackdrop = hoverBackdrop
            hoverBackdrop = fadingBackdrop
            fadingBackdrop.setGroupHoverOpacity(true, animated: animated)
            return
        }
        let backdrop = GroupGridHoverBackdrop(outset: outset)
        let host = hoverBackdrop ?? GroupGridHoverBackdropHost(rootView: backdrop)
        if host.rootView.outset != outset { host.rootView = backdrop }
        host.sizingOptions = []
        host.frame = frame
        viewport.addSubview(host, positioned: .below, relativeTo: card)
        host.setGroupHoverOpacity(true, animated: animated, startsHidden: true)
        hoverBackdrop = host
    }

    func clear(animateButton: Bool = false) {
        guard let interaction else { return }
        let current = interaction.rootView
        guard interactionIndex != nil else {
            if !animateButton, interaction.isFading {
                interaction.conceal(with: current.placeholder)
            }
            return
        }
        fadeRemoval?.cancel()
        let spare = fadingBackdrop
        spare?.removeFromSuperview()
        fadingBackdrop = hoverBackdrop
        hoverBackdrop = spare
        if let fadingBackdrop {
            let duration = fadingBackdrop.setGroupHoverOpacity(false, animated: !current.appearance.reduceMotion)
            if duration == 0 {
                fadingBackdrop.removeFromSuperview()
            } else {
                fadeRemoval = Task { @MainActor [weak fadingBackdrop] in
                    do { try await Task.sleep(for: .seconds(duration)) }
                    catch { return }
                    fadingBackdrop?.removeFromSuperview()
                }
            }
        }
        let buttonWasVisible = interactionButtonHovered == true || interaction.isFading
        interactionIndex = nil
        interactionButtonHovered = nil
        let empty = current.placeholder
        if animateButton, buttonWasVisible, current.presentation == .list || interaction.restrictsHitToPlayButton {
            interaction.fadeOut(animated: !current.appearance.reduceMotion) { [weak interaction] in
                interaction?.conceal(with: empty)
            }
        } else {
            interaction.conceal(with: empty)
        }
    }
}

private extension GroupGridCard {
    var placeholder: Self {
        Self(item: nil, library: library, playback: playback, width: 0, circular: circular,
             presentation: presentation, appearance: appearance, primaryAction: nil, getInfo: nil,
             playbackTarget: nil, beforePlay: { _ in }, effectsTrack: nil)
    }
}

private struct GroupGridHoverBackdrop: View {
    let outset: CGSize

    var body: some View {
        Color.clear
            .liquidGlassHover(outset: outset, hovered: true)
            .padding(.horizontal, outset.width)
            .padding(.vertical, outset.height)
    }
}

private final class GroupGridHoverBackdropHost: NSHostingView<GroupGridHoverBackdrop> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class GroupGridInteractionHost: NSHostingView<GroupGridCard> {
    var restrictsHitToPlayButton = false
    private var fade: Task<Void, Never>?

    var isFading: Bool { fade != nil }

    isolated deinit { fade?.cancel() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isFading else { return nil }
        if restrictsHitToPlayButton {
            let artwork = CGRect(x: bounds.minX, y: isFlipped ? bounds.minY : bounds.maxY - bounds.width,
                                 width: bounds.width, height: bounds.width)
            guard ArtworkPlaybackLayout.grid.containsButton(at: convert(point, from: unsafe superview), in: artwork) else {
                return nil
            }
        }
        return super.hitTest(point)
    }

    func present(_ root: GroupGridCard, in frame: CGRect, animated: Bool, startsHidden: Bool = false) {
        cancelFade()
        rootView = root
        self.frame = frame
        isHidden = false
        setGroupHoverOpacity(true, animated: animated, startsHidden: startsHidden)
    }

    func conceal(with root: GroupGridCard) {
        cancelFade()
        isHidden = true
        rootView = root
    }

    func fadeOut(animated: Bool, completion: @escaping @MainActor () -> Void) {
        cancelFade()
        let duration = setGroupHoverOpacity(false, animated: animated)
        guard duration > 0 else {
            completion()
            return
        }
        fade = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(duration)) }
            catch { return }
            self?.fade = nil
            completion()
        }
    }

    private func cancelFade() {
        fade?.cancel()
        fade = nil
    }
}

private extension NSView {
    @discardableResult
    func setGroupHoverOpacity(_ highlighted: Bool, animated: Bool, startsHidden: Bool = false) -> TimeInterval {
        wantsLayer = true
        guard let layer else { return 0 }
        let opacityKey = "group-hover-opacity"
        let target: Float = highlighted ? 1 : 0
        let active = layer.animation(forKey: opacityKey) as? CABasicAnimation
        let start = startsHidden ? 0 : layer.presentation()?.opacity ?? (active?.fromValue as? NSNumber)?.floatValue ?? layer.opacity

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer.opacity = target
        layer.removeAnimation(forKey: opacityKey)
        guard animated, start != target else { return 0 }

        let animation = CASpringAnimation(perceptualDuration: GlassHoverMotion.duration, bounce: 0)
        animation.keyPath = "opacity"
        animation.fromValue = start
        animation.toValue = target
        animation.duration = animation.settlingDuration
        layer.add(animation, forKey: opacityKey)
        return animation.duration
    }
}
