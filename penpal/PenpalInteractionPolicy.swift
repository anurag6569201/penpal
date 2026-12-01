//
//  PenpalInteractionPolicy.swift
//  penpal
//
//  Single source of truth for HOW Penpal meets the user on the page.
//
//  One bottom-dock "Ask Penpal" button cannot serve every mode equally well:
//  - Passive notes in Companion should stay completely quiet.
//  - Questions ("?"), algebraic equations, and mode prompts should float a
//    whisper-quiet action pill right beside the user's pen tip (zero reach to
//    the dock, zero accidental API calls — touching pen to paper dismisses it).
//  - Back-and-forth modes (Companion, Language Partner, Debate Partner) support
//    an optional "Auto" conversation flow with a calm, abortable countdown.
//  - Heavy / whole-page modes (Illustrator, Interactive, Arranger) and symbolic
//    Mathematician problems stay explicit (1 tap at the pen tip, box, or dock).
//

import Foundation

enum InkPromptAction: Equatable {
    case ask(capability: String)
    case graph(expression: String)
    case checkWork

    var title: String {
        switch self {
        case .ask(let capability):
            return PenpalInteractionPolicy.actionTitle(for: capability)
        case .graph:
            return "Graph"
        case .checkWork:
            return "Check"
        }
    }

    var icon: String {
        switch self {
        case .ask(let capability):
            return PenpalInteractionPolicy.actionIcon(for: capability)
        case .graph:
            return "chart.xyaxis.line"
        case .checkWork:
            return "checkmark.circle"
        }
    }
}

struct InkPromptDecision: Equatable {
    let primary: InkPromptAction
    let secondary: InkPromptAction?
    let recognizedPreview: String
    /// Non-nil only in conversational modes when the user opted into Auto flow.
    /// Gives a calm countdown right beside the ink that cancels immediately on
    /// new strokes or tap-to-dismiss.
    let autoSendDelay: TimeInterval?
}

enum PenpalInteractionPolicy {

    /// Calm countdown duration when conversational Auto flow is enabled.
    /// Added on top of `MagicPaperView.gestureScanDelay` (1.1s) → ~2.5s total
    /// pause before sending, with continuous visual feedback right beside ink.
    static let conversationAutoSendDelay: TimeInterval = 1.4

    // MARK: - Capability metadata

    static func actionTitle(for capability: String) -> String {
        switch capability {
        case "mathematician": return "Solve"
        case "illustrator":   return "Sketch"
        case "interactive":   return "Build"
        case "language":      return "Reply"
        case "debate":        return "Counter"
        case "arranger":      return "Compose"
        default:              return "Ask"
        }
    }

    static func actionIcon(for capability: String) -> String {
        switch capability {
        case "mathematician": return "equal.circle"
        case "illustrator":   return "pencil.and.outline"
        case "interactive":   return "play.rectangle"
        case "language":      return "character.bubble"
        case "debate":        return "arrow.left.arrow.right"
        case "arranger":      return "square.grid.2x2"
        default:              return "sparkle"
        }
    }

    static func capabilityDisplayName(for capability: String) -> String {
        switch capability {
        case "mathematician": return "Solve (Math)"
        case "illustrator":   return "Sketch"
        case "interactive":   return "Make Interactive"
        case "language":      return "Language Reply"
        case "debate":        return "Debate Counter"
        case "arranger":      return "Compose Page"
        default:              return "Ask Penpal"
        }
    }

    /// Only true back-and-forth conversational modes support hands-free Auto
    /// flow. Heavy generators (Illustrator, Interactive, Arranger) and
    /// multi-step Mathematician stay strictly explicit.
    static func supportsAutoFlow(capability: String) -> Bool {
        switch capability {
        case "companion", "language", "debate":
            return true
        default:
            return false
        }
    }

    // MARK: - Text intent heuristics

    private static let directPromptPrefixes: [String] = [
        "what", "why", "how", "when", "where", "who", "which", "whose",
        "can ", "could ", "would ", "should ", "will ", "may ",
        "is ", "are ", "was ", "were ", "do ", "does ", "did ", "have ", "has ",
        "explain", "help", "tell ", "show ", "give ", "write ", "draft ",
        "summarize", "summarise", "compare", "contrast", "define", "list ",
        "translate", "check ", "verify ", "solve ", "simplify ", "factor ",
        "sketch ", "draw ", "illustrate ", "plot ", "graph ",
        "make ", "build ", "create ", "simulate ", "design ",
        "fix ", "rewrite", "proofread", "improve ", "quiz ", "test ",
        "suggest", "recommend", "brainstorm", "derive ", "prove ",
        "hey", "hi ", "hi,", "hello", "penpal"
    ]

    private static let passiveHeadingPrefixes: [String] = [
        "chapter ", "section ", "lecture ", "lesson ", "unit ", "part ",
        "week ", "day ", "module ", "notes", "summary:", "definition:",
        "theorem", "lemma", "corollary", "example ", "fig.", "figure "
    ]

    /// True when the recognized handwriting is clearly addressed as a question
    /// or instruction rather than passive note-taking.
    static func isDirectQuestionOrPrompt(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        if trimmed.hasSuffix("?") || trimmed.hasSuffix("？")
            || trimmed.hasSuffix("→") || trimmed.hasSuffix("->") {
            return true
        }

        let lower = trimmed.lowercased()
        // Direct address anywhere on the first line ("Penpal, ...").
        if lower.hasPrefix("penpal") { return true }

        // Check first and last non-empty lines so a short context line followed
        // by "explain this" still reads as a prompt.
        let lines = lower
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return false }

        for candidate in [lines.first!, lines.last!] {
            if candidate.hasSuffix("?") || candidate.hasSuffix("？")
                || candidate.hasSuffix("→") || candidate.hasSuffix("->") {
                return true
            }
            for prefix in directPromptPrefixes {
                if candidate.hasPrefix(prefix) {
                    // Guard single-word fragments like "what" vs "what is..." or "help".
                    if prefix.hasSuffix(" ") || candidate.count >= prefix.count + 2 || prefix == "help" {
                        return true
                    }
                }
            }
        }
        return false
    }

    /// True when the text looks like an algebraic equation or symbolic math
    /// problem (beyond simple local arithmetic), e.g. `3x + 5 = 17` or `x^2 - 4 = 0`.
    static func isSymbolicMathEquation(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !MathEvaluator.isTheoryOrProseContext(trimmed) else {
            return false
        }
        // Calculus / symbolic operators immediately signal math.
        if trimmed.contains(where: { "∫∑∏∂√∛±≤≥≠≈".contains($0) }) {
            return true
        }
        if trimmed.lowercased().contains("d/dx") || trimmed.lowercased().contains("lim ") {
            return true
        }
        // An equation with "=" containing both a digit and a letter/operator
        // (and not a single simple variable definition like "r = 5" unless in math).
        guard trimmed.contains("=") else { return false }
        let parts = trimmed.split(separator: "=", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { return false }
        let lhs = parts[0], rhs = parts[1]
        if rhs.isEmpty {
            // Trailing "=" with any operator or math symbol.
            return lhs.contains(where: { "+-−×*/÷^√()".contains($0) })
                && lhs.contains(where: { $0.isNumber || $0.isLetter })
        }
        // Full equation like "3x + 5 = 17" or "x^2 = 9": LHS isn't just a lone variable.
        let lhsIsLoneVar = lhs.count == 1 && lhs.first?.isLetter == true
        if lhsIsLoneVar { return false }
        let hasDigit = trimmed.contains(where: \.isNumber)
        let hasOp = lhs.contains(where: { "+-−×*/÷^()".contains($0) })
            || rhs.contains(where: { "+-−×*/÷^()".contains($0) })
            || lhs.count >= 2
        return hasDigit && hasOp
    }

    /// True when recognized text looks like readable written words rather than
    /// accidental OCR noise from a freehand drawing/diagram.
    static func isReadablePromptText(_ raw: String, minLetters: Int = 3) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let letters = trimmed.filter(\.isLetter).count
        guard letters >= minLetters else { return false }
        let nonSpace = trimmed.filter { !$0.isWhitespace }.count
        guard nonSpace > 0 else { return false }
        let alnumRatio = Double(trimmed.filter { $0.isLetter || $0.isNumber }.count) / Double(nonSpace)
        return alnumRatio >= 0.55
    }

    /// True when the text looks like a natural conversational sentence in
    /// Companion Auto-flow mode (excludes headings, bullet titles, formulas).
    static func isConversationalTurn(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 6 else { return false }
        if isDirectQuestionOrPrompt(trimmed) { return true }
        let lower = trimmed.lowercased()
        if passiveHeadingPrefixes.contains(where: { lower.hasPrefix($0) }) {
            return false
        }
        let words = trimmed.split { $0.isWhitespace || $0.isNewline }
        guard words.count >= 2 else { return false }
        return isReadablePromptText(trimmed, minLetters: 5)
    }

    /// True when the latest strokes were simply a "?" (used to let users jot
    /// "?" next to any earlier note on the page to ask about that line).
    static func isStandaloneQuestionMark(_ raw: String) -> Bool {
        let compact = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return compact == "?" || compact == "??" || compact == "？"
    }

    /// Compact single-line preview for menu headers and VoiceOver.
    static func compactPreview(of raw: String, limit: Int = 44) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > limit else { return singleLine }
        return String(singleLine.prefix(limit - 1)) + "…"
    }

    // MARK: - Pause evaluation

    /// Evaluates newly written ink after a brief pause and returns the
    /// in-place prompt cue to float beside the ink, or `nil` to stay silent.
    ///
    /// Note: Local on-device "=" arithmetic, drawn gestures, and boxed
    /// selections are handled BEFORE this policy runs.
    static func evaluatePause(
        text: String,
        capability: String,
        penpalEnabled: Bool,
        inlineCueEnabled: Bool,
        autoFlowEnabled: Bool,
        hasTrailingEquals: Bool,
        plottableExpression: String?,
        looksLikeMath: Bool,
        isTheoryOrProse: Bool,
        isMultiLineMathWorking: Bool
    ) -> InkPromptDecision? {
        guard penpalEnabled else { return nil }
        let canAutoFlow = autoFlowEnabled && supportsAutoFlow(capability: capability)
        // If both the in-place chip and auto-flow are turned off, stay silent.
        guard inlineCueEnabled || canAutoFlow else { return nil }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let preview = compactPreview(of: trimmed)

        switch capability {
        case "mathematician":
            // Never interrupt passive prose titles in Mathematician mode.
            if isTheoryOrProse && !hasTrailingEquals && !isDirectQuestionOrPrompt(trimmed) {
                return nil
            }
            if let plot = plottableExpression,
               GraphPlotter.functionBody(in: trimmed) != nil,
               !hasTrailingEquals {
                return InkPromptDecision(
                    primary: .graph(expression: plot),
                    secondary: .ask(capability: "mathematician"),
                    recognizedPreview: preview,
                    autoSendDelay: nil
                )
            }
            let mathIntent = hasTrailingEquals
                || isSymbolicMathEquation(trimmed)
                || (looksLikeMath && trimmed.count >= 3)
                || isDirectQuestionOrPrompt(trimmed)
            guard mathIntent else { return nil }
            let secondary: InkPromptAction? = {
                if let plot = plottableExpression {
                    return .graph(expression: plot)
                }
                if isMultiLineMathWorking {
                    return .checkWork
                }
                return nil
            }()
            return InkPromptDecision(
                primary: .ask(capability: "mathematician"),
                secondary: secondary,
                recognizedPreview: preview,
                autoSendDelay: nil
            )

        case "language":
            guard isReadablePromptText(trimmed, minLetters: 2) else { return nil }
            return InkPromptDecision(
                primary: .ask(capability: "language"),
                secondary: nil,
                recognizedPreview: preview,
                autoSendDelay: canAutoFlow ? conversationAutoSendDelay : nil
            )

        case "debate":
            guard isReadablePromptText(trimmed, minLetters: 4) else { return nil }
            return InkPromptDecision(
                primary: .ask(capability: "debate"),
                secondary: nil,
                recognizedPreview: preview,
                autoSendDelay: canAutoFlow ? conversationAutoSendDelay : nil
            )

        case "illustrator":
            if let plot = plottableExpression,
               GraphPlotter.functionBody(in: trimmed) != nil {
                return InkPromptDecision(
                    primary: .graph(expression: plot),
                    secondary: .ask(capability: "illustrator"),
                    recognizedPreview: preview,
                    autoSendDelay: nil
                )
            }
            // Conservative check so sketching pictures doesn't trigger OCR noise.
            guard isReadablePromptText(trimmed, minLetters: 3) else { return nil }
            return InkPromptDecision(
                primary: .ask(capability: "illustrator"),
                secondary: nil,
                recognizedPreview: preview,
                autoSendDelay: nil
            )

        case "interactive":
            guard isReadablePromptText(trimmed, minLetters: 3) else { return nil }
            return InkPromptDecision(
                primary: .ask(capability: "interactive"),
                secondary: nil,
                recognizedPreview: preview,
                autoSendDelay: nil
            )

        case "arranger":
            guard isReadablePromptText(trimmed, minLetters: 3) else { return nil }
            return InkPromptDecision(
                primary: .ask(capability: "arranger"),
                secondary: nil,
                recognizedPreview: preview,
                autoSendDelay: nil
            )

        default: // "companion"
            // 1. Explicit graph function ("y = x^2 - 4" or "plot sin(x)")
            if let plot = plottableExpression,
               !isTheoryOrProse,
               GraphPlotter.functionBody(in: trimmed) != nil {
                return InkPromptDecision(
                    primary: .graph(expression: plot),
                    secondary: .ask(capability: "companion"),
                    recognizedPreview: preview,
                    autoSendDelay: nil
                )
            }
            // 2. Symbolic algebra equation ("3x + 5 = 17") — offer Solve right
            //    at the pen without making the user switch to Mathematician!
            if !isTheoryOrProse,
               (isSymbolicMathEquation(trimmed) || (hasTrailingEquals && looksLikeMath)) {
                return InkPromptDecision(
                    primary: .ask(capability: "mathematician"),
                    secondary: .ask(capability: "companion"),
                    recognizedPreview: preview,
                    autoSendDelay: nil
                )
            }
            // 3. Explicit question or request ("Why does ice float?", "Explain entropy")
            if isDirectQuestionOrPrompt(trimmed) {
                return InkPromptDecision(
                    primary: .ask(capability: "companion"),
                    secondary: nil,
                    recognizedPreview: preview,
                    autoSendDelay: canAutoFlow ? conversationAutoSendDelay : nil
                )
            }
            // 4. Conversational Auto-flow: user explicitly enabled live reply
            //    for journaling/chatting in Companion.
            if canAutoFlow, !isTheoryOrProse, isConversationalTurn(trimmed) {
                return InkPromptDecision(
                    primary: .ask(capability: "companion"),
                    secondary: nil,
                    recognizedPreview: preview,
                    autoSendDelay: conversationAutoSendDelay
                )
            }
            // 5. Passive notes in Companion stay completely silent.
            return nil
        }
    }
}
