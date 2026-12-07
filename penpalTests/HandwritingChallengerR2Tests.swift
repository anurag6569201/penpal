//
//  HandwritingChallengerR2Tests.swift
//  penpalTests
//
//  Gate 2 Challenger Shard 1: R2 Quality, Persistence & Math Safety
//  boundary, error-contract, persistence, and adversarial probes.
//

import XCTest
import CoreGraphics
import PencilKit
import UIKit
@testable import penpal

@MainActor
final class HandwritingChallengerR2Tests: XCTestCase {

    // MARK: - Helpers

    private var savedSettings: (
        variation: Double,
        letterSpacing: Double,
        wordSpacing: Double,
        lineSpacing: Double,
        penWidth: Double,
        smoothness: Double,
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
            s.naturalHandwritingFlow
        )
        s.letterSpacingScale = 1.0
        s.wordSpacingScale = 1.0
        s.lineSpacingScale = 1.0
        s.penWidthScale = 0.55
        s.smoothness = 0.5
        s.naturalHandwritingFlow = true
        GlyphPDM.shared.invalidateAll()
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
            s.naturalHandwritingFlow = saved.naturalFlow
        }
        GlyphPDM.shared.invalidateAll()
        InkUnity.shared.endSentence()
        super.tearDown()
    }

    private func withIsolatedHand(
        named name: String = "ChallengerR2",
        _ body: @MainActor (PersonalFontStore) throws -> Void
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

    private func makePKStrokes(
        for glyph: PersonalGlyph,
        originX: CGFloat = 30,
        baselineY: CGFloat = 60,
        xHeight: CGFloat = 20
    ) -> [PKStroke] {
        HandwritingFixtures.pkStrokes(
            for: glyph,
            originX: originX,
            baselineY: baselineY,
            xHeight: xHeight,
            startDate: Date(timeIntervalSince1970: 1_700_010_000)
        ).strokes
    }

    // MARK: - 1. PersonalFontStore Legacy Decoding, Purges & Provenance Priority

    func testLegacyV1ThroughV4DecodingAndParagraphCapturePurge() throws {
        try withIsolatedHand(named: "LegacyMigration") { store in
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ChallengerLegacy-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            // 1. Legacy v1 letters-only dictionary ([String: PersonalGlyph]) without optional metadata
            let v1JSON = """
            {
              "a": {
                "width": 0.6,
                "strokes": [[[0.0, 0.0], [0.3, 1.0], [0.6, 0.0]]]
              },
              "k": {
                "width": 0.5,
                "strokes": [[[0.0, 1.5], [0.0, 0.0]], [[0.4, 1.0], [0.0, 0.5], [0.4, 0.0]]],
                "inputSource": "style_transfer"
              }
            }
            """.data(using: .utf8)!
            let v1URL = tempDir.appendingPathComponent("v1.penpalglyphs")
            try v1JSON.write(to: v1URL)
            try store.installGlyphBank(from: v1URL)
            XCTAssertEqual(store.variantCount(forChar: "a"), 1)
            XCTAssertEqual(store.variantCount(forChar: "k"), 0, "v1 style_transfer glyph must be purged")

            // 2. Legacy v2/v3/v4 PersonalFontData JSON + paragraphCaptureID purge + style_transfer purge
            for version in [2, 3, 4] {
                let payloadJSON = """
                {
                  "schemaVersion": \(version),
                  "glyphs": {
                    "b": [
                      {
                        "width": 0.55,
                        "strokes": [[[0.05, 1.6], [0.05, 0.0], [0.45, 0.4], [0.05, 0.8]]]
                      },
                      {
                        "width": 0.55,
                        "strokes": [[[0.05, 1.6], [0.05, 0.0], [0.45, 0.4], [0.05, 0.8]]],
                        "inputSource": "style_transfer"
                      }
                    ]
                  },
                  "words": {
                    "hello": [
                      {
                        "width": 2.2,
                        "strokes": [[[0.0, 0.0], [0.5, 1.0], [1.0, 0.0], [1.6, 1.0], [2.2, 0.0]]],
                        "paragraphCaptureID": "legacy-para-1"
                      },
                      {
                        "width": 2.1,
                        "strokes": [[[0.0, 0.0], [0.4, 0.9], [1.0, 0.1], [1.6, 0.9], [2.1, 0.0]]],
                        "inputSource": "pencil"
                      }
                    ],
                    "paraonly": [
                      {
                        "width": 2.5,
                        "strokes": [[[0.0, 0.0], [1.2, 0.9], [2.5, 0.0]]],
                        "paragraphCaptureID": "legacy-para-2"
                      }
                    ]
                  }
                }
                """.data(using: .utf8)!
                let url = tempDir.appendingPathComponent("v\(version).penpalglyphs")
                try payloadJSON.write(to: url)
                try store.installGlyphBank(from: url)

                XCTAssertEqual(store.variantCount(forChar: "b"), 1, "v\(version) should decode 'b' and purge style_transfer")
                XCTAssertEqual(store.variantCount(forWord: "hello"), 1, "v\(version) should keep valid 'hello' and purge paragraphCaptureID")
                XCTAssertFalse(store.hasWord("paraonly"), "v\(version) paragraphCaptureID-only word must be purged")
                XCTAssertEqual(store.styleDescriptor.sampleCount, 2)
            }
        }
    }

    func testStyleTransferNeverPersistedAcrossSaveLoadAndProfileSwitches() throws {
        let profiles = HandProfiles.shared
        let original = try XCTUnwrap(profiles.activeID)
        let profileA = profiles.addProfile(named: "Challenger-ProfileA")
        let profileB = profiles.addProfile(named: "Challenger-ProfileB")
        defer {
            profiles.activate(original)
            profiles.delete(profileA.id)
            profiles.delete(profileB.id)
        }

        profiles.activate(profileA.id)
        let store = PersonalFontStore.shared
        let aGlyph = HandwritingFixtures.unitGlyph(for: "a", hand: .handA, seed: 1)
        XCTAssertTrue(store.addGlyph(from: makePKStrokes(for: aGlyph), for: "a",
                                     baselineY: 60, xHeight: 20, provenance: .manual))
        let countAfterReal = store.styleDescriptor.sampleCount
        XCTAssertEqual(countAfterReal, 1)

        // Generate style_transfer glyphs and run natural layout (which synthesizes unseen glyphs)
        let synthK = try XCTUnwrap(HandwritingStyleTransfer.synthesizeGlyph(
            for: "k", style: store.styleDescriptor, corpusGlyphs: [:], messiness: 0.5, seed: 7
        ))
        XCTAssertEqual(synthK.inputSource, GlyphProvenance.styleTransfer.rawValue)
        XCTAssertFalse(store.addGlyph(from: makePKStrokes(for: synthK), for: "k",
                                      baselineY: 60, xHeight: 20, provenance: .styleTransfer))
        XCTAssertFalse(store.addWord(from: makePKStrokes(for: synthK), for: "kayak",
                                     baselineY: 60, xHeight: 20, provenance: .styleTransfer))

        let _ = StrokeFont.layoutSequence(
            text: "quick zebra jump",
            origin: CGPoint(x: 20, y: 80),
            xHeight: 20,
            maxX: 500,
            lineGap: 44,
            maxY: 400,
            messiness: 0.4,
            useUserHand: true,
            settings: .shared,
            allowSynthesis: true,
            flowMode: .natural
        )

        XCTAssertEqual(store.styleDescriptor.sampleCount, countAfterReal,
                       "Natural layout synthesis must never increment styleDescriptor.sampleCount")
        XCTAssertEqual(store.variantCount(forChar: "k"), 0)

        // Flush, switch to profile B, switch back to profile A, and inspect persisted JSON on disk
        store.flushAllStores()
        let fontURLA = HandProfiles.fileURL("personal_font.json")
        let diskStringA = try String(contentsOf: fontURLA, encoding: .utf8)
        XCTAssertFalse(diskStringA.contains(GlyphProvenance.styleTransfer.rawValue),
                       "style_transfer must never be written to personal_font.json")

        profiles.activate(profileB.id)
        XCTAssertEqual(store.styleDescriptor.sampleCount, 0)

        profiles.activate(profileA.id)
        XCTAssertEqual(store.styleDescriptor.sampleCount, countAfterReal)
        XCTAssertEqual(store.variantCount(forChar: "a"), 1)
        XCTAssertEqual(store.variantCount(forChar: "k"), 0)
    }

    func testProvenancePriorityUpgradesAndNeverEvictsHigherPriority() throws {
        try withIsolatedHand(named: "ProvenanceEdge") { store in
            // Create 3 distinct shapes for 'e'
            let handWide = HandFixtureSpec(
                name: "Wide", slant: -0.15, aspectRatio: 1.35, ascenderRatio: 1.6,
                descenderRatio: -0.5, tHeightRatio: 1.4, connectedness: 0,
                downstrokeBias: 1.2, baseWidthUnit: 0.2, baseSpeed: 7
            )
            let handNarrow = HandFixtureSpec(
                name: "Narrow", slant: 0.35, aspectRatio: 0.65, ascenderRatio: 1.6,
                descenderRatio: -0.5, tHeightRatio: 1.4, connectedness: 0,
                downstrokeBias: 1.2, baseWidthUnit: 0.2, baseSpeed: 7
            )
            let pk1 = makePKStrokes(for: HandwritingFixtures.unitGlyph(for: "e", hand: .handA, seed: 1))
            let pk2 = makePKStrokes(for: HandwritingFixtures.unitGlyph(for: "e", hand: handWide, seed: 2))
            let pk3 = makePKStrokes(for: HandwritingFixtures.unitGlyph(for: "e", hand: handNarrow, seed: 3))

            // 1. Fill all 3 slots with .passiveCanvas
            XCTAssertTrue(store.addGlyph(from: pk1, for: "e", baselineY: 60, xHeight: 20,
                                         provenance: .passiveCanvas, qualityOverride: 0.90))
            XCTAssertTrue(store.addGlyph(from: pk2, for: "e", baselineY: 60, xHeight: 20,
                                         provenance: .passiveCanvas, qualityOverride: 0.60))
            XCTAssertTrue(store.addGlyph(from: pk3, for: "e", baselineY: 60, xHeight: 20,
                                         provenance: .passiveCanvas, qualityOverride: 0.85))
            XCTAssertEqual(store.variantCount(forChar: "e"), 3)

            // 2. Incoming .manual with similar shape to slot 0 and LOWER quality must upgrade slot 0 before dedup
            XCTAssertTrue(store.addGlyph(from: pk1, for: "e", baselineY: 60, xHeight: 20,
                                         provenance: .manual, qualityOverride: 0.25))
            XCTAssertEqual(store.variantCount(forChar: "e"), 3)
            XCTAssertEqual(store.variants(forChar: "e")[0].inputSource, GlyphProvenance.manual.rawValue)

            // 3. Incoming .quickCapture with distinct shape replaces lowest-quality .passiveCanvas (slot 1, q=0.60)
            let handSlantedNeg = HandFixtureSpec(
                name: "Left", slant: -0.35, aspectRatio: 1.0, ascenderRatio: 1.6,
                descenderRatio: -0.5, tHeightRatio: 1.4, connectedness: 0,
                downstrokeBias: 1.2, baseWidthUnit: 0.2, baseSpeed: 7
            )
            let pk4 = makePKStrokes(for: HandwritingFixtures.unitGlyph(for: "e", hand: handSlantedNeg, seed: 4))
            XCTAssertTrue(store.addGlyph(from: pk4, for: "e", baselineY: 60, xHeight: 20,
                                         provenance: .quickCapture, qualityOverride: 0.70))
            XCTAssertEqual(store.variantCount(forChar: "e"), 3)
            XCTAssertEqual(
                store.variants(forChar: "e").filter { $0.inputSource == GlyphProvenance.manual.rawValue }.count,
                1
            )

            // 4. Fill remaining .passiveCanvas slot (slot 2) with another .quickCapture
            let handTallWide = HandFixtureSpec(
                name: "TallWide", slant: 0.10, aspectRatio: 1.45, ascenderRatio: 1.8,
                descenderRatio: -0.5, tHeightRatio: 1.4, connectedness: 0,
                downstrokeBias: 1.2, baseWidthUnit: 0.2, baseSpeed: 7
            )
            let pk5 = makePKStrokes(for: HandwritingFixtures.unitGlyph(for: "e", hand: handTallWide, seed: 5))
            XCTAssertTrue(store.addGlyph(from: pk5, for: "e", baselineY: 60, xHeight: 20,
                                         provenance: .quickCapture, qualityOverride: 0.75))

            // Now slots are [manual, quickCapture, quickCapture].
            // A new distinct .quickCapture MUST NOT evict the higher-priority .manual variant!
            let handExtra = HandFixtureSpec(
                name: "Extra", slant: -0.25, aspectRatio: 0.72, ascenderRatio: 1.5,
                descenderRatio: -0.5, tHeightRatio: 1.4, connectedness: 0,
                downstrokeBias: 1.2, baseWidthUnit: 0.2, baseSpeed: 7
            )
            let pk6 = makePKStrokes(for: HandwritingFixtures.unitGlyph(for: "e", hand: handExtra, seed: 6))
            _ = store.addGlyph(from: pk6, for: "e", baselineY: 60, xHeight: 20,
                               provenance: .quickCapture, qualityOverride: 0.95)
            XCTAssertEqual(store.variantCount(forChar: "e"), 3)
            XCTAssertTrue(
                store.variants(forChar: "e").contains(where: { $0.inputSource == GlyphProvenance.manual.rawValue }),
                "Lower-priority .quickCapture must NEVER evict an existing .manual variant"
            )
        }
    }

    // MARK: - 2. HandwritingStyleTransfer Boundary & Determinism Probes

    func testStyleTransferEmptyCorpusAndSinglePointDotGlyphs() {
        let emptyDesc = HandStyleDescriptor.extract(
            from: [:],
            words: [:],
            profile: HandwritingProfile(),
            metrics: HandMetrics()
        )
        XCTAssertEqual(emptyDesc.sampleCount, 0)

        // Space has no strokes -> nil
        XCTAssertNil(HandwritingStyleTransfer.synthesizeGlyph(
            for: " ", style: emptyDesc, corpusGlyphs: [:], messiness: 0, seed: 1
        ))

        // Single-point glyphs (".", "·") cannot satisfy isValid (points >= 2) -> nil cleanly without crash
        XCTAssertNil(HandwritingStyleTransfer.synthesizeGlyph(
            for: ".", style: emptyDesc, corpusGlyphs: [:], messiness: 0.5, seed: 1
        ))
        XCTAssertNil(HandwritingStyleTransfer.synthesizeGlyph(
            for: "·", style: emptyDesc, corpusGlyphs: [:], messiness: 0.5, seed: 1
        ))

        // Multi-dot / dot-containing characters (":", "i", "j", "!", "?", "÷") must synthesize cleanly
        for ch: Character in [":", "i", "j", "!", "?", "÷"] {
            let g = HandwritingStyleTransfer.synthesizeGlyph(
                for: ch, style: emptyDesc, corpusGlyphs: [:], messiness: 0.6, seed: 42
            )
            XCTAssertNotNil(g, "Expected valid synthesis for '\(ch)'")
            if let g {
                XCTAssertTrue(PersonalFontStore.isValid(g), "Invalid synthesized glyph for '\(ch)'")
            }
        }

        // Corpus containing only 1-point dot glyphs must not produce NaN or crash
        let dotGlyph = PersonalGlyph(width: 0.2, strokes: [[CGPoint(x: 0.1, y: 0.2)]], widths: [[0.1]])
        let colonDotGlyph = PersonalGlyph(
            width: 0.2,
            strokes: [[CGPoint(x: 0.1, y: 0.8)], [CGPoint(x: 0.1, y: 0.1)]],
            widths: [[0.1], [0.1]]
        )
        let dotDesc = HandStyleDescriptor.extract(
            from: [".": [dotGlyph], ":": [colonDotGlyph]],
            words: [:],
            profile: HandwritingProfile(),
            metrics: HandMetrics()
        )
        XCTAssertTrue(dotDesc.slant.isFinite)
        XCTAssertTrue(dotDesc.aspectRatio.isFinite)
        XCTAssertTrue(dotDesc.pressureMean.isFinite)
        XCTAssertNotNil(HandwritingStyleTransfer.synthesizeGlyph(
            for: "a", style: dotDesc, corpusGlyphs: [".": [dotGlyph], ":": [colonDotGlyph]], messiness: 0.5, seed: 1
        ))
    }

    func testStyleTransferNonASCIIEmojiAndProtectedMathSymbols() throws {
        let slantedWideStyle = HandStyleDescriptor(
            slant: 0.40,
            aspectRatio: 1.40,
            ascender: 2.0,
            descender: -0.9,
            tHeight: 1.6,
            pressureMean: 0.15,
            pressureCV: 0.20,
            downstrokeBias: 1.35,
            curvature: 0.5,
            speedMean: 8.0,
            accelerationCV: 0.22,
            connectedness: 0.6,
            sampleCount: 10
        )

        // Math symbols must keep their canonical center anchor and height (protected from slant/aspect warp)
        for ch: Character in ["+", "=", "√", "π", "∫"] {
            let g = try XCTUnwrap(HandwritingStyleTransfer.synthesizeGlyph(
                for: ch, style: slantedWideStyle, corpusGlyphs: [:], messiness: 1.0, seed: 123
            ))
            XCTAssertTrue(PersonalFontStore.isValid(g))
            let ys = g.strokes.flatMap { $0.map(\.y) }
            let lo = try XCTUnwrap(ys.min())
            let hi = try XCTUnwrap(ys.max())
            let center = (lo + hi) / 2
            let anchor = try XCTUnwrap(GlyphAlign.mathAnchors[ch])
            XCTAssertEqual(center, anchor.center, accuracy: 0.04, "Math symbol '\(ch)' drifted from anchor center")
            if let expectedH = anchor.height {
                XCTAssertEqual(hi - lo, expectedH, accuracy: 0.06, "Math symbol '\(ch)' changed canonical height")
            }
        }

        // Non-ASCII accented, emoji, and CJK characters must not crash
        for ch: Character in ["é", "ñ", "😀", "中"] {
            let g = try XCTUnwrap(HandwritingStyleTransfer.synthesizeGlyph(
                for: ch, style: slantedWideStyle, corpusGlyphs: [:], messiness: 0.5, seed: 9
            ))
            XCTAssertTrue(PersonalFontStore.isValid(g))
        }
    }

    func testStyleTransferExtremeHandStyleDescriptorSafety() {
        let extremeStyles: [HandStyleDescriptor] = [
            HandStyleDescriptor(
                slant: .nan, aspectRatio: .nan, ascender: .nan, descender: .nan,
                tHeight: .nan, pressureMean: .nan, pressureCV: .nan, downstrokeBias: .nan,
                curvature: .nan, speedMean: .nan, accelerationCV: .nan, connectedness: .nan,
                sampleCount: 0
            ),
            HandStyleDescriptor(
                slant: 50, aspectRatio: 100, ascender: 50, descender: -50,
                tHeight: 50, pressureMean: 100, pressureCV: 50, downstrokeBias: 50,
                curvature: 50, speedMean: 10000, accelerationCV: 50, connectedness: 10,
                sampleCount: 5
            ),
            HandStyleDescriptor(
                slant: -50, aspectRatio: 0.01, ascender: 0.2, descender: 5.0,
                tHeight: 0.2, pressureMean: 0.001, pressureCV: -1, downstrokeBias: 0.1,
                curvature: -5, speedMean: -5, accelerationCV: -1, connectedness: -2,
                sampleCount: 5
            ),
        ]

        for (idx, style) in extremeStyles.enumerated() {
            for ch: Character in ["a", "b", "t", "g", "A", "5", "?"] {
                let g = HandwritingStyleTransfer.synthesizeGlyph(
                    for: ch, style: style, corpusGlyphs: [:], messiness: 0.8, seed: UInt64(idx + 1)
                )
                XCTAssertNotNil(g, "Extreme style #\(idx) should clamp safely instead of returning nil for '\(ch)'")
                if let g {
                    XCTAssertTrue(PersonalFontStore.isValid(g))
                    let allWidths = g.widths?.flatMap { $0 } ?? []
                    XCTAssertTrue(allWidths.allSatisfy { $0.isFinite && $0 > 0 && $0 <= 1.0 },
                                  "Extreme style #\(idx) produced out-of-range widths for '\(ch)': \(allWidths)")
                    if ch == "A" || ch == "5" {
                        let ys = g.strokes.flatMap { $0.map(\.y) }
                        let h = (ys.max() ?? 0) - (ys.min() ?? 0)
                        XCTAssertGreaterThan(h, 0.8, "Extreme style #\(idx) crushed '\(ch)' height to \(h)")
                    }
                    if ch == "t" {
                        let ys = g.strokes.flatMap { $0.map(\.y) }
                        XCTAssertGreaterThan(ys.max() ?? 0, 1.05, "Extreme style #\(idx) inverted 't' stem below crossbar")
                    }
                }
            }
        }
    }

    func testStyleTransferZeroMessinessDeterminismVsMaxMessinessBounds() throws {
        let style = HandStyleDescriptor(
            slant: 0.24, aspectRatio: 0.92, ascender: 1.75, descender: -0.65,
            tHeight: 1.48, pressureMean: 0.14, pressureCV: 0.20, downstrokeBias: 1.38,
            curvature: 0.45, speedMean: 7.5, accelerationCV: 0.24, connectedness: 0.5,
            sampleCount: 12
        )

        for ch: Character in ["a", "b", "e", "g", "k", "o", "s", "t", "z"] {
            let z1 = try XCTUnwrap(HandwritingStyleTransfer.synthesizeGlyph(
                for: ch, style: style, corpusGlyphs: [:], messiness: 0, seed: 1
            ))
            let z2 = try XCTUnwrap(HandwritingStyleTransfer.synthesizeGlyph(
                for: ch, style: style, corpusGlyphs: [:], messiness: 0, seed: 987654
            ))
            XCTAssertEqual(z1.strokes, z2.strokes, "messiness == 0 must be deterministic for '\(ch)'")
            XCTAssertEqual(z1.widths, z2.widths)
            XCTAssertEqual(z1.pointTimes, z2.pointTimes)

            let m1 = try XCTUnwrap(HandwritingStyleTransfer.synthesizeGlyph(
                for: ch, style: style, corpusGlyphs: [:], messiness: 1.0, seed: 101
            ))
            let m2 = try XCTUnwrap(HandwritingStyleTransfer.synthesizeGlyph(
                for: ch, style: style, corpusGlyphs: [:], messiness: 1.0, seed: 202
            ))
            XCTAssertNotEqual(m1.strokes, m2.strokes, "messiness == 1 should vary across seeds for '\(ch)'")
            XCTAssertEqual(m1.width, z1.width, accuracy: 0.15)
            let zYs = z1.strokes.flatMap { $0.map(\.y) }
            let mYs = m1.strokes.flatMap { $0.map(\.y) }
            XCTAssertEqual((mYs.max() ?? 0) - (mYs.min() ?? 0),
                           (zYs.max() ?? 0) - (zYs.min() ?? 0),
                           accuracy: 0.15)
        }
    }

    // MARK: - 3. ReplyInkStyle.prepare & pencilStroke Safety

    func testReplyInkStyleHandlesDotsNaNInfAndBaseWidthSweep() throws {
        // 1. Single-point dot stroke with NaN/Inf metadata
        let dirtyDot = InkStroke(
            points: [CGPoint(x: 42, y: 84)],
            opacity: .nan,
            isDot: true,
            dotRadius: .nan,
            widths: [.nan],
            pointTimes: [.infinity],
            forces: [.nan],
            altitudes: [.infinity],
            azimuths: [-.infinity]
        )
        let preparedDot = try XCTUnwrap(ReplyInkStyle.prepare([dirtyDot], baseWidth: 3.0).first)
        XCTAssertTrue(preparedDot.dotRadius.isFinite && preparedDot.dotRadius >= 1.5)
        XCTAssertEqual(preparedDot.opacity, 1.0, accuracy: 0.001)
        let pkDot = try XCTUnwrap(ReplyInkStyle.pencilStroke(from: preparedDot, baseWidth: 3.0, color: .black))
        XCTAssertGreaterThanOrEqual(pkDot.path.count, 2)
        for pt in pkDot.path {
            XCTAssertGreaterThanOrEqual(pt.size.width, 3.0)
            XCTAssertEqual(pt.opacity, 1.0, accuracy: 0.001)
            XCTAssertTrue(pt.force.isFinite && pt.force >= 0)
            XCTAssertTrue(pt.altitude.isFinite && pt.altitude >= 0 && pt.altitude <= .pi / 2)
            XCTAssertTrue(pt.azimuth.isFinite)
        }

        // Non-dot 1-point stroke is rejected cleanly
        let invalidSingle = InkStroke(points: [CGPoint(x: 10, y: 10)], isDot: false)
        XCTAssertTrue(ReplyInkStyle.prepare([invalidSingle], baseWidth: 4.0).isEmpty)
        XCTAssertNil(ReplyInkStyle.pencilStroke(from: invalidSingle, baseWidth: 4.0, color: .black))

        // 2. Polyline stroke with NaN/Inf/negative telemetry across baseWidth 1.0 ... 24.0
        let dirtyPoly = InkStroke(
            points: [
                CGPoint(x: 10, y: 50),
                CGPoint(x: 25, y: 30),
                CGPoint(x: 40, y: 50),
                CGPoint(x: 55, y: 35)
            ],
            opacity: .nan,
            widths: [.nan, 0.2, .infinity, 5.0],
            pointTimes: [.nan, 0.05, 0.01, -.infinity],
            forces: [.nan, -2.0, .infinity, 0.7],
            altitudes: [.nan, -1.0, 5.0, .infinity],
            azimuths: [.nan, .infinity, -.infinity, 0.3]
        )

        for bw: CGFloat in [1.0, 2.0, 2.9, 3.0, 3.5, 6.0, 12.0, 18.0, 24.0] {
            let prep = try XCTUnwrap(ReplyInkStyle.prepare([dirtyPoly], baseWidth: bw).first)
            let smoothed = HandwritingRenderer.smoothed(prep, amount: 0.5)
            let pk = try XCTUnwrap(ReplyInkStyle.pencilStroke(from: smoothed, baseWidth: bw, color: .blue))

            var prevTime = -Double.infinity
            for pt in pk.path {
                XCTAssertTrue(pt.location.x.isFinite && pt.location.y.isFinite)
                XCTAssertTrue(pt.size.width.isFinite)
                XCTAssertGreaterThanOrEqual(pt.size.width, 3.0,
                                            "baseWidth \(bw) produced width \(pt.size.width) < 3.0")
                XCTAssertTrue(pt.timeOffset.isFinite)
                XCTAssertGreaterThan(pt.timeOffset, prevTime, "timeOffset must be strictly increasing")
                prevTime = pt.timeOffset
                XCTAssertTrue(pt.force.isFinite && pt.force >= 0)
                XCTAssertTrue(pt.altitude.isFinite && pt.altitude >= 0 && pt.altitude <= .pi / 2)
                XCTAssertTrue(pt.azimuth.isFinite)
                if bw >= 3.0 {
                    XCTAssertEqual(pt.opacity, 1.0, accuracy: 0.001,
                                   "baseWidth \(bw) >= 3 must preserve opacity == 1")
                }
            }

            // 3. 3-point stroke with [2, 4, 2] widths must preserve pressure modulation (widths[1] > widths[0])
            let threePoint = InkStroke(
                points: [CGPoint(x: 20, y: 30), CGPoint(x: 40, y: 60), CGPoint(x: 60, y: 30)],
                widths: [2, 4, 2],
                confidence: 0.1
            )
            let prepThree = try XCTUnwrap(ReplyInkStyle.prepare([threePoint], baseWidth: bw).first)
            let threeWidths = try XCTUnwrap(prepThree.widths)
            XCTAssertGreaterThan(threeWidths[1], threeWidths[0],
                                 "3-point stroke at baseWidth \(bw) must preserve peak pressure modulation")
        }
    }

    // MARK: - 4. StrokeFont.layoutSequence, GlyphPDM & FragmentBank Boundaries

    func testStrokeFontLayoutSequenceBoundaryCases() throws {
        try withIsolatedHand(named: "LayoutBoundaries") { store in
            let wGlyph = HandwritingFixtures.unitGlyph(for: "a", hand: .handA, seed: 1)
            XCTAssertTrue(store.addWord(from: makePKStrokes(for: wGlyph), for: "hello",
                                        baselineY: 60, xHeight: 20, provenance: .manual))

            // 1. Empty & whitespace strings
            for blank in ["", "   ", "\n\n"] {
                let seq = StrokeFont.layoutSequence(
                    text: blank,
                    origin: CGPoint(x: 20, y: 80),
                    xHeight: 20,
                    maxX: 400,
                    lineGap: 44,
                    maxY: 400,
                    messiness: 0,
                    useUserHand: true,
                    settings: .shared,
                    flowMode: .natural
                )
                XCTAssertTrue(seq.strokes.isEmpty)
                XCTAssertFalse(seq.clipped)
                XCTAssertTrue(seq.bottomY.isFinite)
            }

            // 2. Very narrow maxX wraps multi-word text cleanly onto distinct lines without infinite loop
            for mode in [HandwritingFlowMode.strict, .natural] {
                let narrow = StrokeFont.layoutSequence(
                    text: "alpha beta gamma",
                    origin: CGPoint(x: 20, y: 80),
                    xHeight: 20,
                    maxX: 25,
                    lineGap: 44,
                    maxY: 600,
                    messiness: 0,
                    useUserHand: true,
                    settings: .shared,
                    allowSynthesis: mode == .natural,
                    flowMode: mode
                )
                XCTAssertFalse(narrow.clipped)
                let word0MaxY = narrow.strokes.filter { $0.wordIndex == 0 }.flatMap(\.points).map(\.y).max() ?? 0
                let word1MinY = narrow.strokes.filter { $0.wordIndex == 1 }.flatMap(\.points).map(\.y).min() ?? 0
                XCTAssertGreaterThan(word1MinY, word0MaxY, "Narrow maxX should wrap word 1 below word 0 in \(mode)")
            }

            // 3. Consecutive punctuation "hello!?" (trained core + untrained fallback)
            for mode in [HandwritingFlowMode.strict, .natural] {
                let punctSeq = StrokeFont.layoutSequence(
                    text: "hello!? world!?",
                    origin: CGPoint(x: 20, y: 80),
                    xHeight: 20,
                    maxX: 600,
                    lineGap: 44,
                    maxY: 400,
                    messiness: 0,
                    useUserHand: true,
                    settings: .shared,
                    allowSynthesis: mode == .natural,
                    flowMode: mode
                )
                XCTAssertFalse(punctSeq.clipped)
                XCTAssertFalse(punctSeq.strokes.isEmpty)
                for s in punctSeq.strokes {
                    XCTAssertTrue(s.points.allSatisfy { $0.x.isFinite && $0.y.isFinite })
                }
                let word0Strokes = punctSeq.strokes.filter { $0.wordIndex == 0 }
                let word1Strokes = punctSeq.strokes.filter { $0.wordIndex == 1 }
                XCTAssertFalse(word0Strokes.isEmpty)
                XCTAssertFalse(word1Strokes.isEmpty)
                XCTAssertGreaterThan(
                    word1Strokes.flatMap(\.points).map(\.x).min() ?? 0,
                    word0Strokes.flatMap(\.points).map(\.x).max() ?? 0
                )
            }

            // 4. Math expressions in .strict mode stay strict (no connectors, no fragments, exact deterministic fallback)
            let mathText = "3x + 5 = √(π) + ∫"
            let mathStrict1 = StrokeFont.layoutSequence(
                text: mathText,
                origin: CGPoint(x: 20, y: 80),
                xHeight: 20,
                maxX: 600,
                lineGap: 44,
                maxY: 400,
                messiness: 0,
                useUserHand: true,
                settings: .shared,
                allowSynthesis: false,
                flowMode: .strict
            )
            let mathStrict2 = StrokeFont.layoutSequence(
                text: mathText,
                origin: CGPoint(x: 20, y: 80),
                xHeight: 20,
                maxX: 600,
                lineGap: 44,
                maxY: 400,
                messiness: 0,
                useUserHand: true,
                settings: .shared
            )
            XCTAssertEqual(mathStrict1.strokes.map(\.points), mathStrict2.strokes.map(\.points))
            XCTAssertTrue(mathStrict1.strokes.allSatisfy { $0.source == .letters && $0.confidence == 0 })
        }
    }

    func testNaturalModeZeroMessinessSemiCursiveIsDeterministicAndHasPointTimes() throws {
        try withIsolatedHand(named: "NaturalSemiCursive") { store in
            HandwritingFixtures.populateMinimalTrainingSet(hand: .handA, in: store)
            let text = "the quick brown fox jumps over a lazy dog"
            @MainActor func runLayout() -> WritingSequence {
                StrokeFont.layoutSequence(
                    text: text,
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
            }
            let seq1 = runLayout()
            let seq2 = runLayout()
            XCTAssertFalse(seq1.strokes.isEmpty)
            XCTAssertEqual(seq1.strokes.map(\.points), seq2.strokes.map(\.points),
                           "Semi-cursive natural layout at messiness == 0 must be deterministic")
            for stroke in seq1.strokes where !stroke.isDot && stroke.points.count > 1 {
                XCTAssertNotNil(stroke.pointTimes,
                                "Every non-dot InkStroke (including LigatureEngine joiners) in .natural mode must have pointTimes")
                XCTAssertEqual(stroke.pointTimes?.count, stroke.points.count)
            }
        }
    }

    func testGlyphPDMAndFragmentBankDegenerateInputs() throws {
        GlyphPDM.shared.invalidateAll()

        // 1. GlyphPDM with 1-point dot glyphs -> nil cleanly
        let dot1 = PersonalGlyph(width: 0.2, strokes: [[CGPoint(x: 0.1, y: 0.05)]])
        let dot2 = PersonalGlyph(width: 0.2, strokes: [[CGPoint(x: 0.15, y: 0.08)]])
        XCTAssertNil(GlyphPDM.shared.sample(key: "deg:dot", seed: 1, forChar: ".", messiness: 0.8, variants: [dot1, dot2]))

        // 2. GlyphPDM with zero-height horizontal strokes -> finite or nil
        let flat1 = PersonalGlyph(width: 0.5, strokes: [[CGPoint(x: 0, y: 0.5), CGPoint(x: 0.5, y: 0.5)]])
        let flat2 = PersonalGlyph(width: 0.5, strokes: [[CGPoint(x: 0, y: 0.65), CGPoint(x: 0.5, y: 0.65)]])
        if let flatSample = GlyphPDM.shared.sample(key: "deg:flat", seed: 2, forChar: "-", messiness: 0.8, variants: [flat1, flat2]) {
            XCTAssertTrue(PersonalFontStore.isValid(flatSample))
        }

        // 3. GlyphPDM with mismatched stroke count & mismatched dot topology -> nil cleanly
        let oneStroke = HandwritingFixtures.unitGlyph(for: "i", hand: .handA, seed: 1)
        let twoStrokes = PersonalGlyph(
            width: 0.3,
            strokes: [oneStroke.strokes[0], [CGPoint(x: 0.1, y: 1.3), CGPoint(x: 0.15, y: 1.35)]]
        )
        XCTAssertNil(GlyphPDM.shared.sample(key: "deg:mismatchCount", seed: 3, forChar: "i",
                                            messiness: 0.8, variants: [dot1, oneStroke]))
        XCTAssertNil(GlyphPDM.shared.sample(key: "deg:mismatchDot", seed: 4, forChar: "i",
                                            messiness: 0.8, variants: [oneStroke, twoStrokes]))

        // 4. GlyphPDM with NaN coordinates -> nil cleanly
        let nanGlyph = PersonalGlyph(width: 0.5, strokes: [[CGPoint(x: CGFloat.nan, y: 0), CGPoint(x: 0.5, y: 1)]])
        XCTAssertNil(GlyphPDM.shared.sample(key: "deg:nan", seed: 5, forChar: "a",
                                            messiness: 0.8, variants: [flat1, nanGlyph]))

        // 5. FragmentBank.stitch with 1-point / zero-height / mismatched fragments
        try withIsolatedHand(named: "FragDegenerate") { _ in
            let twoDotWord = PersonalGlyph(
                width: 0.5,
                strokes: [[CGPoint(x: 0.1, y: 1.2)], [CGPoint(x: 0.4, y: 0.1)]],
                quality: 0.9
            )
            FragmentBank.shared.rebuild(words: ["ii": [twoDotWord]])
            _ = FragmentBank.shared.stitch("iiii", connectedness: 0.8)

            let zeroH = PersonalGlyph(
                width: 0.9,
                strokes: [[CGPoint(x: 0.05, y: 0.5), CGPoint(x: 0.45, y: 0.5), CGPoint(x: 0.85, y: 0.5)]],
                quality: 0.9
            )
            FragmentBank.shared.rebuild(words: ["aa": [zeroH]])
            if let stitchedFlat = FragmentBank.shared.stitch("aaaa", connectedness: 0.5) {
                XCTAssertTrue(PersonalFontStore.isValid(stitchedFlat))
            }

            // Mismatched width far outside expected 0.65...1.45 * expected must return nil
            let giantWidth = PersonalGlyph(
                width: 8.0,
                strokes: [[CGPoint(x: 0, y: 0), CGPoint(x: 4, y: 1), CGPoint(x: 8, y: 0)]],
                quality: 0.9
            )
            FragmentBank.shared.rebuild(words: ["ab": [giantWidth]])
            XCTAssertNil(FragmentBank.shared.stitch("ab", connectedness: 0))
        }
    }
}
