//
//  VoiceInput.swift
//  penpal
//
//  PEN-23 — speak a problem, see it written in your own hand.
//

import AVFoundation
import Combine
import Foundation
import Speech

@MainActor
final class VoiceInput: NSObject, ObservableObject {

    static let shared = VoiceInput()

    @Published private(set) var isListening = false
    @Published private(set) var transcript = ""
    @Published private(set) var errorMessage: String?

    private var recognizer = SFSpeechRecognizer(locale: Locale.current)
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let engine = AVAudioEngine()
    private var tapInstalled = false
    private var isStarting = false
    private var sessionToken = UUID()
    private var finishHandler: ((String) -> Void)?
    private var delivered = false
    private var shouldConvertMath = true

    var isAvailable: Bool { recognizer?.isAvailable ?? false }

    /// Creates a `nonisolated` tap callback so CoreAudio's realtime I/O render
    /// thread never triggers a Swift 6 `@MainActor` runtime isolation trap.
    nonisolated private static func makeTapBlock(
        request: SFSpeechAudioBufferRecognitionRequest
    ) -> AVAudioNodeTapBlock {
        { buffer, _ in
            request.append(buffer)
        }
    }

    /// Asks for permission, then starts. `onFinish` receives the final text
    /// (converted to written maths when `convertMath` is true). Pass a BCP-47
    /// locale (e.g. in Language Partner mode) to recognise speech in that language.
    func start(locale localeIdentifier: String? = nil,
               convertMath: Bool = true,
               onFinish: @escaping (String) -> Void) {
        guard !isListening, !isStarting else { return }
        isStarting = true
        let token = UUID()
        sessionToken = token
        errorMessage = nil
        transcript = ""
        delivered = false
        shouldConvertMath = convertMath
        finishHandler = onFinish

        let targetLocale = localeIdentifier.flatMap { id -> Locale? in
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : Locale(identifier: trimmed)
        } ?? Locale.current
        recognizer = SFSpeechRecognizer(locale: targetLocale) ?? SFSpeechRecognizer(locale: Locale.current)

        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            Task { @MainActor in
                guard let self, self.sessionToken == token, self.isStarting else { return }
                guard status == .authorized else {
                    self.isStarting = false
                    self.errorMessage = "Penpal needs permission to use speech recognition — you can turn it on in Settings."
                    return
                }
                AVAudioApplication.requestRecordPermission { granted in
                    Task { @MainActor in
                        guard self.sessionToken == token, self.isStarting else { return }
                        guard granted else {
                            self.isStarting = false
                            self.errorMessage = "Penpal needs microphone access to hear you."
                            return
                        }
                        self.beginSession(token: token)
                    }
                }
            }
        }
    }

    private func beginSession(token: UUID) {
        defer { isStarting = false }
        guard sessionToken == token else { return }
        guard let recognizer, recognizer.isAvailable else {
            errorMessage = "Speech recognition isn't available right now."
            return
        }

        cleanUp()
        engine.reset()

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.defaultToSpeaker, .allowBluetoothHFP, .duckOthers]
            )
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            errorMessage = "I couldn't start listening just now."
            return
        }

        let input = engine.inputNode
        let hwFormat = input.inputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            errorMessage = "No active microphone was found."
            cleanUp()
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        self.request = request

        if tapInstalled {
            input.removeTap(onBus: 0)
            tapInstalled = false
        }
        input.installTap(
            onBus: 0,
            bufferSize: 1024,
            format: nil,
            block: Self.makeTapBlock(request: request)
        )
        tapInstalled = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            errorMessage = "I couldn't reach the microphone."
            cleanUp()
            return
        }

        isListening = true
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let hasError = error != nil
            Task { @MainActor in
                guard let self, self.sessionToken == token else { return }
                if let text {
                    self.transcript = text
                    if isFinal {
                        self.deliverAndStop()
                    }
                }
                if hasError, self.isListening {
                    self.deliverAndStop()
                }
            }
        }
    }

    func stop(commit: Bool = true) {
        sessionToken = UUID()
        isStarting = false
        guard isListening else {
            cleanUp()
            return
        }
        if commit {
            deliverTranscriptIfNeeded()
        }
        isListening = false
        engine.stop()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        request?.endAudio()
        finishHandler = nil
        cleanUp()
    }

    private func deliverAndStop() {
        deliverTranscriptIfNeeded()
        stop(commit: false)
    }

    private func deliverTranscriptIfNeeded() {
        guard !delivered else { return }
        delivered = true
        let raw = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, let handler = finishHandler else { return }
        let written = shouldConvertMath ? SpokenMath.toWrittenForm(raw) : raw
        if !written.isEmpty { handler(written) }
    }

    private func cleanUp() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        task?.cancel()
        task = nil
        request = nil
        try? AVAudioSession.sharedInstance().setActive(false,
                                                       options: .notifyOthersOnDeactivation)
    }
}

/// Turns spoken maths into written maths.
enum SpokenMath {

    private static let numbers: [(String, String)] = [
        ("zero", "0"), ("one", "1"), ("two", "2"), ("three", "3"),
        ("four", "4"), ("five", "5"), ("six", "6"), ("seven", "7"),
        ("eight", "8"), ("nine", "9"), ("ten", "10"), ("eleven", "11"),
        ("twelve", "12"), ("thirteen", "13"), ("fourteen", "14"),
        ("fifteen", "15"), ("sixteen", "16"), ("seventeen", "17"),
        ("eighteen", "18"), ("nineteen", "19"), ("twenty", "20"),
        ("thirty", "30"), ("forty", "40"), ("fifty", "50"),
        ("sixty", "60"), ("seventy", "70"), ("eighty", "80"),
        ("ninety", "90"), ("hundred", "100"),
    ]

    private static let suffixOperators: [(String, String)] = [
        ("squared", "^2"), ("cubed", "^3"),
    ]

    private static let operators: [(String, String)] = [
        ("square root of", "√"), ("square root", "√"), ("cube root of", "∛"),
        ("to the power of", "^"), ("raised to the power", "^"),
        ("plus or minus", "±"),
        ("multiplied by", "*"), ("times", "*"),
        ("divided by", "/"), ("over", "/"),
        ("greater than or equal to", "≥"), ("less than or equal to", "≤"),
        ("greater than", ">"), ("less than", "<"),
        ("not equal to", "≠"), ("equals", "="), ("equal to", "="),
        ("plus", "+"), ("minus", "-"),
        ("open bracket", "("), ("close bracket", ")"),
        ("open parenthesis", "("), ("close parenthesis", ")"),
        ("pi", "π"), ("theta", "θ"), ("infinity", "∞"),
        ("integral of", "∫"), ("point", "."),
    ]

    static func toWrittenForm(_ spoken: String) -> String {
        var text = " " + spoken.lowercased() + " "

        for (word, symbol) in operators {
            text = text.replacingOccurrences(of: " \(word) ", with: " \(symbol) ")
        }
        for (word, symbol) in suffixOperators {
            text = text.replacingOccurrences(of: " \(word) ", with: "\(symbol) ")
        }
        text = collapseCompoundNumbers(text)
        for (word, digit) in numbers {
            text = text.replacingOccurrences(of: " \(word) ", with: " \(digit) ")
        }

        text = text.replacingOccurrences(
            of: #"(\d)\s+([a-z])(?![a-z])"#, with: "$1$2",
            options: .regularExpression)
        for symbol in ["^", "√", "∛", "(", ")"] {
            text = text.replacingOccurrences(of: " \(symbol) ", with: symbol)
        }
        return text.split(separator: " ").joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    private static let units: [String: Int] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6,
        "seven": 7, "eight": 8, "nine": 9,
    ]
    private static let tens: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
        "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]

    private static func collapseCompoundNumbers(_ input: String) -> String {
        var words = input.split(separator: " ").map(String.init)
        var result: [String] = []
        var index = 0
        while index < words.count {
            let word = words[index]
            if let unit = units[word], index + 1 < words.count,
               words[index + 1] == "hundred" {
                var total = unit * 100
                var consumed = 2
                var next = index + 2
                if next < words.count, words[next] == "and" { next += 1; consumed += 1 }
                if next < words.count, let ten = tens[words[next]] {
                    total += ten; consumed += 1; next += 1
                    if next < words.count, let u = units[words[next]] {
                        total += u; consumed += 1
                    }
                } else if next < words.count, let u = units[words[next]] {
                    total += u; consumed += 1
                }
                result.append(String(total))
                index += consumed
                continue
            }
            if let ten = tens[word], index + 1 < words.count,
               let unit = units[words[index + 1]] {
                result.append(String(ten + unit))
                index += 2
                continue
            }
            result.append(word)
            index += 1
        }
        words = result
        return " " + words.joined(separator: " ") + " "
    }
}
