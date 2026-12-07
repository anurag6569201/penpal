//
//  HandwritingFixtures.swift
//  penpalTests
//
//  Deterministic synthetic human handwriting fixtures (Hand A: Right-Slanted
//  Semi-Cursive; Hand B: Upright Printed) and objective evaluation metric
//  helpers for M1-M9 in HandwritingEvaluationTests.
//

import Foundation
import CoreGraphics
import PencilKit
import UIKit
@testable import penpal

// MARK: - Hand Fixture Specification

struct HandFixtureSpec: Sendable {
    let name: String
    /// Unit-space slant: dx / dy (y grows UP). +0.26 = right-leaning, 0 = upright.
    let slant: CGFloat
    /// Horizontal width scale relative to StrokeFont default widths.
    let aspectRatio: CGFloat
    /// Unit-space ascender / cap height above baseline (x-height = 1.0).
    let ascenderRatio: CGFloat
    /// Unit-space descender floor below baseline (negative).
    let descenderRatio: CGFloat
    /// Unit-space "t" stem top.
    let tHeightRatio: CGFloat
    /// 0 = printed (pen lifts per letter), ~0.68 = semi-cursive (connected joins).
    let connectedness: CGFloat
    /// Downstroke-to-upstroke pressure multiplier (~1.3-1.45).
    let downstrokeBias: CGFloat
    /// Nominal width in x-height units (e.g. 0.28 -> ~5.6pt at xHeight = 20).
    let baseWidthUnit: CGFloat
    /// Nominal pen speed in x-heights / second.
    let baseSpeed: CGFloat

    static let handA = HandFixtureSpec(
        name: "Hand A (Right-Slanted Semi-Cursive)",
        slant: 0.26,
        aspectRatio: 0.86,
        ascenderRatio: 1.82,
        descenderRatio: -0.72,
        tHeightRatio: 1.56,
        connectedness: 0.68,
        downstrokeBias: 1.40,
        baseWidthUnit: 0.28,
        baseSpeed: 7.5
    )

    static let handB = HandFixtureSpec(
        name: "Hand B (Upright Printed)",
        slant: 0.0,
        aspectRatio: 1.16,
        ascenderRatio: 1.42,
        descenderRatio: -0.45,
        tHeightRatio: 1.28,
        connectedness: 0.0,
        downstrokeBias: 1.38,
        baseWidthUnit: 0.27,
        baseSpeed: 6.5
    )
}

// MARK: - Deterministic Fixtures & Metric Evaluators

@MainActor
enum HandwritingFixtures {

    static let heldOutSentences: [String] = [
        "the quick brown fox jumps over a lazy dog",
        "pack my box with five dozen liquor jugs",
        "bright vixens jump dozy fowl quack",
    ]

    static let minimalTrainingLetters: [Character] = [
        "a", "c", "e", "g", "h", "i", "l", "n", "o", "r", "s", "t"
    ]

    static let minimalTrainingWords: [String] = [
        "the", "and", "fox"
    ]

    static let heldOutFallbackChars: [Character] = [
        "b", "d", "k", "m", "p", "q", "u", "v", "w", "z"
    ]

    private struct SeededRNG {
        private var state: UInt64
        init(seed: UInt64) {
            self.state = seed == 0 ? 0x9E3779B97F4A7C15 : seed
        }
        mutating func nextUInt64() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        mutating func nextUnit() -> CGFloat {
            CGFloat(Double(nextUInt64() >> 11) / Double(1 << 53))
        }
        mutating func nextSigned() -> CGFloat {
            nextUnit() * 2 - 1
        }
    }

    // MARK: - Unit-space human glyph synthesis

    /// Builds a realistic human-kinematic unit-space PersonalGlyph for `ch`
    /// matching `hand` (used both for direct glyph comparison and for PKStroke generation).
    static func unitGlyph(
        for ch: Character,
        hand: HandFixtureSpec,
        seed: UInt64 = 1
    ) -> PersonalGlyph {
        let base = StrokeFont.glyph(for: ch)
        let role = GlyphAlign.role(for: ch)
        let isProtectedSymbol: Bool
        switch role {
        case .mathSymbol, .smallMark: isProtectedSymbol = true
        case .digit, .letter: isProtectedSymbol = false
        }

        let samplesPerSeg = 8
        var strokes: [[CGPoint]] = []
        for element in base.strokes {
            switch element {
            case .poly(let ctrl):
                if ctrl.count > 2 {
                    strokes.append(StrokeFont.catmullRom(ctrl, samplesPerSegment: samplesPerSeg))
                } else if ctrl.count == 2 {
                    let a = ctrl[0], b = ctrl[1]
                    strokes.append((0...samplesPerSeg).map { i in
                        let t = CGFloat(i) / CGFloat(samplesPerSeg)
                        return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
                    })
                } else if !ctrl.isEmpty {
                    strokes.append(ctrl)
                }
            case .arc(let cx, let cy, let rx, let ry, let a0, let a1):
                let quadrants = max(2, Int(ceil(abs(a1 - a0) / 90.0)))
                let n = max(18, quadrants * samplesPerSeg)
                strokes.append((0...n).map { i in
                    let ang = (a0 + (a1 - a0) * CGFloat(i) / CGFloat(n)) * .pi / 180
                    return CGPoint(x: cx + rx * cos(ang), y: cy + ry * sin(ang))
                })
            case .dot(let x, let y):
                // Keep i/j tittles close enough to body so InkAnalyzer.clusterLines
                // keeps them on the same line band.
                let clampedY = (ch == "i" || ch == "j") ? min(y, 1.24) : y
                strokes.append([CGPoint(x: x, y: clampedY)])
            }
        }

        let ascenders: Set<Character> = ["b", "d", "f", "h", "k", "l"]
        let descenders: Set<Character> = ["g", "j", "p", "q", "y"]
        var rng = SeededRNG(seed: seed ^ UInt64(ch.unicodeScalars.first?.value ?? 65))

        if !isProtectedSymbol {
            for si in strokes.indices {
                for pi in strokes[si].indices {
                    var p = strokes[si][pi]
                    if ch.isUppercase || ch.isNumber || ch == "?" || ch == "!" {
                        p.y *= (hand.ascenderRatio / 1.6)
                    } else if ch == "t" {
                        if p.y > 1.0 {
                            p.y = 1.0 + (p.y - 1.0) * (hand.tHeightRatio - 1.0) / 0.4
                        }
                    } else if ch.isLowercase, ascenders.contains(ch) {
                        if p.y > 1.0 {
                            p.y = 1.0 + (p.y - 1.0) * (hand.ascenderRatio - 1.0) / 0.6
                        }
                    } else if ch.isLowercase, descenders.contains(ch) {
                        if p.y < 0 {
                            p.y *= (hand.descenderRatio / -0.55)
                        }
                    }
                    p.x *= hand.aspectRatio
                    p.x += p.y * hand.slant
                    strokes[si][pi] = p
                }

                // Subtle organic hand wave when seed != 0 (also ensures near-vertical strokes
                // like "i"/"!" have realistic >= 0.05 unit width above PersonalFontStore's 0.03 floor).
                if seed != 0 && strokes[si].count >= 5 {
                    let phase = rng.nextUnit() * 2 * .pi
                    let amp: CGFloat = 0.026
                    let n = strokes[si].count
                    for pi in 1..<(n - 1) {
                        let s = CGFloat(pi) / CGFloat(n - 1)
                        let env = sin(.pi * s)
                        strokes[si][pi].x += amp * env * sin(2 * .pi * s + phase)
                    }
                }
            }
        }

        let flatX = strokes.flatMap { $0.map(\.x) }
        let minX = flatX.min() ?? 0
        let maxX = flatX.max() ?? base.width
        for si in strokes.indices {
            for pi in strokes[si].indices {
                strokes[si][pi].x -= minX
            }
        }
        let width = max(0.14, maxX - minX)

        var widths: [[CGFloat]] = []
        var pointTimes: [[Double]] = []
        var durations: [Double] = []
        var gaps: [Double] = []
        var forces: [[CGFloat]] = []
        var altitudes: [[CGFloat]] = []
        var azimuths: [[CGFloat]] = []

        for (si, pts) in strokes.enumerated() {
            gaps.append(si == 0 ? 0 : 0.05)
            let kinematics = synthesizeKinematics(for: pts, hand: hand)
            widths.append(kinematics.widths)
            pointTimes.append(kinematics.times)
            durations.append(kinematics.duration)
            forces.append(kinematics.forces)
            altitudes.append(Array(repeating: 1.15, count: pts.count))
            azimuths.append(Array(repeating: 0.42, count: pts.count))
        }

        return PersonalGlyph(
            width: width,
            strokes: strokes,
            widths: widths,
            durations: durations,
            gaps: gaps,
            refSize: 20,
            pointTimes: pointTimes,
            forces: forces,
            altitudes: altitudes,
            azimuths: azimuths,
            inputSource: GlyphProvenance.manual.rawValue,
            quality: 0.90
        )
    }

    private static func synthesizeKinematics(
        for pts: [CGPoint],
        hand: HandFixtureSpec
    ) -> (widths: [CGFloat], times: [Double], duration: Double, forces: [CGFloat]) {
        guard pts.count > 1 else {
            return ([hand.baseWidthUnit], [0], 0.04, [0.55])
        }
        let n = pts.count
        var lengths: [CGFloat] = [0]
        lengths.reserveCapacity(n)
        for j in 1..<n {
            lengths.append(lengths[j - 1] + hypot(pts[j].x - pts[j - 1].x,
                                                  pts[j].y - pts[j - 1].y))
        }
        let total = max(1e-4, lengths.last ?? 1)

        var ws: [CGFloat] = []
        var fs: [CGFloat] = []
        ws.reserveCapacity(n)
        fs.reserveCapacity(n)

        for j in 0..<n {
            let prev = pts[max(0, j - 1)]
            let next = pts[min(n - 1, j + 1)]
            let dx = next.x - prev.x
            let dy = next.y - prev.y
            let len = max(1e-4, hypot(dx, dy))
            let vy = dy / len
            // Downstrokes (dy < 0 in unit space) carry downstrokeBias heavier pressure.
            let dirMult: CGFloat = vy < 0
                ? (1.0 + (-vy) * (hand.downstrokeBias - 1.0) * 1.15)
                : (1.0 - vy * 0.22)
            let s = lengths[j] / total
            let taper: CGFloat
            if s < 0.12 {
                taper = 0.78 + 0.22 * (s / 0.12)
            } else if s > 0.88 {
                taper = 0.78 + 0.22 * ((1.0 - s) / 0.12)
            } else {
                taper = 1.0
            }
            let w = max(0.06, hand.baseWidthUnit * dirMult * taper)
            ws.append(w)
            fs.append(min(1.0, max(0.20, 0.50 * dirMult * taper)))
        }

        var times: [Double] = [0]
        times.reserveCapacity(n)
        var tAcc = 0.0
        for j in 0..<(n - 1) {
            let segLen = lengths[j + 1] - lengths[j]
            let sMid = ((lengths[j] + lengths[j + 1]) * 0.5) / total
            let ease = 0.50 + 0.50 * sin(.pi * min(1, max(0.05, sMid)))
            let a = pts[max(0, j - 1)]
            let b = pts[j]
            let c = pts[j + 1]
            let d = pts[min(n - 1, j + 2)]
            let turn = max(turnAngle(a, b, c), turnAngle(b, c, d))
            let curveSlow = max(0.28, 1.0 - 0.72 * min(1.0, turn / (.pi * 0.5)))
            let speed = Double(hand.baseSpeed * ease * curveSlow)
            let dt = max(0.002, Double(segLen) / max(1.0, speed))
            tAcc += dt
            times.append(tAcc)
        }
        return (ws, times, max(0.03, tAcc), fs)
    }

    // MARK: - PKStroke generation (view space, y grows DOWN)

    static func pkStrokes(
        for glyph: PersonalGlyph,
        originX: CGFloat,
        baselineY: CGFloat,
        xHeight: CGFloat,
        startDate: Date
    ) -> (strokes: [PKStroke], endDate: Date) {
        var out: [PKStroke] = []
        var cursorDate = startDate

        for (si, pts) in glyph.strokes.enumerated() {
            let gap = (glyph.gaps != nil && si < glyph.gaps!.count) ? glyph.gaps![si] : 0.04
            cursorDate = cursorDate.addingTimeInterval(si == 0 ? 0 : max(0.01, gap))

            let ws = (glyph.widths != nil && si < glyph.widths!.count && glyph.widths![si].count == pts.count)
                ? glyph.widths![si]
                : Array(repeating: CGFloat(0.22), count: pts.count)
            let ts = (glyph.pointTimes != nil && si < glyph.pointTimes!.count && glyph.pointTimes![si].count == pts.count)
                ? glyph.pointTimes![si]
                : (0..<pts.count).map { Double($0) * 0.01 }
            let fs = (glyph.forces != nil && si < glyph.forces!.count && glyph.forces![si].count == pts.count)
                ? glyph.forces![si]
                : Array(repeating: CGFloat(0.55), count: pts.count)
            let alts = (glyph.altitudes != nil && si < glyph.altitudes!.count && glyph.altitudes![si].count == pts.count)
                ? glyph.altitudes![si]
                : Array(repeating: CGFloat(1.15), count: pts.count)
            let azs = (glyph.azimuths != nil && si < glyph.azimuths!.count && glyph.azimuths![si].count == pts.count)
                ? glyph.azimuths![si]
                : Array(repeating: CGFloat(0.42), count: pts.count)

            var controlPoints: [PKStrokePoint] = []
            if pts.count == 1, let p = pts.first {
                let loc = CGPoint(x: originX + p.x * xHeight, y: baselineY - p.y * xHeight)
                let w = max(2.2, ws[0] * xHeight * 0.7)
                controlPoints.append(PKStrokePoint(
                    location: CGPoint(x: loc.x - 0.15, y: loc.y),
                    timeOffset: 0,
                    size: CGSize(width: w, height: w),
                    opacity: 1,
                    force: fs[0],
                    azimuth: azs[0],
                    altitude: alts[0]
                ))
                controlPoints.append(PKStrokePoint(
                    location: CGPoint(x: loc.x + 0.15, y: loc.y),
                    timeOffset: 0.01,
                    size: CGSize(width: w, height: w),
                    opacity: 1,
                    force: fs[0],
                    azimuth: azs[0],
                    altitude: alts[0]
                ))
            } else {
                var lastT = -0.01
                for i in pts.indices {
                    let loc = CGPoint(x: originX + pts[i].x * xHeight,
                                      y: baselineY - pts[i].y * xHeight)
                    let t = max(lastT + 0.002, ts[i])
                    lastT = t
                    let w = max(2.2, ws[i] * xHeight)
                    controlPoints.append(PKStrokePoint(
                        location: loc,
                        timeOffset: t,
                        size: CGSize(width: w, height: w),
                        opacity: 1,
                        force: fs[i],
                        azimuth: azs[i],
                        altitude: alts[i]
                    ))
                }
            }

            let path = PKStrokePath(controlPoints: controlPoints, creationDate: cursorDate)
            out.append(PKStroke(ink: PKInk(.pen, color: .black), path: path))
            let dur = (controlPoints.last?.timeOffset ?? 0.05)
            cursorDate = cursorDate.addingTimeInterval(max(0.02, dur))
        }
        return (out, cursorDate)
    }

    /// Generates realistic PKStrokes for a single line of text in `hand`.
    /// For semi-cursive `Hand A`, bridges consecutive lowercase body strokes across
    /// most internal boundaries with smooth ligatures so `FragmentBank` harvests
    /// genuine connectors.
    static func pkStrokesForLine(
        _ lineText: String,
        hand: HandFixtureSpec,
        originX: CGFloat,
        baselineY: CGFloat,
        xHeight: CGFloat,
        lineIndex: Int = 0,
        startDate: Date = Date(timeIntervalSince1970: 1_700_000_000),
        seedBase: UInt64 = 100
    ) -> (strokes: [PKStroke], wordBoxes: [InkRecognizer.RecognizedWordBox], endDate: Date) {
        let tokens = lineText.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        var penX = originX
        var cursorDate = startDate
        var allStrokes: [PKStroke] = []
        var boxes: [InkRecognizer.RecognizedWordBox] = []

        let proseIntraGap = 0.08 * xHeight
        let symbolIntraGap = 0.34 * xHeight
        // Account for pen-width renderBounds padding (~0.25*xHeight) so the true
        // ink-edge word gap stays ~0.65*xHeight (well above 0.42*xHeight).
        let wordGap = 0.92 * xHeight

        for (wIdx, token) in tokens.enumerated() {
            var wordStrokes: [PKStroke] = []
            let chars = Array(token)
            let isSymbolToken = token.contains { $0.isNumber || "+-=*/^%!×÷√()?".contains($0) }

            if hand.connectedness > 0.35 && chars.count >= 2 && chars.allSatisfy(\.isLetter) {
                // Build a semi-cursive unit glyph for the word, bridging ~75% of
                // internal lowercase letter boundaries into continuous strokes.
                var unitStrokes: [[CGPoint]] = []
                var unitWidths: [[CGFloat]] = []
                var unitTimes: [[Double]] = []
                var unitForces: [[CGFloat]] = []
                var unitX: CGFloat = 0
                let letterGapUnit: CGFloat = 0.14

                var activeChainPts: [CGPoint]? = nil
                var activeChainW: [CGFloat]? = nil
                var activeChainF: [CGFloat]? = nil
                var activeChainLen = 0

                func flushChain() {
                    if let pts = activeChainPts, pts.count >= 2 {
                        let kin = synthesizeKinematics(for: pts, hand: hand)
                        unitStrokes.append(pts)
                        unitWidths.append(activeChainW ?? kin.widths)
                        unitTimes.append(kin.times)
                        unitForces.append(activeChainF ?? kin.forces)
                    }
                    activeChainPts = nil
                    activeChainW = nil
                    activeChainF = nil
                    activeChainLen = 0
                }

                for (cIdx, ch) in chars.enumerated() {
                    let g = unitGlyph(for: ch, hand: hand, seed: seedBase &+ UInt64(wIdx * 31 + cIdx))
                    let shifted = g.strokes.map { pts in
                        pts.map { CGPoint(x: $0.x + unitX, y: $0.y) }
                    }
                    let bodyIdx = shifted.firstIndex { $0.count > 1 }
                    let canJoinFromPrev = activeChainPts != nil
                        && activeChainLen < 3
                        && cIdx > 0
                        && chars[cIdx - 1].isLowercase && ch.isLowercase
                        && !["x", "z"].contains(ch)

                    if let bIdx = bodyIdx {
                        let bodyPts = shifted[bIdx]
                        let bodyW = (g.widths != nil && bIdx < g.widths!.count) ? g.widths![bIdx] : Array(repeating: hand.baseWidthUnit, count: bodyPts.count)
                        let bodyF = (g.forces != nil && bIdx < g.forces!.count) ? g.forces![bIdx] : Array(repeating: CGFloat(0.55), count: bodyPts.count)

                        if canJoinFromPrev, let prevPts = activeChainPts,
                           let p0 = prevPts.last, let p1 = bodyPts.first {
                            // Smooth 6-point ligature bridge inside writing band [0.05, 0.85]
                            let steps = 6
                            var bridgePts: [CGPoint] = []
                            var bridgeW: [CGFloat] = []
                            var bridgeF: [CGFloat] = []
                            let midY = max(0.05, min(0.75, (p0.y + p1.y) * 0.5 - 0.06))
                            for s in 1..<steps {
                                let t = CGFloat(s) / CGFloat(steps)
                                let u = 1 - t
                                let bx = u * u * p0.x + 2 * u * t * ((p0.x + p1.x) * 0.5) + t * t * p1.x
                                let by = u * u * p0.y + 2 * u * t * midY + t * t * p1.y
                                bridgePts.append(CGPoint(x: bx, y: by))
                                bridgeW.append(hand.baseWidthUnit * 0.85)
                                bridgeF.append(0.45)
                            }
                            activeChainPts = prevPts + bridgePts + bodyPts
                            activeChainW = (activeChainW ?? []) + bridgeW + bodyW
                            activeChainF = (activeChainF ?? []) + bridgeF + bodyF
                            activeChainLen += 1
                        } else {
                            flushChain()
                            activeChainPts = bodyPts
                            activeChainW = bodyW
                            activeChainF = bodyF
                            activeChainLen = 1
                        }

                        // Secondary strokes (e.g. t crossbar, i/j dot, multi-stroke letters)
                        for si in shifted.indices where si != bIdx {
                            flushChain()
                            let sPts = shifted[si]
                            let kin = synthesizeKinematics(for: sPts, hand: hand)
                            unitStrokes.append(sPts)
                            unitWidths.append(kin.widths)
                            unitTimes.append(kin.times)
                            unitForces.append(kin.forces)
                        }
                    }
                    unitX += g.width + letterGapUnit
                }
                flushChain()

                let wordGlyph = PersonalGlyph(
                    width: max(0.2, unitX - letterGapUnit),
                    strokes: unitStrokes,
                    widths: unitWidths,
                    durations: unitTimes.map { max(0.03, $0.last ?? 0.05) },
                    gaps: unitStrokes.indices.map { $0 == 0 ? 0 : 0.04 },
                    refSize: xHeight,
                    pointTimes: unitTimes,
                    forces: unitForces,
                    altitudes: unitStrokes.map { Array(repeating: 1.15, count: $0.count) },
                    azimuths: unitStrokes.map { Array(repeating: 0.42, count: $0.count) }
                )
                let built = pkStrokes(for: wordGlyph, originX: penX, baselineY: baselineY,
                                      xHeight: xHeight, startDate: cursorDate)
                wordStrokes = built.strokes
                cursorDate = built.endDate
                penX += wordGlyph.width * xHeight
            } else {
                // Printed / symbol token: each character is drawn separately with pen lifts.
                for (cIdx, ch) in chars.enumerated() {
                    let g = unitGlyph(for: ch, hand: hand, seed: seedBase &+ UInt64(wIdx * 31 + cIdx))
                    let built = pkStrokes(for: g, originX: penX, baselineY: baselineY,
                                          xHeight: xHeight, startDate: cursorDate)
                    wordStrokes.append(contentsOf: built.strokes)
                    cursorDate = built.endDate
                    let charRect = built.strokes.reduce(CGRect.null) { $0.union($1.renderBounds) }
                    if isSymbolToken {
                        penX = max(penX + g.width * xHeight, charRect.isNull ? penX : charRect.maxX)
                    } else {
                        penX += g.width * xHeight
                    }
                    if cIdx + 1 < chars.count {
                        penX += isSymbolToken ? symbolIntraGap : proseIntraGap
                    }
                }
            }

            if !wordStrokes.isEmpty {
                let rect = wordStrokes.reduce(CGRect.null) { $0.union($1.renderBounds) }
                boxes.append(InkRecognizer.RecognizedWordBox(
                    text: token,
                    confidence: 0.94,
                    canvasRect: rect,
                    lineIndex: lineIndex
                ))
                allStrokes.append(contentsOf: wordStrokes)
                // Advance past the ink's actual right edge so word gaps in
                // renderBounds stay well above QuickCaptureTrainer's 0.42*xHeight threshold.
                penX = max(penX, rect.maxX)
            }
            if wIdx + 1 < tokens.count {
                penX += wordGap
                cursorDate = cursorDate.addingTimeInterval(0.18)
            }
        }
        return (allStrokes, boxes, cursorDate)
    }

    // MARK: - Complete scenario builders

    static func quickCaptureRecordings(
        for hand: HandFixtureSpec,
        xHeight: CGFloat = 20
    ) -> [(prompt: QuickCapturePrompt, strokes: [PKStroke], lineBaselines: [CGFloat], recognizedWords: [InkRecognizer.RecognizedWordBox])] {
        let lineBaselines: [CGFloat] = [80, 148]
        var date = Date(timeIntervalSince1970: 1_700_000_000)
        return QuickCapturePrompt.all.enumerated().map { pIdx, prompt in
            var pStrokes: [PKStroke] = []
            var pBoxes: [InkRecognizer.RecognizedWordBox] = []
            for (lIdx, line) in prompt.lines.enumerated() {
                let built = pkStrokesForLine(
                    line,
                    hand: hand,
                    originX: 36,
                    baselineY: lineBaselines[lIdx],
                    xHeight: xHeight,
                    lineIndex: lIdx,
                    startDate: date,
                    seedBase: UInt64((pIdx + 1) * 1000 + lIdx * 100)
                )
                pStrokes.append(contentsOf: built.strokes)
                pBoxes.append(contentsOf: built.wordBoxes)
                date = built.endDate.addingTimeInterval(0.35)
            }
            return (prompt, pStrokes, lineBaselines, pBoxes)
        }
    }

    static func populateMinimalTrainingSet(
        hand: HandFixtureSpec,
        in store: PersonalFontStore,
        xHeight: CGFloat = 20
    ) {
        var date = Date(timeIntervalSince1970: 1_700_001_000)
        for (i, ch) in minimalTrainingLetters.enumerated() {
            let g = unitGlyph(for: ch, hand: hand, seed: UInt64(i + 10))
            let built = pkStrokes(for: g, originX: 40, baselineY: 60, xHeight: xHeight, startDate: date)
            date = built.endDate.addingTimeInterval(0.2)
            store.addGlyph(from: built.strokes, for: ch, baselineY: 60, xHeight: xHeight, provenance: .manual)
        }
        for (i, word) in minimalTrainingWords.enumerated() {
            let built = pkStrokesForLine(word, hand: hand, originX: 40, baselineY: 60,
                                         xHeight: xHeight, startDate: date, seedBase: UInt64(500 + i))
            date = built.endDate.addingTimeInterval(0.25)
            store.addWord(from: built.strokes, for: word, baselineY: 60, xHeight: xHeight, provenance: .manual)
        }
    }

    static func mixedCanvasNote(
        hand: HandFixtureSpec,
        xHeight: CGFloat = 20
    ) -> (
        allStrokes: [PKStroke],
        wordBoxes: [InkRecognizer.RecognizedWordBox],
        bakedFingerprints: Set<StrokeFingerprint>,
        bakedWords: [String],
        expectedUserWords: [String],
        nonHandwritingCount: Int
    ) {
        let userLines = [
            "sunny morning coffee quiet",
            "mountain trail silver river",
            "valley autumn golden leaves",
            "gentle evening breeze harbor",
        ]
        var date = Date(timeIntervalSince1970: 1_700_002_000)
        var userStrokes: [PKStroke] = []
        var allBoxes: [InkRecognizer.RecognizedWordBox] = []
        var expectedUserWords: [String] = []

        for (lIdx, line) in userLines.enumerated() {
            let y = CGFloat(80 + lIdx * 68)
            let built = pkStrokesForLine(
                line, hand: hand, originX: 40, baselineY: y,
                xHeight: xHeight, lineIndex: lIdx, startDate: date,
                seedBase: UInt64(2000 + lIdx * 100)
            )
            userStrokes.append(contentsOf: built.strokes)
            allBoxes.append(contentsOf: built.wordBoxes)
            expectedUserWords.append(contentsOf: line.split(separator: " ").map(String.init))
            date = built.endDate.addingTimeInterval(0.3)
        }

        // Simulated Penpal-baked strokes on line 5 (must NEVER contaminate bank)
        let bakedWords = ["penpalbakedalpha", "penpalbakedbeta", "penpalbakedgamma"]
        let bakedLine = pkStrokesForLine(
            bakedWords.joined(separator: " "),
            hand: hand, originX: 40, baselineY: 360,
            xHeight: xHeight, lineIndex: 4, startDate: date, seedBase: 9000
        )
        let bakedFingerprints = Set(bakedLine.strokes.map { StrokeFingerprint(stroke: $0) })
        allBoxes.append(contentsOf: bakedLine.wordBoxes)
        date = bakedLine.endDate.addingTimeInterval(0.3)

        // Non-handwriting geometry strokes (rule lines, closed box, scribble, tall doodle, speck)
        let hRule = makeRawPKStroke(
            points: (0...12).map { CGPoint(x: 40 + CGFloat($0) * 16, y: 420) },
            date: date.addingTimeInterval(0.2)
        )
        let vRule = makeRawPKStroke(
            points: (0...12).map { CGPoint(x: 30, y: 80 + CGFloat($0) * 12) },
            date: date.addingTimeInterval(0.4)
        )
        let boxPts: [CGPoint] = [
            CGPoint(x: 50, y: 440), CGPoint(x: 110, y: 440), CGPoint(x: 170, y: 440),
            CGPoint(x: 170, y: 465), CGPoint(x: 170, y: 490),
            CGPoint(x: 110, y: 490), CGPoint(x: 50, y: 490),
            CGPoint(x: 50, y: 465), CGPoint(x: 50, y: 442),
        ]
        let boxStroke = makeRawPKStroke(points: boxPts, date: date.addingTimeInterval(0.6))
        let scribblePts: [CGPoint] = (0...24).map { i in
            let x = 220 + CGFloat(i) * 4.5
            let y: CGFloat = 465 + ((i % 2 == 0) ? -18 : 18)
            return CGPoint(x: x, y: y)
        }
        let scribble = makeRawPKStroke(points: scribblePts, date: date.addingTimeInterval(0.8))
        let tallDoodle = makeRawPKStroke(
            points: (0...10).map { CGPoint(x: 380 + CGFloat($0) * 4, y: 420 + CGFloat($0) * 13) },
            date: date.addingTimeInterval(1.0)
        )
        let isolatedSpeck = makeRawPKStroke(
            points: [CGPoint(x: 520, y: 520), CGPoint(x: 520.6, y: 520.6)],
            date: date.addingTimeInterval(1.2),
            width: 0.8
        )
        let nonHandwriting = [hRule, vRule, boxStroke, scribble, tallDoodle, isolatedSpeck]

        return (
            allStrokes: userStrokes + bakedLine.strokes + nonHandwriting,
            wordBoxes: allBoxes,
            bakedFingerprints: bakedFingerprints,
            bakedWords: bakedWords,
            expectedUserWords: expectedUserWords,
            nonHandwritingCount: nonHandwriting.count
        )
    }

    static func makeRawPKStroke(points: [CGPoint], date: Date, width: CGFloat = 3.5) -> PKStroke {
        let controls = points.enumerated().map { idx, pt in
            PKStrokePoint(
                location: pt,
                timeOffset: Double(idx) * 0.015,
                size: CGSize(width: width, height: width),
                opacity: 1,
                force: 0.6,
                azimuth: 0,
                altitude: .pi / 2
            )
        }
        return PKStroke(ink: PKInk(.pen, color: .black),
                        path: PKStrokePath(controlPoints: controls, creationDate: date))
    }

    // MARK: - Objective Evaluation Rubric Calculators (M1-M7)

    static func referenceInkStrokes(
        for text: String,
        hand: HandFixtureSpec,
        xHeight: CGFloat = 20
    ) -> [InkStroke] {
        let built = pkStrokesForLine(
            text,
            hand: hand,
            originX: 24,
            baselineY: 80,
            xHeight: xHeight
        )
        return built.strokes.map { pk in
            let pts = pk.path.map(\.location)
            return InkStroke(points: pts, isDot: pts.count <= 2)
        }
    }

    static func slantAlignmentError(
        strokes: [InkStroke],
        referenceStrokes: [InkStroke],
        xHeight: CGFloat,
        letterCount: Int
    ) -> CGFloat {
        let gen = HandFeatures.extract(from: strokes, xHeight: xHeight, letterCount: letterCount)
        let ref = HandFeatures.extract(from: referenceStrokes, xHeight: xHeight, letterCount: letterCount)
        return abs(gen.slantMean - ref.slantMean)
    }

    static func slantAlignmentError(
        strokes: [InkStroke],
        xHeight: CGFloat,
        letterCount: Int,
        referenceSlant: CGFloat
    ) -> CGFloat {
        let features = HandFeatures.extract(from: strokes, xHeight: xHeight, letterCount: letterCount)
        return abs(features.slantMean - referenceSlant)
    }

    static func pressureCV(of strokes: [InkStroke]) -> CGFloat {
        let widths = strokes.flatMap { $0.widths ?? [] }.filter { $0.isFinite && $0 > 0 }
        guard widths.count >= 2 else { return 0 }
        let mean = widths.reduce(0, +) / CGFloat(widths.count)
        guard mean > 1e-6 else { return 0 }
        let variance = widths.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / CGFloat(widths.count - 1)
        return sqrt(max(0, variance)) / mean
    }

    static func medianWidth(of strokes: [InkStroke]) -> CGFloat? {
        let widths = strokes.flatMap { $0.widths ?? [] }.filter { $0.isFinite && $0 > 0 }.sorted()
        guard !widths.isEmpty else { return nil }
        return widths[widths.count / 2]
    }

    static func speedCurvatureCorrelation(of strokes: [InkStroke]) -> CGFloat? {
        var turns: [CGFloat] = []
        var speeds: [CGFloat] = []

        for s in strokes where !s.isDot && s.points.count >= 4 {
            guard let times = s.pointTimes, times.count == s.points.count else { continue }
            let pts = s.points
            for j in 1..<(pts.count - 2) {
                let ds = hypot(pts[j + 1].x - pts[j].x, pts[j + 1].y - pts[j].y)
                let dt = CGFloat(times[j + 1] - times[j])
                guard ds > 1e-3, dt > 1e-5 else { continue }
                let turn = max(turnAngle(pts[j - 1], pts[j], pts[j + 1]),
                               turnAngle(pts[j], pts[j + 1], pts[j + 2]))
                turns.append(turn)
                speeds.append(ds / dt)
            }
        }
        guard turns.count >= 10 else { return nil }
        let n = CGFloat(turns.count)
        let meanT = turns.reduce(0, +) / n
        let meanS = speeds.reduce(0, +) / n
        var cov: CGFloat = 0
        var varT: CGFloat = 0
        var varS: CGFloat = 0
        for i in turns.indices {
            let dt = turns[i] - meanT
            let ds = speeds[i] - meanS
            cov += dt * ds
            varT += dt * dt
            varS += ds * ds
        }
        let denom = sqrt(varT * varS)
        guard denom > 1e-6 else { return nil }
        return cov / denom
    }

    /// Mean normalized error across (slant, inkWidthUnit, ascenderRatio) between
    /// rendered untrained fallback characters and the reference hand's actual glyph.
    static func fallbackStyleCoherenceError(
        chars: [Character],
        hand: HandFixtureSpec,
        flowMode: HandwritingFlowMode,
        useUserHand: Bool,
        xHeight: CGFloat = 20
    ) -> CGFloat {
        let ascenders: Set<Character> = ["b", "d", "f", "h", "k", "l"]
        let settings = HandwritingSettings.shared
        var errors: [CGFloat] = []

        for ch in chars {
            let seq = StrokeFont.layoutSequence(
                text: String(ch),
                origin: CGPoint(x: 20, y: 80),
                xHeight: xHeight,
                maxX: 400,
                lineGap: 44,
                maxY: 300,
                messiness: 0,
                useUserHand: useUserHand,
                settings: settings,
                allowSynthesis: flowMode == .natural,
                flowMode: flowMode
            )
            let strokes = seq.strokes.filter { !$0.isDot && $0.points.count >= 2 }
            guard !strokes.isEmpty else { continue }

            let refGlyph = unitGlyph(for: ch, hand: hand, seed: 0)
            let refNonDotUnitStrokes = refGlyph.strokes.filter { $0.count >= 2 }
            guard !refNonDotUnitStrokes.isEmpty else { continue }
            let refViewStrokes = refNonDotUnitStrokes.map { pts in
                InkStroke(
                    points: pts.map { CGPoint(x: 20 + $0.x * xHeight, y: 80 - $0.y * xHeight) },
                    isDot: false
                )
            }
            let refSlant = HandFeatures.extract(from: refViewStrokes, xHeight: xHeight, letterCount: 1).slantMean
            let refUnitPts = refNonDotUnitStrokes.flatMap { $0 }
            guard let refMinX = refUnitPts.map(\.x).min(),
                  let refMaxX = refUnitPts.map(\.x).max(),
                  let refMaxY = refUnitPts.map(\.y).max() else { continue }
            let refWidthUnit = max(0.05, refMaxX - refMinX)

            let genSlant = HandFeatures.extract(from: strokes, xHeight: xHeight, letterCount: 1).slantMean
            let xs = strokes.flatMap { $0.points.map(\.x) }
            let ys = strokes.flatMap { $0.points.map(\.y) }
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min() else { continue }

            let genWidthUnit = (maxX - minX) / xHeight

            let slantErr = abs(genSlant - refSlant) / 0.25
            let aspectErr = abs(genWidthUnit / refWidthUnit - 1.0) / 0.35

            if ascenders.contains(ch) {
                let genAsc = (80 - minY) / xHeight
                let ascErr = abs(genAsc - refMaxY) / 0.40
                errors.append((slantErr + aspectErr + ascErr) / 3.0)
            } else {
                errors.append((slantErr + aspectErr) / 2.0)
            }
        }
        guard !errors.isEmpty else { return .greatestFiniteMagnitude }
        return errors.reduce(0, +) / CGFloat(errors.count)
    }

    static func wordBodyHeightCV(
        text: String,
        xHeight: CGFloat = 20,
        flowMode: HandwritingFlowMode,
        useUserHand: Bool = true
    ) -> CGFloat? {
        let settings = HandwritingSettings.shared
        let seq = StrokeFont.layoutSequence(
            text: text,
            origin: CGPoint(x: 24, y: 80),
            xHeight: xHeight,
            maxX: 640,
            lineGap: 68,
            maxY: 600,
            messiness: 0,
            useUserHand: useUserHand,
            settings: settings,
            allowSynthesis: flowMode == .natural,
            flowMode: flowMode
        )

        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        var byWord: [Int: [InkStroke]] = [:]
        for s in seq.strokes {
            byWord[s.wordIndex, default: []].append(s)
        }

        var heights: [CGFloat] = []
        for (idx, word) in words.enumerated() {
            guard let wStrokes = byWord[idx], !wStrokes.isEmpty else { continue }
            let pts = wStrokes.flatMap(\.points)
            guard let minX = pts.map(\.x).min(),
                  let maxX = pts.map(\.x).max(),
                  let maxY = pts.map(\.y).max() else { continue }

            let clean = word.lowercased().filter(\.isLetter)
            guard !clean.isEmpty else { continue }

            // Estimate the word's baseline in view coords: for words without
            // descenders, maxY ≈ baseline; for descender words, estimate via line snap.
            let lineIndex = Int(max(0, ((maxY - 80) / 68).rounded()))
            let estBaselineY = 80 + CGFloat(lineIndex) * 68

            let unitStrokes: [[CGPoint]] = wStrokes.map { s in
                s.points.map { p in
                    CGPoint(x: (p.x - minX) / xHeight, y: (estBaselineY - p.y) / xHeight)
                }
            }
            let glyph = PersonalGlyph(width: max(0.15, (maxX - minX) / xHeight), strokes: unitStrokes)
            if let bodyH = ScaleConsensus.bodyHeight(word: clean, glyph: glyph), bodyH > 0.2 {
                heights.append(bodyH)
            }
        }
        return ScaleConsensus.coefficientOfVariation(heights)
    }

    static func repeatedCharMeanPairwiseShapeDistance(
        words: [String],
        targetChars: [Character],
        xHeight: CGFloat = 20,
        messiness: CGFloat,
        flowMode: HandwritingFlowMode
    ) -> CGFloat {
        let settings = HandwritingSettings.shared
        var normalizedByChar: [Character: [[[CGPoint]]]] = [:]

        for word in words {
            let seq = StrokeFont.layoutSequence(
                text: word,
                origin: CGPoint(x: 24, y: 80),
                xHeight: xHeight,
                maxX: 600,
                lineGap: 68,
                maxY: 300,
                messiness: messiness,
                useUserHand: true,
                settings: settings,
                allowSynthesis: flowMode == .natural,
                flowMode: flowMode
            )

            let chars = Array(word)
            for (li, ch) in chars.enumerated() where targetChars.contains(ch) {
                let letterStrokes = seq.strokes.filter { $0.wordIndex == 0 && $0.letterIndex == li && !$0.isDot }
                let allPts = letterStrokes.flatMap(\.points)
                guard let minX = allPts.map(\.x).min(), !allPts.isEmpty else { continue }
                let baselineY: CGFloat = 80
                let localUnit = letterStrokes.map { s in
                    s.points.map { p in
                        CGPoint(x: (p.x - minX) / xHeight, y: (baselineY - p.y) / xHeight)
                    }
                }
                normalizedByChar[ch, default: []].append(localUnit)
            }
        }

        var distances: [CGFloat] = []
        for ch in targetChars {
            guard let occs = normalizedByChar[ch], occs.count >= 2 else { continue }
            for i in 0..<occs.count {
                for j in (i + 1)..<occs.count {
                    distances.append(glyphShapeDistance(occs[i], occs[j]))
                }
            }
        }
        guard !distances.isEmpty else { return 0 }
        return distances.reduce(0, +) / CGFloat(distances.count)
    }

    private static func glyphShapeDistance(_ a: [[CGPoint]], _ b: [[CGPoint]]) -> CGFloat {
        let ap = resamplePath(a.flatMap { $0 }, to: 24)
        let bp = resamplePath(b.flatMap { $0 }, to: 24)
        guard ap.count == 24, bp.count == 24 else { return 0 }
        var total: CGFloat = 0
        for i in 0..<24 {
            total += hypot(ap[i].x - bp[i].x, ap[i].y - bp[i].y)
        }
        return total / 24.0
    }

    static func nonJoinedBandOverlapRate(
        text: String,
        xHeight: CGFloat = 20,
        flowMode: HandwritingFlowMode,
        useUserHand: Bool = true,
        penetrationLimitRatio: CGFloat = 0.08
    ) -> (overlapRate: CGFloat, checkedPairs: Int) {
        let settings = HandwritingSettings.shared
        let seq = StrokeFont.layoutSequence(
            text: text,
            origin: CGPoint(x: 24, y: 80),
            xHeight: xHeight,
            maxX: 600,
            lineGap: 68,
            maxY: 600,
            messiness: 0,
            useUserHand: useUserHand,
            settings: settings,
            allowSynthesis: flowMode == .natural,
            flowMode: flowMode
        )

        var byWordAndLetter: [Int: [Int: [InkStroke]]] = [:]
        for s in seq.strokes {
            guard let li = s.letterIndex else { continue }
            byWordAndLetter[s.wordIndex, default: [:]][li, default: []].append(s)
        }

        var checked = 0
        var overlaps = 0
        let limit = penetrationLimitRatio * xHeight
        let bins = 12

        for (_, letters) in byWordAndLetter {
            let sortedIndices = letters.keys.sorted()
            for idx in 1..<sortedIndices.count {
                let prevIdx = sortedIndices[idx - 1]
                let currIdx = sortedIndices[idx]
                guard currIdx == prevIdx + 1,
                      let prevStrokes = letters[prevIdx],
                      let currStrokes = letters[currIdx] else { continue }

                // Skip intentionally joined pairs (connector bridge present or pauseBefore == 0).
                let isJoined = currStrokes.contains { s in
                    s.pauseBefore == 0 || (s.source == .letters && abs(s.confidence - 0.85) < 0.01)
                }
                if isJoined { continue }

                let prevPts = prevStrokes.filter { !$0.isDot }.flatMap(\.points)
                let currPts = currStrokes.filter { !$0.isDot }.flatMap(\.points)
                guard !prevPts.isEmpty, !currPts.isEmpty else { continue }

                let allY = (prevPts + currPts).map(\.y)
                guard let yLo = allY.min(), let yHi = allY.max(), yHi - yLo > 1 else { continue }
                checked += 1

                var rightA = [CGFloat?](repeating: nil, count: bins)
                var leftB = [CGFloat?](repeating: nil, count: bins)
                func bin(_ y: CGFloat) -> Int {
                    let t = min(0.9999, max(0, (y - yLo) / (yHi - yLo)))
                    return Int(t * CGFloat(bins))
                }
                for p in prevPts {
                    let b = bin(p.y)
                    rightA[b] = max(rightA[b] ?? -.greatestFiniteMagnitude, p.x)
                }
                for p in currPts {
                    let b = bin(p.y)
                    leftB[b] = min(leftB[b] ?? .greatestFiniteMagnitude, p.x)
                }

                var maxPenetration: CGFloat = -.greatestFiniteMagnitude
                for b in 0..<bins {
                    if let r = rightA[b], let l = leftB[b] {
                        maxPenetration = max(maxPenetration, r - l)
                    }
                }
                if maxPenetration > limit {
                    overlaps += 1
                }
            }
        }
        guard checked > 0 else { return (0, 0) }
        return (CGFloat(overlaps) / CGFloat(checked), checked)
    }

    // MARK: - Math helpers

    private static func resamplePath(_ pts: [CGPoint], to count: Int) -> [CGPoint] {
        guard count > 0 else { return [] }
        guard count > 1, pts.count > 1 else {
            return Array(repeating: pts.first ?? .zero, count: count)
        }
        var lengths: [CGFloat] = [0]
        lengths.reserveCapacity(pts.count)
        for i in 1..<pts.count {
            lengths.append(lengths[i - 1] + hypot(pts[i].x - pts[i - 1].x,
                                                  pts[i].y - pts[i - 1].y))
        }
        let total = lengths.last ?? 0
        guard total > 1e-5 else {
            return Array(repeating: pts[0], count: count)
        }
        var out: [CGPoint] = []
        out.reserveCapacity(count)
        var seg = 0
        for i in 0..<count {
            let target = total * CGFloat(i) / CGFloat(count - 1)
            while seg + 1 < lengths.count - 1 && lengths[seg + 1] < target {
                seg += 1
            }
            let segLen = lengths[seg + 1] - lengths[seg]
            let u = segLen > 1e-6 ? min(1, max(0, (target - lengths[seg]) / segLen)) : 0
            out.append(CGPoint(x: pts[seg].x + (pts[seg + 1].x - pts[seg].x) * u,
                               y: pts[seg].y + (pts[seg + 1].y - pts[seg].y) * u))
        }
        return out
    }

    private static func turnAngle(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> CGFloat {
        let ux = b.x - a.x, uy = b.y - a.y
        let vx = c.x - b.x, vy = c.y - b.y
        let lu = hypot(ux, uy), lv = hypot(vx, vy)
        guard lu > 1e-4, lv > 1e-4 else { return 0 }
        let cross = ux * vy - uy * vx
        let dot = ux * vx + uy * vy
        return abs(atan2(cross, dot))
    }
}
