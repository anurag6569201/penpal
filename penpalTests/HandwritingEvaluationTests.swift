//
//  HandwritingEvaluationTests.swift
//  penpalTests
//
//  Objective evaluation suite for R2 (human-like handwriting quality) and
//  R3 (low-effort handwriting training), verifying M1-M9 from SPEC.md Section 6
//  plus focused unit/integration contracts.
//

import XCTest
import CoreGraphics
import PencilKit
import UIKit
@testable import penpal

@MainActor
final class HandwritingEvaluationTests: XCTestCase {

    // MARK: - Isolation Harness

    private var savedSettings: (
        variation: Double,
        letterSpacing: Double,
        wordSpacing: Double,
        lineSpacing: Double,
        penWidth: Double,
        smoothness: Double,
        passiveLearning: Bool,
        naturalFlow: Bool
    )?

    override func setUp() {
        super.setUp()
        let s = HandwritingSettings.shared
        savedSettings = (
            s.variation,
            s.letterSpacingScale,
            s.wordSpacingScale,
            s.lineSpacingScale,
            s.penWidthScale,
            s.smoothness,
            s.passiveHandwritingLearning,
            s.naturalHandwritingFlow
        )
        s.letterSpacingScale = 1.2
        s.wordSpacingScale = 1.2
        s.lineSpacingScale = 1.0
        s.penWidthScale = 0.55
        s.smoothness = 0.5
        s.variation = 4.0
        s.passiveHandwritingLearning = true
        s.naturalHandwritingFlow = true
        CanvasHandwritingHarvester.resetDeduplicationCache()
        InkUnity.shared.endSentence()
    }

    override func tearDown() {
        if let saved = savedSettings {
            let s = HandwritingSettings.shared
            s.variation = saved.variation
            s.letterSpacingScale = saved.letterSpacing
            s.wordSpacingScale = saved.wordSpacing
            s.lineSpacingScale = saved.lineSpacing
            s.penWidthScale = saved.penWidth
            s.smoothness = saved.smoothness
            s.passiveHandwritingLearning = saved.passiveLearning
            s.naturalHandwritingFlow = saved.naturalFlow
        }
        CanvasHandwritingHarvester.resetDeduplicationCache()
        InkUnity.shared.endSentence()
        super.tearDown()
    }

    private func withIsolatedHand(
        named name: String = "EvalFixture",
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

    private func trainQuickCapture(_ hand: HandFixtureSpec, in store: PersonalFontStore) -> [HarvestSummary] {
        let recordings = HandwritingFixtures.quickCaptureRecordings(for: hand, xHeight: 20)
        return recordings.map { rec in
            QuickCaptureTrainer.harvest(
                strokes: rec.strokes,
                promptText: rec.prompt.fullText,
                lineBaselines: rec.lineBaselines,
                xHeightHint: 20,
                recognizedWords: rec.recognizedWords,
                store: store
            )
        }
    }

    // MARK: - M1: Slant Alignment Error

    func testM1_SlantAlignmentErrorMeetsTargetAndBeatsBaseline() throws {
        for hand in [HandFixtureSpec.handA, HandFixtureSpec.handB] {
            try withIsolatedHand(named: "M1-\(hand.name)") { store in
                HandwritingFixtures.populateMinimalTrainingSet(hand: hand, in: store)

                var naturalErrors: [CGFloat] = []
                var strictErrors: [CGFloat] = []

                for sentence in HandwritingFixtures.heldOutSentences {
                    let letters = max(1, sentence.filter(\.isLetter).count)
                    let naturalSeq = StrokeFont.layoutSequence(
                        text: sentence,
                        origin: CGPoint(x: 24, y: 80),
                        xHeight: 20,
                        maxX: 600,
                        lineGap: 68,
                        maxY: 600,
                        messiness: 0,
                        useUserHand: true,
                        settings: .shared,
                        allowSynthesis: true,
                        flowMode: .natural
                    )
                    let strictSeq = StrokeFont.layoutSequence(
                        text: sentence,
                        origin: CGPoint(x: 24, y: 80),
                        xHeight: 20,
                        maxX: 600,
                        lineGap: 68,
                        maxY: 600,
                        messiness: 0,
                        useUserHand: true,
                        settings: .shared,
                        allowSynthesis: false,
                        flowMode: .strict
                    )

                    let refStrokes = HandwritingFixtures.referenceInkStrokes(
                        for: sentence, hand: hand, xHeight: 20
                    )
                    naturalErrors.append(HandwritingFixtures.slantAlignmentError(
                        strokes: naturalSeq.strokes, referenceStrokes: refStrokes,
                        xHeight: 20, letterCount: letters
                    ))
                    strictErrors.append(HandwritingFixtures.slantAlignmentError(
                        strokes: strictSeq.strokes, referenceStrokes: refStrokes,
                        xHeight: 20, letterCount: letters
                    ))
                }

                let meanNatural = naturalErrors.reduce(0, +) / CGFloat(naturalErrors.count)
                let meanStrict = strictErrors.reduce(0, +) / CGFloat(strictErrors.count)

                XCTAssertLessThanOrEqual(meanNatural, 0.05,
                    "\(hand.name) M1 natural slant error \(meanNatural) exceeded 0.05")
                XCTAssertLessThan(meanNatural, meanStrict,
                    "\(hand.name) M1 natural (\(meanNatural)) did not beat strict baseline (\(meanStrict))")
            }
        }
    }

    // MARK: - M2: Pressure Dynamic Range

    func testM2_PressureDynamicRangeMeetsTargetAndPreservesFloor() throws {
        try withIsolatedHand(named: "M2") { store in
            let hand = HandFixtureSpec.handA
            HandwritingFixtures.populateMinimalTrainingSet(hand: hand, in: store)

            let defaultXHeight: CGFloat = 16
            let baseWidth = ReplyInkStyle.baseWidth(
                xHeight: defaultXHeight,
                weight: HandwritingSettings.shared.penWidthScale
            )
            XCTAssertEqual(baseWidth, 3.0, accuracy: 0.01)

            // 1. Captured ink ("the fox" uses exact trained words/letters)
            let capturedSeq = StrokeFont.layoutSequence(
                text: "the fox",
                origin: CGPoint(x: 24, y: 80),
                xHeight: defaultXHeight,
                maxX: 500,
                lineGap: 44,
                maxY: 300,
                messiness: 0,
                useUserHand: true,
                settings: .shared,
                allowSynthesis: true,
                flowMode: .natural
            )
            let preparedCaptured = ReplyInkStyle.prepare(capturedSeq.strokes, baseWidth: baseWidth)
            let capturedCV = HandwritingFixtures.pressureCV(of: preparedCaptured)
            let capturedMedian = try XCTUnwrap(HandwritingFixtures.medianWidth(of: preparedCaptured))
            XCTAssertGreaterThanOrEqual(capturedCV, 0.10,
                "Captured pressureCV \(capturedCV) fell below 0.10")
            XCTAssertEqual(capturedMedian, baseWidth, accuracy: 0.05,
                "Captured median width \(capturedMedian) not anchored at target \(baseWidth)")

            // 2. Synthesized / fallback ink (untrained words)
            let synthText = "quack vixens jump"
            let synthSeq = StrokeFont.layoutSequence(
                text: synthText,
                origin: CGPoint(x: 24, y: 80),
                xHeight: defaultXHeight,
                maxX: 500,
                lineGap: 44,
                maxY: 300,
                messiness: 0,
                useUserHand: true,
                settings: .shared,
                allowSynthesis: true,
                flowMode: .natural
            )
            let preparedSynth = ReplyInkStyle.prepare(synthSeq.strokes, baseWidth: baseWidth)
            let synthCV = HandwritingFixtures.pressureCV(of: preparedSynth)
            let synthMedian = try XCTUnwrap(HandwritingFixtures.medianWidth(of: preparedSynth))
            XCTAssertGreaterThanOrEqual(synthCV, 0.10,
                "Synthesized pressureCV \(synthCV) fell below 0.10")
            XCTAssertEqual(synthMedian, baseWidth, accuracy: 0.05,
                "Synthesized median width \(synthMedian) not anchored at target \(baseWidth)")

            // 3. Baseline strict fallback has 0 pressure CV
            let strictFallback = StrokeFont.layoutSequence(
                text: synthText,
                origin: CGPoint(x: 24, y: 80),
                xHeight: defaultXHeight,
                maxX: 500,
                lineGap: 44,
                maxY: 300,
                messiness: 0,
                useUserHand: false,
                settings: .shared,
                allowSynthesis: false,
                flowMode: .strict
            )
            let preparedStrict = ReplyInkStyle.prepare(strictFallback.strokes, baseWidth: baseWidth)
            XCTAssertEqual(HandwritingFixtures.pressureCV(of: preparedStrict), 0, accuracy: 0.001)
            XCTAssertGreaterThan(synthCV, HandwritingFixtures.pressureCV(of: preparedStrict))

            // 4. Every PKStroke width stays >= 3.0pt
            let pkStrokes = (preparedCaptured + preparedSynth).compactMap {
                ReplyInkStyle.pencilStroke(from: $0, baseWidth: baseWidth, color: .black)
            }
            XCTAssertFalse(pkStrokes.isEmpty)
            for pk in pkStrokes {
                for pt in pk.path {
                    XCTAssertGreaterThanOrEqual(pt.size.width, 3.0,
                        "PKStroke point width fell below PencilKit 3pt visibility floor")
                }
            }
        }
    }

    // MARK: - M3: Velocity-Curvature Kinematics

    func testM3_VelocityCurvatureKinematicsMeetsTarget() throws {
        try withIsolatedHand(named: "M3") { store in
            HandwritingFixtures.populateMinimalTrainingSet(hand: .handA, in: store)

            let text = "bright vixens jump dozy fowl quack"
            let naturalSeq = StrokeFont.layoutSequence(
                text: text,
                origin: CGPoint(x: 24, y: 80),
                xHeight: 20,
                maxX: 600,
                lineGap: 68,
                maxY: 400,
                messiness: 0,
                useUserHand: true,
                settings: .shared,
                allowSynthesis: true,
                flowMode: .natural
            )
            let nonDotNatural = naturalSeq.strokes.filter { !$0.isDot }
            XCTAssertFalse(nonDotNatural.isEmpty)
            XCTAssertTrue(nonDotNatural.allSatisfy { $0.pointTimes != nil },
                "Every synthesized/natural stroke must emit real pointTimes")

            let features = HandFeatures.extract(
                from: naturalSeq.strokes,
                xHeight: 20,
                letterCount: text.filter(\.isLetter).count
            )
            XCTAssertGreaterThanOrEqual(features.accelerationCV, 0.14,
                "accelerationCV \(features.accelerationCV) below 0.14")

            let corr = try XCTUnwrap(
                HandwritingFixtures.speedCurvatureCorrelation(of: naturalSeq.strokes),
                "Expected measurable speed-curvature correlation in natural mode"
            )
            XCTAssertLessThan(corr, -0.10,
                "Expected negative speed-curvature correlation < -0.10, got \(corr)")

            // Strict fallback emits nil pointTimes (no kinematic timing)
            let strictSeq = StrokeFont.layoutSequence(
                text: text,
                origin: CGPoint(x: 24, y: 80),
                xHeight: 20,
                maxX: 600,
                lineGap: 68,
                maxY: 400,
                messiness: 0,
                useUserHand: false,
                settings: .shared,
                allowSynthesis: false,
                flowMode: .strict
            )
            XCTAssertNil(HandwritingFixtures.speedCurvatureCorrelation(of: strictSeq.strokes))
        }
    }

    // MARK: - M4: Fallback Style Coherence

    func testM4_FallbackStyleCoherenceReducesErrorByAtLeastHalf() throws {
        for hand in [HandFixtureSpec.handA, HandFixtureSpec.handB] {
            try withIsolatedHand(named: "M4-\(hand.name)") { store in
                HandwritingFixtures.populateMinimalTrainingSet(hand: hand, in: store)

                let strictErr = HandwritingFixtures.fallbackStyleCoherenceError(
                    chars: HandwritingFixtures.heldOutFallbackChars,
                    hand: hand,
                    flowMode: .strict,
                    useUserHand: true
                )
                let naturalErr = HandwritingFixtures.fallbackStyleCoherenceError(
                    chars: HandwritingFixtures.heldOutFallbackChars,
                    hand: hand,
                    flowMode: .natural,
                    useUserHand: true
                )

                XCTAssertGreaterThan(strictErr, 0.15)
                XCTAssertLessThanOrEqual(naturalErr, strictErr * 0.50,
                    "\(hand.name) M4 natural error (\(naturalErr)) did not achieve >= 50% reduction vs strict (\(strictErr))")
            }
        }
    }

    // MARK: - M5: Word Sizing Evenness

    func testM5_WordSizingEvennessMeetsTarget() throws {
        for hand in [HandFixtureSpec.handA, HandFixtureSpec.handB] {
            try withIsolatedHand(named: "M5-\(hand.name)") { store in
                _ = trainQuickCapture(hand, in: store)

                // Mix trained Quick Capture words + unseen held-out words
                let mixedText = "the quick brown bright vixens jump dozy fowl quack dozen liquor"
                let cv = try XCTUnwrap(HandwritingFixtures.wordBodyHeightCV(
                    text: mixedText,
                    xHeight: 20,
                    flowMode: .natural,
                    useUserHand: true
                ))
                XCTAssertLessThanOrEqual(cv, 0.09,
                    "\(hand.name) M5 word body height CV \(cv) exceeded 0.09")
            }
        }
    }

    // MARK: - M6: Anti-Cloning Diversity

    func testM6_AntiCloningDiversityMeetsTarget() throws {
        try withIsolatedHand(named: "M6") { store in
            let hand = HandFixtureSpec.handB
            var date = Date(timeIntervalSince1970: 1_700_005_000)
            for (idx, ch) in Array("bokepretl").enumerated() {
                let g = HandwritingFixtures.unitGlyph(for: ch, hand: hand, seed: UInt64(idx + 1))
                let built = HandwritingFixtures.pkStrokes(
                    for: g, originX: 40, baselineY: 60, xHeight: 20, startDate: date
                )
                date = built.endDate.addingTimeInterval(0.15)
                store.addGlyph(from: built.strokes, for: ch, baselineY: 60, xHeight: 20, provenance: .manual)
            }

            let strictDist = HandwritingFixtures.repeatedCharMeanPairwiseShapeDistance(
                words: ["bookkeeper", "letter"],
                targetChars: ["o", "k", "e", "t"],
                xHeight: 20,
                messiness: 0.75,
                flowMode: .strict
            )
            let naturalDist = HandwritingFixtures.repeatedCharMeanPairwiseShapeDistance(
                words: ["bookkeeper", "letter"],
                targetChars: ["o", "k", "e", "t"],
                xHeight: 20,
                messiness: 0.75,
                flowMode: .natural
            )

            XCTAssertGreaterThan(naturalDist, 0.015,
                "M6 natural anti-cloning distance \(naturalDist) <= 0.015")
            XCTAssertGreaterThan(naturalDist, strictDist,
                "M6 natural (\(naturalDist)) should exceed strict single-variant cloning (\(strictDist))")
        }
    }

    // MARK: - M7: Visual Legibility & Non-Overlap

    func testM7_VisualLegibilityAndNonOverlap() throws {
        for hand in [HandFixtureSpec.handA, HandFixtureSpec.handB] {
            try withIsolatedHand(named: "M7-\(hand.name)") { store in
                HandwritingFixtures.populateMinimalTrainingSet(hand: hand, in: store)

                // Test held-out sentences + tight overhang pairs ("To", "Va", "ry")
                let corpus = (HandwritingFixtures.heldOutSentences + ["To Va ry Away Type"]).joined(separator: " ")

                for spacing in [1.2, 0.75] {
                    HandwritingSettings.shared.letterSpacingScale = spacing
                    let result = HandwritingFixtures.nonJoinedBandOverlapRate(
                        text: corpus,
                        xHeight: 20,
                        flowMode: .natural,
                        useUserHand: true,
                        penetrationLimitRatio: 0.08
                    )
                    XCTAssertGreaterThan(result.checkedPairs, 20)
                    XCTAssertEqual(result.overlapRate, 0, accuracy: 0.0001,
                        "\(hand.name) M7 overlap rate \(result.overlapRate) at spacing \(spacing) must be 0")
                }
            }
        }
    }

    // MARK: - M8: Quick-Capture Training Effort Reduction

    func testM8_QuickCaptureTrainingEffortReduction() throws {
        let totalNonSpaceChars = QuickCapturePrompt.all
            .map { $0.fullText.filter { !$0.isWhitespace }.count }
            .reduce(0, +)
        XCTAssertLessThanOrEqual(QuickCapturePrompt.all.count, 3)
        XCTAssertLessThanOrEqual(totalNonSpaceChars, 85)

        // Manual effort baseline: >= 59 save actions (26 letters + 21 words + 12 joins)
        let manualSaveActions = 59
        let quickSaveActions = QuickCapturePrompt.all.count
        let effortReduction = 1.0 - Double(quickSaveActions) / Double(manualSaveActions)
        XCTAssertGreaterThanOrEqual(effortReduction, 0.90)

        for hand in [HandFixtureSpec.handA, HandFixtureSpec.handB] {
            try withIsolatedHand(named: "M8-\(hand.name)") { store in
                let summaries = trainQuickCapture(hand, in: store)
                XCTAssertEqual(summaries.count, 3)

                let wordsCount = store.trainedWords.count
                XCTAssertGreaterThanOrEqual(wordsCount, 15,
                    "\(hand.name) M8 learned only \(wordsCount) words (< 15): \(store.trainedWords.sorted())")

                let alphabetProbe = Array("abcdefghijklmnopqrstuvwxyz0123456789Hi!+=?()")
                var learnedUnits = Set(store.trainedChars)
                for ch in alphabetProbe where FragmentBank.shared.coverage(of: String(ch)) >= 0.99 {
                    learnedUnits.insert(String(ch))
                }
                XCTAssertGreaterThanOrEqual(learnedUnits.count, 20,
                    "\(hand.name) M8 learned only \(learnedUnits.count) letters/allographs (< 20)")

                if hand.connectedness > 0.35 {
                    let connectors = summaries.reduce(0) { $0 + $1.connectorsAdded }
                    XCTAssertGreaterThanOrEqual(connectors, 15,
                        "\(hand.name) M8 harvested only \(connectors) connectors (< 15)")
                }
            }
        }
    }

    // MARK: - M9: Passive Canvas Learning & Isolation

    func testM9_PassiveCanvasLearningAndIsolation() throws {
        try withIsolatedHand(named: "M9") { store in
            let note = HandwritingFixtures.mixedCanvasNote(hand: .handA, xHeight: 20)
            XCTAssertGreaterThanOrEqual(note.expectedUserWords.count, 15)

            let filtered = CanvasHandwritingHarvester.filterUnharvested(
                note.allStrokes,
                excluding: note.bakedFingerprints
            )

            // No Penpal-baked stroke or non-handwriting geometry survives filtering
            let filteredFPs = Set(filtered.map { StrokeFingerprint(stroke: $0) })
            XCTAssertTrue(filteredFPs.isDisjoint(with: note.bakedFingerprints),
                "Penpal-baked strokes leaked past filterUnharvested")
            XCTAssertEqual(filtered.count, note.allStrokes.count - note.bakedFingerprints.count - note.nonHandwritingCount,
                "Non-handwriting strokes (rules/boxes/scribbles/doodles/specks) were not filtered cleanly")

            let summary = CanvasHandwritingHarvester.harvestRecognizedWords(
                note.wordBoxes,
                from: filtered,
                store: store
            )

            XCTAssertGreaterThanOrEqual(summary.wordsSaved, 10,
                "Expected >= 10 passive words saved, got \(summary.wordsSaved)")
            XCTAssertGreaterThanOrEqual(store.trainedWords.count, 10)

            for bakedWord in note.bakedWords {
                XCTAssertFalse(store.hasWord(bakedWord),
                    "Penpal-baked word '\(bakedWord)' contaminated PersonalFontStore")
            }
            for userWord in note.expectedUserWords where store.hasWord(userWord) {
                let variants = store.variants(forWord: userWord)
                XCTAssertTrue(variants.contains(where: { $0.inputSource == GlyphProvenance.passiveCanvas.rawValue }))
            }
        }
    }

    // MARK: - Focused Unit & Integration Contracts

    func testStyleTransferNeverPersistsOrCountsTowardSampleCountAndIsDeterministicAtZeroMessiness() throws {
        try withIsolatedHand(named: "StyleTransferIsolation") { store in
            HandwritingFixtures.populateMinimalTrainingSet(hand: .handA, in: store)
            let beforeCount = store.styleDescriptor.sampleCount
            XCTAssertGreaterThan(beforeCount, 0)

            let synth1 = try XCTUnwrap(HandwritingStyleTransfer.synthesizeGlyph(
                for: "k",
                style: store.styleDescriptor,
                corpusGlyphs: [:],
                messiness: 0,
                seed: 42
            ))
            let synth2 = try XCTUnwrap(HandwritingStyleTransfer.synthesizeGlyph(
                for: "k",
                style: store.styleDescriptor,
                corpusGlyphs: [:],
                messiness: 0,
                seed: 999
            ))
            XCTAssertEqual(synth1.inputSource, GlyphProvenance.styleTransfer.rawValue)
            XCTAssertEqual(synth1.strokes, synth2.strokes,
                "messiness == 0 synthesis must be deterministic across seeds")

            // Direct addGlyph / addWord with .styleTransfer provenance is rejected
            let pk = HandwritingFixtures.pkStrokes(
                for: synth1, originX: 20, baselineY: 60, xHeight: 20, startDate: Date()
            ).strokes
            XCTAssertFalse(store.addGlyph(from: pk, for: "k", baselineY: 60, xHeight: 20, provenance: .styleTransfer))
            XCTAssertFalse(store.addWord(from: pk, for: "keep", baselineY: 60, xHeight: 20, provenance: .styleTransfer))
            XCTAssertEqual(store.styleDescriptor.sampleCount, beforeCount)

            // Even if a legacy/injected JSON contains inputSource == "style_transfer", load() purges it
            struct BankPayload: Encodable {
                let schemaVersion = 4
                let glyphs: [String: [PersonalGlyph]]
                let words: [String: [PersonalGlyph]]
            }
            let injected = BankPayload(
                glyphs: ["k": [synth1]],
                words: ["fakeword": [synth1]]
            )
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).penpalglyphs")
            defer { try? FileManager.default.removeItem(at: tmp) }
            try JSONEncoder().encode(injected).write(to: tmp)
            try store.installGlyphBank(from: tmp)
            XCTAssertEqual(store.variantCount(forChar: "k"), 0)
            XCTAssertEqual(store.variantCount(forWord: "fakeword"), 0)
            XCTAssertEqual(store.styleDescriptor.sampleCount, 0)
        }
    }

    func testPersonalFontStoreProvenancePriorityUpgradeAndPassiveRejection() throws {
        try withIsolatedHand(named: "Provenance") { store in
            let gA = HandwritingFixtures.unitGlyph(for: "a", hand: .handA, seed: 1)
            let pkSame = HandwritingFixtures.pkStrokes(
                for: gA, originX: 30, baselineY: 60, xHeight: 20, startDate: Date()
            ).strokes

            @MainActor final class Counter { var count = 0 }
            let counter = Counter()
            let token = NotificationCenter.default.addObserver(
                forName: .personalFontDidChange, object: store, queue: .main
            ) { _ in
                MainActor.assumeIsolated { counter.count += 1 }
            }
            defer { NotificationCenter.default.removeObserver(token) }

            // 1. Passive capture inserts first
            XCTAssertTrue(store.addGlyph(from: pkSame, for: "a", baselineY: 60, xHeight: 20,
                                         provenance: .passiveCanvas, qualityOverride: 0.7))
            XCTAssertEqual(store.variants(forChar: "a").first?.inputSource, GlyphProvenance.passiveCanvas.rawValue)
            let revAfterPassive = store.revision
            XCTAssertEqual(counter.count, 1)

            // 2. Manual capture of nearly identical shape upgrades passive slot BEFORE dedup rejects
            XCTAssertTrue(store.addGlyph(from: pkSame, for: "a", baselineY: 60, xHeight: 20,
                                         provenance: .manual, qualityOverride: 0.85))
            XCTAssertEqual(store.variantCount(forChar: "a"), 1)
            XCTAssertEqual(store.variants(forChar: "a").first?.inputSource, GlyphProvenance.manual.rawValue)
            XCTAssertEqual(store.revision, revAfterPassive + 1)
            XCTAssertEqual(counter.count, 2)

            // 3. Fill remaining 2 slots with manual/quickCapture variants of distinct shape
            let gA2 = HandwritingFixtures.unitGlyph(for: "a", hand: .handB, seed: 2)
            let pk2 = HandwritingFixtures.pkStrokes(
                for: gA2, originX: 30, baselineY: 60, xHeight: 20, startDate: Date()
            ).strokes
            let gA3 = HandwritingFixtures.unitGlyph(for: "a", hand: HandFixtureSpec(
                name: "Wide", slant: -0.15, aspectRatio: 1.35, ascenderRatio: 1.6,
                descenderRatio: -0.5, tHeightRatio: 1.4, connectedness: 0,
                downstrokeBias: 1.2, baseWidthUnit: 0.2, baseSpeed: 7
            ), seed: 3)
            let pk3 = HandwritingFixtures.pkStrokes(
                for: gA3, originX: 30, baselineY: 60, xHeight: 20, startDate: Date()
            ).strokes

            XCTAssertTrue(store.addGlyph(from: pk2, for: "a", baselineY: 60, xHeight: 20,
                                         provenance: .quickCapture, qualityOverride: 0.8))
            XCTAssertTrue(store.addGlyph(from: pk3, for: "a", baselineY: 60, xHeight: 20,
                                         provenance: .quickCapture, qualityOverride: 0.8))
            XCTAssertEqual(store.variantCount(forChar: "a"), 3)

            // 4. Lower-priority passive capture must be rejected without bumping revision or posting notification
            let revBeforeReject = store.revision
            let notifBeforeReject = counter.count
            let gPassiveOther = HandwritingFixtures.unitGlyph(for: "a", hand: HandFixtureSpec(
                name: "Narrow", slant: 0.35, aspectRatio: 0.65, ascenderRatio: 1.6,
                descenderRatio: -0.5, tHeightRatio: 1.4, connectedness: 0,
                downstrokeBias: 1.2, baseWidthUnit: 0.2, baseSpeed: 7
            ), seed: 4)
            let pkReject = HandwritingFixtures.pkStrokes(
                for: gPassiveOther, originX: 30, baselineY: 60, xHeight: 20, startDate: Date()
            ).strokes
            XCTAssertFalse(store.addGlyph(from: pkReject, for: "a", baselineY: 60, xHeight: 20,
                                          provenance: .passiveCanvas, qualityOverride: 0.99))
            XCTAssertEqual(store.revision, revBeforeReject)
            XCTAssertEqual(counter.count, notifBeforeReject)
            XCTAssertFalse(store.variants(forChar: "a").contains(where: {
                $0.inputSource == GlyphProvenance.passiveCanvas.rawValue
            }))
        }
    }

    func testGlyphPDMMessinessZeroStabilityAndReseating() throws {
        GlyphPDM.shared.invalidateAll()
        let v1 = HandwritingFixtures.unitGlyph(for: "5", hand: .handA, seed: 1)
        let v2 = HandwritingFixtures.unitGlyph(for: "5", hand: .handB, seed: 2)

        // messiness == 0 must gate PDM sampling off
        XCTAssertNil(GlyphPDM.shared.sample(key: "test:5", seed: 1, forChar: "5",
                                            messiness: 0, variants: [v1, v2]))

        // messiness > 0 samples distinct variants and preserves digit cap-height reseating
        let s1 = try XCTUnwrap(GlyphPDM.shared.sample(key: "test:5", seed: 10, forChar: "5",
                                                      messiness: 0.8, variants: [v1, v2]))
        let s2 = try XCTUnwrap(GlyphPDM.shared.sample(key: "test:5", seed: 20, forChar: "5",
                                                      messiness: 0.8, variants: [v1, v2]))
        XCTAssertNotEqual(s1.strokes, s2.strokes)
        let ys = s1.strokes.flatMap { $0.map(\.y) }
        XCTAssertEqual(ys.min() ?? -1, 0, accuracy: 0.06)
        let cap = HandMetrics.active.ascender
        // Within GlyphAlign's 8% line-trust deadband, and idempotent under reseat
        XCTAssertEqual((ys.max() ?? 0) - (ys.min() ?? 0), cap, accuracy: cap * 0.08 + 0.02)
        let reseated = GlyphAlign.reseat(s1, forChar: "5")
        let rys = reseated.strokes.flatMap { $0.map(\.y) }
        XCTAssertEqual((rys.max() ?? 0) - (rys.min() ?? 0), (ys.max() ?? 0) - (ys.min() ?? 0), accuracy: 0.01)

        // Math symbol reseating preserves center anchor
        let eq1 = HandwritingFixtures.unitGlyph(for: "=", hand: .handA, seed: 1)
        let eq2 = PersonalGlyph(
            width: 0.54,
            strokes: eq1.strokes.map { $0.map { CGPoint(x: $0.x * 1.15, y: $0.y + 0.08) } },
            widths: eq1.widths, durations: eq1.durations, gaps: eq1.gaps, refSize: 20,
            pointTimes: eq1.pointTimes
        )
        let eqSample = try XCTUnwrap(GlyphPDM.shared.sample(key: "test:eq", seed: 7, forChar: "=",
                                                            messiness: 0.8, variants: [eq1, eq2]))
        let eqYs = eqSample.strokes.flatMap { $0.map(\.y) }
        let eqCenter = ((eqYs.min() ?? 0) + (eqYs.max() ?? 0)) / 2
        let anchor = try XCTUnwrap(GlyphAlign.mathAnchors["="])
        XCTAssertEqual(eqCenter, anchor.center, accuracy: 0.05)
    }

    func testFragmentBankStitchQualityGatesAndJoinDoesNotDigitScale() throws {
        try withIsolatedHand(named: "FragmentGates") { _ in
            // 1. Low quality fragments (< 0.45) must be rejected by stitch
            let lowQ = HandwritingFixtures.unitGlyph(for: "a", hand: .handB, seed: 1)
            let b = HandwritingFixtures.unitGlyph(for: "b", hand: .handB, seed: 2)
            let abLow = PersonalGlyph(
                width: lowQ.width + b.width + 0.2,
                strokes: lowQ.strokes + b.strokes.map { $0.map { CGPoint(x: $0.x + lowQ.width + 0.2, y: $0.y) } },
                quality: 0.30
            )
            FragmentBank.shared.rebuild(words: ["ab": [abLow]])
            XCTAssertNil(FragmentBank.shared.stitch("ab", connectedness: 0),
                "Low-quality fragment (< 0.45) must be rejected")

            // 2. Mismatched body-height CV (> 0.14) across stitched parts must be rejected
            func denseBox(height h: CGFloat) -> [[CGPoint]] {
                let top = (0...8).map { i in CGPoint(x: 0.05 + 0.40 * CGFloat(i) / 8.0, y: h) }
                return [[CGPoint(x: 0.05, y: 0)] + top + [CGPoint(x: 0.45, y: 0)]]
            }
            let smallA = PersonalGlyph(width: 0.5, strokes: denseBox(height: 0.9), quality: 0.9)
            let giantO = PersonalGlyph(width: 0.5, strokes: denseBox(height: 2.1), quality: 0.9)
            let aa = PersonalGlyph(
                width: 1.2,
                strokes: smallA.strokes + smallA.strokes.map { $0.map { CGPoint(x: $0.x + 0.7, y: $0.y) } },
                quality: 0.9
            )
            let oo = PersonalGlyph(
                width: 1.2,
                strokes: giantO.strokes + giantO.strokes.map { $0.map { CGPoint(x: $0.x + 0.7, y: $0.y) } },
                quality: 0.9
            )
            FragmentBank.shared.rebuild(words: ["aa": [aa], "oo": [oo]])
            XCTAssertNil(FragmentBank.shared.stitch("ao", connectedness: 0),
                "Parts with body height CV > 0.14 must be rejected")

            // 3. StrokeVAE.packLetters with nil char does NOT apply .digit cap-height scaling
            let unitRing = PersonalGlyph(
                width: 0.55,
                strokes: [[
                    CGPoint(x: 0.05, y: 0.5), CGPoint(x: 0.28, y: 1.0),
                    CGPoint(x: 0.50, y: 0.5), CGPoint(x: 0.28, y: 0.0), CGPoint(x: 0.05, y: 0.5)
                ]],
                quality: 0.9
            )
            let packedAsNil = try XCTUnwrap(StrokeVAE.packLetters([(nil, unitRing), (nil, unitRing)], connectedness: 0))
            let maxY = packedAsNil.strokes.flatMap { $0.map(\.y) }.max() ?? 0
            XCTAssertLessThan(maxY, 1.2, "nil-char packed fragment must stay at x-height (~1.0), not digit cap-height")
        }
    }

    func testQuickCaptureLineSnappingToleranceAndPrompt3OperatorSegmentation() throws {
        try withIsolatedHand(named: "QuickCaptureLines") { store in
            // 1. Skipped middle line (baselines [80, 148, 216], user wrote on 80 and 216)
            let p1 = QuickCapturePrompt.all[0]
            let line1 = HandwritingFixtures.pkStrokesForLine(
                p1.lines[0], hand: .handB, originX: 36, baselineY: 80, xHeight: 20, lineIndex: 0
            )
            let line2 = HandwritingFixtures.pkStrokesForLine(
                p1.lines[1], hand: .handB, originX: 36, baselineY: 216, xHeight: 20, lineIndex: 1,
                startDate: line1.endDate.addingTimeInterval(0.3)
            )
            let summary1 = QuickCaptureTrainer.harvest(
                strokes: line1.strokes + line2.strokes,
                promptText: p1.fullText,
                lineBaselines: [80, 148, 216],
                xHeightHint: 20,
                recognizedWords: line1.wordBoxes + line2.wordBoxes,
                store: store
            )
            XCTAssertGreaterThanOrEqual(summary1.wordsSaved, 7)

            // 2. Prompt #3 multi-stroke operators (+, =, ?, !) stay intact while digits & (x) split
            let p3Rec = HandwritingFixtures.quickCaptureRecordings(for: .handB, xHeight: 20)[2]
            let summary3 = QuickCaptureTrainer.harvest(
                strokes: p3Rec.strokes,
                promptText: p3Rec.prompt.fullText,
                lineBaselines: p3Rec.lineBaselines,
                xHeightHint: 20,
                recognizedWords: p3Rec.recognizedWords,
                store: store
            )
            XCTAssertGreaterThan(summary3.charsSaved, 12)
            for ch: Character in ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "+", "=", "?", "!", "(", "x", ")"] {
                XCTAssertGreaterThan(store.variantCount(forChar: ch), 0, "Missing Prompt #3 char '\(ch)'")
            }
            // "+" and "=" must retain both strokes as single multi-stroke glyphs
            XCTAssertEqual(store.variants(forChar: "+").first?.strokes.count, 2)
            XCTAssertEqual(store.variants(forChar: "=").first?.strokes.count, 2)
        }
    }

    func testCanvasHarvesterRejectsLowConfidenceAndDeduplicatesFingerprints() throws {
        try withIsolatedHand(named: "CanvasDedup") { store in
            let built = HandwritingFixtures.pkStrokesForLine(
                "alpha beta gamma",
                hand: .handB,
                originX: 40,
                baselineY: 80,
                xHeight: 20,
                lineIndex: 0
            )
            let lowConfBoxes = built.wordBoxes.enumerated().map { idx, box in
                var copy = box
                copy.confidence = idx == 0 ? 0.65 : 0.90 // "alpha" < 0.78 must be rejected
                return copy
            }

            let first = CanvasHandwritingHarvester.harvestRecognizedWords(
                lowConfBoxes, from: built.strokes, store: store
            )
            XCTAssertEqual(first.wordsSaved, 2)
            XCTAssertFalse(store.hasWord("alpha"), "Low-confidence < 0.78 word must not be harvested")
            XCTAssertTrue(store.hasWord("beta"))
            XCTAssertTrue(store.hasWord("gamma"))

            // Second call with identical strokes must be deduplicated by StrokeFingerprint
            let second = CanvasHandwritingHarvester.harvestRecognizedWords(
                lowConfBoxes, from: built.strokes, store: store
            )
            XCTAssertEqual(second.wordsSaved, 0)
            // Harvested strokes ("beta", "gamma") are deduplicated; unharvested low-conf "alpha" remains
            let alphaBox = built.wordBoxes[0].canvasRect
            let alphaStrokes = built.strokes.filter { $0.renderBounds.midX <= alphaBox.maxX + 2 }
            let betaGammaStrokes = built.strokes.filter { $0.renderBounds.midX > alphaBox.maxX + 2 }
            XCTAssertTrue(CanvasHandwritingHarvester.filterUnharvested(betaGammaStrokes, excluding: []).isEmpty)
            XCTAssertEqual(CanvasHandwritingHarvester.filterUnharvested(built.strokes, excluding: []).count,
                           alphaStrokes.count)

            CanvasHandwritingHarvester.resetDeduplicationCache()
            XCTAssertEqual(CanvasHandwritingHarvester.filterUnharvested(built.strokes, excluding: []).count,
                           built.strokes.count)
        }
    }

    func testHandwritingSettingsPassiveAndNaturalFlowDefaultsAndPersistence() {
        let d = UserDefaults.standard
        let oldPassiveObj = d.object(forKey: "penpal.settings.passiveLearning")
        let oldNaturalObj = d.object(forKey: "penpal.settings.naturalFlow")
        defer {
            if let oldPassiveObj { d.set(oldPassiveObj, forKey: "penpal.settings.passiveLearning") }
            else { d.removeObject(forKey: "penpal.settings.passiveLearning") }
            if let oldNaturalObj { d.set(oldNaturalObj, forKey: "penpal.settings.naturalFlow") }
            else { d.removeObject(forKey: "penpal.settings.naturalFlow") }
        }

        let s = HandwritingSettings.shared
        // Fresh defaults are true when unset; toggling persists under documented keys
        s.passiveHandwritingLearning = false
        s.naturalHandwritingFlow = false
        XCTAssertEqual(d.object(forKey: "penpal.settings.passiveLearning") as? Bool, false)
        XCTAssertEqual(d.object(forKey: "penpal.settings.naturalFlow") as? Bool, false)

        s.passiveHandwritingLearning = true
        s.naturalHandwritingFlow = true
        XCTAssertEqual(d.object(forKey: "penpal.settings.passiveLearning") as? Bool, true)
        XCTAssertEqual(d.object(forKey: "penpal.settings.naturalFlow") as? Bool, true)
    }

    func testStrictModeInvariantPreservedForUnseenAndExactWords() throws {
        try withIsolatedHand(named: "StrictInvariant") { store in
            HandwritingFixtures.populateMinimalTrainingSet(hand: .handA, in: store)
            // Unseen word "cat" (only "a", "c", "t" are trained) in default .strict mode
            let seq = StrokeFont.layoutSequence(
                text: "cat",
                origin: CGPoint(x: 20, y: 60),
                xHeight: 20,
                maxX: 400,
                lineGap: 44,
                maxY: 300,
                messiness: 0,
                useUserHand: true,
                settings: .shared
            )
            // Only the 3 characters' strokes should be emitted — no connectors or fragments
            XCTAssertTrue(seq.strokes.allSatisfy { $0.source == .letters })
            XCTAssertEqual(Set(seq.strokes.compactMap(\.letterIndex)), Set([0, 1, 2]))

            // Exact word "the" keeps exact captured stroke geometry at messiness == 0
            let saved = try XCTUnwrap(store.variants(forWord: "the").first)
            let exact = try XCTUnwrap(store.inkStrokes(forWord: "the", originX: 20,
                                                       baselineY: 60, size: 20, messiness: 0))
            XCTAssertEqual(exact.strokes.count, saved.strokes.count)
            XCTAssertEqual(exact.strokes.first?.source, .exact)
        }
    }

    func testAdaptiveWritingStyleDoesNotDoubleSlantCapturedInk() {
        // Prompt slants right (+0.26 in unit space == -0.26 in view space dx/dy)
        let style = AdaptiveWritingStyle(xHeight: 20, tipWidth: 3, slant: -0.13, observedSlant: -0.26)
        let verticalCapture = InkStroke(
            points: [CGPoint(x: 100, y: 80), CGPoint(x: 105.2, y: 60)], // already slanted dx/dy = -0.26
            source: .exact,
            confidence: 1.0
        )
        let strictFallback = InkStroke(
            points: [CGPoint(x: 100, y: 80), CGPoint(x: 100, y: 60)],
            source: .letters,
            confidence: 0
        )

        let out = style.apply(to: [verticalCapture, strictFallback], baseline: 80, profileSlant: 0.26)
        // Captured ink with matching profileSlant receives 0 residual shear
        XCTAssertEqual(out[0].points[1].x, verticalCapture.points[1].x, accuracy: 0.001)
        // Unslanted fallback (confidence == 0) receives fallbackShear
        XCTAssertNotEqual(out[1].points[1].x, strictFallback.points[1].x)
    }

    func testHandwritingRendererSmoothedPreservesTelemetryAndRespectsAmount() throws {
        let stroke = InkStroke(
            points: [CGPoint(x: 10, y: 50), CGPoint(x: 20, y: 30), CGPoint(x: 30, y: 50)],
            widths: [3.0, 4.2, 3.2],
            pointTimes: [0.0, 0.04, 0.09],
            forces: [0.4, 0.8, 0.5],
            altitudes: [1.0, 1.2, 1.1],
            azimuths: [0.2, 0.4, 0.6]
        )

        let raw = HandwritingRenderer.smoothed(stroke, amount: 0)
        XCTAssertEqual(raw.points, stroke.points)

        let mid = HandwritingRenderer.smoothed(stroke, amount: 0.5)
        XCTAssertGreaterThan(mid.points.count, stroke.points.count)
        XCTAssertEqual(mid.widths?.count, mid.points.count)
        XCTAssertEqual(mid.pointTimes?.count, mid.points.count)
        XCTAssertEqual(mid.forces?.count, mid.points.count)
        XCTAssertEqual(mid.altitudes?.count, mid.points.count)
        XCTAssertEqual(mid.azimuths?.count, mid.points.count)
        XCTAssertEqual(try XCTUnwrap(mid.forces?.first), 0.4, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(mid.forces?.last), 0.5, accuracy: 0.001)
    }
}
