//
//  PaywallView.swift
//  penpal
//
//  Non-renewing StoreKit 2 credit packs for Penpal Studio.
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
    @State private var selectedProductID = PenpalProductID.credits250
    @State private var feedbackMessage: String?
    @State private var showPrivacySheet = false

    private static let standardEULA = URL(
        string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/"
    )!

    private var selectedProduct: Product? {
        store.products.first { $0.id == selectedProductID } ?? store.products.first
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    headerSection

                    if reason == .dailyLimitReached {
                        limitBanner
                    }

                    usageCard
                    packSelection

                    if let feedback = feedbackMessage ?? store.lastErrorMessage {
                        Text(feedback)
                            .font(.footnote)
                            .foregroundStyle(Pen.inkCaution)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    purchaseButton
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
                if store.products.isEmpty { await store.loadProducts() }
                await store.refreshCreditBalance()
            }
            .sheet(isPresented: $showPrivacySheet) {
                PenpalPrivacyInfoView(settings: settings) { message in
                    feedbackMessage = message
                }
                .presentationDetents([.medium, .large])
                .presentationBackground(Pen.paper)
            }
        }
        .tint(Pen.inkAccent)
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                PenBrandMark(size: 38)
                Text("PENPAL STUDIO CREDITS")
                    .font(.caption.weight(.bold))
                    .tracking(1.4)
                    .foregroundStyle(Pen.inkAccent)
            }
            Text("Use AI when you need it.")
                .font(.system(.largeTitle, design: .serif, weight: .semibold))
                .foregroundStyle(Pen.inkPrimary)
            Text("Writing, math help, and your notebook stay free. Buy Studio credits once and use them for extra creative tools whenever you want.")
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
            Text("You’ve used today’s two free Studio creations. Add credits to keep creating now, or come back tomorrow for two more free uses.")
                .font(.footnote)
                .foregroundStyle(Pen.inkPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Pen.accentWash, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var usageCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Your balance", systemImage: "sparkles")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Pen.inkPrimary)
                Spacer()
                Text("\(store.creditBalance) credits")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Pen.inkAccent)
            }
            Divider()
            Text("After your two free Studio creations today:")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Pen.inkPrimary)
            VStack(spacing: 8) {
                creditCostRow("Ink illustration", cost: .illustration)
                creditCostRow("Photo tracing", cost: .photoTracing)
                creditCostRow("Import a page photo", cost: .pageImport)
                creditCostRow("Solve a worksheet", cost: .worksheet)
                creditCostRow("Ask about a photo", cost: .photoVision)
                creditCostRow("Interactive block", cost: .interactive)
                creditCostRow("Arrange a page", cost: .arranger)
            }
            Text("Automatic interactive-block repairs don’t use extra Studio credits.")
                .font(.caption)
                .foregroundStyle(Pen.inkFaded)
                .fixedSize(horizontal: false, vertical: true)
            Text("Purchased credits don’t expire. Your balance is used after the two free Studio creations each day.")
                .font(.caption)
                .foregroundStyle(Pen.inkFaded)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .paperCard()
    }

    private func creditCostRow(_ title: String, cost feature: PenpalCloudFeature) -> some View {
        HStack {
            Text(title)
                .font(.caption)
                .foregroundStyle(Pen.inkFaded)
            Spacer()
            Text("\(feature.creditCost) credits")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Pen.inkPrimary)
        }
    }

    @ViewBuilder
    private var packSelection: some View {
        if store.isLoadingProducts && store.products.isEmpty {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Loading credit packs from the App Store…")
                    .font(.subheadline)
                    .foregroundStyle(Pen.inkFaded)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
        } else if store.products.isEmpty {
            VStack(spacing: 10) {
                Text("Credit packs aren’t available yet.")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Pen.inkPrimary)
                Text("Check your connection and try again.")
                    .font(.caption)
                    .foregroundStyle(Pen.inkFaded)
                Button("Retry") { Task { await store.loadProducts() } }
                    .buttonStyle(PenSecondaryButtonStyle())
                    .frame(maxWidth: 180)
            }
            .frame(maxWidth: .infinity)
            .padding(18)
            .paperCard()
        } else {
            VStack(spacing: 10) {
                ForEach(store.products, id: \.id) { product in
                    packCard(for: product)
                }
            }
        }
    }

    private func packCard(for product: Product) -> some View {
        let selected = selectedProduct?.id == product.id
        let credits = PenpalProductID.credits(for: product.id)
        let illustrations = credits / PenpalCloudFeature.illustration.creditCost
        return Button {
            Pen.tapHaptic()
            selectedProductID = product.id
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected ? Pen.inkAccent : Pen.inkFaded)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(credits) credits")
                        .font(.headline)
                        .foregroundStyle(Pen.inkPrimary)
                    Text("About \(illustrations) standard illustrations")
                        .font(.caption)
                        .foregroundStyle(Pen.inkFaded)
                }
                Spacer()
                Text(product.displayPrice)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(Pen.inkPrimary)
            }
            .padding(16)
            .background(
                selected ? Pen.accentWash : Pen.paper,
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(selected ? Pen.inkAccent.opacity(0.55) : Pen.inkFaded.opacity(0.2), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }

    private var purchaseButton: some View {
        VStack(spacing: 10) {
            Button {
                guard let product = selectedProduct else { return }
                Task {
                    switch await store.purchase(product) {
                    case .purchased:
                        onUnlocked()
                        dismiss()
                    case .pending:
                        feedbackMessage = "Apple will add the credits when the purchase is approved."
                    case .cancelled:
                        break
                    case .failed(let message):
                        feedbackMessage = message
                    }
                }
            } label: {
                HStack {
                    if store.isPurchasing {
                        ProgressView().tint(.white)
                    } else {
                        Text("Buy \(selectedProduct?.displayName ?? "credits")")
                            .font(.headline)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
            }
            .buttonStyle(PenPrimaryButtonStyle())
            .disabled(store.isPurchasing || selectedProduct == nil)

            Button("Refresh credit balance") {
                Task { await store.refreshCreditBalance() }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(Pen.inkAccent)
        }
    }

    private var legalFooter: some View {
        VStack(spacing: 9) {
            Text("One-time purchase through your Apple Account. No automatic renewal.")
                .font(.caption2)
                .foregroundStyle(Pen.inkFaded)
                .multilineTextAlignment(.center)
                HStack(spacing: 18) {
                    Button("Privacy & AI Data") { showPrivacySheet = true }
                    if let privacyURL = PenpalLegalLinks.privacyPolicyURL {
                        Link("Privacy Policy", destination: privacyURL)
                    }
                    Link("Terms of Use", destination: Self.standardEULA)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(Pen.inkAccent)
        }
        .frame(maxWidth: .infinity)
    }
}
