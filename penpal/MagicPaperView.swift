//
//  MagicPaperView.swift
//  penpal
//
//  The magic page: paper + PencilKit canvas for the user's ink +
//  HandwritingRenderer overlay where the "invisible pen" writes back.
//  Watches for a pause in writing, detects where/how the user wrote,
//  and orchestrates the reply.
//
//  The canvas scrolls: paper grows automatically as ink or replies approach
//  the bottom (infinite pages), and the paper background supports ruled /
//  grid / dots / blank styles.
//

import UIKit
import PencilKit
import SwiftUI

// MARK: - Paper background

final class PaperBackgroundView: UIView {

    var style: String = "ruled" { didSet { setNeedsDisplay() } }
    var lineGap: CGFloat = 44
    var topInset: CGFloat = 40
    var leftMargin: CGFloat = 64

    /// Absolute y of this view's origin in scroll-content space. The view is
    /// only viewport-sized (a full-content layer's backing store grows with
    /// the page — hundreds of MB after a few pages); it gets repositioned
    /// while scrolling and draws its ruling in content coordinates.
    var contentOriginY: CGFloat = 0 {
        didSet { if oldValue != contentOriginY { setNeedsDisplay() } }
    }

    /// Local y of the first ruling at or below this view's top edge, for
    /// rulings that start at absolute `start` and repeat every `gap`.
    private func firstRulingY(start: CGFloat, gap: CGFloat) -> CGFloat {
        let k = max(0, ceil((contentOriginY - start) / gap))
        return start + k * gap - contentOriginY
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
        // Ensure ruled/grid/dot lines repaint immediately on live Light ↔ Dark switches.
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: PaperBackgroundView, _) in
            self.setNeedsDisplay()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        // Warm-ink-tinted ruling — the same Pen.rule weight (12% inkPrimary)
        // the landing page's ruled paper uses, not a system gray separator.
        // Grid/dot variants keep the same relative weighting the original
        // separator-based alphas had (faint ≈ 0.56x, dots ≈ 1.1x the base).
        let inkBase = UIColor(Pen.inkPrimary)
        let rule = inkBase.withAlphaComponent(0.12)
        let faint = inkBase.withAlphaComponent(0.067)

        switch style {
        case "grid":
            ctx.setLineWidth(0.7)
            ctx.setStrokeColor(faint.cgColor)
            let cell = lineGap / 2
            var x: CGFloat = 12
            while x < bounds.width - 12 {
                ctx.move(to: CGPoint(x: x, y: 0))
                ctx.addLine(to: CGPoint(x: x, y: bounds.height))
                x += cell
            }
            var y = firstRulingY(start: topInset, gap: cell)
            while y < bounds.height {
                ctx.move(to: CGPoint(x: 12, y: y))
                ctx.addLine(to: CGPoint(x: bounds.width - 12, y: y))
                y += cell
            }
            ctx.strokePath()

        case "dots":
            ctx.setFillColor(inkBase.withAlphaComponent(0.132).cgColor)
            let cell = lineGap / 2
            var y = firstRulingY(start: topInset, gap: cell)
            while y < bounds.height {
                var x: CGFloat = 16
                while x < bounds.width - 12 {
                    ctx.fillEllipse(in: CGRect(x: x - 1, y: y - 1, width: 2, height: 2))
                    x += cell
                }
                y += cell
            }

        case "blank":
            break

        default: // ruled
            ctx.setLineWidth(1)
            ctx.setStrokeColor(rule.cgColor)
            var y = firstRulingY(start: topInset + lineGap, gap: lineGap)
            while y < bounds.height {
                ctx.move(to: CGPoint(x: 12, y: y))
                ctx.addLine(to: CGPoint(x: bounds.width - 12, y: y))
                y += lineGap
            }
            ctx.strokePath()
        }
    }
}

// MARK: - Magic paper

final class MagicPaperView: UIView, PKCanvasViewDelegate, UIEditMenuInteractionDelegate, PKToolPickerObserver, UIGestureRecognizerDelegate {

    /// Transient HUD feedback emitted by canvas gestures (e.g. 2-finger undo / 3-finger redo).
    struct GestureFeedback: Equatable {
        let id = UUID()
        let icon: String
        let message: String
        let didPerform: Bool
    }

    // MARK: Tunables (set from SwiftUI)

    var settings: HandwritingSettings = .shared { didSet { applySettings() } }
    /// When false, ink is normal Notes drawing — no OCR / brain / reply.
    var penpalEnabled: Bool = false {
        didSet {
            if !penpalEnabled {
                dismissPromptChip(animated: false, snooze: false)
            }
        }
    }
    /// When true (Smart Shapes Mode toggle), every lifted stroke snaps
    /// immediately to a clean geometric shape and box-to-send / idle OCR pause.
    var smartShapesMode: Bool = false {
        didSet {
            if smartShapesMode {
                cancelPassiveHarvest()
            }
        }
    }
    /// How long the pen must rest before the page looks for a drawn gesture
    /// or a finished "=" expression. Deliberately a constant and not a
    /// setting: it is a recognition delay, not a reply delay, and no
    /// capability can fire from it.
    static let gestureScanDelay: TimeInterval = 1.1
    var showDetection: Bool { settings.diagnostics }
    var messiness: CGFloat { CGFloat(settings.variation / 10) }

    var onWritingStateChange: ((Bool) -> Void)?
    var onThinkingChange: ((Bool) -> Void)?
    /// True while ink is being OCR'd / math-parsed (the slow local read).
    var onReadingChange: ((Bool) -> Void)?
    var onStatus: ((String) -> Void)?
    /// Emitted when a canvas gesture (2-finger tap undo, 3-finger tap redo, etc.) runs.
    var onGestureFeedback: ((GestureFeedback) -> Void)?
    /// Emitted whenever a plottable function of `x` is solved or discussed so UI can offer 1-tap Graph.
    var onPlottableFunctionChange: ((String?) -> Void)?
    /// Emitted whenever the canvas transitions between having fresh unwritten-to ink vs none,
    /// so the dock action button reflects real page state honestly.
    var onPendingInkChange: ((Bool) -> Void)?
    var onInteractivePermissionRequest: ((
        InteractivePermissionPrompt,
        @escaping (InteractivePermissionDecision) -> Void
    ) -> Void)?
    /// Fired when a cloud AI action needs explicit third-party AI consent
    /// before transmitting user content (App Store Guidelines 5.1.1 / 5.1.2).
    var onCloudAIConsentRequest: ((@escaping (Bool) -> Void) -> Void)?
    /// Fired when the user reaches their daily free Cloud AI limit and needs
    /// free daily creations or purchased Studio credits to continue.
    var onPaywallRequest: ((@escaping (Bool) -> Void) -> Void)?
    var onDrawingChange: ((PKDrawing) -> Void)?
    var onUndoRedoChange: ((Bool, Bool) -> Void)?
    /// Fired whenever the typed (font-style) Penpal texts on this page change,
    /// so the store can persist them with the note.
    var onTypedTextsChange: (([TypedNoteText]) -> Void)?
    /// Fired whenever legacy renderer-overlay replies on this page change.
    /// New hand-written content is stored in the PencilKit drawing instead.
    var onReplyInksChange: (([ReplyInk]) -> Void)?
    /// Fired whenever the embedded code blocks change (added/moved/resized/
    /// edited/deleted), so the store can persist them with the note.
    var onCodeBlocksChange: (([CodeBlock]) -> Void)?
    /// Fired when a code block asks to edit its source — SwiftUI presents the
    /// editor sheet and calls back into `updateCodeBlock(_:)`.
    var onRequestEditCodeBlock: ((CodeBlock) -> Void)?
    /// Fired whenever Arrange (page edit) mode turns on/off from inside the
    /// canvas — e.g. a long-press on a block — so the toolbar button stays in
    /// sync with the actual state.
    var onPageEditModeChange: ((Bool) -> Void)?
    /// Fired when the canvas opens the markup tray itself (photo import needs
    /// the canvas live to paint its ink), so the toolbar's Markup button
    /// reflects that the tools are now showing.
    var onMarkupOpened: (() -> Void)?
    /// PEN-19 — set while a practice problem is on the page. Receives whether
    /// the student's working was correct, so the schedule can be updated.
    var onWorkMarked: ((Bool) -> Void)?

    // MARK: Layout constants

    private let lineGap: CGFloat = 44
    private let rulesTopInset: CGFloat = 40
    private let leftMargin: CGFloat = 64

    /// Vertical step between imported lines/blocks. A ruled reply leaves a
    /// full `lineGap` (plus a little) between lines so it sits on the ruling;
    /// an imported page is dense prose/maths, so it reads better tightened —
    /// but `0.5` felt cramped, so `0.65` keeps it snug without crowding.
    private var importLineStep: CGFloat { lineGap * 0.70 }

    /// Reply writing size, derived from the RULED LINES — not from measuring
    /// the user's ink. Training guides put the ascender line at 2 x-heights,
    /// so 0.4 × lineGap makes ascenders span ~80% of a ruled gap and keeps
    /// lines single-spaced. Manual size still overrides.
    private var lineRelativeXHeight: CGFloat {
        settings.resolvedSize(detected: lineGap * 0.4)
    }

    // MARK: Subviews / state

    private let canvas = BlockRoutingCanvasView()
    private let paper = PaperBackgroundView()
    private let renderer = HandwritingRenderer()
    private var idleTimer: Timer?
    /// The floating "5 × 5 — Solve" confirmation, when one is showing.
    private var intentChip: MathIntentChip?
    /// Whisper-quiet in-place action pill anchored beside newly written prompts.
    private var promptChip: InkPromptChip?
    /// Stroke count snoozed when the user explicitly tapped × on `promptChip`.
    private var snoozedPromptStrokeCount: Int?
    /// Delays the "Reading…" banner so short OCR doesn't flash chrome.
    private var readingBannerTask: Task<Void, Never>?
    private var lastReplyStrokeCount = 0 { didSet { publishPendingInk() } }
    private var lastPublishedPendingInk: Bool?
    private var lastObservedStrokeCount = 0
    private var lastReplyBottom: CGFloat = 0

    // MARK: Hybrid Smart Shapes (Draw & Hold + Smart Shapes Mode)
    private var shapeHoldObserver: UILongPressGestureRecognizer?
    private let shapeHoldLayer: CAShapeLayer = {
        let layer = CAShapeLayer()
        layer.fillColor = nil
        layer.lineCap = .round
        layer.lineJoin = .round
        layer.zPosition = 999
        layer.isHidden = true
        return layer
    }()
    private var liveStrokePoints: [CGPoint] = []
    private var holdAnchorPoint: CGPoint?
    private var holdTimer: Timer?
    private var holdSnappedShape: SmartShapeEngine.RecognizedShape?
    private var holdSnapExpiryWork: DispatchWorkItem?
    private var didSnapLastStroke = false
    /// True while a brain request is IN FLIGHT (network await). The
    /// `renderer.isWriting` guard alone left a race: pause mid-sentence →
    /// request A departs → user writes more → idle fires again while A is
    /// still on the network → request B departs. B's write then tramples A's
    /// animation (orphaned first glyphs on the page) and B's placement
    /// aligns to just the continuation strokes (reply indented mid-page).
    private var brainBusy = false
    /// Incremented on note load / clear so stale async responses from an
    /// abandoned note never land on the newly active page.
    private var loadGeneration = 0
    private var provider = HandAwareReplyProvider()
    private var typedLabels: [UILabel] = []
    /// Persisted models behind `typedLabels` (same order is not required).
    private var placedTexts: [TypedNoteText] = []
    /// Legacy renderer replies that could not be migrated into PencilKit.
    private var placedInks: [ReplyInk] = []
    /// Embedded code-block assets on this page (behind the ink). Each view
    /// carries its own `CodeBlock` model.
    private var codeBlockViews: [CodeBlockView] = []
    private var persistedBlockSnapshot: [CodeBlock] = []
    /// The one block currently raised above the ink and taking finger input.
    /// Set by tapping a block; cleared by a pencil stroke, a tap elsewhere,
    /// or entering page-edit mode.
    private weak var activeCodeBlock: CodeBlockView?
    /// The page's edit mode: when on, blocks show chrome and can be moved /
    /// resized / edited, and ink drawing is suspended so gestures reach them.
    private(set) var isPageEditMode = false
    /// A SINGLE block in Arrange mode on its own (via long-press) while the
    /// rest of the page stays live — the focused counterpart to the page-wide
    /// Arrange button. Mutually exclusive with `isPageEditMode`.
    private weak var editingBlock: CodeBlockView?
    /// Hand-style reply strokes currently animating; each completed stroke is
    /// baked into the PencilKit drawing so every markup tool can act on it.
    private var pendingBake: (strokes: [InkStroke], baseWidth: CGFloat,
                              bottomY: CGFloat, color: UIColor)?
    /// Box gesture ink held on the page while its request is in flight. It is
    /// dissolved at the exact moment the resulting ink starts appearing.
    private var pendingBoxStrokes: [PKStroke]?

    // MARK: Passive handwriting learning (R3)
    private var excludedStrokeFingerprints: Set<StrokeFingerprint> = []
    private var passiveHarvestTask: Task<Void, Never>?
    private var handProfileObserver: NSObjectProtocol?
    private static let passiveHarvestDelayNanoseconds: UInt64 = 2_800_000_000

    /// Long-press deletion for typed content and any unmigrated legacy reply.
    private enum PenpalHit { case reply(UUID), typed(Int) }
    private var pendingHit: PenpalHit?
    private var editMenu: UIEditMenuInteraction?

    /// Scrollable paper height; grows as needed (infinite pages).
    private var contentHeight: CGFloat = 0

    /// Extra bottom scroll clearance (in page coordinates) so bottom overlays
    /// like the Penpal dock never trap ink off-screen in shortened windows.
    var bottomChromeInset: CGFloat = 0 {
        didSet {
            guard abs(oldValue - bottomChromeInset) > 0.5 else { return }
            applyChromeInsets()
        }
    }

    private func applyChromeInsets() {
        let bottom = max(0, bottomChromeInset)
        if abs(canvas.contentInset.bottom - bottom) > 0.5 {
            canvas.contentInset.bottom = bottom
        }
        let indicatorInsets = UIEdgeInsets(top: 64, left: 0, bottom: bottom, right: 0)
        if canvas.verticalScrollIndicatorInsets != indicatorInsets {
            canvas.verticalScrollIndicatorInsets = indicatorInsets
        }
    }

    /// Converts a light-authored ink color into a dynamic color that matches
    /// PencilKit's exact light/dark rendering — eliminating invisible black-on-black
    /// live animation in dark mode and preventing any color jump when strokes bake.
    private func displayInkColor(for lightColor: UIColor) -> UIColor {
        let light = lightColor.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        return UIColor { traits in
            guard traits.userInterfaceStyle == .dark else { return light }
            let converted = PKInkingTool.convertColor(light, from: .light, to: .dark)
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
            if converted.getRed(&r, green: &g, blue: &b, alpha: &a) {
                let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
                if lum < 0.25 {
                    return UIColor(red: 1 - r, green: 1 - g, blue: 1 - b, alpha: a)
                }
            }
            return converted
        }
    }

    /// Resolves a persisted typed-reply color dynamically for both light and dark themes.
    private func displayTypedColor(from storedHex: String?, isUserMessage: Bool) -> UIColor {
        if isUserMessage {
            return .secondaryLabel
        }
        let lightBase = storedHex.flatMap(UIColor.init(hex:)) ?? settings.replyInkColor()
        return displayInkColor(for: lightBase)
    }

    /// Refreshes all UIKit/CoreAnimation appearance-dependent elements on live
    /// Dark ↔ Light theme changes.
    private func refreshAppearanceForCurrentTheme() {
        paper.setNeedsDisplay()
        renderer.inkColor = displayInkColor(for: pendingBake?.color ?? bakedInkColor)
        renderer.refreshAppearance()
        if !shapeHoldLayer.isHidden, let inkingTool = canvas.tool as? PKInkingTool {
            shapeHoldLayer.strokeColor = displayInkColor(for: inkingTool.color)
                .resolvedColor(with: traitCollection).cgColor
            shapeHoldLayer.shadowColor = UIColor(Pen.inkAccent)
                .resolvedColor(with: traitCollection).cgColor
        }
        for (idx, label) in typedLabels.enumerated() where idx < placedTexts.count {
            let item = placedTexts[idx]
            let color = displayTypedColor(from: item.colorHex, isUserMessage: item.isUserMessage)
            if let attr = label.attributedText?.mutableCopy() as? NSMutableAttributedString {
                attr.addAttribute(.foregroundColor, value: color,
                                  range: NSRange(location: 0, length: attr.length))
                label.attributedText = attr
            } else {
                label.textColor = color
            }
        }
    }
    /// Pull-to-extend: how far past the bottom (already resisted by the
    /// scroll view's own elastic bounce) counts as "the user means it".
    /// A screen-relative distance so it feels the same on every device.
    private var pageAddThreshold: CGFloat { max(64, bounds.height * 0.1) }
    /// True once the current overscroll has crossed the threshold, so we
    /// only fire the haptic once per pull and can act on release.
    private var isPrimedToAddPage = false

    // MARK: Init

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        backgroundColor = UIColor(Pen.paper)

        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        // .default (not .anyInput): only the default policy respects the
        // system "Draw with Finger" toggle in the tool picker's ⋯ menu.
        canvas.drawingPolicy = settings.pencilOnly ? .pencilOnly : .default
        // PencilKit treats tool colors as light-mode authored and auto-adapts them
        // in dark mode — resolving in `.light` prevents dark-mode launches from
        // authoring light-cream strokes that turn invisible in light mode.
        let initialPenColor = UIColor(Pen.inkPrimary)
            .resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        canvas.tool = PKInkingTool(.pen, color: initialPenColor, width: 3)
        canvas.delegate = self
        canvas.alwaysBounceVertical = true
        addSubview(canvas)

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: MagicPaperView, _) in
            self.refreshAppearanceForCurrentTheme()
        }

        paper.lineGap = lineGap
        paper.topInset = rulesTopInset
        paper.leftMargin = leftMargin
        canvas.insertSubview(paper, at: 0)
        canvas.addSubview(renderer)
        canvas.layer.addSublayer(shapeHoldLayer)

        // PEN-12 — anything the outbox eventually delivers still gets written
        // on the page, exactly as if it had arrived first time, provided the
        // note it belonged to is still the selected note.
        Outbox.shared.onReply = { [weak self] item, reply in
            guard let self else { return }
            self.onStatus?("")
            if let itemNoteID = item.noteID,
               let currentID = NotesStore.shared.selectedNoteID,
               itemNoteID != currentID {
                return
            }
            self.writeReplyText(reply, isMath: item.kind == .solveMath || item.capability == "mathematician")
        }
        Outbox.shared.onGaveUp = { [weak self] item in
            // Be honest rather than silently dropping it — the user was told
            // we'd kept this.
            self?.onStatus?(item.kind == .solveMath
                ? "I couldn't get that boxed problem through. Try boxing it again."
                : "I couldn't send that one — it's still on the page if you'd like to retry.")
        }
        // Deliver anything left over from a previous session.
        Outbox.shared.drain(settings: settings)

        // Long-press (finger) a Penpal reply → Delete menu. Finger-only so it
        // never fights Pencil drawing.
        let press = UILongPressGestureRecognizer(target: self,
                                                 action: #selector(handleInkLongPress(_:)))
        press.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        canvas.addGestureRecognizer(press)
        let menu = UIEditMenuInteraction(delegate: self)
        canvas.addInteraction(menu)
        editMenu = menu

        // One finger tap routes ALL code-block state changes: tap a sleeping
        // block → wake it; tap outside the active block → back to sleep.
        // Living at the canvas level (not on the blocks) means sleeping
        // blocks stay entirely out of hit-testing — cheap, and the recognizer
        // sees the REAL touch type, unlike `event.allTouches` in hitTest.
        // Non-cancelling and simultaneous with every other gesture, so
        // scrolling and drawing are unaffected.
        let blockTap = UITapGestureRecognizer(target: self,
                                              action: #selector(handleCanvasTap(_:)))
        blockTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        blockTap.cancelsTouchesInView = false
        blockTap.delegate = self
        canvas.addGestureRecognizer(blockTap)

        // The instant the Pencil touches down anywhere, the active block goes
        // back to sleep below the ink — "the pen wins". Zero-duration press,
        // pencil-only, purely an observer.
        let pencilDown = UILongPressGestureRecognizer(target: self,
                                                      action: #selector(handlePencilDown(_:)))
        pencilDown.minimumPressDuration = 0
        pencilDown.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        pencilDown.cancelsTouchesInView = false
        pencilDown.delaysTouchesBegan = false
        pencilDown.delaysTouchesEnded = false
        pencilDown.delegate = self
        canvas.addGestureRecognizer(pencilDown)

        // Draw & Hold observer for Hybrid Smart Shapes: watches the active pen
        // stroke without cancelling or delaying PencilKit, snapping to a clean
        // shape when the tip holds still for ~0.45s.
        let shapeHold = UILongPressGestureRecognizer(target: self,
                                                     action: #selector(handleShapeHold(_:)))
        shapeHold.minimumPressDuration = 0
        shapeHold.allowableMovement = .greatestFiniteMagnitude
        shapeHold.cancelsTouchesInView = false
        shapeHold.delaysTouchesBegan = false
        shapeHold.delaysTouchesEnded = false
        shapeHold.delegate = self
        canvas.addGestureRecognizer(shapeHold)
        shapeHoldObserver = shapeHold

        // Keep the undo/redo buttons in sync with the canvas's undo stack.
        for name in [NSNotification.Name.NSUndoManagerDidUndoChange,
                     .NSUndoManagerDidRedoChange,
                     .NSUndoManagerDidCloseUndoGroup] {
            NotificationCenter.default.addObserver(self,
                                                   selector: #selector(undoStateChanged),
                                                   name: name, object: nil)
        }

        // Gesture-based Undo & Redo (finger-only, never fights Apple Pencil):
        // - Two-finger tap or three-finger swipe left  → Undo
        // - Three-finger tap or three-finger swipe right → Redo
        let directTouch = [NSNumber(value: UITouch.TouchType.direct.rawValue)]

        let threeFingerRedoTap = UITapGestureRecognizer(target: self,
                                                        action: #selector(handleThreeFingerRedoTap(_:)))
        threeFingerRedoTap.numberOfTouchesRequired = 3
        threeFingerRedoTap.numberOfTapsRequired = 1
        threeFingerRedoTap.allowedTouchTypes = directTouch
        threeFingerRedoTap.cancelsTouchesInView = false
        threeFingerRedoTap.delegate = self

        let twoFingerUndoTap = UITapGestureRecognizer(target: self,
                                                      action: #selector(handleTwoFingerUndoTap(_:)))
        twoFingerUndoTap.numberOfTouchesRequired = 2
        twoFingerUndoTap.numberOfTapsRequired = 1
        twoFingerUndoTap.allowedTouchTypes = directTouch
        twoFingerUndoTap.cancelsTouchesInView = false
        twoFingerUndoTap.delegate = self
        // Prevent a 3-finger tap from firing a 2-finger undo first.
        twoFingerUndoTap.require(toFail: threeFingerRedoTap)

        let threeFingerSwipeLeft = UISwipeGestureRecognizer(target: self,
                                                            action: #selector(handleThreeFingerUndoSwipe(_:)))
        threeFingerSwipeLeft.direction = .left
        threeFingerSwipeLeft.numberOfTouchesRequired = 3
        threeFingerSwipeLeft.allowedTouchTypes = directTouch
        threeFingerSwipeLeft.cancelsTouchesInView = false
        threeFingerSwipeLeft.delegate = self

        let threeFingerSwipeRight = UISwipeGestureRecognizer(target: self,
                                                             action: #selector(handleThreeFingerRedoSwipe(_:)))
        threeFingerSwipeRight.direction = .right
        threeFingerSwipeRight.numberOfTouchesRequired = 3
        threeFingerSwipeRight.allowedTouchTypes = directTouch
        threeFingerSwipeRight.cancelsTouchesInView = false
        threeFingerSwipeRight.delegate = self

        canvas.addGestureRecognizer(threeFingerRedoTap)
        canvas.addGestureRecognizer(twoFingerUndoTap)
        canvas.addGestureRecognizer(threeFingerSwipeLeft)
        canvas.addGestureRecognizer(threeFingerSwipeRight)

        // PEN-22 — Apple Pencil hover. Shows where a reply will land before
        // the pen touches down, which removes a whole class of surprise about
        // ink appearing somewhere unexpected.
        let hover = UIHoverGestureRecognizer(target: self,
                                             action: #selector(handleHover(_:)))
        canvas.addGestureRecognizer(hover)

        handProfileObserver = NotificationCenter.default.addObserver(
            forName: .handProfileDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cancelPassiveHarvest()
            }
        }

        applySettings()
        // Load math.js in the background so the first "=" answers instantly.
        MathEngine.shared.warmUp()
    }

    // MARK: - Pencil hover (PEN-22)

    /// Hovering near the end of written work previews the reply baseline.
    ///
    /// Deliberately quiet: a faint guide line, only in Penpal mode, only when
    /// there is ink to answer, and never while Penpal is already writing.
    /// Hover is ambient — anything louder would turn "resting your hand" into
    /// a flickering distraction.
    @objc private func handleHover(_ gesture: UIHoverGestureRecognizer) {
        // The pen is APPROACHING the active block — writing posture. Stand the
        // block down NOW, before the tip lands, so the first stroke over it
        // inks normally instead of being swallowed by the widget.
        //
        // Scoped to the block's own frame on purpose: hover fires the whole
        // time the pencil is anywhere near the glass, and merely holding the
        // pen while tapping a calculator with the other hand must not keep
        // killing the block. Only an approach over the block itself counts.
        //
        // Deliberately ahead of the penpal / isWriting guards below: this is
        // input arbitration, not a Penpal feature.
        if gesture.state == .began || gesture.state == .changed,
           let active = activeCodeBlock,
           active.frame.insetBy(dx: -24, dy: -24).contains(gesture.location(in: canvas)) {
            setActiveCodeBlock(nil)
        }

        guard penpalEnabled, !renderer.isWriting else {
            renderer.clearReplyGuide()
            return
        }
        switch gesture.state {
        case .began, .changed:
            let point = gesture.location(in: canvas)
            let all = canvas.drawing.strokes
            guard !all.isEmpty else { return }
            let content = all.reduce(CGRect.null) { $0.union($1.renderBounds) }
            // Only hint when the pen is hovering BELOW the work, where a reply
            // would actually go — not when moving across existing writing.
            guard point.y > content.maxY - lineGap,
                  point.y < content.maxY + lineGap * 4 else {
                renderer.clearReplyGuide()
                return
            }
            let baseline = rulesTopInset
                + lineGap * ceil((content.maxY + lineRelativeXHeight * 0.8
                                  - rulesTopInset) / lineGap)
            renderer.showReplyGuide(at: baseline,
                                    from: max(leftMargin, content.minX),
                                    to: bounds.width - 24)
        default:
            renderer.clearReplyGuide()
        }
    }

    @objc private func undoStateChanged() {
        publishUndoRedo()
    }

    private func applySettings() {
        // Runs on every SwiftUI update — only touch UIKit when values changed.
        // .default respects the pen tray's "Draw with Finger" toggle;
        // .anyInput would silently ignore it (finger keeps drawing).
        let policy: PKCanvasViewDrawingPolicy = settings.pencilOnly ? .pencilOnly : .default
        if canvas.drawingPolicy != policy { canvas.drawingPolicy = policy }
        let shapeTouchTypes = settings.pencilOnly
            ? [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
            : [NSNumber(value: UITouch.TouchType.pencil.rawValue),
               NSNumber(value: UITouch.TouchType.direct.rawValue)]
        if shapeHoldObserver?.allowedTouchTypes != shapeTouchTypes {
            shapeHoldObserver?.allowedTouchTypes = shapeTouchTypes
        }
        // Blocks are tap-activated (see setActiveCodeBlock) — their
        // interactivity no longer tracks the pencil-only setting.
        // Match the live renderer color to PencilKit's exact light/dark rendering
        // of `bakedInkColor` so animated strokes are always legible in dark mode
        // and never shift color the instant they bake into the canvas.
        renderer.inkColor = displayInkColor(for: bakedInkColor)
        renderer.speed = 120 + CGFloat(settings.speedLevel) * 55
        renderer.widthScale = 1
        renderer.smoothness = CGFloat(settings.smoothness)
        renderer.writingIndicator = settings.writingIndicator
        if paper.style != settings.paperStyle {
            paper.style = settings.paperStyle
            layoutPaper()   // ruling period may differ per style
        }
        if !settings.passiveHandwritingLearning {
            cancelPassiveHarvest()
        }
    }

    // MARK: - Notes chrome API

    var currentDrawing: PKDrawing { canvas.drawing }
    var currentTypedTexts: [TypedNoteText] { placedTexts }
    var currentReplyInks: [ReplyInk] { placedInks }
    var currentCodeBlocks: [CodeBlock] { codeBlockViews.map(\.block) }

    var canUndo: Bool { canvas.undoManager?.canUndo ?? false }
    var canRedo: Bool { canvas.undoManager?.canRedo ?? false }

    /// Converts old `ReplyInk` sidecars into native PencilKit strokes when a
    /// note opens. Migration is all-or-nothing per reply so a malformed stroke
    /// can never leave a duplicated half-canvas/half-overlay reply.
    private func migrateReplyInks(_ replyInks: [ReplyInk],
                                  into drawing: PKDrawing)
        -> (drawing: PKDrawing, remaining: [ReplyInk], didMigrate: Bool) {
        var drawingStrokes = drawing.strokes
        var remaining: [ReplyInk] = []
        var didMigrate = false

        for ink in replyInks {
            guard !ink.strokes.isEmpty else {
                didMigrate = true
                continue
            }
            let converted = ink.strokes.compactMap { persisted -> PKStroke? in
                let smoothed = HandwritingRenderer.smoothed(
                    persisted.inkStroke, amount: CGFloat(settings.smoothness))
                return Self.pkStroke(from: smoothed,
                                     baseWidth: ink.baseWidth,
                                     color: bakedInkColor)
            }
            guard converted.count == ink.strokes.count else {
                remaining.append(ink)
                continue
            }
            drawingStrokes.append(contentsOf: converted)
            didMigrate = true
        }

        return (PKDrawing(strokes: drawingStrokes), remaining, didMigrate)
    }

    func loadDrawing(_ drawing: PKDrawing,
                     typedTexts: [TypedNoteText] = [],
                     replyInks: [ReplyInk] = [],
                     codeBlocks: [CodeBlock] = [],
                     resetReplyCursor: Bool = true) {
        // A reply that was still animating belongs to the previous note —
        // stop it and drop it so it can't leak onto this one.
        loadGeneration += 1
        cancelPassiveHarvest()
        pendingBake = nil
        pendingBoxStrokes = nil
        bakedUpTo = 0
        brainBusy = false
        onThinkingChange?(false)
        onWritingStateChange?(false)
        onWorkMarked = nil
        actionSnapshot = nil
        actionName = nil
        writingCompletionQueue.removeAll()
        canvas.undoManager?.removeAllActions()
        renderer.cancelWriting()
        renderer.endAnalyzing()
        renderer.cancelMarking()
        renderer.clearAnswerGhost()
        renderer.clearReplyGuide()
        setReadingBanner(false)
        renderer.clearInk()
        dismissIntentChip()
        dismissPromptChip(animated: false, snooze: false)
        snoozedPromptStrokeCount = nil
        idleTimer?.invalidate()
        cancelShapeHold(clearSnapped: true)

        let migration = migrateReplyInks(replyInks, into: drawing)
        suppressChanges = true
        canvas.drawing = migration.drawing
        var migratedFingerprints = Set<StrokeFingerprint>()
        for stroke in migration.drawing.strokes {
            migratedFingerprints.insert(StrokeFingerprint(stroke: stroke))
        }
        excludedStrokeFingerprints = migratedFingerprints
        lastReplyStrokeCount = migration.drawing.strokes.count
        lastObservedStrokeCount = migration.drawing.strokes.count

        typedLabels.forEach { $0.removeFromSuperview() }
        typedLabels.removeAll()
        placedTexts = typedTexts.map { text in
            var saved = text
            saved.fontName = text.fontName ?? settings.replyFontName
            saved.colorHex = text.colorHex ?? (text.isUserMessage ? UIColor.secondaryLabel : settings.replyInkColor()).hexStringIncludingAlpha
            return saved
        }
        var typedBottom: CGFloat = 0
        for text in placedTexts {
            let label = makeTypedLabel(text: text.text,
                                       origin: CGPoint(x: text.x, y: text.y),
                                       xHeight: text.xHeight,
                                       maxX: text.maxX,
                                       color: displayTypedColor(from: text.colorHex,
                                                                isUserMessage: text.isUserMessage),
                                       fontName: text.fontName)
            canvas.addSubview(label)
            typedLabels.append(label)
            typedBottom = max(typedBottom, label.frame.maxY)
        }

        if placedTexts != typedTexts { onTypedTextsChange?(placedTexts) }

        // Only malformed legacy replies remain overlays; successfully
        // converted replies now live in `canvas.drawing`.
        placedInks = migration.remaining
        var replyBottom: CGFloat = 0
        for ink in migration.remaining {
            renderer.drawStatic(ink.strokes.map(\.inkStroke), baseWidth: ink.baseWidth)
            replyBottom = max(replyBottom, ink.bottomY)
        }

        // Rebuild embedded code blocks behind the ink. A note switch always
        // drops edit mode — blocks belong to the note being loaded.
        codeBlockViews.forEach { $0.removeFromSuperview() }
        codeBlockViews.removeAll()
        // Never let a stale ref to the previous note's active block survive —
        // it would keep the canvas redirecting touches into a dead block.
        activeCodeBlock = nil
        canvas.activeBlock = nil
        editingBlock = nil
        isPageEditMode = false
        canvas.drawingGestureRecognizer.isEnabled = true
        var blockBottom: CGFloat = 0
        for block in codeBlocks {
            let view = makeCodeBlockView(block)
            canvas.addSubview(view)
            codeBlockViews.append(view)
            blockBottom = max(blockBottom, block.frame.maxY)
        }
        // One pass, so saved blocks keep their stored order under the ink
        // (inserting each one directly above the paper would reverse them).
        restackCodeBlocks()
        persistedBlockSnapshot = codeBlocks

        if resetReplyCursor {
            let inkBottom = canvas.drawing.strokes.map { $0.renderBounds.maxY }.max() ?? 0
            lastReplyBottom = max(inkBottom, max(typedBottom, replyBottom))
            if lastReplyBottom > 0 { lastReplyBottom += lineGap }
        }
        // PKDrawing().bounds is CGRect.null for an empty drawing, whose maxY
        // is +inf — that would poison contentHeight (infinite layer sizes,
        // broken canvas). Only trust bounds when there are strokes.
        let inkMaxY = canvas.drawing.strokes.isEmpty ? 0 : canvas.drawing.bounds.maxY
        contentHeight = max(bounds.height, inkMaxY + lineGap * 4,
                            typedBottom + lineGap * 4, replyBottom + lineGap * 4,
                            blockBottom + lineGap * 4,
                            lastReplyBottom + lineGap * 4)
        updateContentLayout()
        suppressChanges = false
        if migration.didMigrate {
            onDrawingChange?(canvas.drawing)
            onReplyInksChange?(placedInks)
        }
        publishUndoRedo()
    }

    func setTool(_ tool: PKTool) {
        canvas.tool = tool
    }

    func setRulerActive(_ active: Bool) {
        canvas.isRulerActive = active
    }

    func setDrawingInteractionEnabled(_ enabled: Bool) {
        canvas.isUserInteractionEnabled = enabled
    }

    func teardown() {
        loadGeneration += 1
        cancelPassiveHarvest()
        idleTimer?.invalidate()
        idleTimer = nil
        holdTimer?.invalidate()
        holdTimer = nil
        holdSnapExpiryWork?.cancel()
        holdSnapExpiryWork = nil
        readingBannerTask?.cancel()
        readingBannerTask = nil
        pendingBake = nil
        pendingBoxStrokes = nil
        actionSnapshot = nil
        actionName = nil
        writingCompletionQueue.removeAll()
        onWorkMarked = nil
        renderer.cancelWriting()
        renderer.endAnalyzing()
        renderer.cancelMarking()
        renderer.clearAnswerGhost()
        renderer.clearReplyGuide()
        dismissIntentChip()
        dismissPromptChip(animated: false, snooze: false)
        if isToolPickerInitialized {
            toolPicker.setVisible(false, forFirstResponder: canvas)
            toolPicker.removeObserver(canvas)
            toolPicker.removeObserver(self)
        }
        NotificationCenter.default.removeObserver(self)
        if let handProfileObserver {
            NotificationCenter.default.removeObserver(handProfileObserver)
            self.handProfileObserver = nil
        }
        canvas.undoManager?.removeAllActions(withTarget: self)
        codeBlockViews.forEach { $0.removeFromSuperview() }
        codeBlockViews.removeAll()
    }

    private var isToolPickerInitialized = false

    // MARK: Native tool picker (the real Apple Notes pen tray)

    private lazy var toolPicker: PKToolPicker = {
        isToolPickerInitialized = true
        let picker = PKToolPicker()
        picker.addObserver(canvas)
        picker.addObserver(self)
        return picker
    }()

    override var canBecomeFirstResponder: Bool { true }

    /// Shows / hides the system PKToolPicker floating palette, exactly like Notes.
    func setToolsVisible(_ visible: Bool) {
        toolPicker.setVisible(visible, forFirstResponder: canvas)
        if visible {
            canvas.becomeFirstResponder()
            syncActiveToolColor()
        } else {
            canvas.resignFirstResponder()
        }
    }

    var isToolPickerVisible: Bool { toolPicker.isVisible }

    /// Mirrors the color of whatever tool the user currently has selected in
    /// the system pen tray into `settings.activeToolColor`, so the "Active"
    /// ink swatch (write replies in whatever color I'm writing with) tracks
    /// it live instead of needing a manual color match.
    func toolPickerSelectedToolDidChange(_ toolPicker: PKToolPicker) {
        syncActiveToolColor()
    }

    private func syncActiveToolColor() {
        if let inkingItem = toolPicker.selectedToolItem as? PKToolPickerInkingItem {
            settings.activeToolColor = inkingItem.inkingTool.color
        }
    }

    @objc private func handleTwoFingerUndoTap(_ g: UITapGestureRecognizer) {
        guard g.state == .ended, !isPageEditMode else { return }
        undo(showFeedback: true)
    }

    @objc private func handleThreeFingerRedoTap(_ g: UITapGestureRecognizer) {
        guard g.state == .ended, !isPageEditMode else { return }
        redo(showFeedback: true)
    }

    @objc private func handleThreeFingerUndoSwipe(_ g: UISwipeGestureRecognizer) {
        guard g.state == .ended, !isPageEditMode else { return }
        undo(showFeedback: true)
    }

    @objc private func handleThreeFingerRedoSwipe(_ g: UISwipeGestureRecognizer) {
        guard g.state == .ended, !isPageEditMode else { return }
        redo(showFeedback: true)
    }

    func undo(showFeedback: Bool = false) {
        idleTimer?.invalidate()
        cancelPassiveHarvest()
        dismissIntentChip()
        dismissPromptChip(animated: false, snooze: false)
        dismissAnswerPreviewIfNeeded()
        if renderer.isWriting {
            completePendingReplyInstantly()
        }
        guard let manager = canvas.undoManager, manager.canUndo else {
            if showFeedback {
                onGestureFeedback?(GestureFeedback(
                    icon: "arrow.uturn.backward",
                    message: "Nothing to undo",
                    didPerform: false
                ))
            }
            return
        }
        let actionName = manager.undoActionName.trimmingCharacters(in: .whitespacesAndNewlines)
        manager.undo()
        pruneExcludedFingerprints(keeping: canvas.drawing.strokes)
        lastObservedStrokeCount = canvas.drawing.strokes.count
        lastReplyStrokeCount = min(lastReplyStrokeCount, canvas.drawing.strokes.count)
        publishPendingInk()
        publishUndoRedo()
        onDrawingChange?(canvas.drawing)
        TourEventBus.shared.emit(.undoPerformed)
        if showFeedback {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            let label = actionName.isEmpty ? "Undo" : "Undid \(actionName)"
            onGestureFeedback?(GestureFeedback(
                icon: "arrow.uturn.backward",
                message: label,
                didPerform: true
            ))
        }
    }

    func redo(showFeedback: Bool = false) {
        idleTimer?.invalidate()
        cancelPassiveHarvest()
        dismissIntentChip()
        dismissPromptChip(animated: false, snooze: false)
        dismissAnswerPreviewIfNeeded()
        guard let manager = canvas.undoManager, manager.canRedo else {
            if showFeedback {
                onGestureFeedback?(GestureFeedback(
                    icon: "arrow.uturn.forward",
                    message: "Nothing to redo",
                    didPerform: false
                ))
            }
            return
        }
        let actionName = manager.redoActionName.trimmingCharacters(in: .whitespacesAndNewlines)
        manager.redo()
        pruneExcludedFingerprints(keeping: canvas.drawing.strokes)
        lastObservedStrokeCount = canvas.drawing.strokes.count
        lastReplyStrokeCount = min(lastReplyStrokeCount, canvas.drawing.strokes.count)
        publishPendingInk()
        publishUndoRedo()
        onDrawingChange?(canvas.drawing)
        if showFeedback {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            let label = actionName.isEmpty ? "Redo" : "Redid \(actionName)"
            onGestureFeedback?(GestureFeedback(
                icon: "arrow.uturn.forward",
                message: label,
                didPerform: true
            ))
        }
    }

    func clearDrawing() {
        loadGeneration += 1
        cancelPassiveHarvest()
        excludedStrokeFingerprints.removeAll()
        pendingBake = nil
        pendingBoxStrokes = nil
        bakedUpTo = 0
        brainBusy = false
        onThinkingChange?(false)
        onWritingStateChange?(false)
        onWorkMarked = nil
        actionSnapshot = nil
        actionName = nil
        writingCompletionQueue.removeAll()
        canvas.undoManager?.removeAllActions()
        renderer.cancelWriting()
        renderer.endAnalyzing()
        renderer.cancelMarking()
        renderer.clearAnswerGhost()
        renderer.clearReplyGuide()
        setReadingBanner(false)
        renderer.clearInk()
        dismissIntentChip()
        dismissPromptChip(animated: false, snooze: false)
        snoozedPromptStrokeCount = nil
        idleTimer?.invalidate()
        cancelShapeHold(clearSnapped: true)
        suppressChanges = true
        canvas.drawing = PKDrawing()
        lastReplyStrokeCount = 0
        lastObservedStrokeCount = 0
        lastReplyBottom = 0
        typedLabels.forEach { $0.removeFromSuperview() }
        typedLabels.removeAll()
        placedTexts.removeAll()
        placedInks.removeAll()
        suppressChanges = false
        onDrawingChange?(canvas.drawing)
        onTypedTextsChange?(placedTexts)
        onReplyInksChange?(placedInks)
        publishUndoRedo()
    }

    /// Entering Penpal mode must not consume handwriting created while it was
    /// off. Stop any old scan so that pending ink waits for an explicit Ask;
    /// the next new stroke re-arms the gesture scan normally.
    func prepareForPenpalActivation() {
        idleTimer?.invalidate()
        dismissPromptChip(animated: false, snooze: false)
        publishPendingInk()
    }

    /// Dismisses any floating in-place prompt chip (e.g. on mode change or
    /// when turning Penpal mode off).
    func dismissPromptChip(animated: Bool = true, snooze: Bool = false) {
        if snooze {
            snoozedPromptStrokeCount = canvas.drawing.strokes.count
        }
        guard let chip = promptChip else { return }
        promptChip = nil
        chip.dismiss(animated: animated, userInitiated: false)
    }

    private func publishPendingInk() {
        let hasPending = canvas.drawing.strokes.count > lastReplyStrokeCount
        if hasPending != lastPublishedPendingInk {
            lastPublishedPendingInk = hasPending
            onPendingInkChange?(hasPending)
        }
    }

    /// Enforces Cloud AI consent and the free daily or purchased credit balance
    /// for Studio tools. Ordinary Penpal writing (`.writing`) stays free.
    private func readyForCloudRequest(
        feature: PenpalCloudFeature,
        retry: @escaping () -> Void
    ) -> Bool {
        if !settings.aiCloudConsentGranted {
            withCloudAIConsent(allowed: retry)
            return false
        }
        if !PenpalStore.shared.canUse(feature) {
            withPaywallAccess(feature: feature, allowed: retry)
            return false
        }
        PenpalStore.shared.recordUse(of: feature)
        return true
    }

    private func withPaywallAccess(
        feature: PenpalCloudFeature = .interactive,
        allowed: @escaping () -> Void
    ) {
        let store = PenpalStore.shared
        if store.remainingFreeStudioToday == 0,
           store.creditBalance < feature.creditCost {
            onStatus?("This tool uses \(feature.creditCost) Studio credits; you have \(store.creditBalance). Add a credit pack to continue.")
        }
        guard let request = onPaywallRequest else {
            abandonPendingBox()
            setReadingBanner(false)
            onStatus?("You’ve used today’s free Studio creations. Add credits to continue now, or return tomorrow for two more free uses.")
            return
        }
        let gen = loadGeneration
        request { [weak self] unlocked in
            guard let self, self.loadGeneration == gen else { return }
            if unlocked && PenpalStore.shared.canUse(feature) {
                allowed()
            } else {
                self.abandonPendingBox()
                self.setReadingBanner(false)
            }
        }
    }

    /// Runs `allowed` immediately when Cloud AI is already consented, or
    /// requests explicit third-party AI consent before any network upload.
    private func withCloudAIConsent(
        onDeclined: (() -> Void)? = nil,
        allowed: @escaping () -> Void
    ) {
        if settings.aiCloudConsentGranted {
            allowed()
            return
        }
        guard let request = onCloudAIConsentRequest else {
            abandonPendingBox()
            setReadingBanner(false)
            onDeclined?()
            return
        }
        let gen = loadGeneration
        request { [weak self] granted in
            guard let self, self.loadGeneration == gen else { return }
            if granted && self.settings.isCloudAIAuthorized {
                allowed()
            } else {
                self.abandonPendingBox()
                self.setReadingBanner(false)
                onDeclined?()
            }
        }
    }

    private func publishUndoRedo() {
        onUndoRedoChange?(canUndo, canRedo)
    }

    // MARK: - Writing AI ink into the canvas

    /// How many of the pending reply's strokes are already committed into
    /// `canvas.drawing`.
    private var bakedUpTo = 0

    // MARK: - Streamed solving (PEN-28)

    /// Solves with the answer forming visibly, then inks it once checked.
    ///
    /// The draft is rendered into the SAME ghost layer the live preview uses
    /// (PEN-11), which is what makes streaming safe on paper: the user sees
    /// the working appear immediately, but nothing is committed until the
    /// referee has approved it. If the draft is rejected, the ghost is simply
    /// replaced — there is never a wrong answer inked and then crossed out.
    func solveStreaming(_ expression: String, placement: ReplyPlacement,
                        sourceStrokes: [PKStroke]) {
        guard settings.useBrain else {
            onStatus?("Solving this needs the brain — enable it in Settings → Behavior.")
            return
        }
        guard readyForCloudRequest(feature: .writing, retry: { [weak self] in
            self?.solveStreaming(expression, placement: placement, sourceStrokes: sourceStrokes)
        }) else { return }
        let store = ConversationStore.shared
        let history = store.historyForAPI()
        onThinkingChange?(true)
        onStatus?("")
        let gen = loadGeneration

        Task { @MainActor in
            var lastDraft = ""
            do {
                let stream = PenpalAPI.streamSolve(
                    message: expression, history: history,
                    baseURL: settings.apiBaseURL,
                    mathDetail: settings.mathDetail)

                for try await event in stream {
                    guard self.loadGeneration == gen else { return }
                    switch event {
                    case .draft(let text):
                        lastDraft = text
                        self.showDraftGhost(text, placement: placement,
                                            sourceStrokes: sourceStrokes)

                    case .final(let text), .corrected(let text):
                        self.renderer.clearAnswerGhost()
                        self.onThinkingChange?(false)
                        store.append(role: "user", content: expression)
                        store.append(role: "assistant", content: text)
                        self.renderReply(text, placement: placement,
                                         celebrate: true,
                                         matchStrokes: sourceStrokes,
                                         purpose: .math)
                        return

                    case .failed(let message):
                        self.renderer.clearAnswerGhost()
                        self.onThinkingChange?(false)
                        self.onStatus?(message)
                        return
                    }
                }
                guard self.loadGeneration == gen else { return }
                // Stream ended without a verdict — never ink an unchecked
                // draft, but don't silently lose the work either.
                self.renderer.clearAnswerGhost()
                self.onThinkingChange?(false)
                if !lastDraft.isEmpty {
                    self.onStatus?("I lost my connection partway through. Ask again and I'll redo it.")
                }
            } catch {
                guard self.loadGeneration == gen else { return }
                self.renderer.clearAnswerGhost()
                self.onThinkingChange?(false)
                self.onStatus?(PenpalError.message(for: error))
            }
        }
    }

    /// Lays the partial solution out as ghost ink.
    private func showDraftGhost(_ text: String, placement: ReplyPlacement,
                                sourceStrokes: [PKStroke]) {
        guard !text.isEmpty else { return }
        let sequence = StrokeFont.layoutSequence(
            text: text,
            origin: placement.origin,
            xHeight: placement.xHeight,
            maxX: placement.maxX,
            lineGap: lineGap,
            maxY: placement.maxY,
            messiness: messiness * 0.5,
            useUserHand: true,
            settings: settings,
            allowSynthesis: false,
            flowMode: .strict)
        guard !sequence.strokes.isEmpty else { return }
        let matched = Self.sampleUserInk(from: sourceStrokes)
        renderer.inkColor = displayInkColor(for: settings.replyInkColor(matching: matched?.color))
        renderer.showAnswerGhost(
            sequence.strokes,
            baseWidth: matched.map { max(1.2, $0.width * 0.9) }
                ?? max(1.2, placement.xHeight * 0.1))
    }

    // MARK: - Graphing (PEN-17)

    /// Draws a graph of `body` below the user's work, in ink.
    ///
    /// Rendered through the same stroke pipeline as handwriting — same pen,
    /// same slight imprecision — because a crisp vector chart would look
    /// pasted in and break the paper illusion. Fully on-device: plotting is
    /// interactive, and a network round trip would make it feel like a
    /// document loading rather than someone sketching.
    @discardableResult
    func drawGraph(of body: String) -> Bool {
        let all = canvas.drawing.strokes
        let content = all.reduce(CGRect.null) { $0.union($1.renderBounds) }
        let top = content.isNull ? rulesTopInset + lineGap
                                 : max(lastReplyBottom, content.maxY) + lineGap
        let size = max(0, min(bounds.width - leftMargin - 40, 360))
        let visibleHeight = max(180, bounds.height - bottomChromeInset - 80)
        let graphHeight = max(0, min(size * 0.75, max(160, visibleHeight * 0.65)))
        let frame = CGRect(x: leftMargin, y: top, width: size, height: graphHeight)

        ensureRoom(below: frame.maxY + lineGap * 2)
        guard let plot = GraphPlotter.plot(body, in: frame) else {
            onStatus?("I couldn't plot that one — try something like \"y = x^2\".")
            return false
        }

        let baseWidth = max(1.2, lineRelativeXHeight * 0.09
                            * CGFloat(settings.penWidthScale))
        renderer.inkColor = displayInkColor(for: bakedInkColor)
        beginUndoableAction("Draw Graph")          // PEN-14
        onWritingStateChange?(true)
        scrollToReveal(frame.minY)

        let strokes = plot.strokes
        dissolvePendingBoxIfNeeded()
        renderer.write(
            strokes,
            baseWidth: baseWidth,
            targetDuration: settings.replyWritingDuration,
            onStrokeFinished: { [weak self] i in
            guard let self, i < strokes.count else { return }
            self.bakeStroke(strokes[i], baseWidth: baseWidth, color: self.bakedInkColor)
        }) { [weak self] in
            guard let self else { return }
            self.lastReplyBottom = frame.maxY
            self.endUndoableAction()               // PEN-14
            self.onWritingStateChange?(false)
            self.publishUndoRedo()
            self.flushWritingCompletions()         // PEN-09
        }
        // PEN-32 — the curve is invisible to VoiceOver, so say what it is.
        publishForVoiceOver("Graph of y = \(body)", isAnswer: false)
        return true
    }

    // MARK: - Illustrator (PEN-36)

    /// Traces an ordered line-art plan through the handwriting renderer and
    /// bakes every path into PencilKit. The whole sketch is one undo action.
    @discardableResult
    private func drawIllustration(_ illustration: PenpalAPI.Illustration) -> Bool {
        guard let planned = illustration.strokes, !planned.isEmpty else {
            onStatus?("I couldn't find any lines to draw.")
            return false
        }

        let all = canvas.drawing.strokes
        let content = all.reduce(CGRect.null) { $0.union($1.renderBounds) }
        let top = content.isNull ? rulesTopInset + lineGap
                                 : max(lastReplyBottom, content.maxY) + lineGap
        let maxWidth = max(0, bounds.width - leftMargin - 24)
        let frame = IllustrationPlotter.drawingFrame(
            origin: CGPoint(x: leftMargin, y: top),
            maxWidth: maxWidth,
            aspectRatio: CGFloat(illustration.aspect_ratio ?? 1)
        )
        let baseWidth = max(1.2, lineRelativeXHeight * 0.09
                            * CGFloat(settings.penWidthScale))
        let strokes = IllustrationPlotter.strokes(
            from: planned,
            in: frame,
            baseWidth: baseWidth
        )
        guard !strokes.isEmpty else {
            onStatus?("I couldn't turn that sketch into drawable lines.")
            return false
        }

        ensureRoom(below: frame.maxY + lineGap * 2)
        renderer.inkColor = displayInkColor(for: bakedInkColor)
        beginUndoableAction("Draw Illustration")
        onWritingStateChange?(true)
        scrollToReveal(frame.minY)

        dissolvePendingBoxIfNeeded()
        renderer.write(
            strokes,
            baseWidth: baseWidth,
            targetDuration: settings.replyWritingDuration,
            onStrokeFinished: { [weak self] i in
            guard let self, i < strokes.count else { return }
            if !self.bakeStroke(strokes[i], baseWidth: baseWidth,
                                color: self.bakedInkColor) {
                self.renderer.drawStatic([strokes[i]], baseWidth: baseWidth)
            }
        }) { [weak self] in
            guard let self else { return }
            self.lastReplyBottom = frame.maxY
            self.endUndoableAction()
            self.onWritingStateChange?(false)
            self.publishUndoRedo()
            self.flushWritingCompletions()
        }
        publishForVoiceOver(
            "Drawing \(illustration.label ?? "an illustration")",
            isAnswer: false
        )
        return true
    }

    /// Goal B — trace a user-given image. In Illustrator mode a chosen photo is
    /// sent to the server's pure-CV tracer (no model call, so the photo never
    /// reaches Gemini) and revealed by the very same `drawIllustration`, so a
    /// traced image reads as the same hand as a generated sketch.
    func traceExternalPhoto(_ rawImage: UIImage) {
        idleTimer?.invalidate()
        guard !brainBusy, !renderer.isWriting, pendingBake == nil else {
            onStatus?("Wait for the current drawing to finish.")
            return
        }
        guard settings.useBrain else {
            onStatus?("Tracing needs the brain server — enable it in Settings → Behavior.")
            return
        }
        guard readyForCloudRequest(feature: .photoTracing, retry: { [weak self] in
            self?.traceExternalPhoto(rawImage)
        }) else { return }

        let image = Self.normalizedUp(rawImage)
        guard let jpegData = Self.visionJPEGData(image) else {
            onStatus?("Couldn't prepare that photo.")
            return
        }

        brainBusy = true
        onThinkingChange?(true)
        onWritingStateChange?(true)
        onStatus?("")
        let gen = loadGeneration

        Task { @MainActor in
            let store = ConversationStore.shared
            do {
                let illustration = try await PenpalAPI.traceImage(
                    imageData: jpegData,
                    label: "your image",
                    quality: self.settings.illustratorQuality,
                    baseURL: self.settings.apiBaseURL
                )
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                self.onThinkingChange?(false)
                store.append(role: "user", content: "(image to trace)")

                if illustration.isRefusal {
                    let refusal = illustration.message
                        ?? "I couldn't find clean lines to trace in that image."
                    store.append(role: "assistant", content: refusal)
                    self.onWritingStateChange?(false)
                    self.onStatus?(refusal)
                    return
                }

                store.append(role: "assistant",
                             content: "I traced \(illustration.label ?? "your image").")
                self.onStatus?("")
                if !self.drawIllustration(illustration) {
                    self.onWritingStateChange?(false)
                }
            } catch {
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                self.onThinkingChange?(false)
                self.onWritingStateChange?(false)
                self.onStatus?(PenpalError.message(for: error))
            }
        }
    }

    // MARK: - Live answer preview (PEN-11)

    /// Shows the on-device answer ghosted just past the user's "=", before
    /// they lift or pause. Lifting commits it through the normal Solve path;
    /// writing on dismisses it.
    ///
    /// Only fires when the expression is unambiguous locally — the aim is a
    /// preview that is right or absent, never a guess flickering under the
    /// pen. A wrong preview would be worse than none: the user reads it,
    /// believes it, and moves on.
    private func previewAnswer(answer: String, placement: ReplyPlacement,
                               sourceStrokes: [PKStroke]) {
        // No `useBrain` check on purpose: the preview is computed entirely
        // on device, so it works with the brain switched off or offline.
        guard !renderer.isWriting, !answer.isEmpty else {
            renderer.clearAnswerGhost()
            return
        }

        let inline = inlineAnswerPlacement(answer: answer, from: placement,
                                           sourceStrokes: sourceStrokes)
        let matched = Self.sampleUserInk(from: sourceStrokes)
        let baseWidth = matched.map { max(1.2, $0.width * 0.9) }
            ?? max(1.2, inline.xHeight * 0.1)
        let sequence = StrokeFont.layoutSequence(
            text: answer,
            origin: inline.origin,
            xHeight: inline.xHeight,
            maxX: inline.maxX,
            lineGap: lineGap,
            maxY: inline.maxY,
            messiness: messiness * 0.5,
            useUserHand: true,
            settings: settings,
            allowSynthesis: false,
            flowMode: .strict)          // math is never synthesised
        guard !sequence.strokes.isEmpty else { return }
        renderer.inkColor = displayInkColor(for: settings.replyInkColor(matching: matched?.color))
        renderer.showAnswerGhost(sequence.strokes, baseWidth: baseWidth)
    }

    /// Any new ink means the user kept writing — the preview is stale.
    private func dismissAnswerPreviewIfNeeded() {
        guard renderer.isShowingAnswerGhost else { return }
        renderer.clearAnswerGhost()
    }

    // MARK: - Layout (PEN-10)

    /// Width the reply's LONGEST line will occupy, in points.
    ///
    /// Measured with the same `StrokeFont` metrics the renderer will use, so
    /// the space the placer reserves matches the space the ink takes. A reply
    /// wraps at line breaks, so only the widest line matters — estimating from
    /// total character count would make every multi-line answer look enormous
    /// and push it needlessly down the page.
    static func estimatedWidth(of text: String, xHeight: CGFloat) -> CGFloat {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let widest = lines.reduce(CGFloat(0)) { longest, line in
            max(longest, StrokeFont.wordWidth(line, size: xHeight))
        }
        return max(xHeight * 2, widest)
    }

    // MARK: - Choreography (PEN-09)

    /// Runs `body` once the pen has finished whatever it is currently writing.
    ///
    /// Perceived intelligence lives almost entirely in pacing: the same wait
    /// reads as attentive or broken depending on what fills it. Sequencing on
    /// the renderer's real state — rather than on a guessed delay — is what
    /// keeps that pacing honest when an answer runs long.
    private func afterWriting(_ body: @escaping () -> Void) {
        guard renderer.isWriting || pendingBake != nil else { body(); return }
        writingCompletionQueue.append(body)
    }

    private var writingCompletionQueue: [() -> Void] = []

    /// Drains anything waiting on the pen. Called when writing finishes.
    private func flushWritingCompletions() {
        guard !writingCompletionQueue.isEmpty else { return }
        let waiting = writingCompletionQueue
        writingCompletionQueue.removeAll()
        waiting.forEach { $0() }
    }

    // MARK: - Intent-aware undo (PEN-14)
    //
    // PencilKit undoes STROKES. That is right for the user's own drawing and
    // wrong for everything Penpal does: a written reply is fifty strokes, so
    // undoing it meant fifty taps, and programmatic edits (dissolving a box,
    // deleting struck-through ink) went onto the canvas without registering
    // at all — they simply could not be undone.
    //
    // Now every Penpal-initiated change is wrapped as ONE named action that
    // restores the exact drawing that preceded it. One undo = one thing the
    // user would describe as one thing. This is also what makes the
    // strike-through gesture safe to ship: a mis-detected delete is always a
    // single undo away.

    /// Snapshot taken when an action opens; nil when none is in progress.
    private var actionSnapshot: PKDrawing?
    private var actionName: String?

    /// Wraps a Penpal-initiated change so it undoes as a single step.
    func performUndoable(_ name: String, _ body: () -> Void) {
        beginUndoableAction(name)
        body()
        endUndoableAction()
    }

    func beginUndoableAction(_ name: String) {
        // Nested actions keep the OUTERMOST snapshot: writing a reply bakes
        // many strokes, and the user means "undo the reply", not "undo the
        // last stroke of the reply".
        guard actionSnapshot == nil else { return }
        actionSnapshot = canvas.drawing
        actionName = name
    }

    func endUndoableAction() {
        guard let before = actionSnapshot, let name = actionName else { return }
        actionSnapshot = nil
        actionName = nil
        let after = canvas.drawing
        guard before.strokes.count != after.strokes.count
                || before.bounds != after.bounds else { return }
        registerUndo(name: name, restoring: before, redoing: after)
    }

    private func registerUndo(name: String, restoring before: PKDrawing,
                              redoing after: PKDrawing) {
        guard let manager = canvas.undoManager else { return }
        manager.registerUndo(withTarget: self) { view in
            // Registering the inverse from inside the undo makes redo work
            // for free, and keeps the pair symmetric however deep the stack.
            view.applyDrawing(before)
            view.registerUndo(name: name, restoring: after, redoing: before)
        }
        manager.setActionName(name)
        publishUndoRedo()
    }

    /// Replaces the drawing without re-entering the reply pipeline.
    private func applyDrawing(_ drawing: PKDrawing) {
        cancelPassiveHarvest()
        suppressChanges = true
        canvas.drawing = drawing
        var drawingFingerprints = Set<StrokeFingerprint>()
        for stroke in drawing.strokes {
            drawingFingerprints.insert(StrokeFingerprint(stroke: stroke))
        }
        excludedStrokeFingerprints = drawingFingerprints
        suppressChanges = false
        lastObservedStrokeCount = drawing.strokes.count
        lastReplyStrokeCount = min(lastReplyStrokeCount, drawing.strokes.count)
        onDrawingChange?(drawing)
        publishUndoRedo()
    }

    /// Commits one reply stroke into the canvas drawing as a real PKStroke —
    /// erasable, lassoable, undoable, shared and saved exactly like the
    /// user's own ink. Called stroke-by-stroke as the animation finishes each
    /// one, so the pen appears to write directly onto the page.
    /// Returns false when the stroke could not be converted — the CALLER must
    /// then keep the ink visible another way (the animation layer is removed
    /// the moment this returns, so a silent false meant vanishing ink).
    @discardableResult
    private func bakeStroke(_ raw: InkStroke, baseWidth: CGFloat, color: UIColor) -> Bool {
        let smoothed = HandwritingRenderer.smoothed(raw, amount: CGFloat(settings.smoothness))
        guard let pk = Self.pkStroke(from: smoothed, baseWidth: baseWidth, color: color) else { return false }
        excludedStrokeFingerprints.insert(StrokeFingerprint(stroke: pk))
        suppressChanges = true
        var drawing = canvas.drawing
        // Insert at the reply baseline so strokes the user draws while the AI
        // is writing stay after it — they remain "new, unanswered input".
        let at = min(lastReplyStrokeCount, drawing.strokes.count)
        drawing.strokes.insert(pk, at: at)
        canvas.drawing = drawing
        lastReplyStrokeCount += 1
        lastObservedStrokeCount = drawing.strokes.count
        suppressChanges = false
        onDrawingChange?(canvas.drawing)   // debounced persistence
        return true
    }

    /// Tip width + ink color from the user's expression (Pencil tip size along
    /// the path). Character height is measured separately via `measureUserHand`.
    private static func sampleUserInk(from strokes: [PKStroke])
        -> (width: CGFloat, color: UIColor, adaptive: AdaptiveWritingStyle?)? {
        guard !strokes.isEmpty else { return nil }
        let line = strokes.reduce(CGRect.null) { $0.union($1.renderBounds) }
        let hand = InkAnalyzer.measureUserHand(from: strokes, fallbackLine: line,
                                               fallbackXHeight: 16)
        // Match the user's pen colour — but ONLY if that colour can actually
        // be seen on paper. This samples the LAST stroke, which may be a
        // highlighter (translucent), an eraser artefact, or a near-white pen;
        // copying it wrote the reply in invisible ink. Companion replies pass
        // no match strokes at all, so they always used the settings colour —
        // which is why this only ever showed up in Mathematician mode, where
        // the user's own expression ink is the match source.
        let rawColor = strokes.last?.ink.color ?? .label
        let color = rawColor.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        let adaptive = HandwritingSettings.shared.sizeMode == .adaptive
            ? AdaptiveWritingStyle.measure(strokes, fallbackXHeight: hand.xHeight) : nil
        guard Self.isLegibleOnPaper(color) else { return (hand.tipWidth, .label, adaptive) }
        return (hand.tipWidth, color, adaptive)
    }

    /// Whether ink of this colour would actually be visible on the page:
    /// solid enough to see, and not so pale it disappears into the paper.
    private static func isLegibleOnPaper(_ color: UIColor) -> Bool {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return false }
        guard a >= 0.55 else { return false }               // highlighter / faded
        let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        return luminance <= 0.82                            // near-white on cream
    }

    /// PencilKit stores stroke colors as light-mode authored and auto-adjusts
    /// them in dark mode; resolving here keeps the color stable across saves.
    private var bakedInkColor: UIColor {
        settings.replyInkColor()
    }

    /// Finishes an in-flight reply instantly: remaining strokes are committed
    /// to the canvas in one go. Used when the user starts writing over it or
    /// the note is being flushed/switched.
    private func completePendingReplyInstantly() {
        guard let pending = pendingBake else {
            if renderer.isWriting {
                renderer.cancelWriting()
                renderer.widthScale = 1
                endUndoableAction()
                onWritingStateChange?(false)
                flushWritingCompletions()
            }
            return
        }
        pendingBake = nil
        renderer.abandonCurrentWrite()
        renderer.widthScale = 1
        beginUndoableAction("Penpal Reply")
        dissolvePendingBoxIfNeeded()
        if bakedUpTo < pending.strokes.count {
            for stroke in pending.strokes[bakedUpTo...] {
                if !bakeStroke(stroke, baseWidth: pending.baseWidth,
                               color: pending.color) {
                    // Keep failed bakes visible — see renderReply.
                    renderer.drawStatic([stroke], baseWidth: pending.baseWidth)
                }
            }
        }
        bakedUpTo = 0
        lastReplyBottom = max(lastReplyBottom, pending.bottomY)
        endUndoableAction()
        onWritingStateChange?(false)
        publishUndoRedo()
        flushWritingCompletions()
    }

    private static func pkStroke(from stroke: InkStroke,
                                 baseWidth: CGFloat, color: UIColor) -> PKStroke? {
        ReplyInkStyle.pencilStroke(from: stroke, baseWidth: baseWidth, color: color)
    }

    /// If a reply is mid-animation, finish + persist it instantly.
    /// Called before the note is flushed/switched so nothing is lost.
    func finalizePendingWriting() {
        completePendingReplyInstantly()
    }

    // MARK: - Deleting Penpal content

    /// Removes every Penpal reply and typed message from this page.
    func clearPenpalContent() {
        completePendingReplyInstantly()
        renderer.clearInk()
        typedLabels.forEach { $0.removeFromSuperview() }
        typedLabels.removeAll()
        let hadTexts = !placedTexts.isEmpty
        let hadInks = !placedInks.isEmpty
        placedTexts.removeAll()
        placedInks.removeAll()
        if hadTexts { onTypedTextsChange?(placedTexts) }
        if hadInks { onReplyInksChange?(placedInks) }
    }

    @objc private func handleInkLongPress(_ gr: UILongPressGestureRecognizer) {
        guard gr.state == .began else { return }
        let pt = gr.location(in: canvas)

        // Long-press a code block → open THAT block in Arrange mode
        // (move/resize/edit), leaving the rest of the page live. The page-wide
        // Arrange button remains the way to arrange everything at once.
        if !isPageEditMode,
           let target = codeBlockViews.last(where: { !$0.isHidden && $0.frame.contains(pt) }) {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            setEditingBlock(target)
            return
        }

        pendingHit = penpalHit(at: pt)
        guard pendingHit != nil else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let config = UIEditMenuConfiguration(identifier: nil, sourcePoint: pt)
        editMenu?.presentEditMenu(with: config)
    }

    private func penpalHit(at pt: CGPoint) -> PenpalHit? {
        // Typed labels first (they sit above the ink), newest first.
        for (i, label) in typedLabels.enumerated().reversed()
        where label.frame.insetBy(dx: -8, dy: -8).contains(pt) {
            return .typed(i)
        }
        for ink in placedInks.reversed()
        where ink.boundingRect.insetBy(dx: -14, dy: -14).contains(pt) {
            return .reply(ink.id)
        }
        return nil
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction,
                             menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard let hit = pendingHit else { return nil }
        let title: String
        switch hit {
        case .reply:
            title = "Delete Penpal Reply"
        case .typed(let i):
            title = placedTexts.indices.contains(i) && placedTexts[i].isUserMessage
                ? "Delete Message" : "Delete Penpal Reply"
        }
        let delete = UIAction(title: title,
                              image: UIImage(systemName: "trash"),
                              attributes: .destructive) { [weak self] _ in
            self?.deletePendingHit()
        }
        return UIMenu(children: [delete])
    }

    private func deletePendingHit() {
        guard let hit = pendingHit else { return }
        pendingHit = nil
        switch hit {
        case .reply(let id):
            completePendingReplyInstantly()
            placedInks.removeAll { $0.id == id }
            redrawPersistedReplyInk()
            onReplyInksChange?(placedInks)
        case .typed(let i):
            guard typedLabels.indices.contains(i), placedTexts.indices.contains(i) else { return }
            typedLabels[i].removeFromSuperview()
            typedLabels.remove(at: i)
            placedTexts.remove(at: i)
            onTypedTextsChange?(placedTexts)
        }
    }

    /// Rebuilds all persisted reply ink from scratch (after a deletion).
    private func redrawPersistedReplyInk() {
        renderer.clearInk()
        for ink in placedInks {
            renderer.drawStatic(ink.strokes.map(\.inkStroke), baseWidth: ink.baseWidth)
        }
    }

    // MARK: - Embedded code blocks

    private func makeCodeBlockView(_ block: CodeBlock) -> CodeBlockView {
        let view = CodeBlockView(block: block)
        // "The Pencil writes, the hand operates." While a finger rests on a
        // live block, PencilKit's drawing gesture must stand down — otherwise
        // it claims the touch and draws a stroke instead of letting the block's
        // own buttons and controls receive it. The Pencil is unaffected: it
        // passes through the block (see CodeBlockView.hitTest) and still inks
        // straight over the top.
        view.onFingerActive = { [weak self] active in
            guard let self, !self.isPageEditMode else { return }
            self.canvas.drawingGestureRecognizer.isEnabled = !active
        }
        view.setEditing(isPageEditMode)
        view.onChange = { [weak self] _ in
            guard let self else { return }
            self.growForCodeBlocks()
            self.persistCodeBlocks()
        }
        view.onEditCode = { [weak self] v in
            self?.onRequestEditCodeBlock?(v.block)
        }
        view.onDelete = { [weak self] v in
            self?.removeCodeBlock(v)
        }
        view.onDuplicate = { [weak self] v in
            self?.duplicateCodeBlock(v)
        }
        view.onBringForward = { [weak self] v in
            self?.moveCodeBlockLayer(v, delta: 1)
        }
        view.onSendBackward = { [weak self] v in
            self?.moveCodeBlockLayer(v, delta: -1)
        }
        view.onPermissionRequest = { [weak self] prompt, completion in
            guard let self, let handler = self.onInteractivePermissionRequest else {
                completion(.deny)
                return
            }
            handler(prompt, completion)
        }
        view.onRepairNeeded = { [weak self] view, diagnostics in
            self?.repairInteractiveBlock(view, diagnostics: diagnostics)
        }
        return view
    }

    /// Drop a new embedded block near the middle of the current viewport and
    /// enter edit mode so it can be positioned right away.
    /// - Parameter exactFrame: bypasses the centred single-column default.
    ///   The arranger (PEN-40) has already solved a column layout for the
    ///   whole page, so its blocks must land exactly where the compositor put
    ///   them rather than being re-centred one at a time.
    @discardableResult
    func insertCodeBlock(html: String = CodedPaper.blockStarterHTML,
                         kind: PageBlockKind = .code,
                         preferredHeight: CGFloat = 300,
                         activateForInput: Bool = false,
                         atY requestedY: CGFloat? = nil,
                         id: UUID = UUID(),
                         runtime: InteractiveRuntimeMetadata? = nil,
                         exactFrame: CGRect? = nil) -> CGRect {
        let w = exactFrame?.width ?? min(max(240, bounds.width - 48), 560)
        let h = exactFrame?.height ?? min(max(100, preferredHeight), 520)
        let x = exactFrame?.minX ?? max(leftMargin, (bounds.width - w) / 2)
        let viewportY = canvas.contentOffset.y + max(24, (bounds.height - h) / 2)
        let y = max(0, exactFrame?.minY ?? requestedY ?? viewportY)
        let block = CodeBlock(id: id, html: html, kind: kind,
                              x: x, y: y, width: w, height: h,
                              runtime: runtime)
        let view = makeCodeBlockView(block)
        canvas.addSubview(view)
        codeBlockViews.append(view)
        if activateForInput {
            // Blocks that greet the user with input fields (attachment) must be
            // immediately interactive — Arrange mode makes the web content
            // passive — so wake the block instead of entering Arrange.
            setPageEditMode(false)
            restackCodeBlocks()
            setActiveCodeBlock(view)
        } else {
            // setPageEditMode brings every block (incl. this one) to the front.
            setPageEditMode(true)
        }
        growForCodeBlocks()
        persistCodeBlocks()
        return block.frame
    }

    private func insertGeneratedInteractiveBlock(
        id: UUID,
        html: String,
        preferredHeight: CGFloat,
        runtime: InteractiveRuntimeMetadata
    ) {
        let y = max(lastReplyBottom + lineGap * 1.2, rulesTopInset + lineGap)
        let frame = insertCodeBlock(
            html: html,
            kind: .interactive,
            preferredHeight: preferredHeight,
            activateForInput: true,
            atY: y,
            id: id,
            runtime: runtime
        )
        lastReplyBottom = frame.maxY
        ensureRoom(below: frame.maxY + lineGap * 2)
        scrollToReveal(frame.minY)
        publishForVoiceOver("Interactive block ready", isAnswer: false)
    }

    /// Images use the same embedded-asset model as code/diagram blocks, so
    /// they live on the page and inherit Arrange mode's move/resize/delete UI.
    @discardableResult
    func insertImageBlock(imageData: Data) -> Bool {
        guard let image = UIImage(data: imageData),
              image.size.width > 0,
              let jpeg = image.jpegData(compressionQuality: 0.88) else { return false }
        let w = min(max(240, bounds.width - 48), 560)
        let ratio = image.size.height / image.size.width
        let h = min(max(140, w * ratio), 520)
        insertCodeBlock(
            html: CodedPaper.imageBlockHTML(base64JPEG: jpeg.base64EncodedString()),
            kind: .image,
            preferredHeight: h
        )
        return true
    }

    /// Make `target` the page's one interactive block: it rises above the ink
    /// so its controls are reachable, and its web content takes finger input.
    /// Pass nil to put every block back to sleep below the ink.
    private func setActiveCodeBlock(_ target: CodeBlockView?) {
        guard !isPageEditMode, activeCodeBlock !== target else { return }
        if let old = activeCodeBlock {
            old.isActive = false
        }
        activeCodeBlock = target
        target?.isActive = true
        // Touch routing, not z-order: the block stays under the ink so the
        // annotation drawn on it remains visible while it's being used.
        canvas.activeBlock = target
        restackCodeBlocks()
        // A block can be put to sleep WHILE a finger rests on it (pencil-down,
        // note switch, delete). Its fingerGuard is disabled in the same breath,
        // so the "finger lifted" callback may never arrive — without this the
        // canvas's drawing gesture would stay off and the page would go dead.
        if target == nil { canvas.drawingGestureRecognizer.isEnabled = true }
    }

    /// Rebuild the block z-order in one pass: blocks keep their stable
    /// creation order directly above the paper (so overlapping blocks never
    /// shuffle when one is woken), the active block is lifted above the ink,
    /// and the AI renderer stays on top of the ink layer.
    ///
    ///     paper → code blocks (stable order) → ink → renderer
    ///
    /// The ACTIVE block is not special here: it stays under the ink like every
    /// other, so annotations drawn over it stay visible while it's operated.
    /// Its touches arrive by redirection (see BlockRoutingCanvasView).
    private func restackCodeBlocks() {
        var below: UIView = paper
        for view in codeBlockViews {
            canvas.insertSubview(view, aboveSubview: below)
            below = view
        }
        canvas.bringSubviewToFront(renderer)
    }

    @objc private func handleCanvasTap(_ g: UITapGestureRecognizer) {
        guard !isPageEditMode else { return }
        let p = g.location(in: canvas)
        // A single block in Arrange mode: a tap outside it (allowing for the
        // corner handles/toolbar) commits and exits; taps within belong to the
        // block's own move/resize/edit chrome.
        if let editing = editingBlock {
            if !editing.frame.insetBy(dx: -28, dy: -28).contains(p) { setEditingBlock(nil) }
            return
        }
        // Taps ON the active block operate its content — leave it alone.
        if let active = activeCodeBlock {
            if active.frame.contains(p) { return }
            setActiveCodeBlock(nil)
        }
        // Wake the topmost sleeping block under the tap, if any — and drop the
        // caret where the finger landed so the same tap starts editing inline
        // (a table cell, a checklist label, a paragraph), no "edit" step.
        if let target = codeBlockViews.last(where: { !$0.isHidden && $0.frame.contains(p) }) {
            setActiveCodeBlock(target)
            target.beginInlineEdit(at: target.convert(p, from: canvas))
        }
    }

    @objc private func handlePencilDown(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began else { return }
        setActiveCodeBlock(nil)
        setEditingBlock(nil)   // the pen wins — drop single-block Arrange
    }

    /// Simultaneity for the block-tap and pencil-down observers (the only
    /// recognizers with this view as delegate) — they watch, never compete.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    /// The block tap and undo/redo finger gestures observe touches on the page —
    /// but a tap that floating chrome already claimed (an intent-chip button, a
    /// toolbar…) or touches inside an active code block must not fire them.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === shapeHoldObserver {
            guard !isPageEditMode,
                  canvas.tool is PKInkingTool,
                  (settings.drawAndHoldShapes || smartShapesMode) else { return false }
            var v = touch.view
            while let cur = v, cur !== canvas {
                if cur is UIControl || cur is MathIntentChip { return false }
                if let active = activeCodeBlock, cur === active, touch.type != .pencil {
                    return false
                }
                v = cur.superview
            }
            return true
        }
        guard gestureRecognizer is UITapGestureRecognizer
            || gestureRecognizer is UISwipeGestureRecognizer else { return true }
        var v = touch.view
        while let cur = v, cur !== canvas {
            if cur is UIControl || cur is MathIntentChip { return false }
            if let active = activeCodeBlock, cur === active,
               (gestureRecognizer as? UITapGestureRecognizer)?.numberOfTouchesRequired ?? 0 >= 2
                || gestureRecognizer is UISwipeGestureRecognizer {
                return false
            }
            v = cur.superview
        }
        return true
    }

    // MARK: - Hybrid Smart Shapes (Draw & Hold + Smart Shapes Mode)

    private func cancelShapeHold(clearSnapped: Bool = true) {
        holdTimer?.invalidate()
        holdTimer = nil
        holdSnapExpiryWork?.cancel()
        holdSnapExpiryWork = nil
        liveStrokePoints.removeAll()
        holdAnchorPoint = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shapeHoldLayer.isHidden = true
        shapeHoldLayer.path = nil
        CATransaction.commit()
        if clearSnapped {
            holdSnappedShape = nil
        }
    }

    private func currentSnapContext(excludingLastStroke: Bool) -> SmartShapeEngine.SnapContext {
        let all = canvas.drawing.strokes
        let reference = excludingLastStroke && !all.isEmpty ? Array(all.dropLast()) : all
        var ctx = SmartShapeEngine.SnapContext(
            existingEndpoints: SmartShapeEngine.collectEndpoints(from: reference)
        )
        switch settings.paperStyle {
        case "grid":
            ctx.gridOrigin = CGPoint(x: 12, y: rulesTopInset)
            ctx.gridSpacing = lineGap / 2
        case "dots":
            ctx.gridOrigin = CGPoint(x: 16, y: rulesTopInset)
            ctx.gridSpacing = lineGap / 2
        default:
            break
        }
        return ctx
    }

    @objc private func handleShapeHold(_ g: UILongPressGestureRecognizer) {
        guard !isPageEditMode,
              let inkingTool = canvas.tool as? PKInkingTool,
              (settings.drawAndHoldShapes || smartShapesMode) else {
            if g.state == .began || g.state == .ended || g.state == .cancelled {
                cancelShapeHold(clearSnapped: true)
            }
            return
        }

        let pt = g.location(in: canvas)
        switch g.state {
        case .began:
            cancelShapeHold(clearSnapped: true)
            liveStrokePoints = [pt]
            holdAnchorPoint = pt
            scheduleHoldSnapTimer()

        case .changed:
            if let active = holdSnappedShape {
                // Dragging after Draw & Hold snap live-adjusts lines, arrows, circles, squares.
                let updated = SmartShapeEngine.adjusted(
                    active,
                    draggingTo: pt,
                    context: currentSnapContext(excludingLastStroke: false)
                )
                holdSnappedShape = updated
                updateShapePreviewLayer(for: updated, tool: inkingTool)
            } else {
                if let last = liveStrokePoints.last,
                   hypot(pt.x - last.x, pt.y - last.y) >= 2 {
                    liveStrokePoints.append(pt)
                }
                if let anchor = holdAnchorPoint,
                   hypot(pt.x - anchor.x, pt.y - anchor.y) > 7.5 {
                    holdAnchorPoint = pt
                    scheduleHoldSnapTimer()
                }
            }

        case .ended:
            holdTimer?.invalidate()
            holdTimer = nil
            liveStrokePoints.removeAll()
            holdAnchorPoint = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shapeHoldLayer.isHidden = true
            CATransaction.commit()
            // Keep `holdSnappedShape` briefly so `canvasViewDrawingDidChange`
            // consumes it immediately when PencilKit commits the lifted stroke.
            if holdSnappedShape != nil {
                holdSnapExpiryWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    self?.holdSnappedShape = nil
                }
                holdSnapExpiryWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
            }

        case .cancelled, .failed:
            cancelShapeHold(clearSnapped: true)

        default:
            break
        }
    }

    private func scheduleHoldSnapTimer() {
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.evaluateHoldSnap()
            }
        }
    }

    private func evaluateHoldSnap() {
        holdTimer = nil
        guard !isPageEditMode,
              holdSnappedShape == nil,
              let inkingTool = canvas.tool as? PKInkingTool,
              (settings.drawAndHoldShapes || smartShapesMode),
              liveStrokePoints.count >= 5 else { return }

        guard let shape = SmartShapeEngine.recognize(
            points: liveStrokePoints,
            context: currentSnapContext(excludingLastStroke: false)
        ) else { return }

        holdSnappedShape = shape
        updateShapePreviewLayer(for: shape, tool: inkingTool)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        onGestureFeedback?(GestureFeedback(
            icon: shape.symbolName,
            message: shape.displayName,
            didPerform: true
        ))
    }

    private func updateShapePreviewLayer(for shape: SmartShapeEngine.RecognizedShape,
                                         tool: PKInkingTool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shapeHoldLayer.path = SmartShapeEngine.previewPath(for: shape).cgPath
        shapeHoldLayer.lineWidth = max(1.8, tool.width)
        shapeHoldLayer.strokeColor = displayInkColor(for: tool.color)
            .resolvedColor(with: traitCollection).cgColor
        shapeHoldLayer.shadowColor = UIColor(Pen.inkAccent)
            .resolvedColor(with: traitCollection).cgColor
        shapeHoldLayer.shadowRadius = 4
        shapeHoldLayer.shadowOpacity = 0.5
        shapeHoldLayer.shadowOffset = .zero
        shapeHoldLayer.isHidden = false
        CATransaction.commit()
    }

    private func trySnapLatestStrokeIfNeeded(in canvasView: PKCanvasView) -> Bool {
        // 1. Draw & Hold snap (user already felt haptic + saw live preview while holding).
        if let shape = holdSnappedShape {
            holdSnappedShape = nil
            holdSnapExpiryWork?.cancel()
            holdSnapExpiryWork = nil
            shapeHoldLayer.isHidden = true
            return applySnappedShape(shape, in: canvasView, emitFeedback: false)
        }
        // 2. Smart Shapes Mode ON: instant snap on lift without needing to hold.
        if smartShapesMode,
           !isPageEditMode,
           canvasView.tool is PKInkingTool,
           let rawLast = canvasView.drawing.strokes.last,
           let shape = SmartShapeEngine.recognize(
               stroke: rawLast,
               context: currentSnapContext(excludingLastStroke: true)
           ) {
            return applySnappedShape(shape, in: canvasView, emitFeedback: true)
        }
        return false
    }

    private func applySnappedShape(_ shape: SmartShapeEngine.RecognizedShape,
                                   in canvasView: PKCanvasView,
                                   emitFeedback: Bool) -> Bool {
        guard let rawLast = canvasView.drawing.strokes.last,
              let snapped = SmartShapeEngine.makeStroke(for: shape, matching: rawLast) else {
            return false
        }
        // Single undoable step so a 2-finger tap restores the original hand-drawn stroke.
        performUndoable("Snap to \(shape.displayName)") {
            suppressChanges = true
            var drawing = canvasView.drawing
            drawing.strokes[drawing.strokes.count - 1] = snapped
            canvasView.drawing = drawing
            suppressChanges = false
        }
        excludedStrokeFingerprints.remove(StrokeFingerprint(stroke: rawLast))
        excludedStrokeFingerprints.insert(StrokeFingerprint(stroke: snapped))
        cancelPassiveHarvest()
        didSnapLastStroke = true
        lastObservedStrokeCount = canvasView.drawing.strokes.count
        lastReplyStrokeCount = canvasView.drawing.strokes.count
        idleTimer?.invalidate()
        ensureRoom(below: snapped.renderBounds.maxY + lineGap * 2)
        onDrawingChange?(canvasView.drawing)
        publishUndoRedo()
        if emitFeedback {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onGestureFeedback?(GestureFeedback(
                icon: shape.symbolName,
                message: shape.displayName,
                didPerform: true
            ))
        }
        return true
    }

    /// Toggle the page's edit mode. In edit mode blocks show chrome, become
    /// interactive and rise above the ink; ink drawing is suspended. Out of
    /// edit mode they drop behind the ink and stop intercepting touches.
    /// Put ONE block into Arrange mode (move / resize / edit chrome) while
    /// everything else on the page stays live. Pass nil to exit. This is what
    /// a long-press on a block triggers — the page-wide Arrange button is a
    /// separate, all-blocks affordance.
    private func setEditingBlock(_ target: CodeBlockView?) {
        guard editingBlock !== target else { return }
        setActiveCodeBlock(nil)
        editingBlock?.setEditing(false)
        editingBlock = target
        if let target {
            target.setEditing(true)
            // Suspend ink so finger drags move/resize the block instead of
            // drawing, and lift just this block above the ink so its handles
            // and toolbar are reachable.
            canvas.drawingGestureRecognizer.isEnabled = false
            canvas.bringSubviewToFront(renderer)
            canvas.bringSubviewToFront(target)
        } else {
            canvas.drawingGestureRecognizer.isEnabled = true
            restackCodeBlocks()
        }
    }

    func setPageEditMode(_ on: Bool) {
        let changed = isPageEditMode != on
        // The page-wide button and single-block Arrange are exclusive.
        editingBlock?.setEditing(false)
        editingBlock = nil
        setActiveCodeBlock(nil)   // edit chrome and active state are exclusive
        isPageEditMode = on
        canvas.drawingGestureRecognizer.isEnabled = !on
        for view in codeBlockViews {
            view.setEditing(on)
        }
        if on {
            // Edit mode: every block is an object being arranged, so all of
            // them sit above the ink — in stable creation order.
            canvas.bringSubviewToFront(renderer)
            for view in codeBlockViews { canvas.bringSubviewToFront(view) }
        } else {
            restackCodeBlocks()
        }
        if changed { onPageEditModeChange?(on) }
    }

    /// Apply an edited block (new source/geometry) coming back from the sheet.
    func updateCodeBlock(_ block: CodeBlock) {
        guard let view = codeBlockViews.first(where: { $0.block.id == block.id }) else { return }
        view.apply(block)
        growForCodeBlocks()
        persistCodeBlocks()
    }

    private func removeCodeBlock(_ view: CodeBlockView) {
        let runtimeID = view.block.resolvedKind == .interactive
            ? view.block.id : nil
        if activeCodeBlock === view {
            activeCodeBlock = nil
            canvas.activeBlock = nil
            // The block may be deleted with a finger still on it — see
            // setActiveCodeBlock: don't leave the drawing gesture switched off.
            canvas.drawingGestureRecognizer.isEnabled = true
        }
        if editingBlock === view {
            editingBlock = nil
            canvas.drawingGestureRecognizer.isEnabled = true
        }
        view.removeFromSuperview()
        codeBlockViews.removeAll { $0 === view }
        persistCodeBlocks()
        if let runtimeID {
            InteractiveRuntimeStorage.remove(blockIDs: [runtimeID])
        }
    }

    private func duplicateCodeBlock(_ view: CodeBlockView) {
        guard let index = codeBlockViews.firstIndex(where: { $0 === view }) else { return }
        var copy = view.block
        copy.id = UUID()
        copy.x += 24
        copy.y += 24
        copy.createdAt = .now
        if copy.resolvedKind == .interactive {
            copy.runtime?.allowedDomains = []
            copy.runtime?.allowedCapabilities = []
        }
        let duplicate = makeCodeBlockView(copy)
        canvas.addSubview(duplicate)
        codeBlockViews.insert(duplicate, at: index + 1)
        applyBlockOrder()
        growForCodeBlocks()
        persistCodeBlocks()
    }

    private func moveCodeBlockLayer(_ view: CodeBlockView, delta: Int) {
        guard let index = codeBlockViews.firstIndex(where: { $0 === view }) else { return }
        let destination = min(max(0, index + delta), codeBlockViews.count - 1)
        guard destination != index else { return }
        codeBlockViews.swapAt(index, destination)
        applyBlockOrder()
        persistCodeBlocks()
    }

    private func applyBlockOrder() {
        if isPageEditMode {
            canvas.bringSubviewToFront(renderer)
            for view in codeBlockViews { canvas.bringSubviewToFront(view) }
        } else {
            restackCodeBlocks()
            // Keep a single-block Arrange session lifted above the ink so its
            // handles and toolbar stay reachable after a layer change.
            if let editingBlock {
                canvas.bringSubviewToFront(renderer)
                canvas.bringSubviewToFront(editingBlock)
            }
        }
    }

    private static func stripTransientRepairCounters(_ blocks: [CodeBlock]) -> [CodeBlock] {
        blocks.map { item in
            var copy = item
            copy.runtime?.repairAttempts = 0
            copy.runtime?.lastRepairSummary = nil
            return copy
        }
    }

    private func persistCodeBlocks() {
        let blocks = currentCodeBlocks
        guard blocks != persistedBlockSnapshot else { return }
        let userVisibleChange = Self.stripTransientRepairCounters(blocks)
            != Self.stripTransientRepairCounters(persistedBlockSnapshot)
        if userVisibleChange {
            let previous = persistedBlockSnapshot
            canvas.undoManager?.registerUndo(withTarget: self) { target in
                target.restoreCodeBlocks(previous)
            }
            canvas.undoManager?.setActionName("Edit Block")
        }
        persistedBlockSnapshot = blocks
        onCodeBlocksChange?(blocks)
        publishUndoRedo()
    }

    private func restoreCodeBlocks(_ blocks: [CodeBlock]) {
        let redo = currentCodeBlocks
        canvas.undoManager?.registerUndo(withTarget: self) { target in
            target.restoreCodeBlocks(redo)
        }
        setActiveCodeBlock(nil)
        codeBlockViews.forEach { $0.removeFromSuperview() }
        codeBlockViews = blocks.map { block in
            let view = makeCodeBlockView(block)
            canvas.addSubview(view)
            return view
        }
        persistedBlockSnapshot = blocks
        applyBlockOrder()
        growForCodeBlocks()
        onCodeBlocksChange?(blocks)
        publishUndoRedo()
    }

    /// Grow the paper so the lowest block always has room below it.
    private func growForCodeBlocks() {
        let maxY = codeBlockViews.map { $0.frame.maxY }.max() ?? 0
        if maxY + lineGap * 2 > contentHeight {
            contentHeight = maxY + lineGap * 4
            updateContentLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let resizing = canvas.bounds.size != bounds.size
        let previousOffset = canvas.contentOffset
        canvas.frame = bounds
        if contentHeight < bounds.height {
            contentHeight = bounds.height
        }
        updateContentLayout()
        if resizing {
            // Dismiss any floating chips or hover guide anchored in the old
            // coordinate box so rotation / window resizing never strands chrome.
            dismissIntentChip()
            dismissPromptChip(animated: false, snooze: false)
            renderer.clearReplyGuide()
            applyChromeInsets()
            // Preserve the top visible page coordinate across rotation and
            // window resizing; clamp only if the viewport reaches the end.
            let inset = canvas.adjustedContentInset
            let bottom = max(-inset.top, canvas.contentSize.height - canvas.bounds.height + inset.bottom)
            canvas.setContentOffset(
                CGPoint(x: 0, y: min(max(previousOffset.y, -inset.top), bottom)),
                animated: false
            )
        }
    }

    private func updateContentLayout() {
        // Never let a non-finite or absurd height reach CALayer / contentSize.
        if !contentHeight.isFinite || contentHeight < 0 {
            contentHeight = max(400, bounds.height)
        }
        let size = CGSize(width: bounds.width, height: contentHeight)
        if canvas.contentSize != size { canvas.contentSize = size }
        layoutPaper()
        // The renderer is a plain layer container (no backing store), so a
        // full-content frame is fine.
        let frame = CGRect(origin: .zero, size: size)
        if renderer.frame != frame { renderer.frame = frame }
    }

    /// Keeps the viewport-sized paper under the visible region. Its origin is
    /// snapped to the ruling period, so while scrolling the drawn pattern is
    /// identical and redraws only happen once per period, not per frame.
    private func layoutPaper() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let period = max(8, settings.paperStyle == "ruled" ? lineGap : lineGap / 2)
        let pad = period * 2
        let snapped = floor((canvas.contentOffset.y - pad) / period) * period
        let originY = max(0, snapped)
        let frame = CGRect(x: 0, y: originY,
                           width: bounds.width, height: bounds.height + pad * 2)
        if paper.frame != frame {
            paper.frame = frame
            paper.contentOriginY = originY
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        layoutPaper()
        // Floating chips are anchored in view space, so scrolling would drift
        // them away from their ink — retire them cleanly instead.
        dismissIntentChip()
        dismissPromptChip(animated: true, snooze: false)
        updatePageAddPriming()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard isPrimedToAddPage else { return }
        isPrimedToAddPage = false
        addPage()
    }

    // MARK: Infinite pages

    /// Extend the paper by one screenful (snapped to the ruling).
    func addPage() {
        let page = max(400, bounds.height)
        contentHeight += lineGap * ceil(page / lineGap)
        updateContentLayout()
    }

    /// User-facing version of `addPage`: reveal the space that was added so
    /// the action cannot look like a no-op on a continuous sheet of paper.
    func extendWorkspace() {
        let previousBottom = contentHeight
        addPage()

        // Leave two ruled lines of the old workspace visible as orientation,
        // then fill the rest of the viewport with the fresh writing area.
        let maximumOffset = max(0, contentHeight - canvas.bounds.height)
        let targetOffset = min(maximumOffset, max(0, previousBottom - lineGap * 2))
        canvas.setContentOffset(CGPoint(x: 0, y: targetOffset), animated: true)

        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        UIAccessibility.post(
            notification: .announcement,
            argument: "Added a new screen of writing space"
        )
    }

    /// Fingertip is dragging past the last page. The scroll view's own
    /// `alwaysBounceVertical` already supplies the stretchy, harder-to-pull
    /// resistance — this just watches that overscroll and arms a haptic
    /// "click" the moment it passes the threshold, so lifting your finger
    /// here reads as a deliberate gesture rather than an accidental flick.
    /// The actual page gets added in `scrollViewDidEndDragging`, once the
    /// pull is released — same shape as pull-to-refresh.
    private func updatePageAddPriming() {
        guard canvas.isDragging else { return }
        let overscroll = canvas.contentOffset.y + canvas.bounds.height - canvas.contentSize.height
        let primed = overscroll > pageAddThreshold
        guard primed != isPrimedToAddPage else { return }
        isPrimedToAddPage = primed
        if primed {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
    }

    /// Make sure there's paper below `y`; grow if the pen is running out.
    private func ensureRoom(below y: CGFloat) {
        if y > contentHeight - max(120, lineGap * 3) {
            addPage()
        }
    }

    private func scrollToReveal(_ y: CGFloat) {
        let visibleHeight = max(120, bounds.height - bottomChromeInset)
        let maxOffset = max(0, contentHeight + bottomChromeInset - bounds.height)
        let target = min(max(0, y - visibleHeight * 0.35), maxOffset)
        canvas.setContentOffset(CGPoint(x: 0, y: target), animated: true)
    }

    // MARK: PKCanvasViewDelegate

    /// The pen has touched down — writing wins. The active code block drops
    /// back below the ink layer automatically, so the stroke lands on top of
    /// it just like anywhere else on the page. Any floating prompt chip (and
    /// any active Auto-reply countdown) cancels immediately on touch-down.
    func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
        cancelPassiveHarvest()
        setActiveCodeBlock(nil)
        dismissPromptChip(animated: true, snooze: false)
        TourEventBus.shared.emit(.inkWritten)
    }

    /// Boxing is a direct canvas action, so don't make the user wait for the
    /// normal pause/OCR timer. A boxed question is an explicit send, like Ask.
    func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
        if didSnapLastStroke {
            didSnapLastStroke = false
            return
        }
        // In Smart Shapes mode, pause box-to-send so drawing rectangles/squares
        // around geometry labels never accidentally triggers a question send.
        guard !smartShapesMode else { return }
        guard !isPageEditMode, !renderer.isWriting, pendingBake == nil, !brainBusy else { return }
        let all = canvasView.drawing.strokes
        guard all.count > lastReplyStrokeCount else { return }
        let newStart = lastReplyStrokeCount
        // Double underline / strike-through take precedence over box detection.
        guard InkAnalyzer.detectGesture(all: all, newStart: newStart) == nil else { return }
        if consumeBoxedSelectionIfPresent(all: all, newStart: newStart) {
            idleTimer?.invalidate()
            cancelPassiveHarvest()
            lastReplyStrokeCount = all.count
        }
    }

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        guard !suppressChanges else { return }
        cancelPassiveHarvest()
        let previousCount = lastObservedStrokeCount
        let currentCount = canvasView.drawing.strokes.count
        let addedSingleStroke = (currentCount == previousCount + 1)
        lastObservedStrokeCount = currentCount
        if addedSingleStroke, trySnapLatestStrokeIfNeeded(in: canvasView) {
            return
        }
        if renderer.isWriting {
            // The user started writing over the reply — complete it instantly
            // (identical ink, no animation) and persist it.
            completePendingReplyInstantly()
        }
        // New ink while the calculator was "pondering" / reading — drop that
        // answer; the extended expression will retrigger with the full picture.
        renderer.cancelPondering()
        renderer.cancelCelebrate()
        setReadingBanner(false)
        // Same for pending chips: the expression/prompt just changed, so
        // any floating chip is stale. A fresh one appears at the next pause.
        dismissIntentChip()
        dismissPromptChip(animated: true, snooze: false)
        if snoozedPromptStrokeCount != currentCount {
            snoozedPromptStrokeCount = nil
        }
        // PEN-11: the user kept writing, so any live preview is now stale.
        // Dismissing on ANY new ink is the right default — a preview that
        // lingers past the expression it described is worse than none.
        dismissAnswerPreviewIfNeeded()
        // Writing near the bottom edge? Grow the paper quietly.
        if let last = canvasView.drawing.strokes.last {
            ensureRoom(below: last.renderBounds.maxY + lineGap * 2)
        }
        onDrawingChange?(canvasView.drawing)
        publishUndoRedo()
        // Erasing or undoing can shrink the stroke list below our "already
        // seen" marker — clamp it or new ink would never trigger again.
        lastReplyStrokeCount = min(lastReplyStrokeCount, canvasView.drawing.strokes.count)
        publishPendingInk()
        idleTimer?.invalidate()
        if canvasView.undoManager?.isUndoing == true || canvasView.undoManager?.isRedoing == true {
            pruneExcludedFingerprints(keeping: canvasView.drawing.strokes)
            return
        }
        if currentCount < previousCount {
            pruneExcludedFingerprints(keeping: canvasView.drawing.strokes)
        }
        // While Smart Shapes Mode is active, pause idle gesture/OCR scanning so
        // sketching geometry diagrams stays completely calm and uninterrupted.
        guard !smartShapesMode else { return }
        if currentCount > previousCount {
            schedulePassiveHarvestIfNeeded()
        }
        // This scan is NOT auto-reply — no capability can fire from it.
        // `replyNow(auto: true)` returns early for every specialist mode; the
        // scan exists so drawn gestures (box, strike-through, double
        // underline) and the on-device "=" calculator stay instant, which is
        // the behaviour that makes the paper feel alive rather than remote.
        // A short fixed delay is right for both: long enough not to fire
        // mid-stroke, short enough that a finished gesture responds at once.
        idleTimer = Timer.scheduledTimer(withTimeInterval: Self.gestureScanDelay,
                                         repeats: false) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.replyNow(auto: true) }
        }
    }

    private func cancelPassiveHarvest() {
        passiveHarvestTask?.cancel()
        passiveHarvestTask = nil
    }

    private func pruneExcludedFingerprints(keeping strokes: [PKStroke]) {
        guard !excludedStrokeFingerprints.isEmpty else { return }
        var live = Set<StrokeFingerprint>()
        for stroke in strokes {
            live.insert(StrokeFingerprint(stroke: stroke))
        }
        excludedStrokeFingerprints.formIntersection(live)
    }

    private func schedulePassiveHarvestIfNeeded() {
        cancelPassiveHarvest()
        guard settings.passiveHandwritingLearning,
              !smartShapesMode,
              !isPageEditMode,
              !suppressChanges,
              canvas.tool is PKInkingTool else { return }

        let gen = loadGeneration
        let handID = HandProfiles.shared.active?.id
        let delay = Self.passiveHarvestDelayNanoseconds
        passiveHarvestTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self,
                  !Task.isCancelled,
                  self.loadGeneration == gen,
                  HandProfiles.shared.active?.id == handID,
                  self.settings.passiveHandwritingLearning,
                  !self.smartShapesMode,
                  !self.isPageEditMode,
                  !self.renderer.isWriting,
                  self.pendingBake == nil,
                  !self.brainBusy else { return }

            let snapshot = self.canvas.drawing.strokes
            let unharvested = CanvasHandwritingHarvester.filterUnharvested(
                snapshot,
                excluding: self.excludedStrokeFingerprints
            )
            guard !unharvested.isEmpty else { return }
            let traits = self.traitCollection
            _ = await CanvasHandwritingHarvester.harvestIfEligible(
                userStrokes: unharvested,
                traits: traits
            )
        }
    }

    private var activeProfileSlant: CGFloat {
        let store = PersonalFontStore.shared
        return store.profile.samples > 0 ? store.profile.slant : store.styleDescriptor.slant
    }

    private var suppressChanges = false
    /// Reply text published to VoiceOver (PEN-32).
    private var spokenReplies: [String] = []

    // MARK: Reply

    /// Place a typed user note on the page, ask Gemini, then write the reply.
    func sendTextMessage(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // PEN-40 — the arranger owns the whole page, so it runs before every
        // single-capability shortcut below. Routing it through the graph
        // plotter or the illustrator would strand the other sections.
        if settings.capability == "arranger" {
            requestArrangedPage(trimmed)
            return
        }
        let wantsInteractive = PenpalAPI.shouldGenerateInteractive(
            message: trimmed,
            capability: settings.capability
        )
        // PEN-17 — "plot x^2" / "y = sin(x)" is drawn here, on device, rather
        // than sent to the brain. Instant, offline, and free.
        if !wantsInteractive,
           let body = GraphPlotter.functionBody(in: trimmed), drawGraph(of: body) {
            return
        }
        if settings.capability == "illustrator", !wantsInteractive {
            requestIllustration(trimmed)
            return
        }
        if settings.useBrain {
            if !settings.aiCloudConsentGranted {
                withCloudAIConsent { [weak self] in
                    self?.sendTextMessage(trimmed)
                }
                return
            }
            if wantsInteractive && !PenpalStore.shared.canUse(.interactive) {
                withPaywallAccess(feature: .interactive) { [weak self] in
                    self?.sendTextMessage(trimmed)
                }
                return
            }
        }
        idleTimer?.invalidate()
        guard !brainBusy, !renderer.isWriting, pendingBake == nil else {
            onStatus?("Wait for the current reply to finish.")
            return
        }

        let originY = max(lastReplyBottom + lineGap * 1.2, rulesTopInset + lineGap)
        ensureRoom(below: originY + lineGap * 6)
        scrollToReveal(originY)

        // Show the user's text on the page (secondary color) so the paper feels like a letter.
        let userPlacement = ReplyPlacement(
            origin: CGPoint(x: leftMargin, y: originY),
            xHeight: lineRelativeXHeight,
            maxX: bounds.width - 24,
            maxY: contentHeight + bounds.height,
            newInkBounds: .zero,
            detectedLines: [],
            needsNewPage: false
        )
        let userBottom = writeTypedReply(trimmed, placement: userPlacement,
                                         color: .secondaryLabel, announceWriting: false,
                                         isUser: true)
        lastReplyBottom = userBottom
        lastReplyStrokeCount = canvas.drawing.strokes.count

        if wantsInteractive {
            requestInteractive(trimmed, placement: nil, sourceStrokes: [])
            return
        }

        if settings.capability == "language" || settings.capability == "debate" {
            let replyY = max(userBottom + lineGap, originY + lineGap)
            let replyPlacement = ReplyPlacement(
                origin: CGPoint(x: leftMargin, y: replyY),
                xHeight: lineRelativeXHeight,
                maxX: bounds.width - 24,
                maxY: contentHeight + bounds.height,
                newInkBounds: .zero,
                detectedLines: [],
                needsNewPage: false
            )
            if settings.capability == "language" {
                let userWidth = min(
                    bounds.width - leftMargin - 24,
                    Self.estimatedWidth(of: trimmed, xHeight: lineRelativeXHeight)
                )
                let userBounds = CGRect(
                    x: leftMargin,
                    y: originY - lineRelativeXHeight * 1.5,
                    width: userWidth,
                    height: lineRelativeXHeight * 1.8
                )
                requestLanguageTurn(
                    trimmed,
                    placement: replyPlacement,
                    sourceBounds: userBounds
                )
            } else {
                requestDebateTurn(trimmed, placement: replyPlacement)
            }
            return
        }

        guard settings.useBrain else {
            // Offline: evaluate math expressions locally before falling back to canned companion lines.
            if let instant = MathEvaluator.instantAnswer(for: Self.ensureTrailingEquals(trimmed)) {
                writeReplyText(instant, isMath: true)
                return
            }
            if case .text(let reply) = provider.reply(toNewInk: []) {
                writeReplyText(reply, isMath: settings.capability == "mathematician")
            }
            return
        }

        let gen = loadGeneration
        brainBusy = true
        onThinkingChange?(true)
        onWritingStateChange?(true)
        onStatus?("")
        Task { @MainActor in
            let store = ConversationStore.shared
            let history = store.historyForAPI()
            do {
                let reply = try await PenpalAPI.chat(
                    message: trimmed,
                    conversationId: store.conversationId,
                    history: history,
                    baseURL: settings.apiBaseURL,
                    capability: settings.capability,
                    mood: settings.companionMood,
                    customMood: settings.customMoodText,
                    mathDetail: settings.mathDetail
                )
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                store.append(role: "user", content: trimmed)
                store.append(role: "assistant", content: reply)
                onThinkingChange?(false)
                onWritingStateChange?(false)
                writeReplyText(reply, isMath: settings.capability == "mathematician")
            } catch {
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                onThinkingChange?(false)
                onWritingStateChange?(false)
                // PEN-12: if we're simply offline, keep the message and say so
                // once — the outbox sends it when the connection returns.
                let item = Outbox.Item(
                    kind: .chat, payload: trimmed,
                    capability: settings.capability,
                    mood: settings.companionMood,
                    customMood: settings.customMoodText,
                    mathDetail: settings.mathDetail,
                    noteID: NotesStore.shared.selectedNoteID,
                    conversationId: store.conversationId)
                _ = Outbox.shared.enqueueIfOffline(item, error: error)
                onStatus?(PenpalError.message(for: error))
            }
        }
    }

    /// Render AI (or fallback) reply text using hand or font style.
    func writeReplyText(_ text: String, isMath: Bool = false) {
        idleTimer?.invalidate()
        guard !renderer.isWriting, pendingBake == nil else { return }
        publishForVoiceOver(text, isAnswer: true)   // PEN-32

        let originY = max(lastReplyBottom + lineGap * 1.1, rulesTopInset + lineGap)
        let virtualBounds = CGRect(x: 0, y: 0,
                                   width: bounds.width,
                                   height: contentHeight + max(400, bounds.height))
        let placement = ReplyPlacement(
            origin: CGPoint(x: leftMargin, y: originY),
            xHeight: lineRelativeXHeight,
            maxX: bounds.width - 24,
            maxY: virtualBounds.maxY,
            newInkBounds: .zero,
            detectedLines: [],
            needsNewPage: false
        )

        if settings.replyStyle == "font" {
            dissolvePendingBoxIfNeeded()
            let bottom = writeTypedReply(text, placement: placement)
            lastReplyBottom = bottom
            ensureRoom(below: bottom + lineGap * 2)
            scrollToReveal(placement.origin.y)
            return
        }

        let adaptive = settings.sizeMode == .adaptive
            ? AdaptiveWritingStyle.measure(canvas.drawing.strokes,
                                           fallbackXHeight: placement.xHeight)
            : nil
        let handwritingSize = settings.resolvedSize(
            detected: adaptive?.xHeight ?? placement.xHeight
        )
        PersonalFontStore.shared.clearVAECache()
        InkUnity.shared.beginSentence()
        StyleRL.shared.beginEpisode(explore: false)

        let flowMode: HandwritingFlowMode = (!isMath && settings.naturalHandwritingFlow) ? .natural : .strict
        let sequence = StrokeFont.layoutSequence(text: text,
                                                 origin: placement.origin,
                                                 xHeight: handwritingSize,
                                                 maxX: placement.maxX,
                                                 lineGap: lineGap,
                                                 maxY: placement.maxY,
                                                 messiness: messiness,
                                                 useUserHand: true,
                                                 settings: settings,
                                                 allowSynthesis: flowMode == .natural,
                                                 flowMode: flowMode)
        if sequence.clipped {
            StyleRL.shared.endEpisode(aborted: true)
            InkUnity.shared.endSentence()
            abandonPendingBox()
            addPage()
            onStatus?("Added a page — send again.")
            return
        }
        if settings.diagnostics, sequence.confidence < 0.55 {
            onStatus?("This reply uses low-confidence fallback glyphs. Train its missing letters for a closer match.")
        }
        let baseWidth = ReplyInkStyle.baseWidth(
            xHeight: handwritingSize,
            weight: settings.penWidthScale,
            matching: adaptive?.tipWidth
        )
        let styledStrokes = adaptive?.apply(
            to: sequence.strokes,
            baseline: placement.origin.y,
            profileSlant: activeProfileSlant
        ) ?? sequence.strokes
        let strokes = ReplyInkStyle.prepare(styledStrokes, baseWidth: baseWidth)
        let bottomY = sequence.bottomY

        let letters = text.filter { $0.isLetter || $0.isNumber }.count
        // Learn from the original capture dynamics rather than the bounded
        // visible widths prepared for PencilKit.
        StyleRL.shared.endEpisode(strokes: sequence.strokes,
                                  xHeight: handwritingSize,
                                  letterCount: max(1, letters))
        InkUnity.shared.endSentence()

        guard !strokes.isEmpty else {
            abandonPendingBox()
            return
        }
        ensureRoom(below: bottomY + lineGap * 2)
        scrollToReveal(placement.origin.y)

        let bakeColor = bakedInkColor
        onWritingStateChange?(true)
        pendingBake = (strokes, baseWidth, bottomY, bakeColor)
        bakedUpTo = 0

        let preRoll = showDetection ? 0.45 : 0.10
        let gen = loadGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + preRoll) { [weak self] in
            guard let self, self.loadGeneration == gen, self.pendingBake != nil else { return }
            self.renderer.inkColor = self.displayInkColor(for: bakeColor)
            self.beginUndoableAction("Penpal Reply")   // PEN-14
            self.dissolvePendingBoxIfNeeded()
            self.renderer.write(
                strokes,
                baseWidth: baseWidth,
                targetDuration: self.settings.replyWritingDuration,
                onStrokeFinished: { [weak self] i in
                // Each finished stroke becomes real canvas ink immediately.
                guard let self, let pending = self.pendingBake,
                      i < pending.strokes.count else { return }
                if !self.bakeStroke(pending.strokes[i], baseWidth: pending.baseWidth,
                                    color: pending.color) {
                    // Keep failed bakes visible — see renderReply.
                    self.renderer.drawStatic([pending.strokes[i]],
                                             baseWidth: pending.baseWidth)
                }
                self.bakedUpTo = i + 1
            }) { [weak self] in
                guard let self else { return }
                self.pendingBake = nil
                self.bakedUpTo = 0
                self.lastReplyBottom = bottomY
                self.endUndoableAction()               // PEN-14
                self.onWritingStateChange?(false)
                self.publishUndoRedo()
                self.flushWritingCompletions()         // PEN-09
            }
        }
    }

    /// Trigger rules — paper-native, mode-aware, and never uninvited:
    /// - Drawn gestures (strike-through / scribble to erase, double underline to
    ///   check working) and boxed selections execute immediately.
    /// - The on-device "=" calculator stays instant (never leaves the device).
    /// - On a pause (`auto: true`), NO capability fires uninvited. Instead,
    ///   `PenpalInteractionPolicy` evaluates the active ink cluster and floats a
    ///   whisper-quiet `InkPromptChip` right beside questions, equations, and
    ///   mode prompts (staying silent on passive notes). In conversational modes
    ///   (`Companion`, `Language`, `Debate`) with Auto-reply opted in, that chip
    ///   runs a calm, abortable 1.4s countdown right beside the ink.
    /// - Tapping the dock action button (`auto: false`) runs the active
    ///   capability explicitly on all fresh ink since the last reply.
    func replyNow(auto: Bool = false) {
        idleTimer?.invalidate()
        // Busy = animating (isWriting), waiting to bake (pendingBake), or a
        // request already on the network (brainBusy). Returning BEFORE
        // consuming lastReplyStrokeCount means the fresh ink stays queued —
        // it waits, unanswered, until the user taps Ask or boxes it, and then
        // sends as one message instead of a split one.
        guard !renderer.isWriting, pendingBake == nil, !brainBusy else { return }

        let all = canvas.drawing.strokes
        guard all.count > lastReplyStrokeCount else {
            if !auto {
                onStatus?("Write on the page first — or draw a box around any earlier note.")
            }
            return
        }
        if !auto {
            dismissPromptChip(animated: true, snooze: false)
            dismissIntentChip()
            snoozedPromptStrokeCount = nil
        }

        let newStart = lastReplyStrokeCount
        let expectedStrokeCount = all.count
        let newStrokes = Array(all[newStart...])
        lastReplyStrokeCount = all.count

        let mathematicianMode = penpalEnabled && settings.capability == "mathematician"
        let illustratorMode = penpalEnabled && settings.capability == "illustrator"
        let interactiveMode = penpalEnabled && settings.capability == "interactive"
        let languageMode = penpalEnabled && settings.capability == "language"
        let debateMode = penpalEnabled && settings.capability == "debate"
        let arrangerMode = penpalEnabled && settings.capability == "arranger"

        // Drawn intent (PEN-07) runs FIRST: a double underline is also two
        // long thin strokes, and would otherwise be read as something else.
        // Strike-through and scribble-erase work even when Penpal dock is hidden
        // so erasing mistakes in math is always effortless.
        if let gesture = InkAnalyzer.detectGesture(all: all, newStart: newStart) {
            switch gesture {
            case .checkWork:
                if penpalEnabled && !(languageMode || debateMode) {
                    perform(gesture, all: all)
                    return
                }
            case .strikeThrough, .scribbleErase:
                perform(gesture, all: all)
                return
            }
        }

        // Boxed selection is an explicit send in every mode — Ask without
        // drawing a box still works below.
        if consumeBoxedSelectionIfPresent(all: all, newStart: newStart) {
            return
        }

        // On a pause in specialist modes when both the in-place chip and
        // Auto-reply are turned off, bail out early without spending OCR.
        let wantsPauseCue = penpalEnabled && (
            settings.showInlinePromptChip
            || (settings.autoReplyInConversation
                && PenpalInteractionPolicy.supportsAutoFlow(capability: settings.capability))
        )
        if auto, !wantsPauseCue,
           illustratorMode || interactiveMode || languageMode || debateMode || arrangerMode {
            lastReplyStrokeCount = newStart
            return
        }

        // On a pause, scope OCR & the floating cue to the newest contiguous
        // thought cluster so passive notes higher up on the page don't bleed
        // into a fresh question. Explicit dock Ask still sends all new ink.
        let inkToRead = auto
            ? InkAnalyzer.latestThoughtCluster(in: all, from: newStart, lineGap: lineGap)
            : newStrokes

        // Offer one extra virtual page to the placer — pages are infinite,
        // so "page full" just means "grow".
        let virtualBounds = CGRect(x: 0, y: 0,
                                   width: bounds.width,
                                   height: contentHeight + max(400, bounds.height))
        // Size comes from the ruled lines (or manual setting) — never from
        // measuring the user's ink, which made reply size wander.
        guard let placement = InkAnalyzer.placement(newStrokes: inkToRead,
                                                    previousBottom: lastReplyBottom,
                                                    pageBounds: virtualBounds,
                                                    leftMargin: leftMargin,
                                                    lineGap: lineGap,
                                                    rulesTopInset: rulesTopInset,
                                                    occupiedStrokes: all,
                                                    preferredXHeight: lineRelativeXHeight) else {
            // Only nag when the user explicitly asked for a reply.
            if auto {
                lastReplyStrokeCount = newStart
            } else {
                onStatus?("Write a little more before asking for a reply.")
            }
            return
        }

        if showDetection, penpalEnabled {
            renderer.flashDetection(bounds: placement.newInkBounds,
                                    lines: placement.detectedLines,
                                    baseline: placement.origin)
        }

        // Read the ink, then route. Highlight animation only for math with
        // "=" (or a boxed problem) — never for ordinary companion pauses.
        let traits = traitCollection
        let gen = loadGeneration

        Task { @MainActor in
            var analyzing = false
            // When a Solve chip is up we keep the analyze magic (living =,
            // filaments) until the chip dismisses or solves.
            var releaseAnalyzing = true
            defer {
                if analyzing && releaseAnalyzing && self.loadGeneration == gen {
                    self.renderer.endAnalyzing()
                    self.setReadingBanner(false)
                }
            }

            // Cheap OCR first (no highlight yet) — we need to know if there's
            // an "=" before spending the slow structured parse / animation.
            let recognitionLanguages = languageMode
                ? [self.settings.targetLanguage] : ["en-US"]
            let candidates = await InkRecognizer.recognizeCandidates(
                strokes: inkToRead,
                traits: traits,
                recognitionLanguages: recognitionLanguages)
            guard self.loadGeneration == gen else { return }
            let trimmed = (candidates.first ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lastLineTrimmed = trimmed
                .components(separatedBy: .newlines)
                .last?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? trimmed

            // "=" only triggers when it is trailing (at the end of the line)
            // and not part of theory/prose notes (e.g. "Force F = ma").
            let isProse = MathEvaluator.isTheoryOrProseContext(trimmed)
            let hasEquals = !isProse && (
                lastLineTrimmed.hasSuffix("=")
                || MathInkParser.looksLikeEqualsAsk(inkToRead)
            )

            if hasEquals {
                self.renderer.beginAnalyzing(strokes: inkToRead)
                self.setReadingBanner(true)
                analyzing = true
            }

            // Prefer a full-line reading when "=" or "?" is only in the latest
            // strokes (so jotting "=" or "?" beside an earlier note reads the
            // entire line cleanly).
            var fullLineText: String?
            var lineCandidates: [String] = []
            var lineMatesStrokes: [PKStroke] = []
            let standaloneQuestion = !hasEquals && PenpalInteractionPolicy.isStandaloneQuestionMark(trimmed)
            if hasEquals || standaloneQuestion {
                let lineMates = InkAnalyzer.horizontalLineMates(for: inkToRead, in: all)
                if lineMates.count > inkToRead.count {
                    let recognizedLine = await InkRecognizer.recognizeCandidates(
                        strokes: lineMates,
                        traits: traits,
                        recognitionLanguages: recognitionLanguages)
                    guard self.loadGeneration == gen else { return }
                    lineCandidates = recognizedLine
                    lineMatesStrokes = lineMates
                    fullLineText = recognizedLine.first?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if hasEquals && mathematicianMode {
                        self.renderer.beginAnalyzing(strokes: lineMates)
                        analyzing = true
                        self.setReadingBanner(true)
                    }
                }
            }

            let bestText = (fullLineText?.isEmpty == false ? fullLineText! : trimmed)
            let activeStrokes = (!lineMatesStrokes.isEmpty && fullLineText?.isEmpty == false)
                ? lineMatesStrokes
                : inkToRead
            let activePlacement: ReplyPlacement = {
                guard !lineMatesStrokes.isEmpty, fullLineText?.isEmpty == false else {
                    return placement
                }
                return InkAnalyzer.placement(
                    newStrokes: lineMatesStrokes,
                    previousBottom: self.lastReplyBottom,
                    pageBounds: virtualBounds,
                    leftMargin: self.leftMargin,
                    lineGap: self.lineGap,
                    rulesTopInset: self.rulesTopInset,
                    occupiedStrokes: all,
                    preferredXHeight: self.lineRelativeXHeight
                ) ?? placement
            }()

            // Explicit dock tap (`!auto`) dispatches specialist capabilities
            // immediately. Pause scans (`auto`) NEVER fire model-backed
            // capabilities directly — they evaluate local "=" math below and
            // otherwise float the whisper-quiet in-place `InkPromptChip`.
            if !auto {
                if self.penpalEnabled,
                   PenpalAPI.shouldGenerateInteractive(
                       message: bestText,
                       capability: self.settings.capability
                   ) {
                    guard !bestText.isEmpty else {
                        self.lastReplyStrokeCount = newStart
                        self.onStatus?("Write what you'd like to make interactive.")
                        return
                    }
                    guard self.settings.useBrain else {
                        self.lastReplyStrokeCount = newStart
                        self.onStatus?(
                            "Interactive blocks need the brain — enable it in Settings → Behavior."
                        )
                        return
                    }
                    self.requestInteractive(
                        bestText,
                        placement: activePlacement,
                        sourceStrokes: activeStrokes
                    )
                    return
                }

                if languageMode {
                    guard !bestText.isEmpty else {
                        self.lastReplyStrokeCount = newStart
                        self.onStatus?("Write a sentence to practise.")
                        return
                    }
                    guard self.settings.useBrain else {
                        self.lastReplyStrokeCount = newStart
                        self.onStatus?(
                            "Language Partner needs the brain — enable it in Settings → Behavior."
                        )
                        return
                    }
                    self.requestLanguageTurn(
                        bestText,
                        placement: activePlacement,
                        sourceBounds: activePlacement.newInkBounds,
                        sourceStrokes: activeStrokes
                    )
                    return
                }

                if debateMode {
                    guard !bestText.isEmpty else {
                        self.lastReplyStrokeCount = newStart
                        self.onStatus?("Write the claim you'd like challenged.")
                        return
                    }
                    guard self.settings.useBrain else {
                        self.lastReplyStrokeCount = newStart
                        self.onStatus?(
                            "Debate Partner needs the brain — enable it in Settings → Behavior."
                        )
                        return
                    }
                    self.requestDebateTurn(bestText, placement: activePlacement,
                                           sourceStrokes: activeStrokes)
                    return
                }

                if arrangerMode {
                    guard !bestText.isEmpty else {
                        self.lastReplyStrokeCount = newStart
                        self.onStatus?("Write a topic, then tap Compose or box it.")
                        return
                    }
                    guard self.settings.useBrain else {
                        self.lastReplyStrokeCount = newStart
                        self.onStatus?(
                            "The arranger needs the brain — enable it in Settings → Behavior."
                        )
                        return
                    }
                    self.lastReplyBottom = max(self.lastReplyBottom,
                                               activePlacement.newInkBounds.maxY)
                    self.requestArrangedPage(bestText)
                    return
                }

                if illustratorMode {
                    guard !bestText.isEmpty else {
                        self.lastReplyStrokeCount = newStart
                        self.onStatus?("Write what you'd like me to draw, then tap Sketch or box it.")
                        return
                    }
                    if let body = GraphPlotter.functionBody(in: bestText),
                       self.drawGraph(of: body) {
                        return
                    }
                    guard self.settings.useBrain else {
                        self.lastReplyStrokeCount = newStart
                        self.onStatus?(
                            "Illustrator needs the brain — enable it in Settings → Behavior."
                        )
                        return
                    }
                    self.requestIllustration(bestText, refusalPlacement: activePlacement)
                    return
                }
            }

            // Local on-device "=" math runs on pause in Penpal-off, Companion,
            // and Mathematician (instant, offline, zero network cost).
            let allowLocalMath = !penpalEnabled || settings.capability == "companion" || mathematicianMode
            var resolvedVariables: [String: Double] = [:]
            var resolvedHit: (hit: (expression: String, answer: String), strokes: [PKStroke])?
            var mathCandidates: [String] = []
            var lineMathCandidates: [String] = []
            let startsWithContinuationOp = lastLineTrimmed.first.map {
                "+-*×/÷^".contains($0)
            } ?? false

            if allowLocalMath && hasEquals {
                let structured = await MathInkParser.parse(strokes: inkToRead, traits: traits)
                guard self.loadGeneration == gen else { return }
                let lineStructured: String? = !lineMatesStrokes.isEmpty
                    ? await MathInkParser.parse(strokes: lineMatesStrokes, traits: traits)
                    : nil
                guard self.loadGeneration == gen else { return }

                mathCandidates = Self.withTrailingEquals(
                    [structured].compactMap { $0 } + candidates, force: true)
                lineMathCandidates = lineMatesStrokes.isEmpty
                    ? []
                    : Self.withTrailingEquals(
                        [lineStructured].compactMap { $0 } + lineCandidates,
                        force: true)

                resolvedHit = {
                    if startsWithContinuationOp, !lineMathCandidates.isEmpty {
                        if let h = Self.calculatorHit(in: lineMathCandidates) {
                            return (h, lineMatesStrokes)
                        }
                        if let h = Self.calculatorHit(in: mathCandidates) {
                            return (h, inkToRead)
                        }
                        return nil
                    }
                    if let h = Self.calculatorHit(in: mathCandidates) {
                        return (h, inkToRead)
                    }
                    if !lineMathCandidates.isEmpty,
                       let h = Self.calculatorHit(in: lineMathCandidates) {
                        return (h, lineMatesStrokes)
                    }
                    return nil
                }()

                // Page-level math variables ("r = 5" above, then "2*pi*r =" here).
                if resolvedHit == nil {
                    let probeCandidates = (startsWithContinuationOp && !lineMathCandidates.isEmpty)
                        ? lineMathCandidates : mathCandidates
                    let needsVars = probeCandidates.contains { cand in
                        let body = cand.hasSuffix("=") ? String(cand.dropLast()) : cand
                        return !body.contains("=") && MathEvaluator.hasFreeVariable(body)
                    }
                    if needsVars {
                        let targetStrokes = (startsWithContinuationOp && !lineMatesStrokes.isEmpty)
                            ? lineMatesStrokes : inkToRead
                        let targetRect = targetStrokes.reduce(CGRect.null) { $0.union($1.renderBounds) }
                        let pageVars = await self.scanPageVariables(above: targetRect.minY,
                                                                    in: all,
                                                                    excluding: targetStrokes,
                                                                    traits: traits)
                        guard self.loadGeneration == gen else { return }
                        if !pageVars.isEmpty {
                            if let h = Self.calculatorHit(in: probeCandidates, variables: pageVars) {
                                resolvedHit = (h, targetStrokes)
                                resolvedVariables = pageVars
                            } else if !lineMathCandidates.isEmpty,
                                      let h = Self.calculatorHit(in: lineMathCandidates, variables: pageVars) {
                                resolvedHit = (h, lineMatesStrokes)
                                resolvedVariables = pageVars
                            }
                        }
                    }
                }
            }

            // Local calculator hit — works in Penpal-off, Companion, and Mathematician.
            if let resolved = resolvedHit {
                self.onPlottableFunctionChange?(GraphPlotter.plottableExpression(from: resolved.hit.expression))
                if self.settings.confirmBeforeSolving {
                    self.previewAnswer(answer: resolved.hit.answer,
                                       placement: activePlacement,
                                       sourceStrokes: resolved.strokes)
                }
                if self.offerCalculation(expression: resolved.hit.expression,
                                         answer: resolved.hit.answer,
                                         placement: activePlacement,
                                         strokes: resolved.strokes,
                                         variables: resolvedVariables) {
                    releaseAnalyzing = false
                }
                return
            }

            // Plausible arithmetic ending in "=" that couldn't compute cleanly
            // (likely an OCR slip on a digit): float the editable MathIntentChip.
            if allowLocalMath && hasEquals && !mathematicianMode {
                let reviewCandidates = (startsWithContinuationOp && !lineMathCandidates.isEmpty)
                    ? lineMathCandidates : mathCandidates
                let reviewStrokes = (startsWithContinuationOp && !lineMatesStrokes.isEmpty)
                    ? lineMatesStrokes : inkToRead
                if let expr = Self.bestEqualsExpression(in: reviewCandidates)
                    ?? (trimmed.isEmpty ? nil : Self.ensureTrailingEquals(trimmed)),
                   MathEvaluator.isPlausibleArithmeticAttempt(expr) {
                    if self.offerCalculation(expression: expr, answer: nil,
                                             placement: activePlacement, strokes: reviewStrokes) {
                        releaseAnalyzing = false
                    }
                    return
                }
            }

            // Pause path (`auto == true`): NEVER consume the ink or fire the
            // brain uninvited. Restore `lastReplyStrokeCount` and offer the
            // whisper-quiet in-place `InkPromptChip` when the policy approves.
            if auto {
                self.lastReplyStrokeCount = newStart
                self.offerInlinePromptChipIfAppropriate(
                    text: bestText,
                    strokes: activeStrokes,
                    placement: activePlacement,
                    hasTrailingEquals: hasEquals,
                    expectedStrokeCount: expectedStrokeCount,
                    generation: gen
                )
                return
            }

            // Explicit Mathematician tap (`!auto`).
            if mathematicianMode {
                if let body = GraphPlotter.functionBody(in: bestText),
                   self.drawGraph(of: body) {
                    return
                }
                var mathQuery = bestText
                if hasEquals {
                    mathQuery = Self.ensureTrailingEquals(bestText)
                }
                guard !mathQuery.isEmpty else {
                    self.lastReplyStrokeCount = newStart
                    self.onStatus?("Write a problem, then tap Solve or box it.")
                    return
                }
                self.onPlottableFunctionChange?(GraphPlotter.plottableExpression(from: mathQuery))
                guard self.settings.useBrain else {
                    self.lastReplyStrokeCount = newStart
                    self.onStatus?("Solving this needs the brain — enable it in Settings → Behavior.")
                    return
                }
                self.askBrain(mathQuery, placement: activePlacement,
                              capability: "mathematician", fallbackInk: nil)
                return
            }

            guard self.penpalEnabled else {
                self.lastReplyStrokeCount = newStart
                return
            }

            // Explicit Companion tap (`!auto`).
            if let body = GraphPlotter.functionBody(in: bestText),
               self.drawGraph(of: body) {
                return
            }
            if (bestText.hasSuffix("=") || PenpalInteractionPolicy.isSymbolicMathEquation(bestText)),
               self.looksLikeMath(bestText),
               self.settings.useBrain {
                self.askBrain(bestText, placement: activePlacement,
                              capability: "mathematician", fallbackInk: nil)
                return
            }

            guard !bestText.isEmpty else {
                self.lastReplyStrokeCount = newStart
                self.onStatus?("I couldn’t read that. Try boxing the question, then ask again.")
                return
            }
            guard self.settings.useBrain else {
                self.renderLocalReply(placement: activePlacement, newStrokes: activeStrokes)
                return
            }
            self.askBrain(bestText, placement: activePlacement,
                          capability: self.settings.capability, fallbackInk: activeStrokes)
        }
    }

    // MARK: - In-place prompt cue (`InkPromptChip`)

    /// Evaluates newly paused handwriting through `PenpalInteractionPolicy` and
    /// floats a quiet action pill right beside the ink when warranted — staying
    /// completely silent on passive notes or doodle strokes.
    private func offerInlinePromptChipIfAppropriate(
        text: String,
        strokes: [PKStroke],
        placement: ReplyPlacement,
        hasTrailingEquals: Bool,
        expectedStrokeCount: Int,
        generation: Int
    ) {
        guard loadGeneration == generation,
              penpalEnabled,
              !smartShapesMode,
              !isPageEditMode,
              !brainBusy,
              !renderer.isWriting,
              pendingBake == nil,
              intentChip == nil,
              canvas.drawing.strokes.count == expectedStrokeCount,
              snoozedPromptStrokeCount != expectedStrokeCount else {
            return
        }

        let plottable = GraphPlotter.plottableExpression(from: text)
        let isProse = MathEvaluator.isTheoryOrProseContext(text)
        let mathLike = looksLikeMath(text)
        let lineCount = InkAnalyzer.clusterLines(strokes).count
        let isMultiLineMath = lineCount >= 2 && mathLike

        guard let decision = PenpalInteractionPolicy.evaluatePause(
            text: text,
            capability: settings.capability,
            penpalEnabled: penpalEnabled,
            inlineCueEnabled: settings.showInlinePromptChip,
            autoFlowEnabled: settings.autoReplyInConversation,
            hasTrailingEquals: hasTrailingEquals,
            plottableExpression: plottable,
            looksLikeMath: mathLike,
            isTheoryOrProse: isProse,
            isMultiLineMathWorking: isMultiLineMath
        ) else {
            return
        }

        dismissPromptChip(animated: false, snooze: false)
        if let plottable {
            onPlottableFunctionChange?(plottable)
        }

        let chip = InkPromptChip(decision: decision)
        let chipGen = loadGeneration
        chip.onSelect = { [weak self, weak chip] action in
            guard let self, self.loadGeneration == chipGen else { return }
            self.promptChip = nil
            let anchorCanvas = placement.detectedLines
                .max(by: { $0.rect.maxY < $1.rect.maxY })?.rect ?? placement.newInkBounds
            let target = self.canvas.convert(
                CGPoint(x: anchorCanvas.midX, y: anchorCanvas.maxY),
                to: self
            )
            let dispatch = { [weak self] in
                guard let self, self.loadGeneration == chipGen else { return }
                self.executePromptAction(
                    action,
                    text: text,
                    strokes: strokes,
                    placement: placement,
                    hasTrailingEquals: hasTrailingEquals
                )
            }
            if let chip {
                chip.dismissToward(target, completion: dispatch)
            } else {
                dispatch()
            }
        }
        chip.onDismiss = { [weak self] userInitiated in
            guard let self else { return }
            self.promptChip = nil
            if userInitiated {
                self.snoozedPromptStrokeCount = self.canvas.drawing.strokes.count
            }
        }

        let inkRect = placement.detectedLines
            .max(by: { $0.rect.maxY < $1.rect.maxY })?.rect ?? placement.newInkBounds
        let anchor = canvas.convert(inkRect, to: self)
        let safeTop = max(72, safeAreaInsets.top + 68)
        let safeBottom = max(bottomChromeInset + 12, 88)
        chip.present(
            in: self,
            near: anchor,
            visibleRect: bounds,
            topInset: safeTop,
            bottomInset: safeBottom
        )
        promptChip = chip
    }

    /// Executes an action chosen from the in-place `InkPromptChip` (or its
    /// one-shot capability override menu, or conversational Auto-flow).
    private func executePromptAction(
        _ action: InkPromptAction,
        text: String,
        strokes: [PKStroke],
        placement: ReplyPlacement,
        hasTrailingEquals: Bool
    ) {
        guard !brainBusy, !renderer.isWriting, pendingBake == nil else {
            onStatus?("Wait for the current reply to finish.")
            return
        }
        idleTimer?.invalidate()
        snoozedPromptStrokeCount = nil
        lastReplyStrokeCount = canvas.drawing.strokes.count
        TourEventBus.shared.emit(.askTapped)

        switch action {
        case .graph(let expression):
            _ = drawGraph(of: expression)

        case .checkWork:
            let region = strokes.reduce(CGRect.null) { $0.union($1.renderBounds) }
            checkWorking(in: region, strokes: strokes)

        case .ask(let targetCapability):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                onStatus?("I couldn’t read that. Try boxing the question.")
                return
            }

            switch targetCapability {
            case "mathematician":
                let query = hasTrailingEquals ? Self.ensureTrailingEquals(trimmed) : trimmed
                onPlottableFunctionChange?(GraphPlotter.plottableExpression(from: query))
                guard settings.useBrain else {
                    onStatus?("Solving this needs the brain — enable it in Settings → Behavior.")
                    return
                }
                askBrain(query, placement: placement,
                         capability: "mathematician", fallbackInk: nil)

            case "illustrator":
                if let body = GraphPlotter.functionBody(in: trimmed),
                   drawGraph(of: body) {
                    return
                }
                guard settings.useBrain else {
                    onStatus?("Illustrator needs the brain — enable it in Settings → Behavior.")
                    return
                }
                requestIllustration(trimmed, refusalPlacement: placement)

            case "interactive":
                guard settings.useBrain else {
                    onStatus?("Interactive blocks need the brain — enable it in Settings → Behavior.")
                    return
                }
                requestInteractive(trimmed, placement: placement, sourceStrokes: strokes)

            case "language":
                guard settings.useBrain else {
                    onStatus?("Language Partner needs the brain — enable it in Settings → Behavior.")
                    return
                }
                requestLanguageTurn(
                    trimmed,
                    placement: placement,
                    sourceBounds: placement.newInkBounds,
                    sourceStrokes: strokes
                )

            case "debate":
                guard settings.useBrain else {
                    onStatus?("Debate Partner needs the brain — enable it in Settings → Behavior.")
                    return
                }
                requestDebateTurn(trimmed, placement: placement, sourceStrokes: strokes)

            case "arranger":
                guard settings.useBrain else {
                    onStatus?("The arranger needs the brain — enable it in Settings → Behavior.")
                    return
                }
                lastReplyBottom = max(lastReplyBottom, placement.newInkBounds.maxY)
                requestArrangedPage(trimmed)

            default: // "companion"
                if PenpalAPI.shouldGenerateInteractive(message: trimmed, capability: "companion") {
                    guard settings.useBrain else {
                        onStatus?("Interactive blocks need the brain — enable it in Settings → Behavior.")
                        return
                    }
                    requestInteractive(trimmed, placement: placement, sourceStrokes: strokes)
                    return
                }
                guard settings.useBrain else {
                    renderLocalReply(placement: placement, newStrokes: strokes)
                    return
                }
                askBrain(trimmed, placement: placement,
                         capability: "companion", fallbackInk: strokes)
            }
        }
    }

    /// OCR often drops the trailing "=". When geometry already saw one, put it back.
    private static func ensureTrailingEquals(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return "=" }
        return t.hasSuffix("=") ? t : t + "="
    }

    private static func withTrailingEquals(_ candidates: [String], force: Bool) -> [String] {
        guard force else { return candidates }
        var seen = Set<String>()
        var out: [String] = []
        for c in candidates {
            let e = ensureTrailingEquals(c)
            guard !e.isEmpty, seen.insert(e).inserted else { continue }
            out.append(e)
        }
        return out
    }

    /// Prefer a candidate that looks like a real expression (not bare "=").
    private static func bestEqualsExpression(in candidates: [String]) -> String? {
        let usable = candidates
            .map { ensureTrailingEquals($0) }
            .filter { $0 != "=" && $0.count > 1 }
        return usable.first
    }

    /// Tries the calculator against every reading. The FIRST candidate is
    /// privileged — that's the structured stroke-geometry parse, which reads
    /// fractions and operators far more reliably than sentence OCR. The rest
    /// are tried most-math-looking first ("2^10" beats "210"), so one bad
    /// reading doesn't sink a solvable expression — or worse, silently
    /// compute the wrong one.
    private static func calculatorHit(in candidates: [String],
                                      variables: [String: Double] = [:])
        -> (expression: String, answer: String)? {
        func mathScore(_ s: String) -> Int {
            s.reduce(0) { "^*/+-()%!".contains($1) ? $0 + 2 : ($1.isNumber ? $0 + 1 : $0) }
        }
        func attempt(_ candidate: String) -> (String, String)? {
            let text = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let answer = MathEvaluator.instantAnswer(for: text, variables: variables) else { return nil }
            return (text, answer)
        }
        if let first = candidates.first, let hit = attempt(first) { return hit }
        for candidate in candidates.dropFirst()
            .sorted(by: { mathScore($0) > mathScore($1) }) {
            if let hit = attempt(candidate) { return hit }
        }
        return nil
    }

    /// Scans recent lines ABOVE `cutoffY` on the page for variable definitions
    /// (e.g. `r = 5`, `a = 3`, `b = 2a`) so expressions below can use them live.
    @MainActor
    private func scanPageVariables(above cutoffY: CGFloat,
                                   in all: [PKStroke],
                                   excluding current: [PKStroke],
                                   traits: UITraitCollection) async -> [String: Double] {
        let excludedBounds = current.map(\.renderBounds)
        let priorStrokes = all.filter { stroke in
            let rb = stroke.renderBounds
            guard rb.maxY < cutoffY - 4 else { return false }
            return !excludedBounds.contains(rb)
        }
        guard !priorStrokes.isEmpty else { return [:] }
        // Cluster into lines and examine the most recent 8 lines above the ask.
        let lines = InkAnalyzer.clusterLines(priorStrokes)
            .sorted { $0.rect.midY < $1.rect.midY }
            .suffix(8)
        var recognizedLines: [String] = []
        for line in lines {
            let band = line.rect.insetBy(dx: -4, dy: -4)
            let lineStrokes = priorStrokes.filter { band.intersects($0.renderBounds) }
            guard lineStrokes.count >= 2, lineStrokes.count <= 36 else { continue }
            let cands = await InkRecognizer.recognizeCandidates(
                strokes: lineStrokes,
                traits: traits,
                recognitionLanguages: ["en-US"]
            )
            if let first = cands.first?.trimmingCharacters(in: .whitespacesAndNewlines),
               !first.isEmpty {
                recognizedLines.append(first)
            }
        }
        return MathEvaluator.extractVariables(from: recognizedLines)
    }

    /// Requests a perspective-labelled counterargument. This is deliberately
    /// separate from Mathematician: no verified styling and no verdict.
    private func requestDebateTurn(
        _ message: String,
        placement: ReplyPlacement,
        sourceStrokes: [PKStroke] = []
    ) {
        idleTimer?.invalidate()
        guard !brainBusy, !renderer.isWriting, pendingBake == nil else {
            onStatus?("Wait for the current reply to finish.")
            return
        }
        guard settings.useBrain else {
            onStatus?("Debate Partner needs the brain — enable it in Settings → Behavior.")
            return
        }
        guard readyForCloudRequest(feature: .writing, retry: { [weak self] in
            self?.requestDebateTurn(message, placement: placement, sourceStrokes: sourceStrokes)
        }) else { return }

        brainBusy = true
        onThinkingChange?(true)
        onWritingStateChange?(true)
        onStatus?("")
        let gen = loadGeneration

        Task { @MainActor in
            let store = ConversationStore.shared
            do {
                let turn = try await PenpalAPI.debateTurn(
                    message: message,
                    history: store.historyForAPI(),
                    baseURL: self.settings.apiBaseURL
                )
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                self.onThinkingChange?(false)
                store.append(role: "user", content: message)
                store.append(role: "assistant", content: turn.inkText)
                self.renderReply(
                    turn.inkText,
                    placement: placement,
                    matchStrokes: sourceStrokes,
                    purpose: .debate
                )
            } catch {
                guard self.loadGeneration == gen else { return }
                self.abandonPendingBox()
                self.brainBusy = false
                self.onThinkingChange?(false)
                self.onWritingStateChange?(false)
                self.onStatus?(PenpalError.message(for: error))
            }
        }
    }

    /// Requests a conversational reply plus one high-confidence correction.
    /// The correction marks the learner's ink but never replaces it.
    private func requestLanguageTurn(
        _ message: String,
        placement: ReplyPlacement,
        sourceBounds: CGRect,
        sourceStrokes: [PKStroke] = []
    ) {
        idleTimer?.invalidate()
        guard !brainBusy, !renderer.isWriting, pendingBake == nil else {
            onStatus?("Wait for the current reply to finish.")
            return
        }
        guard settings.useBrain else {
            onStatus?(
                "Language Partner needs the brain — enable it in Settings → Behavior."
            )
            return
        }
        guard readyForCloudRequest(feature: .writing, retry: { [weak self] in
            self?.requestLanguageTurn(
                message,
                placement: placement,
                sourceBounds: sourceBounds,
                sourceStrokes: sourceStrokes
            )
        }) else { return }

        brainBusy = true
        onThinkingChange?(true)
        onWritingStateChange?(true)
        onStatus?("")
        let gen = loadGeneration

        Task { @MainActor in
            let store = ConversationStore.shared
            do {
                let turn = try await PenpalAPI.languageTurn(
                    message: message,
                    language: self.settings.targetLanguage,
                    history: store.historyForAPI(),
                    baseURL: self.settings.apiBaseURL
                )
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                self.onThinkingChange?(false)
                store.append(role: "user", content: message)
                store.append(role: "assistant", content: turn.reply)
                self.showLanguageTurn(
                    turn,
                    placement: placement,
                    sourceBounds: sourceBounds,
                    sourceStrokes: sourceStrokes
                )
            } catch {
                guard self.loadGeneration == gen else { return }
                self.abandonPendingBox()
                self.brainBusy = false
                self.onThinkingChange?(false)
                self.onWritingStateChange?(false)
                self.onStatus?(PenpalError.message(for: error))
            }
        }
    }

    private func showLanguageTurn(
        _ turn: PenpalAPI.LanguageTurn,
        placement: ReplyPlacement,
        sourceBounds: CGRect,
        sourceStrokes: [PKStroke]
    ) {
        guard turn.correction.found_error, !turn.correction.note.isEmpty else {
            renderReply(
                turn.reply,
                placement: placement,
                matchStrokes: sourceStrokes,
                purpose: .language
            )
            return
        }

        StudyPlanner.shared.recordMistake(
            topic: "Language: \(turn.correction.skill)",
            mistake: turn.correction.reason
        )

        let markedBounds = (!sourceBounds.isNull && sourceBounds.width > 2)
            ? sourceBounds : placement.newInkBounds
        renderer.markLine(markedBounds)

        let correctionXHeight = max(10, placement.xHeight * 0.78)
        let correctionWidth = min(
            240,
            Self.estimatedWidth(
                of: turn.correction.note,
                xHeight: correctionXHeight
            )
        )
        let inlineX = markedBounds.maxX + correctionXHeight
        let fitsInline = !markedBounds.isNull
            && inlineX + correctionWidth <= placement.maxX
        let correctionOrigin = fitsInline
            ? CGPoint(x: inlineX, y: markedBounds.maxY)
            : placement.origin
        let correctionPlacement = ReplyPlacement(
            origin: correctionOrigin,
            xHeight: correctionXHeight,
            maxX: placement.maxX,
            maxY: placement.maxY,
            newInkBounds: markedBounds,
            detectedLines: placement.detectedLines,
            needsNewPage: placement.needsNewPage
        )

        renderReply(
            turn.correction.note,
            placement: correctionPlacement,
            matchStrokes: sourceStrokes,
            purpose: .language
        ) { [weak self] in
            guard let self else { return }
            var replyPlacement = placement
            replyPlacement.origin.y = max(
                placement.origin.y,
                self.lastReplyBottom + self.lineGap
            )
            self.renderReply(
                turn.reply,
                placement: replyPlacement,
                matchStrokes: sourceStrokes,
                purpose: .language
            )
        }
    }

    /// Requests a structured line-art plan. Illustrator deliberately does not
    /// use the chat endpoint: prose and ordered geometry are different
    /// contracts. Unsafe imagery can still fail closed as a refusal.
    // MARK: - Arranger (PEN-40)

    /// Measurement bridge for `PageComposer`.
    ///
    /// The compositor is a pure solver with no idea what a letter looks like,
    /// so it asks here. Ink is measured by running the REAL typesetter with
    /// no vertical limit and reading where it stopped — an estimate would
    /// drift, and a drifting estimate is a collision.
    private func composerMetrics() -> SectionMetrics {
        let xHeight = lineRelativeXHeight
        let gap = lineGap
        let messiness = self.messiness
        let useHand = settings.replyStyle != "font"
        let flowMode: HandwritingFlowMode = settings.naturalHandwritingFlow ? .natural : .strict
        return SectionMetrics(
            inkHeight: { text, width in
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return 0 }
                let laid = StrokeFont.layout(
                    text: trimmed,
                    origin: CGPoint(x: 0, y: xHeight),
                    xHeight: xHeight,
                    maxX: max(40, width),
                    lineGap: gap,
                    // No ceiling: we are measuring, not clipping. A maxY here
                    // would truncate the text and under-report its height.
                    maxY: .greatestFiniteMagnitude,
                    messiness: messiness,
                    useUserHand: useHand,
                    flowMode: flowMode
                )
                return max(gap, laid.bottomY + gap * 0.35)
            },
            blockHeight: { preferred, width in
                // The server already told the builder how much room it has
                // and clamped the answer to it, so a reported height is a
                // considered request, not a guess — honour it. The ceiling
                // here only stops a runaway value eating the whole page, and
                // scales with the column, since a wide block earns more
                // height than a narrow one.
                let ceiling = min(760, max(320, width * 0.95))
                return min(max(preferred > 0 ? preferred : 300, 160), ceiling)
            },
            diagramHeight: { aspect, width in
                // Keep the figure's proportions, but never let one drawing
                // eat a whole screen of page.
                min(max(width / max(0.25, aspect), 120), 560)
            }
        )
    }

    /// Compose and lay out a whole page: several specialists at once, then
    /// one solved arrangement.
    private func requestArrangedPage(_ message: String) {
        idleTimer?.invalidate()
        // Measured here, before the request, so every specialist can be told
        // the real size of the box it is building for. A block designed for
        // an imaginary viewport is the reason a generated animation lands
        // needing a manual resize.
        let usableWidth = max(220, bounds.width - leftMargin - 24)
        guard settings.useBrain else {
            onStatus?("The arranger needs the brain — enable it in Settings → Behavior.")
            return
        }
        guard readyForCloudRequest(feature: .arranger, retry: { [weak self] in
            self?.requestArrangedPage(message)
        }) else { return }
        guard !brainBusy, !renderer.isWriting, pendingBake == nil else {
            onStatus?("Wait for the current page to finish.")
            return
        }

        brainBusy = true
        onThinkingChange?(true)
        onWritingStateChange?(true)
        onStatus?("")
        let gen = loadGeneration

        Task { @MainActor in
            let store = ConversationStore.shared
            do {
                let page = try await PenpalAPI.arrange(
                    message: message,
                    conversationId: store.conversationId,
                    history: store.historyForAPI(),
                    baseURL: self.settings.apiBaseURL,
                    language: self.settings.targetLanguage,
                    mathDetail: self.settings.mathDetail,
                    illustrationQuality: self.settings.illustratorQuality,
                    pageWidth: usableWidth
                )
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                self.onThinkingChange?(false)
                store.append(role: "user", content: message)
                store.append(role: "assistant",
                             content: "\(page.reply) [Page: \(page.title)]")
                await self.layOutArrangedPage(page)
            } catch {
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                self.onThinkingChange?(false)
                self.onWritingStateChange?(false)
                self.onStatus?(PenpalError.message(for: error))
            }
        }
    }

    /// Solve the layout, then draw it in reading order.
    ///
    /// Sections are placed one at a time and in order even though their
    /// geometry is already known, because watching a page assemble the way a
    /// person would build it is most of what makes the result feel written
    /// rather than pasted.
    private func layOutArrangedPage(_ page: PenpalAPI.ArrangedPageResponse) async {
        let gen = loadGeneration
        let usableWidth = max(220, bounds.width - leftMargin - 24)
        let top = max(lastReplyBottom + lineGap * 1.5, rulesTopInset + lineGap)
        // Two columns is the most a handwritten page carries comfortably;
        // a wide landscape iPad earns a third.
        let columns = usableWidth >= 900 ? 3 : (usableWidth >= 460 ? 2 : 1)

        let composition = PageComposer.compose(
            sections: page.sections.map { $0.asArrangedSection() },
            template: page.resolvedTemplate,
            page: PageMetrics(originX: leftMargin,
                              contentWidth: usableWidth,
                              topY: top,
                              lineGap: lineGap,
                              gutter: min(24, lineGap),
                              maxColumns: columns,
                              promotionHeight: lineGap * 18),
            metrics: composerMetrics()
        )
        guard !composition.placements.isEmpty else {
            onWritingStateChange?(false)
            onStatus?("That page came back empty.")
            return
        }

        ensureRoom(below: composition.contentBottom + lineGap * 3)
        scrollToReveal(top)
        beginUndoableAction("Arrange Page")
        defer {
            if self.loadGeneration == gen {
                self.endUndoableAction()
            }
        }

        let byID = Dictionary(uniqueKeysWithValues:
            page.sections.map { ($0.id, $0) })

        for placed in composition.placements {
            guard self.loadGeneration == gen else { return }
            guard let section = byID[placed.id] else { continue }
            await drawArrangedSection(section, at: placed.frame)
        }
        guard self.loadGeneration == gen else { return }

        lastReplyBottom = composition.contentBottom
        lastReplyStrokeCount = canvas.drawing.strokes.count
        ensureRoom(below: composition.contentBottom + lineGap * 3)
        onWritingStateChange?(false)
        publishForVoiceOver(page.reply, isAnswer: true)
        if let failed = page.failed, failed > 0 {
            onStatus?("\(failed) part\(failed == 1 ? "" : "s") of that page "
                      + "couldn't be built.")
        }
    }

    /// Await one callback-based drawing step, but never wait forever.
    ///
    /// The renderer signals completion through a closure, and a write whose
    /// generation is superseded mid-flight may never call it. Sections are
    /// drawn in sequence, so one unfired callback would strand the rest of
    /// the page — and leave the "writing" indicator spinning with nothing
    /// coming. The deadline turns that into a skipped section instead.
    private func awaitDrawingStep(
        timeout: TimeInterval = 40,
        _ body: (@escaping () -> Void) -> Void
    ) async {
        /// Boxed so the callback and the deadline share one flag; both run on
        /// the main actor, so a plain class is enough.
        final class Once { var fired = false }
        let once = Once()

        await withCheckedContinuation { continuation in
            let resume = {
                guard !once.fired else { return }
                once.fired = true
                continuation.resume()
            }
            body(resume)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { resume() }
        }
    }

    /// Draw one solved section into its rectangle.
    private func drawArrangedSection(
        _ section: PenpalAPI.ArrangedPageSection,
        at frame: CGRect
    ) async {
        switch section.resolvedBlock {
        case .ink:
            let text = (section.text ?? "").trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            let placement = ReplyPlacement(
                // The rect's top is the top of the first line; the pen starts
                // one x-height down, on that line's baseline.
                origin: CGPoint(x: frame.minX,
                                y: frame.minY + lineRelativeXHeight),
                xHeight: lineRelativeXHeight,
                maxX: frame.maxX,
                maxY: frame.maxY + lineGap,
                newInkBounds: .zero,
                detectedLines: [],
                needsNewPage: false
            )
            await awaitDrawingStep { done in
                renderReply(text, placement: placement, completion: done)
            }

        case .diagram:
            guard let strokes = section.strokes, !strokes.isEmpty else { return }
            let baseWidth = max(1.2, lineRelativeXHeight * 0.09
                                * CGFloat(settings.penWidthScale))
            let plotted = IllustrationPlotter.strokes(
                from: strokes,
                in: frame,
                baseWidth: baseWidth
            )
            guard !plotted.isEmpty else { return }
            renderer.inkColor = displayInkColor(for: bakedInkColor)
            await awaitDrawingStep { done in
                renderer.write(
                    plotted,
                    baseWidth: baseWidth,
                    targetDuration: settings.replyWritingDuration,
                    onStrokeFinished: { [weak self] index in
                        guard let self, index < plotted.count else { return }
                        if !self.bakeStroke(plotted[index], baseWidth: baseWidth,
                                            color: self.bakedInkColor) {
                            self.renderer.drawStatic([plotted[index]],
                                                     baseWidth: baseWidth)
                        }
                    },
                    completion: done
                )
            }

        case .interactive:
            guard let html = section.html, !html.isEmpty else { return }
            let gen = loadGeneration
            let blockID = UUID()
            let runtime = await prepareInteractiveRuntime(
                blockID: blockID,
                title: section.title ?? "Interactive",
                manifest: section.manifest ?? .empty
            )
            guard loadGeneration == gen else { return }
            insertCodeBlock(html: html,
                            kind: .interactive,
                            preferredHeight: frame.height,
                            id: blockID,
                            runtime: runtime,
                            exactFrame: frame)

        case .table, .checklist:
            let body = (section.text ?? "").trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return }
            insertCodeBlock(
                html: section.resolvedBlock == .table
                    ? CodedPaper.tableBlockHTML(from: body)
                    : CodedPaper.checklistBlockHTML(from: body),
                kind: section.resolvedBlock == .table ? .table : .checklist,
                preferredHeight: frame.height,
                exactFrame: frame)
        }
    }

    private func requestIllustration(
        _ message: String,
        refusalPlacement: ReplyPlacement? = nil
    ) {
        idleTimer?.invalidate()
        guard !brainBusy, !renderer.isWriting, pendingBake == nil else {
            onStatus?("Wait for the current drawing to finish.")
            return
        }
        guard settings.useBrain else {
            onStatus?("Illustrator needs the brain — enable it in Settings → Behavior.")
            return
        }
        guard readyForCloudRequest(feature: .illustration, retry: { [weak self] in
            self?.requestIllustration(message, refusalPlacement: refusalPlacement)
        }) else { return }

        brainBusy = true
        onThinkingChange?(true)
        onWritingStateChange?(true)
        onStatus?("")
        let gen = loadGeneration

        Task { @MainActor in
            let store = ConversationStore.shared
            do {
                let illustration = try await PenpalAPI.illustrate(
                    message: message,
                    quality: self.settings.illustratorQuality,
                    baseURL: self.settings.apiBaseURL
                )
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                self.onThinkingChange?(false)
                store.append(role: "user", content: message)

                if illustration.isRefusal {
                    let refusal = illustration.message
                        ?? "I can't draw that."
                    store.append(role: "assistant", content: refusal)
                    self.onWritingStateChange?(false)
                    if let placement = refusalPlacement {
                        self.renderReply(refusal, placement: placement, matchStrokes: [])
                    } else {
                        self.writeReplyText(refusal)
                    }
                    return
                }

                let label = illustration.label ?? "illustration"
                store.append(role: "assistant", content: "I drew \(label).")
                if !self.drawIllustration(illustration) {
                    self.abandonPendingBox()
                    self.onWritingStateChange?(false)
                }
            } catch {
                guard self.loadGeneration == gen else { return }
                self.abandonPendingBox()
                self.brainBusy = false
                self.onThinkingChange?(false)
                self.onWritingStateChange?(false)
                self.onStatus?(PenpalError.message(for: error))
            }
        }
    }

    /// Sends recognized ink to the brain and writes the reply. `fallbackInk`
    /// non-nil means "keep the conversation alive with a local line on
    /// failure" (companion); nil means fail silently with a status (math).
    private func askBrain(_ message: String, placement: ReplyPlacement,
                          capability: String, fallbackInk: [PKStroke]?) {
        guard readyForCloudRequest(feature: .writing, retry: { [weak self] in
            self?.askBrain(message, placement: placement, capability: capability, fallbackInk: fallbackInk)
        }) else { return }
        onThinkingChange?(true)
        onWritingStateChange?(true)
        onStatus?("")
        brainBusy = true
        let gen = loadGeneration
        Task { @MainActor in
            let store = ConversationStore.shared
            let history = store.historyForAPI()
            do {
                let reply = try await PenpalAPI.chat(
                    message: message,
                    conversationId: store.conversationId,
                    history: history,
                    baseURL: self.settings.apiBaseURL,
                    capability: capability,
                    mood: self.settings.companionMood,
                    customMood: self.settings.customMoodText,
                    mathDetail: self.settings.mathDetail
                )
                guard self.loadGeneration == gen else { return }
                store.append(role: "user", content: message)
                store.append(role: "assistant", content: reply)
                self.onThinkingChange?(false)
                self.onWritingStateChange?(false)
                self.renderReply(reply, placement: placement,
                                 matchStrokes: fallbackInk ?? [],
                                 purpose: capability == "mathematician" ? .math : .assistant)
                // Safe to clear here: renderReply sets pendingBake
                // synchronously, so the replyNow guard stays closed until
                // the ink is fully baked.
                self.brainBusy = false
            } catch {
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                self.onThinkingChange?(false)
                self.onWritingStateChange?(false)
                self.onStatus?(PenpalError.message(for: error))
                if let ink = fallbackInk {
                    self.renderLocalReply(placement: placement, newStrokes: ink)
                }
            }
        }
    }

    private func requestInteractive(
        _ message: String,
        placement: ReplyPlacement?,
        sourceStrokes: [PKStroke]
    ) {
        guard !brainBusy, !renderer.isWriting, pendingBake == nil else {
            onStatus?("Wait for the current reply to finish.")
            return
        }
        guard settings.useBrain else {
            onStatus?(
                "Interactive blocks need the brain — enable it in Settings → Behavior."
            )
            return
        }
        guard readyForCloudRequest(feature: .interactive, retry: { [weak self] in
            self?.requestInteractive(message, placement: placement, sourceStrokes: sourceStrokes)
        }) else { return }
        onThinkingChange?(true)
        onWritingStateChange?(true)
        onStatus?("")
        brainBusy = true
        let gen = loadGeneration

        Task { @MainActor [weak self] in
            guard let self else { return }
            let store = ConversationStore.shared
            do {
                let result = try await PenpalAPI.interactive(
                    message: message,
                    conversationId: store.conversationId,
                    history: store.historyForAPI(),
                    baseURL: self.settings.apiBaseURL,
                    capability: self.settings.capability,
                    language: self.settings.targetLanguage,
                    mathDetail: self.settings.mathDetail
                )
                guard self.loadGeneration == gen else { return }
                let blockID = UUID()
                let runtime = await self.prepareInteractiveRuntime(
                    blockID: blockID,
                    title: result.title,
                    manifest: result.manifest ?? .empty
                )
                guard self.loadGeneration == gen else { return }
                self.onThinkingChange?(false)
                self.onWritingStateChange?(false)
                store.append(role: "user", content: message)
                store.append(
                    role: "assistant",
                    content: "\(result.reply) [Interactive: \(result.title)]"
                )

                if let placement {
                    self.renderReply(
                        result.reply,
                        placement: placement,
                        matchStrokes: sourceStrokes
                    )
                } else {
                    self.writeReplyText(result.reply)
                }
                self.afterWriting { [weak self] in
                    guard let self, self.loadGeneration == gen else { return }
                    self.insertGeneratedInteractiveBlock(
                        id: blockID,
                        html: result.html,
                        preferredHeight: CGFloat(result.preferred_height),
                        runtime: runtime
                    )
                }
                self.brainBusy = false
            } catch {
                guard self.loadGeneration == gen else { return }
                self.abandonPendingBox()
                self.brainBusy = false
                self.onThinkingChange?(false)
                self.onWritingStateChange?(false)
                self.onStatus?(PenpalError.message(for: error))
            }
        }
    }

    private func prepareInteractiveRuntime(
        blockID: UUID,
        title: String,
        manifest: InteractiveManifest,
        existing: InteractiveRuntimeMetadata? = nil
    ) async -> InteractiveRuntimeMetadata {
        var runtime = existing
            ?? InteractiveRuntimeMetadata(title: title, manifest: manifest)
        runtime.title = title
        runtime.manifest = manifest
        let requestedDomains = Set(manifest.domains.compactMap {
            InteractiveRuntimePolicy.normalizePublicHost($0.host)
        })
        let requestedCapabilities = Set(manifest.capabilities.map(\.id))
        runtime.allowedDomains.removeAll { !requestedDomains.contains($0) }
        runtime.allowedCapabilities.removeAll {
            !requestedCapabilities.contains($0)
        }
        for request in manifest.domains {
            guard let host = InteractiveRuntimePolicy.normalizePublicHost(request.host) else {
                continue
            }
            let target = InteractivePermissionTarget.domain(
                host: host,
                reason: request.reason
            )
            if runtime.allowedDomains.contains(host)
                || InteractiveRuntimeStorage.domains(for: blockID).contains(host)
                || InteractiveRuntimeStorage.isDenied(target, for: blockID) {
                continue
            }
            let decision = await requestInteractivePermission(
                blockID: blockID,
                title: title,
                target: target
            )
            switch decision {
            case .allowOnce:
                InteractiveRuntimeStorage.allowOnce(target, for: blockID)
            case .alwaysAllow:
                runtime.allowedDomains.append(host)
            case .deny:
                InteractiveRuntimeStorage.deny(target, for: blockID)
            }
        }
        for request in manifest.capabilities
        where InteractiveRuntimePolicy.supportedCapabilities.contains(request.id) {
            let target = InteractivePermissionTarget.capability(
                id: request.id,
                reason: request.reason
            )
            if runtime.allowedCapabilities.contains(request.id)
                || InteractiveRuntimeStorage.capabilities(for: blockID).contains(request.id)
                || InteractiveRuntimeStorage.isDenied(target, for: blockID) {
                continue
            }
            let decision = await requestInteractivePermission(
                blockID: blockID,
                title: title,
                target: target
            )
            switch decision {
            case .allowOnce:
                InteractiveRuntimeStorage.allowOnce(target, for: blockID)
            case .alwaysAllow:
                runtime.allowedCapabilities.append(request.id)
            case .deny:
                InteractiveRuntimeStorage.deny(target, for: blockID)
            }
        }
        runtime.allowedDomains = Array(Set(runtime.allowedDomains)).sorted()
        runtime.allowedCapabilities = Array(Set(runtime.allowedCapabilities)).sorted()
        return runtime
    }

    private func requestInteractivePermission(
        blockID: UUID,
        title: String,
        target: InteractivePermissionTarget
    ) async -> InteractivePermissionDecision {
        guard let onInteractivePermissionRequest else { return .deny }
        let prompt = InteractivePermissionPrompt(
            blockID: blockID,
            blockTitle: title,
            target: target
        )
        return await withCheckedContinuation { continuation in
            onInteractivePermissionRequest(prompt) { decision in
                continuation.resume(returning: decision)
            }
        }
    }

    private func repairInteractiveBlock(
        _ view: CodeBlockView,
        diagnostics: [InteractiveRuntimeDiagnostic]
    ) {
        guard settings.isCloudAIAuthorized else {
            view.automaticRepairFailed()
            return
        }
        onThinkingChange?(true)
        let blockSnapshot = view.block
        let apiBaseURL = settings.apiBaseURL
        Task { @MainActor [weak self, weak view] in
            do {
                let result = try await PenpalAPI.repairInteractive(
                    block: blockSnapshot,
                    diagnostics: diagnostics,
                    baseURL: apiBaseURL
                )
                guard let self, let view,
                      self.codeBlockViews.contains(where: { $0 === view }) else {
                    view?.automaticRepairFailed()
                    self?.onThinkingChange?(false)
                    return
                }
                let manifest = result.manifest
                    ?? view.block.runtime?.manifest
                    ?? .empty
                let runtime = await self.prepareInteractiveRuntime(
                    blockID: view.block.id,
                    title: result.title,
                    manifest: manifest,
                    existing: view.block.runtime
                )
                var repaired = view.block
                repaired.html = result.html
                repaired.runtime = runtime
                let summary = result.diagnosis
                    ?? "Repaired the reported runtime failure."
                view.completeAutomaticRepair(repaired, summary: summary)
                self.onThinkingChange?(false)
                self.publishForVoiceOver("Interactive block repaired", isAnswer: false)
            } catch {
                guard let self, let view else {
                    view?.automaticRepairFailed()
                    self?.onThinkingChange?(false)
                    return
                }
                self.onThinkingChange?(false)
                let willRetry =
                    view.block.runtime?.completedRepairAttempts ?? 0 < 2
                view.automaticRepairFailed(willRetry: willRetry)
                if willRetry {
                    let retryGen = self.loadGeneration
                    let weakSelf = self
                    let weakView = view
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak weakSelf, weak weakView] in
                        guard let self = weakSelf, let view = weakView,
                              self.loadGeneration == retryGen,
                              self.codeBlockViews.contains(where: { $0 === view }) else {
                            weakView?.automaticRepairFailed(willRetry: false)
                            return
                        }
                        view.incrementRepairAttemptCount()
                        self.repairInteractiveBlock(view, diagnostics: diagnostics)
                    }
                } else {
                    let rolledBack = view.rollbackFailedAutomaticRepairs()
                    self.onStatus?(
                        rolledBack
                            ? "Automatic repair stayed unstable, so the block restored its previous source."
                            : "This block detected an error, but its two automatic repair attempts failed."
                    )
                }
            }
        }
    }

    // MARK: - Instant math + boxed problems

    /// Confirmation step: float a chip showing HOW the ink was parsed
    /// ("5 × 5") with a Solve button, so a misread never silently becomes a
    /// wrong answer. Tapping the expression lets the user correct it first.
    /// `answer` may be nil when we saw "=" but couldn't evaluate yet — the
    /// chip still appears so a pulse never ends in silence.
    /// Returns `true` when a chip is showing (caller should hold analyze FX).
    @discardableResult
    private func offerCalculation(expression: String,
                                  answer: String?,
                                  placement: ReplyPlacement,
                                  strokes: [PKStroke],
                                  variables: [String: Double] = [:]) -> Bool {
        let query = Self.ensureTrailingEquals(expression)

        if !settings.confirmBeforeSolving, let answer {
            commitCalculation(expression: query, answer: answer,
                              placement: placement, sourceStrokes: strokes)
            return false
        }
        // Confirm off but no answer yet — try once more, else fall through
        // to the chip so the user can fix the reading.
        if !settings.confirmBeforeSolving {
            if let computed = MathEvaluator.instantAnswer(for: query, variables: variables) {
                commitCalculation(expression: query, answer: computed,
                                  placement: placement, sourceStrokes: strokes)
                return false
            }
        }

        clearIntentChip(endAnalyzing: false)
        dismissPromptChip(animated: false, snooze: false)
        let body = query.hasSuffix("=") ? String(query.dropLast()) : query
        let shown = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let needsReview = answer == nil

        if needsReview {
            renderer.setAnalyzingUncertain(true)
        }

        let usedVars = MathEvaluator.referencedVariables(in: shown, from: variables)
        let varSummary: String? = usedVars.isEmpty
            ? nil
            : usedVars.map { "\($0.name)=\(MathEvaluator.format($0.value))" }.joined(separator: ", ")
        let plottableBody = GraphPlotter.plottableExpression(from: shown)
        let showSteps = settings.useBrain && penpalEnabled

        let chip = MathIntentChip(expression: shown,
                                  answerPreview: answer,
                                  variableSummary: varSummary,
                                  needsReview: needsReview,
                                  showStepsAction: showSteps,
                                  showGraphAction: plottableBody != nil)
        let chipGen = loadGeneration
        chip.onSolve = { [weak self] edited in
            guard let self, self.loadGeneration == chipGen else { return }
            let learned = shown.isEmpty ? 0 : MathCorrectionTrainer.learn(
                from: strokes, original: shown, corrected: edited)
            if learned > 0 {
                let n = learned
                self.onStatus?(n == 1
                    ? "Learned 1 symbol from your correction"
                    : "Learned \(n) symbols from your correction")
            }
            let solveQuery = Self.ensureTrailingEquals(edited)
            guard let solved = MathEvaluator.instantAnswer(for: solveQuery, variables: variables) else {
                self.onStatus?("Couldn't solve \"\(edited)\" — tap Steps for full working or check the expression.")
                return
            }
            let inline = self.inlineAnswerPlacement(answer: solved, from: placement,
                                                    sourceStrokes: strokes)
            let targetCanvas = CGPoint(x: inline.origin.x,
                                       y: inline.origin.y - inline.xHeight * 0.35)
            let target = self.canvas.convert(targetCanvas, to: self)
            self.intentChip = nil
            self.renderer.endAnalyzing()
            self.setReadingBanner(false)

            let corrected = edited.trimmingCharacters(in: .whitespacesAndNewlines) != shown
            let go = { [weak self] in
                guard let self, self.loadGeneration == chipGen else { return }
                chip.dismissToward(target) { [weak self] in
                    guard let self, self.loadGeneration == chipGen else { return }
                    self.commitCalculation(expression: solveQuery, answer: solved,
                                           placement: placement, sourceStrokes: strokes)
                }
            }
            if corrected, !shown.isEmpty {
                // Wrong reading crumples away before the answer writes.
                self.renderer.crumple(strokes: strokes, completion: go)
            } else {
                go()
            }
        }
        chip.onSteps = { [weak self] edited in
            guard let self, self.loadGeneration == chipGen else { return }
            self.intentChip = nil
            self.renderer.endAnalyzing()
            self.renderer.clearAnswerGhost()
            self.setReadingBanner(false)
            chip.dismiss(animated: true, notify: false)
            let askQuery = Self.ensureTrailingEquals(edited)
            self.askBrain(askQuery, placement: placement,
                          capability: "mathematician", fallbackInk: nil)
        }
        chip.onGraph = { [weak self] edited in
            guard let self else { return }
            guard let plotBody = GraphPlotter.plottableExpression(from: edited) ?? plottableBody else {
                self.onStatus?("Couldn't graph \"\(edited)\" — try an expression in x.")
                return
            }
            self.intentChip = nil
            self.renderer.endAnalyzing()
            self.renderer.clearAnswerGhost()
            self.setReadingBanner(false)
            chip.dismiss(animated: true, notify: false)
            self.drawGraph(of: plotBody)
        }
        chip.onDismiss = { [weak self] in
            self?.intentChip = nil
            self?.renderer.endAnalyzing()
            self?.setReadingBanner(false)
        }

        let inkRect = placement.detectedLines
            .max(by: { $0.rect.maxY < $1.rect.maxY })?.rect ?? placement.newInkBounds
        let anchor = canvas.convert(inkRect, to: self)
        chip.present(in: self, below: anchor, visibleRect: bounds)
        intentChip = chip
        return true
    }

    /// Banner only after a short delay — short OCR shouldn't flash chrome
    /// on top of the ink pulse.
    private func setReadingBanner(_ on: Bool) {
        readingBannerTask?.cancel()
        readingBannerTask = nil
        if on {
            readingBannerTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 800_000_000)
                guard let self, !Task.isCancelled else { return }
                self.onReadingChange?(true)
            }
        } else {
            onReadingChange?(false)
        }
    }

    /// Same origin math as `writeInstantAnswer` — used to aim the chip dissolve.
    /// Character size + baseline come from measuring the user's question ink
    /// (symbol clusters + tip width), not the ruled-line default.
    private func inlineAnswerPlacement(answer: String,
                                       from placement: ReplyPlacement,
                                       sourceStrokes: [PKStroke] = []) -> ReplyPlacement {
        let line = placement.detectedLines
            .max(by: { $0.rect.maxY < $1.rect.maxY })?.rect
            ?? placement.newInkBounds
        let hand = InkAnalyzer.measureUserHand(
            from: sourceStrokes,
            fallbackLine: line,
            fallbackXHeight: placement.xHeight)
        var origin = CGPoint(x: hand.trailX + hand.xHeight * 0.4,
                             y: hand.baseline)
        let estimatedWidth = CGFloat(answer.count) * hand.xHeight * 0.7 + 20
        if origin.x + estimatedWidth > placement.maxX {
            // Not enough room on the line — fall back to the reply spot below,
            // still using the matched writing size.
            origin = placement.origin
        }
        var inline = placement
        inline.origin = origin
        inline.xHeight = hand.xHeight
        return inline
    }

    private func commitCalculation(expression: String, answer: String,
                                   placement: ReplyPlacement,
                                   sourceStrokes: [PKStroke] = []) {
        TourEventBus.shared.emit(.equalsSolved)
        // PEN-11: the real ink is about to be written in this exact spot —
        // drop the ghost first so the answer never renders twice.
        renderer.clearAnswerGhost()
        if penpalEnabled {
            // Keep it in history so "explain" follow-ups have context.
            let store = ConversationStore.shared
            store.append(role: "user", content: expression)
            store.append(role: "assistant", content: answer)
        }
        writeInstantAnswer(answer, placement: placement, expression: expression,
                           sourceStrokes: sourceStrokes)
    }

    func dismissIntentChip() {
        clearIntentChip(endAnalyzing: true)
    }

    private func clearIntentChip(endAnalyzing: Bool) {
        let hadChip = intentChip != nil
        intentChip?.dismiss(animated: false, notify: false)
        intentChip = nil
        // PEN-11: the chip and the preview describe the same expression, so
        // they live and die together. Leaving a ghost after the chip is gone
        // would show an answer with no way to accept it.
        renderer.clearAnswerGhost()
        if endAnalyzing, hadChip {
            renderer.endAnalyzing()
            setReadingBanner(false)
        }
    }

    /// Writes the locally computed answer right after the user's "=" — same
    /// baseline, their writing size — like Apple Notes' inline math results.
    /// Ponder → optional ghost scratch (hard "=" press) → answer, with ink
    /// dust morphing from the expression toward the result.
    private func writeInstantAnswer(_ answer: String, placement: ReplyPlacement,
                                    expression: String = "",
                                    sourceStrokes: [PKStroke] = []) {
        let inline = inlineAnswerPlacement(answer: answer, from: placement,
                                           sourceStrokes: sourceStrokes)
        let line = placement.detectedLines
            .max(by: { $0.rect.maxY < $1.rect.maxY })?.rect
            ?? placement.newInkBounds

        let thinkTime = min(0.48, 0.22 + Double(expression.count) * 0.012)
        let dotSpot = CGPoint(x: inline.origin.x + inline.xHeight * 0.3,
                              y: inline.origin.y - inline.xHeight * 0.4)

        // Hard press on "=" (or thick stroke) → show ghost scratch work.
        let intensity = sourceStrokes.isEmpty
            ? 0
            : MathInkParser.equalsAskIntensity(in: sourceStrokes)
        let showWork = intensity >= 0.48
        let ghostLines = showWork
            ? MathGhostWork.steps(for: expression, answer: answer)
            : []

        if !sourceStrokes.isEmpty {
            renderer.morphToward(dotSpot, from: sourceStrokes, duration: thinkTime * 0.9)
        }

        renderer.ponder(at: dotSpot, xHeight: placement.xHeight,
                        duration: thinkTime,
                        highlighting: line) { [weak self] in
            guard let self else { return }
            // Morph dust has landed — clear before ghost / answer ink.
            self.renderer.cancelCelebrate()
            let finish = {
                self.renderReply(answer, placement: inline, celebrate: true,
                                 matchStrokes: sourceStrokes, purpose: .math)
            }
            guard !ghostLines.isEmpty else {
                finish()
                return
            }
            // Ghost steps sit just above the answer baseline.
            let ghostOrigin = CGPoint(x: inline.origin.x,
                                      y: inline.origin.y - inline.xHeight * 1.35)
            var stepStrokeGroups: [[InkStroke]] = []
            for lineText in ghostLines {
                let seq = StrokeFont.layoutSequence(
                    text: lineText,
                    origin: ghostOrigin,
                    xHeight: inline.xHeight * 0.85,
                    maxX: placement.maxX,
                    lineGap: self.lineGap,
                    maxY: placement.maxY,
                    messiness: self.messiness * 0.6,
                    useUserHand: true,
                    settings: self.settings,
                    allowSynthesis: false,
                    flowMode: .strict)   // ghost steps are always math
                if !seq.strokes.isEmpty { stepStrokeGroups.append(seq.strokes) }
            }
            let baseWidth = max(1.0, inline.xHeight * 0.09 * CGFloat(self.settings.penWidthScale))
            self.renderer.playGhostSteps(stepStrokeGroups, baseWidth: baseWidth,
                                         hold: 0.4, completion: finish)
        }
    }

    /// Heuristic: does recognized text look like a math problem?
    private func looksLikeMath(_ text: String) -> Bool {
        if text.contains(where: { "0123456789=+−-×*/÷^√".contains($0) }) { return true }
        let mathWords = ["solve", "integr", "deriv", "equation", "simplif",
                        "factor", "fraction", "percent", "angle", "area", "volume"]
        let lower = text.lowercased()
        return mathWords.contains { lower.contains($0) }
    }

    /// Illustrator selection pipeline: the boxed region IS the drawing
    /// request. OCR the enclosed ink, dissolve the box, then sketch — same
    /// "box means go" grammar as Mathematician, so a mid-prompt pause never
    /// fires a half-finished illustration.
    private func illustrateBoxedRequest(_ box: InkAnalyzer.ProblemBox, all: [PKStroke]) {
        let enclosed = box.enclosedIndices.map { all[$0] }
        let boxStrokes = box.boxStrokeIndices.map { all[$0] }

        GestureOnboarding.shared.markLearned()

        // Keep the page itself untouched: only the user's box breathes while
        // Penpal reads it. No filled wash or oversized selection border.
        pendingBoxStrokes = boxStrokes
        renderer.traceBox(boxStrokes)
        setReadingBanner(true)

        let traits = traitCollection
        let gen = loadGeneration
        Task { @MainActor in
            defer {
                if self.loadGeneration == gen {
                    self.setReadingBanner(false)
                }
            }
            let candidates = await InkRecognizer.recognizeCandidates(
                strokes: enclosed,
                traits: traits,
                recognitionLanguages: ["en-US"])
            guard self.loadGeneration == gen else { return }
            let text = (candidates.first ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                self.abandonPendingBox()
                self.onStatus?(
                    "Nothing readable inside the box — write what to draw, then box it."
                )
                return
            }

            if let body = GraphPlotter.functionBody(in: text),
               self.drawGraph(of: body) {
                return
            }
            guard self.settings.useBrain else {
                self.abandonPendingBox()
                self.onStatus?(
                    "Illustrator needs the brain — enable it in Settings → Behavior."
                )
                return
            }
            self.requestIllustration(text)
        }
    }

    /// The box is an explicit send in every Penpal mode, matching Ask.
    /// Returns true when a box was consumed so the caller can skip idle send.
    @discardableResult
    private func consumeBoxedSelectionIfPresent(all: [PKStroke], newStart: Int) -> Bool {
        guard penpalEnabled,
              let box = InkAnalyzer.detectProblemBox(all: all, newStart: newStart) else {
            return false
        }
        cancelPassiveHarvest()
        for idx in box.boxStrokeIndices where all.indices.contains(idx) {
            excludedStrokeFingerprints.insert(StrokeFingerprint(stroke: all[idx]))
        }
        dismissPromptChip(animated: false, snooze: false)
        TourEventBus.shared.emit(.boxDrawn)
        switch settings.capability {
        case "mathematician":
            solveBoxedProblem(box, all: all)
        case "illustrator":
            illustrateBoxedRequest(box, all: all)
        case "interactive":
            interactiveBoxedRequest(box, all: all)
        default:
            sendBoxedHandwriting(box, all: all)
        }
        return true
    }

    /// Companion / Language / Debate selection pipeline: OCR the enclosed
    /// question, dissolve the box, then reply in the current mode. Same
    /// "write it, then Ask or box it" grammar as Interactive.
    private func sendBoxedHandwriting(_ box: InkAnalyzer.ProblemBox, all: [PKStroke]) {
        guard !brainBusy, !renderer.isWriting, pendingBake == nil else {
            onStatus?("Wait for the current reply to finish.")
            return
        }
        let enclosed = box.enclosedIndices.map { all[$0] }
        let boxStrokes = box.boxStrokeIndices.map { all[$0] }

        GestureOnboarding.shared.markLearned()
        pendingBoxStrokes = boxStrokes
        renderer.traceBox(boxStrokes)
        setReadingBanner(true)

        let traits = traitCollection
        let recognitionLanguages = settings.capability == "language"
            ? [settings.targetLanguage] : ["en-US"]
        let gen = loadGeneration
        Task { @MainActor in
            defer {
                if self.loadGeneration == gen {
                    self.setReadingBanner(false)
                }
            }
            let candidates = await InkRecognizer.recognizeCandidates(
                strokes: enclosed,
                traits: traits,
                recognitionLanguages: recognitionLanguages
            )
            guard self.loadGeneration == gen else { return }
            let text = (candidates.first ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                self.abandonPendingBox()
                self.onStatus?(
                    "Nothing readable inside the box — write a question, then box it."
                )
                return
            }
            if self.settings.capability == "companion" || self.settings.capability == "illustrator",
               let body = GraphPlotter.functionBody(in: text),
               self.drawGraph(of: body) {
                return
            }
            // Boxing a math equation in Companion escalates cleanly to the full
            // vision-math solver so stacked fractions/exponents never suffer OCR loss.
            if self.settings.capability == "companion",
               !MathEvaluator.isTheoryOrProseContext(text),
               (text.hasSuffix("=") || PenpalInteractionPolicy.isSymbolicMathEquation(text)),
               self.looksLikeMath(text),
               self.settings.useBrain {
                self.solveBoxedProblem(box, all: all)
                return
            }
            guard self.settings.useBrain else {
                self.abandonPendingBox()
                self.onStatus?(
                    "This reply needs the brain — enable it in Settings → Behavior."
                )
                return
            }
            guard !self.brainBusy, !self.renderer.isWriting, self.pendingBake == nil else {
                self.abandonPendingBox()
                self.onStatus?("Wait for the current reply to finish.")
                return
            }

            let placement = self.placementBelowBox(box, enclosed: enclosed, all: all)
            self.lastReplyBottom = max(self.lastReplyBottom, box.rect.maxY)
            let enclosedBounds = enclosed.reduce(CGRect.null) {
                $0.union($1.renderBounds)
            }
            switch self.settings.capability {
            case "language":
                self.requestLanguageTurn(
                    text,
                    placement: placement,
                    sourceBounds: enclosedBounds.isNull ? box.rect : enclosedBounds,
                    sourceStrokes: enclosed
                )
            case "debate":
                self.requestDebateTurn(text, placement: placement,
                                       sourceStrokes: enclosed)
            case "arranger":
                // The arranger composes the whole page below the box, so it
                // takes no placement — it solves its own layout. The box is
                // dissolved first, or it would sit inside the new note.
                self.dissolvePendingBoxIfNeeded()
                self.lastReplyBottom = max(self.lastReplyBottom, box.rect.maxY)
                self.requestArrangedPage(text)
            default:
                self.askBrain(text, placement: placement,
                              capability: self.settings.capability,
                              fallbackInk: enclosed)
            }
        }
    }

    /// Reply sits under the boxed question, aligned to that ink — not to
    /// whatever happened to be last on the page.
    private func placementBelowBox(_ box: InkAnalyzer.ProblemBox,
                                   enclosed: [PKStroke],
                                   all: [PKStroke]) -> ReplyPlacement {
        let virtualBounds = CGRect(x: 0, y: 0,
                                   width: bounds.width,
                                   height: contentHeight + max(400, bounds.height))
        let source = enclosed.isEmpty ? [all[box.boxStrokeIndex]] : enclosed
        if let placement = InkAnalyzer.placement(
            newStrokes: source,
            previousBottom: max(lastReplyBottom, box.rect.maxY),
            pageBounds: virtualBounds,
            leftMargin: leftMargin,
            lineGap: lineGap,
            rulesTopInset: rulesTopInset,
            occupiedStrokes: all,
            preferredXHeight: lineRelativeXHeight
        ) {
            return placement
        }
        let originY = max(lastReplyBottom, box.rect.maxY) + lineGap * 1.1
        return ReplyPlacement(
            origin: CGPoint(x: leftMargin, y: originY),
            xHeight: lineRelativeXHeight,
            maxX: bounds.width - 24,
            maxY: virtualBounds.maxY,
            newInkBounds: box.rect,
            detectedLines: [],
            needsNewPage: false
        )
    }

    /// Interactive selection pipeline: OCR the request enclosed by the box,
    /// remove only the gesture strokes, then generate the live block beneath
    /// the prompt. Loose handwriting never reaches this path.
    private func interactiveBoxedRequest(
        _ box: InkAnalyzer.ProblemBox,
        all: [PKStroke]
    ) {
        let enclosed = box.enclosedIndices.map { all[$0] }
        let boxStrokes = box.boxStrokeIndices.map { all[$0] }

        GestureOnboarding.shared.markLearned()
        // The drawn box is the progress indicator; do not highlight its
        // contents or place a synthetic selection rectangle around them.
        pendingBoxStrokes = boxStrokes
        renderer.traceBox(boxStrokes)
        setReadingBanner(true)

        let traits = traitCollection
        let gen = loadGeneration
        Task { @MainActor in
            defer {
                if self.loadGeneration == gen {
                    self.setReadingBanner(false)
                }
            }
            let candidates = await InkRecognizer.recognizeCandidates(
                strokes: enclosed,
                traits: traits,
                recognitionLanguages: ["en-US"]
            )
            guard self.loadGeneration == gen else { return }
            let text = (candidates.first ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                self.abandonPendingBox()
                self.onStatus?(
                    "Nothing readable inside the box — write the request, then box it."
                )
                return
            }
            guard self.settings.useBrain else {
                self.abandonPendingBox()
                self.onStatus?(
                    "Interactive blocks need the brain — enable it in Settings → Behavior."
                )
                return
            }

            self.lastReplyBottom = max(self.lastReplyBottom, box.rect.maxY)
            self.requestInteractive(text, placement: nil, sourceStrokes: enclosed)
        }
    }

    /// The selection pipeline: the boxed region IS the question. The ink
    /// inside the box is rendered to an image and sent DIRECTLY to the
    /// model — no OCR, no transcription. The model sees stacked fractions,
    /// exponents, roots and matrices exactly as drawn, states its reading
    /// ("Reading as: ..."), solves, and the answer is written below the box.
    private func solveBoxedProblem(_ box: InkAnalyzer.ProblemBox, all: [PKStroke]) {
        guard !brainBusy, !renderer.isWriting, pendingBake == nil else {
            onStatus?("Wait for the current problem to finish.")
            return
        }
        let enclosed = box.enclosedIndices.map { all[$0] }
        let boxStrokes = box.boxStrokeIndices.map { all[$0] }
        let boxStroke = all[box.boxStrokeIndex]

        // PEN-33 — they drew a box. That is the lesson learned; the hint goes
        // away silently. No "well done" — the gesture doing something IS the
        // feedback, and congratulating someone for drawing a rectangle is
        // patronising.
        GestureOnboarding.shared.markLearned()

        // Only the user's own box glows from dim to light. Highlighting the
        // enclosed work made the selection look much larger and heavier.
        pendingBoxStrokes = boxStrokes
        renderer.traceBox(boxStrokes)
        setReadingBanner(true)

        guard settings.useBrain else {
            abandonPendingBox()
            setReadingBanner(false)
            onStatus?("Boxed problems need the brain — enable it in Settings → Behavior.")
            return
        }
        guard readyForCloudRequest(feature: .writing, retry: { [weak self] in
            self?.solveBoxedProblem(box, all: all)
        }) else { return }
        // The picture is a CROP of the boxed region — every stroke visible
        // inside the loop is in it (minus the loop itself), so nothing the
        // user boxed can go missing from the problem.
        let boxSet = Set(box.boxStrokeIndices)
        let content = all.indices.filter { !boxSet.contains($0) }.map { all[$0] }
        let region = box.rect.insetBy(dx: -10, dy: -10)
        guard !enclosed.isEmpty,
              let png = Self.renderInkImage(strokes: content, region: region) else {
            abandonPendingBox()
            setReadingBanner(false)
            onStatus?("Nothing readable inside the box — write the problem, then box it.")
            return
        }
        brainBusy = true
        onThinkingChange?(true)
        onWritingStateChange?(true)
        onStatus?("")
        let gen = loadGeneration

        Task { @MainActor in
            defer {
                if self.loadGeneration == gen {
                    self.setReadingBanner(false)
                }
            }
            let store = ConversationStore.shared
            let history = store.historyForAPI()
            do {
                let reply = try await PenpalAPI.solveMathImage(
                    pngData: png,
                    history: history,
                    baseURL: self.settings.apiBaseURL,
                    mathDetail: self.settings.mathDetail
                )
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                // The reply opens with "Reading as: ..." — that line carries
                // the problem into conversation history for follow-ups.
                store.append(role: "user", content: "(boxed handwritten problem, sent as image)")
                store.append(role: "assistant", content: reply)
                self.onThinkingChange?(false)
                self.onWritingStateChange?(false)
                self.writeBoxedReply(reply, boxStroke: boxStroke,
                                     boxRect: box.rect, all: all,
                                     matchStrokes: enclosed)
            } catch {
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                self.onThinkingChange?(false)
                self.onWritingStateChange?(false)
                // PEN-12: a boxed problem is expensive to redraw, so keep the
                // image itself — the box stays on the page until it's answered.
                let item = Outbox.Item(
                    kind: .solveMath, payload: png.base64EncodedString(),
                    capability: "mathematician",
                    mood: self.settings.companionMood,
                    customMood: self.settings.customMoodText,
                    mathDetail: self.settings.mathDetail,
                    noteID: NotesStore.shared.selectedNoteID,
                    conversationId: store.conversationId)
                let queued = Outbox.shared.enqueueIfOffline(item, error: error)
                if queued {
                    // Keep the pending association so the box dissolves if
                    // the outbox delivers during this session, but stop the
                    // processing glow while offline.
                    self.renderer.endAnalyzing()
                } else {
                    self.abandonPendingBox()
                }
                self.onStatus?(PenpalError.message(for: error))
            }
        }
    }

    // MARK: - VoiceOver (PEN-32)

    /// PEN-32 — Penpal's replies are ink, which is invisible to VoiceOver.
    ///
    /// The whole page is one `PKCanvasView`: a screen reader sees a drawing
    /// canvas and nothing else, so a blind or low-vision user gets *no* access
    /// to the answer at all. But we know exactly what was written — it came
    /// back as text before it was ever drawn. Publishing it as an accessibility
    /// element costs nothing and turns silence into a readable reply.
    ///
    /// Announcing is deliberate too: an answer that appears while the user is
    /// looking elsewhere is silent for sighted users, who can glance down. A
    /// VoiceOver user has no equivalent, so the arrival is spoken.
    private func publishForVoiceOver(_ text: String, isAnswer: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // PEN-18 — same moment, same insight: the reply is text right now, so
        // index it for search before it becomes unsearchable ink.
        NotesStore.shared.recordReplyText(trimmed)
        spokenReplies.append(trimmed)
        if spokenReplies.count > 30 { spokenReplies.removeFirst() }

        // One element carrying the whole conversation, so VoiceOver users can
        // review earlier answers instead of only hearing the newest.
        let element = UIAccessibilityElement(accessibilityContainer: canvas)
        element.accessibilityLabel = "Penpal's reply"
        element.accessibilityValue = trimmed
        element.accessibilityTraits = .staticText
        element.accessibilityFrameInContainerSpace = canvas.bounds
        canvas.accessibilityElements = [element]
        canvas.isAccessibilityElement = false

        if isAnswer {
            UIAccessibility.post(notification: .announcement, argument: trimmed)
        }
    }

    /// Renders strokes to a white-background PNG the vision model can read.
    /// Forces light appearance so dark-mode ink doesn't come out white-on-white.
    /// `region`: crop to this rect (the inside of the user's loop) instead of
    /// the strokes' own bounds — everything visible there makes the picture,
    /// including strokes that only pass through.
    static func renderInkImage(strokes: [PKStroke], region: CGRect? = nil) -> Data? {
        let drawing = PKDrawing(strokes: strokes)
        var rect = region ?? drawing.bounds.insetBy(dx: -16, dy: -16)
        guard !rect.isNull, rect.width > 4, rect.height > 4 else { return nil }
        // Cap the long side so the upload stays under the API limit, but keep
        // enough pixels that a half-page or full-page problem stays legible —
        // handwriting PNGs compress well, so 2560px is still a small file.
        let maxSide: CGFloat = 2560
        let scale = min(2, maxSide / max(rect.width, rect.height))
        rect = rect.integral

        var inkImage = UIImage()
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            inkImage = drawing.image(from: rect, scale: scale)
        }
        guard inkImage.size.width > 0, inkImage.size.height > 0 else { return nil }

        // Flatten onto white at full pixel resolution (rect points × scale).
        let pixelSize = CGSize(width: rect.width * scale, height: rect.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: pixelSize, format: format)
        let flattened = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: pixelSize))
            inkImage.draw(in: CGRect(origin: .zero, size: pixelSize))
        }
        return flattened.pngData()
    }

    // MARK: - Gesture actions (PEN-07)

    /// Carries out a drawn instruction. Every action here follows the same
    /// grammar the box gesture established: acknowledge the mark, do the
    /// thing, then dissolve the mark — the page keeps only real work.
    private func perform(_ gesture: InkAnalyzer.Gesture, all: [PKStroke]) {
        cancelPassiveHarvest()
        switch gesture {
        case .checkWork(let region, let strokeIndices):
            TourEventBus.shared.emit(.checkWorkDone)
            let marks = strokeIndices.map { all[$0] }
            for mark in marks {
                excludedStrokeFingerprints.insert(StrokeFingerprint(stroke: mark))
            }
            marks.forEach { renderer.traceBox($0) }
            // The underline was an instruction, not content.
            dissolveBoxStrokes(marks)
            checkWorking(in: region, strokes: all.enumerated()
                .filter { !strokeIndices.contains($0.offset) }
                .map(\.element))

        case .strikeThrough(let targetIndices, let strokeIndex):
            TourEventBus.shared.emit(.strikeDone)
            let doomed = (targetIndices + [strokeIndex]).map { all[$0] }
            for stroke in doomed {
                excludedStrokeFingerprints.insert(StrokeFingerprint(stroke: stroke))
            }
            // One undo restores everything — a mis-detected strike must never
            // cost the user work they can't get back.
            dissolveBoxStrokes(doomed, actionName: "Delete Struck Text")
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onStatus?("")

        case .scribbleErase(let targetIndices, let strokeIndex):
            TourEventBus.shared.emit(.strikeDone)
            let doomed = (targetIndices + [strokeIndex]).map { all[$0] }
            for stroke in doomed {
                excludedStrokeFingerprints.insert(StrokeFingerprint(stroke: stroke))
            }
            dissolveBoxStrokes(doomed, actionName: "Erase Scribbled Ink")
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onStatus?("")

        }
    }

    // MARK: - Show-your-work grading (PEN-16)

    /// Mark the student's own working: find the first wrong line, draw a
    /// gentle mark beside it, and write the note underneath.
    ///
    /// The tone is deliberate. This never says "wrong" — it points at a line
    /// and says what happened there. A student who feels caught out stops
    /// showing their working, which defeats the whole feature.
    /// Menu entry point: check everything on the page.
    func checkMyWorking() {
        let all = canvas.drawing.strokes
        let content = all.reduce(CGRect.null) { $0.union($1.renderBounds) }
        guard !content.isNull else {
            onStatus?("Write out your working first, then ask me to check it.")
            return
        }
        checkWorking(in: content, strokes: all)
    }

    /// Shared implementation — used by the menu and by the double-underline
    /// gesture, which passes only the working above the mark.
    func checkWorking(in content: CGRect, strokes all: [PKStroke]) {
        guard !brainBusy, !renderer.isWriting, pendingBake == nil else {
            onStatus?("Wait for the current reply to finish.")
            return
        }
        guard !content.isNull, !all.isEmpty else {
            onStatus?("Write out your working first, then ask me to check it.")
            return
        }
        guard settings.useBrain else {
            onStatus?("Checking working needs the brain — enable it in Settings → Behavior.")
            return
        }
        guard readyForCloudRequest(feature: .writing, retry: { [weak self] in
            self?.checkWorking(in: content, strokes: all)
        }) else { return }
        let region = content.insetBy(dx: -10, dy: -10)
        guard let png = Self.renderInkImage(strokes: all, region: region) else {
            onStatus?("Couldn't read that working.")
            return
        }

        brainBusy = true
        renderer.beginAnalyzing(strokes: all)
        setReadingBanner(true)
        onThinkingChange?(true)
        onWritingStateChange?(true)
        onStatus?("")
        let gen = loadGeneration

        Task { @MainActor in
            defer {
                if self.loadGeneration == gen {
                    self.renderer.endAnalyzing()
                    self.setReadingBanner(false)
                }
            }
            do {
                let marking = try await PenpalAPI.checkWork(
                    pngData: png, baseURL: self.settings.apiBaseURL)
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                self.onThinkingChange?(false)
                self.onWritingStateChange?(false)
                self.showMarking(marking, region: region, all: all)
            } catch {
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                self.onThinkingChange?(false)
                self.onWritingStateChange?(false)
                self.onStatus?(PenpalError.message(for: error))
            }
        }
    }

    private func showMarking(_ marking: PenpalAPI.WorkMarking,
                             region: CGRect, all: [PKStroke]) {
        // PEN-19 — the grader just judged this student's own working, which is
        // a far better signal than self-reported difficulty. Two paths:
        //
        //  * marking a PRACTICE attempt closes the spaced-repetition loop
        //  * marking ordinary work adds a new weakness to the schedule
        //
        // `onMarked` is set by the view when a practice problem is on the page.
        if let onMarked = onWorkMarked {
            if marking.verdict == "correct" || marking.verdict == "error" {
                onMarked(marking.verdict == "correct")
            }
        } else if marking.foundError, !marking.problem.isEmpty {
            StudyPlanner.shared.recordMistake(topic: marking.problem,
                                              mistake: marking.reason)
        }
        let virtualBounds = CGRect(x: 0, y: 0, width: bounds.width,
                                   height: contentHeight + max(400, bounds.height))
        var origin: CGPoint
        if marking.foundError, let box = marking.box {
            // Mark the line itself, then write just beneath it.
            let rect = box.rect(in: region)
            renderer.markLine(rect)
            origin = CGPoint(x: min(rect.minX + lineRelativeXHeight,
                                    bounds.width - 140),
                             y: rect.maxY + lineGap * 0.85)
        } else {
            origin = CGPoint(x: leftMargin,
                             y: max(lastReplyBottom + lineGap * 1.2,
                                    region.maxY + lineGap))
        }
        ensureRoom(below: origin.y + lineGap * 3)

        let placement = ReplyPlacement(origin: origin,
                                       xHeight: lineRelativeXHeight,
                                       maxX: bounds.width - 24,
                                       maxY: virtualBounds.maxY,
                                       newInkBounds: .zero,
                                       detectedLines: [],
                                       needsNewPage: false)
        renderReply(marking.note, placement: placement,
                    celebrate: marking.verdict == "correct", matchStrokes: [])
    }

    // MARK: - Worksheet mode (PEN-15)

    /// A boxed region containing several numbered problems: solve them all in
    /// one pass and write each answer beside its own question.
    ///
    /// This is the same image pipeline as a single boxed problem — the page is
    /// cropped and sent as a picture, no OCR — but the reply is structured per
    /// problem so each answer can be placed independently.
    /// Solve every problem currently on the page.
    func solveWholePageAsWorksheet() {
        let all = canvas.drawing.strokes
        let content = all.reduce(CGRect.null) { $0.union($1.renderBounds) }
        guard !content.isNull else {
            onStatus?("Write some problems first, then solve the page.")
            return
        }
        solveWorksheet(in: content)
    }

    func solveWorksheet(in region: CGRect) {
        guard !brainBusy, !renderer.isWriting, pendingBake == nil else {
            onStatus?("Wait for the current worksheet to finish.")
            return
        }
        let all = canvas.drawing.strokes
        guard !all.isEmpty else {
            onStatus?("Nothing to solve on this page yet.")
            return
        }
        guard settings.useBrain else {
            onStatus?("Worksheets need the brain — enable it in Settings → Behavior.")
            return
        }
        guard readyForCloudRequest(feature: .worksheet, retry: { [weak self] in
            self?.solveWorksheet(in: region)
        }) else { return }
        let padded = region.insetBy(dx: -10, dy: -10)
        guard let png = Self.renderInkImage(strokes: all, region: padded) else {
            onStatus?("Couldn't read that page.")
            return
        }

        brainBusy = true
        let inside = all.filter { padded.intersects($0.renderBounds) }
        renderer.beginAnalyzing(strokes: inside)
        setReadingBanner(true)
        onThinkingChange?(true)
        onWritingStateChange?(true)
        onStatus?("")
        let gen = loadGeneration

        Task { @MainActor in
            defer {
                if self.loadGeneration == gen {
                    self.renderer.endAnalyzing()
                    self.setReadingBanner(false)
                }
            }
            do {
                let problems = try await PenpalAPI.solveWorksheet(
                    pngData: png,
                    baseURL: self.settings.apiBaseURL,
                    mathDetail: self.settings.mathDetail)
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                self.onThinkingChange?(false)
                self.onWritingStateChange?(false)
                self.writeWorksheetAnswers(problems, region: padded, all: all)
            } catch {
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                self.onThinkingChange?(false)
                self.onWritingStateChange?(false)
                self.onStatus?(PenpalError.message(for: error))
            }
        }
    }

    /// Writes each answer next to its problem, one after another so the pen
    /// visibly works down the page rather than everything appearing at once.
    ///
    /// PEN-09: chained on the renderer's completion rather than a fixed delay.
    /// The original 0.45s guess raced a long answer — a second answer could
    /// start while the first was still being written, and two pens fighting
    /// over the page is the one thing this animation must never do.
    private func writeWorksheetAnswers(_ problems: [PenpalAPI.WorksheetProblem],
                                       region: CGRect, all: [PKStroke]) {
        let unreadable = problems.filter { !$0.readable }
        let solved = problems.filter(\.readable)
        guard !solved.isEmpty else {
            onStatus?("I couldn't read any problems on that page.")
            return
        }

        // Top to bottom, so the page fills in the order a person would read it.
        let ordered = solved.sorted {
            ($0.box?.y ?? .greatestFiniteMagnitude)
                < ($1.box?.y ?? .greatestFiniteMagnitude)
        }

        let gen = loadGeneration
        var queue = ordered[...]
        func writeNext() {
            guard self.loadGeneration == gen else { return }
            guard let problem = queue.first else {
                if !unreadable.isEmpty {
                    let labels = unreadable.map(\.label).joined(separator: ", ")
                    // Say so rather than silently skipping: an answer that
                    // never appears looks like the app simply missed it.
                    self.onStatus?("Couldn't read problem\(unreadable.count == 1 ? "" : "s") \(labels).")
                }
                return
            }
            queue = queue.dropFirst()
            let placement = self.worksheetPlacement(for: problem, region: region,
                                                    all: all)
            self.renderReply(problem.answer, placement: placement,
                             celebrate: true, matchStrokes: [], purpose: .math)
            // Wait for the pen to actually finish, then take a beat before the
            // next problem — the pause is what makes it read as working down a
            // page rather than as a progress bar.
            self.afterWriting { [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { writeNext() }
            }
        }
        writeNext()
    }

    /// Where a worksheet answer goes: just below and slightly indented from
    /// its own problem when we know where that is, otherwise flowed down the
    /// page from the last reply — never guessed next to a neighbour.
    private func worksheetPlacement(for problem: PenpalAPI.WorksheetProblem,
                                    region: CGRect,
                                    all: [PKStroke]) -> ReplyPlacement {
        let virtualBounds = CGRect(x: 0, y: 0, width: bounds.width,
                                   height: contentHeight + max(400, bounds.height))
        if let box = problem.box {
            let rect = box.rect(in: region)
            let origin = CGPoint(x: min(rect.minX + lineRelativeXHeight * 1.2,
                                        bounds.width - 120),
                                 y: rect.maxY + lineGap * 0.9)
            ensureRoom(below: origin.y + lineGap * 2)
            return ReplyPlacement(origin: origin,
                                  xHeight: lineRelativeXHeight,
                                  maxX: bounds.width - 24,
                                  maxY: virtualBounds.maxY,
                                  newInkBounds: rect,
                                  detectedLines: [],
                                  needsNewPage: false)
        }
        let originY = max(lastReplyBottom + lineGap * 1.2,
                          region.maxY + lineGap)
        ensureRoom(below: originY + lineGap * 2)
        return ReplyPlacement(origin: CGPoint(x: leftMargin, y: originY),
                              xHeight: lineRelativeXHeight,
                              maxX: bounds.width - 24,
                              maxY: virtualBounds.maxY,
                              newInkBounds: .zero,
                              detectedLines: [],
                              needsNewPage: false)
    }

    // MARK: - Vision input (PEN-39)

    /// Ask the currently selected capability about an external photo. Unlike
    /// PEN-35 this never rebuilds the photo on the page; it computes a response
    /// and writes that response as page ink.
    func respondToExternalPhoto(_ rawImage: UIImage, prompt: String = "") {
        if settings.capability == "illustrator" {
            // In Illustrator mode a chosen photo isn't "read" — it's traced.
            traceExternalPhoto(rawImage)
            return
        }
        guard settings.useBrain else {
            onStatus?("Vision needs the brain — enable it in Settings → Behavior.")
            return
        }
        guard readyForCloudRequest(feature: .photoVision, retry: { [weak self] in
            self?.respondToExternalPhoto(rawImage, prompt: prompt)
        }) else { return }
        guard !brainBusy, !renderer.isWriting, pendingBake == nil else {
            onStatus?("Wait for the current reply to finish.")
            return
        }

        let image = Self.normalizedUp(rawImage)
        guard let jpegData = Self.visionJPEGData(image) else {
            onStatus?("Couldn't prepare that photo.")
            return
        }

        brainBusy = true
        setReadingBanner(true)
        onThinkingChange?(true)
        onWritingStateChange?(true)
        onStatus?("")
        let gen = loadGeneration

        Task { @MainActor in
            defer {
                if self.loadGeneration == gen {
                    self.setReadingBanner(false)
                }
            }
            let store = ConversationStore.shared
            do {
                let turn = try await PenpalAPI.visionTurn(
                    jpegData: jpegData,
                    message: prompt,
                    capability: self.settings.capability,
                    language: self.settings.targetLanguage,
                    mathDetail: self.settings.mathDetail,
                    history: store.historyForAPI(),
                    baseURL: self.settings.apiBaseURL
                )
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                self.onThinkingChange?(false)

                let userSummary = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                store.append(
                    role: "user",
                    content: userSummary.isEmpty
                        ? "(external photo)"
                        : "(external photo) \(userSummary)"
                )
                store.append(role: "assistant", content: turn.inkText)
                if turn.kind == "language",
                   let correction = turn.correction,
                   correction.found_error {
                    StudyPlanner.shared.recordMistake(
                        topic: "Language: \(correction.skill)",
                        mistake: correction.reason
                    )
                }

                let all = self.canvas.drawing.strokes
                let content = all.reduce(CGRect.null) { $0.union($1.renderBounds) }
                let originY = content.isNull
                    ? self.rulesTopInset + self.lineGap
                    : max(self.lastReplyBottom, content.maxY) + self.lineGap
                self.ensureRoom(below: originY + self.lineGap * 8)
                let placement = ReplyPlacement(
                    origin: CGPoint(x: self.leftMargin, y: originY),
                    xHeight: self.lineRelativeXHeight,
                    maxX: self.bounds.width - 24,
                    maxY: self.contentHeight + self.bounds.height,
                    newInkBounds: .zero,
                    detectedLines: [],
                    needsNewPage: false
                )
                let purpose: ReplyRenderPurpose = switch turn.kind {
                case "math": .math
                case "language": .language
                case "debate": .debate
                default: .assistant
                }
                self.renderReply(
                    turn.inkText,
                    placement: placement,
                    celebrate: turn.kind == "math",
                    purpose: purpose
                )
            } catch {
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                self.onThinkingChange?(false)
                self.onWritingStateChange?(false)
                self.onStatus?(PenpalError.message(for: error))
            }
        }
    }

    /// Bounds upload cost and memory while preserving enough detail for text,
    /// handwriting and diagrams. The server independently enforces 6 MiB.
    private static func visionJPEGData(_ image: UIImage) -> Data? {
        let pixelWidth = CGFloat(image.cgImage?.width ?? Int(image.size.width * image.scale))
        let pixelHeight = CGFloat(image.cgImage?.height ?? Int(image.size.height * image.scale))
        guard pixelWidth > 1, pixelHeight > 1 else { return nil }
        let maxSide: CGFloat = 2_048
        let scale = min(1, maxSide / max(pixelWidth, pixelHeight))
        let targetSize = CGSize(width: floor(pixelWidth * scale),
                                height: floor(pixelHeight * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let resized = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
            UIColor.white.setFill()
            UIRectFill(CGRect(origin: .zero, size: targetSize))
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        for quality in [CGFloat(0.88), 0.72, 0.56] {
            if let data = resized.jpegData(compressionQuality: quality),
               data.count <= 5_500_000 {
                return data
            }
        }
        return nil
    }

    // MARK: - Photo import (PEN-35)

    /// Read an existing paper page from a photo and rebuild it on this page:
    /// text and math come back as real ink, in the user's hand; anything
    /// that can't honestly become handwriting (a diagram, a table, a photo
    /// within the photo) is cropped from the ORIGINAL image and dropped in
    /// as a page block instead — the same embedded-asset model images and
    /// code blocks already use. Nothing is drawn that wasn't safely
    /// reconstructable; content that can't become ink never gets faked.
    ///
    /// Deliberately linear rather than positionally exact: blocks are
    /// written top to bottom in reading order (like a reply), not placed at
    /// the page's original 2-D layout — that would need the same box/collision
    /// placement machinery worksheet answers use, per problem, which is a much
    /// bigger lift for a first pass. Image blocks are the exception, since
    /// their box IS how they get cropped, not just where they'd be placed.
    func importPhotoPage(_ rawImage: UIImage) {
        guard !brainBusy, !renderer.isWriting, pendingBake == nil else {
            onStatus?("Wait for the current task to finish.")
            return
        }
        guard settings.useBrain else {
            onStatus?("Photo import needs the brain — enable it in Settings → Behavior.")
            return
        }
        guard readyForCloudRequest(feature: .pageImport, retry: { [weak self] in
            self?.importPhotoPage(rawImage)
        }) else { return }
        // A camera photo's backing CGImage is frequently stored rotated, with
        // `imageOrientation` metadata describing how to display it upright.
        // `pngData()`/`jpegData()` bake that rotation in when encoding for
        // upload, but `Self.crop` below reads `cgImage` directly — the RAW,
        // unrotated pixels. Left alone, the model's box coordinates (measured
        // against the upright image it was sent) would land on the wrong
        // pixels for any photo that isn't already stored upright. Normalizing
        // once here means the upload and the later crop agree on what "the
        // image" is.
        let image = Self.normalizedUp(rawImage)
        // Downscale + JPEG-encode the upload payload (`<= 5.5 MB`, `<= 2048 px`
        // preserving aspect ratio so normalized [0..1] crop boxes stay exact)
        // while keeping full-resolution `image` locally for `Self.crop`.
        guard let uploadData = Self.visionJPEGData(image)
                ?? image.jpegData(compressionQuality: 0.72) else {
            onStatus?("Couldn't read that photo.")
            return
        }

        // The reading banner + ink thinking indicator carry the wait. NOT
        // onStatus: that presents a modal alert in ContentView, and a dialog
        // demanding OK mid-import is exactly the interruption DESIGN.md bans.
        brainBusy = true
        setReadingBanner(true)
        onThinkingChange?(true)
        onWritingStateChange?(true)
        let gen = loadGeneration

        Task { @MainActor in
            defer {
                if self.loadGeneration == gen {
                    self.setReadingBanner(false)
                }
            }
            do {
                let blocks = try await PenpalAPI.importPage(
                    pngData: uploadData, baseURL: self.settings.apiBaseURL)
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                self.onThinkingChange?(false)
                self.onWritingStateChange?(false)
                self.writeImportedBlocks(blocks, sourceImage: image)
            } catch {
                guard self.loadGeneration == gen else { return }
                self.brainBusy = false
                self.onThinkingChange?(false)
                self.onWritingStateChange?(false)
                self.onStatus?(PenpalError.message(for: error))
            }
        }
    }

    /// Walks the imported blocks top to bottom. Text/math use the exact native
    /// PencilKit bake pipeline used by Companion and Mathematician, while image
    /// crops remain embedded page blocks.
    ///
    /// Blocks are strictly serialized: the next one starts only once the pen
    /// is idle and `pendingBake` is clear (the previous block has fully baked).
    /// Image blocks land instantly between text blocks, in the same flow.
    private func writeImportedBlocks(_ blocks: [PenpalAPI.ImportedBlock],
                                     sourceImage: UIImage) {
        guard !blocks.isEmpty else {
            onStatus?("Nothing readable was found on that page.")
            return
        }
        // Keep the canvas first responder while import writes and leave the
        // markup tools ready to select, erase, or annotate the imported ink.
        setToolsVisible(true)
        onMarkupOpened?()

        let gen = loadGeneration
        var skippedImages = 0
        var queue = blocks[...]
        func writeNext() {
            guard self.loadGeneration == gen else { return }
            guard let block = queue.first else {
                if skippedImages > 0 {
                    onStatus?("Imported the page — \(skippedImages) image region\(skippedImages == 1 ? "" : "s") couldn't be cropped.")
                }
                return
            }
            queue = queue.dropFirst()

            if block.isImage {
                if let box = block.box, let cropped = Self.crop(sourceImage, to: box) {
                    let y = max(lastReplyBottom + importLineStep, rulesTopInset + lineGap)
                    if let bottom = insertImportedImageBlock(cropped, atY: y) {
                        lastReplyBottom = bottom + importLineStep * 0.5
                        ensureRoom(below: lastReplyBottom + lineGap)
                    } else {
                        skippedImages += 1
                    }
                } else {
                    skippedImages += 1
                }
                writeNext()   // instant — no pen to wait on
                return
            }

            guard let text = block.content?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else {
                writeNext()
                return
            }
            writeImportedReply(text) { [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                // A short beat between blocks so the page reads as being
                // worked down by a hand, not dumped (PEN-09).
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { writeNext() }
            }
        }
        writeNext()
    }

    /// Writes one imported text/math block as native canvas ink. Import always
    /// uses handwriting, even when conversational replies are configured as
    /// typed text, because the imported page must remain editable by markup.
    private func writeImportedReply(_ text: String, completion: @escaping () -> Void) {
        let originY = max(lastReplyBottom + importLineStep, rulesTopInset + lineGap)
        let virtualBounds = CGRect(x: 0, y: 0, width: bounds.width,
                                   height: contentHeight + max(400, bounds.height))
        let placement = ReplyPlacement(origin: CGPoint(x: leftMargin, y: originY),
                                       xHeight: lineRelativeXHeight,
                                       maxX: bounds.width - 24,
                                       maxY: virtualBounds.maxY,
                                       newInkBounds: .zero,
                                       detectedLines: [],
                                       needsNewPage: false)

        renderReply(text, placement: placement, purpose: .pageImport,
                    completion: completion)
    }


    /// Drops an imported figure in at an explicit page position — same left
    /// margin and vertical progression the surrounding written blocks use —
    /// instead of `insertImageBlock`'s centered-in-viewport placement, which
    /// would scatter every diagram in the middle of the screen regardless of
    /// what's around it. Deliberately skips `setPageEditMode`/`restackCodeBlocks`:
    /// those are for a single user-initiated "add a block" action, and
    /// flipping the toolbar into Arrange mode once per figure while a page is
    /// still being imported would be disruptive rather than helpful.
    /// Returns the block's bottom Y so the caller can continue the flow
    /// below it, or nil if the crop couldn't be encoded.
    @discardableResult
    private func insertImportedImageBlock(_ image: UIImage, atY y: CGFloat) -> CGFloat? {
        guard image.size.width > 0, image.size.height > 0,
              let jpeg = image.jpegData(compressionQuality: 0.88) else { return nil }
        let w = min(max(240, bounds.width - leftMargin - 24), 560)
        let ratio = image.size.height / image.size.width
        let h = min(max(140, w * ratio), 520)
        let block = CodeBlock(html: CodedPaper.imageBlockHTML(base64JPEG: jpeg.base64EncodedString()),
                              kind: .image, x: leftMargin, y: y, width: w, height: h)
        let view = makeCodeBlockView(block)
        canvas.addSubview(view)
        codeBlockViews.append(view)
        restackCodeBlocks()
        growForCodeBlocks()
        persistCodeBlocks()
        return y + h
    }

    /// Redraws the image so its backing pixels match `imageOrientation` —
    /// i.e. `.cgImage` and the encoded PNG/JPEG agree on what "up" is. See
    /// the comment in `importPhotoPage` for why this has to happen once,
    /// before either the upload or the later crop.
    private static func normalizedUp(_ image: UIImage) -> UIImage {
        guard image.imageOrientation != .up else { return image }
        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = image.scale
        let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
    }

    /// Crops the ORIGINAL photographed image to a block's normalised box —
    /// the app keeps the user's real pixels rather than trusting a
    /// server-side re-render of content it was told not to try to draw.
    private static func crop(_ image: UIImage, to box: PenpalAPI.WorksheetProblem.Box) -> UIImage? {
        guard let cgImage = image.cgImage else { return nil }
        let w = CGFloat(cgImage.width)
        let h = CGFloat(cgImage.height)
        let rect = CGRect(x: box.x * w, y: box.y * h,
                          width: box.width * w, height: box.height * h)
            .intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard rect.width > 1, rect.height > 1,
              let cropped = cgImage.cropping(to: rect) else { return nil }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: image.imageOrientation)
    }

    /// Ends the breathing box cue and removes the gesture stroke just as the
    /// reply begins. Calling this from every output pipeline also covers
    /// instant replies, handwriting, graphs, and illustrations.
    private func dissolvePendingBoxIfNeeded() {
        guard let boxStrokes = pendingBoxStrokes else { return }
        pendingBoxStrokes = nil
        renderer.endAnalyzing()
        dissolveBoxStrokes(boxStrokes)
    }

    /// A failed read/request leaves the user's box available to retry; only
    /// its temporary glow is cleared.
    private func abandonPendingBox() {
        pendingBoxStrokes = nil
        renderer.endAnalyzing()
    }

    /// Removes the box gesture stroke(s) from the canvas while the renderer
    /// fades ghosts of them — the gesture served its purpose; the page keeps
    /// only actual work. Handles boxes drawn as one loop or several segments.
    private func dissolveBoxStrokes(_ boxStrokes: [PKStroke],
                                    actionName: String = "Dissolve Box") {
        let before = canvas.drawing
        var strokes = canvas.drawing.strokes
        var removedAny = false
        for boxStroke in boxStrokes {
            guard let idx = strokes.firstIndex(where: {
                $0.renderBounds == boxStroke.renderBounds
            }) else { continue }
            let removed = strokes.remove(at: idx)
            renderer.dissolveStrokeGhost(removed)
            removedAny = true
        }
        guard removedAny else { return }
        suppressChanges = true
        canvas.drawing = PKDrawing(strokes: strokes)
        pruneExcludedFingerprints(keeping: strokes)
        suppressChanges = false
        lastObservedStrokeCount = strokes.count
        lastReplyStrokeCount = min(lastReplyStrokeCount, strokes.count)
        onDrawingChange?(canvas.drawing)
        // PEN-14: one undo puts the ink back. Essential for strike-through,
        // where a false positive would otherwise silently eat the user's work.
        // If reply writing already opened an outer action, that snapshot also
        // contains the box and should own the single undo entry.
        if actionSnapshot == nil {
            registerUndo(name: actionName, restoring: before, redoing: canvas.drawing)
        }
    }

    /// Places a reply directly below the boxed problem, aligned to the box.
    private func writeBoxedReply(_ text: String, boxStroke: PKStroke,
                                 boxRect: CGRect, all: [PKStroke],
                                 matchStrokes: [PKStroke] = []) {
        let virtualBounds = CGRect(x: 0, y: 0,
                                   width: bounds.width,
                                   height: contentHeight + max(400, bounds.height))
        guard let placement = InkAnalyzer.placement(
            newStrokes: [boxStroke],
            previousBottom: max(lastReplyBottom, boxRect.maxY),
            pageBounds: virtualBounds,
            leftMargin: leftMargin,
            lineGap: lineGap,
            rulesTopInset: rulesTopInset,
            occupiedStrokes: all,
            preferredXHeight: lineRelativeXHeight,
            // PEN-10: we know the answer here, so the placer can reserve the
            // width it actually needs — and put a short one in the margin
            // beside the problem rather than a line below it.
            estimatedWidth: Self.estimatedWidth(of: text,
                                                xHeight: lineRelativeXHeight)) else { return }
        // Celebrate: the soft ink wash under the finished answer — the same
        // "newly inked" beat instant math gets.
        renderReply(text, placement: placement, celebrate: true,
                    matchStrokes: matchStrokes, purpose: .math)
    }

    // MARK: - Reply rendering (shared by pencil + local paths)

    private enum ReplyRenderPurpose {
        case assistant
        case math
        case pageImport
        case language
        case debate

        var forcesCanvasInk: Bool { self == .pageImport }
        var isVoiceOverAnswer: Bool { self != .pageImport }
        var typesetsUnsupportedUnicode: Bool { self == .language }
        var usesStrictMathFlow: Bool { self == .math }
        var undoName: String {
            switch self {
            case .assistant, .math: "Penpal Reply"
            case .pageImport: "Import Page Ink"
            case .language: "Language Partner Reply"
            case .debate: "Debate Counterpoint"
            }
        }
    }

    /// Picks a local canned line for the new ink and renders it.
    private func renderLocalReply(placement: ReplyPlacement, newStrokes: [PKStroke]) {
        guard case .text(let text) = provider.reply(toNewInk: newStrokes) else { return }
        renderReply(text, placement: placement, matchStrokes: newStrokes)
    }

    /// Writes `text` at `placement`, either as typeset font or drawn in the
    /// user's trained hand, then advances the reply baseline.
    /// `celebrate` adds a soft wash under the finished ink (instant math).
    /// `matchStrokes` supplies the user's tip width. The selected reply color
    /// still wins unless “Match my pen” is enabled.
    /// `completion` fires when the write has genuinely finished (or exited
    /// early — clipped page, empty strokes, font path), so callers that
    /// sequence multiple writes (photo import) can chain on REAL completion.
    /// Timing-based chaining was tried first and produced the worst bug this
    /// pipeline has had: a second write starting during the first one's
    /// preroll steals `pendingBake`, and the first write's animated strokes
    /// are then discarded un-baked as the pen finishes them — ink that
    /// visibly writes and then vanishes.
    private func renderReply(_ text: String, placement: ReplyPlacement,
                             celebrate: Bool = false,
                             matchStrokes: [PKStroke] = [],
                             purpose: ReplyRenderPurpose = .assistant,
                             completion: (() -> Void)? = nil) {
        // PEN-32: publish before drawing. Every reply reaches VoiceOver
        // regardless of which path produced it, and regardless of whether the
        // ink pipeline later clips or re-pages.
        publishForVoiceOver(text, isAnswer: purpose.isVoiceOverAnswer)
        let matched = Self.sampleUserInk(from: matchStrokes)
        let adaptive = settings.sizeMode == .adaptive ? matched?.adaptive : nil
        let handwritingSize = settings.resolvedSize(detected: placement.xHeight,
                                                    adaptive: adaptive?.xHeight)
        let baseWidth = ReplyInkStyle.baseWidth(xHeight: handwritingSize,
                                                weight: settings.penWidthScale,
                                                matching: adaptive?.tipWidth)
        let bakeColor = settings.replyInkColor(matching: matched?.color)

        // Typed-font replies bypass the stroke pipeline entirely.
        let needsUnicodeFont = purpose.typesetsUnsupportedUnicode
            && text.unicodeScalars.contains { !$0.isASCII }
        if (settings.replyStyle == "font" || needsUnicodeFont), !purpose.forcesCanvasInk {
            dissolvePendingBoxIfNeeded()
            let bottom = writeTypedReply(text, placement: placement, color: bakeColor)
            lastReplyBottom = bottom
            ensureRoom(below: bottom + lineGap * 2)
            scrollToReveal(placement.origin.y)
            if celebrate {
                let w = CGFloat(text.count) * placement.xHeight * 0.55 + 8
                let rect = CGRect(x: placement.origin.x,
                                  y: placement.origin.y - placement.xHeight * 1.1,
                                  width: w, height: placement.xHeight * 1.35)
                renderer.celebrateAnswer(in: rect)
            }
            completion?()
            return
        }

        PersonalFontStore.shared.clearVAECache()
        InkUnity.shared.beginSentence()
        StyleRL.shared.beginEpisode(explore: false)

        // Preserve recorded letterforms in prose and math alike; keep math strictly on `.strict`.
        let flowMode: HandwritingFlowMode = (!purpose.usesStrictMathFlow && settings.naturalHandwritingFlow)
            ? .natural : .strict
        var sequence = StrokeFont.layoutSequence(text: text,
                                                 origin: placement.origin,
                                                 xHeight: handwritingSize,
                                                 maxX: placement.maxX,
                                                 lineGap: lineGap,
                                                 maxY: placement.maxY,
                                                 messiness: messiness,
                                                 useUserHand: true,
                                                 settings: settings,
                                                 allowSynthesis: flowMode == .natural,
                                                 flowMode: flowMode)
        if let adaptive {
            sequence.strokes = adaptive.apply(
                to: sequence.strokes,
                baseline: placement.origin.y,
                profileSlant: activeProfileSlant
            )
        }
        if sequence.clipped {
            StyleRL.shared.endEpisode(aborted: true)
            InkUnity.shared.endSentence()
            abandonPendingBox()
            addPage()
            onWritingStateChange?(false)
            onStatus?("Added a page — write again.")
            completion?()
            return
        }
        if settings.diagnostics, sequence.confidence < 0.55 {
            onStatus?("This reply uses low-confidence fallback glyphs. Train its missing letters for a closer match.")
        }
        let strokes = ReplyInkStyle.prepare(sequence.strokes, baseWidth: baseWidth)
        // DIAGNOSTIC (PEN-INK): "it animates but nothing lands on paper" has
        // exactly four possible causes, and they are indistinguishable by
        // eye. Report all four at once so one run identifies it:
        //   1. strokes never baked          -> baked count stays 0
        //   2. baked but transparent        -> alpha ~0
        //   3. baked but hairline           -> width ~0
        //   4. baked outside the page       -> bounds off-canvas
        let diagnoseInk: () -> Void = { [weak self] in
            guard let self, self.settings.diagnostics else { return }
            var alpha: CGFloat = -1
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
            _ = bakeColor.getRed(&r, green: &g, blue: &b, alpha: &alpha)
            let inkBounds = strokes.reduce(CGRect.null) { partial, s in
                s.points.reduce(partial) { $0.union(CGRect(origin: $1, size: .zero)) }
            }
            let onPage = inkBounds.intersects(
                CGRect(x: 0, y: 0, width: self.canvas.bounds.width,
                       height: self.contentHeight))
            self.onStatus?(String(
                format: "ink: %d strokes · w %.2f · alpha %.2f · y %.0f–%.0f · onPage %@ · canvas %d",
                strokes.count, baseWidth, alpha,
                inkBounds.minY, inkBounds.maxY,
                onPage ? "YES" : "NO",
                self.canvas.drawing.strokes.count))
        }
        let bottomY = sequence.bottomY

        let letters = text.filter { $0.isLetter || $0.isNumber }.count
        // Learn from the original capture dynamics rather than the bounded
        // visible widths prepared for PencilKit.
        StyleRL.shared.endEpisode(strokes: sequence.strokes,
                                  xHeight: placement.xHeight,
                                  letterCount: max(1, letters))
        InkUnity.shared.endSentence()

        guard !strokes.isEmpty else {
            abandonPendingBox()
            onWritingStateChange?(false)
            completion?()
            return
        }
        ensureRoom(below: bottomY + lineGap * 2)
        scrollToReveal(placement.origin.y)

        onWritingStateChange?(true)
        pendingBake = (strokes, baseWidth, bottomY, bakeColor)
        bakedUpTo = 0

        let celebrateRect: CGRect = {
            let union = strokes.reduce(CGRect.null) { partial, s in
                let pts = s.points
                guard let first = pts.first else { return partial }
                var r = CGRect(origin: first, size: .zero)
                for p in pts.dropFirst() { r = r.union(CGRect(origin: p, size: .zero)) }
                return partial.union(r.insetBy(dx: -2, dy: -placement.xHeight * 0.15))
            }
            return union.isNull
                ? CGRect(x: placement.origin.x,
                         y: placement.origin.y - placement.xHeight,
                         width: CGFloat(text.count) * placement.xHeight * 0.55,
                         height: placement.xHeight * 1.3)
                : union
        }()

        let preRoll = showDetection ? 0.45 : 0.10
        let gen = loadGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + preRoll) { [weak self] in
            guard let self, self.loadGeneration == gen, self.pendingBake != nil else { return }
            // Match animation color to bake color (and to the user's ink).
            self.renderer.inkColor = self.displayInkColor(for: bakeColor)
            // widths are already absolute tip sizes — don't re-scale by pen slider.
            let savedScale = self.renderer.widthScale
            self.renderer.widthScale = 1
            // PEN-14: open one action around the whole reply. Fifty baked
            // strokes collapse to a single undo the user would call "the reply".
            self.beginUndoableAction(purpose.undoName)
            self.dissolvePendingBoxIfNeeded()
            self.renderer.write(
                strokes,
                baseWidth: baseWidth,
                targetDuration: self.settings.replyWritingDuration,
                onStrokeFinished: { [weak self] i in
                guard let self, let pending = self.pendingBake,
                      i < pending.strokes.count else { return }
                if !self.bakeStroke(pending.strokes[i], baseWidth: pending.baseWidth,
                                    color: pending.color) {
                    // The animation layer is removed the moment this handler
                    // returns — redraw the stroke statically so a failed bake
                    // can never read as ink vanishing while Penpal writes.
                    self.renderer.drawStatic([pending.strokes[i]],
                                             baseWidth: pending.baseWidth)
                }
                self.bakedUpTo = i + 1
            }) { [weak self] in
                guard let self else { return }
                self.renderer.widthScale = savedScale
                self.pendingBake = nil
                self.bakedUpTo = 0
                self.lastReplyBottom = bottomY
                self.endUndoableAction()      // PEN-14
                self.onWritingStateChange?(false)
                self.publishUndoRedo()
                self.flushWritingCompletions()   // PEN-09
                diagnoseInk()
                if celebrate {
                    self.renderer.celebrateAnswer(in: celebrateRect)
                }
                completion?()
            }
        }
    }

    // MARK: Typed-font reply

    /// Builds a typed-reply label (shared by live writing and note restore).
    private func makeTypedLabel(text: String, origin: CGPoint, xHeight: CGFloat,
                                maxX: CGFloat, color: UIColor, fontName: String? = nil) -> UILabel {
        let font = ReplyInkStyle.typeface(name: fontName ?? settings.replyFontName, xHeight: xHeight)

        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineGap
        paragraph.maximumLineHeight = lineGap

        let label = UILabel()
        label.numberOfLines = 0
        label.attributedText = NSAttributedString(string: text, attributes: [
            .font: font,
            .paragraphStyle: paragraph,
            .foregroundColor: color,
        ])

        let width = max(80, maxX - origin.x)
        let measured = label.sizeThatFits(CGSize(width: width,
                                                 height: .greatestFiniteMagnitude))
        // With a fixed line height L, each baseline sits at the fragment
        // bottom minus the descender: first baseline = L - |descender|.
        let top = origin.y - (lineGap - abs(font.descender))
        label.frame = CGRect(x: origin.x, y: top,
                             width: width, height: ceil(measured.height))
        return label
    }

    /// Typesets the reply in the chosen font, first baseline on the reply
    /// line, wrapped to the page, and fades it in. Records it so it persists
    /// with the note. Returns the bottom y.
    private func writeTypedReply(_ text: String, placement: ReplyPlacement,
                                 color: UIColor? = nil,
                                 announceWriting: Bool = true,
                                 isUser: Bool = false) -> CGFloat {
        let rawColor = color ?? settings.inkColor
        let storedHex = rawColor.hexStringIncludingAlpha
        let displayColor = displayTypedColor(from: storedHex, isUserMessage: isUser)
        let label = makeTypedLabel(text: text,
                                   origin: placement.origin,
                                   xHeight: placement.xHeight,
                                   maxX: placement.maxX,
                                   color: displayColor)
        label.alpha = 0
        label.transform = CGAffineTransform(translationX: 0, y: 4)
        canvas.addSubview(label)
        typedLabels.append(label)

        let entry = TypedNoteText(text: text,
                                  x: placement.origin.x,
                                  y: placement.origin.y,
                                  xHeight: placement.xHeight,
                                  maxX: placement.maxX,
                                  isUserMessage: isUser,
                                  fontName: settings.replyFontName,
                                  colorHex: storedHex)
        placedTexts.append(entry)
        onTypedTextsChange?(placedTexts)
        registerTypedReplyUndo(adding: entry)
        publishUndoRedo()

        if announceWriting { onWritingStateChange?(true) }
        UIView.animate(withDuration: 0.7, delay: 0.1, options: [.curveEaseOut]) {
            label.alpha = 1
            label.transform = .identity
        } completion: { [weak self] _ in
            if announceWriting { self?.onWritingStateChange?(false) }
        }

        return label.frame.maxY
    }

    private func registerTypedReplyUndo(adding entry: TypedNoteText) {
        let before = Array(placedTexts.dropLast())
        let after = placedTexts
        registerTypedTextsUndo(restoring: before, redoing: after)
    }

    private func registerTypedTextsUndo(restoring before: [TypedNoteText],
                                        redoing after: [TypedNoteText]) {
        guard let manager = canvas.undoManager else { return }
        manager.registerUndo(withTarget: self) { target in
            target.applyTypedTexts(before)
            target.registerTypedTextsUndo(restoring: after, redoing: before)
        }
        manager.setActionName("Typed Reply")
    }

    private func applyTypedTexts(_ texts: [TypedNoteText]) {
        typedLabels.forEach { $0.removeFromSuperview() }
        typedLabels.removeAll()
        placedTexts = texts
        var typedBottom: CGFloat = 0
        for item in texts {
            let label = makeTypedLabel(
                text: item.text,
                origin: CGPoint(x: item.x, y: item.y),
                xHeight: item.xHeight,
                maxX: item.maxX,
                color: displayTypedColor(from: item.colorHex, isUserMessage: item.isUserMessage),
                fontName: item.fontName
            )
            canvas.addSubview(label)
            typedLabels.append(label)
            typedBottom = max(typedBottom, label.frame.maxY)
        }
        if typedBottom + lineGap * 4 > contentHeight {
            contentHeight = typedBottom + lineGap * 4
            updateContentLayout()
        }
        onTypedTextsChange?(placedTexts)
        publishUndoRedo()
    }

}

// MARK: - Canvas that routes touches to the active code block

/// The page's visual stack never changes in normal writing mode:
///
///     paper → code blocks → PencilKit ink → AI renderer
///
/// Blocks stay UNDER the ink permanently, so an annotation drawn across a
/// block is always visible on top of it — even while that block is being
/// operated. Raising the block instead (the obvious approach) hides the
/// annotation behind opaque web content, which defeats the point of a widget
/// that lives on a page you write on.
///
/// Interaction is therefore decoupled from z-order: exactly one block may be
/// "active" at a time, and while it is, finger touches landing inside its
/// frame are redirected past the ink layer straight into its web content.
///
/// The override is deliberately narrow — one nil check and one rect test —
/// so pages with no active block (the overwhelming majority of touch and
/// hover events, including every pencil stroke) pay nothing at all. An
/// earlier version walked the view hierarchy comparing class names on every
/// event and was measurably laggy.
final class BlockRoutingCanvasView: PKCanvasView {

    /// Set by `MagicPaperView` whenever the active block changes. Weak: the
    /// canvas must never keep a deleted block alive.
    weak var activeBlock: CodeBlockView?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // Fast path — nothing is active, so the page behaves exactly like a
        // plain PencilKit canvas.
        guard let block = activeBlock else { return super.hitTest(point, with: event) }
        let local = convert(point, to: block)
        guard let hit = block.interactiveHit(local, with: event) else {
            return super.hitTest(point, with: event)
        }
        return hit
    }
}
