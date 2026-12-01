//
//  SpotlightOverlay.swift
//  penpal
//
//  Full-screen spotlight overlay with even-odd cutout, dashed animated ring,
//  an intelligent callout card, and an interactive "Try In This Space" playground.
//

import SwiftUI

struct SpotlightOverlay: View {
    @ObservedObject var coordinator = TourCoordinator.shared
    let anchors: [TourAnchorID: Anchor<CGRect>]
    let proxy: GeometryProxy
    var drawerPresented: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dashPhase: CGFloat = 0

    private var currentStep: TourStep { coordinator.currentStep }

    var body: some View {
        if coordinator.isActive {
            ZStack {
                let targetRect = resolveTargetRect()

                // Dimmed backdrop with cutout
                SpotlightMask(targetRect: targetRect)
                    .fill(style: FillStyle(eoFill: true))
                    .foregroundStyle(Color.black.opacity(0.55))
                    .ignoresSafeArea()
                    .contentShape(SpotlightMask(targetRect: targetRect), eoFill: true)
                    .allowsHitTesting(targetRect == nil && !drawerPresented) // Allow taps through cutout and when drawer is open

                // If anchor is .page, render the interactive "Try In This Space" overlay pad
                if let targetRect, currentStep.anchor == .page {
                    tryPadOverlay(targetRect: targetRect)
                }

                // Accent ring around target
                if let targetRect {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(
                            Pen.inkAccent,
                            style: StrokeStyle(
                                lineWidth: 2,
                                lineCap: .round,
                                dash: [8, 6],
                                dashPhase: dashPhase
                            )
                        )
                        .frame(width: targetRect.width, height: targetRect.height)
                        .position(x: targetRect.midX, y: targetRect.midY)
                        .allowsHitTesting(false)
                        .animation(reduceMotion ? nil : Pen.spring, value: targetRect)
                }

                // Callout Card
                calloutCard(targetRect: targetRect)
            }
            .transition(.opacity)
            .animation(reduceMotion ? nil : Pen.spring, value: coordinator.currentIndex)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: 1.5).repeatForever(autoreverses: false)) {
                    dashPhase = -28
                }
            }
        }
    }

    // MARK: - Rect Resolution

    private func resolveTargetRect() -> CGRect? {
        guard let anchorID = currentStep.anchor else {
            return nil
        }

        // Special handling: page surface provides an explicit interactive practice arena
        if anchorID == .page {
            let width = min(max(180, proxy.size.width - 64), 620)
            let bottomClearance = max(92, proxy.safeAreaInsets.bottom + 76)
            let minTop = max(72, proxy.safeAreaInsets.top + 64)
            let maxTop = max(minTop, proxy.size.height - bottomClearance - 160)
            let y = min(maxTop, max(minTop, proxy.size.height * 0.50 + 24))
            let height = min(280, max(130, proxy.size.height - y - bottomClearance))
            let x = proxy.size.width / 2 - width / 2
            return CGRect(x: x, y: y, width: width, height: height)
        }

        guard let anchor = anchors[anchorID] else { return nil }
        let raw = proxy[anchor]
        guard raw.width > 0 && raw.height > 0 else { return nil }

        return raw.insetBy(dx: -8, dy: -8)
    }

    // MARK: - Interactive canvas prompt

    @ViewBuilder
    private func tryPadOverlay(targetRect: CGRect) -> some View {
        ZStack {
            // The cutout itself stays completely transparent, so live ink is
            // never painted beneath a fake sheet. This compact hint vanishes
            // on the first PencilKit stroke.
            if !coordinator.interactedStepIDs.contains(currentStep.id) {
                HStack(spacing: 9) {
                    Image(systemName: promptIcon)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Pen.inkAccent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("TRY IN THIS SPACE")
                            .font(.caption2.weight(.bold))
                            .tracking(1.2)
                            .foregroundStyle(Pen.inkAccent)
                        Text(canvasPrompt)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Pen.inkPrimary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Pen.paperRaised, in: Capsule())
                .overlay(Capsule().strokeBorder(Pen.inkAccent.opacity(0.2), lineWidth: 1))
                .shadow(color: .black.opacity(0.1), radius: 10, y: 4)
                .position(x: targetRect.midX, y: targetRect.minY + 30)
                .transition(.scale(scale: 0.94).combined(with: .opacity))
            }

            if let celebrated = coordinator.celebratedEvent {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                    Text(celebrationMessage(for: celebrated))
                }
                .font(.caption.weight(.bold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Pen.inkAccent, in: Capsule())
                .position(x: targetRect.midX, y: targetRect.maxY - 24)
                .transition(.scale.combined(with: .opacity))
            }
        }
        .allowsHitTesting(false)
        .animation(reduceMotion ? nil : Pen.spring, value: coordinator.interactedStepIDs)
    }

    private var promptIcon: String {
        switch currentStep.id {
        case "box_gesture": "hand.draw.fill"
        case "strike_gesture": "strikethrough"
        case "equals_math": "equal.circle.fill"
        default: "pencil.tip"
        }
    }

    private var canvasPrompt: String {
        switch currentStep.id {
        case "box_gesture": "Write ‘hello’, then draw a box around it"
        case "strike_gesture": "Write a word, then strike through it"
        case "equals_math": "Write 12 × 7 =, then pause"
        default: "Write a word with your pen or finger"
        }
    }

    // MARK: - Callout Card

    private func calloutCard(targetRect: CGRect?) -> some View {
        let cardWidth: CGFloat = min(420, proxy.size.width - 48)

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("PENPAL TOUR")
                    .font(.caption2.weight(.bold))
                    .tracking(1.8)
                    .foregroundStyle(Pen.inkAccent)
                Spacer()
                Text(coordinator.progressText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Pen.inkFaded)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(currentStep.title)
                    .font(Pen.titleSerif)
                    .foregroundStyle(Pen.inkPrimary)
                Text(currentStep.body)
                    .font(Pen.body)
                    .foregroundStyle(Pen.inkPrimary.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let celebrated = coordinator.celebratedEvent {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.body.weight(.bold))
                    Text(celebrationMessage(for: celebrated))
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(Color.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Pen.inkAccent, in: RoundedRectangle(cornerRadius: 10))
                .transition(.scale.combined(with: .opacity))
            } else if let tryPrompt = currentStep.tryItPrompt {
                HStack(spacing: 8) {
                    Image(systemName: "hand.tap")
                        .font(.caption.weight(.semibold))
                    Text(tryPrompt)
                        .font(.footnote.weight(.medium))
                }
                .foregroundStyle(Pen.inkAccent)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Pen.accentWash, in: RoundedRectangle(cornerRadius: 8))
            }

            // Progress dots
            HStack(spacing: 4) {
                ForEach(0..<coordinator.steps.count, id: \.self) { idx in
                    Capsule()
                        .fill(idx == coordinator.currentIndex ? Pen.inkAccent : Pen.inkPrimary.opacity(0.15))
                        .frame(width: idx == coordinator.currentIndex ? 16 : 5, height: 5)
                        .animation(reduceMotion ? nil : Pen.spring, value: coordinator.currentIndex)
                }
            }
            .padding(.top, 2)

            // Buttons
            HStack(spacing: 12) {
                Button("Skip Tour") {
                    coordinator.skip()
                }
                .font(Pen.sub)
                .foregroundStyle(Pen.inkFaded)

                Spacer()

                if coordinator.currentIndex > 0 {
                    Button {
                        coordinator.back()
                    } label: {
                        Text("Back")
                            .font(Pen.sub.weight(.medium))
                            .foregroundStyle(Pen.inkPrimary)
                            .padding(.horizontal, 14)
                            .frame(height: 38)
                            .background(Pen.paper, in: Capsule())
                            .overlay(Capsule().strokeBorder(Pen.inkPrimary.opacity(0.12), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    coordinator.next()
                } label: {
                    Text(coordinator.currentIndex == coordinator.steps.count - 1 ? "Finish" : "Next")
                        .font(Pen.sub.weight(.semibold))
                        .foregroundStyle(Pen.onAccent)
                        .padding(.horizontal, 20)
                        .frame(height: 38)
                        .background(Pen.inkAccent, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)
        }
        .padding(22)
        .frame(width: cardWidth)
        .background(Pen.paperRaised, in: RoundedRectangle(cornerRadius: Pen.radiusCard, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 24, y: 10)
        .position(calculateCardPosition(targetRect: targetRect, cardWidth: cardWidth))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(currentStep.title), \(coordinator.progressText)")
    }

    private func calculateCardPosition(targetRect: CGRect?, cardWidth: CGFloat) -> CGPoint {
        let padding: CGFloat = 16
        let safeTop = max(padding, proxy.safeAreaInsets.top + 12)
        let safeBottom = max(padding, proxy.safeAreaInsets.bottom + 12)
        let estimatedHeight: CGFloat = min(260, max(160, proxy.size.height - safeTop - safeBottom))
        let minY = safeTop + estimatedHeight / 2
        let maxY = max(minY, proxy.size.height - safeBottom - estimatedHeight / 2)
        let minX = min(proxy.size.width / 2, cardWidth / 2 + padding)
        let maxX = max(minX, proxy.size.width - cardWidth / 2 - padding)

        guard let targetRect else {
            return CGPoint(x: proxy.size.width / 2,
                           y: min(maxY, max(minY, proxy.size.height / 2)))
        }

        let x = max(minX, min(maxX, targetRect.midX))
        // If target is in bottom half, place card above it; otherwise below it —
        // always clamped strictly inside the visible window so short/rotated windows never clip it.
        if targetRect.midY > proxy.size.height / 2 {
            let preferredY = targetRect.minY - estimatedHeight / 2 - padding
            return CGPoint(x: x, y: min(maxY, max(minY, preferredY)))
        } else {
            let preferredY = targetRect.maxY + estimatedHeight / 2 + padding
            return CGPoint(x: x, y: min(maxY, max(minY, preferredY)))
        }
    }

    private func celebrationMessage(for event: TourEvent) -> String {
        switch event {
        case .boxDrawn:
            return "✓ Box detected! Penpal is reading..."
        case .strikeDone:
            return "✓ Word erased! Fast & effortless!"
        case .equalsSolved:
            return "✓ Math solved instantly on-device!"
        case .penpalToggled:
            return "✓ Penpal mode activated!"
        case .checkWorkDone:
            return "✓ Math checked line-by-line!"
        case .askTapped:
            return "✓ Sent to Penpal!"
        case .blockInserted:
            return "✓ Block added to page!"
        case .workspaceOpened:
            return "✓ Sidebar opened!"
        case .inkWritten:
            return "✓ Ink captured!"
        case .undoPerformed:
            return "✓ Undone with a gesture! Three-finger tap redoes."
        }
    }
}

// MARK: - Tour sheets and completion

/// Tour context shown inside a presented feature. The main spotlight sits
/// behind a sheet, so the sheet needs its own clear route back into the tour.
struct TourSheetBanner: View {
    let title: String
    let message: String
    let onContinue: () -> Void
    let onSkip: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .foregroundStyle(Pen.inkAccent)
                Text("PENPAL TOUR")
                    .font(.caption2.weight(.bold))
                    .tracking(1.5)
                    .foregroundStyle(Pen.inkAccent)
                Spacer()
            }

            Text(title)
                .font(.system(.headline, design: .serif, weight: .semibold))
                .foregroundStyle(Pen.inkPrimary)
            Text(message)
                .font(.footnote)
                .foregroundStyle(Pen.inkPrimary.opacity(0.78))
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("Skip Tour", action: onSkip)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Pen.inkFaded)
                Spacer()
                Button("Continue Tour", action: onContinue)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Pen.onAccent)
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .background(Pen.inkAccent, in: Capsule())
            }
        }
        .padding(14)
        .background(Pen.accentWash, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Pen.inkAccent.opacity(0.18), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
    }
}

/// Brief confirmation after a completed tour. It is deliberately not a
/// modal: the user can begin writing immediately and it dismisses itself.
struct TourCompletionCard: View {
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.seal.fill")
                .font(.title2)
                .foregroundStyle(Pen.inkAccent)

            VStack(alignment: .leading, spacing: 2) {
                Text("Your workspace is ready")
                    .font(.headline)
                    .foregroundStyle(Pen.inkPrimary)
                Text("Write anything, then tap Ask Penpal.")
                    .font(.footnote)
                    .foregroundStyle(Pen.inkFaded)
            }

            Spacer(minLength: 8)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Pen.inkFaded)
                    .frame(width: 30, height: 30)
                    .background(Pen.inkPrimary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .frame(maxWidth: 440, minHeight: 62)
        .background(Pen.paperRaised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Pen.inkPrimary.opacity(0.08), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.15), radius: 18, y: 8)
        .padding(.horizontal, 20)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Cutout Shape

private struct SpotlightMask: Shape {
    var targetRect: CGRect?

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get {
            let r = targetRect ?? .zero
            return AnimatablePair(AnimatablePair(r.origin.x, r.origin.y), AnimatablePair(r.size.width, r.size.height))
        }
        set {
            targetRect = CGRect(
                x: newValue.first.first,
                y: newValue.first.second,
                width: newValue.second.first,
                height: newValue.second.second
            )
        }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRect(rect)

        if let target = targetRect, target.width > 0, target.height > 0 {
            path.addRoundedRect(in: target, cornerSize: CGSize(width: 14, height: 14), style: .continuous)
        }

        return path
    }
}
