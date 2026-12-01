//
//  MathInkParser.swift
//  penpal
//
//  Reads handwritten MATH from strokes — not by asking a cloud model, but by:
//
//   1. Segmenting the ink into symbol clusters by geometry.
//   2. Classifying OPERATORS from stroke shape alone — a "/" is a straight
//      diagonal, "=" is two stacked bars, "+" is a cross, "^" is a caret.
//   3. Detecting SUPERSCRIPTS by layout — a smaller raised cluster after a
//      base (x², 2¹⁰) becomes "^" + exponent, the way Apple Notes does.
//   4. Matching remaining clusters against the user's trained math glyphs
//      (Teach it your hand → Math). Falls back to Apple Vision only on
//      digit runs when personal samples aren't enough.
//   5. Re-assembling the expression left to right, and detecting vertical
//      fractions (numerator / bar / denominator) as (a)/(b).
//
//  The result is offered as the top candidate to the calculator; plain
//  Vision sentence readings stay as fallbacks. Anything this parser can't
//  represent aborts rather than guessing — silently dropping a "^" would
//  turn 2^10 into a confidently wrong 210.
//
//  NOTE: PKStroke is a struct, so strokes are tracked by INDEX throughout.
//

import UIKit
import PencilKit

enum MathInkParser {

    // MARK: - Public

    @MainActor
    static func parse(strokes: [PKStroke], traits: UITraitCollection? = nil) async -> String? {
        let usable = strokes.filter { $0.renderBounds.width > 0.5 || $0.renderBounds.height > 0.5 }
        guard usable.count >= 2, usable.count <= 80 else { return nil }
        let unit = symbolUnit(usable)
        guard unit > 4 else { return nil }

        // Vertical fraction? A wide bar with ink above AND below it.
        if let stacked = await parseVerticalFraction(usable, unit: unit, traits: traits) {
            return stacked
        }
        // Square-root radical? A check-mark stroke with a roof covering strokes inside.
        if let radical = await parseRadical(usable, unit: unit, traits: traits) {
            return radical
        }
        return await parseInline(usable, unit: unit, traits: traits, requireOperator: true)
    }

    /// Left-to-right symbol clusters (same segmentation the parser uses).
    /// Used by correction→auto-train to align edited text to ink.
    static func symbolClusters(in strokes: [PKStroke]) -> [[PKStroke]] {
        let usable = strokes.filter { $0.renderBounds.width > 0.5 || $0.renderBounds.height > 0.5 }
        guard !usable.isEmpty else { return [] }
        let unit = symbolUnit(usable)
        guard unit > 2 else { return usable.map { [$0] } }
        var groups = cluster(usable, unit: unit)
        groups = splitOutEquals(groups, in: usable, unit: unit)
        groups = splitOutSlashes(groups, in: usable, unit: unit)
        groups = splitOutSuperscripts(groups, in: usable, unit: unit)
        return groups.map { idxs in idxs.map { usable[$0] } }
    }

    /// True when stroke geometry looks like a TRAILING "=" (two stacked bars at the end of the line).
    /// Used to start the math highlight even if OCR dropped the equals mark.
    /// Internal formulas (e.g. "F = ma", "x = 5") do NOT count as equals asks because there is
    /// substantial stroke content to the right of the equals sign.
    static func looksLikeEqualsAsk(_ strokes: [PKStroke]) -> Bool {
        isTrailingEquals(strokes)
    }

    /// Checks if the equals symbol is trailing (the rightmost cluster with no significant symbol after it).
    static func isTrailingEquals(_ strokes: [PKStroke]) -> Bool {
        let usable = strokes.filter { $0.renderBounds.width > 0.5 || $0.renderBounds.height > 0.5 }
        guard usable.count >= 2 else { return false }
        let unit = symbolUnit(usable)
        guard unit > 4 else { return false }
        let groups = splitOutEquals(cluster(usable, unit: unit), in: usable, unit: unit)
        guard let equalsIdx = groups.indices.last(where: {
            operatorSymbol(for: groups[$0], in: usable, unit: unit) == "="
        }) else { return false }

        // Must be at or very near the rightmost end of the stroke cluster sequence.
        let remaining = groups[(equalsIdx + 1)...]
        if remaining.isEmpty { return true }

        // If there are clusters after the '=', ensure they are only minor stray dots or noise,
        // NOT a full symbol or letter (like 'm' or 'a' in 'F = ma').
        for r in remaining {
            let rBounds = bounds(of: r, in: usable)
            if rBounds.height > unit * 0.4 || rBounds.width > unit * 0.35 {
                return false
            }
        }
        return true
    }

    /// True when a two-stroke cluster matches a geometric "=" sign.
    static func isEqualsCluster(_ cluster: [PKStroke], unit: CGFloat) -> Bool {
        guard cluster.count == 2, unit > 2 else { return false }
        return operatorSymbol(for: [0, 1], in: cluster, unit: unit) == "="
    }

    /// Classifies an isolated stroke cluster into a geometric operator (`=`, `+`,
    /// `*`, `/`, `-`, `^`, `.`) when its stroke geometry is unambiguous.
    static func classifyOperator(_ cluster: [PKStroke], unit: CGFloat) -> String? {
        guard !cluster.isEmpty, unit > 2 else { return nil }
        let indices = Array(cluster.indices)
        return operatorSymbol(for: indices, in: cluster, unit: unit)
    }

    /// Layout test used by unit tests — is `cur` a superscript of `base`?
    static func isSuperscriptRect(_ cur: CGRect, relativeTo base: CGRect,
                                  unit: CGFloat) -> Bool {
        guard unit > 1, !cur.isNull, !base.isNull else { return false }
        // Screen y grows downward: superscript sits higher (smaller y).
        let raised = cur.midY < base.midY - unit * 0.18
            && cur.maxY < base.maxY - unit * 0.18
        let compact = cur.height <= max(base.height * 0.9, unit * 0.85)
        let beside = cur.minX < base.maxX + unit * 0.9
            && cur.minX > base.minX - unit * 0.15
        return raised && compact && beside
    }

    /// Top and bottom bar rects of a trailing geometric "=" — for the living
    /// equals animation. Nil when geometry doesn't see stacked bars, or when the "="
    /// is in the middle of a formula (e.g. "F = ma").
    static func equalsBarRects(in strokes: [PKStroke]) -> (top: CGRect, bottom: CGRect)? {
        let usable = strokes.filter { $0.renderBounds.width > 0.5 || $0.renderBounds.height > 0.5 }
        guard usable.count >= 2 else { return nil }
        let unit = symbolUnit(usable)
        guard unit > 4 else { return nil }
        let groups = splitOutEquals(cluster(usable, unit: unit), in: usable, unit: unit)
        guard let equalsIdx = groups.indices.last(where: {
            operatorSymbol(for: groups[$0], in: usable, unit: unit) == "="
        }) else { return nil }

        let remaining = groups[(equalsIdx + 1)...]
        for r in remaining {
            let rBounds = bounds(of: r, in: usable)
            if rBounds.height > unit * 0.4 || rBounds.width > unit * 0.35 {
                return nil
            }
        }

        let group = groups[equalsIdx]
        guard group.count == 2 else { return nil }
        let a = usable[group[0]].renderBounds
        let b = usable[group[1]].renderBounds
        return a.midY < b.midY ? (a, b) : (b, a)
    }

    /// Hairline relationships: base↔superscript and numerator↔denominator.
    /// Points are in stroke/canvas space for filament overlays.
    static func structureLinks(in strokes: [PKStroke]) -> [(CGPoint, CGPoint)] {
        let usable = strokes.filter { $0.renderBounds.width > 0.5 || $0.renderBounds.height > 0.5 }
        guard usable.count >= 2 else { return [] }
        let unit = symbolUnit(usable)
        guard unit > 4 else { return [] }

        var links: [(CGPoint, CGPoint)] = []
        let clusters = symbolClusters(in: usable)
        let rects = clusters.map { group in
            group.reduce(CGRect.null) { $0.union($1.renderBounds) }
        }

        for i in 1..<rects.count {
            let prev = rects[i - 1], cur = rects[i]
            if isSuperscriptRect(cur, relativeTo: prev, unit: unit) {
                links.append((CGPoint(x: prev.maxX - prev.width * 0.15, y: prev.midY),
                              CGPoint(x: cur.minX + cur.width * 0.2, y: cur.midY)))
            }
        }

        // Vertical fraction: wide bar with ink above and below.
        if let barIndex = usable.indices.first(where: { i in
            let b = usable[i].renderBounds
            return isHorizontalBar(usable[i], unit: unit)
                && b.width > max(unit * 1.4, usable.reduce(CGRect.null) {
                    $0.union($1.renderBounds)
                }.width * 0.35)
        }) {
            let bar = usable[barIndex].renderBounds
            let margin = unit * 0.4
            var above = CGRect.null, below = CGRect.null
            for i in usable.indices where i != barIndex {
                let r = usable[i].renderBounds
                let spans = r.midX > bar.minX - margin && r.midX < bar.maxX + margin
                guard spans else { continue }
                if r.midY < bar.minY { above = above.union(r) }
                else if r.midY > bar.maxY { below = below.union(r) }
            }
            if !above.isNull, !below.isNull {
                links.append((CGPoint(x: above.midX, y: above.maxY),
                              CGPoint(x: bar.midX, y: bar.midY)))
                links.append((CGPoint(x: bar.midX, y: bar.midY),
                              CGPoint(x: below.midX, y: below.minY)))
            }
        }
        return links
    }

    /// 0…1 intensity of the "=" ask — Pencil force when available, else stroke
    /// width as a stand-in. Hard presses drive "show work" ghost steps.
    static func equalsAskIntensity(in strokes: [PKStroke]) -> CGFloat {
        let usable = strokes.filter { $0.renderBounds.width > 0.5 || $0.renderBounds.height > 0.5 }
        guard usable.count >= 2 else { return 0.35 }
        let unit = symbolUnit(usable)
        guard unit > 4 else { return 0.35 }
        let groups = splitOutEquals(cluster(usable, unit: unit), in: usable, unit: unit)
        let equalsGroup = groups.last(where: {
            operatorSymbol(for: $0, in: usable, unit: unit) == "="
        }) ?? groups.suffix(1).flatMap { $0 }

        var forces: [CGFloat] = []
        var widths: [CGFloat] = []
        for idx in equalsGroup {
            for p in usable[idx].path.interpolatedPoints(by: .distance(1.5)) {
                forces.append(p.force)
                widths.append(p.size.width)
            }
        }
        guard !forces.isEmpty else { return 0.35 }

        let maxF = forces.max() ?? 0
        let minF = forces.min() ?? 0
        let meanF = forces.reduce(0, +) / CGFloat(forces.count)
        // Unsupported force is often 0 or a flat 1 — fall back to width.
        let forceUseful = maxF > 0.05 && (maxF - minF) > 0.04
        if forceUseful {
            return min(1, max(0, meanF * 0.65 + maxF * 0.35))
        }
        let meanW = widths.reduce(0, +) / CGFloat(widths.count)
        // Typical pencil widths land ~2–6; map into 0…1.
        return min(1, max(0, (meanW - 1.2) / 5.0))
    }

    // MARK: - Inline expressions (everything on one baseline)

    @MainActor
    private static func parseInline(_ strokes: [PKStroke], unit: CGFloat,
                                    traits: UITraitCollection?,
                                    requireOperator: Bool) async -> String? {
        var groups = cluster(strokes, unit: unit)
        groups = splitOutEquals(groups, in: strokes, unit: unit)
        groups = splitOutSlashes(groups, in: strokes, unit: unit)
        groups = splitOutSuperscripts(groups, in: strokes, unit: unit)
        guard !groups.isEmpty, groups.count <= 40 else { return nil }

        var out = ""
        var sawOperator = false
        var sawDigit = false
        var pendingGroups: [[Int]] = []
        /// Last base symbol bounds — superscripts are measured against this.
        var lastBaseBounds: CGRect?
        /// After "^" (caret or first superscript), keep collecting raised digits.
        var inExponent = false

        func flushPending() async -> Bool {
            guard !pendingGroups.isEmpty else { return true }
            let batch = pendingGroups
            pendingGroups.removeAll()

            if let personal = MathGlyphMatcher.matchDigitRun(groups: batch, in: strokes,
                                                             unit: unit) {
                if personal.contains(where: \.isNumber) { sawDigit = true }
                out += personal
                return true
            }

            let runStrokes = batch.flatMap { group in group.map { strokes[$0] } }
            guard let text = await recognizeRun(runStrokes, traits: traits) else { return false }
            if text.contains(where: \.isNumber) { sawDigit = true }
            out += text
            return true
        }

        func noteBase(_ group: [Int]) {
            lastBaseBounds = bounds(of: group, in: strokes)
            inExponent = false
        }

        for group in groups {
            let gBounds = bounds(of: group, in: strokes)

            // Raised cluster after a base → power: x² / 2¹⁰ → insert "^".
            if let base = lastBaseBounds,
               isSuperscriptRect(gBounds, relativeTo: base, unit: unit) {
                guard await flushPending() else { return nil }
                if !inExponent {
                    out += "^"
                    sawOperator = true
                    inExponent = true
                }
                pendingGroups.append(group)
                continue
            }

            if let symbol = operatorSymbol(for: group, in: strokes, unit: unit) {
                guard await flushPending() else { return nil }
                if symbol != "=" { sawOperator = true }
                out += symbol
                if symbol == "^" {
                    inExponent = true
                } else if symbol == "=" || symbol == "+" || symbol == "-"
                            || symbol == "*" || symbol == "/" {
                    lastBaseBounds = gBounds
                    inExponent = false
                } else {
                    noteBase(group)
                }
                continue
            }

            // Personal glyph match — digits, ^, !, √, ×, x, y, etc.
            let clusterStrokes = group.map { strokes[$0] }
            if let ch = MathGlyphMatcher.matchSymbol(strokes: clusterStrokes, unit: unit) {
                let token = MathGlyphMatcher.ascii(for: ch)
                if token == "^" {
                    guard await flushPending() else { return nil }
                    out += "^"
                    sawOperator = true
                    inExponent = true
                    continue
                }
                if MathGlyphMatcher.isNumericToken(token) {
                    if let last = pendingGroups.last {
                        let gap = gBounds.minX - bounds(of: last, in: strokes).maxX
                        if gap > unit * 0.75 {
                            guard await flushPending() else { return nil }
                        }
                    }
                    pendingGroups.append(group)
                    if !inExponent { lastBaseBounds = gBounds }
                    continue
                }
                guard await flushPending() else { return nil }
                if token.contains(where: \.isNumber) { sawDigit = true }
                if token != "=" { sawOperator = true }
                out += token
                noteBase(group)
                continue
            }

            // Vision digit run.
            if inExponent {
                pendingGroups.append(group)
                continue
            }
            if let last = pendingGroups.last {
                let gap = gBounds.minX - bounds(of: last, in: strokes).maxX
                if gap > unit * 0.75 {
                    guard await flushPending() else { return nil }
                }
            }
            pendingGroups.append(group)
            lastBaseBounds = gBounds
        }
        guard await flushPending() else { return nil }

        let cleaned = out.trimmingCharacters(in: .whitespaces)
        guard sawDigit, cleaned.count >= 2 else { return nil }
        if requireOperator && !sawOperator { return nil }
        return cleaned
    }

    // MARK: - Clustering (indices into the stroke array)

    private static func symbolUnit(_ strokes: [PKStroke]) -> CGFloat {
        let heights = strokes.map { $0.renderBounds.height }.filter { $0 > 2 }.sorted()
        guard !heights.isEmpty else { return 0 }
        let h = heights[min(heights.count - 1, Int(Double(heights.count) * 0.7))]
        if h <= 5 && strokes.count >= 2 {
            let total = strokes.reduce(CGRect.null) { $0.union($1.renderBounds) }
            if total.height > 6 { return total.height }
        }
        return h
    }

    private static func bounds(of group: [Int], in strokes: [PKStroke]) -> CGRect {
        group.reduce(CGRect.null) { $0.union(strokes[$1].renderBounds) }
    }

    private static func cluster(_ strokes: [PKStroke], unit: CGFloat) -> [[Int]] {
        let order = strokes.indices.sorted {
            strokes[$0].renderBounds.minX < strokes[$1].renderBounds.minX
        }
        var groups: [[Int]] = []
        var groupBounds: [CGRect] = []
        let gapLimit = unit * 0.22

        for index in order {
            let b = strokes[index].renderBounds
            if let last = groupBounds.last {
                let overlap = min(last.maxX, b.maxX) - max(last.minX, b.minX)
                let gap = b.minX - last.maxX
                if overlap > min(last.width, b.width) * 0.35 || gap < gapLimit {
                    groups[groups.count - 1].append(index)
                    groupBounds[groupBounds.count - 1] = last.union(b)
                    continue
                }
            }
            groups.append([index])
            groupBounds.append(b)
        }
        return groups
    }

    /// Peel a tightly written "=" pair off an adjacent symbol without breaking
    /// letters or digits containing horizontal bars (like E, F, 5, 2, 7).
    private static func splitOutEquals(_ groups: [[Int]], in strokes: [PKStroke],
                                       unit: CGFloat) -> [[Int]] {
        var out: [[Int]] = []
        for group in groups {
            guard group.count > 2 else {
                out.append(group)
                continue
            }
            let hBars = group.filter { isHorizontalBar(strokes[$0], unit: unit) }
            guard hBars.count >= 2 else {
                out.append(group)
                continue
            }
            var splitApplied = false
            for i in stride(from: hBars.count - 1, through: 1, by: -1) {
                for j in stride(from: i - 1, through: 0, by: -1) {
                    let b1 = hBars[j], b2 = hBars[i]
                    let r1 = strokes[b1].renderBounds
                    let r2 = strokes[b2].renderBounds
                    let dy = abs(r1.midY - r2.midY)
                    let minW = min(r1.width, r2.width)
                    let maxW = max(r1.width, r2.width)
                    let overlapX = min(r1.maxX, r2.maxX) - max(r1.minX, r2.minX)
                    guard dy > unit * 0.12, dy < unit * 0.95,
                          maxW > 0, minW > maxW * 0.45,
                          overlapX > minW * 0.5 else { continue }

                    let barSet: Set<Int> = [b1, b2]
                    let others = group.filter { !barSet.contains($0) }
                    guard !others.isEmpty else { continue }
                    let barsRect = r1.union(r2)
                    let left = others.filter { strokes[$0].renderBounds.midX < barsRect.midX }
                    let right = others.filter { strokes[$0].renderBounds.midX >= barsRect.midX }

                    let leftClear = left.isEmpty || bounds(of: left, in: strokes).maxX <= barsRect.minX + unit * 0.12
                    let rightClear = right.isEmpty || bounds(of: right, in: strokes).minX >= barsRect.maxX - unit * 0.12
                    guard leftClear && rightClear else { continue }

                    if !left.isEmpty { out.append(left) }
                    out.append([b1, b2])
                    if !right.isEmpty { out.append(right) }
                    splitApplied = true
                    break
                }
                if splitApplied { break }
            }
            if !splitApplied { out.append(group) }
        }
        return out
    }

    private static func splitOutSlashes(_ groups: [[Int]], in strokes: [PKStroke],
                                        unit: CGFloat) -> [[Int]] {
        var out: [[Int]] = []
        for group in groups {
            guard group.count > 1,
                  let slash = group.first(where: { isSlash(strokes[$0], unit: unit) }) else {
                out.append(group)
                continue
            }
            let mid = strokes[slash].renderBounds.midX
            let left = group.filter { $0 != slash && strokes[$0].renderBounds.midX < mid }
            let right = group.filter { $0 != slash && strokes[$0].renderBounds.midX >= mid }
            if !left.isEmpty { out.append(left) }
            out.append([slash])
            if !right.isEmpty { out.append(right) }
        }
        return out
    }

    /// Peel raised small strokes off a merged base+superscript cluster.
    private static func splitOutSuperscripts(_ groups: [[Int]], in strokes: [PKStroke],
                                             unit: CGFloat) -> [[Int]] {
        var out: [[Int]] = []
        for group in groups {
            guard group.count > 1 else {
                out.append(group)
                continue
            }
            let tall = group.filter { strokes[$0].renderBounds.height >= unit * 0.55 }
            let short = group.filter { strokes[$0].renderBounds.height < unit * 0.55 }
            guard !tall.isEmpty, !short.isEmpty else {
                out.append(group)
                continue
            }
            let baseBounds = bounds(of: tall, in: strokes)
            var base = tall
            var raised: [Int] = []
            for idx in short {
                let b = strokes[idx].renderBounds
                if isSuperscriptRect(b, relativeTo: baseBounds, unit: unit) {
                    raised.append(idx)
                } else {
                    base.append(idx)
                }
            }
            guard !raised.isEmpty else {
                out.append(group)
                continue
            }
            let baseSorted = base.sorted {
                strokes[$0].renderBounds.minX < strokes[$1].renderBounds.minX
            }
            let raisedSorted = raised.sorted {
                strokes[$0].renderBounds.minX < strokes[$1].renderBounds.minX
            }
            out.append(baseSorted)
            out.append(raisedSorted)
        }
        return out
    }

    // MARK: - Geometric operator classification

    private static func operatorSymbol(for group: [Int], in strokes: [PKStroke],
                                       unit: CGFloat) -> String? {
        let b = bounds(of: group, in: strokes)

        if group.count == 1, b.width < unit * 0.30, b.height < unit * 0.30 {
            return "."
        }
        // Division sign "÷": one horizontal bar with one small dot above and one below.
        if group.count == 3, isDivisionCluster(group, in: strokes, unit: unit) {
            return "/"
        }
        if group.count == 2,
           group.allSatisfy({ isHorizontalBar(strokes[$0], unit: unit) }) {
            let a = strokes[group[0]].renderBounds
            let d = strokes[group[1]].renderBounds
            if abs(a.midY - d.midY) > unit * 0.12,
               min(a.width, d.width) > max(a.width, d.width) * 0.45 {
                return "="
            }
        }
        if isCaret(group, in: strokes, unit: unit) { return "^" }
        if group.count == 2, group.allSatisfy({ isStraight(strokes[$0]) }) {
            let s1 = angle(of: strokes[group[0]])
            let s2 = angle(of: strokes[group[1]])
            if min(abs(s1), abs(s2)) < 0.35, max(abs(s1), abs(s2)) > 1.2 { return "+" }
            if s1 * s2 < 0, abs(s1) > 0.45, abs(s2) > 0.45 {
                let r1 = strokes[group[0]].renderBounds
                let r2 = strokes[group[1]].renderBounds
                if r1.intersects(r2.insetBy(dx: -unit * 0.15, dy: -unit * 0.15)) {
                    return "*"
                }
            }
        }
        if group.count == 1 {
            let s = strokes[group[0]]
            if isSlash(s, unit: unit) { return "/" }
            if isHorizontalBar(s, unit: unit), b.width > unit * 0.35 { return "-" }
        }
        return nil
    }

    /// Division sign "÷": 1 horizontal bar + 1 dot above + 1 dot below, aligned in x.
    private static func isDivisionCluster(_ group: [Int], in strokes: [PKStroke],
                                          unit: CGFloat) -> Bool {
        guard group.count == 3 else { return false }
        let bars = group.filter { isHorizontalBar(strokes[$0], unit: unit) }
        guard bars.count == 1, let barIdx = bars.first else { return false }
        let bar = strokes[barIdx].renderBounds
        let others = group.filter { $0 != barIdx }
        guard others.count == 2 else { return false }
        let r0 = strokes[others[0]].renderBounds
        let r1 = strokes[others[1]].renderBounds
        let maxDot = max(unit * 0.36, 7)
        guard r0.width < maxDot, r0.height < maxDot,
              r1.width < maxDot, r1.height < maxDot else { return false }
        let margin = max(bar.width * 0.35, unit * 0.25)
        let aligned0 = r0.midX >= bar.minX - margin && r0.midX <= bar.maxX + margin
        let aligned1 = r1.midX >= bar.minX - margin && r1.midX <= bar.maxX + margin
        guard aligned0 && aligned1 else { return false }
        let oneAboveOneBelow = (r0.midY < bar.minY && r1.midY > bar.maxY)
            || (r1.midY < bar.minY && r0.midY > bar.maxY)
        guard oneAboveOneBelow else { return false }
        return abs(r0.midY - r1.midY) < unit * 1.4
    }

    /// Caret "^": peak near top-center with both ends lower.
    private static func isCaret(_ group: [Int], in strokes: [PKStroke],
                                unit: CGFloat) -> Bool {
        let b = bounds(of: group, in: strokes)
        guard b.height > unit * 0.25, b.height < unit * 1.1,
              b.width > unit * 0.2, b.width < unit * 1.3 else { return false }

        if group.count == 1 {
            let pts = points(strokes[group[0]])
            guard pts.count >= 4 else { return false }
            guard let peak = pts.min(by: { $0.y < $1.y }) else { return false }
            let first = pts[0], last = pts[pts.count - 1]
            let peakCentered = abs(peak.x - b.midX) < b.width * 0.35
            let endsLower = first.y > peak.y + b.height * 0.35
                && last.y > peak.y + b.height * 0.35
            let endsApart = abs(first.x - last.x) > b.width * 0.45
            return peakCentered && endsLower && endsApart
        }

        if group.count == 2, group.allSatisfy({ isStraight(strokes[$0]) }) {
            let a0 = angle(of: strokes[group[0]])
            let a1 = angle(of: strokes[group[1]])
            guard a0 * a1 < 0, abs(a0) > 0.35, abs(a1) > 0.35,
                  abs(a0) < 1.35, abs(a1) < 1.35 else { return false }
            let pts0 = points(strokes[group[0]])
            let pts1 = points(strokes[group[1]])
            guard let p0First = pts0.first, let p0Last = pts0.last,
                  let p1First = pts1.first, let p1Last = pts1.last else { return false }
            // Top endpoints must converge near the apex while bottom endpoints diverge,
            // preventing a crossed "×" (whose top ends are at opposite corners) from matching.
            let (top0, bot0) = p0First.y <= p0Last.y ? (p0First, p0Last) : (p0Last, p0First)
            let (top1, bot1) = p1First.y <= p1Last.y ? (p1First, p1Last) : (p1Last, p1First)
            let topsMeetX = abs(top0.x - top1.x) < b.width * 0.38
            let topsMeetY = abs(top0.y - top1.y) < max(b.height * 0.35, unit * 0.25)
            let apexAtTop = max(top0.y, top1.y) < b.minY + b.height * 0.32
            let botsApart = abs(bot0.x - bot1.x) > b.width * 0.50
            return topsMeetX && topsMeetY && apexAtTop && botsApart
        }
        return false
    }

    private static func points(_ s: PKStroke) -> [CGPoint] {
        let tx = s.transform
        return Array(s.path.interpolatedPoints(by: .distance(max(1.5, s.renderBounds.height / 12))))
            .map { $0.location.applying(tx) }
    }

    private static func isStraight(_ s: PKStroke) -> Bool {
        let pts = points(s)
        guard pts.count >= 2, let first = pts.first, let last = pts.last else { return false }
        var length: CGFloat = 0
        for i in 1..<pts.count {
            length += hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y)
        }
        let direct = hypot(last.x - first.x, last.y - first.y)
        guard direct > 1 else { return false }
        return length / direct < 1.22
    }

    private static func angle(of s: PKStroke) -> CGFloat {
        let pts = points(s)
        guard let first = pts.first, let last = pts.last else { return 0 }
        let dx = last.x - first.x
        let dy = -(last.y - first.y)
        guard abs(dx) > 0.001 || abs(dy) > 0.001 else { return 0 }
        var a = atan2(dy, dx)
        if a < 0 { a += .pi }
        if a > .pi / 2 { a -= .pi }
        return a
    }

    private static func isHorizontalBar(_ s: PKStroke, unit: CGFloat) -> Bool {
        guard isStraight(s), abs(angle(of: s)) < 0.32 else { return false }
        let pts = points(s)
        guard let minX = pts.map(\.x).min(), let maxX = pts.map(\.x).max(),
              let minY = pts.map(\.y).min(), let maxY = pts.map(\.y).max() else {
            return false
        }
        let pathWidth = maxX - minX
        let pathHeight = maxY - minY
        return pathWidth > max(6, unit * 0.25)
            && pathHeight <= max(3.5, pathWidth * 0.35)
            && s.renderBounds.height < unit * 0.55
    }

    private static func isSlash(_ s: PKStroke, unit: CGFloat) -> Bool {
        let b = s.renderBounds
        guard isStraight(s), b.height > unit * 0.55, b.width < b.height * 1.15 else {
            return false
        }
        let a = angle(of: s)
        return a > 0.6 && a < 1.45
    }

    // MARK: - Vision digit / exponent runs

    @MainActor
    private static func recognizeRun(_ strokes: [PKStroke],
                                     traits: UITraitCollection?) async -> String? {
        let candidates = await InkRecognizer.recognizeCandidates(strokes: strokes,
                                                                 traits: traits)
        for raw in candidates {
            if let cleaned = digitize(raw) { return cleaned }
        }
        return nil
    }

    private static func digitize(_ raw: String) -> String? {
        let map: [Character: Character] = [
            "S": "5", "s": "5", "O": "0", "o": "0", "Q": "0", "D": "0",
            "I": "1", "i": "1", "l": "1", "|": "1", "L": "1",
            "Z": "2", "z": "2", "G": "6", "b": "6", "g": "9", "q": "9",
            "B": "8", "A": "4", "T": "7", "J": "7",
        ]
        var out = ""
        for ch in raw {
            if ch.isNumber || ch == "." {
                out.append(ch)
            } else if ch == "²" {
                out += "^2"
            } else if ch == "³" {
                out += "^3"
            } else if ch == "^" {
                out.append("^")
            } else if let fixed = map[ch] {
                out.append(fixed)
            } else if ch == " " || ch == "," {
                continue
            } else {
                return nil
            }
        }
        return out.isEmpty ? nil : out
    }

    // MARK: - Square-root radicals ("√144", "√(9+16)")

    /// Detects a handwritten radical stroke (dip down to a low vertex, rise to
    /// the top-left corner, then run right as a roof bar) with radicand strokes
    /// tucked underneath its roof.
    @MainActor
    private static func parseRadical(_ strokes: [PKStroke], unit: CGFloat,
                                     traits: UITraitCollection?) async -> String? {
        guard let radIdx = strokes.indices.first(where: { isRadicalStroke(strokes[$0], unit: unit) }) else {
            return nil
        }
        let rad = strokes[radIdx]
        let rb = rad.renderBounds
        let pts = points(rad)
        // Find where the roof starts (highest point on the rising leg before running right).
        guard let roofStart = pts.min(by: { $0.y < $1.y }) else { return nil }
        let roofMinX = roofStart.x - unit * 0.15
        let roofMaxX = rb.maxX + unit * 0.25

        var inside: [PKStroke] = []
        var left: [PKStroke] = []
        var right: [PKStroke] = []
        for i in strokes.indices where i != radIdx {
            let b = strokes[i].renderBounds
            if b.midX >= roofMinX && b.midX <= roofMaxX
                && b.midY > rb.minY - unit * 0.1
                && b.midY <= rb.maxY + unit * 0.35 {
                inside.append(strokes[i])
            } else if b.maxX <= rb.minX + unit * 0.25 {
                left.append(strokes[i])
            } else if b.minX >= roofMaxX - unit * 0.25 {
                right.append(strokes[i])
            }
        }
        guard !inside.isEmpty else { return nil }
        guard let body = await subExpression(inside, traits: traits) else { return nil }
        var expression = "sqrt(\(body))"
        if !left.isEmpty {
            guard let lead = await subExpression(left, traits: traits) else { return nil }
            expression = lead + expression
        }
        if !right.isEmpty {
            guard let tail = await subExpression(right, traits: traits) else { return nil }
            expression += tail
        }
        return expression
    }

    /// True when a single stroke has the classic √ shape: enters on the left,
    /// dips down to a lower vertex in the left half, rises steeply to the top,
    /// and extends rightward as a roof bar spanning at least 45% of its width.
    static func isRadicalStroke(_ s: PKStroke, unit: CGFloat) -> Bool {
        let b = s.renderBounds
        guard b.height > unit * 0.7, b.width > unit * 1.15 else { return false }
        let pts = points(s)
        guard pts.count >= 8, let first = pts.first, let last = pts.last else { return false }
        // Starts on the left, finishes on the upper-right roof.
        guard first.x < b.minX + b.width * 0.28,
              last.x > b.maxX - b.width * 0.22,
              last.y < b.minY + b.height * 0.38 else { return false }

        // Find the bottom vertex (maximum y) in the left half, and the top-of-rise
        // (minimum y) that follows it.
        var bottomIdx = 0
        for i in pts.indices where pts[i].y > pts[bottomIdx].y {
            bottomIdx = i
        }
        let bottom = pts[bottomIdx]
        guard bottomIdx > 0, bottomIdx < pts.count - 3,
              bottom.x < b.minX + b.width * 0.52,
              bottom.y > b.maxY - b.height * 0.22 else { return false }

        // Must dip down before bottom (or enter below top) and then rise sharply to top.
        let afterBottom = pts[(bottomIdx + 1)...]
        guard let topAfter = afterBottom.enumerated().min(by: { $0.element.y < $1.element.y }) else {
            return false
        }
        let topIdx = bottomIdx + 1 + topAfter.offset
        let topPt = pts[topIdx]
        guard topPt.y < b.minY + b.height * 0.30,
              topPt.x > bottom.x - b.width * 0.05 else { return false }

        // Roof extends rightward from topPt to last, staying near the top.
        let roofSpan = last.x - topPt.x
        guard roofSpan > b.width * 0.42 else { return false }
        let roofPts = pts[topIdx...]
        let roofMaxY = roofPts.map(\.y).max() ?? b.maxY
        return roofMaxY < b.minY + b.height * 0.45
    }

    // MARK: - Vertical fractions

    @MainActor
    private static func parseVerticalFraction(_ strokes: [PKStroke], unit: CGFloat,
                                              traits: UITraitCollection?) async -> String? {
        let all = strokes.indices.reduce(CGRect.null) { $0.union(strokes[$1].renderBounds) }
        guard let barIndex = strokes.indices.first(where: { i in
            let b = strokes[i].renderBounds
            return isHorizontalBar(strokes[i], unit: unit)
                && b.width > max(unit * 1.4, all.width * 0.35)
        }) else { return nil }

        let bar = strokes[barIndex].renderBounds
        let margin = unit * 0.4
        func spansBar(_ r: CGRect) -> Bool {
            r.midX > bar.minX - margin && r.midX < bar.maxX + margin
        }

        var above: [PKStroke] = [], below: [PKStroke] = []
        var left: [PKStroke] = [], right: [PKStroke] = []
        for i in strokes.indices where i != barIndex {
            let r = strokes[i].renderBounds
            if spansBar(r) {
                if r.midY < bar.minY { above.append(strokes[i]) }
                else if r.midY > bar.maxY { below.append(strokes[i]) }
            } else if r.maxX <= bar.minX {
                left.append(strokes[i])
            } else if r.minX >= bar.maxX {
                right.append(strokes[i])
            }
        }
        guard !above.isEmpty, !below.isEmpty else { return nil }
        guard let numerator = await subExpression(above, traits: traits),
              let denominator = await subExpression(below, traits: traits) else { return nil }

        var expression = "(\(numerator))/(\(denominator))"
        if !left.isEmpty {
            guard let lead = await subExpression(left, traits: traits) else { return nil }
            expression = lead + expression
        }
        if !right.isEmpty {
            guard let tail = await subExpression(right, traits: traits) else { return nil }
            expression += tail
        }
        return expression
    }

    @MainActor
    private static func subExpression(_ strokes: [PKStroke],
                                      traits: UITraitCollection?) async -> String? {
        guard !strokes.isEmpty else { return nil }
        let unit = symbolUnit(strokes)
        guard unit > 2 else { return nil }
        return await parseInline(strokes, unit: unit, traits: traits, requireOperator: false)
    }
}
