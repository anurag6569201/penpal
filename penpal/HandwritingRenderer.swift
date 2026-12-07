//
//  HandwritingRenderer.swift
//  penpal
//
//  Animates ink strokes so they appear to be written by an invisible pen:
//  - each stroke reveals via CAShapeLayer strokeEnd
//  - a pen-tip layer travels along the live stroke
//  - human pauses between strokes, per-stroke width variation
//

import UIKit
import PencilKit
import SwiftUI

final class HandwritingRenderer: UIView {

    var inkColor: UIColor = UIColor(Pen.inkAccent)
    /// Ink color resolved for this view's active Light/Dark trait collection.
    var resolvedInkColor: UIColor { inkColor.resolvedColor(with: traitCollection) }
    /// Pen speed in points per second.
    var speed: CGFloat = 320
    var widthScale: CGFloat = 1
    /// How much each stroke's polyline is rounded into a curve before drawing.
    /// 0 = raw captured/synthesized points (straight segments between them);
    /// 1 = fully interpolated Catmull-Rom curve. Removes the "made of little
    /// straight lines / corners" look on sparse glyph outlines (e.g. the round of a d).
    var smoothness: CGFloat = 0
    var isWriting: Bool { generationActive }

    private var inkLayers: [CALayer] = []
    /// Layers created by the write() currently in flight, so an interrupted
    /// write can be replaced wholesale by its instant (static) version.
    private var currentWriteLayers: [CALayer] = []
    /// Called right after stroke `index` finishes animating. When set, the
    /// stroke's animation layer is removed immediately after the call — the
    /// owner is expected to have committed the stroke somewhere permanent
    /// (e.g. into the PKCanvas drawing), making the handoff seamless.
    private var strokeFinishedHandler: ((Int) -> Void)?
    let penDot = CAShapeLayer()
    private let penNib = CAShapeLayer()
    private let nibSlit = CAShapeLayer()
    var writingIndicator: PenpalWritingIndicator = .penpal {
        didSet {
            guard oldValue != writingIndicator else { return }
            updateIndicatorVisibility()
        }
    }

    private func updateIndicatorVisibility() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        penDot.isHidden = !generationActive || writingIndicator != .dot
        penNib.isHidden = !generationActive || writingIndicator != .penpal
        CATransaction.commit()
    }

    private func resetPen() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for indicator in [penDot, penNib] {
            indicator.removeAllAnimations()
            indicator.isHidden = true
            indicator.opacity = 1
        }
        penNib.transform = CATransform3DMakeRotation(0.45, 0, 0, 1)
        CATransaction.commit()
    }

    private func finishPen() {
        penDot.isHidden = true
        guard writingIndicator == .penpal, !reduceMotion else {
            penNib.isHidden = true
            return
        }
        // The nib lifts around its contact point. Never postpone ink completion.
        let lift = CABasicAnimation(keyPath: "transform.translation.y")
        lift.fromValue = 0
        lift.toValue = -6
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [lift, fade]
        group.duration = 0.22
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        penNib.opacity = 0
        CATransaction.commit()
        penNib.add(group, forKey: "finish")
    }
    private var generation = 0
    private var generationActive = false
    /// Per-write multiplier used by the "finish within" response setting.
    private var activeDurationScale = 1.0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        setupPen()
        observeAppearanceChanges()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        setupPen()
        observeAppearanceChanges()
    }

    private func observeAppearanceChanges() {
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: HandwritingRenderer, _) in
            self.refreshAppearance()
        }
    }

    /// Re-resolves cached CGColors on live Light ↔ Dark mode switches.
    func refreshAppearance() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        penDot.fillColor = inkColor.resolvedColor(with: traitCollection).cgColor
        penNib.fillColor = UIColor(Pen.inkAccent).resolvedColor(with: traitCollection).cgColor
        penNib.strokeColor = UIColor(Pen.paperRaised).resolvedColor(with: traitCollection).cgColor
        nibSlit.strokeColor = penNib.strokeColor
        nibSlit.fillColor = penNib.strokeColor
        CATransaction.commit()
    }

    private func setupPen() {
        // A compact contact point sits on the wet ink front. A larger dot makes
        // its leading edge look ahead even when the animation clocks are equal.
        penDot.path = UIBezierPath(
            ovalIn: CGRect(x: -1.5, y: -1.5, width: 3, height: 3)
        ).cgPath
        penDot.fillColor = UIColor(Pen.inkAccent).cgColor
        // A compact fountain nib, drawn natively so it stays sharp at every
        // canvas zoom. Its local origin is the exact ink contact point.
        penDot.name = "penpal.contact"
        penNib.name = "penpal.nib"
        let nib = UIBezierPath()
        nib.move(to: .zero)
        nib.addCurve(to: CGPoint(x: -8, y: -14),
                     controlPoint1: CGPoint(x: -2, y: -6),
                     controlPoint2: CGPoint(x: -7, y: -10))
        nib.addQuadCurve(to: CGPoint(x: -4, y: -24), controlPoint: CGPoint(x: -4, y: -19))
        nib.addLine(to: CGPoint(x: 4, y: -24))
        nib.addQuadCurve(to: CGPoint(x: 8, y: -14), controlPoint: CGPoint(x: 4, y: -19))
        nib.addCurve(to: .zero, controlPoint1: CGPoint(x: 7, y: -10),
                     controlPoint2: CGPoint(x: 2, y: -6))
        nib.close()
        penNib.path = nib.cgPath
        penNib.lineWidth = 0.8
        penNib.lineJoin = .round
        penNib.transform = CATransform3DMakeRotation(0.45, 0, 0, 1)
        let slit = UIBezierPath()
        slit.move(to: CGPoint(x: 0, y: -2))
        slit.addLine(to: CGPoint(x: 0, y: -12))
        slit.append(UIBezierPath(ovalIn: CGRect(x: -1.7, y: -15, width: 3.4, height: 3.4)))
        nibSlit.path = slit.cgPath
        nibSlit.lineWidth = 1
        nibSlit.lineCap = .round
        penNib.addSublayer(nibSlit)
        penDot.isHidden = true
        penNib.isHidden = true
        layer.addSublayer(penDot)
        layer.addSublayer(penNib)
    }

    // MARK: - Public

    func write(_ strokes: [InkStroke], baseWidth: CGFloat,
               targetDuration: TimeInterval? = nil,
               onStrokeFinished: ((Int) -> Void)? = nil,
               completion: (() -> Void)? = nil) {
        generation += 1
        resetPen()
        generationActive = true
        currentWriteLayers.removeAll()
        strokeFinishedHandler = onStrokeFinished
        let gen = generation
        if let targetDuration, targetDuration <= 0 {
            // The owner bakes each stroke into PencilKit in this callback, so
            // no temporary renderer layers are needed for an instant reply.
            for index in strokes.indices { onStrokeFinished?(index) }
            generationActive = false
            completion?()
            return
        }
        if let targetDuration {
            let estimated = estimatedWritingDuration(strokes)
            activeDurationScale = max(0.02, min(20, targetDuration / estimated))
        } else {
            activeDurationScale = 1
        }
        penDot.fillColor = inkColor.resolvedColor(with: traitCollection).cgColor
        penNib.fillColor = UIColor(Pen.inkAccent).resolvedColor(with: traitCollection).cgColor
        penNib.strokeColor = UIColor(Pen.paperRaised).resolvedColor(with: traitCollection).cgColor
        nibSlit.strokeColor = penNib.strokeColor
        nibSlit.fillColor = penNib.strokeColor
        // Reduce Motion keeps the nib at the reply's first point, without
        // tracking, tilt, lift, or repeated pulses.
        if let first = strokes.first(where: { !$0.points.isEmpty })?.points.first {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            penDot.position = first
            penNib.position = first
            CATransaction.commit()
            updateIndicatorVisibility()
        }
        writeStroke(at: 0, strokes: strokes, baseWidth: baseWidth, gen: gen) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.finishPen()
            self.generationActive = false
            completion?()
        }
    }

    func cancelWriting() {
        generation += 1
        generationActive = false
        resetPen()
        cancelPondering()
        cancelCelebrate()
    }

    func clearInk() {
        cancelWriting()
        cancelMarking()
        clearAnswerGhost()
        clearReplyGuide()
        inkLayers.forEach { $0.removeFromSuperlayer() }
        inkLayers.removeAll()
        currentWriteLayers.removeAll()
    }

    // MARK: - Pondering (thinking beat before an instant answer)

    var ponderLayers: [CALayer] = []
    var ponderGeneration = 0
    /// Tutor marks under the student's own working (PEN-16). Kept separate
    /// from ponderLayers so endAnalyzing() doesn't wipe the mark away.
    var markLayers: [CALayer] = []
    var celebrateLayers: [CALayer] = []
    var celebrateGeneration = 0

    /// Soft "reading this" cue: a faint wash under the ink + a breathing
    /// underline — never a double-drawn stroke overlay on top of PencilKit.
    /// Only for math reads (`=` / boxed ink), never for companion pauses.
    func beginAnalyzing(strokes: [PKStroke]) {
        cancelPondering()
        guard !strokes.isEmpty else { return }
        ponderGeneration += 1
        let start = CACurrentMediaTime() + 0.02

        let bounds = strokes.reduce(CGRect.null) { $0.union($1.renderBounds) }
        guard !bounds.isNull, bounds.width > 2, bounds.height > 2 else { return }
        let padX = max(8, bounds.height * 0.22)
        let padY = max(4, bounds.height * 0.18)
        let washRect = bounds.insetBy(dx: -padX, dy: -padY)

        let wash = CAShapeLayer()
        wash.name = "analyzeWash"
        wash.path = UIBezierPath(roundedRect: washRect,
                                 cornerRadius: min(14, washRect.height * 0.4)).cgPath
        wash.fillColor = resolvedInkColor.withAlphaComponent(0.11).cgColor
        wash.opacity = 0.55
        layer.insertSublayer(wash, below: penDot)
        ponderLayers.append(wash)

        pulse(wash, from: 0.35, to: 0.9, duration: 0.85, begin: start)

        let y = bounds.maxY + max(3, bounds.height * 0.1)
        let underline = CAShapeLayer()
        let line = UIBezierPath()
        line.move(to: CGPoint(x: bounds.minX, y: y))
        line.addLine(to: CGPoint(x: bounds.maxX, y: y))
        underline.path = line.cgPath
        underline.fillColor = nil
        underline.strokeColor = resolvedInkColor.withAlphaComponent(0.5).cgColor
        underline.lineWidth = max(1.5, bounds.height * 0.06)
        underline.lineCap = .round
        underline.opacity = 0.7
        layer.insertSublayer(underline, below: penDot)
        ponderLayers.append(underline)

        pulse(underline, from: 0.35, to: 1.0, duration: 0.7, begin: start + 0.08)

        // Living equals + structure filaments (silent magic).
        attachMathMagic(whileAnalyzing: strokes, at: start)
    }

    func endAnalyzing() {
        cancelPondering()
    }

    // MARK: - Reply guide (PEN-22)

    private var replyGuideLayer: CAShapeLayer?

    /// A faint line showing where a reply would be written. Shown on Pencil
    /// hover, so the user knows where ink will land before committing.
    ///
    /// Idempotent on purpose: hover fires continuously as the pen moves, so
    /// this updates an existing layer rather than rebuilding one per event —
    /// otherwise it would thrash CoreAnimation at pointer-move frequency.
    func showReplyGuide(at baseline: CGFloat, from startX: CGFloat, to endX: CGFloat) {
        guard endX > startX + 8 else { return }
        let path = UIBezierPath()
        path.move(to: CGPoint(x: startX, y: baseline))
        path.addLine(to: CGPoint(x: endX, y: baseline))

        if let existing = replyGuideLayer {
            existing.path = path.cgPath
            return
        }
        let guide = CAShapeLayer()
        guide.name = "replyGuide"
        guide.path = path.cgPath
        guide.fillColor = nil
        guide.strokeColor = resolvedInkColor.withAlphaComponent(0.28).cgColor
        guide.lineWidth = 1.5
        guide.lineCap = .round
        guide.lineDashPattern = [4, 6]
        layer.insertSublayer(guide, below: penDot)
        replyGuideLayer = guide

        guard !reduceMotion else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.15
        guide.add(fade, forKey: "in")
    }

    func clearReplyGuide() {
        replyGuideLayer?.removeFromSuperlayer()
        replyGuideLayer = nil
    }

    // MARK: - Live answer preview (PEN-11)

    var ghostAnswerLayers: [CALayer] = []

    /// Shows the computed answer faintly, just past the user's "=", before
    /// they have committed to anything.
    ///
    /// Deliberately drawn in the user's own stroke font rather than a label:
    /// the preview is a suggestion of ink, so it must look like ink. It sits
    /// at low opacity — present enough to read, faint enough that it clearly
    /// hasn't been written yet.
    ///
    /// Strictly on-device (`MathEvaluator`). A network round-trip here would
    /// make the page feel laggy while the pen is still down, which is fatal
    /// on a writing surface — better no preview than a late one.
    func showAnswerGhost(_ strokes: [InkStroke], baseWidth: CGFloat) {
        clearAnswerGhost()
        guard !strokes.isEmpty else { return }

        for stroke in strokes {
            guard stroke.points.count > 1 else { continue }
            let path = UIBezierPath()
            path.move(to: stroke.points[0])
            for p in stroke.points.dropFirst() { path.addLine(to: p) }

            let layer = CAShapeLayer()
            layer.name = "answerGhost"
            layer.path = path.cgPath
            layer.fillColor = nil
            layer.strokeColor = resolvedInkColor.withAlphaComponent(0.42).cgColor
            layer.lineWidth = baseWidth
            layer.lineCap = .round
            layer.lineJoin = .round
            self.layer.insertSublayer(layer, below: penDot)
            ghostAnswerLayers.append(layer)

            guard !reduceMotion else { continue }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.18
            layer.add(fade, forKey: "in")
        }
    }

    func clearAnswerGhost() {
        ghostAnswerLayers.forEach { $0.removeFromSuperlayer() }
        ghostAnswerLayers.removeAll()
    }

    var isShowingAnswerGhost: Bool { !ghostAnswerLayers.isEmpty }

    // MARK: - Accessibility (PEN-32)

    /// PEN-32 — Reduce Motion is a correctness requirement here, not polish.
    ///
    /// This renderer's cues are mostly INFINITE pulses: the analyzing wash,
    /// the breathing underline, the box trace. Continuous looping motion in
    /// the user's peripheral vision is exactly what triggers vestibular
    /// discomfort, and unlike a one-shot transition it never stops.
    ///
    /// The rule applied throughout: keep the *meaning*, drop the *movement*.
    /// A cue that pulsed now sits at a steady, clearly-visible opacity — the
    /// user still sees what Penpal is looking at; it just holds still.
    var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    /// Adds a repeating pulse, or a steady state when Reduce Motion is on.
    private func pulse(_ layer: CALayer, from: Double, to: Double,
                       duration: Double, begin: CFTimeInterval) {
        guard !reduceMotion else {
            layer.opacity = Float(max(from, to))
            return
        }
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.autoreverses = true
        animation.repeatCount = .infinity
        animation.beginTime = begin
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: "pulse")
    }

    /// Adds a draw-on stroke animation, or shows the finished line at once.
    private func drawOn(_ layer: CAShapeLayer, duration: Double) {
        guard !reduceMotion else { return }
        let animation = CABasicAnimation(keyPath: "strokeEnd")
        animation.fromValue = 0
        animation.toValue = 1
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(animation, forKey: "draw")
    }

    // MARK: - Marking a line (PEN-16)

    /// Draws a soft underline beneath a line of the student's own working,
    /// the way a tutor would run a pencil under it.
    ///
    /// Deliberately NOT a red box or a cross. This marks a *place to look*,
    /// not a failure — a student who feels caught out stops showing their
    /// working, which defeats the feature. The line draws on rather than
    /// appearing, so it reads as someone marking the page beside you.
    func markLine(_ rect: CGRect) {
        guard !rect.isNull, rect.width > 2 else { return }
        cancelMarking()

        let y = rect.maxY + max(2, rect.height * 0.12)
        let path = UIBezierPath()
        path.move(to: CGPoint(x: rect.minX, y: y))
        // A slight rise to the right — a hand-drawn line is never level.
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: y - rect.height * 0.06),
            controlPoint: CGPoint(x: rect.midX, y: y + rect.height * 0.05))

        let mark = CAShapeLayer()
        mark.name = "workMark"
        mark.path = path.cgPath
        mark.fillColor = nil
        mark.strokeColor = resolvedInkColor.withAlphaComponent(0.55).cgColor
        mark.lineWidth = max(1.6, rect.height * 0.07)
        mark.lineCap = .round
        layer.insertSublayer(mark, below: penDot)
        markLayers.append(mark)

        drawOn(mark, duration: 0.4)
    }

    func cancelMarking() {
        markLayers.forEach { $0.removeFromSuperlayer() }
        markLayers.removeAll()
    }

    // MARK: - Box gesture feedback (boxed problems)

    /// A brighter breathing trace of the user's exact box. Multi-stroke boxes
    /// share one container so the tiny scale change moves as one shape rather
    /// than making each side drift independently.
    func traceBox(_ strokes: [PKStroke]) {
        let geometries = strokes.compactMap { stroke in
            Self.ghostPath(for: stroke)
        }
        guard !geometries.isEmpty else { return }
        let boxBounds = geometries.reduce(CGRect.null) {
            $0.union($1.0.bounds)
        }
        guard !boxBounds.isNull else { return }

        let glow = CALayer()
        glow.name = "boxTrace"
        glow.frame = boxBounds
        glow.opacity = 0.78

        for (path, width, color) in geometries {
            var translation = CGAffineTransform(
                translationX: -boxBounds.minX,
                y: -boxBounds.minY
            )
            let trace = CAShapeLayer()
            trace.path = path.cgPath.copy(using: &translation)
            trace.fillColor = nil
            trace.strokeColor = color.withAlphaComponent(0.52).cgColor
            trace.lineWidth = width + 0.9
            trace.lineCap = .round
            trace.lineJoin = .round
            trace.shadowColor = color.withAlphaComponent(0.70).cgColor
            trace.shadowRadius = 5
            trace.shadowOpacity = 0.72
            trace.shadowOffset = .zero
            trace.shadowPath = trace.path
            glow.addSublayer(trace)
        }

        layer.insertSublayer(glow, below: penDot)
        ponderLayers.append(glow)

        let start = CACurrentMediaTime() + 0.02
        pulse(glow, from: 0.30, to: 0.95, duration: 0.92, begin: start)
        guard !reduceMotion else { return }
        let breathe = CABasicAnimation(keyPath: "transform.scale")
        breathe.fromValue = 0.995
        breathe.toValue = 1.012
        breathe.duration = 1.05
        breathe.autoreverses = true
        breathe.repeatCount = .infinity
        breathe.beginTime = start
        breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        glow.add(breathe, forKey: "boxBreathe")
    }

    func traceBox(_ stroke: PKStroke) {
        traceBox([stroke])
    }

    /// The box did its job — a ghost of the stroke fades away while the real
    /// stroke is removed from the canvas, so the page keeps only actual work.
    func dissolveStrokeGhost(_ stroke: PKStroke) {
        guard let (path, width, color) = Self.ghostPath(for: stroke) else { return }
        let ghost = CAShapeLayer()
        ghost.name = "boxDissolve"
        ghost.path = path.cgPath
        ghost.fillColor = nil
        ghost.strokeColor = color.cgColor
        ghost.lineWidth = width
        ghost.lineCap = .round
        ghost.lineJoin = .round
        ghost.opacity = 0.9
        layer.insertSublayer(ghost, below: penDot)

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.9
        fade.toValue = 0
        fade.duration = 0.55
        fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        ghost.add(fade, forKey: "fade")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
            ghost.removeFromSuperlayer()
        }
    }

    /// Polyline of the stroke in drawing coordinates, with its pen width and
    /// ink color — the raw material for trace/dissolve ghosts.
    private static func ghostPath(for stroke: PKStroke) -> (UIBezierPath, CGFloat, UIColor)? {
        var pts: [CGPoint] = []
        for p in stroke.path.interpolatedPoints(by: .distance(3)) {
            pts.append(p.location.applying(stroke.transform))
        }
        guard pts.count > 1 else { return nil }
        let path = UIBezierPath()
        path.move(to: pts[0])
        for p in pts.dropFirst() { path.addLine(to: p) }
        let width = max(2, stroke.path.first.map { $0.size.width } ?? 3)
        return (path, width, stroke.ink.color)
    }

    /// Soft ink wash under a freshly written answer — bright for a beat, then
    /// settles away so the result feels newly inked without a highlight box.
    func celebrateAnswer(in rect: CGRect) {
        guard !rect.isNull, rect.width > 2, rect.height > 2 else { return }
        celebrateGeneration += 1
        let gen = celebrateGeneration
        celebrateLayers.forEach { $0.removeFromSuperlayer() }
        celebrateLayers.removeAll()

        let pad = max(4, rect.height * 0.2)
        let wash = CAShapeLayer()
        wash.path = UIBezierPath(roundedRect: rect.insetBy(dx: -pad, dy: -pad * 0.5),
                                 cornerRadius: min(10, rect.height * 0.35)).cgPath
        wash.fillColor = resolvedInkColor.withAlphaComponent(0.16).cgColor
        wash.opacity = 0
        layer.insertSublayer(wash, below: penDot)
        celebrateLayers.append(wash)

        let t0 = CACurrentMediaTime()
        let fadeIn = CABasicAnimation(keyPath: "opacity")
        fadeIn.fromValue = 0
        fadeIn.toValue = 1
        fadeIn.duration = 0.12
        fadeIn.beginTime = t0
        fadeIn.fillMode = .backwards

        let fadeOut = CABasicAnimation(keyPath: "opacity")
        fadeOut.fromValue = 1
        fadeOut.toValue = 0
        fadeOut.beginTime = t0 + 0.28
        fadeOut.duration = 0.38
        fadeOut.fillMode = .forwards
        fadeOut.isRemovedOnCompletion = false

        wash.add(fadeIn, forKey: "in")
        wash.add(fadeOut, forKey: "out")
        wash.opacity = 0

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
            guard let self, self.celebrateGeneration == gen else { return }
            wash.removeFromSuperlayer()
            self.celebrateLayers.removeAll { $0 === wash }
        }
    }

    /// Ink-native "working it out" beat: a soft underline draws under the
    /// expression and three pen dots hop at the answer spot — no bounding
    /// box. Then `completion` runs (write the answer).
    func ponder(at point: CGPoint, xHeight: CGFloat, duration: TimeInterval,
                highlighting: CGRect? = nil,
                completion: @escaping () -> Void) {
        cancelPondering()
        ponderGeneration += 1
        let gen = ponderGeneration
        let radius = max(1.8, xHeight * 0.10)
        let gap = radius * 3.6
        let start = CACurrentMediaTime() + 0.04

        if let rect = highlighting, !rect.isNull, rect.width > 4 {
            // Growing underline under the ink — reads as "this is being
            // solved" without a card/box around the writing.
            let y = rect.maxY + max(3, xHeight * 0.12)
            let underline = CAShapeLayer()
            let path = UIBezierPath()
            path.move(to: CGPoint(x: rect.minX, y: y))
            path.addLine(to: CGPoint(x: rect.maxX, y: y))
            underline.path = path.cgPath
            underline.fillColor = nil
            underline.strokeColor = resolvedInkColor.withAlphaComponent(0.55).cgColor
            underline.lineWidth = max(1.6, xHeight * 0.07)
            underline.lineCap = .round
            underline.strokeEnd = 0
            underline.opacity = 0
            layer.insertSublayer(underline, below: penDot)
            ponderLayers.append(underline)

            let fadeIn = CABasicAnimation(keyPath: "opacity")
            fadeIn.fromValue = 0
            fadeIn.toValue = 1
            fadeIn.duration = 0.18
            fadeIn.beginTime = start
            fadeIn.fillMode = .backwards
            underline.opacity = 1

            let draw = CABasicAnimation(keyPath: "strokeEnd")
            draw.fromValue = 0
            draw.toValue = 1
            draw.duration = min(0.55, duration * 0.45)
            draw.beginTime = start
            draw.timingFunction = CAMediaTimingFunction(name: .easeOut)
            draw.fillMode = .forwards
            draw.isRemovedOnCompletion = false
            underline.strokeEnd = 1

            let shimmer = CAKeyframeAnimation(keyPath: "opacity")
            shimmer.values = [1, 0.45, 1, 0.55, 1]
            shimmer.keyTimes = [0, 0.25, 0.5, 0.75, 1]
            shimmer.duration = duration
            shimmer.beginTime = start

            let fadeOut = CABasicAnimation(keyPath: "opacity")
            fadeOut.fromValue = 1
            fadeOut.toValue = 0
            fadeOut.beginTime = start + duration
            fadeOut.duration = 0.28
            fadeOut.fillMode = .forwards
            fadeOut.isRemovedOnCompletion = false

            underline.add(fadeIn, forKey: "fadeIn")
            underline.add(draw, forKey: "draw")
            underline.add(shimmer, forKey: "shimmer")
            underline.add(fadeOut, forKey: "fadeOut")
        }

        for i in 0..<3 {
            let dot = CAShapeLayer()
            dot.path = UIBezierPath(ovalIn: CGRect(x: -radius, y: -radius,
                                                   width: 2 * radius,
                                                   height: 2 * radius)).cgPath
            dot.fillColor = resolvedInkColor.withAlphaComponent(0.9).cgColor
            dot.position = CGPoint(x: point.x + CGFloat(i) * gap, y: point.y)
            dot.opacity = 0
            layer.addSublayer(dot)
            ponderLayers.append(dot)

            let pulse = CAKeyframeAnimation(keyPath: "opacity")
            pulse.values = [0, 1, 0.2, 1, 0.2, 1, 0]
            pulse.keyTimes = [0, 0.12, 0.32, 0.5, 0.68, 0.85, 1]
            pulse.duration = duration
            pulse.beginTime = start + Double(i) * 0.12
            pulse.fillMode = .backwards
            dot.add(pulse, forKey: "ponder")

            let hop = CAKeyframeAnimation(keyPath: "transform.translation.y")
            hop.values = [0, -radius * 2.1, 0, -radius * 1.4, 0, -radius * 0.8, 0]
            hop.keyTimes = [0, 0.18, 0.36, 0.54, 0.72, 0.88, 1]
            hop.duration = duration
            hop.beginTime = pulse.beginTime
            hop.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            dot.add(hop, forKey: "hop")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.35) { [weak self] in
            guard let self, self.ponderGeneration == gen else { return }
            self.cancelPondering()
            completion()
        }
    }

    func cancelPondering() {
        ponderGeneration += 1
        ponderLayers.forEach { $0.removeFromSuperlayer() }
        ponderLayers.removeAll()
    }

    func cancelCelebrate() {
        celebrateGeneration += 1
        celebrateLayers.forEach { $0.removeFromSuperlayer() }
        celebrateLayers.removeAll()
    }

    /// Draws strokes instantly — same layer construction as animated writing
    /// (same smoothing, outlines, alphas), just without the reveal animation
    /// or pen dot. Used to restore saved replies on note load and to complete
    /// an interrupted reply, so the result is visually identical to what the
    /// animation would have produced.
    func drawStatic(_ strokes: [InkStroke], baseWidth: CGFloat) {
        for rawStroke in strokes {
            if rawStroke.isDot, let c = rawStroke.points.first {
                let dot = CAShapeLayer()
                let r = rawStroke.dotRadius
                dot.path = UIBezierPath(ovalIn: CGRect(x: c.x - r, y: c.y - r,
                                                       width: 2 * r, height: 2 * r)).cgPath
                dot.fillColor = resolvedInkColor.withAlphaComponent(resolvedInkColor.cgColor.alpha * rawStroke.opacity).cgColor
                layer.insertSublayer(dot, below: penDot)
                inkLayers.append(dot)
                continue
            }
            guard rawStroke.points.count > 1 else { continue }
            let stroke = Self.smoothed(rawStroke, amount: smoothness)

            let centerline = UIBezierPath()
            centerline.move(to: stroke.points[0])
            for i in 1..<stroke.points.count {
                centerline.addLine(to: stroke.points[i])
            }

            if let capturedWidths = stroke.widths, capturedWidths.count == stroke.points.count {
                let widths = capturedWidths.map { $0 * widthScale }
                if let outline = Self.variableWidthOutline(points: stroke.points, widths: widths) {
                    let fill = CAShapeLayer()
                    fill.path = outline
                    // Full opacity — partial alpha meant overlapping ink
                    // (connectors, retraces, ligature joins) compounded into
                    // visibly darker patches while single strokes stayed
                    // lighter, making the tone look uneven letter to letter.
                    fill.fillColor = resolvedInkColor.withAlphaComponent(resolvedInkColor.cgColor.alpha * stroke.opacity).cgColor
                    fill.strokeColor = nil
                    layer.insertSublayer(fill, below: penDot)
                    inkLayers.append(fill)
                    continue
                }
            }
            let shape = CAShapeLayer()
            shape.path = centerline.cgPath
            shape.strokeColor = resolvedInkColor.withAlphaComponent(resolvedInkColor.cgColor.alpha * stroke.opacity).cgColor
            shape.fillColor = nil
            shape.lineWidth = baseWidth
            shape.lineCap = .round
            shape.lineJoin = .round
            layer.insertSublayer(shape, below: penDot)
            inkLayers.append(shape)
        }
    }

    /// Stops the current animated write and removes its layers (the owner is
    /// committing the strokes elsewhere, e.g. into the canvas drawing).
    func abandonCurrentWrite() {
        cancelWriting()
        currentWriteLayers.forEach { $0.removeFromSuperlayer() }
        inkLayers.removeAll { candidate in
            currentWriteLayers.contains { $0 === candidate }
        }
        currentWriteLayers.removeAll()
        strokeFinishedHandler = nil
    }

    /// Stops the current animated write and replaces whatever it had drawn so
    /// far with the complete strokes, drawn instantly and identically.
    func finishCurrentWriteInstantly(_ strokes: [InkStroke], baseWidth: CGFloat) {
        abandonCurrentWrite()
        drawStatic(strokes, baseWidth: baseWidth)
    }

    /// Per-stroke handoff: notify the owner, then (if a handler is installed)
    /// retire the animation layer — the stroke now lives in the canvas.
    private func finishStroke(index: Int, layer: CALayer?, gen: Int) {
        guard generation == gen else { return }
        guard let handler = strokeFinishedHandler else { return }
        handler(index)
        if let layer {
            layer.removeFromSuperlayer()
            inkLayers.removeAll { $0 === layer }
            currentWriteLayers.removeAll { $0 === layer }
        }
    }

    /// Briefly flashes a dashed rectangle + detected line boxes (debug overlay).
    func flashDetection(bounds: CGRect, lines: [DetectedLine], baseline: CGPoint) {
        let group = CALayer()

        let box = CAShapeLayer()
        box.path = UIBezierPath(roundedRect: bounds.insetBy(dx: -8, dy: -8), cornerRadius: 6).cgPath
        box.fillColor = nil
        box.strokeColor = UIColor.systemGray.cgColor
        box.lineWidth = 1
        box.lineDashPattern = [5, 5]
        group.addSublayer(box)

        for line in lines {
            let l = CAShapeLayer()
            l.path = UIBezierPath(rect: line.rect).cgPath
            l.fillColor = nil
            l.strokeColor = UIColor.systemTeal.withAlphaComponent(0.7).cgColor
            l.lineWidth = 0.8
            group.addSublayer(l)
        }

        let cross = CAShapeLayer()
        let cp = UIBezierPath()
        cp.move(to: CGPoint(x: baseline.x - 7, y: baseline.y))
        cp.addLine(to: CGPoint(x: baseline.x + 7, y: baseline.y))
        cp.move(to: CGPoint(x: baseline.x, y: baseline.y - 7))
        cp.addLine(to: CGPoint(x: baseline.x, y: baseline.y + 7))
        cross.path = cp.cgPath
        cross.strokeColor = UIColor.systemRed.withAlphaComponent(0.8).cgColor
        cross.lineWidth = 1.5
        group.addSublayer(cross)

        layer.addSublayer(group)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.beginTime = CACurrentMediaTime() + 1.2
        fade.duration = 0.6
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        group.add(fade, forKey: "fade")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            group.removeFromSuperlayer()
        }
    }

    // MARK: - Animation

    /// Estimates the current natural write time so a timed response can scale
    /// stroke travel and pen-lift pauses together instead of merely moving the
    /// pen faster while leaving long gaps between letters.
    private func estimatedWritingDuration(_ strokes: [InkStroke]) -> TimeInterval {
        let tempoScale = Double(320 / max(40, speed))
        var total = 0.0

        for (index, raw) in strokes.enumerated() {
            if raw.isDot {
                total += 0.08
            } else if raw.points.count > 1 {
                let stroke = Self.smoothed(raw, amount: smoothness)
                if let real = stroke.duration {
                    total += 0.012 + max(0.04, real * tempoScale)
                } else {
                    var length: CGFloat = 0
                    for pointIndex in 1..<stroke.points.count {
                        length += hypot(
                            stroke.points[pointIndex].x - stroke.points[pointIndex - 1].x,
                            stroke.points[pointIndex].y - stroke.points[pointIndex - 1].y
                        )
                    }
                    total += 0.012 + max(0.04, Double(length / speed))
                }
            }

            // writeStroke takes a small pen-lift beat even after the final
            // stroke before it completes, so include that beat in the target.
            var pause = 0.065
            if index + 1 < strokes.count {
                let next = strokes[index + 1]
                if let real = next.pauseBefore {
                    pause = min(1.2, max(0, real * tempoScale))
                }
                if next.isWordStart {
                    pause = max(
                        pause,
                        Double(PersonalFontStore.shared.profile.wordPause) * tempoScale
                    )
                }
            }
            total += pause
        }
        return max(0.05, total)
    }

    private func writeStroke(at index: Int, strokes: [InkStroke], baseWidth: CGFloat,
                             gen: Int, completion: @escaping () -> Void) {
        guard generation == gen else { return }
        guard index < strokes.count else { completion(); return }
        let rawStroke = strokes[index]
        // 320 pt/s is the "natural" reference: captured tempos play back 1:1
        // when the speed slider sits at its default.
        let tempoScale = Double(320 / max(40, speed))

        // Advances to the next stroke. `fromPoint` is where the pen just lifted
        // off; during the inter-stroke pause it glides to the next stroke's start
        // (arcing up like a real hand) instead of teleporting.
        let advance: (CGPoint) -> Void = { [weak self] fromPoint in
            guard let self, self.generation == gen else { return }
            var pause = Double.random(in: 0.03...0.10)
            var nextStart: CGPoint? = nil
            if index + 1 < strokes.count {
                let nxt = strokes[index + 1]
                if let real = nxt.pauseBefore { pause = min(1.2, max(0, real * tempoScale)) }
                if nxt.isWordStart {
                    pause = max(pause, Double(PersonalFontStore.shared.profile.wordPause) * tempoScale)
                }
                nextStart = nxt.points.first
            }
            pause *= self.activeDurationScale
            if let ns = nextStart { self.glidePen(from: fromPoint, to: ns, over: pause) }
            DispatchQueue.main.asyncAfter(deadline: .now() + pause) { [weak self] in
                self?.writeStroke(at: index + 1, strokes: strokes, baseWidth: baseWidth,
                                  gen: gen, completion: completion)
            }
        }

        if rawStroke.isDot, let c = rawStroke.points.first {
            let dot = CAShapeLayer()
            let r = rawStroke.dotRadius
            dot.path = UIBezierPath(ovalIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)).cgPath
            dot.fillColor = resolvedInkColor.withAlphaComponent(resolvedInkColor.cgColor.alpha * rawStroke.opacity).cgColor
            layer.insertSublayer(dot, below: penDot)
            inkLayers.append(dot)
            currentWriteLayers.append(dot)
            movePen(to: c)
            let pop = CABasicAnimation(keyPath: "transform.scale")
            pop.fromValue = 0.2
            pop.toValue = 1
            let dotDuration = max(0.008, 0.08 * activeDurationScale)
            pop.duration = dotDuration
            dot.add(pop, forKey: "pop")
            DispatchQueue.main.asyncAfter(deadline: .now() + dotDuration) { [weak self] in
                self?.finishStroke(index: index, layer: dot, gen: gen)
                advance(c)
            }
            return
        }

        guard rawStroke.points.count > 1 else {
            finishStroke(index: index, layer: nil, gen: gen)
            advance(penDot.position)
            return
        }

        // Round the raw polyline into a curve so sparse glyph outlines don't
        // read as little straight segments with corners. Everything below draws
        // from this smoothed copy (points, widths and tempo resampled together).
        let stroke = Self.smoothed(rawStroke, amount: smoothness)

        let centerline = UIBezierPath()
        centerline.move(to: stroke.points[0])
        var length: CGFloat = 0
        for i in 1..<stroke.points.count {
            centerline.addLine(to: stroke.points[i])
            length += hypot(stroke.points[i].x - stroke.points[i - 1].x,
                            stroke.points[i].y - stroke.points[i - 1].y)
        }

        let duration: Double
        if let real = stroke.duration {
            duration = max(0.008, real * tempoScale * activeDurationScale)
        } else {
            duration = max(0.008, Double(length / speed) * activeDurationScale)
        }

        // One timing curve drives BOTH the ink reveal and the pen dot, so the
        // dot always sits exactly at the writing tip. Captured tempo when we
        // have it; otherwise a curvature profile that slows into bends and eases
        // in/out at the ends — the hand-drawing-a-letter feel.
        let keyTimes = Self.travelKeyTimes(stroke)
        // Both animations receive one absolute start time. Adding animations
        // sequentially without this can put the pen a frame ahead of the mask.
        let leadIn = 0.012 * activeDurationScale
        let animationStart = CACurrentMediaTime() + leadIn
        let inkLayer: CAShapeLayer

        if let capturedWidths = stroke.widths, capturedWidths.count == stroke.points.count {
            let widths = capturedWidths.map { $0 * widthScale }
            guard let outline = Self.variableWidthOutline(points: stroke.points, widths: widths) else {
                finishStroke(index: index, layer: nil, gen: gen)
                advance(penDot.position)
                return
            }
            // Pressure-varying ink: filled outline revealed by a stroked mask
            // that grows along the centerline.
            let fill = CAShapeLayer()
            fill.path = outline
            fill.fillColor = resolvedInkColor.withAlphaComponent(resolvedInkColor.cgColor.alpha * stroke.opacity).cgColor
            fill.strokeColor = nil

            let mask = CAShapeLayer()
            mask.path = centerline.cgPath
            mask.strokeColor = UIColor.black.cgColor
            mask.fillColor = nil
            mask.lineWidth = (widths.max() ?? baseWidth) + 3
            mask.lineCap = .round
            mask.lineJoin = .round
            fill.mask = mask

            let reveal = Self.revealAnimation(
                points: stroke.points,
                keyTimes: keyTimes,
                duration: duration,
                beginTime: animationStart
            )
            mask.strokeEnd = 1
            mask.add(reveal, forKey: "reveal")
            inkLayer = fill
        } else {
            let shape = CAShapeLayer()
            shape.path = centerline.cgPath
            shape.strokeColor = resolvedInkColor.withAlphaComponent(resolvedInkColor.cgColor.alpha * stroke.opacity).cgColor
            shape.fillColor = nil
            shape.lineWidth = baseWidth
            shape.lineCap = .round
            shape.lineJoin = .round

            let reveal = Self.revealAnimation(
                points: stroke.points,
                keyTimes: keyTimes,
                duration: duration,
                beginTime: animationStart
            )
            shape.strokeEnd = 1
            shape.add(reveal, forKey: "reveal")
            inkLayer = shape
        }

        layer.insertSublayer(inkLayer, below: penDot)
        inkLayers.append(inkLayer)
        currentWriteLayers.append(inkLayer)

        // The dot traces the exact same points on the exact same clock as the
        // reveal, so it reads as the dot drawing the letter — not sliding along
        // a rail. Dense (smoothed) points make the linear hops hug the curve.
        let travelDot = CAKeyframeAnimation(keyPath: "position")
        travelDot.values = stroke.points.map { NSValue(cgPoint: $0) }
        travelDot.keyTimes = keyTimes
        travelDot.calculationMode = .linear
        travelDot.duration = duration
        travelDot.beginTime = animationStart
        travelDot.fillMode = .backwards
        movePen(to: stroke.points[0])
        if !reduceMotion {
            if writingIndicator == .dot { penDot.add(travelDot, forKey: "travel") }
            if writingIndicator == .penpal {
                penNib.add(travelDot, forKey: "travel")
                let horizontal = (stroke.points.last?.x ?? 0) - stroke.points[0].x
                let tilt = CABasicAnimation(keyPath: "transform.rotation.z")
                tilt.fromValue = penNib.presentation()?.value(forKeyPath: "transform.rotation.z") ?? 0.45
                tilt.toValue = 0.45 + min(0.12, max(-0.12, horizontal / 180))
                tilt.duration = min(0.16, duration)
                tilt.autoreverses = true
                tilt.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                penNib.add(tilt, forKey: "tilt")
            }
        }
        let endPoint = stroke.points.last ?? penDot.position
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        penDot.position = endPoint
        if !reduceMotion { penNib.position = endPoint }
        CATransaction.commit()

        DispatchQueue.main.asyncAfter(deadline: .now() + leadIn + duration) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.finishStroke(index: index, layer: inkLayer, gen: gen)
            advance(endPoint)
        }
    }

    /// Builds a closed outline around a polyline with per-point widths,
    /// producing natural pressure-varying ink. Round caps via end circles.
    static func variableWidthOutline(points: [CGPoint], widths: [CGFloat]) -> CGPath? {
        guard points.count > 1, points.count == widths.count else { return nil }
        var left: [CGPoint] = []
        var right: [CGPoint] = []

        for i in 0..<points.count {
            let prev = points[max(0, i - 1)]
            let next = points[min(points.count - 1, i + 1)]
            var tx = next.x - prev.x
            var ty = next.y - prev.y
            let len = hypot(tx, ty)
            if len < 0.001 { tx = 1; ty = 0 } else { tx /= len; ty /= len }
            let edgeTaper: CGFloat = (i == 0 || i == points.count - 1) ? 0.68 : 1
            let half = max(0.45, widths[i] * edgeTaper / 2)
            let nx = -ty, ny = tx
            left.append(CGPoint(x: points[i].x + nx * half, y: points[i].y + ny * half))
            right.append(CGPoint(x: points[i].x - nx * half, y: points[i].y - ny * half))
        }

        let path = CGMutablePath()
        path.move(to: left[0])
        for p in left.dropFirst() { path.addLine(to: p) }
        for p in right.reversed() { path.addLine(to: p) }
        path.closeSubpath()

        if let first = points.first, let fw = widths.first {
            path.addEllipse(in: CGRect(x: first.x - fw / 2, y: first.y - fw / 2, width: fw, height: fw))
        }
        if let last = points.last, let lw = widths.last {
            path.addEllipse(in: CGRect(x: last.x - lw / 2, y: last.y - lw / 2, width: lw, height: lw))
        }
        return path
    }

    /// Resamples a stroke's polyline through a Catmull-Rom spline, blended
    /// toward the original straight-line path by `amount` (0 = unchanged, the
    /// raw points; 1 = fully curved). Widths and per-point times are
    /// interpolated in parallel so pressure and captured tempo are preserved.
    static func smoothed(_ stroke: InkStroke, amount: CGFloat) -> InkStroke {
        let src = stroke.points
        guard amount > 0.001, src.count >= 3 else { return stroke }
        let strength = min(1, max(0, amount))
        let seg = 6   // subdivisions per original segment
        let n = src.count
        let w = stroke.widths?.count == n ? stroke.widths : nil
        let t = stroke.pointTimes?.count == n ? stroke.pointTimes : nil
        let f = stroke.forces?.count == n ? stroke.forces : nil
        let alt = stroke.altitudes?.count == n ? stroke.altitudes : nil
        let az = stroke.azimuths?.count == n ? stroke.azimuths : nil
        func at(_ i: Int) -> CGPoint { src[min(max(i, 0), n - 1)] }
        func wAt(_ i: Int) -> CGFloat { w?[min(max(i, 0), n - 1)] ?? 0 }
        func tAt(_ i: Int) -> Double { t?[min(max(i, 0), n - 1)] ?? 0 }
        func fAt(_ i: Int) -> CGFloat { f?[min(max(i, 0), n - 1)] ?? 1 }
        func altAt(_ i: Int) -> CGFloat { alt?[min(max(i, 0), n - 1)] ?? (.pi / 2) }
        func azAt(_ i: Int) -> CGFloat { az?[min(max(i, 0), n - 1)] ?? 0 }

        var outP: [CGPoint] = []
        var outW: [CGFloat] = []
        var outT: [Double] = []
        var outF: [CGFloat] = []
        var outAlt: [CGFloat] = []
        var outAz: [CGFloat] = []
        outP.reserveCapacity((n - 1) * seg + 1)

        for i in 0..<(n - 1) {
            let p0 = at(i - 1), p1 = at(i), p2 = at(i + 1), p3 = at(i + 2)
            for k in 0..<seg {
                let u = CGFloat(k) / CGFloat(seg)
                let curve = catmullRom(p0, p1, p2, p3, u)
                // Straight-line position between p1 and p2; blending toward the
                // curve by `strength` is what makes smoothness a smooth dial.
                let chordX = p1.x + (p2.x - p1.x) * u
                let chordY = p1.y + (p2.y - p1.y) * u
                outP.append(CGPoint(x: chordX + (curve.x - chordX) * strength,
                                    y: chordY + (curve.y - chordY) * strength))
                outW.append(wAt(i) + (wAt(i + 1) - wAt(i)) * u)
                outT.append(tAt(i) + (tAt(i + 1) - tAt(i)) * Double(u))
                outF.append(fAt(i) + (fAt(i + 1) - fAt(i)) * u)
                outAlt.append(altAt(i) + (altAt(i + 1) - altAt(i)) * u)
                outAz.append(azAt(i) + (azAt(i + 1) - azAt(i)) * u)
            }
        }
        outP.append(at(n - 1))
        outW.append(wAt(n - 1))
        outT.append(tAt(n - 1))
        outF.append(fAt(n - 1))
        outAlt.append(altAt(n - 1))
        outAz.append(azAt(n - 1))

        var result = stroke
        result.points = outP
        result.widths = (w != nil) ? outW : nil
        result.pointTimes = (t != nil) ? outT : nil
        result.forces = (f != nil) ? outF : nil
        result.altitudes = (alt != nil) ? outAlt : nil
        result.azimuths = (az != nil) ? outAz : nil
        return result
    }

    private static func catmullRom(_ p0: CGPoint, _ p1: CGPoint,
                                   _ p2: CGPoint, _ p3: CGPoint, _ t: CGFloat) -> CGPoint {
        let t2 = t * t, t3 = t2 * t
        let x = 0.5 * (2 * p1.x + (-p0.x + p2.x) * t
                       + (2 * p0.x - 5 * p1.x + 4 * p2.x - p3.x) * t2
                       + (-p0.x + 3 * p1.x - 3 * p2.x + p3.x) * t3)
        let y = 0.5 * (2 * p1.y + (-p0.y + p2.y) * t
                       + (2 * p0.y - 5 * p1.y + 4 * p2.y - p3.y) * t2
                       + (-p0.y + 3 * p1.y - 3 * p2.y + p3.y) * t3)
        return CGPoint(x: x, y: y)
    }

    /// Reveals the ink along its length using a shared timing curve, so the ink
    /// front and the pen dot advance together, point for point.
    private static func revealAnimation(
        points: [CGPoint],
        keyTimes: [NSNumber],
        duration: Double,
        beginTime: CFTimeInterval
    ) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: "strokeEnd")
        animation.duration = duration
        animation.beginTime = beginTime
        animation.fillMode = .backwards
        guard points.count > 1, points.count == keyTimes.count else {
            animation.values = [0, 1]
            animation.keyTimes = [0, 1]
            animation.timingFunction = CAMediaTimingFunction(name: .linear)
            return animation
        }
        var lengths: [CGFloat] = [0]
        for i in 1..<points.count {
            lengths.append(lengths[i - 1] + hypot(points[i].x - points[i - 1].x,
                                                   points[i].y - points[i - 1].y))
        }
        let total = max(0.001, lengths.last ?? 1)
        animation.values = lengths.map { NSNumber(value: Double($0 / total)) }
        animation.keyTimes = keyTimes
        animation.calculationMode = .linear
        return animation
    }

    /// The per-point time fractions the pen (and ink) follow along a stroke.
    /// Prefers real captured tempo; otherwise a curvature-based profile that
    /// slows into bends and eases in/out at the ends; even spacing as a last resort.
    static func travelKeyTimes(_ stroke: InkStroke) -> [NSNumber] {
        let n = stroke.points.count
        if let captured = normalizedKeyTimes(stroke.pointTimes, count: n) { return captured }
        if let profile = speedProfileKeyTimes(stroke.points) { return profile }
        return (0..<n).map { NSNumber(value: n <= 1 ? 0 : Double($0) / Double(n - 1)) }
    }

    /// Time fractions that make the pen slow through curves and speed on
    /// straights (a hand writes fast in the open, careful round the bends),
    /// with a gentle set-down / lift-off at the two ends.
    private static func speedProfileKeyTimes(_ pts: [CGPoint]) -> [NSNumber]? {
        let n = pts.count
        guard n > 2 else { return nil }
        var segTime: [CGFloat] = []
        for i in 0..<(n - 1) {
            let len = hypot(pts[i + 1].x - pts[i].x, pts[i + 1].y - pts[i].y)
            let a = pts[max(0, i - 1)], b = pts[i], c = pts[i + 1], d = pts[min(n - 1, i + 2)]
            let turn = max(turnAngle(a, b, c), turnAngle(b, c, d))   // 0 straight … π sharp
            let speed = max(0.4, 1 - CGFloat(turn / .pi) * 1.2)      // slow into curves
            var t = len / speed
            if i == 0 || i == n - 2 { t *= 1.5 }                     // ease in / out
            segTime.append(t)
        }
        var cum: [CGFloat] = [0]
        for s in segTime { cum.append(cum.last! + s) }
        let total = max(0.0001, cum.last!)
        var out = cum.map { NSNumber(value: Double($0 / total)) }
        out[0] = 0
        out[out.count - 1] = 1
        return out
    }

    /// Unsigned turn angle (radians) between the incoming and outgoing segments
    /// at `b`. 0 = perfectly straight, π = a hairpin.
    private static func turnAngle(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> CGFloat {
        let ux = b.x - a.x, uy = b.y - a.y
        let vx = c.x - b.x, vy = c.y - b.y
        let lu = hypot(ux, uy), lv = hypot(vx, vy)
        guard lu > 0.0001, lv > 0.0001 else { return 0 }
        let cross = ux * vy - uy * vx
        let dot = ux * vx + uy * vy
        return abs(atan2(cross, dot))
    }

    private static func normalizedKeyTimes(_ times: [Double]?, count: Int) -> [NSNumber]? {
        guard let times, times.count == count, count > 1,
              let last = times.last, last > 0 else { return nil }
        var output = times.map { NSNumber(value: min(1, max(0, $0 / last))) }
        output[0] = 0
        output[output.count - 1] = 1
        return output
    }

    private func movePen(to point: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        penDot.position = point
        if !reduceMotion { penNib.position = point }
        CATransaction.commit()
    }

    /// Moves the pen from the end of one stroke to the start of the next along a
    /// small upward arc, briefly fading the contact dot to read as a pen-lift
    /// (hand travelling over the paper) rather than an instant jump.
    private func glidePen(from a: CGPoint, to b: CGPoint, over duration: Double) {
        guard !reduceMotion else { movePen(to: b); return }
        let dist = hypot(b.x - a.x, b.y - a.y)
        guard duration > 0.05, dist > 1 else { movePen(to: b); return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        penDot.position = b
        penNib.position = b
        CATransaction.commit()

        let lift = min(26, max(6, dist * 0.18))
        let mid = CGPoint(x: (a.x + b.x) / 2, y: min(a.y, b.y) - lift)
        let arc = UIBezierPath()
        arc.move(to: a)
        arc.addQuadCurve(to: b, controlPoint: mid)

        let move = CAKeyframeAnimation(keyPath: "position")
        move.path = arc.cgPath
        move.duration = duration
        move.calculationMode = .cubicPaced
        move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1, 0.25, 1]
        fade.keyTimes = [0, 0.5, 1]
        fade.duration = duration

        if writingIndicator == .dot {
            penDot.add(move, forKey: "travel")
            penDot.add(fade, forKey: "lift")
        } else if writingIndicator == .penpal {
            penNib.add(move, forKey: "travel")
            fade.values = [1, 0.65, 1]
            penNib.add(fade, forKey: "lift")
        }
    }
}
