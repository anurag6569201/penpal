//
//  HandwritingHarvester.swift
//  penpal
//
//  R3: Low-effort handwriting training.
//  1. QuickCaptureTrainer — guided 3-prompt capture ("the quick brown fox...",
//     "Pack my box...", "Hi! 01234 56789 + = ? (x)") with adaptive gap
//     clustering, DP sequence alignment, and MathInkParser symbol clustering.
//  2. CanvasHandwritingHarvester — 100% on-device passive background learning
//     from normal user notes on MagicPaperView, gated by strict stroke
//     fingerprinting, non-handwriting rejection, confidence, and line metrics.
//

import Foundation
import PencilKit
import UIKit

// MARK: - Strong stroke identity

struct StrokeFingerprint: Hashable, Codable, Sendable {
    var timestampMs: Int64
    var pointCount: Int
    var qMinX: Int
    var qMinY: Int
    var qWidth: Int
    var qHeight: Int

    init(stroke: PKStroke) {
        let ms = Int64((stroke.path.creationDate.timeIntervalSince1970 * 1000.0).rounded())
        let b = stroke.renderBounds
        func quantize(_ value: CGFloat) -> Int {
            guard value.isFinite else { return 0 }
            let scaled = (value * 2.0).rounded()
            let clamped = max(CGFloat(Int.min / 2), min(CGFloat(Int.max / 2), scaled))
            return Int(clamped)
        }
        self.timestampMs = ms
        self.pointCount = stroke.path.count
        self.qMinX = quantize(b.minX)
        self.qMinY = quantize(b.minY)
        self.qWidth = quantize(b.width)
        self.qHeight = quantize(b.height)
    }
}

// MARK: - Quick capture prompts & summary

struct QuickCapturePrompt: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let lines: [String]
    var fullText: String { lines.joined(separator: " ") }

    static let all: [QuickCapturePrompt] = [
        QuickCapturePrompt(
            id: "pangram-1",
            title: "Everyday Flow (1 of 3)",
            subtitle: "Covers all 26 lowercase letters and your natural spacing",
            lines: [
                "the quick brown fox",
                "jumps over a lazy dog"
            ]
        ),
        QuickCapturePrompt(
            id: "pangram-2",
            title: "Natural Rhythm (2 of 3)",
            subtitle: "Adds capitals, key joins, and a second sample for even sizing",
            lines: [
                "Pack my box with five",
                "dozen liquor jugs"
            ]
        ),
        QuickCapturePrompt(
            id: "symbols-3",
            title: "Numbers & Marks (3 of 3)",
            subtitle: "Captures digits, common punctuation, and math operators",
            lines: [
                "Hi! 01234 56789",
                "+ = ? (x)"
            ]
        ),
    ]
}

struct HarvestSummary: Equatable, Sendable {
    var wordsSaved: Int = 0
    var charsSaved: Int = 0
    var fragmentsAdded: Int = 0
    var connectorsAdded: Int = 0
}

// MARK: - Shared harvesting helpers

@MainActor
private enum HarvesterGeometry {
    static let ascenders: Set<Character> = ["b", "d", "f", "h", "k", "l"]
    static let descenders: Set<Character> = ["g", "j", "p", "q", "y"]

    static func usableStrokes(from strokes: [PKStroke]) -> [PKStroke] {
        strokes.filter { s in
            let b = s.renderBounds
            return b.minX.isFinite && b.minY.isFinite
                && b.width.isFinite && b.height.isFinite
                && (b.width > 0.2 || b.height > 0.2)
        }
    }

    static func unionBounds(_ strokes: [PKStroke]) -> CGRect {
        strokes.reduce(CGRect.null) { $0.union($1.renderBounds) }
    }

    static func median(_ values: [CGFloat]) -> CGFloat? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        if sorted.count % 2 == 1 {
            return sorted[sorted.count / 2]
        }
        return (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    }

    static func expectedUnitWidth(of token: String) -> CGFloat {
        guard !token.isEmpty else { return 0.5 }
        let sum = token.reduce(CGFloat(0)) { acc, ch in
            acc + max(0.15, StrokeFont.glyph(for: ch).width)
        }
        let gaps = max(0, CGFloat(token.count - 1)) * 0.10
        return max(0.2, sum + gaps)
    }

    /// Groups strokes into visual lines sorted top-to-bottom.
    static func lineGroups(from strokes: [PKStroke]) -> [(rect: CGRect, strokes: [PKStroke])] {
        let usable = usableStrokes(from: strokes)
        guard !usable.isEmpty else { return [] }

        let detected = InkAnalyzer.clusterLines(usable)
        var buckets: [[PKStroke]]
        if detected.isEmpty {
            buckets = [usable]
        } else {
            let sortedLines = detected.sorted { $0.rect.midY < $1.rect.midY }
            buckets = Array(repeating: [], count: sortedLines.count)
            for s in usable {
                let sb = s.renderBounds
                var bestIdx = 0
                var bestDist = CGFloat.greatestFiniteMagnitude
                for (i, line) in sortedLines.enumerated() {
                    let r = line.rect
                    let dist: CGFloat
                    if sb.midY >= r.minY && sb.midY <= r.maxY {
                        dist = 0
                    } else if sb.maxY < r.minY {
                        dist = r.minY - sb.maxY
                    } else if sb.minY > r.maxY {
                        dist = sb.minY - r.maxY
                    } else {
                        dist = abs(sb.midY - r.midY)
                    }
                    if dist < bestDist {
                        bestDist = dist
                        bestIdx = i
                    }
                }
                buckets[bestIdx].append(s)
            }
        }

        return buckets
            .filter { !$0.isEmpty }
            .map { group in
                let sorted = group.sorted { $0.renderBounds.minX < $1.renderBounds.minX }
                return (unionBounds(sorted), sorted)
            }
            .sorted { $0.rect.midY < $1.rect.midY }
    }

    /// Estimates zone span `(topUnit - bottomUnit)` for a word in HandMetrics units.
    static func expectedZoneSpan(for word: String) -> (top: CGFloat, bottom: CGFloat) {
        let m = HandMetrics.active
        var top: CGFloat = 1.0
        var bottom: CGFloat = 0.0
        for ch in word {
            if ch.isUppercase || ch.isNumber || ch == "!" || ch == "?" {
                top = max(top, m.ascender)
            } else if ascenders.contains(ch) {
                top = max(top, m.ascender)
            } else if ch == "t" {
                top = max(top, m.tHeight)
            }
            if descenders.contains(ch) {
                bottom = min(bottom, m.descender)
            }
        }
        return (top, bottom)
    }

    /// Counts how many internal letter boundaries in `word` have a crossing
    /// connector stroke in `glyph` (matching `FragmentBank.harvestConnectors`).
    static func countConnectors(word: String, glyph: PersonalGlyph) -> Int {
        let chars = Array(word.lowercased().filter(\.isLetter))
        guard chars.count >= 2, glyph.width > 0.1 else { return 0 }
        var cum: [CGFloat] = [0]
        for ch in chars {
            cum.append(cum.last! + max(0.15, StrokeFont.glyph(for: ch).width))
        }
        let total = max(0.3, cum.last!)
        let priors = (0...chars.count).map { glyph.width * cum[$0] / total }
        let bounds = FragmentBank.refineBoundaries(priors: priors, glyph: glyph)

        var count = 0
        for i in 1..<chars.count {
            let b = bounds[i]
            for pts in glyph.strokes where pts.count >= 4 {
                guard let cross = (1..<pts.count).first(where: {
                    pts[$0 - 1].x <= b && pts[$0].x > b
                }) else { continue }
                var lo = cross - 1, hi = cross
                while lo > 0, abs(pts[lo - 1].x - b) < 0.22 { lo -= 1 }
                while hi < pts.count - 1, abs(pts[hi + 1].x - b) < 0.22 { hi += 1 }
                guard hi - lo >= 2 else { break }
                let window = Array(pts[lo...hi])
                guard window.allSatisfy({ $0.y > -0.4 && $0.y < 1.3 }) else { break }
                count += 1
                break
            }
        }
        return count
    }

    static func normalizedSimilarity(_ a: String, _ b: String) -> CGFloat {
        let s = Array(a.lowercased())
        let t = Array(b.lowercased())
        if s.isEmpty && t.isEmpty { return 1 }
        if s.isEmpty || t.isEmpty { return 0 }
        var dp = Array(0...t.count)
        for i in 1...s.count {
            var next = [i] + Array(repeating: 0, count: t.count)
            for j in 1...t.count {
                let cost = s[i - 1] == t[j - 1] ? 0 : 1
                next[j] = min(dp[j] + 1, next[j - 1] + 1, dp[j - 1] + cost)
            }
            dp = next
        }
        let dist = dp[t.count]
        return max(0, 1 - CGFloat(dist) / CGFloat(max(s.count, t.count)))
    }

    static func interpolatedPointCount(of strokes: [PKStroke]) -> Int {
        var total = 0
        for s in strokes {
            let pts = s.path.interpolatedPoints(by: .distance(1))
            var count = 0
            for _ in pts { count += 1 }
            total += max(count, s.path.count)
        }
        return total
    }

    static func buildProvisionalGlyph(strokes: [PKStroke],
                                      baselineY: CGFloat,
                                      xHeight: CGFloat) -> PersonalGlyph? {
        guard xHeight > 1 else { return nil }
        let box = unionBounds(strokes)
        guard !box.isNull else { return nil }
        let originX = box.minX
        var unitStrokes: [[CGPoint]] = []
        for s in strokes {
            let tx = s.transform
            let pts = s.path.interpolatedPoints(by: .distance(2)).map { p -> CGPoint in
                let loc = p.location.applying(tx)
                return CGPoint(x: (loc.x - originX) / xHeight,
                               y: (baselineY - loc.y) / xHeight)
            }
            if !pts.isEmpty { unitStrokes.append(pts) }
        }
        guard !unitStrokes.isEmpty else { return nil }
        return PersonalGlyph(width: max(0.15, box.width / xHeight), strokes: unitStrokes)
    }

    /// Estimates accurate line `(baselineY, xHeight)` from aligned `(text, strokes)` pairs.
    static func refineProseLineMetrics(
        matchedWords: [(text: String, strokes: [PKStroke])],
        fallbackRect: CGRect,
        snappedBaseline: CGFloat?,
        xHeightHint: CGFloat?
    ) -> (baselineY: CGFloat, xHeight: CGFloat) {
        var xhSamples: [CGFloat] = []
        var baseSamples: [CGFloat] = []

        for item in matchedWords {
            let b = unionBounds(item.strokes)
            guard !b.isNull, b.height > 3 else { continue }
            let clean = item.text.filter(\.isLetter)
            guard !clean.isEmpty else { continue }
            let (topU, botU) = expectedZoneSpan(for: clean)
            let spanU = max(0.8, topU - botU)
            var tentativeXH = min(60, max(6, b.height / spanU))
            let tentativeBase = b.maxY + botU * tentativeXH

            // Refine xHeight via ScaleConsensus.bodyHeight on x-body letters when available.
            if clean.count >= 2,
               let prov = buildProvisionalGlyph(strokes: item.strokes,
                                                baselineY: tentativeBase,
                                                xHeight: tentativeXH),
               let bodyRatio = ScaleConsensus.bodyHeight(word: clean.lowercased(), glyph: prov),
               bodyRatio > 0.35, bodyRatio < 2.4 {
                tentativeXH = min(60, max(6, tentativeXH * bodyRatio))
            }
            xhSamples.append(tentativeXH)

            if let snappedBaseline {
                baseSamples.append(snappedBaseline)
            } else {
                // Non-descender words sit right on the baseline; descender words
                // drop by HandMetrics.active.descender * xHeight.
                let lower = clean.lowercased()
                if lower.contains(where: { descenders.contains($0) }) {
                    // Use GlyphAlign.wordBaseline when possible for exact valley seating.
                    if let prov = buildProvisionalGlyph(strokes: item.strokes,
                                                     baselineY: b.maxY + HandMetrics.active.descender * tentativeXH,
                                                     xHeight: tentativeXH),
                       let wb = GlyphAlign.wordBaseline(prov, word: lower) {
                        let initialBase = b.maxY + HandMetrics.active.descender * tentativeXH
                        baseSamples.append(initialBase - wb * tentativeXH)
                    } else {
                        baseSamples.append(b.maxY + HandMetrics.active.descender * tentativeXH)
                    }
                } else {
                    baseSamples.append(b.maxY)
                }
            }
        }

        let resolvedXH: CGFloat
        if let snappedBaseline {
            _ = snappedBaseline
            if let hint = xHeightHint, hint > 4 {
                resolvedXH = hint
            } else {
                resolvedXH = median(xhSamples) ?? InkAnalyzer.estimateXHeight(lines: [DetectedLine(rect: fallbackRect)])
            }
        } else if let med = median(xhSamples) {
            if let hint = xHeightHint, hint > 4, abs(med - hint) <= hint * 0.25 {
                resolvedXH = hint
            } else {
                resolvedXH = med
            }
        } else {
            resolvedXH = xHeightHint ?? InkAnalyzer.estimateXHeight(lines: [DetectedLine(rect: fallbackRect)])
        }

        let resolvedBase = snappedBaseline ?? median(baseSamples) ?? fallbackRect.maxY
        return (resolvedBase, max(6, resolvedXH))
    }
}

// MARK: - Guided Quick-Capture Trainer

@MainActor
enum QuickCaptureTrainer {

    private struct CandidateGroup {
        var lineIndex: Int
        var strokes: [PKStroke]
        var bounds: CGRect
        var recognizedText: String?
    }

    private struct LineContext {
        var lineIndex: Int
        var rect: CGRect
        var strokes: [PKStroke]
        var snappedBaseline: CGFloat?
        var estimatedXHeight: CGFloat
        var estimatedBaseline: CGFloat
    }

    static func harvest(
        strokes: [PKStroke],
        promptText: String,
        lineBaselines: [CGFloat]? = nil,
        xHeightHint: CGFloat? = nil,
        recognizedWords: [InkRecognizer.RecognizedWordBox]? = nil,
        store: PersonalFontStore? = nil
    ) -> HarvestSummary {
        let store = store ?? PersonalFontStore.shared
        let usable = HarvesterGeometry.usableStrokes(from: strokes)
        guard !usable.isEmpty else { return HarvestSummary() }

        let promptTokens = promptText
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !promptTokens.isEmpty else { return HarvestSummary() }

        let rawLines = HarvesterGeometry.lineGroups(from: usable)
        guard !rawLines.isEmpty else { return HarvestSummary() }

        let detectedForEstimate = rawLines.map { DetectedLine(rect: $0.rect) }
        let globalXHeight = (xHeightHint.flatMap { $0 > 4 ? $0 : nil })
            ?? InkAnalyzer.estimateXHeight(lines: detectedForEstimate)

        let lineContexts: [LineContext] = rawLines.enumerated().map { idx, line in
            let lineRect = line.rect
            let bodyBottoms = line.strokes
                .map(\.renderBounds)
                .filter { $0.height >= globalXHeight * 0.45 }
                .map(\.maxY)
                .sorted()
            let medBottom = HarvesterGeometry.median(bodyBottoms) ?? lineRect.maxY

            var snapped: CGFloat? = nil
            if let baselines = lineBaselines, !baselines.isEmpty,
               let nearest = baselines.min(by: { abs($0 - medBottom) < abs($1 - medBottom) }),
               abs(medBottom - nearest) <= 0.4 * globalXHeight {
                snapped = nearest
            }

            return LineContext(
                lineIndex: idx,
                rect: lineRect,
                strokes: line.strokes,
                snappedBaseline: snapped,
                estimatedXHeight: globalXHeight,
                estimatedBaseline: snapped ?? medBottom
            )
        }

        // Symbol/math-heavy prompts (e.g. Prompt #3: "Hi! 01234 56789 + = ? (x)")
        // use MathInkParser.symbolClusters so operators stay intact while digit
        // runs and parenthesized variables split cleanly into individual glyphs.
        let isSymbolPrompt = promptTokens.contains { token in
            token.contains(where: { $0.isNumber || "+-=*/^%!×÷√()?".contains($0) })
        }
        if isSymbolPrompt {
            return harvestSymbolPrompt(
                lines: lineContexts,
                promptTokens: promptTokens,
                recognizedWords: recognizedWords,
                xHeightHint: xHeightHint,
                store: store
            )
        }

        return harvestProsePrompt(
            lines: lineContexts,
            promptTokens: promptTokens,
            recognizedWords: recognizedWords,
            xHeightHint: xHeightHint,
            store: store
        )
    }

    // MARK: Prose alignment & harvesting

    private static func harvestProsePrompt(
        lines: [LineContext],
        promptTokens: [String],
        recognizedWords: [InkRecognizer.RecognizedWordBox]?,
        xHeightHint: CGFloat?,
        store: PersonalFontStore
    ) -> HarvestSummary {
        var candidates: [CandidateGroup] = []
        for line in lines {
            var groups = clusterWordGroups(
                in: line.strokes,
                lineRect: line.rect,
                xHeight: line.estimatedXHeight
            )
            if let recognizedWords, !recognizedWords.isEmpty {
                groups = splitGroupsWithRecognizedBoxes(
                    groups,
                    boxes: recognizedWords,
                    lineRect: line.rect,
                    xHeight: line.estimatedXHeight
                )
            }
            for strokes in groups where !strokes.isEmpty {
                let bounds = HarvesterGeometry.unionBounds(strokes)
                let recText = bestRecognizedText(for: bounds, in: recognizedWords)
                candidates.append(CandidateGroup(
                    lineIndex: line.lineIndex,
                    strokes: strokes,
                    bounds: bounds,
                    recognizedText: recText
                ))
            }
        }

        guard !candidates.isEmpty else { return HarvestSummary() }

        let aligned = alignCandidates(candidates, to: promptTokens, lines: lines)
        guard !aligned.isEmpty else { return HarvestSummary() }

        // Group aligned matches by line so each line shares ONE baselineY & xHeight.
        var matchesByLine: [Int: [(candidate: CandidateGroup, token: String)]] = [:]
        for pair in aligned {
            matchesByLine[pair.candidate.lineIndex, default: []].append(pair)
        }

        var summary = HarvestSummary()
        for line in lines {
            guard let lineMatches = matchesByLine[line.lineIndex], !lineMatches.isEmpty else {
                continue
            }
            let refined = HarvesterGeometry.refineProseLineMetrics(
                matchedWords: lineMatches.map { ($0.token, $0.candidate.strokes) },
                fallbackRect: line.rect,
                snappedBaseline: line.snappedBaseline,
                xHeightHint: xHeightHint
            )
            let baselineY = refined.baselineY
            let xHeight = refined.xHeight

            for match in lineMatches {
                let rawToken = match.token
                let cleanWord = rawToken.trimmingCharacters(in: CharacterSet.letters.inverted)
                guard !cleanWord.isEmpty else { continue }

                if cleanWord.count == 1, let ch = cleanWord.first {
                    let quality = letterQuality(strokes: match.candidate.strokes, xHeight: xHeight)
                    if quality >= 0.45,
                       store.addGlyph(from: match.candidate.strokes,
                                      for: ch,
                                      baselineY: baselineY,
                                      xHeight: xHeight,
                                      provenance: .quickCapture,
                                      qualityOverride: quality) {
                        summary.charsSaved += 1
                    }
                    continue
                }

                guard cleanWord.count >= 2, cleanWord.allSatisfy(\.isLetter) else { continue }
                let fragsBefore = FragmentBank.shared.fragmentCount
                let saved = store.addWord(
                    from: match.candidate.strokes,
                    for: cleanWord,
                    baselineY: baselineY,
                    xHeight: xHeight,
                    provenance: .quickCapture,
                    qualityOverride: nil
                )
                if saved {
                    summary.wordsSaved += 1
                    summary.fragmentsAdded += max(0, FragmentBank.shared.fragmentCount - fragsBefore)
                    if let stored = store.variants(forWord: cleanWord).last {
                        summary.connectorsAdded += HarvesterGeometry.countConnectors(
                            word: cleanWord,
                            glyph: stored
                        )
                    }
                }

                // Extract cleanly separated single letters (pen-lift-isolated).
                summary.charsSaved += extractIsolatedLetters(
                    from: match.candidate.strokes,
                    word: cleanWord,
                    baselineY: baselineY,
                    xHeight: xHeight,
                    store: store
                )
            }
        }
        return summary
    }

    /// Adaptive word gap clustering on a single horizontal text line, keeping
    /// i-dots, j-dots, and t-crossbars attached to their parent stems/words.
    private static func clusterWordGroups(
        in lineStrokes: [PKStroke],
        lineRect: CGRect,
        xHeight: CGFloat
    ) -> [[PKStroke]] {
        let sorted = lineStrokes.sorted { $0.renderBounds.minX < $1.renderBounds.minX }
        guard sorted.count > 1 else { return sorted.isEmpty ? [] : [sorted] }

        var bodies: [PKStroke] = []
        var diacritics: [PKStroke] = []
        for s in sorted {
            let b = s.renderBounds
            let isSmallDot = b.width < xHeight * 0.30 && b.height < xHeight * 0.30
            let isElevatedCross = b.height < xHeight * 0.40
                && b.width < xHeight * 0.85
                && b.width > b.height * 1.35
                && b.midY < lineRect.midY - xHeight * 0.12
            if isSmallDot || isElevatedCross {
                diacritics.append(s)
            } else {
                bodies.append(s)
            }
        }
        if bodies.isEmpty {
            bodies = sorted
            diacritics = []
        }

        // Measure gaps between running body sub-clusters to adapt the threshold.
        var subGroups: [[PKStroke]] = []
        var subBounds: [CGRect] = []
        for s in bodies {
            let b = s.renderBounds
            if let last = subBounds.last, b.minX - last.maxX <= xHeight * 0.14 {
                subGroups[subGroups.count - 1].append(s)
                subBounds[subBounds.count - 1] = last.union(b)
            } else {
                subGroups.append([s])
                subBounds.append(b)
            }
        }

        var gaps: [CGFloat] = []
        for i in 1..<subBounds.count {
            let g = subBounds[i].minX - subBounds[i - 1].maxX
            if g > 0 { gaps.append(g) }
        }
        let threshold = adaptiveWordGapThreshold(gaps: gaps, xHeight: xHeight)

        var wordGroups: [[PKStroke]] = []
        var wordBounds: [CGRect] = []
        for (i, group) in subGroups.enumerated() {
            let b = subBounds[i]
            if let last = wordBounds.last, b.minX - last.maxX < threshold {
                wordGroups[wordGroups.count - 1].append(contentsOf: group)
                wordBounds[wordBounds.count - 1] = last.union(b)
            } else {
                wordGroups.append(group)
                wordBounds.append(b)
            }
        }

        // Attach dots and t-crossbars to the best overlapping or nearest word group.
        for d in diacritics {
            let db = d.renderBounds
            var bestIdx: Int?
            var bestScore = -CGFloat.greatestFiniteMagnitude
            for (i, wb) in wordBounds.enumerated() {
                let overlap = min(db.maxX, wb.maxX) - max(db.minX, wb.minX)
                let centerDist = abs(db.midX - wb.midX)
                if overlap > -xHeight * 0.25 {
                    let score = overlap - centerDist * 0.05
                    if score > bestScore {
                        bestScore = score
                        bestIdx = i
                    }
                } else if centerDist < xHeight * 0.55 {
                    let score = -centerDist
                    if score > bestScore {
                        bestScore = score
                        bestIdx = i
                    }
                }
            }
            if let idx = bestIdx {
                wordGroups[idx].append(d)
                wordBounds[idx] = wordBounds[idx].union(db)
            } else {
                wordGroups.append([d])
                wordBounds.append(db)
            }
        }

        return wordGroups.map { grp in
            grp.sorted { $0.renderBounds.minX < $1.renderBounds.minX }
        }
    }

    private static func adaptiveWordGapThreshold(gaps: [CGFloat], xHeight: CGFloat) -> CGFloat {
        let base = xHeight * 0.42
        let intra = gaps.filter { $0 > 0 && $0 < xHeight * 0.32 }
        let inter = gaps.filter { $0 >= xHeight * 0.42 }
        guard let maxIntra = intra.max(), let minInter = inter.min(), minInter > maxIntra else {
            return base
        }
        let midpoint = (maxIntra + minInter) * 0.5
        return min(xHeight * 0.48, max(xHeight * 0.34, midpoint))
    }

    private static func splitGroupsWithRecognizedBoxes(
        _ groups: [[PKStroke]],
        boxes: [InkRecognizer.RecognizedWordBox],
        lineRect: CGRect,
        xHeight: CGFloat
    ) -> [[PKStroke]] {
        let lineBoxes = boxes
            .filter { box in
                abs(box.canvasRect.midY - lineRect.midY) < max(lineRect.height, xHeight * 1.6)
            }
            .sorted { $0.canvasRect.minX < $1.canvasRect.minX }
        guard lineBoxes.count >= 2 else { return groups }

        var out: [[PKStroke]] = []
        for group in groups {
            let gb = HarvesterGeometry.unionBounds(group)
            let covering = lineBoxes.filter { box in
                let overlap = min(gb.maxX, box.canvasRect.maxX) - max(gb.minX, box.canvasRect.minX)
                return overlap > min(gb.width, box.canvasRect.width) * 0.45
            }
            guard covering.count >= 2, group.count >= covering.count else {
                out.append(group)
                continue
            }
            var buckets = Array(repeating: [PKStroke](), count: covering.count)
            var unsplit = false
            for s in group {
                let sb = s.renderBounds
                // If a single stroke bridges across two Vision word boxes, don't force-split.
                let spanned = covering.filter {
                    min(sb.maxX, $0.canvasRect.maxX) - max(sb.minX, $0.canvasRect.minX) > sb.width * 0.28
                }
                if spanned.count >= 2 {
                    unsplit = true
                    break
                }
                let bestIdx = covering.indices.min { a, b in
                    abs(sb.midX - covering[a].canvasRect.midX) < abs(sb.midX - covering[b].canvasRect.midX)
                } ?? 0
                buckets[bestIdx].append(s)
            }
            if unsplit || buckets.contains(where: \.isEmpty) {
                out.append(group)
            } else {
                out.append(contentsOf: buckets)
            }
        }
        return out
    }

    private static func bestRecognizedText(
        for rect: CGRect,
        in boxes: [InkRecognizer.RecognizedWordBox]?
    ) -> String? {
        guard let boxes, !boxes.isEmpty else { return nil }
        var best: (text: String, score: CGFloat)?
        for box in boxes {
            let inter = rect.intersection(box.canvasRect.insetBy(dx: -4, dy: -max(4, rect.height * 0.2)))
            guard !inter.isNull else { continue }
            let area = inter.width * inter.height
            let unionArea = max(1, rect.width * rect.height + box.canvasRect.width * box.canvasRect.height - area)
            let iou = area / unionArea
            if iou > 0.25, best == nil || iou > best!.score {
                best = (box.text, iou)
            }
        }
        return best?.text
    }

    /// DP sequence alignment between candidate stroke groups and prompt tokens.
    private static func alignCandidates(
        _ candidates: [CandidateGroup],
        to tokens: [String],
        lines: [LineContext],
        allowSymbolTokens: Bool = false
    ) -> [(candidate: CandidateGroup, token: String)] {
        let m = candidates.count
        let n = tokens.count
        guard m > 0, n > 0 else { return [] }

        func targetString(for token: String) -> String {
            if allowSymbolTokens { return token }
            let clean = token.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            return clean.isEmpty ? token : clean
        }

        func matchScore(_ cand: CandidateGroup, _ token: String) -> CGFloat {
            let target = targetString(for: token)
            let expectedW = HarvesterGeometry.expectedUnitWidth(of: target)
            let xh = max(6, lines[cand.lineIndex].estimatedXHeight)
            let actualW = cand.bounds.width / xh
            let ratio = actualW / max(0.2, expectedW)

            var score: CGFloat = 0
            let minRatio: CGFloat = allowSymbolTokens ? 0.30 : 0.38
            let maxRatio: CGFloat = allowSymbolTokens ? 2.40 : 2.10
            if ratio >= minRatio && ratio <= maxRatio {
                score += 1.2 - min(1.2, abs(log(max(0.1, ratio))) * 0.85)
            } else {
                score -= 2.2
            }

            if let rec = cand.recognizedText {
                let cleanRec = allowSymbolTokens
                    ? rec.trimmingCharacters(in: .whitespacesAndNewlines)
                    : rec.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
                let sim = HarvesterGeometry.normalizedSimilarity(cleanRec.isEmpty ? rec : cleanRec, target)
                score += sim * 3.0 - (sim < 0.25 ? 1.0 : 0)
            } else if m == n {
                // Synchronous/deterministic exact-count alignment bonus.
                score += 1.0
            }
            return score
        }

        let skipPenalty: CGFloat = -0.55
        var dp = Array(repeating: Array(repeating: -CGFloat.greatestFiniteMagnitude / 4, count: n + 1), count: m + 1)
        var trace = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1) // 1: diag, 2: up (skip cand), 3: left (skip tok)
        dp[0][0] = 0
        for i in 1...m {
            dp[i][0] = CGFloat(i) * skipPenalty
            trace[i][0] = 2
        }
        for j in 1...n {
            dp[0][j] = CGFloat(j) * skipPenalty
            trace[0][j] = 3
        }

        for i in 1...m {
            for j in 1...n {
                let diag = dp[i - 1][j - 1] + matchScore(candidates[i - 1], tokens[j - 1])
                let up = dp[i - 1][j] + skipPenalty
                let left = dp[i][j - 1] + skipPenalty
                if diag >= up && diag >= left {
                    dp[i][j] = diag
                    trace[i][j] = 1
                } else if up >= left {
                    dp[i][j] = up
                    trace[i][j] = 2
                } else {
                    dp[i][j] = left
                    trace[i][j] = 3
                }
            }
        }

        var pairs: [(candidate: CandidateGroup, token: String)] = []
        var i = m, j = n
        while i > 0 || j > 0 {
            switch trace[i][j] {
            case 1:
                let cand = candidates[i - 1]
                let tok = tokens[j - 1]
                let target = targetString(for: tok)
                let xh = max(6, lines[cand.lineIndex].estimatedXHeight)
                let ratio = (cand.bounds.width / xh) / max(0.2, HarvesterGeometry.expectedUnitWidth(of: target))
                let widthOK = allowSymbolTokens
                    ? (ratio >= 0.30 && ratio <= 2.40)
                    : (ratio >= 0.38 && ratio <= 2.10)
                let recOK: Bool = {
                    guard let rec = cand.recognizedText else { return true }
                    let cleanRec = allowSymbolTokens
                        ? rec.trimmingCharacters(in: .whitespacesAndNewlines)
                        : rec.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
                    let sim = HarvesterGeometry.normalizedSimilarity(cleanRec.isEmpty ? rec : cleanRec, target)
                    if allowSymbolTokens {
                        return sim >= 0.25 || (ratio >= 0.45 && ratio <= 1.85)
                    }
                    return sim >= 0.35 || (ratio >= 0.55 && ratio <= 1.65)
                }()
                if widthOK && recOK {
                    pairs.append((cand, tok))
                }
                i -= 1
                j -= 1
            case 2:
                i -= 1
            default:
                j -= 1
            }
        }
        return pairs.reversed()
    }

    // MARK: Isolated letter extraction

    private static func extractIsolatedLetters(
        from wordStrokes: [PKStroke],
        word: String,
        baselineY: CGFloat,
        xHeight: CGFloat,
        store: PersonalFontStore
    ) -> Int {
        let chars = Array(word)
        guard chars.count >= 2, wordStrokes.count >= 2 else { return 0 }

        let components = isolatedLetterComponents(in: wordStrokes, xHeight: xHeight)
        guard components.count >= 2 else { return 0 }

        var saved = 0

        func trySave(_ comp: [PKStroke], as ch: Character, leftEdge: CGFloat?, rightEdge: CGFloat?) {
            let b = HarvesterGeometry.unionBounds(comp)
            guard !b.isNull, b.height >= xHeight * 0.42, b.width >= xHeight * 0.05 else { return }

            // Check pen-lift separation from neighbors (xGap >= 0.06 * xHeight) & no crossing.
            if let leftEdge, b.minX - leftEdge < xHeight * 0.06 { return }
            if let rightEdge, rightEdge - b.maxX < xHeight * 0.06 { return }
            let compSet = Set(comp.map { StrokeFingerprint(stroke: $0) })
            for other in wordStrokes where !compSet.contains(StrokeFingerprint(stroke: other)) {
                let ob = other.renderBounds
                if ob.minX < b.maxX - xHeight * 0.02 && ob.maxX > b.minX + xHeight * 0.02 {
                    return // Crossing stroke
                }
            }

            // Aspect ratio & prior width sanity.
            let aspect = b.width / max(1, b.height)
            guard aspect <= 2.6 else { return }
            let unitW = b.width / xHeight
            let priorW = StrokeFont.glyph(for: ch).width
            let minW = (ch == "i" || ch == "l" || ch == "I") ? 0.05 : max(0.12, priorW * 0.35)
            guard unitW >= minW, unitW <= max(1.1, priorW * 1.9) else { return }

            let quality = letterQuality(strokes: comp, xHeight: xHeight)
            guard quality >= 0.5 else { return }

            if store.addGlyph(from: comp,
                              for: ch,
                              baselineY: baselineY,
                              xHeight: xHeight,
                              provenance: .quickCapture,
                              qualityOverride: quality) {
                saved += 1
            }
        }

        let compBounds = components.map { HarvesterGeometry.unionBounds($0) }
        if components.count == chars.count {
            for i in chars.indices {
                let left = i > 0 ? compBounds[i - 1].maxX : nil
                let right = i + 1 < compBounds.count ? compBounds[i + 1].minX : nil
                trySave(components[i], as: chars[i], leftEdge: left, rightEdge: right)
            }
        } else {
            // Semi-cursive fallback: only extract clearly isolated boundary letters
            // whose width matches the edge character's prior cleanly.
            let firstB = compBounds[0]
            let firstPrior = StrokeFont.glyph(for: chars[0]).width
            if compBounds[1].minX - firstB.maxX >= xHeight * 0.06,
               (firstB.width / xHeight) <= max(0.9, firstPrior * 1.5) {
                trySave(components[0], as: chars[0], leftEdge: nil, rightEdge: compBounds[1].minX)
            }
            let lastIdx = components.count - 1
            let lastB = compBounds[lastIdx]
            let lastChar = chars[chars.count - 1]
            let lastPrior = StrokeFont.glyph(for: lastChar).width
            if lastB.minX - compBounds[lastIdx - 1].maxX >= xHeight * 0.06,
               (lastB.width / xHeight) <= max(0.9, lastPrior * 1.5) {
                trySave(components[lastIdx], as: lastChar, leftEdge: compBounds[lastIdx - 1].maxX, rightEdge: nil)
            }
        }
        return saved
    }

    private static func isolatedLetterComponents(
        in wordStrokes: [PKStroke],
        xHeight: CGFloat
    ) -> [[PKStroke]] {
        let sorted = wordStrokes.sorted { $0.renderBounds.minX < $1.renderBounds.minX }
        var components: [[PKStroke]] = []
        var bounds: [CGRect] = []
        let minGap = xHeight * 0.06

        for s in sorted {
            let sb = s.renderBounds
            if let idx = bounds.lastIndex(where: { sb.minX - $0.maxX < minGap }) {
                components[idx].append(s)
                bounds[idx] = bounds[idx].union(sb)
            } else {
                components.append([s])
                bounds.append(sb)
            }
        }
        return components
    }

    private static func letterQuality(strokes: [PKStroke], xHeight: CGFloat) -> CGFloat {
        let b = HarvesterGeometry.unionBounds(strokes)
        let pts = HarvesterGeometry.interpolatedPointCount(of: strokes)
        let hScore = min(1, max(0.45, b.height / max(4, xHeight)))
        let pScore = min(1, max(0, CGFloat(pts) / 14.0))
        return pScore * hScore
    }

    // MARK: Symbol / Math-heavy prompt harvesting (Prompt #3)

    private static func harvestSymbolPrompt(
        lines: [LineContext],
        promptTokens: [String],
        recognizedWords: [InkRecognizer.RecognizedWordBox]?,
        xHeightHint: CGFloat?,
        store: PersonalFontStore
    ) -> HarvestSummary {
        // First group strokes into word-level chunks per line so multi-stroke
        // operators ("+", "=", "?", "!") stay bound to their token, while
        // multi-digit runs ("01234", "56789") and "(x)" split via MathInkParser.
        var chunks: [CandidateGroup] = []
        for line in lines {
            let groups = clusterWordGroups(
                in: line.strokes,
                lineRect: line.rect,
                xHeight: line.estimatedXHeight
            )
            for grp in groups where !grp.isEmpty {
                let bounds = HarvesterGeometry.unionBounds(grp)
                let rec = bestRecognizedText(for: bounds, in: recognizedWords)
                chunks.append(CandidateGroup(
                    lineIndex: line.lineIndex,
                    strokes: grp,
                    bounds: bounds,
                    recognizedText: rec
                ))
            }
        }

        var summary = HarvestSummary()

        // Align chunks to promptTokens via DP when counts differ (e.g. skipped token or stray stroke)
        // instead of blind positional zipping across expected characters.
        let pairs: [(CandidateGroup, String)]
        if chunks.count == promptTokens.count {
            pairs = Array(zip(chunks, promptTokens))
        } else {
            pairs = alignCandidates(chunks, to: promptTokens, lines: lines, allowSymbolTokens: true)
        }
        guard !pairs.isEmpty else { return summary }

        // Compute shared baseline & xHeight per line from baseline-sitting chunks (digits & letters).
        var metricsByLine: [Int: (baselineY: CGFloat, xHeight: CGFloat)] = [:]
        var lineChunks: [Int: [(CandidateGroup, String)]] = [:]
        for pair in pairs {
            lineChunks[pair.0.lineIndex, default: []].append(pair)
        }
        for line in lines {
            let items = lineChunks[line.lineIndex] ?? []
            var digitBottoms: [CGFloat] = []
            var digitHeights: [CGFloat] = []
            for (chunk, token) in items where token.contains(where: { $0.isLetter || $0.isNumber }) {
                let clusters = segmentSymbolChunk(chunk.strokes, expectedCount: token.count, xHeight: line.estimatedXHeight)
                for (cIdx, ch) in token.enumerated() where cIdx < clusters.count && (ch.isNumber || ch.isLetter) {
                    let cb = HarvesterGeometry.unionBounds(clusters[cIdx])
                    digitBottoms.append(cb.maxY)
                    if ch.isNumber || ch.isUppercase {
                        digitHeights.append(cb.height)
                    }
                }
            }
            let xh: CGFloat
            if line.snappedBaseline != nil, let hint = xHeightHint, hint > 4 {
                xh = hint
            } else if let capMed = HarvesterGeometry.median(digitHeights), capMed > 4 {
                xh = min(60, max(6, capMed / max(1.1, HandMetrics.active.ascender)))
            } else {
                xh = xHeightHint ?? line.estimatedXHeight
            }
            let base = line.snappedBaseline ?? HarvesterGeometry.median(digitBottoms) ?? line.estimatedBaseline
            metricsByLine[line.lineIndex] = (base, xh)
        }

        for (chunk, token) in pairs {
            let (baselineY, xHeight) = metricsByLine[chunk.lineIndex]
                ?? (lines[chunk.lineIndex].estimatedBaseline, xHeightHint ?? lines[chunk.lineIndex].estimatedXHeight)
            let tokenChars = Array(token)
            let clusters = segmentSymbolChunk(
                chunk.strokes,
                expectedCount: tokenChars.count,
                xHeight: xHeight
            )
            let count = min(clusters.count, tokenChars.count)
            for i in 0..<count {
                let ch = tokenChars[i]
                let cluster = clusters[i]
                let b = HarvesterGeometry.unionBounds(cluster)
                guard !b.isNull,
                      !(b.width < max(2.5, xHeight * 0.12) && b.height < max(2.5, xHeight * 0.12)) else {
                    continue
                }
                let q = letterQuality(strokes: cluster, xHeight: xHeight)
                guard q >= 0.35 else { continue }
                if store.addGlyph(from: cluster,
                                  for: ch,
                                  baselineY: baselineY,
                                  xHeight: xHeight,
                                  provenance: .quickCapture,
                                  qualityOverride: q) {
                    summary.charsSaved += 1
                }
            }
        }
        return summary
    }

    /// Groups strokes whose horizontal spans overlap (or nearly overlap) regardless
    /// of vertical position, keeping multi-stroke characters (`H`, `i`, `!`, `=`, `+`, `?`)
    /// intact without peeling i-dots as superscripts.
    private static func horizontalSymbolClusters(
        in strokes: [PKStroke],
        xHeight: CGFloat
    ) -> [[PKStroke]] {
        let sorted = strokes.sorted { $0.renderBounds.minX < $1.renderBounds.minX }
        guard !sorted.isEmpty else { return [] }
        let tol = max(1.0, xHeight * 0.04)
        var clusters: [[PKStroke]] = []
        var bounds: [CGRect] = []
        for s in sorted {
            let sb = s.renderBounds
            if let last = bounds.last,
               sb.minX <= last.maxX + tol && sb.maxX >= last.minX - tol {
                clusters[clusters.count - 1].append(s)
                bounds[bounds.count - 1] = last.union(sb)
            } else {
                clusters.append([s])
                bounds.append(sb)
            }
        }
        return clusters
    }

    /// Segments a symbol chunk via horizontal-overlap clustering, keeping
    /// single-symbol multi-stroke operators ("+", "=", "?", "!") and dotted
    /// characters ("Hi!") intact while ensuring multi-character runs
    /// ("01234", "(x)", "Hi!") match `expectedCount`.
    private static func segmentSymbolChunk(
        _ strokes: [PKStroke],
        expectedCount: Int,
        xHeight: CGFloat
    ) -> [[PKStroke]] {
        if expectedCount <= 1 {
            return strokes.isEmpty ? [] : [strokes]
        }
        var clusters = horizontalSymbolClusters(in: strokes, xHeight: xHeight)
        // If adjacent digits/parens touched within tolerance, split at largest
        // non-crossing pen-lift gap until expectedCount is reached.
        while clusters.count < expectedCount {
            guard let splitIdx = clusters.indices
                .filter({ clusters[$0].count >= 2 })
                .max(by: {
                    HarvesterGeometry.unionBounds(clusters[$0]).width < HarvesterGeometry.unionBounds(clusters[$1]).width
                }) else { break }
            let target = clusters[splitIdx].sorted { $0.renderBounds.minX < $1.renderBounds.minX }
            var bestCut: Int?
            var bestGap = -CGFloat.greatestFiniteMagnitude
            for k in 1..<target.count {
                let leftMax = target[0..<k].map(\.renderBounds.maxX).max() ?? 0
                let rightMin = target[k...].map(\.renderBounds.minX).min() ?? 0
                let gap = rightMin - leftMax
                if gap > bestGap && gap >= -xHeight * 0.04 {
                    bestGap = gap
                    bestCut = k
                }
            }
            guard let cut = bestCut else { break }
            let left = Array(target[0..<cut])
            let right = Array(target[cut...])
            clusters.replaceSubrange(splitIdx...splitIdx, with: [left, right])
        }
        // If MathInkParser split a multi-stroke letter (e.g. wide H), merge closest pair.
        while clusters.count > expectedCount && clusters.count >= 2 {
            var bestMerge = 0
            var smallestGap = CGFloat.greatestFiniteMagnitude
            for k in 0..<(clusters.count - 1) {
                let a = HarvesterGeometry.unionBounds(clusters[k])
                let b = HarvesterGeometry.unionBounds(clusters[k + 1])
                let gap = b.minX - a.maxX
                if gap < smallestGap {
                    smallestGap = gap
                    bestMerge = k
                }
            }
            let merged = clusters[bestMerge] + clusters[bestMerge + 1]
            clusters.replaceSubrange(bestMerge...(bestMerge + 1), with: [merged])
        }
        return clusters
    }
}

// MARK: - Passive Canvas Handwriting Harvester

@MainActor
enum CanvasHandwritingHarvester {

    private static let maxCachedFingerprints = 500
    private static let defaultHandKey = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    private static let allowedPassivePunctuation: Set<Character> = Set(".,!?':;-()")

    private struct RingCache {
        var order: [StrokeFingerprint] = []
        var set: Set<StrokeFingerprint> = []

        mutating func insert(_ fp: StrokeFingerprint) {
            guard set.insert(fp).inserted else { return }
            order.append(fp)
            while order.count > maxCachedFingerprints {
                let evicted = order.removeFirst()
                set.remove(evicted)
            }
        }
    }

    private static var cachesByHand: [UUID: RingCache] = [:]

    private static var activeHandID: UUID {
        HandProfiles.shared.active?.id ?? defaultHandKey
    }

    static func resetDeduplicationCache() {
        cachesByHand.removeAll()
    }

    /// Filters out previously harvested strokes, excluded strokes (e.g. Penpal
    /// baked replies, snapped shapes, imported/loaded strokes), and non-handwriting
    /// geometry (rules, boxes/enclosures, scribbles, oversized doodles > 90pt or isolated specks < 6pt).
    static func filterUnharvested(
        _ strokes: [PKStroke],
        excluding: Set<StrokeFingerprint>
    ) -> [PKStroke] {
        let cache = cachesByHand[activeHandID]?.set ?? []
        let bodyBounds = strokes
            .map(\.renderBounds)
            .filter { $0.height >= 6 && $0.height <= 90 }

        return strokes.filter { stroke in
            let fp = StrokeFingerprint(stroke: stroke)
            guard !excluding.contains(fp), !cache.contains(fp) else { return false }
            let b = stroke.renderBounds
            guard b.minX.isFinite, b.minY.isFinite,
                  b.width.isFinite, b.height.isFinite,
                  b.width > 0.5 || b.height > 0.5 else { return false }
            guard !isNonHandwritingStroke(stroke, nearbyBodyBounds: bodyBounds) else { return false }
            return true
        }
    }

    static func harvestIfEligible(
        userStrokes: [PKStroke],
        traits: UITraitCollection? = nil,
        store: PersonalFontStore? = nil
    ) async -> HarvestSummary {
        let store = store ?? PersonalFontStore.shared
        let filtered = filterUnharvested(userStrokes, excluding: [])
        guard !filtered.isEmpty else { return HarvestSummary() }
        let startHandID = activeHandID
        let recognized = await InkRecognizer.recognizeWords(strokes: filtered, traits: traits)
        guard !Task.isCancelled, activeHandID == startHandID, !recognized.isEmpty else {
            return HarvestSummary()
        }
        return harvestRecognizedWords(recognized, from: filtered, store: store)
    }

    /// Deterministic synchronous harvesting entry point given Vision word boxes.
    static func harvestRecognizedWords(
        _ words: [InkRecognizer.RecognizedWordBox],
        from userStrokes: [PKStroke],
        store: PersonalFontStore? = nil
    ) -> HarvestSummary {
        let store = store ?? PersonalFontStore.shared
        let eligibleStrokes = filterUnharvested(userStrokes, excluding: [])
        guard !eligibleStrokes.isEmpty, !words.isEmpty else { return HarvestSummary() }

        let strokeEntries = eligibleStrokes.map { (stroke: $0, fp: StrokeFingerprint(stroke: $0), bounds: $0.renderBounds) }
        var usedFingerprints = Set<StrokeFingerprint>()

        struct AssignedBox {
            var box: InkRecognizer.RecognizedWordBox
            var cleanText: String
            var isWord: Bool
            var strokes: [PKStroke]
            var fingerprints: [StrokeFingerprint]
            var inkBounds: CGRect
        }

        // Group incoming Vision boxes by visual line.
        let sortedBoxes = words.sorted {
            if $0.lineIndex != $1.lineIndex { return $0.lineIndex < $1.lineIndex }
            return $0.canvasRect.minX < $1.canvasRect.minX
        }
        var lineBuckets: [[InkRecognizer.RecognizedWordBox]] = []
        for box in sortedBoxes {
            if let idx = lineBuckets.firstIndex(where: { bucket in
                guard let first = bucket.first else { return false }
                return first.lineIndex == box.lineIndex
                    || abs(first.canvasRect.midY - box.canvasRect.midY)
                        < max(first.canvasRect.height, box.canvasRect.height) * 0.48
            }) {
                lineBuckets[idx].append(box)
            } else {
                lineBuckets.append([box])
            }
        }

        var summary = HarvestSummary()
        var handCache = cachesByHand[activeHandID] ?? RingCache()

        for bucket in lineBuckets {
            var assignedOnLine: [AssignedBox] = []

            for box in bucket {
                guard box.confidence >= 0.78 else { continue }
                let trimmed = box.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }

                let isWord: Bool
                let cleanText: String
                let trailingPunctuation: Character?
                if trimmed.count >= 2 && trimmed.count <= 18 && trimmed.allSatisfy(\.isLetter) {
                    isWord = true
                    cleanText = trimmed
                    trailingPunctuation = nil
                } else if let last = trimmed.last,
                          ".,!?;:".contains(last),
                          trimmed.dropLast().count >= 2,
                          trimmed.dropLast().count <= 18,
                          trimmed.dropLast().allSatisfy(\.isLetter) {
                    isWord = true
                    cleanText = String(trimmed.dropLast())
                    trailingPunctuation = last
                } else if trimmed.count == 1, let ch = trimmed.first,
                          ch.isNumber || allowedPassivePunctuation.contains(ch) {
                    isWord = false
                    cleanText = trimmed
                    trailingPunctuation = nil
                } else {
                    continue
                }

                // Assign strokes with >= 70% bounding overlap + horizontal center inside box.
                let rect = box.canvasRect
                let yExpanded = rect.insetBy(dx: 0, dy: -max(4, rect.height * 0.28))
                var matchedStrokes: [PKStroke] = []
                var matchedFPs: [StrokeFingerprint] = []

                for entry in strokeEntries {
                    guard !usedFingerprints.contains(entry.fp) else { continue }
                    let sb = entry.bounds
                    guard sb.midX >= rect.minX && sb.midX <= rect.maxX else { continue }

                    let xOverlap = max(0, min(sb.maxX, rect.maxX) - max(sb.minX, rect.minX))
                    let xRatio = sb.width > 0.5 ? (xOverlap / sb.width) : (sb.midX >= rect.minX && sb.midX <= rect.maxX ? 1 : 0)

                    let yOverlap = max(0, min(sb.maxY, yExpanded.maxY) - max(sb.minY, yExpanded.minY))
                    let yRatio = sb.height > 0.5 ? (yOverlap / sb.height) : ((sb.midY >= yExpanded.minY && sb.midY <= yExpanded.maxY) ? 1 : 0)

                    guard xRatio >= 0.70 && yRatio >= 0.70 else { continue }
                    matchedStrokes.append(entry.stroke)
                    matchedFPs.append(entry.fp)
                }

                if let punct = trailingPunctuation {
                    // Peel trailing 1- or 2-stroke punctuation cleanly; reject the
                    // word box if any punctuation stroke would remain in the word.
                    let sortedPairs = zip(matchedStrokes, matchedFPs)
                        .sorted { $0.0.renderBounds.minX < $1.0.renderBounds.minX }
                    var peeled = false
                    if "!?:;".contains(punct), sortedPairs.count >= 3 {
                        let p2 = sortedPairs[sortedPairs.count - 2]
                        let p1 = sortedPairs[sortedPairs.count - 1]
                        let b2 = p2.0.renderBounds
                        let b1 = p1.0.renderBounds
                        let punctUnion = b2.union(b1)
                        let bodyPairs = Array(sortedPairs.dropLast(2))
                        let bodyMaxX = bodyPairs.map { $0.0.renderBounds.maxX }.max() ?? 0
                        let xPaired = b1.minX <= b2.maxX + rect.height * 0.22
                            && b2.minX <= b1.maxX + rect.height * 0.22
                        if xPaired,
                           punctUnion.width < rect.height * 0.55,
                           punctUnion.minX >= bodyMaxX - 1 {
                            matchedStrokes = bodyPairs.map(\.0)
                            matchedFPs = bodyPairs.map(\.1)
                            usedFingerprints.insert(p2.1)
                            usedFingerprints.insert(p1.1)
                            peeled = true
                        }
                    }
                    if !peeled, ".,!?".contains(punct), sortedPairs.count >= 2,
                       let lastPair = sortedPairs.last {
                        let lb = lastPair.0.renderBounds
                        let bodyPairs = Array(sortedPairs.dropLast())
                        let bodyMaxX = bodyPairs.map { $0.0.renderBounds.maxX }.max() ?? 0
                        let heightValid = (punct == "." || punct == ",")
                            ? (lb.height < rect.height * 0.55)
                            : (lb.height >= rect.height * 0.45)
                        if heightValid,
                           lb.width < rect.height * 0.55,
                           lb.minX >= bodyMaxX - 1 {
                            matchedStrokes = bodyPairs.map(\.0)
                            matchedFPs = bodyPairs.map(\.1)
                            usedFingerprints.insert(lastPair.1)
                            peeled = true
                        }
                    }
                    if !peeled { continue }
                }

                guard !matchedStrokes.isEmpty, matchedStrokes.count <= 45 else { continue }
                let inkBounds = HarvesterGeometry.unionBounds(matchedStrokes)
                guard !inkBounds.isNull,
                      inkBounds.height >= 6,
                      inkBounds.height <= 90 else { continue }

                for fp in matchedFPs { usedFingerprints.insert(fp) }
                assignedOnLine.append(AssignedBox(
                    box: box,
                    cleanText: cleanText,
                    isWord: isWord,
                    strokes: matchedStrokes,
                    fingerprints: matchedFPs,
                    inkBounds: inkBounds
                ))
            }

            let wordItems = assignedOnLine.filter(\.isWord)
            // Line-level metric estimation requires >= 2 words OR at least 1 word >= 4 letters.
            let hasLineMetricSupport = wordItems.count >= 2
                || wordItems.contains(where: { $0.cleanText.count >= 4 })
            guard hasLineMetricSupport else { continue }

            let fallbackRect = wordItems.reduce(CGRect.null) { $0.union($1.inkBounds) }
            let metrics = HarvesterGeometry.refineProseLineMetrics(
                matchedWords: wordItems.map { ($0.cleanText, $0.strokes) },
                fallbackRect: fallbackRect,
                snappedBaseline: nil,
                xHeightHint: nil
            )
            let lineBaselineY = metrics.baselineY
            let lineXHeight = metrics.xHeight
            guard lineXHeight >= 6, lineXHeight <= 54 else { continue }

            for item in assignedOnLine {
                if item.isWord {
                    // Width-prior sanity check (0.45...1.65x expected width).
                    let expectedW = HarvesterGeometry.expectedUnitWidth(of: item.cleanText)
                    let actualW = item.inkBounds.width / lineXHeight
                    let ratio = actualW / max(0.2, expectedW)
                    guard ratio >= 0.45 && ratio <= 1.65 else { continue }

                    let fragsBefore = FragmentBank.shared.fragmentCount
                    let saved = store.addWord(
                        from: item.strokes,
                        for: item.cleanText,
                        baselineY: lineBaselineY,
                        xHeight: lineXHeight,
                        provenance: .passiveCanvas,
                        qualityOverride: nil
                    )
                    if saved {
                        summary.wordsSaved += 1
                        summary.fragmentsAdded += max(0, FragmentBank.shared.fragmentCount - fragsBefore)
                        if let stored = store.variants(forWord: item.cleanText).last {
                            summary.connectorsAdded += HarvesterGeometry.countConnectors(
                                word: item.cleanText,
                                glyph: stored
                            )
                        }
                    }
                    for fp in item.fingerprints { handCache.insert(fp) }
                } else if let ch = item.cleanText.first {
                    let expectedW = max(0.15, StrokeFont.glyph(for: ch).width)
                    let actualW = item.inkBounds.width / lineXHeight
                    let ratio = actualW / expectedW
                    guard ratio >= 0.35 && ratio <= 2.0 else { continue }

                    if store.addGlyph(
                        from: item.strokes,
                        for: ch,
                        baselineY: lineBaselineY,
                        xHeight: lineXHeight,
                        provenance: .passiveCanvas,
                        qualityOverride: nil
                    ) {
                        summary.charsSaved += 1
                    }
                    for fp in item.fingerprints { handCache.insert(fp) }
                }
            }
        }

        cachesByHand[activeHandID] = handCache
        return summary
    }

    // MARK: Non-handwriting geometric filters

    private static func isNonHandwritingStroke(
        _ stroke: PKStroke,
        nearbyBodyBounds: [CGRect]
    ) -> Bool {
        let b = stroke.renderBounds
        // Reject oversized doodles (> 90pt tall).
        if b.height > 90 { return true }
        // Reject isolated tiny specks (< 6pt) that aren't dots near body ink.
        if b.width < 6 && b.height < 6 {
            let nearBody = nearbyBodyBounds.contains { body in
                abs(body.midX - b.midX) < max(36, body.width)
                    && abs(body.midY - b.midY) < 42
            }
            if !nearBody { return true }
        }

        let tx = stroke.transform
        let pts = stroke.path.interpolatedPoints(by: .distance(4)).map {
            $0.location.applying(tx)
        }
        guard pts.count >= 3 else { return false }

        // Straight horizontal or vertical rule lines.
        if b.width > 60 && b.height < max(14, b.width * 0.14) {
            let dx = abs((pts.last?.x ?? 0) - (pts.first?.x ?? 0))
            if dx > b.width * 0.8 { return true }
        }
        if b.height > 60 && b.width < max(14, b.height * 0.14) {
            let dy = abs((pts.last?.y ?? 0) - (pts.first?.y ?? 0))
            if dy > b.height * 0.8 { return true }
        }

        // Closed enclosure / box around notes.
        if b.width > 56 && b.height > 26 && isEnclosure(pts: pts, bounds: b) {
            return true
        }

        // Dense zig-zag scribble.
        if b.width >= 10 && b.height >= 10 && b.width <= 360 && b.height <= 220 && isScribble(pts: pts, bounds: b) {
            return true
        }

        return false
    }

    private static func isEnclosure(pts: [CGPoint], bounds b: CGRect) -> Bool {
        guard pts.count >= 10, let first = pts.first, let last = pts.last else { return false }
        var length: CGFloat = 0
        for i in 1..<pts.count {
            length += hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y)
        }
        let perimeter = 2 * (b.width + b.height)
        guard length > perimeter * 0.5 && length < perimeter * 2.2 else { return false }
        let gap = hypot(first.x - last.x, first.y - last.y)
        guard gap < max(48, length * 0.28) else { return false }

        var area2: CGFloat = 0
        for i in 0..<pts.count {
            let p = pts[i], q = pts[(i + 1) % pts.count]
            area2 += p.x * q.y - q.x * p.y
        }
        let area = abs(area2) / 2
        return area > b.width * b.height * 0.30 && area > length * length * 0.035
    }

    private static func isScribble(pts: [CGPoint], bounds b: CGRect) -> Bool {
        guard pts.count >= 12 else { return false }
        var length: CGFloat = 0
        for i in 1..<pts.count {
            length += hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y)
        }
        let diag = hypot(b.width, b.height)
        guard diag > 12, length >= diag * 2.55 else { return false }

        let stepThreshold = max(3.5, min(b.width, b.height) * 0.14)
        func reversals(along values: [CGFloat]) -> Int {
            var count = 0
            var dir = 0
            var anchor = values[0]
            for v in values.dropFirst() {
                let delta = v - anchor
                if abs(delta) < stepThreshold { continue }
                let newDir = delta > 0 ? 1 : -1
                if dir != 0 && newDir != dir { count += 1 }
                dir = newDir
                anchor = v
            }
            return count
        }
        let xRev = reversals(along: pts.map(\.x))
        let yRev = reversals(along: pts.map(\.y))
        guard ((xRev >= 4 && yRev >= 4) || yRev >= 8 || xRev >= 8) && length >= diag * 2.8 else {
            return false
        }

        var area2: CGFloat = 0
        for i in 0..<pts.count {
            let p = pts[i], q = pts[(i + 1) % pts.count]
            area2 += p.x * q.y - q.x * p.y
        }
        let enclosedArea = abs(area2) / 2
        return enclosedArea <= length * length * 0.045
    }
}
