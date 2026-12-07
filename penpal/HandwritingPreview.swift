import SwiftUI
import PencilKit
import Combine

@MainActor
private final class FontRevisionObserver: ObservableObject {
    @Published var revision: Int = PersonalFontStore.shared.revision
    private var fontObserver: NSObjectProtocol?
    private var profileObserver: NSObjectProtocol?

    init() {
        fontObserver = NotificationCenter.default.addObserver(
            forName: .personalFontDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.revision = PersonalFontStore.shared.revision
            }
        }
        profileObserver = NotificationCenter.default.addObserver(
            forName: .handProfileDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.revision = PersonalFontStore.shared.revision
            }
        }
    }

    deinit {
        if let fontObserver { NotificationCenter.default.removeObserver(fontObserver) }
        if let profileObserver { NotificationCenter.default.removeObserver(profileObserver) }
    }
}

/// Uses the same layout, smoothing and PencilKit conversion as saved replies.
/// Color and weight changes reuse geometry instead of resynthesizing the hand.
struct HandwritingPreview: UIViewRepresentable {
    @ObservedObject var settings: HandwritingSettings
    @StateObject private var fontObserver = FontRevisionObserver()
    var text: String = "Today is a good day."
    var handID: UUID?
    var width: CGFloat
    var height: CGFloat

    @MainActor
    final class Coordinator {
        var geometryKey = ""
        var strokes: [InkStroke] = []
        weak var canvas: PKCanvasView?
        var onFontDidChange: (() -> Void)?
        private var observer: NSObjectProtocol?

        init() {
            observer = NotificationCenter.default.addObserver(
                forName: .personalFontDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.onFontDidChange?()
                }
            }
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PKCanvasView {
        let canvas = PKCanvasView()
        canvas.isUserInteractionEnabled = false
        canvas.isScrollEnabled = false
        canvas.backgroundColor = UIColor(Pen.paper)
        canvas.isOpaque = false
        canvas.accessibilityLabel = "Preview of Penpal reply handwriting"
        context.coordinator.canvas = canvas
        return canvas
    }

    func updateUIView(_ canvas: PKCanvasView, context: Context) {
        _ = fontObserver.revision
        context.coordinator.canvas = canvas
        let text = self.text
        let handID = self.handID
        let width = self.width
        let height = self.height
        let settings = self.settings
        context.coordinator.onFontDidChange = { [weak coordinator = context.coordinator, weak canvas] in
            guard let coordinator, let canvas else { return }
            Self.render(
                text: text,
                handID: handID,
                width: width,
                height: height,
                settings: settings,
                on: canvas,
                coordinator: coordinator
            )
        }
        Self.render(
            text: text,
            handID: handID,
            width: width,
            height: height,
            settings: settings,
            on: canvas,
            coordinator: context.coordinator
        )
    }

    @MainActor
    private static func render(
        text: String,
        handID: UUID?,
        width: CGFloat,
        height: CGFloat,
        settings: HandwritingSettings,
        on canvas: PKCanvasView,
        coordinator: Coordinator
    ) {
        let size = settings.resolvedSize(detected: 18)
        let revision = PersonalFontStore.shared.revision
        let flowMode: HandwritingFlowMode = settings.naturalHandwritingFlow ? .natural : .strict
        let key = "\(text)/\(handID?.uuidString ?? "default")/\(width)/\(height)/\(size)/\(settings.variation)/\(settings.penWidthScale)/\(settings.letterSpacingScale)/\(settings.wordSpacingScale)/\(settings.lineSpacingScale)/\(settings.naturalHandwritingFlow)/\(revision)"
        guard width > 40 else { return }
        if key != coordinator.geometryKey {
            coordinator.geometryKey = key
            let originY = size * 1.8 + 10
            let sequence = StrokeFont.layoutSequence(
                text: text,
                origin: CGPoint(x: 12, y: originY),
                xHeight: size, maxX: width - 16, lineGap: 32,
                maxY: height - 16, messiness: CGFloat(settings.variation / 10),
                useUserHand: true, settings: settings,
                allowSynthesis: settings.naturalHandwritingFlow,
                flowMode: flowMode
            )
            let store = PersonalFontStore.shared
            let activeSlant = store.profile.samples > 0
                ? store.profile.slant
                : store.styleDescriptor.slant
            let viewSlant = -activeSlant
            let previewStyle = AdaptiveWritingStyle(
                xHeight: size,
                tipWidth: ReplyInkStyle.baseWidth(xHeight: size, weight: settings.penWidthScale),
                slant: min(0.2, max(-0.2, viewSlant * 0.5)),
                observedSlant: viewSlant
            )
            coordinator.strokes = previewStyle.apply(
                to: sequence.strokes,
                baseline: originY,
                profileSlant: activeSlant
            )
        }
        let baseWidth = ReplyInkStyle.baseWidth(xHeight: size, weight: settings.penWidthScale)
        let prepared = ReplyInkStyle.prepare(coordinator.strokes, baseWidth: baseWidth)
        let strokes = prepared.compactMap { stroke in
            ReplyInkStyle.pencilStroke(
                from: HandwritingRenderer.smoothed(stroke, amount: CGFloat(settings.smoothness)),
                baseWidth: baseWidth, color: settings.replyInkColor())
        }
        canvas.drawing = PKDrawing(strokes: strokes)
    }
}
