//
//  InkRecognizer.swift
//  penpal
//
//  Reads the user's handwriting. Renders the freshly written PencilKit strokes
//  to a high-contrast image and runs Apple's Vision text recognizer on-device,
//  turning the ink into a plain string we can hand to the Gemini brain.
//
//  This is the missing link that lets Penpal *understand* what you wrote with
//  the pen (instead of only reacting to typed text): write -> recognize ->
//  Gemini -> reply on the next line.
//

import UIKit
import PencilKit
@preconcurrency import Vision
import CoreImage

enum InkRecognizer {

    struct RecognizedWordBox: Equatable, Sendable {
        var text: String
        var confidence: Float
        var canvasRect: CGRect
        var lineIndex: Int
    }

    /// Best-effort transcription of the given strokes. Returns "" when the ink
    /// can't be read (too little ink, scribbles, or Vision found nothing).
    @MainActor
    static func recognize(strokes: [PKStroke],
                          traits: UITraitCollection? = nil,
                          recognitionLanguages: [String] = ["en-US"]) async -> String {
        guard !strokes.isEmpty else { return "" }
        guard let cgImage = await renderImage(strokes: strokes, traits: traits) else {
            return ""
        }
        return await transcribe(cgImage, languageCorrection: true,
                                recognitionLanguages: recognitionLanguages).first ?? ""
    }

    /// Multiple plausible transcriptions, best-for-conversation first.
    /// The calculator NEEDS the raw (no language correction) readings —
    /// language correction is exactly what turns "5+5" into "S+S" and
    /// swallows carets. Callers try each candidate until one parses.
    @MainActor
    static func recognizeCandidates(strokes: [PKStroke],
                                    traits: UITraitCollection? = nil,
                                    recognitionLanguages: [String] = ["en-US"]) async -> [String] {
        guard !strokes.isEmpty,
              let cgImage = await renderImage(strokes: strokes, traits: traits) else { return [] }
        let corrected = await transcribe(
            cgImage, languageCorrection: true,
            recognitionLanguages: recognitionLanguages)
        let raw = await transcribe(
            cgImage, languageCorrection: false,
            recognitionLanguages: recognitionLanguages)
        var seen = Set<String>()
        var out: [String] = []
        for candidate in corrected + raw
        where !candidate.isEmpty && seen.insert(candidate).inserted {
            out.append(candidate)
        }
        return out
    }

    /// PNG of the given strokes, dark ink on white — what gets sent to the
    /// vision model for handwritten-maths transcription.
    @MainActor
    static func pngData(strokes: [PKStroke], traits: UITraitCollection? = nil) async -> Data? {
        guard !strokes.isEmpty,
              let cg = await renderImage(strokes: strokes, traits: traits) else { return nil }
        return UIImage(cgImage: cg).pngData()
    }

    /// Word-level recognition with canvas-coordinate bounding boxes, sorted
    /// top-to-bottom by line and left-to-right within each line.
    @MainActor
    static func recognizeWords(
        strokes: [PKStroke],
        traits: UITraitCollection? = nil,
        recognitionLanguages: [String] = ["en-US"]
    ) async -> [RecognizedWordBox] {
        guard !strokes.isEmpty,
              let rendered = await renderImageWithTransform(strokes: strokes, traits: traits) else {
            return []
        }
        return await recognizeWordBoxes(
            rendered.image,
            rect: rendered.rect,
            recognitionLanguages: recognitionLanguages
        )
    }

    // MARK: - Rendering ink -> dark-on-light image

    /// Rasterizes the strokes as dark ink on a white background so Vision has the
    /// contrast it expects, regardless of the app's light/dark appearance.
    @MainActor
    private static func renderImage(strokes: [PKStroke],
                                    traits: UITraitCollection?) async -> CGImage? {
        await renderImageWithTransform(strokes: strokes, traits: traits)?.image
    }

    @MainActor
    private static func renderImageWithTransform(
        strokes: [PKStroke],
        traits: UITraitCollection?
    ) async -> (image: CGImage, rect: CGRect, scale: CGFloat)? {
        let resolved = UIColor.label.resolvedColor(with: traits ?? UITraitCollection.current)
        let inkIsLight = luminance(of: resolved) > 0.55
        return await Task.detached(priority: .utility) {
            rasterizeWithTransform(strokes: strokes, inkIsLight: inkIsLight)
        }.value
    }

    nonisolated private static func rasterize(strokes: [PKStroke],
                                              inkIsLight: Bool) -> CGImage? {
        rasterizeWithTransform(strokes: strokes, inkIsLight: inkIsLight)?.image
    }

    nonisolated private static func rasterizeWithTransform(
        strokes: [PKStroke],
        inkIsLight: Bool
    ) -> (image: CGImage, rect: CGRect, scale: CGFloat)? {
        let drawing = PKDrawing(strokes: strokes)
        let bounds = drawing.bounds
        guard bounds.width > 2, bounds.height > 2,
              bounds.width.isFinite, bounds.height.isFinite,
              bounds.minX.isFinite, bounds.minY.isFinite else { return nil }

        // Pad so ascenders/descenders aren't clipped and letters have breathing room.
        let pad = max(24, max(bounds.width, bounds.height) * 0.12)
        let rect = bounds.insetBy(dx: -pad, dy: -pad)

        // Scale up small handwriting so Vision sees crisp glyphs.
        let longest = max(rect.width, rect.height)
        let desiredScale = min(8, max(2, 2000 / max(longest, 1)))
        // Infinite-paper notes can have very tall bounds. Keep the OCR bitmap
        // bounded so a long page cannot allocate an enormous intermediate image.
        let scale = min(desiredScale, 3_072 / max(longest, 1))

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = scale
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: rect.size, format: format)

        let composed = renderer.image { ctx in
            (inkIsLight ? UIColor.black : UIColor.white).setFill()
            ctx.fill(CGRect(origin: .zero, size: rect.size))
            let ink = drawing.image(from: rect, scale: scale)
            ink.draw(in: CGRect(origin: .zero, size: rect.size))
        }

        guard var cg = composed.cgImage else { return nil }
        if inkIsLight, let inverted = invert(cg) {
            cg = inverted
        }
        return (cg, rect, scale)
    }

    private static func luminance(of color: UIColor) -> CGFloat {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return 0.299 * r + 0.587 * g + 0.114 * b
    }

    nonisolated private static func invert(_ image: CGImage) -> CGImage? {
        let ci = CIImage(cgImage: image)
        guard let filter = CIFilter(name: "CIColorInvert") else { return nil }
        filter.setValue(ci, forKey: kCIInputImageKey)
        guard let output = filter.outputImage else { return nil }
        let context = CIContext(options: nil)
        return context.createCGImage(output, from: output.extent)
    }

    // MARK: - Vision transcription

    nonisolated private static func groupIntoLines(
        _ observations: [VNRecognizedTextObservation]
    ) -> [[VNRecognizedTextObservation]] {
        // Group observations by visual line (Vision boundingBox uses
        // bottom-left normalized origin: larger midY is higher on page).
        struct LineBucket {
            var midY: CGFloat
            var height: CGFloat
            var items: [VNRecognizedTextObservation]
        }
        let sorted = observations.sorted {
            $0.boundingBox.midY > $1.boundingBox.midY
        }
        var buckets: [LineBucket] = []
        for obs in sorted {
            let box = obs.boundingBox
            if let idx = buckets.firstIndex(where: {
                abs(box.midY - $0.midY) < max(box.height, $0.height) * 0.55
            }) {
                var bucket = buckets[idx]
                let count = CGFloat(bucket.items.count)
                bucket.midY = (bucket.midY * count + box.midY) / (count + 1)
                bucket.height = max(bucket.height, box.height)
                bucket.items.append(obs)
                buckets[idx] = bucket
            } else {
                buckets.append(LineBucket(midY: box.midY, height: box.height, items: [obs]))
            }
        }
        return buckets.map { bucket in
            bucket.items.sorted { $0.boundingBox.minX < $1.boundingBox.minX }
        }
    }

    nonisolated private static func wordRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var wordStart: String.Index?
        var idx = text.startIndex
        while idx < text.endIndex {
            if text[idx].isWhitespace {
                if let start = wordStart {
                    ranges.append(start..<idx)
                    wordStart = nil
                }
            } else if wordStart == nil {
                wordStart = idx
            }
            idx = text.index(after: idx)
        }
        if let start = wordStart {
            ranges.append(start..<text.endIndex)
        }
        return ranges
    }

    private static func recognizeWordBoxes(
        _ cgImage: CGImage,
        rect: CGRect,
        recognitionLanguages: [String]
    ) async -> [RecognizedWordBox] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                request.recognitionLanguages = recognitionLanguages.isEmpty
                    ? ["en-US"] : recognitionLanguages
                if request.recognitionLanguages.contains("en-US") {
                    request.customWords = ["mod", "sin", "cos", "tan", "sqrt",
                                           "log", "ln", "pi", "abs", "exp"]
                }

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([request])
                } catch {
                    continuation.resume(returning: [])
                    return
                }

                let observations = request.results ?? []
                let lines = groupIntoLines(observations)
                var out: [RecognizedWordBox] = []

                for (lineIndex, items) in lines.enumerated() {
                    for obs in items {
                        guard let top = obs.topCandidates(1).first else { continue }
                        let text = top.string
                        let ranges = wordRanges(in: text)
                        for range in ranges {
                            let word = String(text[range])
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !word.isEmpty else { continue }

                            let normBox: CGRect
                            if let boxObs = try? top.boundingBox(for: range) {
                                normBox = boxObs.boundingBox
                            } else {
                                let totalChars = max(1, text.count)
                                let startOffset = text.distance(from: text.startIndex, to: range.lowerBound)
                                let charCount = text.distance(from: range.lowerBound, to: range.upperBound)
                                let obsBox = obs.boundingBox
                                let x0 = obsBox.minX + obsBox.width * CGFloat(startOffset) / CGFloat(totalChars)
                                let w = obsBox.width * CGFloat(charCount) / CGFloat(totalChars)
                                normBox = CGRect(x: x0, y: obsBox.minY, width: w, height: obsBox.height)
                            }

                            guard normBox.width > 0, normBox.height > 0,
                                  normBox.minX.isFinite, normBox.maxY.isFinite,
                                  normBox.width.isFinite, normBox.height.isFinite else {
                                continue
                            }

                            let canvasX = rect.minX + normBox.minX * rect.width
                            let canvasY = rect.minY + (1 - normBox.maxY) * rect.height
                            let canvasW = normBox.width * rect.width
                            let canvasH = normBox.height * rect.height
                            let canvasRect = CGRect(x: canvasX, y: canvasY, width: canvasW, height: canvasH)
                            guard canvasRect.width > 0.5, canvasRect.height > 0.5 else { continue }

                            out.append(RecognizedWordBox(
                                text: word,
                                confidence: top.confidence,
                                canvasRect: canvasRect,
                                lineIndex: lineIndex
                            ))
                        }
                    }
                }

                out.sort {
                    if $0.lineIndex != $1.lineIndex { return $0.lineIndex < $1.lineIndex }
                    return $0.canvasRect.minX < $1.canvasRect.minX
                }
                continuation.resume(returning: out)
            }
        }
    }

    /// Runs one Vision pass; returns up to 3 full-text readings (top candidate
    /// join first, then joins of the 2nd/3rd ranked per-line candidates).
    private static func transcribe(_ cgImage: CGImage,
                                   languageCorrection: Bool,
                                   recognitionLanguages: [String]) async -> [String] {
        await withCheckedContinuation { continuation in
            // Build the request AND the handler inside the background block:
            // neither type is Sendable, so nothing may cross the isolation
            // boundary — only the (Sendable) continuation and image do.
            // Use synchronous VNRecognizeTextRequest() + perform() so an error
            // inside Vision can never invoke BOTH a request completionHandler
            // and the catch block on the same CheckedContinuation.
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = languageCorrection
                request.recognitionLanguages = recognitionLanguages.isEmpty
                    ? ["en-US"] : recognitionLanguages
                // Nudge the recognizer toward math vocabulary it mangles.
                if request.recognitionLanguages.contains("en-US") {
                    request.customWords = ["mod", "sin", "cos", "tan", "sqrt",
                                           "log", "ln", "pi", "abs", "exp"]
                }

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([request])
                } catch {
                    continuation.resume(returning: [])
                    return
                }

                let observations = request.results ?? []
                let buckets = groupIntoLines(observations)

                var readings: [String] = []
                for rank in 0..<3 {
                    let lines = buckets.compactMap { items -> String? in
                        let words = items.compactMap { obs -> String? in
                            let candidates = obs.topCandidates(3)
                            guard !candidates.isEmpty else { return nil }
                            return candidates[min(rank, candidates.count - 1)].string
                        }
                        let joined = words.joined(separator: " ")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        return joined.isEmpty ? nil : joined
                    }
                    let text = lines.joined(separator: "\n")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty, !readings.contains(text) {
                        readings.append(text)
                    }
                }
                continuation.resume(returning: readings)
            }
        }
    }
}
