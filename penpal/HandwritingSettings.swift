import Foundation
import Combine
import UIKit

enum HandwritingSizeMode: String, CaseIterable, Codable, Identifiable {
    case adaptive
    case automatic
    case manual
    var id: String { rawValue }
}

enum PenpalWritingPace: String, CaseIterable, Codable, Identifiable {
    case natural
    case timed
    case instant

    var id: String { rawValue }

    var title: String {
        switch self {
        case .natural: "Natural"
        case .timed: "Timed"
        case .instant: "Instant"
        }
    }
}

enum PenpalWritingIndicator: String, CaseIterable, Identifiable {
    case penpal, dot, none
    var id: String { rawValue }
    var title: String {
        switch self {
        case .penpal: "Penpal"
        case .dot: "Dot"
        case .none: "None"
        }
    }
}

/// One persisted source of truth for layout, rendering and Pencil capture.
@MainActor
final class HandwritingSettings: ObservableObject {
    static let shared = HandwritingSettings()

    @Published var sizeMode: HandwritingSizeMode { didSet { save() } }
    @Published var manualSize: Double { didSet { save() } }
    @Published var penWidthScale: Double { didSet { save() } }
    /// 0 = raw ink (straight segments between captured points), 1 = fully curved.
    @Published var smoothness: Double { didSet { save() } }
    @Published var letterSpacingScale: Double { didSet { save() } }
    @Published var wordSpacingScale: Double { didSet { save() } }
    @Published var lineSpacingScale: Double { didSet { save() } }
    @Published var speedLevel: Double { didSet { save() } }
    @Published var variation: Double { didSet { save() } }
    @Published var pencilOnly: Bool { didSet { save() } }
    /// Draw & Hold: pause the pen at the end of a stroke (~0.45s) to snap rough
    /// ink into a crisp geometric shape without switching modes.
    @Published var drawAndHoldShapes: Bool { didSet { save() } }
    /// "indigo" | "blue" | "black" | "green" | "purple" | "custom" | "active".
    @Published var inkColorName: String { didSet { save() } }
    /// The color picked via the full color picker ("custom" swatch), stored as hex.
    @Published var customColorHex: String { didSet { save() } }
    /// Live-tracked color of the user's currently selected pen tool (the system
    /// PKToolPicker tray) — kept in sync by MagicPaperView, never persisted.
    /// Selecting "active" makes replies always match whatever color the user
    /// is writing with right now, instead of a fixed reply color.
    @Published var activeToolColor: UIColor?
    /// Whether reply ink writes naturally, targets a duration, or appears now.
    @Published var writingIndicator: PenpalWritingIndicator { didSet { save() } }
    @Published var writingPace: PenpalWritingPace { didSet { save() } }
    @Published var timedWritingSeconds: Double { didSet { save() } }
    @Published var diagnostics: Bool { didSet { save() } }
    /// Paper background: "ruled" | "grid" | "dots" | "blank".
    @Published var paperStyle: String { didSet { save() } }
    /// How replies are written: "hand" (your trained handwriting, pen-drawn)
    /// or "font" (typeset in a chosen font).
    @Published var replyStyle: String { didSet { save() } }
    @Published var replyFontName: String { didSet { save() } }
    /// Django brain base URL, e.g. http://127.0.0.1:8000
    @Published var apiBaseURL: String { didSet { save() } }
    /// When on, prompts go to Penpal Cloud Brain (Google Gemini) once consented.
    @Published var useBrain: Bool { didSet { save() } }
    /// Explicit user consent to share submitted prompts/images with Penpal's
    /// server and Google Gemini (App Store Guidelines 5.1.1(i) & 5.1.2(i)).
    @Published var aiCloudConsentGranted: Bool { didSet { save() } }

    /// True only when Cloud AI is both turned on AND explicitly consented to.
    var isCloudAIAuthorized: Bool {
        useBrain && aiCloudConsentGranted
    }

    func grantCloudAIConsent() {
        aiCloudConsentGranted = true
        useBrain = true
    }

    func revokeCloudAIConsent() {
        aiCloudConsentGranted = false
        useBrain = false
    }
    /// What Penpal IS right now: companion, mathematician, interactive,
    /// illustrator, language partner, or debate partner.
    @Published var capability: String { didSet { save() } }
    /// BCP-47 locale practised by Language Partner.
    @Published var targetLanguage: String { didSet { save() } }
    /// Companion mood: "warm" | "playful" | "thoughtful" | "coach" | "custom".
    @Published var companionMood: String { didSet { save() } }
    /// Free-text persona used when companionMood == "custom".
    @Published var customMoodText: String { didSet { save() } }
    /// Mathematician default detail: "answer" | "compact" | "full".
    @Published var mathDetail: String { didSet { save() } }
    /// Illustrator quality: "quick" | "balanced" | "detailed".
    @Published var illustratorQuality: String { didSet { save() } }
    /// Show the "5 × 5 — Solve" confirmation chip before computing, so a
    /// misread never becomes a wrong answer. Off = solve immediately.
    @Published var confirmBeforeSolving: Bool { didSet { save() } }
    /// Float a quiet in-place action pill right beside questions, equations,
    /// and prompts so users can trigger Penpal at the pen tip without reaching
    /// for the bottom dock.
    @Published var showInlinePromptChip: Bool { didSet { save() } }
    /// In conversational modes (Companion, Language Partner, Debate Partner),
    /// automatically reply after a calm, abortable countdown right beside ink.
    @Published var autoReplyInConversation: Bool { didSet { save() } }
    /// R3: Learn words/letters passively on-device from the user's own canvas notes.
    @Published var passiveHandwritingLearning: Bool { didSet { save() } }
    /// R2: Render prose replies using natural style-transferred flow, fragments, and joins.
    @Published var naturalHandwritingFlow: Bool { didSet { save() } }

    private init(defaults: UserDefaults = .standard) {
        let savedMode = defaults.string(forKey: "penpal.settings.sizeMode")
        func matchesOldDefault(_ key: String, _ value: Double) -> Bool {
            guard let saved = defaults.object(forKey: key) as? Double else { return true }
            return abs(saved - value) < 0.001
        }
        // Move prior baseline values to the new defaults while keeping any
        // values that the user had already changed.
        let sizeWasDefault = matchesOldDefault("penpal.settings.size", 18)
        let oldSizingMode = (savedMode == nil || savedMode == "automatic") && sizeWasDefault
        let weightWasDefault = matchesOldDefault("penpal.settings.penScale", 1)
        let lettersWereDefault = matchesOldDefault("penpal.settings.letterSpacing", 1)
        let wordsWereDefault = matchesOldDefault("penpal.settings.wordSpacing", 1)
        let needsDefaultMigration = oldSizingMode || sizeWasDefault || weightWasDefault
            || lettersWereDefault || wordsWereDefault
        sizeMode = oldSizingMode ? .adaptive
            : (HandwritingSizeMode(rawValue: savedMode ?? "") ?? .adaptive)
        manualSize = sizeWasDefault ? 10
            : (defaults.object(forKey: "penpal.settings.size") as? Double ?? 10)
        penWidthScale = weightWasDefault ? 0.55
            : (defaults.object(forKey: "penpal.settings.penScale") as? Double ?? 0.55)
        smoothness = defaults.object(forKey: "penpal.settings.smoothness") as? Double ?? 0.5
        letterSpacingScale = lettersWereDefault ? 1.2
            : (defaults.object(forKey: "penpal.settings.letterSpacing") as? Double ?? 1.2)
        wordSpacingScale = wordsWereDefault ? 1.2
            : (defaults.object(forKey: "penpal.settings.wordSpacing") as? Double ?? 1.2)
        lineSpacingScale = defaults.object(forKey: "penpal.settings.lineSpacing") as? Double ?? 1
        speedLevel = defaults.object(forKey: "penpal.settings.speed") as? Double ?? 5
        variation = defaults.object(forKey: "penpal.settings.variation") as? Double ?? 4
        // PEN-INTERACT — the Pencil draws, the hand operates. The finger is
        // now the way to USE the page (scrolling, and pressing the controls
        // inside a code block), so it can no longer also mean "draw": one
        // input cannot carry both meanings without guessing. V3 key so the
        // old stored preference doesn't reinstate finger drawing.
        // On iPhone, Apple Pencil hardware is unavailable — always enable
        // finger drawing so the app works immediately out of the box.
        let isPhone = UIDevice.current.userInterfaceIdiom == .phone
        pencilOnly = isPhone
            ? false
            : (defaults.object(forKey: "penpal.settings.pencilOnlyV3") as? Bool ?? true)
        drawAndHoldShapes = defaults.object(forKey: "penpal.settings.drawAndHoldShapes") as? Bool ?? true
        inkColorName = defaults.string(forKey: "penpal.settings.inkColor") ?? "indigo"
        customColorHex = defaults.string(forKey: "penpal.settings.customColorHex") ?? "#3B3B3B"
        writingIndicator = PenpalWritingIndicator(
            rawValue: defaults.string(forKey: "penpal.settings.writingIndicator") ?? ""
        ) ?? .penpal
        writingPace = PenpalWritingPace(
            rawValue: defaults.string(forKey: "penpal.settings.writingPace") ?? ""
        ) ?? .natural
        timedWritingSeconds = defaults.object(
            forKey: "penpal.settings.timedWritingSeconds"
        ) as? Double ?? 5
        diagnostics = defaults.object(forKey: "penpal.settings.detect") as? Bool ?? false
        paperStyle = defaults.string(forKey: "penpal.settings.paperStyle") ?? "blank"
        replyStyle = defaults.string(forKey: "penpal.settings.replyStyle") ?? "hand"
        replyFontName = defaults.string(forKey: "penpal.settings.replyFont") ?? "SnellRoundhand"
        let bundledURL = Self.bundledAPIBaseURL
        let savedBaseURL = defaults.string(forKey: "penpal.settings.apiBaseURL")
        let didMigrateCloudURL = defaults.bool(forKey: "penpal.settings.migratedBundledCloudURL.v1")
        let upgradedToBundledCloud: Bool
        if let bundledURL,
           (savedBaseURL == nil || (!didMigrateCloudURL && Self.isLocalDevURL(savedBaseURL ?? ""))) {
            apiBaseURL = bundledURL
            defaults.set(true, forKey: "penpal.settings.migratedBundledCloudURL.v1")
            upgradedToBundledCloud = (savedBaseURL != bundledURL)
        } else {
            if bundledURL != nil {
                defaults.set(true, forKey: "penpal.settings.migratedBundledCloudURL.v1")
            }
            apiBaseURL = savedBaseURL ?? bundledURL ?? "http://127.0.0.1:8000"
            upgradedToBundledCloud = false
        }
        useBrain = defaults.object(forKey: "penpal.settings.useBrain") as? Bool ?? true
        aiCloudConsentGranted = defaults.bool(forKey: "penpal.settings.aiCloudConsent.v1")
        capability = defaults.string(forKey: "penpal.settings.capability") ?? "companion"
        targetLanguage = defaults.string(forKey: "penpal.settings.targetLanguage") ?? "es-ES"
        companionMood = defaults.string(forKey: "penpal.settings.companionMood") ?? "warm"
        customMoodText = defaults.string(forKey: "penpal.settings.customMoodText") ?? ""
        mathDetail = defaults.string(forKey: "penpal.settings.mathDetail") ?? "compact"
        illustratorQuality = defaults.string(
            forKey: "penpal.settings.illustratorQuality"
        ) ?? "detailed"
        confirmBeforeSolving = defaults.object(forKey: "penpal.settings.confirmSolve") as? Bool ?? true
        showInlinePromptChip = defaults.object(forKey: "penpal.settings.showInlinePromptChip") as? Bool ?? true
        autoReplyInConversation = defaults.object(forKey: "penpal.settings.autoReplyInConversation") as? Bool ?? false
        passiveHandwritingLearning = defaults.object(forKey: "penpal.settings.passiveLearning") as? Bool ?? true
        naturalHandwritingFlow = defaults.object(forKey: "penpal.settings.naturalFlow") as? Bool ?? true
        if needsDefaultMigration || upgradedToBundledCloud { save() }
    }

    /// Explicit reply colors win in every capability. Matching source ink is

    var inkColor: UIColor {
        switch inkColorName {
        case "blue": return .systemBlue
        case "black": return .label
        case "green": return .systemGreen
        case "purple": return .systemPurple
        case "custom": return UIColor(hex: customColorHex) ?? .systemIndigo
        case "active": return activeToolColor ?? .systemIndigo
        default: return .systemIndigo
        }
    }

    static var bundledAPIBaseURL: String? {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "PENPAL_API_BASE_URL") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if raw.isEmpty || raw.hasPrefix("$(") { return nil }
        return raw
    }

    private static func isLocalDevURL(_ url: String) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty
            || trimmed.hasPrefix("http://127.0.0.1")
            || trimmed.hasPrefix("http://localhost")
    }

    func resetAPIBaseURLToDefault() {
        apiBaseURL = Self.bundledAPIBaseURL ?? "http://127.0.0.1:8000"
        UserDefaults.standard.removeObject(forKey: "penpal.accessToken")
    }
    /// only a fallback for “Match my pen” before the tool picker has a color.
    func replyInkColor(matching sourceColor: UIColor? = nil) -> UIColor {
        let color = inkColorName == "active" ? (activeToolColor ?? sourceColor ?? inkColor) : inkColor
        return color.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
    }

    func resolvedSize(detected: CGFloat, adaptive: CGFloat? = nil) -> CGFloat {
        switch sizeMode {
        case .adaptive:
            return adaptive.map { min(42, max(10, $0)) } ?? CGFloat(min(42, max(10, manualSize)))
        case .automatic:
            return detected
        case .manual:
            return CGFloat(min(42, max(10, manualSize)))
        }
    }

    /// Nil keeps the captured hand tempo; zero means no animation.
    var replyWritingDuration: TimeInterval? {
        switch writingPace {
        case .natural:
            nil
        case .timed:
            min(30, max(1, timedWritingSeconds))
        case .instant:
            0
        }
    }

    private func save() {
        let d = UserDefaults.standard
        d.set(sizeMode.rawValue, forKey: "penpal.settings.sizeMode")
        d.set(manualSize, forKey: "penpal.settings.size")
        d.set(penWidthScale, forKey: "penpal.settings.penScale")
        d.set(smoothness, forKey: "penpal.settings.smoothness")
        d.set(letterSpacingScale, forKey: "penpal.settings.letterSpacing")
        d.set(wordSpacingScale, forKey: "penpal.settings.wordSpacing")
        d.set(lineSpacingScale, forKey: "penpal.settings.lineSpacing")
        d.set(speedLevel, forKey: "penpal.settings.speed")
        d.set(variation, forKey: "penpal.settings.variation")
        d.set(pencilOnly, forKey: "penpal.settings.pencilOnlyV3")
        d.set(drawAndHoldShapes, forKey: "penpal.settings.drawAndHoldShapes")
        d.set(inkColorName, forKey: "penpal.settings.inkColor")
        d.set(customColorHex, forKey: "penpal.settings.customColorHex")
        // PEN-41 removed auto reply: every capability now waits for Ask or a
        // box. The old keys are deliberately left unwritten rather than
        // migrated — a stale value cannot reintroduce the behaviour because
        // nothing reads them any more.
        d.set(writingIndicator.rawValue, forKey: "penpal.settings.writingIndicator")
        d.set(writingPace.rawValue, forKey: "penpal.settings.writingPace")
        d.set(timedWritingSeconds, forKey: "penpal.settings.timedWritingSeconds")
        d.set(diagnostics, forKey: "penpal.settings.detect")
        d.set(paperStyle, forKey: "penpal.settings.paperStyle")
        d.set(replyStyle, forKey: "penpal.settings.replyStyle")
        d.set(replyFontName, forKey: "penpal.settings.replyFont")
        d.set(apiBaseURL, forKey: "penpal.settings.apiBaseURL")
        d.set(useBrain, forKey: "penpal.settings.useBrain")
        d.set(aiCloudConsentGranted, forKey: "penpal.settings.aiCloudConsent.v1")
        d.set(capability, forKey: "penpal.settings.capability")
        d.set(targetLanguage, forKey: "penpal.settings.targetLanguage")
        d.set(companionMood, forKey: "penpal.settings.companionMood")
        d.set(customMoodText, forKey: "penpal.settings.customMoodText")
        d.set(mathDetail, forKey: "penpal.settings.mathDetail")
        d.set(illustratorQuality, forKey: "penpal.settings.illustratorQuality")
        d.set(confirmBeforeSolving, forKey: "penpal.settings.confirmSolve")
        d.set(showInlinePromptChip, forKey: "penpal.settings.showInlinePromptChip")
        d.set(autoReplyInConversation, forKey: "penpal.settings.autoReplyInConversation")
        d.set(passiveHandwritingLearning, forKey: "penpal.settings.passiveLearning")
        d.set(naturalHandwritingFlow, forKey: "penpal.settings.naturalFlow")
    }
}

// MARK: - Hex color bridging (for the custom ink color picker)

nonisolated extension UIColor {
    convenience init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.hasPrefix("#") ? String(s.dropFirst()) : s
        guard s.count == 6 || s.count == 8, let value = UInt64(s, radix: 16) else { return nil }
        let hasAlpha = s.count == 8
        let r, g, b, a: UInt64
        if hasAlpha {
            r = (value >> 24) & 0xFF; g = (value >> 16) & 0xFF
            b = (value >> 8) & 0xFF;  a = value & 0xFF
        } else {
            r = (value >> 16) & 0xFF; g = (value >> 8) & 0xFF
            b = value & 0xFF;         a = 0xFF
        }
        self.init(red: CGFloat(r) / 255, green: CGFloat(g) / 255,
                  blue: CGFloat(b) / 255, alpha: CGFloat(a) / 255)
    }

    /// Persist translucent text ink as well as its RGB channels.
    var hexStringIncludingAlpha: String {
        let color = resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        let alpha = Int((color.cgColor.alpha * 255).rounded())
        return color.hexString + (alpha < 255 ? String(format: "%02X", alpha) : "")
    }

    /// Hex string in the current (resolved) appearance — used to persist a
    /// color picked from SwiftUI's ColorPicker regardless of dark/light mode.
    var hexString: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
            .getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "#%02X%02X%02X",
                      Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
    }
}

