//
//  HandwritingStyleTransfer.swift
//  penpal
//
//  Parametric handwriting style transfer & allograph component synthesis.
//  Extracts a hand's geometric, pressure, and kinematic signature from real
//  captured samples (never counting synthesized glyphs), and renders unseen
//  characters as dense, smooth, style-matched curves with ballistic pressure
//  and sigma-lognormal velocity profiles.
//

import Foundation
import CoreGraphics

nonisolated struct HandStyleDescriptor: Codable, Equatable, Sendable {
    var slant: CGFloat
    var aspectRatio: CGFloat
    var ascender: CGFloat
    var descender: CGFloat
    var tHeight: CGFloat
    var pressureMean: CGFloat
    var pressureCV: CGFloat
    var downstrokeBias: CGFloat
    var curvature: CGFloat
    var speedMean: CGFloat
    var accelerationCV: CGFloat
    var connectedness: CGFloat
    var sampleCount: Int

    static let `default` = HandStyleDescriptor(
        slant: 0,
        aspectRatio: 1.0,
        ascender: 1.65,
        descender: -0.60,
        tHeight: 1.46,
        pressureMean: 0.12,
        pressureCV: 0.18,
        downstrokeBias: 1.24,
        curvature: 0.40,
        speedMean: 8.0,
        accelerationCV: 0.22,
        connectedness: 0.30,
        sampleCount: 0
    )

    @MainActor
    static func extract(from glyphs: [String: [PersonalGlyph]],
                        words: [String: [PersonalGlyph]],
                        profile: HandwritingProfile,
                        metrics: HandMetrics) -> HandStyleDescriptor {
        let styleTransferTag = GlyphProvenance.styleTransfer.rawValue
        var realChars: [(Character, PersonalGlyph)] = []
        for (key, list) in glyphs {
            guard let ch = key.first else { continue }
            for g in list where g.inputSource != styleTransferTag && PersonalFontStore.isValid(g) {
                realChars.append((ch, g))
            }
        }
        var realWords: [(String, PersonalGlyph)] = []
        for (key, list) in words {
            for g in list where g.inputSource != styleTransferTag && PersonalFontStore.isValid(g) {
                realWords.append((key, g))
            }
        }

        let sampleCount = realChars.count + realWords.count
        var out = HandStyleDescriptor.default
        out.ascender = metrics.ascender
        out.descender = metrics.descender
        out.tHeight = metrics.tHeight
        out.connectedness = min(1, max(0, profile.connectedness))
        out.sampleCount = sampleCount

        guard sampleCount > 0 else {
            if profile.samples > 0 {
                out.slant = min(0.45, max(-0.45, profile.slant))
                out.accelerationCV = min(0.65, max(0.12, profile.accelerationCV))
            }
            return out
        }

        // 1. Vertical-weighted signed slant across all real strokes.
        var slantSum: CGFloat = 0
        var slantWeight: CGFloat = 0
        var allWidths: [CGFloat] = []
        var downWidths: [CGFloat] = []
        var upWidths: [CGFloat] = []
        var curvatures: [CGFloat] = []
        var speeds: [CGFloat] = []
        var accelCVs: [CGFloat] = []
        var charAspects: [CGFloat] = []
        var wordAspects: [CGFloat] = []
        var ascObs: [CGFloat] = []
        var descObs: [CGFloat] = []
        var tObs: [CGFloat] = []

        func inspect(_ g: PersonalGlyph, letterCount: Int) {
            for (si, pts) in g.strokes.enumerated() where pts.count >= 2 {
                let ws = (g.widths != nil && si < g.widths!.count && g.widths![si].count == pts.count)
                    ? g.widths![si] : nil
                for j in 1..<pts.count {
                    let dx = pts[j].x - pts[j - 1].x
                    let dy = pts[j].y - pts[j - 1].y
                    let w = abs(dy)
                    slantSum += (dy >= 0 ? dx : -dx)
                    slantWeight += w
                    if let ws {
                        let wMid = (ws[j - 1] + ws[j]) * 0.5
                        if wMid.isFinite && wMid > 0.01 {
                            if dy < -0.02 { downWidths.append(wMid) }
                            else if dy > 0.02 { upWidths.append(wMid) }
                        }
                    }
                }
                if let ws {
                    allWidths.append(contentsOf: ws.filter { $0.isFinite && $0 > 0.01 })
                }
            }
            let f = HandFeatures.extract(from: g, letterCount: letterCount)
            if f.curvature.isFinite { curvatures.append(f.curvature) }
            if f.speedMean.isFinite && f.speedMean > 0.2 { speeds.append(f.speedMean) }
            if f.accelerationCV.isFinite && f.accelerationCV > 0.01 { accelCVs.append(f.accelerationCV) }
        }

        let ascSet: Set<Character> = ["b", "d", "f", "h", "k", "l"]
        let descSet: Set<Character> = ["g", "j", "p", "q", "y"]

        for (ch, g) in realChars {
            inspect(g, letterCount: 1)
            if metrics.samples < 6 {
                let ys = GlyphAlign.measurablePoints(g).map(\.y)
                if ascSet.contains(ch), let hi = ys.max(), hi > 1.15, hi < 2.5 {
                    ascObs.append(hi)
                } else if ch == "t", let hi = ys.max(), hi > 1.05, hi < 2.3 {
                    tObs.append(hi)
                } else if descSet.contains(ch), let lo = ys.min(), lo < -0.15, lo > -1.5 {
                    descObs.append(lo)
                }
            }
        }

        for (word, g) in realWords {
            let letters = Array(word.lowercased().filter(\.isLetter))
            let lc = max(1, letters.count)
            inspect(g, letterCount: lc)
        }

        if slantWeight > 1e-4 {
            out.slant = min(0.45, max(-0.45, slantSum / slantWeight))
        } else {
            out.slant = min(0.45, max(-0.45, profile.slant))
        }

        // Compute aspectRatio from de-slanted ink widths vs StrokeFont raw ink widths.
        for (ch, g) in realChars where ch.isLetter && g.width > 0.08 {
            let refW = strokeFontInkWidth(for: ch)
            guard refW >= 0.20, let inkW = deSlantedInkWidth(g, slant: out.slant) else { continue }
            charAspects.append(min(1.6, max(0.55, inkW / refW)))
        }
        for (word, g) in realWords {
            let letters = Array(word.lowercased().filter(\.isLetter))
            guard letters.count >= 2 && g.width > 0.2,
                  let inkW = deSlantedInkWidth(g, slant: out.slant) else { continue }
            let letterSum = letters.reduce(CGFloat(0)) {
                $0 + max(0.08, strokeFontInkWidth(for: $1))
            }
            let gap = StrokeFont.letterSpacing * (1 - 0.55 * out.connectedness)
            let expectedW = letterSum + gap * CGFloat(letters.count - 1)
            if expectedW > 0.2 {
                wordAspects.append(min(1.6, max(0.55, inkW / expectedW)))
            }
        }

        let combinedAspects = charAspects.count >= 3 ? charAspects : (charAspects + wordAspects)
        if let medAspect = median(combinedAspects) {
            out.aspectRatio = min(1.45, max(0.65, medAspect))
        }

        if metrics.samples < 6 {
            let weight = CGFloat(max(0, metrics.samples)) / 6.0
            if let charAsc = median(ascObs) {
                let blended = metrics.ascender * weight + charAsc * (1 - weight)
                out.ascender = min(2.2, max(1.25, blended))
            }
            if let charDesc = median(descObs) {
                let blended = metrics.descender * weight + charDesc * (1 - weight)
                out.descender = min(-0.3, max(-1.3, blended))
            }
            if let charT = median(tObs) {
                let blended = metrics.tHeight * weight + charT * (1 - weight)
                out.tHeight = min(max(blended, 1.15), out.ascender + 0.15)
            }
        }

        if let pMean = median(allWidths), pMean > 0.01 {
            out.pressureMean = min(0.35, max(0.04, pMean))
            let meanW = allWidths.reduce(0, +) / CGFloat(allWidths.count)
            if allWidths.count > 2, meanW > 1e-4 {
                let variance = allWidths.reduce(0) { $0 + ($1 - meanW) * ($1 - meanW) }
                    / CGFloat(allWidths.count - 1)
                out.pressureCV = min(0.45, max(0.08, sqrt(max(0, variance)) / meanW))
            }
        }
        if !downWidths.isEmpty && !upWidths.isEmpty {
            let dMean = downWidths.reduce(0, +) / CGFloat(downWidths.count)
            let uMean = upWidths.reduce(0, +) / CGFloat(upWidths.count)
            if uMean > 1e-4 {
                out.downstrokeBias = min(1.45, max(1.08, dMean / uMean))
            }
        }

        if let c = median(curvatures) { out.curvature = min(2.5, max(0.1, c)) }
        if let s = median(speeds) { out.speedMean = min(24, max(2.5, s)) }
        if let a = median(accelCVs) { out.accelerationCV = min(0.65, max(0.12, a)) }

        return out
    }

    @MainActor
    static func strokeFontInkWidth(for ch: Character) -> CGFloat {
        let base = StrokeFont.glyph(for: ch)
        var xs: [CGFloat] = []
        for element in base.strokes {
            switch element {
            case .poly(let pts):
                xs.append(contentsOf: pts.map(\.x))
            case .arc(let cx, _, let rx, _, _, _):
                xs.append(cx - rx)
                xs.append(cx + rx)
            case .dot(let x, _):
                xs.append(x)
            }
        }
        guard let lo = xs.min(), let hi = xs.max(), hi > lo else { return base.width }
        return hi - lo
    }

    @MainActor
    static func deSlantedInkWidth(_ g: PersonalGlyph, slant: CGFloat) -> CGFloat? {
        let pts = g.strokes.flatMap { $0 }
        guard !pts.isEmpty else { return nil }
        var lo = CGFloat.greatestFiniteMagnitude
        var hi = -CGFloat.greatestFiniteMagnitude
        for p in pts {
            let x = p.x - slant * p.y
            lo = min(lo, x)
            hi = max(hi, x)
        }
        let span = hi - lo
        return span > 0.05 ? span : nil
    }

    private static func median(_ values: [CGFloat]) -> CGFloat? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }
}

enum HandwritingStyleTransfer {

    private static let samplesPerSegment = 10

    private static let bowlFamily: [Character] = ["o", "a", "d", "g", "q", "c", "e", "b", "p"]
    private static let archFamily: [Character] = ["n", "m", "h", "r", "u"]
    private static let ascenderFamily: [Character] = ["l", "b", "h", "k", "f", "t"]
    private static let descenderFamily: [Character] = ["g", "j", "y", "p", "q"]

    private struct SeededRNG {
        private var state: UInt64
        init(char: Character, seed: UInt64) {
            var h = seed ^ 0x9E3779B97F4A7C15
            for scalar in char.unicodeScalars {
                h = (h ^ UInt64(scalar.value)) &* 0xBF58476D1CE4E5B9
                h ^= h >> 27
            }
            self.state = h == 0 ? 0x94D049BB133111EB : h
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
    }

    private struct DonorTraits {
        var aspectRatio: CGFloat
        var slant: CGFloat
        var bowlRoundnessBias: CGFloat
        var descenderScale: CGFloat
    }

    static func synthesizeGlyph(
        for ch: Character,
        style: HandStyleDescriptor,
        corpusGlyphs: [String: [PersonalGlyph]],
        messiness: CGFloat,
        seed: UInt64
    ) -> PersonalGlyph? {
        let base = StrokeFont.glyph(for: ch)
        guard !base.strokes.isEmpty else { return nil }

        let role = GlyphAlign.role(for: ch)
        let isProtectedSymbol: Bool
        switch role {
        case .mathSymbol, .smallMark: isProtectedSymbol = true
        case .digit, .letter: isProtectedSymbol = false
        }

        // 1. Densify StrokeFont primitives (samplesPerSegment = 10).
        var strokes: [[CGPoint]] = []
        for element in base.strokes {
            switch element {
            case .poly(let ctrl):
                if ctrl.count > 2 {
                    strokes.append(StrokeFont.catmullRom(ctrl, samplesPerSegment: samplesPerSegment))
                } else if ctrl.count == 2 {
                    var pts: [CGPoint] = []
                    pts.reserveCapacity(samplesPerSegment + 1)
                    let a = ctrl[0], b = ctrl[1]
                    for i in 0...samplesPerSegment {
                        let t = CGFloat(i) / CGFloat(samplesPerSegment)
                        pts.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                    }
                    strokes.append(pts)
                } else if !ctrl.isEmpty {
                    strokes.append(ctrl)
                }
            case .arc(let cx, let cy, let rx, let ry, let a0, let a1):
                let quadrants = max(2, Int(ceil(abs(a1 - a0) / 90.0)))
                let n = max(20, quadrants * samplesPerSegment)
                var pts: [CGPoint] = []
                pts.reserveCapacity(n + 1)
                for i in 0...n {
                    let ang = (a0 + (a1 - a0) * CGFloat(i) / CGFloat(n)) * .pi / 180
                    pts.append(CGPoint(x: cx + rx * cos(ang), y: cy + ry * sin(ang)))
                }
                strokes.append(pts)
            case .dot(let x, let y):
                strokes.append([CGPoint(x: x, y: y)])
            }
        }
        guard !strokes.isEmpty else { return nil }

        let safeAscender = style.ascender.isFinite ? min(2.4, max(1.1, style.ascender)) : 1.65
        let safeTHeight = style.tHeight.isFinite ? min(safeAscender + 0.15, max(1.12, style.tHeight)) : 1.46
        let safeDescender = style.descender.isFinite ? min(-0.2, max(-1.5, style.descender)) : -0.60
        let safePressureMean = style.pressureMean.isFinite ? min(0.35, max(0.07, style.pressureMean)) : 0.12
        let safeSpeedMean = style.speedMean.isFinite ? min(24, max(2.5, style.speedMean)) : 8.0
        let safeDownstrokeBias = style.downstrokeBias.isFinite ? min(1.52, max(1.30, style.downstrokeBias)) : 1.32
        let safeSlant = style.slant.isFinite ? min(0.45, max(-0.45, style.slant)) : 0
        let safeAspect = style.aspectRatio.isFinite ? min(1.45, max(0.65, style.aspectRatio)) : 1.0

        var safeStyle = style
        safeStyle.ascender = safeAscender
        safeStyle.tHeight = safeTHeight
        safeStyle.descender = safeDescender
        safeStyle.pressureMean = safePressureMean
        safeStyle.speedMean = safeSpeedMean
        safeStyle.downstrokeBias = safeDownstrokeBias
        safeStyle.slant = safeSlant
        safeStyle.aspectRatio = safeAspect

        let m = min(1, max(0, messiness.isFinite ? messiness : 0))
        var rng = SeededRNG(char: ch, seed: seed)

        if !isProtectedSymbol {
            // 2. Donor allograph component transfer.
            let traits = donorTraits(for: ch, style: safeStyle, corpusGlyphs: corpusGlyphs)

            // 3. Zone-aware vertical scaling.
            let lower = ch.lowercased().first
            for si in strokes.indices {
                for pi in strokes[si].indices {
                    var p = strokes[si][pi]
                    if ch.isUppercase || ch.isNumber || ch == "?" || ch == "!" {
                        p.y *= (safeAscender / 1.6)
                    } else if ch == "t" {
                        if p.y > 1.0 {
                            p.y = 1.0 + (p.y - 1.0) * (safeTHeight - 1.0) / 0.4
                        }
                    } else if ch.isLowercase, let l = lower, ascenderFamily.contains(l) {
                        if p.y > 1.0 {
                            p.y = 1.0 + (p.y - 1.0) * (safeAscender - 1.0) / 0.6
                        }
                    } else if ch.isLowercase, let l = lower, descenderFamily.contains(l) {
                        if p.y < 0 {
                            p.y *= traits.descenderScale
                        }
                    }
                    strokes[si][pi] = p
                }
            }

            // 4. Donor bowl/arch fullness + horizontal aspect scaling.
            let allX = strokes.flatMap { $0.map(\.x) }
            let midX = ((allX.min() ?? 0) + (allX.max() ?? 0)) * 0.5
            for si in strokes.indices {
                for pi in strokes[si].indices {
                    var p = strokes[si][pi]
                    if abs(traits.bowlRoundnessBias) > 0.005, p.y >= 0.0, p.y <= 1.05 {
                        let bulge = sin(min(1, max(0, p.y)) * .pi)
                        p.x = midX + (p.x - midX) * (1 + traits.bowlRoundnessBias * bulge)
                    }
                    p.x *= traits.aspectRatio
                    // 5. Slant shear (horizontal offset proportional to y).
                    p.x += p.y * traits.slant
                    strokes[si][pi] = p
                }
            }

            // 6. Low-frequency 2-harmonic organic perturbation (strictly 0 when messiness == 0).
            if m > 0 {
                let amp = min(0.035 * (0.3 + m), 0.024 * (0.3 + 0.7 * m))
                for si in strokes.indices where strokes[si].count >= 4 {
                    let pts = strokes[si]
                    let n = pts.count
                    var lengths: [CGFloat] = [0]
                    lengths.reserveCapacity(n)
                    for j in 1..<n {
                        lengths.append(lengths[j - 1] + hypot(pts[j].x - pts[j - 1].x,
                                                              pts[j].y - pts[j - 1].y))
                    }
                    let total = max(1e-4, lengths.last ?? 1)
                    let f1 = 1.5 + rng.nextUnit() * 1.2
                    let f2 = 3.2 + rng.nextUnit() * 1.4
                    let ph1 = rng.nextUnit() * 2 * .pi
                    let ph2 = rng.nextUnit() * 2 * .pi

                    var perturbed = pts
                    for j in 1..<(n - 1) {
                        let s = lengths[j] / total
                        let envelope = sin(.pi * s)
                        let tx = pts[j + 1].x - pts[j - 1].x
                        let ty = pts[j + 1].y - pts[j - 1].y
                        let tLen = hypot(tx, ty)
                        guard tLen > 1e-4 else { continue }
                        let nx = -ty / tLen
                        let ny = tx / tLen
                        let wave = 0.65 * sin(2 * .pi * f1 * s + ph1)
                            + 0.35 * sin(2 * .pi * f2 * s + ph2)
                        let disp = amp * envelope * wave
                        perturbed[j].x += nx * disp
                        perturbed[j].y += ny * disp
                    }
                    strokes[si] = perturbed
                }
            }
        }

        // Rebase x >= 0 before GlyphAlign placement.
        let flatX = strokes.flatMap { $0.map(\.x) }
        guard let minX = flatX.min(), let maxX = flatX.max() else { return nil }
        for si in strokes.indices {
            for pi in strokes[si].indices {
                strokes[si][pi].x -= minX
            }
        }
        let rawWidth = max(0.15, maxX - minX)

        // 7. Synthesize ballistic pressure profile & sigma-lognormal velocity kinematics.
        let pMean = safePressureMean
        let bias = safeDownstrokeBias
        let baseSpeed = safeSpeedMean

        var widths: [[CGFloat]] = []
        var pointTimes: [[Double]] = []
        var durations: [Double] = []
        var gaps: [Double] = []

        for (si, pts) in strokes.enumerated() {
            gaps.append(si == 0 ? 0 : 0.04)
            if pts.count <= 1 {
                widths.append([pMean * 1.1])
                pointTimes.append([0])
                durations.append(0.04)
                continue
            }

            let n = pts.count
            var lengths: [CGFloat] = [0]
            lengths.reserveCapacity(n)
            for j in 1..<n {
                lengths.append(lengths[j - 1] + hypot(pts[j].x - pts[j - 1].x,
                                                      pts[j].y - pts[j - 1].y))
            }
            let total = max(1e-4, lengths.last ?? 1)

            // Ballistic pressure: heavier on downstrokes (dy < 0), lighter on upstrokes,
            // smooth 0.78x entry/exit taper.
            var rowW: [CGFloat] = []
            rowW.reserveCapacity(n)
            for j in 0..<n {
                let prev = pts[max(0, j - 1)]
                let next = pts[min(n - 1, j + 1)]
                let dx = next.x - prev.x
                let dy = next.y - prev.y
                let len = max(1e-4, hypot(dx, dy))
                let vy = dy / len
                let dirMult: CGFloat = vy < 0
                    ? (1.0 + (-vy) * (bias - 1.0) * 1.15)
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
                let jitter: CGFloat = m > 0 ? (1.0 + (rng.nextUnit() - 0.5) * 0.06 * m) : 1.0
                rowW.append(max(0.04, pMean * dirMult * taper * jitter))
            }
            widths.append(rowW)

            // Sigma-lognormal velocity kinematics: slow in tight curves, ease-in/out at ends.
            var rowT: [Double] = [0]
            rowT.reserveCapacity(n)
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
                let v = Double(baseSpeed * ease * curveSlow)
                let dt = max(0.002, Double(segLen) / max(1.0, v))
                tAcc += dt
                rowT.append(tAcc)
            }
            pointTimes.append(rowT)
            durations.append(max(0.03, tAcc))
        }

        let raw = PersonalGlyph(
            width: rawWidth,
            strokes: strokes,
            widths: widths,
            durations: durations,
            gaps: gaps,
            refSize: 18,
            pointTimes: pointTimes,
            forces: nil,
            altitudes: nil,
            azimuths: nil,
            inputSource: GlyphProvenance.styleTransfer.rawValue,
            quality: 0.75
        )
        let placed = GlyphAlign.place(raw, as: role)
        return PersonalFontStore.isValid(placed) ? placed : nil
    }

    // MARK: - Helpers

    private static func donorTraits(
        for ch: Character,
        style: HandStyleDescriptor,
        corpusGlyphs: [String: [PersonalGlyph]]
    ) -> DonorTraits {
        let styleTransferTag = GlyphProvenance.styleTransfer.rawValue
        let lower = ch.lowercased().first ?? ch
        let family: [Character]
        if bowlFamily.contains(lower) { family = bowlFamily }
        else if archFamily.contains(lower) { family = archFamily }
        else if ascenderFamily.contains(lower) { family = ascenderFamily }
        else if descenderFamily.contains(lower) { family = descenderFamily }
        else { family = [] }

        var donorAspects: [CGFloat] = []
        var donorSlants: [CGFloat] = []
        var bowlRatios: [CGFloat] = []
        var descDepths: [CGFloat] = []

        for donorCh in family {
            guard let list = corpusGlyphs[String(donorCh)] else { continue }
            for g in list where g.inputSource != styleTransferTag && PersonalFontStore.isValid(g) {
                let refW = HandStyleDescriptor.strokeFontInkWidth(for: donorCh)
                if refW >= 0.20,
                   let inkW = HandStyleDescriptor.deSlantedInkWidth(g, slant: style.slant) {
                    donorAspects.append(min(1.5, max(0.6, inkW / refW)))
                }
                donorSlants.append(HandFeatures.extract(from: g, letterCount: 1).slantMean)
                if bowlFamily.contains(lower) && g.width > 0.1 {
                    let midXs = g.strokes.flatMap { $0 }.filter { $0.y >= 0.3 && $0.y <= 0.7 }.map(\.x)
                    if let lo = midXs.min(), let hi = midXs.max() {
                        bowlRatios.append((hi - lo) / g.width)
                    }
                }
                if descenderFamily.contains(lower) {
                    if let loY = g.strokes.flatMap({ $0 }).map(\.y).min(), loY < -0.15 {
                        descDepths.append(loY)
                    }
                }
            }
        }

        let effectiveAspect: CGFloat
        if !donorAspects.isEmpty {
            let d = donorAspects.sorted()[donorAspects.count / 2]
            effectiveAspect = min(1.45, max(0.65, d * 0.55 + style.aspectRatio * 0.45))
        } else {
            effectiveAspect = min(1.45, max(0.65, style.aspectRatio))
        }

        let effectiveSlant: CGFloat
        if !donorSlants.isEmpty {
            let d = donorSlants.sorted()[donorSlants.count / 2]
            effectiveSlant = min(0.45, max(-0.45, d * 0.4 + style.slant * 0.6))
        } else {
            effectiveSlant = min(0.45, max(-0.45, style.slant))
        }

        let bowlBias: CGFloat
        if !bowlRatios.isEmpty {
            let med = bowlRatios.sorted()[bowlRatios.count / 2]
            bowlBias = min(0.14, max(-0.14, (med - 0.85) * 0.35))
        } else {
            bowlBias = 0
        }

        let descScale: CGFloat
        if !descDepths.isEmpty {
            let medDesc = descDepths.sorted()[descDepths.count / 2]
            descScale = min(1.8, max(0.55, medDesc / -0.55))
        } else {
            descScale = min(1.8, max(0.55, style.descender / -0.55))
        }

        return DonorTraits(
            aspectRatio: effectiveAspect,
            slant: effectiveSlant,
            bowlRoundnessBias: bowlBias,
            descenderScale: descScale
        )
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
