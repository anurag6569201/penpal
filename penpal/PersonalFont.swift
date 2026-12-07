//
//  PersonalFont.swift
//  penpal
//
//  Your handwriting as a font — v2.
//
//  Units are stored at two levels:
//  - characters: composed letter by letter (fallback)
//  - words: whole words captured as one unit — effectively an "echo" of your
//    real connected writing, which is why they look perfect. Works for any
//    language/script since no segmentation is needed.
//
//  Each unit keeps up to 3 variants (natural variation instead of fake jitter)
//  and per-point pen widths (Apple Pencil pressure), so replies render with
//  the same line quality as your real ink.
//
//  Unit space: baseline y = 0, x-height y = 1, y grows UP.
//

import PencilKit

nonisolated enum GlyphProvenance: String, Codable, Sendable {
    case manual = "pencil"
    case manualTouch = "touch"
    case quickCapture = "quick_capture"
    case passiveCanvas = "passive_canvas"
    case styleTransfer = "style_transfer"

    var priority: Int {
        switch self {
        case .manual, .manualTouch: return 3
        case .quickCapture: return 2
        case .passiveCanvas: return 1
        case .styleTransfer: return 0
        }
    }

    static func priority(forInputSource source: String?) -> Int {
        guard let source else { return 3 }
        if let known = GlyphProvenance(rawValue: source) { return known.priority }
        return 3
    }
}

nonisolated extension Notification.Name {
    static let personalFontDidChange = Notification.Name("penpal.personalFontDidChange")
}

struct PersonalGlyph: Codable {
    /// Ink width in x-height units (spacing added by composer).
    var width: CGFloat
    /// Strokes in unit space. Single-point strokes are dots.
    var strokes: [[CGPoint]]
    /// Optional per-point pen widths, normalized by the training x-height.
    var widths: [[CGFloat]]?
    /// Real writing time per stroke, seconds (as captured).
    var durations: [Double]?
    /// Real pen-lift pause before each stroke, seconds (first is 0).
    var gaps: [Double]?
    /// x-height in points at capture time; used to scale tempo for other sizes.
    var refSize: CGFloat?
    /// Per-point time offsets from the beginning of each stroke.
    var pointTimes: [[Double]]? = nil
    /// Raw Pencil force, altitude and azimuth when available.
    var forces: [[CGFloat]]? = nil
    var altitudes: [[CGFloat]]? = nil
    var azimuths: [[CGFloat]]? = nil
    /// Capture provenance and quality are optional for v1/v2 data migration.
    var inputSource: String? = nil
    var quality: CGFloat? = nil
    /// Legacy marker from the removed paragraph trainer; variants carrying it
    /// were low-quality auto-segmented captures and are purged at load.
    var paragraphCaptureID: String? = nil
}

/// Global traits of the hand, learned from word samples.
struct HandwritingProfile: Codable {
    /// 0 = printed (pen lifts per letter), 1 = fully cursive (connected).
    var connectedness: CGFloat = 0.3
    /// Gap between words, in x-heights.
    var wordGapUnits: CGFloat = 0.55
    var slant: CGFloat = 0
    var wordPause: CGFloat = 0.18
    var accelerationCV: CGFloat = 0.2
    var samples: Int = 0

    mutating func absorb(connectedness c: CGFloat?, wordGapUnits g: CGFloat?,
                         slant s: CGFloat? = nil, wordPause wp: CGFloat? = nil,
                         accelerationCV acv: CGFloat? = nil) {
        let n = CGFloat(samples)
        if let c { connectedness = (connectedness * n + c) / (n + 1) }
        if let g { wordGapUnits = min(1.2, max(0.3, (wordGapUnits * n + g) / (n + 1))) }
        if let s { slant = min(1.2, max(-1.2, (slant * n + s) / (n + 1))) }
        if let wp { wordPause = min(1.2, max(0.06, (wordPause * n + wp) / (n + 1))) }
        if let acv { accelerationCV = min(2, max(0, (accelerationCV * n + acv) / (n + 1))) }
        samples += 1
    }
}

private struct PersonalFontData: Codable {
    var schemaVersion: Int? = 4
    var glyphs: [String: [PersonalGlyph]] = [:]
    var words: [String: [PersonalGlyph]] = [:]
    var profile: HandwritingProfile?
}

enum GlyphBankError: LocalizedError {
    case empty
    case invalidFormat
    case unreadable(Error)

    var errorDescription: String? {
        switch self {
        case .empty:
            return "This hand has no training to export yet."
        case .invalidFormat:
            return "That file isn\u{2019}t a Penpal glyph bank."
        case .unreadable(let error):
            return "Couldn\u{2019}t read the file: \(error.localizedDescription)"
        }
    }
}

final class PersonalFontStore {

    static let shared = PersonalFontStore()
    /// Three good samples capture natural variation without making calibration
    /// repetitive or letting stale shapes dominate synthesis.
    static let maxVariants = 3

    private var data = PersonalFontData()
    private(set) var revision: Int = 0
    private var cachedStyleDescriptor: HandStyleDescriptor?

    var trainedChars: Set<String> { Set(data.glyphs.keys) }
    var trainedWords: Set<String> { Set(data.words.keys) }
    var hasTraining: Bool { !data.glyphs.isEmpty || !data.words.isEmpty }

    var styleDescriptor: HandStyleDescriptor {
        if let cachedStyleDescriptor { return cachedStyleDescriptor }
        let descriptor = HandStyleDescriptor.extract(
            from: data.glyphs,
            words: data.words,
            profile: profile,
            metrics: HandMetrics.active
        )
        cachedStyleDescriptor = descriptor
        return descriptor
    }

    private func markDidChange(postNotification: Bool = true) {
        revision += 1
        cachedStyleDescriptor = nil
        if postNotification {
            NotificationCenter.default.post(name: .personalFontDidChange, object: self)
        }
    }

    /// Short count line for settings / share UI.
    var trainingSummary: String {
        let charKeys = data.glyphs.count
        let wordKeys = data.words.count
        let samples = data.glyphs.values.reduce(0) { $0 + $1.count }
            + data.words.values.reduce(0) { $0 + $1.count }
        if samples == 0 { return "No training yet" }
        var parts: [String] = []
        if charKeys > 0 { parts.append("\(charKeys) letter\(charKeys == 1 ? "" : "s")") }
        if wordKeys > 0 { parts.append("\(wordKeys) word\(wordKeys == 1 ? "" : "s")") }
        parts.append("\(samples) sample\(samples == 1 ? "" : "s")")
        return parts.joined(separator: " · ")
    }

    func variantCount(forChar ch: Character) -> Int { data.glyphs[String(ch)]?.count ?? 0 }
    func variantCount(forWord w: String) -> Int { data.words[normalize(w)]?.count ?? 0 }

    private func normalize(_ word: String) -> String {
        word.lowercased().trimmingCharacters(in: .whitespaces)
    }

    /// PEN-20 — resolved per hand, looked up fresh each time so switching
    /// profiles needs no state here.
    private var fileURL: URL { HandProfiles.fileURL("personal_font.json") }

    init() {
        load()
        // PEN-20 — switching hands must swap the whole bank, not just the
        // glyph file: fragments, VAE, ligatures and the style critic are all
        // derived from it, and a mismatched set renders one person's letters
        // with another person's joins.
        NotificationCenter.default.addObserver(
            forName: .handProfileDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadForActiveHand() }
        }
    }

    /// Flushes all five per-hand stores synchronously (called on backgrounding
    /// and right before switching hand profiles).
    func flushAllStores() {
        saver.flushSync()
        FragmentBank.shared.flush()
        LigatureEngine.shared.flush()
        StrokeVAE.shared.flush()
        StyleRL.shared.flush()
    }

    func cancelPendingSaves() {
        saver.cancel()
        FragmentBank.shared.cancelPendingSave()
        LigatureEngine.shared.cancelPendingSave()
        StrokeVAE.shared.cancelPendingSave()
        StyleRL.shared.cancelPendingSave()
    }

    /// Drops every in-memory cache and reloads from the active hand's files.
    func reloadForActiveHand() {
        cancelPendingSaves()
        data = PersonalFontData()
        vaeCache.removeAll()
        invalidateConsensus()
        OpticalKern.invalidateAll()
        GlyphPDM.shared.invalidateAll()
        load()
        rebuildProfile()
        FragmentBank.shared.reloadForActiveHand(fallbackWords: data.words)
        LigatureEngine.shared.reloadForActiveHand(fallbackWords: data.words)
        StrokeVAE.shared.reloadForActiveHand(fallbackWords: data.words)
        let samples = data.glyphs.values.flatMap { $0 }.map { ($0, 1) }
            + data.words.flatMap { key, variants in variants.map { ($0, max(1, key.count)) } }
        StyleRL.shared.reloadForActiveHand(fallbackSamples: samples)
        markDidChange()
    }

    // MARK: - Capture

    /// Converts drawn strokes in a calibration cell to a normalized glyph.
    private func makeGlyph(from strokes: [PKStroke],
                           baselineY: CGFloat, xHeight: CGFloat) -> PersonalGlyph? {
        func extent(of pts: [CGPoint]) -> (min: CGPoint, max: CGPoint)? {
            guard let first = pts.first else { return nil }
            var lo = first, hi = first
            for p in pts {
                lo.x = min(lo.x, p.x); lo.y = min(lo.y, p.y)
                hi.x = max(hi.x, p.x); hi.y = max(hi.y, p.y)
            }
            return (lo, hi)
        }

        var raw: [[CGPoint]] = []
        var rawWidths: [[CGFloat]] = []
        var rawTimes: [[Double]] = []
        var rawForces: [[CGFloat]] = []
        var rawAltitudes: [[CGFloat]] = []
        var rawAzimuths: [[CGFloat]] = []
        var durations: [Double] = []
        var gaps: [Double] = []
        var previousEnd: Date?
        for stroke in strokes {
            var pts: [CGPoint] = []
            var ws: [CGFloat] = []
            var ts: [Double] = []
            var fs: [CGFloat] = []
            var alts: [CGFloat] = []
            var azs: [CGFloat] = []
            var lastOffset: TimeInterval = 0
            let tx = stroke.transform
            for point in stroke.path.interpolatedPoints(by: .distance(1)) {
                let loc = point.location.applying(tx)
                if let last = pts.last {
                    let distance = hypot(loc.x - last.x, loc.y - last.y)
                    let elapsed = point.timeOffset - (ts.last ?? 0)
                    // Keep dense corner/timing samples, but discard sensor duplicates.
                    if distance < 0.45 && elapsed < 0.008 { continue }
                }
                pts.append(loc)
                ws.append(point.size.width)
                ts.append(point.timeOffset)
                fs.append(point.force)
                alts.append(point.altitude)
                azs.append(point.azimuth)
                lastOffset = max(lastOffset, point.timeOffset)
            }
            if !pts.isEmpty {
                raw.append(pts)
                rawWidths.append(ws)
                rawTimes.append(ts)
                rawForces.append(fs)
                rawAltitudes.append(alts)
                rawAzimuths.append(azs)
                durations.append(lastOffset)
                let started = stroke.path.creationDate
                gaps.append(previousEnd.map { min(2, max(0, started.timeIntervalSince($0))) } ?? 0)
                previousEnd = started.addingTimeInterval(lastOffset)
            }
        }
        guard let total = extent(of: raw.flatMap { $0 }),
              total.max.x - total.min.x > 1 || total.max.y - total.min.y > 1 else { return nil }

        let originX = total.min.x
        var unitStrokes: [[CGPoint]] = []
        var unitWidths: [[CGFloat]] = []
        var pointTimes: [[Double]] = []
        var forces: [[CGFloat]] = []
        var altitudes: [[CGFloat]] = []
        var azimuths: [[CGFloat]] = []
        for (i, pts) in raw.enumerated() {
            guard let e = extent(of: pts) else { continue }
            let diag = hypot(e.max.x - e.min.x, e.max.y - e.min.y)
            if diag < xHeight * 0.14 {
                let c = CGPoint(x: (e.min.x + e.max.x) / 2, y: (e.min.y + e.max.y) / 2)
                unitStrokes.append([CGPoint(x: (c.x - originX) / xHeight,
                                            y: (baselineY - c.y) / xHeight)])
                unitWidths.append([(rawWidths[i].max() ?? 3) / xHeight])
                pointTimes.append([rawTimes[i].last ?? 0])
                forces.append([rawForces[i].max() ?? 0])
                altitudes.append([rawAltitudes[i].last ?? 0])
                azimuths.append([rawAzimuths[i].last ?? 0])
            } else {
                unitStrokes.append(pts.map {
                    CGPoint(x: ($0.x - originX) / xHeight,
                            y: (baselineY - $0.y) / xHeight)
                })
                unitWidths.append(rawWidths[i].map { $0 / xHeight })
                pointTimes.append(rawTimes[i])
                forces.append(rawForces[i])
                altitudes.append(rawAltitudes[i])
                azimuths.append(rawAzimuths[i])
            }
        }

        let width = (total.max.x - total.min.x) / xHeight
        let pointCount = unitStrokes.reduce(0) { $0 + $1.count }
        let quality = min(1, max(0, CGFloat(pointCount) / 28))
            * min(1, max(0.25, width / 0.45))
        let source = forces.flatMap { $0 }.contains(where: { $0 > 0.01 }) ? "pencil" : "touch"
        let glyph = PersonalGlyph(width: width, strokes: unitStrokes,
                                  widths: unitWidths, durations: durations,
                                  gaps: gaps, refSize: xHeight,
                                  pointTimes: pointTimes, forces: forces,
                                  altitudes: altitudes, azimuths: azimuths,
                                  inputSource: source, quality: quality)
        return Self.isValid(glyph) ? glyph : nil
    }

    static func isValid(_ glyph: PersonalGlyph) -> Bool {
        let points = glyph.strokes.flatMap { $0 }
        guard points.count >= 2, glyph.width.isFinite, glyph.width > 0.03, glyph.width < 40 else {
            return false
        }
        guard points.allSatisfy({ $0.x.isFinite && $0.y.isFinite
            && abs($0.x) < 80 && abs($0.y) < 20 }) else { return false }
        if let times = glyph.pointTimes {
            for row in times {
                guard row.allSatisfy(\.isFinite),
                      zip(row, row.dropFirst()).allSatisfy({ $0 <= $1 }) else { return false }
            }
        }
        return true
    }

    /// Capture + auto-align so floating/tilted training still sits on baseline.
    private func makeAlignedGlyph(from strokes: [PKStroke],
                                  baselineY: CGFloat, xHeight: CGFloat,
                                  char: Character? = nil) -> PersonalGlyph? {
        guard let raw = makeGlyph(from: strokes, baselineY: baselineY, xHeight: xHeight) else {
            return nil
        }
        return GlyphAlign.normalize(raw, forChar: char)
    }

    /// Adds a variant for a character, respecting provenance priority
    /// (`manual` > `quickCapture` > `passiveCanvas`) before dedup.
    @discardableResult
    func addGlyph(from strokes: [PKStroke], for ch: Character,
                  baselineY: CGFloat, xHeight: CGFloat,
                  provenance: GlyphProvenance? = nil,
                  qualityOverride: CGFloat? = nil) -> Bool {
        if provenance == .styleTransfer { return false }
        guard var g = makeAlignedGlyph(from: strokes, baselineY: baselineY,
                                         xHeight: xHeight, char: ch) else { return false }
        if let provenance { g.inputSource = provenance.rawValue }
        if let qualityOverride { g.quality = min(1, max(0, qualityOverride)) }

        var list = data.glyphs[String(ch)] ?? []
        guard Self.insertVariant(g, into: &list, dedupThreshold: 0.018) else { return false }
        data.glyphs[String(ch)] = list
        StyleRL.shared.observeReal(g, letterCount: 1)
        OpticalKern.invalidateAll()
        GlyphPDM.shared.invalidateAll()
        invalidateConsensus()
        markDidChange()
        save()
        return true
    }

    private static func insertVariant(_ g: PersonalGlyph,
                                      into list: inout [PersonalGlyph],
                                      dedupThreshold: CGFloat) -> Bool {
        let incomingPriority = GlyphProvenance.priority(forInputSource: g.inputSource)
        guard incomingPriority > 0 else { return false }
        let incomingQuality = g.quality ?? 0.5

        // Priority upgrade check BEFORE shapeDistance dedup rejects near-identical shapes.
        if let dupIndex = list.firstIndex(where: { shapeDistance($0, g) < dedupThreshold }) {
            let existingPriority = GlyphProvenance.priority(forInputSource: list[dupIndex].inputSource)
            if incomingPriority > existingPriority {
                list[dupIndex] = g
                return true
            }
            return false
        }

        if list.count < maxVariants {
            list.append(g)
            return true
        }

        if let evictIdx = list.indices.min(by: { a, b in
            let pa = GlyphProvenance.priority(forInputSource: list[a].inputSource)
            let pb = GlyphProvenance.priority(forInputSource: list[b].inputSource)
            if pa != pb { return pa < pb }
            let qa = list[a].quality ?? 0.5
            let qb = list[b].quality ?? 0.5
            if abs(qa - qb) > 0.01 { return qa < qb }
            return a < b
        }) {
            let lowestPriority = GlyphProvenance.priority(forInputSource: list[evictIdx].inputSource)
            let lowestQuality = list[evictIdx].quality ?? 0.5
            if lowestPriority < incomingPriority {
                list[evictIdx] = g
                return true
            }
            if lowestPriority == incomingPriority && incomingQuality > lowestQuality + 0.1 {
                list[evictIdx] = g
                return true
            }
            return false
        }

        return false
    }

    /// Best trained character for live ink among `alphabet`.
    /// Uses the same unit-space distance as de-duplication at capture time.
    /// `unit` is a local symbol height in points (e.g. MathInkParser's symbolUnit).
    func matchChar(from strokes: [PKStroke], among alphabet: [Character],
                   unit: CGFloat,
                   maxDistance: CGFloat = 0.28) -> (char: Character, distance: CGFloat)? {
        guard unit > 2, !strokes.isEmpty, !alphabet.isEmpty else { return nil }
        let bounds = strokes.reduce(CGRect.null) { $0.union($1.renderBounds) }
        guard !bounds.isNull, bounds.width > 0.5 || bounds.height > 0.5 else { return nil }
        // Digits/ops in the trainer span ~cap height ≈ 2× x-height.
        let xHeight = max(unit * 0.55, bounds.height * 0.5, 4)
        let baselineY = bounds.maxY
        guard let probe = makeAlignedGlyph(from: strokes, baselineY: baselineY,
                                           xHeight: xHeight) else { return nil }

        var best: (Character, CGFloat)?
        for ch in alphabet {
            guard let variants = data.glyphs[String(ch)], !variants.isEmpty else { continue }
            // Prefer similar stroke counts — a 1-stroke "1" shouldn't win as "8".
            let strokeCount = probe.strokes.count
            for variant in variants {
                let strokePenalty: CGFloat = abs(variant.strokes.count - strokeCount) > 1
                    ? 0.12 : (variant.strokes.count == strokeCount ? 0 : 0.04)
                let d = Self.shapeDistance(variant, probe) + strokePenalty
                if let current = best {
                    if d < current.1 { best = (ch, d) }
                } else {
                    best = (ch, d)
                }
            }
        }
        guard let best, best.1 <= maxDistance else { return nil }
        return (best.0, best.1)
    }

    /// Whether any character in `alphabet` has at least one trained sample.
    func hasTrained(anyOf alphabet: [Character]) -> Bool {
        alphabet.contains { variantCount(forChar: $0) > 0 }
    }

    /// Adds a variant for a whole word (any language/script), respecting provenance priority.
    @discardableResult
    func addWord(from strokes: [PKStroke], for word: String,
                 baselineY: CGFloat, xHeight: CGFloat,
                 provenance: GlyphProvenance? = nil,
                 qualityOverride: CGFloat? = nil) -> Bool {
        if provenance == .styleTransfer { return false }
        let key = normalize(word)
        guard !key.isEmpty,
              let raw = makeGlyph(from: strokes, baselineY: baselineY,
                                  xHeight: xHeight) else { return false }
        // Word-aware alignment: the KEY tells us whether a descender exists,
        // so "ing" can never be mistaken for a descender-free unit and get
        // shifted up by its own g tail.
        var g = GlyphAlign.normalize(raw, forWord: key)
        if let provenance { g.inputSource = provenance.rawValue }
        if let qualityOverride { g.quality = min(1, max(0, qualityOverride)) }

        // LINE TRUST: the capture was made against visible guide lines and is
        // already normalized by them — that IS the user's size for this word.
        // Cross-calibrating against corpus averages resized good captures.
        var list = data.words[key] ?? []
        guard Self.insertVariant(g, into: &list, dedupThreshold: 0.012) else { return false }
        data.words[key] = list

        // Learn connectedness: 1 stroke for a 5-letter word = cursive,
        // 1+ strokes per letter = printed.
        let letters = CGFloat(key.count)
        if letters >= 2 {
            let c = Self.estimatedConnectedness(of: g, letterCount: key.count)
            var p = data.profile ?? HandwritingProfile()
            let features = HandFeatures.extract(from: g, letterCount: key.count)
            p.absorb(connectedness: c, wordGapUnits: nil,
                     slant: features.slantMean, wordPause: features.wordPauseMean,
                     accelerationCV: features.accelerationCV)
            data.profile = p
        }
        StyleRL.shared.observeReal(g, letterCount: max(1, key.count))
        StrokeVAE.shared.observe(word: key, glyph: g)
        FragmentBank.shared.harvest(word: key, glyph: g)
        LigatureEngine.shared.observe(word: key, glyph: g)
        vaeCache.removeValue(forKey: key)
        invalidateConsensus()
        markDidChange()
        save()
        return true
    }

    /// Conservative estimate: n separate body strokes for n letters is print;
    /// one continuous stroke is cursive. Dots must not count as letter bodies.
    /// This is a spacing hint, never permission to invent connecting strokes.
    static func estimatedConnectedness(of glyph: PersonalGlyph, letterCount: Int) -> CGFloat {
        guard letterCount > 1 else { return 0 }
        let bodies = glyph.strokes.filter { points in
            guard points.count > 1 else { return false }
            let xs = points.map(\.x), ys = points.map(\.y)
            return max((xs.max() ?? 0) - (xs.min() ?? 0),
                       (ys.max() ?? 0) - (ys.min() ?? 0)) > 0.2
        }.count
        guard bodies > 0 else { return 0 }
        return min(1, max(0, CGFloat(letterCount - bodies) / CGFloat(letterCount - 1)))
    }

    var missingLowercaseLetters: String {
        String("abcdefghijklmnopqrstuvwxyz".filter { variantCount(forChar: $0) == 0 })
    }

    private func rebuildProfile() {
        var profile = HandwritingProfile()
        profile.wordGapUnits = data.profile?.wordGapUnits ?? profile.wordGapUnits
        for (word, variants) in data.words {
            for glyph in variants {
                let connectedness = Self.estimatedConnectedness(of: glyph, letterCount: word.count)
                let features = HandFeatures.extract(from: glyph, letterCount: word.count)
                profile.absorb(connectedness: connectedness, wordGapUnits: nil,
                               slant: features.slantMean,
                               wordPause: features.wordPauseMean,
                               accelerationCV: features.accelerationCV)
            }
        }
        data.profile = profile
    }

    private func rebuildDerivedModels() {
        rebuildProfile()
        FragmentBank.shared.rebuild(words: data.words)
        LigatureEngine.shared.rebuild(words: data.words)
        StrokeVAE.shared.rebuild(words: data.words)
        let samples = data.glyphs.values.flatMap { $0 }.map { ($0, 1) }
            + data.words.flatMap { key, variants in variants.map { ($0, max(1, key.count)) } }
        StyleRL.shared.rebuild(samples: samples)
        vaeCache.removeAll()
    }

    private static func shapeDistance(_ a: PersonalGlyph, _ b: PersonalGlyph) -> CGFloat {
        guard abs(a.width - b.width) < 0.18 else { return 1 }
        let ap = a.strokes.flatMap { $0 }
        let bp = b.strokes.flatMap { $0 }
        guard !ap.isEmpty, !bp.isEmpty else { return 1 }
        let n = min(24, min(ap.count, bp.count))
        guard n > 1 else { return 1 }
        var total: CGFloat = 0
        for i in 0..<n {
            let ai = i * (ap.count - 1) / (n - 1)
            let bi = i * (bp.count - 1) / (n - 1)
            total += hypot(ap[ai].x - bp[bi].x, ap[ai].y - bp[bi].y)
        }
        return total / CGFloat(n)
    }

    // MARK: - Scale consensus

    private var cachedMeans: [Character: CGFloat]?
    private var cachedIsolatedGain: CGFloat?

    /// Consensus body height per letter class across all word captures.
    var consensusMeans: [Character: CGFloat] {
        if let cachedMeans { return cachedMeans }
        let m = ScaleConsensus.classMeans(words: data.words)
        cachedMeans = m
        return m
    }

    /// The hand's typical letter-body height in unit space — the size a word
    /// SHOULD render at. Trained captures are line-true by definition; this
    /// exists for assembled words (fragments / VAE), which inherit whatever
    /// size their donor pieces happened to have.
    var corpusBodyTarget: CGFloat? {
        let heights = consensusMeans.values.filter { $0 > 0.2 }.sorted()
        guard heights.count >= 2 else { return nil }
        return heights[heights.count / 2]
    }

    /// Isolated char training runs bigger than the same letters in word flow.
    /// Words composed from the char bank are scaled by this so both sources
    /// sit at one visual size.
    var isolatedGain: CGFloat {
        if let cachedIsolatedGain { return cachedIsolatedGain }
        let g = ScaleConsensus.isolatedGain(means: consensusMeans, chars: data.glyphs)
        cachedIsolatedGain = g
        return g
    }

    private func invalidateConsensus() {
        cachedMeans = nil
        cachedIsolatedGain = nil
        cachedStyleDescriptor = nil
        HandMetrics.active = ScaleConsensus.handMetrics(words: data.words)
    }

    /// Rendered body height (unit space) of the glyph this word would resolve
    /// to right now — the layout uses it to even out the line before writing.
    /// Letter-class aware: only x-body letters are measured, so ascenders and
    /// descenders never masquerade as "this word is too big".
    func unitBodyHeight(forWord word: String) -> CGFloat? {
        guard let (g, _) = resolveWordGlyph(word) else { return nil }
        return ScaleConsensus.bodyHeight(word: normalize(word), glyph: g)
            ?? GlyphAlign.bodyHeight(g)
    }

    // MARK: - Profile

    var profile: HandwritingProfile { data.profile ?? HandwritingProfile() }

    func absorbProfile(connectedness: CGFloat?, wordGapUnits: CGFloat?) {
        var p = data.profile ?? HandwritingProfile()
        p.absorb(connectedness: connectedness, wordGapUnits: wordGapUnits)
        data.profile = p
        save()
    }

    func removeGlyph(for ch: Character) {
        data.glyphs[String(ch)] = nil
        OpticalKern.invalidateAll()
        GlyphPDM.shared.invalidateAll()
        invalidateConsensus()
        markDidChange()
        save()
    }

    func removeWord(_ word: String) {
        data.words[normalize(word)] = nil
        vaeCache.removeValue(forKey: normalize(word))
        invalidateConsensus()
        markDidChange()
        save()
    }

    /// All saved variants for review in the training UI.
    func variants(forChar ch: Character) -> [PersonalGlyph] {
        data.glyphs[String(ch)] ?? []
    }

    func variants(forWord word: String) -> [PersonalGlyph] {
        data.words[normalize(word)] ?? []
    }

    func removeVariant(forChar ch: Character, at index: Int) {
        let key = String(ch)
        guard var list = data.glyphs[key], list.indices.contains(index) else { return }
        list.remove(at: index)
        data.glyphs[key] = list.isEmpty ? nil : list
        OpticalKern.invalidateAll()
        GlyphPDM.shared.invalidateAll()
        invalidateConsensus()
        markDidChange()
        save()
    }

    func removeVariant(forWord word: String, at index: Int) {
        let key = normalize(word)
        guard var list = data.words[key], list.indices.contains(index) else { return }
        list.remove(at: index)
        data.words[key] = list.isEmpty ? nil : list
        invalidateConsensus()
        markDidChange()
        save()
    }

    /// The exact unit→view mapping used when previewing a stored glyph. Sharing
    /// this lets the calibration UI draw metric guide lines (baseline, x-height,
    /// ascender, descender) that land on the very same pixels as the ink — so a
    /// saved sample can be checked against the lines it will be composed onto.
    struct PreviewLayout {
        /// Left edge of the (centered) glyph in view space.
        var originX: CGFloat
        /// View-space y of the baseline (unit y = 0).
        var baselineY: CGFloat
        /// Points per unit x-height.
        var scale: CGFloat
        /// Horizontal span the guide lines should cover (the padded cell width).
        var lineMinX: CGFloat
        var lineMaxX: CGFloat

        /// View-space y for any unit height (unit y grows up; view y grows down).
        func y(forUnit u: CGFloat) -> CGFloat { baselineY - u * scale }
    }

    /// Geometry a preview would use for this glyph in `rect`, or nil if the cell
    /// is too small. Mirrors `previewInk` exactly (single source of truth).
    func previewLayout(for g: PersonalGlyph, in rect: CGRect, padding: CGFloat = 8) -> PreviewLayout? {
        let usable = rect.insetBy(dx: padding, dy: padding)
        guard usable.width > 4, usable.height > 4 else { return nil }
        // Fit width and leave room for ascenders (~1.7) + descenders (~0.7).
        let unitH: CGFloat = 2.5
        let scale = min(usable.width / max(0.2, g.width + 0.1),
                        usable.height / unitH)
        let originX = usable.minX + (usable.width - g.width * scale) / 2
        let baselineY = usable.minY + usable.height * (1.75 / unitH)
        return PreviewLayout(originX: originX, baselineY: baselineY, scale: scale,
                             lineMinX: usable.minX, lineMaxX: usable.maxX)
    }

    /// Renders a stored glyph into view-space ink without StyleRL jitter (for previews).
    func previewInk(for g: PersonalGlyph, in rect: CGRect, padding: CGFloat = 8) -> [InkStroke] {
        guard let layout = previewLayout(for: g, in: rect, padding: padding) else { return [] }
        let originX = layout.originX
        let baselineY = layout.baselineY
        let scale = layout.scale
        let baseWidth = max(1.2, scale * 0.11)

        var out: [InkStroke] = []
        for (i, pts) in g.strokes.enumerated() {
            let mapped = pts.map {
                CGPoint(x: originX + $0.x * scale, y: baselineY - $0.y * scale)
            }
            if mapped.count == 1 {
                out.append(InkStroke(points: mapped, isDot: true,
                                     dotRadius: max(1.2, scale * 0.07)))
            } else {
                var stroke = InkStroke(points: mapped)
                if let ws = g.widths, i < ws.count, ws[i].count == pts.count {
                    stroke.widths = ws[i].map { max(1.0, $0 * scale * 0.7 + baseWidth * 0.4) }
                }
                out.append(stroke)
            }
        }
        return out
    }

    // MARK: - Lookup

    private func pickChar(_ ch: Character) -> PersonalGlyph? {
        let key = String(ch)
        let direct = data.glyphs[key]
        let resolvedKey = direct != nil ? key : ch.lowercased().first.map(String.init)
        let list = direct ?? resolvedKey.flatMap { data.glyphs[$0] }
        guard let list, !list.isEmpty, let rk = resolvedKey else { return nil }
        // Choose an actual captured variant. Sampling a new PDM shape on
        // every lookup changed letter widths between measurement and layout,
        // and deformed samples even with natural variation switched off.
        let idx = StyleRL.shared.pickVariantIndex(key: "c:\(rk)", glyphs: list, letterCount: 1)
        return list[idx]
    }

    private func pickWord(_ word: String) -> PersonalGlyph? {
        let key = normalize(word)
        guard let list = data.words[key], !list.isEmpty else { return nil }
        let idx = StyleRL.shared.pickVariantIndex(key: "w:\(key)", glyphs: list,
                                                  letterCount: max(1, key.count))
        return list[idx]
    }

    func hasWord(_ word: String) -> Bool { data.words[normalize(word)] != nil }
    func hasChar(_ ch: Character) -> Bool {
        data.glyphs[String(ch)] != nil
            || ch.lowercased().first.map { data.glyphs[String($0)] != nil } == true
    }

    // MARK: - Composition

    private struct SeededRNG {
        private var state: UInt64
        init(seed: UInt64) {
            self.state = seed == 0 ? 0x9E3779B97F4A7C15 : seed
        }
        mutating func nextUnit() -> CGFloat {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            z ^= z >> 31
            return CGFloat(Double(z >> 11) / Double(1 << 53))
        }
        mutating func nextSigned() -> CGFloat { nextUnit() * 2 - 1 }
    }

    private func compose(_ raw: PersonalGlyph,
                         originX: CGFloat, baselineY: CGFloat,
                         size: CGFloat, messiness: CGFloat,
                         source: WordInkSource = .letters,
                         confidenceOverride: CGFloat? = nil,
                         includeTrailingGap: Bool = true,
                         seed: UInt64? = nil) -> (strokes: [InkStroke], advance: CGFloat) {
        let style = StyleRL.shared.active
        let m = min(1, max(0, messiness))
        let g = (seed != nil && m == 0)
            ? raw
            : SigmaLognormal.retime(raw, variability: 0.45 + m * 0.5)

        let rSize: CGFloat
        let rWobble: CGFloat
        let rTempo: CGFloat
        if let seed {
            var rng = SeededRNG(seed: seed ^ 0xA0761D6478BD642F)
            rSize = m > 0 ? rng.nextSigned() * 0.5 : 0
            rWobble = m > 0 ? rng.nextSigned() * 0.8 : 0
            rTempo = m > 0 ? rng.nextSigned() : 0
        } else {
            rSize = CGFloat.random(in: -0.5...0.5)
            rWobble = CGFloat.random(in: -0.8...0.8)
            rTempo = CGFloat.random(in: -1...1)
        }

        // Size stays nearly locked — tiny breathing only. Big size jumps read as bad training.
        let sz = size * (1 + rSize * 0.02 * m)
        // Horizontal nudge only. Vertical jump per glyph is what made letters look "up/down".
        let wobbleX = rWobble * 0.9 * m
        let baseWidth = max(1.5, size * 0.11)
        var tempoScale = Double(sqrt(max(0.05, sz / max(10, g.refSize ?? 95))))
        tempoScale *= Double(1 + rTempo * style.tempoJitter)
        var result: [InkStroke] = []

        func toView(_ u: CGPoint) -> CGPoint {
            // The capture already contains the writer's natural irregularity.
            // One transform per glyph preserves curves; independent point
            // noise turned smooth Pencil strokes into serrated edges.
            return CGPoint(x: originX + u.x * sz + wobbleX * 0.15,
                           y: baselineY - u.y * sz)
        }
        func viewWidth(_ wn: CGFloat) -> CGFloat {
            max(1.1, (wn * sz * 0.90 + baseWidth * 0.10) * style.pressureGain)
        }

        for (i, pts) in g.strokes.enumerated() {
            let ws = g.widths.flatMap { i < $0.count ? $0[i] : nil }
            let dur = g.durations.flatMap { i < $0.count ? $0[i] : nil }
            let gap = g.gaps.flatMap { i < $0.count ? $0[i] : nil }
            let times = g.pointTimes.flatMap { i < $0.count ? $0[i] : nil }
            var stroke: InkStroke
            if pts.count == 1 {
                stroke = InkStroke(points: [toView(pts[0])],
                                   isDot: true, dotRadius: max(1.4, size * 0.07))
            } else {
                stroke = InkStroke(points: pts.map(toView))
                if let ws, ws.count == pts.count {
                    stroke.widths = ws.map(viewWidth)
                }
                if let dur, dur > 0.02 { stroke.duration = dur * tempoScale }
            }
            if let gap, i > 0 { stroke.pauseBefore = gap * (0.5 + 0.5 * tempoScale) }
            if let times, times.count == pts.count {
                stroke.pointTimes = times.map { $0 * tempoScale }
            }
            if let values = g.forces, i < values.count { stroke.forces = values[i] }
            if let values = g.altitudes, i < values.count { stroke.altitudes = values[i] }
            if let values = g.azimuths, i < values.count { stroke.azimuths = values[i] }
            stroke.source = source
            stroke.confidence = confidenceOverride ?? {
                switch source {
                case .exact: return 1
                case .fragments: return 0.82
                case .vae: return 0.66
                case .letters: return 1
                }
            }()
            result.append(stroke)
        }

        let gap = (source == .exact && !includeTrailingGap) ? 0 : compositionGap
        return (result, (g.width + gap) * sz)
    }

    /// Normal replies echo an exact captured word, otherwise the caller composes
    /// saved letters. Cropped fragments and latent shapes are experimental and
    /// require explicit opt-in; they cannot establish the identity of unseen ink.
    func inkStrokes(forWord word: String,
                    originX: CGFloat, baselineY: CGFloat,
                    size: CGFloat, messiness: CGFloat,
                    allowSynthesis: Bool = false,
                    includeTrailingGap: Bool = false) -> (strokes: [InkStroke], advance: CGFloat)? {
        guard let (g, source) = resolveWordGlyph(word, allowSynthesis: allowSynthesis) else {
            return nil
        }
        return compose(g, originX: originX, baselineY: baselineY, size: size,
                       messiness: messiness, source: source,
                       includeTrailingGap: source != .exact || includeTrailingGap)
    }

    /// Flow-mode overload for whole-word lookup/synthesis.
    func inkStrokes(forWord word: String,
                    originX: CGFloat, baselineY: CGFloat,
                    size: CGFloat, messiness: CGFloat,
                    allowSynthesis: Bool = false,
                    flowMode: HandwritingFlowMode,
                    seed: UInt64) -> (strokes: [InkStroke], advance: CGFloat)? {
        if flowMode == .strict {
            return inkStrokes(forWord: word, originX: originX, baselineY: baselineY,
                              size: size, messiness: messiness,
                              allowSynthesis: allowSynthesis)
        }
        guard let resolved = resolveNaturalWord(word, messiness: messiness, seed: seed) else {
            return nil
        }
        return compose(resolved.glyph, originX: originX, baselineY: baselineY,
                       size: size, messiness: messiness, source: resolved.source,
                       includeTrailingGap: resolved.source != .exact,
                       seed: seed)
    }

    /// A single trained character in the user's hand, or nil.
    func inkStrokes(for ch: Character,
                    originX: CGFloat, baselineY: CGFloat,
                    size: CGFloat, messiness: CGFloat) -> (strokes: [InkStroke], advance: CGFloat)? {
        guard let g = pickChar(ch) else { return nil }
        // LINE TRUST: render the letter at the size it was trained relative to
        // the guide lines — no isolatedGain rescale, no ZoneFit zone stretch.
        // Statistical resizing/stretching distorted trained letterforms.
        // Character-aware reseat: baseline-snapping a math symbol here would
        // undo its anchor and drop "=" onto the line.
        let unified = GlyphAlign.reseat(InkUnity.shared.unify(g, source: .letters),
                                        forChar: ch)
        return compose(unified, originX: originX, baselineY: baselineY, size: size,
                       messiness: messiness, source: .letters)
    }

    /// Flow-mode overload for single characters (uses PDM/micro-variation or
    /// `HandwritingStyleTransfer` for unseen characters when in `.natural` mode).
    func inkStrokes(for ch: Character,
                    originX: CGFloat, baselineY: CGFloat,
                    size: CGFloat, messiness: CGFloat,
                    flowMode: HandwritingFlowMode,
                    seed: UInt64) -> (strokes: [InkStroke], advance: CGFloat)? {
        if flowMode == .strict {
            return inkStrokes(for: ch, originX: originX, baselineY: baselineY,
                              size: size, messiness: messiness)
        }
        guard let resolved = resolveNaturalChar(ch, messiness: messiness, seed: seed) else {
            return nil
        }
        return compose(resolved.glyph, originX: originX, baselineY: baselineY,
                       size: size, messiness: messiness, source: resolved.source,
                       confidenceOverride: resolved.confidence,
                       includeTrailingGap: true,
                       seed: seed)
    }

    var compositionGap: CGFloat {
        // Isolated samples have no captured inter-letter connection. Preserve
        // readable space even when whole-word training contains cursive ink.
        StrokeFont.letterSpacing
    }

    func advance(_ ch: Character, size: CGFloat) -> CGFloat? {
        pickChar(ch).map { ($0.width + compositionGap) * size }
    }

    func wordAdvance(_ word: String, size: CGFloat,
                     allowSynthesis: Bool = false,
                     includeTrailingGap: Bool = false) -> CGFloat? {
        resolveWordGlyph(word, allowSynthesis: allowSynthesis).map {
            let gap = ($0.source == .exact && !includeTrailingGap) ? 0 : compositionGap
            return ($0.glyph.width + gap) * size
        }
    }

    // MARK: - Natural-flow glyph resolution (slot-cacheable & deterministic)

    func resolveNaturalChar(_ ch: Character,
                            messiness: CGFloat,
                            seed: UInt64) -> (glyph: PersonalGlyph, confidence: CGFloat, source: WordInkSource)? {
        let key = String(ch)
        let direct = data.glyphs[key]
        let resolvedKey = direct != nil ? key : ch.lowercased().first.map(String.init)
        let list = direct ?? resolvedKey.flatMap { data.glyphs[$0] }

        if let list, !list.isEmpty, let rk = resolvedKey {
            var chosen: PersonalGlyph
            if messiness <= 0 {
                chosen = list[0]
            } else if list.count >= 2,
                      let sampled = GlyphPDM.shared.sample(
                          key: "c:\(rk)", seed: seed, forChar: ch,
                          messiness: messiness, variants: list
                      ) {
                chosen = sampled
            } else {
                let idx = Int(seed % UInt64(list.count))
                chosen = list.count == 1
                    ? Self.applyAllographMicroVariation(list[0], char: ch, messiness: messiness, seed: seed)
                    : list[idx]
            }
            let unified = GlyphAlign.reseat(InkUnity.shared.unify(chosen, source: .letters), forChar: ch)
            return (unified, 1.0, .letters)
        }

        if let synth = HandwritingStyleTransfer.synthesizeGlyph(
            for: ch,
            style: styleDescriptor,
            corpusGlyphs: data.glyphs,
            messiness: messiness,
            seed: seed
        ) {
            return (synth, 0.75, .letters)
        }
        return nil
    }

    func resolveNaturalWord(_ word: String,
                            messiness: CGFloat,
                            seed: UInt64) -> (glyph: PersonalGlyph, source: WordInkSource)? {
        let key = normalize(word)
        if let list = data.words[key], !list.isEmpty {
            let idx = messiness <= 0 ? 0 : Int(seed % UInt64(list.count))
            return (list[idx], .exact)
        }
        if key.count >= 2, key.allSatisfy(\.isLetter),
           let stitched = FragmentBank.shared.stitch(
               key, connectedness: profile.connectedness, deterministic: messiness <= 0
           ) {
            let unified = finalizeSynthesizedWord(stitched, key: key, source: .fragments)
            return (unified, .fragments)
        }
        if messiness > 0, let vae = synthesizeWithVAE(key) {
            let unified = finalizeSynthesizedWord(vae, key: key, source: .vae)
            return (unified, .vae)
        }
        return nil
    }

    func composeResolved(_ glyph: PersonalGlyph,
                         source: WordInkSource,
                         confidence: CGFloat,
                         originX: CGFloat, baselineY: CGFloat,
                         size: CGFloat, messiness: CGFloat,
                         includeTrailingGap: Bool,
                         seed: UInt64) -> (strokes: [InkStroke], advance: CGFloat) {
        compose(glyph, originX: originX, baselineY: baselineY, size: size,
                messiness: messiness, source: source,
                confidenceOverride: confidence,
                includeTrailingGap: includeTrailingGap,
                seed: seed)
    }

    private func finalizeSynthesizedWord(_ raw: PersonalGlyph, key: String, source: WordInkSource) -> PersonalGlyph {
        var glyph = raw
        if let target = corpusBodyTarget,
           let body = ScaleConsensus.bodyHeight(word: key, glyph: glyph)
            ?? GlyphAlign.bodyHeight(glyph), body > 0.2 {
            let s = min(1.35, max(0.72, target / body))
            if abs(s - 1) > 0.06 {
                glyph = ScaleConsensus.apply(s, to: glyph)
            }
        }
        glyph = InkUnity.shared.unify(glyph, source: source)
        glyph = GlyphAlign.reseat(glyph, forWord: key)
        return Self.isValid(glyph) ? glyph : raw
    }

    private static func applyAllographMicroVariation(_ glyph: PersonalGlyph,
                                                     char ch: Character,
                                                     messiness: CGFloat,
                                                     seed: UInt64) -> PersonalGlyph {
        let m = min(1, max(0, messiness))
        guard m > 0 else { return glyph }
        guard case .letter = GlyphAlign.role(for: ch) else { return glyph }

        var rng = SeededRNG(seed: seed ^ 0x517CC1B727220A95)
        let wx = 1 + rng.nextSigned() * 0.032 * m
        let entryTilt = rng.nextSigned() * 0.025 * m
        let exitTilt = rng.nextSigned() * 0.025 * m
        let midWaveX = rng.nextSigned() * 0.024 * m
        let midWaveY = rng.nextSigned() * 0.020 * m

        var newStrokes: [[CGPoint]] = []
        newStrokes.reserveCapacity(glyph.strokes.count)
        for pts in glyph.strokes {
            guard pts.count >= 3 else {
                newStrokes.append(pts.map { CGPoint(x: $0.x * wx, y: $0.y) })
                continue
            }
            var lengths: [CGFloat] = [0]
            lengths.reserveCapacity(pts.count)
            for i in 1..<pts.count {
                lengths.append(lengths[i - 1] + hypot(pts[i].x - pts[i - 1].x,
                                                      pts[i].y - pts[i - 1].y))
            }
            let total = max(1e-4, lengths.last ?? 1)
            var out: [CGPoint] = []
            out.reserveCapacity(pts.count)
            for (i, p) in pts.enumerated() {
                let s = lengths[i] / total
                let entryW = (1 - s) * (1 - s) * (1 - s)
                let exitW = s * s * s
                let env = sin(.pi * s)
                let dx = entryTilt * entryW + exitTilt * exitW + midWaveX * env
                let dy = midWaveY * env * sin(2 * .pi * s)
                out.append(CGPoint(x: p.x * wx + dx, y: p.y + dy))
            }
            newStrokes.append(out)
        }
        var varied = glyph
        varied.strokes = newStrokes
        varied.width = max(0.1, glyph.width * wx)
        let reseated = GlyphAlign.reseat(varied, forChar: ch)
        return isValid(reseated) ? reseated : glyph
    }

    /// Coverage of the normal reply path: exact words or explicitly saved letters.
    func inkCoverage(of word: String) -> CGFloat {
        let key = normalize(word)
        if data.words[key] != nil { return 1 }
        guard !key.isEmpty else { return 0 }
        return CGFloat(key.filter { hasChar($0) }.count) / CGFloat(key.count)
    }

    var trainedWordList: [String] { Array(data.words.keys) }

    private var vaeCache: [String: (PersonalGlyph, WordInkSource)] = [:]

    private func resolveWordGlyph(_ word: String,
                                  allowSynthesis: Bool = false)
        -> (glyph: PersonalGlyph, source: WordInkSource)? {
        let key = normalize(word)
        if let cached = vaeCache[key] {
            // Experimental fragments and generated shapes cannot leak into normal replies.
            if allowSynthesis || cached.1 == .exact { return cached }
        }

        var resolved: (PersonalGlyph, WordInkSource)?

        if let g = pickWord(word) {
            resolved = (g, .exact)
        } else if allowSynthesis, key.count >= 2, key.allSatisfy(\.isLetter),
                  let g = FragmentBank.shared.stitch(key, connectedness: profile.connectedness) {
            resolved = (g, .fragments)
        } else if allowSynthesis, let g = synthesizeWithVAE(key) {
            resolved = (g, .vae)
        }

        guard let resolved else { return nil }
        var glyph = resolved.0
        let source = resolved.1
        // LINE TRUST APPLIES TO CAPTURES, NOT ASSEMBLIES. An exact word was
        // written against the guides, so its size is the user's own and is
        // never touched. A stitched or synthesized word is built from pieces
        // of whatever donors happened to match, so it inherits their size —
        // that is why an assembled word like "fighting" rendered noticeably
        // smaller than the trained words around it. Normalize it to the
        // hand's own body height instead.
        if source != .exact, let target = corpusBodyTarget,
           let body = ScaleConsensus.bodyHeight(word: key, glyph: glyph)
            ?? GlyphAlign.bodyHeight(glyph), body > 0.2 {
            let s = min(1.35, max(0.72, target / body))
            if abs(s - 1) > 0.06 {
                glyph = ScaleConsensus.apply(s, to: glyph)
            }
        }
        glyph = InkUnity.shared.unify(glyph, source: source)
        // Morph can nudge baseline — reseat so the line stays level.
        // (Shift only. ZoneFit zone-stretching is deliberately gone: locally
        // warping ascenders/descenders skewed the user's letterforms.)
        // Word-aware: the key's letters decide descender handling.
        glyph = GlyphAlign.reseat(glyph, forWord: key)
        // A morph that produced non-finite geometry would render as a moving
        // pen with no ink — fall back to the un-morphed resolved glyph.
        if !Self.isValid(glyph) { glyph = resolved.0 }
        if vaeCache.count > 64 { vaeCache.removeAll(keepingCapacity: true) }
        vaeCache[key] = (glyph, source)
        return (glyph, source)
    }

    private func synthesizeWithVAE(_ key: String) -> PersonalGlyph? {
        guard StrokeVAE.shared.isReady,
              key.count >= 2,
              key.allSatisfy(\.isLetter) else { return nil }

        var pairs: [(Character, PersonalGlyph)] = []
        for ch in key {
            guard let g = peekChar(ch) else { return nil }
            pairs.append((ch, g))
        }
        return StrokeVAE.shared.synthesizeWord(key,
                                               letterGlyphs: pairs,
                                               connectedness: profile.connectedness)
    }

    /// Drop cached morphs at the start of a reply.
    func clearVAECache() { vaeCache.removeAll(keepingCapacity: true) }

    /// Variant pick without recording a StyleRL episode arm (for VAE packing).
    private func peekChar(_ ch: Character) -> PersonalGlyph? {
        let key = String(ch)
        let direct = data.glyphs[key]
        let resolvedKey = direct != nil ? key : ch.lowercased().first.map(String.init)
        let list = direct ?? resolvedKey.flatMap { data.glyphs[$0] }
        guard let list, !list.isEmpty else { return nil }
        if list.count >= 2, let rk = resolvedKey,
           let sampled = GlyphPDM.shared.sample(key: "c:\(rk)", variants: list) {
            return sampled
        }
        return list.randomElement()
    }

    // MARK: - Export / import

    /// File extension for shared glyph banks (JSON body = `PersonalFontData`).
    static let glyphBankExtension = "penpalglyphs"

    /// Writes the in-memory bank to `url`. Prefer this over copying disk so a
    /// pending debounced save cannot export a stale snapshot.
    func exportGlyphBank(to url: URL) throws {
        guard hasTraining else { throw GlyphBankError.empty }
        let encoded = try JSONEncoder().encode(data)
        try encoded.write(to: url, options: .atomic)
    }

    /// Replaces the active hand's glyph bank from a shared file, then reloads
    /// so fragments / VAE / ligatures rebuild from the imported samples.
    func installGlyphBank(from url: URL) throws {
        let bank = try Self.decodeGlyphBank(from: url)
        saver.cancel()
        let encoded = try JSONEncoder().encode(bank)
        try encoded.write(to: fileURL, options: .atomic)
        reloadForActiveHand()
    }

    /// Decodes a shared bank into `directory` without touching the active hand.
    /// Caller activates the profile afterward so reload picks it up.
    static func writeGlyphBank(from url: URL, toHandDirectory directory: URL) throws {
        let bank = try decodeGlyphBank(from: url)
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("personal_font.json")
        let encoded = try JSONEncoder().encode(bank)
        try encoded.write(to: target, options: .atomic)
    }

    private static func decodeGlyphBank(from url: URL) throws -> PersonalFontData {
        let raw: Data
        do {
            raw = try Data(contentsOf: url)
        } catch {
            throw GlyphBankError.unreadable(error)
        }
        if let decoded = try? JSONDecoder().decode(PersonalFontData.self, from: raw),
           !(decoded.glyphs.isEmpty && decoded.words.isEmpty) {
            return decoded
        }
        // Accept a raw v1 letters-only map (same migration as load).
        if let v1 = try? JSONDecoder().decode([String: PersonalGlyph].self, from: raw),
           !v1.isEmpty {
            return PersonalFontData(schemaVersion: 4,
                                    glyphs: v1.mapValues { [$0] },
                                    words: [:],
                                    profile: nil)
        }
        throw GlyphBankError.invalidFormat
    }

    // MARK: - Persistence

    private let saver = DebouncedSaver()

    private func save() {
        let snapshot = data
        let url = fileURL
        saver.schedule {
            DebouncedSaver.write(snapshot, to: url, label: "PersonalFontStore")
        }
    }

    private func load() {
        guard let raw = try? Data(contentsOf: fileURL) else {
            return
        }
        if let decoded = try? JSONDecoder().decode(PersonalFontData.self, from: raw) {
            data = decoded
        } else if let v1 = try? JSONDecoder().decode([String: PersonalGlyph].self, from: raw) {
            // Migrate the old single-variant, letters-only format.
            data.glyphs = v1.mapValues { [$0] }
            save()
        }
        var pruned = false
        let styleTransferTag = GlyphProvenance.styleTransfer.rawValue
        for key in Array(data.glyphs.keys) {
            guard var variants = data.glyphs[key] else { continue }
            let kept = variants.filter { $0.inputSource != styleTransferTag }
            if kept.count != variants.count {
                variants = kept
                pruned = true
            }
            if variants.count > Self.maxVariants {
                variants = Array(variants.suffix(Self.maxVariants))
                pruned = true
            }
            data.glyphs[key] = variants.isEmpty ? nil : variants
        }
        for key in Array(data.words.keys) {
            guard var variants = data.words[key] else { continue }
            // Purge legacy paragraph-trainer captures and never persist style_transfer.
            let kept = variants.filter {
                $0.paragraphCaptureID == nil && $0.inputSource != styleTransferTag
            }
            if kept.count != variants.count {
                variants = kept
                pruned = true
            }
            if variants.count > Self.maxVariants {
                variants = Array(variants.suffix(Self.maxVariants))
                pruned = true
            }
            data.words[key] = variants.isEmpty ? nil : variants
        }
        if pruned {
            rebuildDerivedModels()
            save()
        }
        StrokeVAE.shared.bootstrapIfNeeded(words: data.words)
        FragmentBank.shared.bootstrap(words: data.words)
        LigatureEngine.shared.bootstrap(words: data.words)
        HandMetrics.active = ScaleConsensus.handMetrics(words: data.words)
        realignStoredGlyphsIfNeeded()
        applyScaleConsensusIfNeeded()
        // Recalculate legacy profiles too: the old formula classified one
        // stroke per letter as fully cursive. Captured geometry stays intact.
        rebuildProfile()
    }

    /// One-shot migration: cross-calibrate all existing captures so the same
    /// letter has the same body size everywhere. New captures get calibrated
    /// on the way in (addWord), so this only needs to run once.
    private func applyScaleConsensusIfNeeded() {
        // v2: v1 ran with the whole-word column measure (ascender-heavy words
        // mis-corrected) and without tittle exclusion — re-solve with the
        // letter-aware, dot-blind measurement. Uniform rescales are lossless,
        // so re-running recovers rather than compounds.
        // v3: part-aware measurement — b/d/g/h/p/q/y now vote with their body
        // part, nearly doubling the letters that constrain the joint solve.
        // Words that previously had no x-body letters ("body", "hug") were
        // unconstrained and could drift; re-solving picks them up.
        let flag = "penpal.scaleConsensus.v3"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }
        UserDefaults.standard.set(true, forKey: flag)

        let result = ScaleConsensus.solve(words: data.words, chars: data.glyphs)
        guard result.changed else { return }
        for (key, scales) in result.wordScales {
            guard var list = data.words[key], list.count == scales.count else { continue }
            for i in list.indices where abs(scales[i] - 1) > 0.04 {
                list[i] = GlyphAlign.reseat(ScaleConsensus.apply(scales[i], to: list[i]))
            }
            data.words[key] = list
        }
        for (key, scales) in result.charScales {
            guard var list = data.glyphs[key], list.count == scales.count else { continue }
            for i in list.indices where abs(scales[i] - 1) > 0.04 {
                list[i] = GlyphAlign.reseat(ScaleConsensus.apply(scales[i], to: list[i]))
            }
            data.glyphs[key] = list
        }
        invalidateConsensus()
        // Fragments/VAE/critic/kerning/PDM were built from pre-consensus glyphs.
        rebuildDerivedModels()
        OpticalKern.invalidateAll()
        GlyphPDM.shared.invalidateAll()
        save()
    }

    /// One-shot migration: v1 samples weren't auto-aligned; v2 widened the
    /// word-scale clamp; v3 fixes tall-letter normalization (bowl-scaled
    /// b/d/h/k, caps/digits to cap height instead of being squashed);
    /// v4 re-runs CHARS ONLY with punctuation height classes (?/! were
    /// squashed to x-height) and learned HandMetrics targets; v5 adds the
    /// tittle exclusion (i/j dots inflated height → stems shrunk) and line
    /// trust. Words are deliberately NOT re-run through the quantile fit —
    /// it would re-squash ascender-heavy words; their scale is owned by
    /// ScaleConsensus.
    /// v7 introduces math-symbol and digit ANCHORING: symbols are placed at a
    /// canonical center/height instead of keeping whatever offset and scale
    /// their capture happened to have. Re-running is lossless (a glyph already
    /// at its anchor is left untouched), so this repairs banks trained before
    /// the rule existed — no retraining needed.
    /// v8: capital G/J/P/Q/Y were classified through lowercased() and seated
    /// like descenders (ink hanging below the baseline). snapBaseline now
    /// keys descender class off lowercase only; re-normalizing reseats any
    /// capitals stored with the old placement.
    private func realignStoredGlyphsIfNeeded() {
        // v9: word units realign with WORD-AWARE descender handling — short
        // units like "ing" sat at the auto-detect threshold and, when it
        // missed, were stored floating above the line (raised "ng" in
        // replies). Only descender-containing words are touched.
        let flag = "penpal.glyphsAligned.v9"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }
        let firstRun = !UserDefaults.standard.bool(forKey: "penpal.glyphsAligned.v3")
        for (key, list) in data.glyphs {
            let ch = key.first
            data.glyphs[key] = list.map { GlyphAlign.normalize($0, forChar: ch) }
        }
        if firstRun {
            for (key, list) in data.words {
                data.words[key] = list.map { GlyphAlign.normalize($0, forChar: nil) }
            }
        }
        for (key, list) in data.words where GlyphAlign.wordHasDescender(key) {
            data.words[key] = list.map { GlyphAlign.normalize($0, forWord: key) }
        }
        UserDefaults.standard.set(true, forKey: flag)
        UserDefaults.standard.set(true, forKey: "penpal.glyphsAligned.v3")
        // Fragments/VAE/critic/kerning/PDM were built from the old-scale glyphs.
        rebuildDerivedModels()
        OpticalKern.invalidateAll()
        GlyphPDM.shared.invalidateAll()
        save()
    }
}
