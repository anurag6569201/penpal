//
//  HandwritingChallengerR3Tests.swift
//  penpalTests
//
//  Gate 2 Empirical Challenger regression tests for R3:
//  1. QuickCaptureTrainer.harvest boundary & adversarial inputs
//  2. CanvasHandwritingHarvester ring-buffer, profile isolation, punctuation,
//     confidence/width/length gates, and StrokeFingerprint quantization
//  3. InkRecognizer.recognizeWords edge cases & coordinate/sorting invariants
//

import XCTest
import CoreGraphics
import PencilKit
import UIKit
@testable import penpal

@MainActor
final class HandwritingChallengerR3Tests: XCTestCase {

    private var savedPassiveLearning: Bool?
    private var savedNaturalFlow: Bool?

    override func setUp() {
        super.setUp()
        let s = HandwritingSettings.shared
        savedPassiveLearning = s.passiveHandwritingLearning
        savedNaturalFlow = s.naturalHandwritingFlow
        s.passiveHandwritingLearning = true
        s.naturalHandwritingFlow = true
        CanvasHandwritingHarvester.resetDeduplicationCache()
    }

    override func tearDown() {
        if let savedPassiveLearning {
            HandwritingSettings.shared.passiveHandwritingLearning = savedPassiveLearning
        }
        if let savedNaturalFlow {
            HandwritingSettings.shared.naturalHandwritingFlow = savedNaturalFlow
        }
        CanvasHandwritingHarvester.resetDeduplicationCache()
        super.tearDown()
    }

    private func withIsolatedHand(
        named name: String = "ChallengerR3",
        _ body: (PersonalFontStore) throws -> Void
    ) throws {
        let profiles = HandProfiles.shared
        let original = try XCTUnwrap(profiles.activeID)
        let fixture = profiles.addProfile(named: name)
        profiles.activate(fixture.id)
        defer {
            profiles.activate(original)
            profiles.delete(fixture.id)
        }
        StyleRL.shared.beginEpisode(explore: false)
        try body(PersonalFontStore.shared)
    }

    /// Builds a single-word PKStroke array with explicit horizontal scaling
    /// (for testing width-prior bounds `< 0.45x` and `> 1.65x`).
    private func scaledWordStrokes(
        _ word: String,
        originX: CGFloat,
        baselineY: CGFloat,
        xHeight: CGFloat,
        widthMultiplier: CGFloat,
        startDate: Date
    ) -> (strokes: [PKStroke], bounds: CGRect) {
        let built = HandwritingFixtures.pkStrokesForLine(
            word,
            hand: .handB,
            originX: originX,
            baselineY: baselineY,
            xHeight: xHeight,
            lineIndex: 0,
            startDate: startDate
        )
        let rawBox = built.strokes.reduce(CGRect.null) { $0.union($1.renderBounds) }
        guard !rawBox.isNull else { return ([], .null) }
        let scaled = built.strokes.enumerated().map { idx, s -> PKStroke in
            let pts = s.path.map { p -> CGPoint in
                CGPoint(
                    x: originX + (p.location.x - originX) * widthMultiplier,
                    y: p.location.y
                )
            }
            return HandwritingFixtures.makeRawPKStroke(
                points: pts,
                date: startDate.addingTimeInterval(Double(idx) * 0.05),
                width: 3.5
            )
        }
        let box = scaled.reduce(CGRect.null) { $0.union($1.renderBounds) }
        return (scaled, box)
    }

    // MARK: - 1. QuickCaptureTrainer.harvest Probes

    func testQuickCapturePromptTotalNonSpaceCharactersWithinBudget() {
        let totalNonSpace = QuickCapturePrompt.all
            .map { $0.fullText.filter { !$0.isWhitespace }.count }
            .reduce(0, +)
        XCTAssertEqual(QuickCapturePrompt.all.count, 3)
        XCTAssertLessThanOrEqual(totalNonSpace, 85,
            "QuickCapturePrompt.all exceeded 85 non-space characters (\(totalNonSpace))")
    }

    func testQuickCaptureEmptyAndSingleDotStrokesDoNotPolluteBank() throws {
        try withIsolatedHand(named: "QCEmptyDot") { store in
            // Empty strokes
            for prompt in QuickCapturePrompt.all {
                let emptySummary = QuickCaptureTrainer.harvest(
                    strokes: [],
                    promptText: prompt.fullText,
                    lineBaselines: [80, 148],
                    xHeightHint: 20,
                    store: store
                )
                XCTAssertEqual(emptySummary, HarvestSummary())
            }
            XCTAssertTrue(store.trainedWords.isEmpty)
            XCTAssertTrue(store.trainedChars.isEmpty)

            // Micro single-dot stroke (0.3pt)
            let microDot = HandwritingFixtures.makeRawPKStroke(
                points: [CGPoint(x: 60, y: 80), CGPoint(x: 60.3, y: 80.3)],
                date: Date(timeIntervalSince1970: 1_700_100_000),
                width: 3.5
            )
            XCTAssertEqual(QuickCaptureTrainer.harvest(
                strokes: [microDot],
                promptText: QuickCapturePrompt.all[0].fullText,
                lineBaselines: [80, 148],
                xHeightHint: 20,
                store: store
            ), HarvestSummary())
            XCTAssertEqual(QuickCaptureTrainer.harvest(
                strokes: [microDot],
                promptText: QuickCapturePrompt.all[2].fullText,
                lineBaselines: [80, 148],
                xHeightHint: 20,
                store: store
            ), HarvestSummary())

            // Small 1.5pt tap dot: rejected in prose mode, must also be rejected in symbol mode (Prompt #3)
            let tapDot = HandwritingFixtures.makeRawPKStroke(
                points: [CGPoint(x: 80, y: 80), CGPoint(x: 81.5, y: 81.5)],
                date: Date(timeIntervalSince1970: 1_700_100_010),
                width: 3.5
            )
            let proseDotSummary = QuickCaptureTrainer.harvest(
                strokes: [tapDot],
                promptText: QuickCapturePrompt.all[0].fullText,
                lineBaselines: [80, 148],
                xHeightHint: 20,
                store: store
            )
            XCTAssertEqual(proseDotSummary, HarvestSummary())

            let symbolDotSummary = QuickCaptureTrainer.harvest(
                strokes: [tapDot],
                promptText: QuickCapturePrompt.all[2].fullText,
                lineBaselines: [80, 148],
                xHeightHint: 20,
                store: store
            )
            XCTAssertEqual(symbolDotSummary.charsSaved, 0,
                "A single 1.5pt dot stroke must not be harvested as a character on Prompt #3")
            XCTAssertEqual(store.variantCount(forChar: "H"), 0)
        }
    }

    func testQuickCaptureSingleWordAndSkippedLineAlignment() throws {
        try withIsolatedHand(named: "QCSingleWordSkip") { store in
            let p1 = QuickCapturePrompt.all[0]
            // User writes ONLY 1 word ("fox") on the second line baseline
            let single = HandwritingFixtures.pkStrokesForLine(
                "fox",
                hand: .handB,
                originX: 40,
                baselineY: 148,
                xHeight: 20,
                lineIndex: 0
            )
            let singleSummary = QuickCaptureTrainer.harvest(
                strokes: single.strokes,
                promptText: p1.fullText,
                lineBaselines: [80, 148],
                xHeightHint: 20,
                recognizedWords: single.wordBoxes,
                store: store
            )
            XCTAssertEqual(singleSummary.wordsSaved, 1)
            XCTAssertTrue(store.hasWord("fox"))
            XCTAssertFalse(store.hasWord("the"))
            XCTAssertFalse(store.hasWord("quick"))
        }

        // User skips line 1 (y=148) and writes lines at y=80 and y=216
        try withIsolatedHand(named: "QCSkipMiddle") { store in
            let p2 = QuickCapturePrompt.all[1]
            let line1 = HandwritingFixtures.pkStrokesForLine(
                p2.lines[0], hand: .handB, originX: 36, baselineY: 80, xHeight: 20, lineIndex: 0
            )
            let line2 = HandwritingFixtures.pkStrokesForLine(
                p2.lines[1], hand: .handB, originX: 36, baselineY: 216, xHeight: 20, lineIndex: 1,
                startDate: line1.endDate.addingTimeInterval(0.3)
            )
            let summary = QuickCaptureTrainer.harvest(
                strokes: line1.strokes + line2.strokes,
                promptText: p2.fullText,
                lineBaselines: [80, 148, 216],
                xHeightHint: 20,
                recognizedWords: line1.wordBoxes + line2.wordBoxes,
                store: store
            )
            XCTAssertGreaterThanOrEqual(summary.wordsSaved, 6)
            XCTAssertTrue(store.hasWord("pack"))
            XCTAssertTrue(store.hasWord("liquor"))
            XCTAssertTrue(store.hasWord("jugs"))
        }
    }

    func testQuickCaptureWrappingTwoPromptLinesOntoThreeWrittenLines() throws {
        try withIsolatedHand(named: "QCWrap3Lines") { store in
            let p1 = QuickCapturePrompt.all[0] // 2 lines in prompt, user wraps onto 3 lines
            let w1 = HandwritingFixtures.pkStrokesForLine(
                "the quick brown", hand: .handB, originX: 36, baselineY: 80, xHeight: 20, lineIndex: 0
            )
            let w2 = HandwritingFixtures.pkStrokesForLine(
                "fox jumps over", hand: .handB, originX: 36, baselineY: 148, xHeight: 20, lineIndex: 1,
                startDate: w1.endDate.addingTimeInterval(0.3)
            )
            let w3 = HandwritingFixtures.pkStrokesForLine(
                "a lazy dog", hand: .handB, originX: 36, baselineY: 216, xHeight: 20, lineIndex: 2,
                startDate: w2.endDate.addingTimeInterval(0.3)
            )
            let summary = QuickCaptureTrainer.harvest(
                strokes: w1.strokes + w2.strokes + w3.strokes,
                promptText: p1.fullText,
                lineBaselines: [80, 148], // only 2 guide lines; 3rd line must still harvest cleanly
                xHeightHint: 20,
                recognizedWords: w1.wordBoxes + w2.wordBoxes + w3.wordBoxes,
                store: store
            )
            XCTAssertGreaterThanOrEqual(summary.wordsSaved, 7)
            for expected in ["the", "quick", "brown", "fox", "jumps", "over", "lazy", "dog"] {
                XCTAssertTrue(store.hasWord(expected), "Wrapped 3-line harvest missed '\(expected)'")
            }
            XCTAssertGreaterThan(store.variantCount(forChar: "a"), 0)
        }
    }

    func testQuickCaptureOutOfRangeLineBaselinesDoNotSnapFalsely() throws {
        // Non-descender line written at y=80 (xHeight=20) with out-of-range baselines > 0.4 * xHeight away
        try withIsolatedHand(named: "QCOutOfRangeNoSnap") { storeNoGuide in
            let built = HandwritingFixtures.pkStrokesForLine(
                "the brown fox", hand: .handB, originX: 36, baselineY: 80, xHeight: 20, lineIndex: 0
            )
            let summaryNil = QuickCaptureTrainer.harvest(
                strokes: built.strokes,
                promptText: "the brown fox",
                lineBaselines: nil,
                xHeightHint: 20,
                recognizedWords: built.wordBoxes,
                store: storeNoGuide
            )
            XCTAssertEqual(summaryNil.wordsSaved, 3)

            try withIsolatedHand(named: "QCOutOfRangeWithFarGuide") { storeFarGuide in
                // 92 is 12pt (> 0.4 * 20 = 8pt) away from baseline 80; 220 is 140pt away.
                let summaryFar = QuickCaptureTrainer.harvest(
                    strokes: built.strokes,
                    promptText: "the brown fox",
                    lineBaselines: [92, 220],
                    xHeightHint: 20,
                    recognizedWords: built.wordBoxes,
                    store: storeFarGuide
                )
                XCTAssertEqual(summaryFar.wordsSaved, 3)
                for w in ["the", "brown", "fox"] {
                    let a = try XCTUnwrap(storeNoGuide.variants(forWord: w).first)
                    let b = try XCTUnwrap(storeFarGuide.variants(forWord: w).first)
                    XCTAssertEqual(a.strokes, b.strokes,
                        "Out-of-range baseline (>0.4*xHeight) altered captured strokes for '\(w)'")
                }
            }
        }
    }

    func testQuickCapturePrompt3MultiStrokeOperatorsStayIntactAndMissingOrExtraStrokesDoNotMislabel() throws {
        // 1. Complete Prompt #3 with multi-stroke +, =, ?, ! stays intact
        try withIsolatedHand(named: "QCPrompt3Full") { store in
            let rec = HandwritingFixtures.quickCaptureRecordings(for: .handB, xHeight: 20)[2]
            let summary = QuickCaptureTrainer.harvest(
                strokes: rec.strokes,
                promptText: rec.prompt.fullText,
                lineBaselines: rec.lineBaselines,
                xHeightHint: 20,
                recognizedWords: rec.recognizedWords,
                store: store
            )
            XCTAssertGreaterThanOrEqual(summary.charsSaved, 15)
            XCTAssertEqual(store.variants(forChar: "+").first?.strokes.count, 2)
            XCTAssertEqual(store.variants(forChar: "=").first?.strokes.count, 2)
            XCTAssertEqual(store.variants(forChar: "?").first?.strokes.count, 2)
            XCTAssertEqual(store.variants(forChar: "!").first?.strokes.count, 2)
        }

        // 2. Prompt #3 with missing token ("Hi!" omitted) and accurate recognizedWords:
        // must NOT naively zip "01234" into 'H', 'i', '!'!
        try withIsolatedHand(named: "QCPrompt3Missing") { store in
            let p3 = QuickCapturePrompt.all[2]
            let line1 = HandwritingFixtures.pkStrokesForLine(
                "01234 56789", hand: .handB, originX: 36, baselineY: 80, xHeight: 20, lineIndex: 0
            )
            let line2 = HandwritingFixtures.pkStrokesForLine(
                "+ = ? (x)", hand: .handB, originX: 36, baselineY: 148, xHeight: 20, lineIndex: 1,
                startDate: line1.endDate.addingTimeInterval(0.3)
            )
            _ = QuickCaptureTrainer.harvest(
                strokes: line1.strokes + line2.strokes,
                promptText: p3.fullText,
                lineBaselines: [80, 148],
                xHeightHint: 20,
                recognizedWords: line1.wordBoxes + line2.wordBoxes,
                store: store
            )
            XCTAssertEqual(store.variantCount(forChar: "H"), 0,
                "Missing 'Hi!' caused '0' to be mislabeled as 'H'")
            XCTAssertEqual(store.variantCount(forChar: "i"), 0,
                "Missing 'Hi!' caused '1' to be mislabeled as 'i'")
            XCTAssertEqual(store.variantCount(forChar: "!"), 0,
                "Missing 'Hi!' caused '2' to be mislabeled as '!'")
            XCTAssertGreaterThan(store.variantCount(forChar: "0"), 0)
        }

        // 3. Prompt #3 with an extra stray stroke before line 2 (+ = ? (x)):
        // must NOT shift subsequent characters by +1 index!
        try withIsolatedHand(named: "QCPrompt3ExtraStroke") { store in
            let rec = HandwritingFixtures.quickCaptureRecordings(for: .handB, xHeight: 20)[2]
            let stray = HandwritingFixtures.makeRawPKStroke(
                points: [CGPoint(x: 420, y: 66), CGPoint(x: 424, y: 80)],
                date: Date(timeIntervalSince1970: 1_700_200_000),
                width: 3.5
            )
            _ = QuickCaptureTrainer.harvest(
                strokes: rec.strokes + [stray],
                promptText: rec.prompt.fullText,
                lineBaselines: rec.lineBaselines,
                xHeightHint: 20,
                recognizedWords: rec.recognizedWords,
                store: store
            )
            // '+' must still hold its 2-stroke cross, not get shifted into '9' or '='
            XCTAssertEqual(store.variants(forChar: "+").first?.strokes.count, 2,
                "Extra stroke on Prompt #3 shifted '+' alignment")
            XCTAssertEqual(store.variants(forChar: "=").first?.strokes.count, 2,
                "Extra stroke on Prompt #3 shifted '=' alignment")
        }
    }

    // MARK: - 2. CanvasHandwritingHarvester Probes

    func testCanvasHarvesterRingBufferEvictsBeyond500FingerprintsPerHand() throws {
        try withIsolatedHand(named: "RingBuffer500") { store in
            var allStrokes: [PKStroke] = []
            var allBoxes: [InkRecognizer.RecognizedWordBox] = []
            var date = Date(timeIntervalSince1970: 1_700_300_000)

            // Build 260 2-stroke words ("ll" * 260 -> 520 distinct fingerprints > 500)
            // Use 4-letter words of 2 strokes each (e.g. "lala" built as 2 strokes) so
            // each word satisfies >= 4 letters if on its own line, and 10 words per line.
            for lineIdx in 0..<26 {
                let y = CGFloat(80 + lineIdx * 60)
                var x: CGFloat = 40
                for col in 0..<10 {
                    let s1 = HandwritingFixtures.makeRawPKStroke(
                        points: [
                            CGPoint(x: x, y: y - 22),
                            CGPoint(x: x + 4, y: y - 10),
                            CGPoint(x: x + 8, y: y)
                        ],
                        date: date,
                        width: 3.5
                    )
                    date = date.addingTimeInterval(0.05)
                    let s2 = HandwritingFixtures.makeRawPKStroke(
                        points: [
                            CGPoint(x: x + 14, y: y - 22),
                            CGPoint(x: x + 22, y: y - 12),
                            CGPoint(x: x + 32, y: y)
                        ],
                        date: date,
                        width: 3.5
                    )
                    date = date.addingTimeInterval(0.05)
                    let pair = [s1, s2]
                    let rect = pair.reduce(CGRect.null) { $0.union($1.renderBounds) }
                    allStrokes.append(contentsOf: pair)
                    allBoxes.append(InkRecognizer.RecognizedWordBox(
                        text: "lala",
                        confidence: 0.92,
                        canvasRect: rect,
                        lineIndex: lineIdx
                    ))
                    // Advance >= 3x xHeight between words
                    x = rect.maxX + 40
                    _ = col
                }
            }
            XCTAssertEqual(allStrokes.count, 520)

            let summary = CanvasHandwritingHarvester.harvestRecognizedWords(
                allBoxes,
                from: allStrokes,
                store: store
            )
            XCTAssertGreaterThan(summary.wordsSaved, 0)

            // Earliest 20 strokes were evicted from the 500-entry ring buffer;
            // most recent 500 strokes remain cached/filtered out.
            let evictedSlice = Array(allStrokes.prefix(20))
            let retainedSlice = Array(allStrokes.suffix(500))
            XCTAssertEqual(
                CanvasHandwritingHarvester.filterUnharvested(evictedSlice, excluding: []).count,
                20,
                "Earliest 20 fingerprints beyond 500-cap must be evicted from ring buffer"
            )
            XCTAssertTrue(
                CanvasHandwritingHarvester.filterUnharvested(retainedSlice, excluding: []).isEmpty,
                "Most recent 500 fingerprints must remain deduplicated in ring buffer"
            )
        }
    }

    func testCanvasHarvesterPerHandIsolationWhenSwitchingProfiles() throws {
        let profiles = HandProfiles.shared
        let original = try XCTUnwrap(profiles.activeID)
        let hand1 = profiles.addProfile(named: "ChallengerHand1")
        let hand2 = profiles.addProfile(named: "ChallengerHand2")
        defer {
            profiles.activate(original)
            profiles.delete(hand1.id)
            profiles.delete(hand2.id)
        }

        let built = HandwritingFixtures.pkStrokesForLine(
            "autumn harbor",
            hand: .handB,
            originX: 40,
            baselineY: 80,
            xHeight: 20,
            lineIndex: 0
        )

        // Harvest on Hand 1
        profiles.activate(hand1.id)
        let s1 = CanvasHandwritingHarvester.harvestRecognizedWords(
            built.wordBoxes, from: built.strokes, store: PersonalFontStore.shared
        )
        XCTAssertEqual(s1.wordsSaved, 2)
        XCTAssertTrue(PersonalFontStore.shared.hasWord("autumn"))
        XCTAssertTrue(CanvasHandwritingHarvester.filterUnharvested(built.strokes, excluding: []).isEmpty)

        // Switch to Hand 2: Hand 1's cache & bank must NOT leak into Hand 2
        profiles.activate(hand2.id)
        XCTAssertFalse(PersonalFontStore.shared.hasWord("autumn"))
        XCTAssertEqual(
            CanvasHandwritingHarvester.filterUnharvested(built.strokes, excluding: []).count,
            built.strokes.count,
            "Hand 1 ring-buffer fingerprints falsely blocked Hand 2"
        )
        let s2 = CanvasHandwritingHarvester.harvestRecognizedWords(
            built.wordBoxes, from: built.strokes, store: PersonalFontStore.shared
        )
        XCTAssertEqual(s2.wordsSaved, 2)
        XCTAssertTrue(PersonalFontStore.shared.hasWord("autumn"))

        // Switch back to Hand 1: Hand 1 cache remains intact
        profiles.activate(hand1.id)
        XCTAssertTrue(CanvasHandwritingHarvester.filterUnharvested(built.strokes, excluding: []).isEmpty)
    }

    func testCanvasHarvesterTrailingPunctuationPeelOffAndMultiStrokeRejection() throws {
        // 1. "hello," with detached comma peels comma cleanly
        try withIsolatedHand(named: "PunctComma") { store in
            let hello = HandwritingFixtures.pkStrokesForLine(
                "hello", hand: .handB, originX: 40, baselineY: 80, xHeight: 20, lineIndex: 0
            )
            let helloRect = hello.strokes.reduce(CGRect.null) { $0.union($1.renderBounds) }
            let comma = HandwritingFixtures.makeRawPKStroke(
                points: [
                    CGPoint(x: helloRect.maxX + 4, y: 78),
                    CGPoint(x: helloRect.maxX + 2.5, y: 84)
                ],
                date: hello.endDate.addingTimeInterval(0.1),
                width: 3.5
            )
            let all = hello.strokes + [comma]
            let box = InkRecognizer.RecognizedWordBox(
                text: "hello,",
                confidence: 0.92,
                canvasRect: all.reduce(CGRect.null) { $0.union($1.renderBounds) },
                lineIndex: 0
            )
            let summary = CanvasHandwritingHarvester.harvestRecognizedWords([box], from: all, store: store)
            XCTAssertEqual(summary.wordsSaved, 1)
            XCTAssertTrue(store.hasWord("hello"))
            XCTAssertEqual(store.variants(forWord: "hello").first?.strokes.count, hello.strokes.count,
                "Comma stroke was baked into 'hello'")
        }

        // 2. Single-stroke "word?" cannot peel cleanly -> must be rejected
        try withIsolatedHand(named: "PunctSingleStrokeQ") { store in
            let singleStroke = HandwritingFixtures.makeRawPKStroke(
                points: [
                    CGPoint(x: 40, y: 70), CGPoint(x: 55, y: 80), CGPoint(x: 75, y: 65),
                    CGPoint(x: 95, y: 80), CGPoint(x: 115, y: 55), CGPoint(x: 120, y: 80)
                ],
                date: Date(timeIntervalSince1970: 1_700_310_000),
                width: 3.5
            )
            let box = InkRecognizer.RecognizedWordBox(
                text: "word?",
                confidence: 0.92,
                canvasRect: singleStroke.renderBounds,
                lineIndex: 0
            )
            let summary = CanvasHandwritingHarvester.harvestRecognizedWords([box], from: [singleStroke], store: store)
            XCTAssertEqual(summary.wordsSaved, 0)
            XCTAssertFalse(store.hasWord("word"))
        }

        // 3. "world!" with standard 2-stroke "!" (stem + dot beneath):
        // either rejected or peels BOTH '!' strokes cleanly so neither stem nor dot is baked in.
        try withIsolatedHand(named: "PunctBangCentered") { store in
            let worldOnly = HandwritingFixtures.pkStrokesForLine(
                "world", hand: .handB, originX: 40, baselineY: 80, xHeight: 20, lineIndex: 0
            )
            let built = HandwritingFixtures.pkStrokesForLine(
                "world!", hand: .handB, originX: 40, baselineY: 80, xHeight: 20, lineIndex: 0
            )
            let summary = CanvasHandwritingHarvester.harvestRecognizedWords(
                built.wordBoxes, from: built.strokes, store: store
            )
            if summary.wordsSaved > 0 {
                let saved = try XCTUnwrap(store.variants(forWord: "world").first)
                XCTAssertEqual(saved.strokes.count, worldOnly.strokes.count,
                    "2-stroke '!' must peel both stem and dot cleanly without baking either into 'world'")
                let worldOnlyBounds = worldOnly.strokes.reduce(CGRect.null) { $0.union($1.renderBounds) }
                let expectedUnitWidth = worldOnlyBounds.width / 20.0
                XCTAssertLessThanOrEqual(saved.width, expectedUnitWidth * 1.15,
                    "Saved 'world' width inflated past body width — trailing '!' ink was not cleanly peeled")
            } else {
                XCTAssertFalse(store.hasWord("world"))
            }
        }

        // 4. Adversarial "world!" where the '!' dot sits slightly to the right of the '!' stem:
        // must NOT peel only the dot and bake the tall '!' stem into "world"!
        try withIsolatedHand(named: "PunctBangRightDot") { store in
            let world = HandwritingFixtures.pkStrokesForLine(
                "world", hand: .handB, originX: 40, baselineY: 80, xHeight: 20, lineIndex: 0
            )
            let worldRect = world.strokes.reduce(CGRect.null) { $0.union($1.renderBounds) }
            let stemX = worldRect.maxX + 6
            let bangStem = HandwritingFixtures.makeRawPKStroke(
                points: [CGPoint(x: stemX, y: 50), CGPoint(x: stemX, y: 74)],
                date: world.endDate.addingTimeInterval(0.08),
                width: 3.5
            )
            let bangDot = HandwritingFixtures.makeRawPKStroke(
                points: [CGPoint(x: stemX + 3.5, y: 78), CGPoint(x: stemX + 4.0, y: 80)],
                date: world.endDate.addingTimeInterval(0.14),
                width: 3.5
            )
            let all = world.strokes + [bangStem, bangDot]
            let box = InkRecognizer.RecognizedWordBox(
                text: "world!",
                confidence: 0.92,
                canvasRect: all.reduce(CGRect.null) { $0.union($1.renderBounds) },
                lineIndex: 0
            )
            _ = CanvasHandwritingHarvester.harvestRecognizedWords([box], from: all, store: store)
            if let saved = store.variants(forWord: "world").first {
                XCTAssertEqual(saved.strokes.count, world.strokes.count,
                    "2-stroke '!' peeled only its dot and baked the '!' stem into 'world'")
            }
        }
    }

    func testCanvasHarvesterRejectsMixedGibberishAndNonLetterTokens() throws {
        try withIsolatedHand(named: "Gibberish") { store in
            let gibberishTokens = ["abc123", "foo_bar", "x+y", "??", "a", "supercalifragilisticx", "@home"]
            let allTokens = ["validword"] + gibberishTokens
            var strokes: [PKStroke] = []
            var boxes: [InkRecognizer.RecognizedWordBox] = []
            var x: CGFloat = 40
            var date = Date(timeIntervalSince1970: 1_700_320_000)

            for tok in allTokens {
                let s = HandwritingFixtures.makeRawPKStroke(
                    points: [
                        CGPoint(x: x, y: 62),
                        CGPoint(x: x + 20, y: 80),
                        CGPoint(x: x + 42, y: 62),
                        CGPoint(x: x + 65, y: 80)
                    ],
                    date: date,
                    width: 3.5
                )
                date = date.addingTimeInterval(0.1)
                strokes.append(s)
                boxes.append(InkRecognizer.RecognizedWordBox(
                    text: tok,
                    confidence: 0.95,
                    canvasRect: s.renderBounds,
                    lineIndex: 0
                ))
                x = s.renderBounds.maxX + 25
            }

            let summary = CanvasHandwritingHarvester.harvestRecognizedWords(boxes, from: strokes, store: store)
            XCTAssertEqual(summary.wordsSaved, 1)
            XCTAssertEqual(summary.charsSaved, 0)
            XCTAssertTrue(store.hasWord("validword"))
            for bad in gibberishTokens {
                XCTAssertFalse(store.hasWord(bad.lowercased()), "Non-letter/invalid token '\(bad)' was harvested")
            }
            XCTAssertEqual(store.variantCount(forChar: "a"), 0)
        }
    }

    func testCanvasHarvesterConfidenceBoundary0779Vs078() throws {
        try withIsolatedHand(named: "ConfBoundary") { store in
            let built = HandwritingFixtures.pkStrokesForLine(
                "alpha bravo",
                hand: .handB,
                originX: 40,
                baselineY: 80,
                xHeight: 20,
                lineIndex: 0
            )
            XCTAssertEqual(built.wordBoxes.count, 2)
            var boxes = built.wordBoxes
            boxes[0].confidence = 0.779
            boxes[1].confidence = 0.78

            let summary = CanvasHandwritingHarvester.harvestRecognizedWords(
                boxes, from: built.strokes, store: store
            )
            XCTAssertEqual(summary.wordsSaved, 1)
            XCTAssertFalse(store.hasWord("alpha"), "confidence 0.779 must be rejected (< 0.78)")
            XCTAssertTrue(store.hasWord("bravo"), "confidence 0.78 must be accepted (>= 0.78)")
        }
    }

    func testCanvasHarvesterWidthPriorBoundsRejectTooNarrowAndTooWide() throws {
        try withIsolatedHand(named: "WidthPrior") { store in
            var date = Date(timeIntervalSince1970: 1_700_330_000)
            let anchor = HandwritingFixtures.pkStrokesForLine(
                "baseline", hand: .handB, originX: 40, baselineY: 80, xHeight: 20, lineIndex: 0, startDate: date
            )
            date = anchor.endDate.addingTimeInterval(0.2)
            let anchorMaxX = anchor.strokes.reduce(CGRect.null) { $0.union($1.renderBounds) }.maxX

            // Too narrow (< 0.45x expected width)
            let narrow = scaledWordStrokes(
                "window", originX: anchorMaxX + 30, baselineY: 80, xHeight: 20,
                widthMultiplier: 0.25, startDate: date
            )
            date = date.addingTimeInterval(0.4)

            // Too wide (> 1.65x expected width)
            let wide = scaledWordStrokes(
                "silver", originX: narrow.bounds.maxX + 30, baselineY: 80, xHeight: 20,
                widthMultiplier: 2.30, startDate: date
            )
            date = date.addingTimeInterval(0.4)

            // Normal width (~1.0x)
            let normal = scaledWordStrokes(
                "garden", originX: wide.bounds.maxX + 30, baselineY: 80, xHeight: 20,
                widthMultiplier: 1.0, startDate: date
            )

            let allStrokes = anchor.strokes + narrow.strokes + wide.strokes + normal.strokes
            let boxes = [
                anchor.wordBoxes[0],
                InkRecognizer.RecognizedWordBox(text: "window", confidence: 0.95, canvasRect: narrow.bounds, lineIndex: 0),
                InkRecognizer.RecognizedWordBox(text: "silver", confidence: 0.95, canvasRect: wide.bounds, lineIndex: 0),
                InkRecognizer.RecognizedWordBox(text: "garden", confidence: 0.95, canvasRect: normal.bounds, lineIndex: 0),
            ]

            let summary = CanvasHandwritingHarvester.harvestRecognizedWords(boxes, from: allStrokes, store: store)
            XCTAssertEqual(summary.wordsSaved, 2)
            XCTAssertTrue(store.hasWord("baseline"))
            XCTAssertTrue(store.hasWord("garden"))
            XCTAssertFalse(store.hasWord("window"), "Too-narrow (< 0.45x) word should be rejected")
            XCTAssertFalse(store.hasWord("silver"), "Too-wide (> 1.65x) word should be rejected")
        }
    }

    func testCanvasHarvesterSingleWordLineRequiresAtLeast4Letters() throws {
        // 1. Single 3-letter word on a line (< 4 letters) -> rejected
        try withIsolatedHand(named: "SingleLine3") { store in
            let shortLine = HandwritingFixtures.pkStrokesForLine(
                "cat", hand: .handB, originX: 40, baselineY: 80, xHeight: 20, lineIndex: 0
            )
            let summary = CanvasHandwritingHarvester.harvestRecognizedWords(
                shortLine.wordBoxes, from: shortLine.strokes, store: store
            )
            XCTAssertEqual(summary.wordsSaved, 0)
            XCTAssertFalse(store.hasWord("cat"))
        }

        // 2. Single 4-letter word on a line (>= 4 letters) -> accepted
        try withIsolatedHand(named: "SingleLine4") { store in
            let fourLine = HandwritingFixtures.pkStrokesForLine(
                "word", hand: .handB, originX: 40, baselineY: 80, xHeight: 20, lineIndex: 0
            )
            let summary = CanvasHandwritingHarvester.harvestRecognizedWords(
                fourLine.wordBoxes, from: fourLine.strokes, store: store
            )
            XCTAssertEqual(summary.wordsSaved, 1)
            XCTAssertTrue(store.hasWord("word"))
        }
    }

    func testStrokeFingerprintEqualityQuantizationAndExcludedIsolation() {
        let baseDate = Date(timeIntervalSince1970: 1_700_400_000)
        let pts = [CGPoint(x: 40, y: 60), CGPoint(x: 55, y: 80), CGPoint(x: 70, y: 60)]
        let sBase = HandwritingFixtures.makeRawPKStroke(points: pts, date: baseDate, width: 3.5)

        // Sub-grid jitter (< 0.15pt within same 0.5pt quantized bucket) -> equal fingerprint
        let sJitter = HandwritingFixtures.makeRawPKStroke(
            points: pts.map { CGPoint(x: $0.x + 0.05, y: $0.y + 0.05) },
            date: baseDate,
            width: 3.5
        )
        XCTAssertEqual(StrokeFingerprint(stroke: sBase), StrokeFingerprint(stroke: sJitter))

        // 2pt translation with SAME timestamp & pointCount -> distinct fingerprint
        let sShifted = HandwritingFixtures.makeRawPKStroke(
            points: pts.map { CGPoint(x: $0.x + 2.0, y: $0.y) },
            date: baseDate,
            width: 3.5
        )
        XCTAssertNotEqual(StrokeFingerprint(stroke: sBase), StrokeFingerprint(stroke: sShifted))

        // 5ms creationDate difference with SAME bounds & pointCount -> distinct fingerprint
        let sLater = HandwritingFixtures.makeRawPKStroke(
            points: pts,
            date: baseDate.addingTimeInterval(0.005),
            width: 3.5
        )
        XCTAssertNotEqual(StrokeFingerprint(stroke: sBase), StrokeFingerprint(stroke: sLater))

        // Different pointCount with SAME bounds & creationDate -> distinct fingerprint
        let sExtraPt = HandwritingFixtures.makeRawPKStroke(
            points: [CGPoint(x: 40, y: 60), CGPoint(x: 47, y: 70), CGPoint(x: 55, y: 80), CGPoint(x: 70, y: 60)],
            date: baseDate,
            width: 3.5
        )
        XCTAssertNotEqual(StrokeFingerprint(stroke: sBase), StrokeFingerprint(stroke: sExtraPt))

        // Excluding sBase must NOT exclude sShifted, sLater, or sExtraPt
        let excluded: Set<StrokeFingerprint> = [StrokeFingerprint(stroke: sBase)]
        let remaining = CanvasHandwritingHarvester.filterUnharvested(
            [sBase, sShifted, sLater, sExtraPt],
            excluding: excluded
        )
        XCTAssertEqual(remaining.count, 3)
        XCTAssertFalse(remaining.map(StrokeFingerprint.init).contains(StrokeFingerprint(stroke: sBase)))
    }

    // MARK: - 3. InkRecognizer.recognizeWords Probes

    func testInkRecognizerRecognizeWordsEmptyTinyAndSingleStrokeEdgeCases() async {
        // 1. Empty strokes
        let empty = await InkRecognizer.recognizeWords(strokes: [])
        XCTAssertTrue(empty.isEmpty)

        // 2. Tiny <= 2pt stroke (below rasterizeWithTransform > 2pt threshold)
        let tiny = HandwritingFixtures.makeRawPKStroke(
            points: [CGPoint(x: 50, y: 50), CGPoint(x: 50.4, y: 50.4)],
            date: Date(),
            width: 1.0
        )
        let tinyOut = await InkRecognizer.recognizeWords(strokes: [tiny])
        XCTAssertTrue(tinyOut.isEmpty)

        // 3. Valid single-stroke ink ("O" > 2x2pt) executes cleanly & respects bounds if recognized
        let circlePts = (0...24).map { i -> CGPoint in
            let ang = CGFloat(i) / 24.0 * 2 * .pi
            return CGPoint(x: 100 + 18 * cos(ang), y: 100 + 22 * sin(ang))
        }
        let singleStroke = HandwritingFixtures.makeRawPKStroke(points: circlePts, date: Date(), width: 4.0)
        let singleOut = await InkRecognizer.recognizeWords(strokes: [singleStroke])
        let db = PKDrawing(strokes: [singleStroke]).bounds
        let pad = max(24, max(db.width, db.height) * 0.12)
        let allowed = db.insetBy(dx: -pad - 2, dy: -pad - 2)
        for box in singleOut {
            XCTAssertFalse(box.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertTrue(allowed.contains(box.canvasRect),
                "Recognized box \(box.canvasRect) escaped padded stroke bounds \(allowed)")
        }
    }

    func testInkRecognizerRecognizeWordsCoordinateAndSortingInvariants() async {
        let line0 = HandwritingFixtures.pkStrokesForLine(
            "HELLO WORLD", hand: .handB, originX: 50, baselineY: 90, xHeight: 24, lineIndex: 0
        )
        let line1 = HandwritingFixtures.pkStrokesForLine(
            "QUICK BROWN", hand: .handB, originX: 50, baselineY: 190, xHeight: 24, lineIndex: 1,
            startDate: line0.endDate.addingTimeInterval(0.3)
        )
        let allStrokes = line0.strokes + line1.strokes
        let boxes = await InkRecognizer.recognizeWords(strokes: allStrokes)

        let drawingBounds = PKDrawing(strokes: allStrokes).bounds
        let pad = max(24, max(drawingBounds.width, drawingBounds.height) * 0.12)
        let allowedBounds = drawingBounds.insetBy(dx: -pad - 2, dy: -pad - 2)

        XCTAssertFalse(boxes.isEmpty, "Expected Vision to recognize clear 2-line printed handwriting")

        // Every returned box stays inside stroke bounds + rasterize padding, with valid size/text
        for box in boxes {
            XCTAssertFalse(box.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertGreaterThan(box.canvasRect.width, 0.5)
            XCTAssertGreaterThan(box.canvasRect.height, 0.5)
            XCTAssertTrue(allowedBounds.contains(box.canvasRect),
                "Box '\(box.text)' rect \(box.canvasRect) exceeded padded bounds \(allowedBounds)")
        }

        // Sorted top-to-bottom by lineIndex, left-to-right within each line
        for i in 1..<boxes.count {
            let prev = boxes[i - 1]
            let curr = boxes[i]
            XCTAssertLessThanOrEqual(prev.lineIndex, curr.lineIndex)
            if prev.lineIndex == curr.lineIndex {
                XCTAssertLessThanOrEqual(prev.canvasRect.minX, curr.canvasRect.minX,
                    "Boxes on line \(curr.lineIndex) not sorted left-to-right")
            }
        }

        // Top-to-bottom geometric ordering across lines
        let lineIndices = Set(boxes.map(\.lineIndex)).sorted()
        for k in 1..<lineIndices.count {
            let upperYs = boxes.filter { $0.lineIndex == lineIndices[k - 1] }.map { $0.canvasRect.midY }
            let lowerYs = boxes.filter { $0.lineIndex == lineIndices[k] }.map { $0.canvasRect.midY }
            let upperMean = upperYs.reduce(0, +) / CGFloat(upperYs.count)
            let lowerMean = lowerYs.reduce(0, +) / CGFloat(lowerYs.count)
            XCTAssertLessThan(upperMean, lowerMean,
                "Line \(lineIndices[k - 1]) is not geometrically above line \(lineIndices[k])")
        }
    }
}
