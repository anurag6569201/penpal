//
//  InkPromptChip.swift
//  penpal
//
//  Whisper-quiet, paper-native action pill that floats right beside freshly
//  written questions, equations, or prompts — keeping interaction at the tip
//  of the Apple Pencil instead of pulling the hand down to the bottom dock.
//
//  - Touching the pen to paper anywhere dismisses it silently with zero cost.
//  - One tap sends the active ink cluster right in place.
//  - A tiny trailing menu lets you override the action for THIS prompt alone
//    (e.g. Sketch, Solve, Check, Make Interactive, Compose) without switching
//    your global capability in the dock.
//  - When conversational Auto flow is enabled, a gentle sweep fills the
//    primary pill over ~1.4s and sends automatically unless you keep writing
//    or tap ×.
//

import UIKit
import SwiftUI

final class InkPromptChip: UIView {

    /// Called when the user taps an action (or when conversational Auto flow
    /// finishes its countdown).
    var onSelect: ((InkPromptAction) -> Void)?
    /// Called when the chip is dismissed. `userInitiated` is true when the
    /// user explicitly tapped × (so we can snooze until new ink is written).
    var onDismiss: ((Bool) -> Void)?

    private let decision: InkPromptDecision
    private let surfaceView = UIView()
    private let stack = UIStackView()
    private let primaryButton = UIButton(type: .system)
    private let progressTrackView = UIView()
    private let progressOverlay = UIView()
    private var secondaryButton: UIButton?
    private let menuButton = UIButton(type: .system)
    private let closeButton = UIButton(type: .system)

    private var autoSendWork: DispatchWorkItem?
    private var didTrigger = false

    private static var paperRaised: UIColor { UIColor(Pen.paperRaised) }
    private static var hairline: UIColor { UIColor(Pen.hairline) }
    private static var inkPrimary: UIColor { UIColor(Pen.inkPrimary) }
    private static var inkAccent: UIColor { UIColor(Pen.inkAccent) }
    private static var onAccent: UIColor { UIColor(Pen.onAccent) }
    private static var accentWash: UIColor { UIColor(Pen.accentWash) }
    private static var inkFaded: UIColor { UIColor(Pen.inkFaded) }

    init(decision: InkPromptDecision) {
        self.decision = decision
        super.init(frame: .zero)
        setup()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    deinit {
        autoSendWork?.cancel()
    }

    // MARK: - Setup

    private func setup() {
        surfaceView.translatesAutoresizingMaskIntoConstraints = false
        surfaceView.layer.cornerRadius = 21
        surfaceView.layer.cornerCurve = .continuous
        surfaceView.layer.borderWidth = 0.75
        surfaceView.clipsToBounds = true
        addSubview(surfaceView)

        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.11
        layer.shadowRadius = 12
        layer.shadowOffset = CGSize(width: 0, height: 4)

        // Primary action capsule
        var primaryConfig = UIButton.Configuration.filled()
        primaryConfig.title = decision.primary.title
        primaryConfig.image = UIImage(
            systemName: decision.primary.icon,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        )
        primaryConfig.imagePadding = 5
        primaryConfig.cornerStyle = .capsule
        primaryConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = .systemFont(ofSize: 14, weight: .semibold)
            return out
        }
        primaryConfig.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 12, bottom: 7, trailing: 13)
        primaryButton.configuration = primaryConfig
        primaryButton.addTarget(self, action: #selector(primaryTapped), for: .touchUpInside)
        primaryButton.accessibilityLabel = "\(decision.primary.title): \(decision.recognizedPreview)"
        primaryButton.clipsToBounds = true

        // Subtle fill overlay used only during conversational Auto countdown.
        // Clipped inside a capsule track so small widths stay cleanly rounded.
        progressTrackView.isUserInteractionEnabled = false
        progressTrackView.clipsToBounds = true
        progressTrackView.isHidden = true
        progressOverlay.isUserInteractionEnabled = false
        progressOverlay.backgroundColor = UIColor.white.withAlphaComponent(0.22)
        progressTrackView.addSubview(progressOverlay)
        primaryButton.addSubview(progressTrackView)

        // Optional contextual secondary pill (e.g. Check / Graph / Ask)
        if let secondary = decision.secondary {
            let btn = UIButton(type: .system)
            var cfg = UIButton.Configuration.filled()
            cfg.title = secondary.title
            cfg.image = UIImage(
                systemName: secondary.icon,
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            )
            cfg.imagePadding = 4
            cfg.cornerStyle = .capsule
            cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = .systemFont(ofSize: 13.5, weight: .medium)
                return out
            }
            cfg.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 10, bottom: 7, trailing: 11)
            btn.configuration = cfg
            btn.addTarget(self, action: #selector(secondaryTapped), for: .touchUpInside)
            btn.accessibilityLabel = secondary.title
            secondaryButton = btn
        }

        // One-shot capability switcher menu right at the pen tip.
        var menuCfg = UIButton.Configuration.plain()
        menuCfg.image = UIImage(
            systemName: "ellipsis",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        )
        menuCfg.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 6, bottom: 7, trailing: 6)
        menuButton.configuration = menuCfg
        menuButton.showsMenuAsPrimaryAction = true
        menuButton.menu = makeOverrideMenu()
        menuButton.addTarget(self, action: #selector(menuOpened), for: .menuActionTriggered)
        menuButton.accessibilityLabel = "More ways to handle this ink"
        menuButton.accessibilityHint = "Choose Ask, Solve, Check, Sketch, Interactive, or Compose for this note"

        // Quiet dismiss button.
        var closeCfg = UIButton.Configuration.plain()
        closeCfg.image = UIImage(
            systemName: "xmark",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)
        )
        closeCfg.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 5, bottom: 7, trailing: 7)
        closeButton.configuration = closeCfg
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        closeButton.accessibilityLabel = "Dismiss suggestion"

        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.isLayoutMarginsRelativeArrangement = true
        stack.layoutMargins = UIEdgeInsets(top: 5, left: 6, bottom: 5, right: 5)

        stack.addArrangedSubview(primaryButton)
        if let secondaryButton {
            stack.addArrangedSubview(secondaryButton)
        }
        stack.addArrangedSubview(menuButton)
        stack.addArrangedSubview(closeButton)
        surfaceView.addSubview(stack)

        NSLayoutConstraint.activate([
            surfaceView.topAnchor.constraint(equalTo: topAnchor),
            surfaceView.bottomAnchor.constraint(equalTo: bottomAnchor),
            surfaceView.leadingAnchor.constraint(equalTo: leadingAnchor),
            surfaceView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: surfaceView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: surfaceView.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: surfaceView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: surfaceView.trailingAnchor),
        ])

        applyColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: InkPromptChip, _) in
            self.applyColors()
        }
    }

    private func applyColors() {
        surfaceView.backgroundColor = Self.paperRaised.resolvedColor(with: traitCollection)
        surfaceView.layer.borderColor = Self.hairline.resolvedColor(with: traitCollection).cgColor

        if var cfg = primaryButton.configuration {
            cfg.baseBackgroundColor = Self.inkAccent.resolvedColor(with: traitCollection)
            cfg.baseForegroundColor = Self.onAccent.resolvedColor(with: traitCollection)
            primaryButton.configuration = cfg
        }
        if let secondaryButton, var cfg = secondaryButton.configuration {
            cfg.baseBackgroundColor = Self.accentWash.resolvedColor(with: traitCollection)
            cfg.baseForegroundColor = Self.inkAccent.resolvedColor(with: traitCollection)
            secondaryButton.configuration = cfg
        }
        menuButton.tintColor = Self.inkFaded.resolvedColor(with: traitCollection)
        closeButton.tintColor = Self.inkFaded.resolvedColor(with: traitCollection)
    }

    private func makeOverrideMenu() -> UIMenu {
        let previewTitle = decision.recognizedPreview.isEmpty
            ? "Choose action"
            : "“\(decision.recognizedPreview)”"

        let options: [(action: InkPromptAction, title: String, icon: String)] = [
            (.ask(capability: "companion"), "Ask Penpal", "sparkle"),
            (.ask(capability: "mathematician"), "Solve (Math)", "equal.circle"),
            (.checkWork, "Check Working", "checkmark.circle"),
            (.ask(capability: "illustrator"), "Sketch", "pencil.and.outline"),
            (.ask(capability: "interactive"), "Make Interactive", "play.rectangle"),
            (.ask(capability: "language"), "Language Reply", "character.bubble"),
            (.ask(capability: "debate"), "Debate Counter", "arrow.left.arrow.right"),
            (.ask(capability: "arranger"), "Compose Page", "square.grid.2x2"),
        ]

        let items = options.compactMap { option -> UIAction? in
            if option.action == decision.primary || option.action == decision.secondary {
                return nil
            }
            return UIAction(
                title: option.title,
                image: UIImage(systemName: option.icon)
            ) { [weak self] _ in
                self?.trigger(option.action)
            }
        }
        return UIMenu(title: previewTitle, children: items)
    }

    // MARK: - Actions

    @objc private func primaryTapped() {
        trigger(decision.primary)
    }

    @objc private func secondaryTapped() {
        guard let secondary = decision.secondary else { return }
        trigger(secondary)
    }

    @objc private func menuOpened() {
        // Opening the action picker cancels any active Auto countdown so it
        // never fires while the user is choosing an override.
        cancelAutoSend()
    }

    @objc private func closeTapped() {
        cancelAutoSend()
        dismiss(animated: true, userInitiated: true)
    }

    private func trigger(_ action: InkPromptAction) {
        guard !didTrigger else { return }
        didTrigger = true
        cancelAutoSend()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onSelect?(action)
    }

    /// Cancels any pending conversational Auto countdown without removing the chip.
    func cancelAutoSend() {
        autoSendWork?.cancel()
        autoSendWork = nil
        progressOverlay.layer.removeAllAnimations()
        progressTrackView.isHidden = true
    }

    // MARK: - Presentation

    /// Floats the chip right beside/below `anchor` (the active ink cluster in
    /// `container` coordinates), safely clamped inside `visibleRect` above the
    /// bottom dock and below the top toolbar.
    func present(
        in container: UIView,
        near anchor: CGRect,
        visibleRect: CGRect,
        topInset: CGFloat = 72,
        bottomInset: CGFloat = 88
    ) {
        translatesAutoresizingMaskIntoConstraints = true
        container.addSubview(self)
        let size = systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)

        let minX = visibleRect.minX + 12
        let maxX = max(minX, visibleRect.maxX - size.width - 12)
        let minY = visibleRect.minY + topInset
        let maxY = max(minY, visibleRect.maxY - bottomInset - size.height)

        // Anchor near the trailing end of the user's stroke (right where their
        // Pencil just lifted) while keeping the pill aligned cleanly.
        let preferredX = anchor.maxX - size.width * 0.45
        let x = max(minX, min(preferredX, maxX))

        var y = anchor.maxY + 10
        if y > maxY {
            let above = anchor.minY - size.height - 10
            y = above >= minY ? above : maxY
        }
        y = max(minY, min(y, maxY))

        frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
        layoutIfNeeded()

        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        alpha = 0
        if !reduceMotion {
            transform = CGAffineTransform(translationX: 0, y: -6).scaledBy(x: 0.94, y: 0.94)
        }
        UIView.animate(
            withDuration: reduceMotion ? 0.16 : 0.28,
            delay: 0,
            usingSpringWithDamping: reduceMotion ? 1.0 : 0.82,
            initialSpringVelocity: 0.35,
            options: [.curveEaseOut, .allowUserInteraction]
        ) {
            self.alpha = 1
            self.transform = .identity
        } completion: { [weak self] _ in
            self?.beginAutoSendIfConfigured()
        }
    }

    private func beginAutoSendIfConfigured() {
        guard !didTrigger, let delay = decision.autoSendDelay, delay > 0 else { return }
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        primaryButton.layoutIfNeeded()
        let b = primaryButton.bounds
        progressTrackView.frame = b
        progressTrackView.layer.cornerRadius = b.height / 2
        progressTrackView.isHidden = false
        if reduceMotion {
            progressOverlay.frame = b
            progressOverlay.alpha = 0.18
        } else {
            progressOverlay.frame = CGRect(x: 0, y: 0, width: 0, height: b.height)
            progressOverlay.alpha = 1
            UIView.animate(withDuration: delay, delay: 0, options: [.curveLinear, .allowUserInteraction]) {
                self.progressOverlay.frame = b
            }
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.didTrigger, self.superview != nil else { return }
            self.trigger(self.decision.primary)
        }
        autoSendWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Shrinks gently toward the ink origin when an action is chosen.
    func dismissToward(_ pointInSuperview: CGPoint, completion: (() -> Void)? = nil) {
        cancelAutoSend()
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        guard !reduceMotion, let superview else {
            UIView.animate(withDuration: 0.15, animations: { self.alpha = 0 }) { _ in
                self.removeFromSuperview()
                completion?()
            }
            return
        }
        let target = convert(pointInSuperview, from: superview)
        let dx = target.x - bounds.midX
        let dy = target.y - bounds.midY
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseIn]) {
            self.alpha = 0
            self.transform = CGAffineTransform(translationX: dx * 0.45, y: dy * 0.45)
                .scaledBy(x: 0.72, y: 0.72)
        } completion: { _ in
            self.removeFromSuperview()
            completion?()
        }
    }

    func dismiss(animated: Bool, userInitiated: Bool) {
        cancelAutoSend()
        if userInitiated {
            onDismiss?(true)
        }
        guard animated else {
            removeFromSuperview()
            return
        }
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        UIView.animate(withDuration: 0.16, animations: {
            self.alpha = 0
            if !reduceMotion {
                self.transform = CGAffineTransform(translationX: 0, y: -4).scaledBy(x: 0.96, y: 0.96)
            }
        }, completion: { _ in
            self.removeFromSuperview()
        })
    }
}
