//
//  InteractionPolicyTests.swift
//  penpalTests
//
//  Verifies mode-aware Penpal interaction triggers, passive-note quietness,
//  conversational Auto-flow guardrails, and spatial/temporal thought clustering.
//

import XCTest
import PencilKit
@testable import penpal

final class InteractionPolicyTests: XCTestCase {

    // MARK: - Helpers

    private func stroke(
        x: CGFloat,
        y: CGFloat,
        width: CGFloat = 80,
        height: CGFloat = 20,
        date: Date = Date()
    ) -> PKStroke {
        let pts = [
            PKStrokePoint(location: CGPoint(x: x, y: y), timeOffset: 0,
                          size: CGSize(width: 3, height: 3), opacity: 1, force: 1,
                          azimuth: 0, altitude: .pi / 2),
            PKStrokePoint(location: CGPoint(x: x + width, y: y + height), timeOffset: 0.05,
                          size: CGSize(width: 3, height: 3), opacity: 1, force: 1,
                          azimuth: 0, altitude: .pi / 2),
        ]
        return PKStroke(
            ink: PKInk(.pen, color: .black),
            path: PKStrokePath(controlPoints: pts, creationDate: date)
        )
    }

    // MARK: - Capability metadata

    func testCapabilityActionTitlesAndAutoFlowSupport() {
        XCTAssertEqual(PenpalInteractionPolicy.actionTitle(for: "companion"), "Ask")
        XCTAssertEqual(PenpalInteractionPolicy.actionTitle(for: "mathematician"), "Solve")
        XCTAssertEqual(PenpalInteractionPolicy.actionTitle(for: "illustrator"), "Sketch")
        XCTAssertEqual(PenpalInteractionPolicy.actionTitle(for: "interactive"), "Build")
        XCTAssertEqual(PenpalInteractionPolicy.actionTitle(for: "language"), "Reply")
        XCTAssertEqual(PenpalInteractionPolicy.actionTitle(for: "debate"), "Counter")
        XCTAssertEqual(PenpalInteractionPolicy.actionTitle(for: "arranger"), "Compose")

        XCTAssertTrue(PenpalInteractionPolicy.supportsAutoFlow(capability: "companion"))
        XCTAssertTrue(PenpalInteractionPolicy.supportsAutoFlow(capability: "language"))
        XCTAssertTrue(PenpalInteractionPolicy.supportsAutoFlow(capability: "debate"))

        XCTAssertFalse(PenpalInteractionPolicy.supportsAutoFlow(capability: "mathematician"))
        XCTAssertFalse(PenpalInteractionPolicy.supportsAutoFlow(capability: "illustrator"))
        XCTAssertFalse(PenpalInteractionPolicy.supportsAutoFlow(capability: "interactive"))
        XCTAssertFalse(PenpalInteractionPolicy.supportsAutoFlow(capability: "arranger"))
    }

    // MARK: - Companion passive notes stay quiet

    func testPassiveNotesStaySilentInCompanionMode() {
        let passiveNotes = [
            "Chapter 4: Thermodynamics",
            "Force F = ma",
            "Mitochondria generate ATP",
            "r = 5",
            "Notes: exam on Friday",
        ]
        for note in passiveNotes {
            let decision = PenpalInteractionPolicy.evaluatePause(
                text: note,
                capability: "companion",
                penpalEnabled: true,
                inlineCueEnabled: true,
                autoFlowEnabled: false,
                hasTrailingEquals: false,
                plottableExpression: GraphPlotter.plottableExpression(from: note),
                looksLikeMath: note.contains("="),
                isTheoryOrProse: MathEvaluator.isTheoryOrProseContext(note),
                isMultiLineMathWorking: false
            )
            XCTAssertNil(decision, "Passive note '\(note)' should not trigger an in-place prompt chip")
        }
    }

    func testQuestionsAndRequestsFloatInPlaceAskPillInCompanion() {
        for prompt in ["Why does ice float?", "Explain quantum tunneling", "Entropy →"] {
            let decision = PenpalInteractionPolicy.evaluatePause(
                text: prompt,
                capability: "companion",
                penpalEnabled: true,
                inlineCueEnabled: true,
                autoFlowEnabled: false,
                hasTrailingEquals: false,
                plottableExpression: nil,
                looksLikeMath: false,
                isTheoryOrProse: false,
                isMultiLineMathWorking: false
            )
            XCTAssertEqual(decision?.primary, .ask(capability: "companion"), "Expected Ask for '\(prompt)'")
            XCTAssertNil(decision?.autoSendDelay, "Auto-send must stay nil when Auto flow is off")
        }
    }

    func testCompanionAutoFlowEnablesCalmCountdownForConversationalTurns() {
        let question = PenpalInteractionPolicy.evaluatePause(
            text: "Why does the sky turn orange at sunset?",
            capability: "companion",
            penpalEnabled: true,
            inlineCueEnabled: true,
            autoFlowEnabled: true,
            hasTrailingEquals: false,
            plottableExpression: nil,
            looksLikeMath: false,
            isTheoryOrProse: false,
            isMultiLineMathWorking: false
        )
        XCTAssertEqual(question?.primary, .ask(capability: "companion"))
        XCTAssertEqual(question?.autoSendDelay, PenpalInteractionPolicy.conversationAutoSendDelay)

        let journalTurn = PenpalInteractionPolicy.evaluatePause(
            text: "I had a surprisingly productive morning today",
            capability: "companion",
            penpalEnabled: true,
            inlineCueEnabled: true,
            autoFlowEnabled: true,
            hasTrailingEquals: false,
            plottableExpression: nil,
            looksLikeMath: false,
            isTheoryOrProse: false,
            isMultiLineMathWorking: false
        )
        XCTAssertEqual(journalTurn?.primary, .ask(capability: "companion"))
        XCTAssertEqual(journalTurn?.autoSendDelay, PenpalInteractionPolicy.conversationAutoSendDelay)

        // Headings stay silent even when Auto flow is enabled.
        let heading = PenpalInteractionPolicy.evaluatePause(
            text: "Chapter 5: Electromagnetism",
            capability: "companion",
            penpalEnabled: true,
            inlineCueEnabled: true,
            autoFlowEnabled: true,
            hasTrailingEquals: false,
            plottableExpression: nil,
            looksLikeMath: false,
            isTheoryOrProse: false,
            isMultiLineMathWorking: false
        )
        XCTAssertNil(heading)
    }

    // MARK: - Smart math & graph escalation

    func testCompanionEscalatesSymbolicMathToSolveRightAtPen() {
        let eq = "3x + 5 = 17"
        let decision = PenpalInteractionPolicy.evaluatePause(
            text: eq,
            capability: "companion",
            penpalEnabled: true,
            inlineCueEnabled: true,
            autoFlowEnabled: true,
            hasTrailingEquals: false,
            plottableExpression: nil,
            looksLikeMath: true,
            isTheoryOrProse: false,
            isMultiLineMathWorking: false
        )
        XCTAssertEqual(decision?.primary, .ask(capability: "mathematician"))
        XCTAssertEqual(decision?.secondary, .ask(capability: "companion"))
        XCTAssertNil(decision?.autoSendDelay, "Math escalation must never auto-fire")
    }

    func testMathematicianOffersSolveAndCheckForMultiLineWorking() {
        let working = "2x + 4 = 10\n2x = 6\nx = 3"
        let decision = PenpalInteractionPolicy.evaluatePause(
            text: working,
            capability: "mathematician",
            penpalEnabled: true,
            inlineCueEnabled: true,
            autoFlowEnabled: true,
            hasTrailingEquals: false,
            plottableExpression: nil,
            looksLikeMath: true,
            isTheoryOrProse: false,
            isMultiLineMathWorking: true
        )
        XCTAssertEqual(decision?.primary, .ask(capability: "mathematician"))
        XCTAssertEqual(decision?.secondary, .checkWork)
        XCTAssertNil(decision?.autoSendDelay)
    }

    func testPlottableFunctionOffersGraphAction() {
        let fn = "y = x^2 - 4"
        let decision = PenpalInteractionPolicy.evaluatePause(
            text: fn,
            capability: "mathematician",
            penpalEnabled: true,
            inlineCueEnabled: true,
            autoFlowEnabled: false,
            hasTrailingEquals: false,
            plottableExpression: GraphPlotter.plottableExpression(from: fn),
            looksLikeMath: true,
            isTheoryOrProse: false,
            isMultiLineMathWorking: false
        )
        XCTAssertEqual(decision?.primary, .graph(expression: "x^2 - 4"))
        XCTAssertEqual(decision?.secondary, .ask(capability: "mathematician"))
    }

    // MARK: - Language, Debate, and Heavy Generators

    func testLanguageAndDebateRespectAutoFlowToggle() {
        let langOff = PenpalInteractionPolicy.evaluatePause(
            text: "Hola, cómo estás",
            capability: "language",
            penpalEnabled: true,
            inlineCueEnabled: true,
            autoFlowEnabled: false,
            hasTrailingEquals: false,
            plottableExpression: nil,
            looksLikeMath: false,
            isTheoryOrProse: false,
            isMultiLineMathWorking: false
        )
        XCTAssertEqual(langOff?.primary, .ask(capability: "language"))
        XCTAssertNil(langOff?.autoSendDelay)

        let langOn = PenpalInteractionPolicy.evaluatePause(
            text: "Hola, cómo estás",
            capability: "language",
            penpalEnabled: true,
            inlineCueEnabled: true,
            autoFlowEnabled: true,
            hasTrailingEquals: false,
            plottableExpression: nil,
            looksLikeMath: false,
            isTheoryOrProse: false,
            isMultiLineMathWorking: false
        )
        XCTAssertEqual(langOn?.primary, .ask(capability: "language"))
        XCTAssertEqual(langOn?.autoSendDelay, PenpalInteractionPolicy.conversationAutoSendDelay)

        let debateOn = PenpalInteractionPolicy.evaluatePause(
            text: "Cities should ban private cars downtown",
            capability: "debate",
            penpalEnabled: true,
            inlineCueEnabled: true,
            autoFlowEnabled: true,
            hasTrailingEquals: false,
            plottableExpression: nil,
            looksLikeMath: false,
            isTheoryOrProse: false,
            isMultiLineMathWorking: false
        )
        XCTAssertEqual(debateOn?.primary, .ask(capability: "debate"))
        XCTAssertEqual(debateOn?.autoSendDelay, PenpalInteractionPolicy.conversationAutoSendDelay)
    }

    func testHeavyGeneratorsStayExplicitAndIgnoreDrawingNoise() {
        for (capability, prompt) in [
            ("illustrator", "a vintage red bicycle"),
            ("interactive", "bouncing ball physics sim"),
            ("arranger", "how a DC generator works"),
        ] {
            let decision = PenpalInteractionPolicy.evaluatePause(
                text: prompt,
                capability: capability,
                penpalEnabled: true,
                inlineCueEnabled: true,
                autoFlowEnabled: true, // Even if Auto is ON globally, heavy modes never auto-send!
                hasTrailingEquals: false,
                plottableExpression: nil,
                looksLikeMath: false,
                isTheoryOrProse: false,
                isMultiLineMathWorking: false
            )
            XCTAssertEqual(decision?.primary, .ask(capability: capability))
            XCTAssertNil(decision?.autoSendDelay, "\(capability) must never auto-send")
        }

        // Drawing/doodle OCR noise in Illustrator stays silent.
        let noise = PenpalInteractionPolicy.evaluatePause(
            text: "| / _ . ~",
            capability: "illustrator",
            penpalEnabled: true,
            inlineCueEnabled: true,
            autoFlowEnabled: false,
            hasTrailingEquals: false,
            plottableExpression: nil,
            looksLikeMath: false,
            isTheoryOrProse: false,
            isMultiLineMathWorking: false
        )
        XCTAssertNil(noise)
    }

    func testDisabledCueAndPenpalOffStaySilent() {
        XCTAssertNil(PenpalInteractionPolicy.evaluatePause(
            text: "Why is the sky blue?",
            capability: "companion",
            penpalEnabled: false,
            inlineCueEnabled: true,
            autoFlowEnabled: true,
            hasTrailingEquals: false,
            plottableExpression: nil,
            looksLikeMath: false,
            isTheoryOrProse: false,
            isMultiLineMathWorking: false
        ))

        XCTAssertNil(PenpalInteractionPolicy.evaluatePause(
            text: "Why is the sky blue?",
            capability: "companion",
            penpalEnabled: true,
            inlineCueEnabled: false,
            autoFlowEnabled: false,
            hasTrailingEquals: false,
            plottableExpression: nil,
            looksLikeMath: false,
            isTheoryOrProse: false,
            isMultiLineMathWorking: false
        ))
    }

    func testStandaloneQuestionMarkDetection() {
        XCTAssertTrue(PenpalInteractionPolicy.isStandaloneQuestionMark("?"))
        XCTAssertTrue(PenpalInteractionPolicy.isStandaloneQuestionMark("  ??  "))
        XCTAssertFalse(PenpalInteractionPolicy.isStandaloneQuestionMark("Why?"))
    }

    // MARK: - Spatial & Temporal Thought Clustering

    func testLatestThoughtClusterIsolatesNewestSpatialBlock() {
        let now = Date()
        let topNote1 = stroke(x: 40, y: 60, date: now.addingTimeInterval(-10))
        let topNote2 = stroke(x: 40, y: 104, date: now.addingTimeInterval(-8))
        // User jumps 220pt down to ask a question
        let question1 = stroke(x: 40, y: 340, date: now.addingTimeInterval(-2))
        let question2 = stroke(x: 130, y: 340, date: now.addingTimeInterval(-1))
        let questionLine2 = stroke(x: 40, y: 384, date: now)

        let all = [topNote1, topNote2, question1, question2, questionLine2]
        let cluster = InkAnalyzer.latestThoughtCluster(in: all, from: 0, lineGap: 44)
        XCTAssertEqual(cluster.count, 3)
        XCTAssertGreaterThanOrEqual(cluster.map(\.renderBounds.minY).min() ?? 0, 330)
    }

    func testHorizontalLineMatesGathersEarlierNoteNextToQuestionMark() {
        let now = Date()
        let oldNote = stroke(x: 40, y: 120, width: 140, height: 22, date: now.addingTimeInterval(-300))
        let unrelatedAbove = stroke(x: 40, y: 40, width: 120, height: 22, date: now.addingTimeInterval(-305))
        let questionMark = stroke(x: 200, y: 120, width: 14, height: 22, date: now)

        let mates = InkAnalyzer.horizontalLineMates(
            for: [questionMark],
            in: [unrelatedAbove, oldNote, questionMark]
        )
        XCTAssertEqual(mates.count, 2)
    }
}
