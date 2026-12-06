//
//  PenpalStore.swift
//  penpal
//
//  Native StoreKit 2 subscription manager + fair daily free-tier quota tracker.
//
//  Business model:
//  - Penpal writing back in your own hand (Companion, Mathematician, Language
//    Partner, Debate Partner, Check My Working, Practice) AND all on-device
//    tools (unlimited notes, handwriting training, instant "=" math, graphing,
//    smart shapes, backups) stay FREE — never blocked behind a paywall.
//  - Penpal Pro unlocks unlimited Pro Studio creations:
//      • Ink Illustrator (draw any image/diagram in your own ink)
//      • Photo-to-Ink Tracing (trace any photo into editable ink)
//      • Live Interactive Blocks (custom HTML/JS simulations on paper)
//      • Whole-Page Arranger (multi-section illustrated page layout)
//      • Photo Page Import, Whole-Page Worksheets & Camera Vision
//    Free users get 2 Pro Studio creations per day so they can experience
//    drawing images in their ink before subscribing.
//

import Combine
import Foundation
import StoreKit

// MARK: - Product Catalog & Feature Tiers

nonisolated enum PenpalProductID {
    static let monthly = "anurag.penpal.pro.monthly"
    static let yearly  = "anurag.penpal.pro.yearly"
    static let all: [String] = [yearly, monthly]
}

/// Distinguishes core Penpal writing (always free, never paywalled) from heavy
/// creative/visual Pro Studio powers (2 free daily creations, unlimited with Pro).
nonisolated enum PenpalCloudFeature: Equatable, Sendable {
    /// Core handwritten replies: Companion, Mathematician, Language, Debate,
    /// Check Working, Practice. Always free — never blocked by payment.
    case writing
    /// Heavy visual & creative Studio tools: Ink Illustrator, Photo-to-Ink
    /// Tracing, Interactive Blocks, Whole-Page Arranger, Page Import,
    /// Whole-Page Worksheets, and Photo Vision.
    case proStudio
}

// MARK: - Daily Pro Studio Quota Tracker (pure, unit-testable)

nonisolated struct CloudQuotaTracker {
    let dailyLimit: Int
    private let defaults: UserDefaults
    private let dateKey: String
    private let countKey: String

    init(
        dailyLimit: Int = PenpalStore.freeDailyStudioLimit,
        defaults: UserDefaults = .standard,
        keyPrefix: String = "penpal.quota.studio"
    ) {
        self.dailyLimit = max(0, dailyLimit)
        self.defaults = defaults
        self.dateKey = "\(keyPrefix).day"
        self.countKey = "\(keyPrefix).count"
    }

    static func dayStamp(for date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }

    func usedToday(now: Date = Date(), calendar: Calendar = .current) -> Int {
        let today = Self.dayStamp(for: now, calendar: calendar)
        guard defaults.string(forKey: dateKey) == today else { return 0 }
        return max(0, defaults.integer(forKey: countKey))
    }

    func remainingToday(now: Date = Date(), calendar: Calendar = .current) -> Int {
        max(0, dailyLimit - usedToday(now: now, calendar: calendar))
    }

    func canConsume(
        feature: PenpalCloudFeature,
        isPro: Bool,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        // Penpal writing is never blocked behind payment.
        if feature == .writing || isPro { return true }
        return remainingToday(now: now, calendar: calendar) > 0
    }

    @discardableResult
    func recordUsage(
        feature: PenpalCloudFeature,
        isPro: Bool,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Int {
        guard feature == .proStudio, !isPro else {
            return usedToday(now: now, calendar: calendar)
        }
        let today = Self.dayStamp(for: now, calendar: calendar)
        let next = usedToday(now: now, calendar: calendar) + 1
        defaults.set(today, forKey: dateKey)
        defaults.set(next, forKey: countKey)
        return next
    }

    func reset() {
        defaults.removeObject(forKey: dateKey)
        defaults.removeObject(forKey: countKey)
    }
}

// MARK: - StoreKit 2 Subscription Manager

@MainActor
final class PenpalStore: ObservableObject {

    static let shared = PenpalStore()

    /// Free users get 2 Pro Studio creations per day (draw images in their ink,
    /// trace photos, build interactive blocks, arrange pages) before prompting
    /// Penpal Pro. Ordinary Penpal writing is always unlimited & free.
    nonisolated static let freeDailyStudioLimit = 2

    enum PurchaseOutcome: Equatable {
        case purchased
        case pending
        case cancelled
        case failed(String)
    }

    @Published private(set) var products: [Product] = []
    @Published private(set) var isLoadingProducts = false
    @Published private(set) var isPurchasing = false
    @Published private(set) var purchasedProductIDs: Set<String> = []
    @Published private(set) var isEligibleForIntroOffer = false
    @Published private(set) var usedFreeToday: Int = 0
    @Published var lastErrorMessage: String?

    private let quota: CloudQuotaTracker
    private var updatesTask: Task<Void, Never>?
    private var started = false

    #if DEBUG
    /// Debug-only toggle to preview Pro vs Free flows without touching StoreKit.
    @Published var debugForcePro = false
    #endif

    var isPro: Bool {
        #if DEBUG
        if debugForcePro { return true }
        #endif
        return !purchasedProductIDs.isEmpty
    }

    var remainingFreeStudioToday: Int {
        max(0, Self.freeDailyStudioLimit - quota.usedToday())
    }

    var yearlyProduct: Product? {
        products.first { $0.id == PenpalProductID.yearly }
    }

    var monthlyProduct: Product? {
        products.first { $0.id == PenpalProductID.monthly }
    }

    /// Name of the active subscription plan, if subscribed.
    var activePlanTitle: String? {
        if purchasedProductIDs.contains(PenpalProductID.yearly) {
            return yearlyProduct?.displayName ?? "Penpal Pro (Yearly)"
        }
        if purchasedProductIDs.contains(PenpalProductID.monthly) {
            return monthlyProduct?.displayName ?? "Penpal Pro (Monthly)"
        }
        #if DEBUG
        if debugForcePro { return "Penpal Pro (Debug)" }
        #endif
        return nil
    }

    /// Computes whole-percent savings of the annual plan vs 12× monthly plan.
    nonisolated static func annualSavingsPercent(monthlyPrice: Decimal, yearlyPrice: Decimal) -> Int? {
        let annualized = monthlyPrice * 12
        guard annualized > 0, yearlyPrice > 0, yearlyPrice < annualized else { return nil }
        let ratio = NSDecimalNumber(decimal: (annualized - yearlyPrice) / annualized).doubleValue
        let pct = Int((ratio * 100).rounded())
        return pct > 0 ? pct : nil
    }

    var annualSavingsPercent: Int? {
        guard let monthly = monthlyProduct, let yearly = yearlyProduct else { return 33 }
        return Self.annualSavingsPercent(monthlyPrice: monthly.price, yearlyPrice: yearly.price)
    }

    private init(quota: CloudQuotaTracker = CloudQuotaTracker()) {
        self.quota = quota
        self.usedFreeToday = quota.usedToday()
    }

    deinit {
        updatesTask?.cancel()
    }

    /// Starts StoreKit 2 transaction monitoring and loads products + entitlements.
    /// Safe to call multiple times; runs once at app launch.
    func start() {
        guard !started else { return }
        started = true
        refreshQuotaSnapshot()
        listenForTransactions()
        Task { @MainActor in
            await refreshEntitlements()
            await loadProducts()
        }
    }

    // MARK: - Quota

    func refreshQuotaSnapshot() {
        usedFreeToday = quota.usedToday()
    }

    func canUse(_ feature: PenpalCloudFeature) -> Bool {
        refreshQuotaSnapshot()
        return quota.canConsume(feature: feature, isPro: isPro)
    }

    func recordUse(of feature: PenpalCloudFeature) {
        usedFreeToday = quota.recordUsage(feature: feature, isPro: isPro)
    }

    // MARK: - StoreKit 2 Catalog & Entitlements

    func loadProducts() async {
        guard !isLoadingProducts else { return }
        isLoadingProducts = true
        defer { isLoadingProducts = false }
        do {
            let loaded = try await Product.products(for: PenpalProductID.all)
            // Keep Yearly first (best value), then Monthly.
            products = loaded.sorted { lhs, rhs in
                let li = PenpalProductID.all.firstIndex(of: lhs.id) ?? 99
                let ri = PenpalProductID.all.firstIndex(of: rhs.id) ?? 99
                return li < ri
            }
            await refreshIntroEligibility()
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = "Couldn’t load subscription options right now. Please check your connection and try again."
        }
    }

    private func refreshIntroEligibility() async {
        guard let yearly = yearlyProduct, let subscription = yearly.subscription else {
            isEligibleForIntroOffer = false
            return
        }
        isEligibleForIntroOffer = await subscription.isEligibleForIntroOffer
    }

    func refreshEntitlements() async {
        var active: Set<String> = []
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result else { continue }
            guard PenpalProductID.all.contains(transaction.productID) else { continue }
            guard transaction.revocationDate == nil else { continue }
            if let expiry = transaction.expirationDate, expiry <= Date() { continue }
            active.insert(transaction.productID)
        }
        purchasedProductIDs = active
        refreshQuotaSnapshot()
    }

    private func listenForTransactions() {
        updatesTask?.cancel()
        updatesTask = Task { [weak self] in
            for await update in Transaction.updates {
                guard let self else { break }
                if case .verified(let transaction) = update {
                    await transaction.finish()
                    await self.refreshEntitlements()
                }
            }
        }
    }

    // MARK: - Purchase & Restore

    func purchase(_ product: Product) async -> PurchaseOutcome {
        guard !isPurchasing else { return .cancelled }
        isPurchasing = true
        lastErrorMessage = nil
        defer { isPurchasing = false }

        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                switch verification {
                case .verified(let transaction):
                    await transaction.finish()
                    await refreshEntitlements()
                    return .purchased
                case .unverified:
                    let msg = "Couldn’t verify that purchase with the App Store."
                    lastErrorMessage = msg
                    return .failed(msg)
                }

            case .pending:
                return .pending

            case .userCancelled:
                return .cancelled

            @unknown default:
                return .cancelled
            }
        } catch {
            let msg = "Purchase couldn’t be completed right now. Please try again."
            lastErrorMessage = msg
            return .failed(msg)
        }
    }

    func restorePurchases() async -> Bool {
        lastErrorMessage = nil
        do {
            try await AppStore.sync()
            await refreshEntitlements()
            return isPro
        } catch {
            lastErrorMessage = "Couldn’t restore purchases right now. Please try again."
            return false
        }
    }
}
