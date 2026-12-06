//
//  PaywallView.swift
//  penpal
//
//  Warm-paper StoreKit 2 subscription paywall for Penpal Pro.
//  Follows App Store Guideline 3.1.2: localized StoreKit pricing, clear intro
//  trial & auto-renewal terms, Restore Purchases, Privacy & Terms links.
//

import StoreKit
import SwiftUI

struct PaywallView: View {
    enum Reason {
        case upgrade
        case dailyLimitReached
    }

    @ObservedObject var store: PenpalStore
    @ObservedObject var settings: HandwritingSettings
    var reason: Reason = .upgrade
    var onUnlocked: () -> Void = {}
    var onDismiss: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var selectedProductID: String = PenpalProductID.yearly
    @State private var feedbackMessage: String?
    @State private var showPrivacySheet = false

    private static let appleStandardEULA = URL(
        string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/"
    )!

    private var selectedProduct: Product? {
        store.products.first { $0.id == selectedProductID } ?? store.products.first
    }

    private var selectedHasFreeTrial: Bool {
        guard let product = selectedProduct,
              let intro = product.subscription?.introductoryOffer,
              intro.paymentMode == .freeTrial else { return false }
        return store.isEligibleForIntroOffer || product.id == PenpalProductID.yearly
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    headerSection

                    if reason == .dailyLimitReached {
                        limitBanner
                    }

                    benefitsCard

                    planSelectionSection

                    if let feedback = feedbackMessage ?? store.lastErrorMessage {
                        Text(feedback)
                            .font(.footnote)
                            .foregroundStyle(Pen.inkCaution)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    ctaSection

                    legalFooter
                }
                .padding(22)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .background(Pen.paper.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        onDismiss()
                        dismiss()
                    }
                    .foregroundStyle(Pen.inkFaded)
                }
            }
            .task {
                if store.products.isEmpty {
                    await store.loadProducts()
                }
            }
            .sheet(isPresented: $showPrivacySheet) {
                PenpalPrivacyInfoView(settings: settings) { msg in
                    feedbackMessage = msg
                }
                .presentationDetents([.medium, .large])
                .presentationBackground(Pen.paper)
            }
        }
        .tint(Pen.inkAccent)
    }

    // MARK: - Sections

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                PenBrandMark(size: 38)
                Text("PENPAL PRO STUDIO")
                    .font(.caption.weight(.bold))
                    .tracking(1.6)
                    .foregroundStyle(Pen.inkAccent)
            }
            Text("Draw anything in your own ink.")
                .font(.system(.largeTitle, design: .serif, weight: .semibold))
                .foregroundStyle(Pen.inkPrimary)
            Text("Penpal writing, math solving, and your notebook stay free. Upgrade to unlock unlimited Ink Illustrations, Photo Tracing, Interactive Blocks, Page Arranger, and Page Scans.")
                .font(Pen.sub)
                .foregroundStyle(Pen.inkFaded)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var limitBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "pencil.and.outline")
                .font(.body.weight(.semibold))
                .foregroundStyle(Pen.inkAccent)
            Text("You’ve used today’s \(PenpalStore.freeDailyStudioLimit) free Studio creations. Penpal writing and math stay free — upgrade for unlimited Ink Illustrations & Studio tools.")
                .font(.footnote)
                .foregroundStyle(Pen.inkPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Pen.accentWash, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var benefitsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            benefitRow(
                icon: "pencil.and.outline",
                title: "Unlimited Ink Illustrations",
                detail: "Turn any idea or diagram prompt into editable strokes drawn directly in your ink."
            )
            benefitRow(
                icon: "camera.viewfinder",
                title: "Photo-to-Ink Tracing & Vision",
                detail: "Trace real photos into hand-drawn ink or ask Penpal about any photo or diagram."
            )
            benefitRow(
                icon: "cursorarrow.click.2",
                title: "Live Interactive Blocks",
                detail: "Generate playable physics simulations, charts, and study widgets right beneath your Pencil."
            )
            benefitRow(
                icon: "square.grid.2x2",
                title: "Whole-Page Arranger & Scans",
                detail: "Compose full illustrated study sheets, import paper pages into live ink, and solve full worksheets."
            )
        }
        .padding(18)
        .paperCard()
    }

    private func benefitRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Pen.inkAccent)
                .frame(width: 22)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Pen.inkPrimary)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(Pen.inkFaded)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var planSelectionSection: some View {
        if store.isLoadingProducts && store.products.isEmpty {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Loading plans from the App Store…")
                    .font(.subheadline)
                    .foregroundStyle(Pen.inkFaded)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
        } else if store.products.isEmpty {
            VStack(spacing: 10) {
                Text("Subscription plans aren’t available yet.")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Pen.inkPrimary)
                Text("Make sure you’re online and signed in to the App Store.")
                    .font(.caption)
                    .foregroundStyle(Pen.inkFaded)
                    .multilineTextAlignment(.center)
                Button("Retry") {
                    Task { await store.loadProducts() }
                }
                .buttonStyle(PenSecondaryButtonStyle())
                .frame(maxWidth: 180)
            }
            .frame(maxWidth: .infinity)
            .padding(18)
            .paperCard()
        } else {
            VStack(spacing: 10) {
                ForEach(store.products, id: \.id) { product in
                    planCard(for: product)
                }
            }
        }
    }

    private func planCard(for product: Product) -> some View {
        let isSelected = selectedProduct?.id == product.id
        let isYearly = product.id == PenpalProductID.yearly
        let hasTrial = isYearly
            && product.subscription?.introductoryOffer?.paymentMode == .freeTrial
            && store.isEligibleForIntroOffer

        return Button {
            Pen.tapHaptic()
            selectedProductID = product.id
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Pen.inkAccent : Pen.inkFaded)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(isYearly ? "Yearly" : "Monthly")
                            .font(.headline)
                            .foregroundStyle(Pen.inkPrimary)
                        if isYearly, let pct = store.annualSavingsPercent {
                            Text("SAVE \(pct)%")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .foregroundStyle(Pen.onAccent)
                                .background(Pen.inkAccent, in: Capsule())
                        }
                    }
                    if hasTrial {
                        Text("7-day free trial, then \(product.displayPrice)/year")
                            .font(.caption)
                            .foregroundStyle(Pen.inkAccent)
                    } else if isYearly {
                        Text("\(monthlyEquivalent(of: product)) / month, billed annually")
                            .font(.caption)
                            .foregroundStyle(Pen.inkFaded)
                    } else {
                        Text("Flexible month-to-month, cancel anytime")
                            .font(.caption)
                            .foregroundStyle(Pen.inkFaded)
                    }
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 1) {
                    Text(product.displayPrice)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(Pen.inkPrimary)
                    Text(isYearly ? "per year" : "per month")
                        .font(.caption2)
                        .foregroundStyle(Pen.inkFaded)
                }
            }
            .padding(16)
            .background(
                isSelected ? Pen.accentWash : Pen.paperRaised,
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        isSelected ? Pen.inkAccent : Pen.hairline,
                        lineWidth: isSelected ? 1.75 : 0.75
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func monthlyEquivalent(of yearly: Product) -> String {
        let perMonth = yearly.price / 12
        return perMonth.formatted(yearly.priceFormatStyle)
    }

    private var ctaSection: some View {
        VStack(spacing: 10) {
            Button {
                guard let product = selectedProduct else { return }
                Task {
                    let outcome = await store.purchase(product)
                    switch outcome {
                    case .purchased:
                        onUnlocked()
                        dismiss()
                    case .pending:
                        feedbackMessage = "Your purchase is waiting for approval (Ask to Buy). Penpal Pro will unlock automatically once approved."
                    case .cancelled:
                        break
                    case .failed(let msg):
                        feedbackMessage = msg
                    }
                }
            } label: {
                if store.isPurchasing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).tint(Pen.onAccent)
                        Text("Confirming with App Store…")
                    }
                } else if let product = selectedProduct {
                    if selectedHasFreeTrial && store.isEligibleForIntroOffer {
                        Text("Start 7-Day Free Trial")
                    } else {
                        let cadence = product.id == PenpalProductID.yearly ? "year" : "month"
                        Text("Subscribe — \(product.displayPrice)/\(cadence)")
                    }
                } else {
                    Text("Continue")
                }
            }
            .buttonStyle(PenPrimaryButtonStyle())
            .disabled(selectedProduct == nil || store.isPurchasing)
        }
    }

    private var legalFooter: some View {
        VStack(spacing: 10) {
            Text(renewalDisclosureText)
                .font(.caption2)
                .foregroundStyle(Pen.inkFaded)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 16) {
                Button("Restore Purchases") {
                    Task {
                        let restored = await store.restorePurchases()
                        if restored {
                            onUnlocked()
                            dismiss()
                        } else {
                            feedbackMessage = "No active Penpal Pro subscription was found for this Apple Account."
                        }
                    }
                }
                .font(.caption.weight(.medium))

                Text("·").foregroundStyle(Pen.inkFaded)

                Button("Privacy & AI Data") {
                    showPrivacySheet = true
                }
                .font(.caption.weight(.medium))

                Text("·").foregroundStyle(Pen.inkFaded)

                Link("Terms of Use", destination: Self.appleStandardEULA)
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(Pen.inkAccent)
            .frame(maxWidth: .infinity)
        }
        .padding(.top, 2)
    }

    private var renewalDisclosureText: String {
        if let product = selectedProduct {
            let period = product.id == PenpalProductID.yearly ? "year" : "month"
            if selectedHasFreeTrial && store.isEligibleForIntroOffer {
                return "7-day free trial, then \(product.displayPrice)/\(period) billed to your Apple Account. Subscription automatically renews unless canceled at least 24 hours before the end of the current period. Manage or cancel anytime in Settings → Apple Account → Subscriptions."
            }
            return "Billed at \(product.displayPrice)/\(period) to your Apple Account. Subscription automatically renews unless canceled at least 24 hours before the end of the current period. Manage or cancel anytime in Settings → Apple Account → Subscriptions."
        }
        return "Subscriptions are billed to your Apple Account and automatically renew unless canceled at least 24 hours before the end of the current period. Manage or cancel anytime in your Apple Account Settings."
    }
}
