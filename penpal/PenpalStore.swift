//
//  PenpalStore.swift
//  penpal
//
//  StoreKit 2 credit packs and a server-backed Studio credit wallet.
//

import Combine
import Foundation
import StoreKit

nonisolated enum PenpalProductID {
    static let credits100 = "anurag.penpal.ai.credits.100"
    static let credits250 = "anurag.penpal.ai.credits.250"
    static let credits500 = "anurag.penpal.ai.credits.500"
    static let all = [credits100, credits250, credits500]

    static func credits(for productID: String) -> Int {
        switch productID {
        case credits100: return 100
        case credits250: return 250
        case credits500: return 500
        default: return 0
        }
    }
}

nonisolated enum PenpalCloudFeature: Equatable, Sendable {
    case writing
    case illustration
    case photoTracing
    case interactive
    case arranger
    case worksheet
    case pageImport
    case photoVision

    var isStudio: Bool { self != .writing }

    /// Must match the server's atomic route prices in `chat/quota.py`.
    var creditCost: Int {
        switch self {
        case .writing: return 0
        case .illustration: return 5
        case .photoTracing: return 1
        case .interactive: return 75
        case .arranger: return 200
        case .worksheet: return 15
        case .pageImport: return 8
        case .photoVision: return 20
        }
    }
}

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
        dateKey = "\(keyPrefix).day"
        countKey = "\(keyPrefix).count"
    }

    static func dayStamp(for date: Date, calendar: Calendar = .current) -> String {
        var utcCalendar = calendar
        if let utc = TimeZone(secondsFromGMT: 0) {
            utcCalendar.timeZone = utc
        }
        let comps = utcCalendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }

    func usedToday(now: Date = Date(), calendar: Calendar = .current) -> Int {
        guard defaults.string(forKey: dateKey) == Self.dayStamp(for: now, calendar: calendar) else {
            return 0
        }
        return max(0, defaults.integer(forKey: countKey))
    }

    func remainingToday(now: Date = Date(), calendar: Calendar = .current) -> Int {
        max(0, dailyLimit - usedToday(now: now, calendar: calendar))
    }

    @discardableResult
    func recordUsage(now: Date = Date(), calendar: Calendar = .current) -> Int {
        let today = Self.dayStamp(for: now, calendar: calendar)
        let next = usedToday(now: now, calendar: calendar) + 1
        defaults.set(today, forKey: dateKey)
        defaults.set(next, forKey: countKey)
        return next
    }
}

@MainActor
final class PenpalStore: ObservableObject {
    static let shared = PenpalStore()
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
    @Published private(set) var creditBalance = 0
    @Published private(set) var serverRemainingStudio: Int?
    @Published private(set) var usedFreeToday = 0
    @Published var lastErrorMessage: String?

    private let quota = CloudQuotaTracker()
    private var updatesTask: Task<Void, Never>?
    private var started = false

    var remainingFreeStudioToday: Int {
        serverRemainingStudio ?? max(0, Self.freeDailyStudioLimit - quota.usedToday())
    }

    private init() {
        usedFreeToday = quota.usedToday()
    }

    deinit { updatesTask?.cancel() }

    func start() {
        guard !started else { return }
        started = true
        UserDefaults.standard.removeObject(forKey: "penpal.storekit.proJWS")
        refreshQuotaSnapshot()
        listenForTransactions()
        Task { @MainActor in
            await refreshAppTransaction()
            await loadProducts()
            await refreshServerQuota()
            await syncUnfinishedCreditPurchases()
        }
    }

    func refreshQuotaSnapshot() {
        usedFreeToday = quota.usedToday()
    }

    func canUse(_ feature: PenpalCloudFeature) -> Bool {
        refreshQuotaSnapshot()
        guard feature.isStudio else { return true }
        if remainingFreeStudioToday > 0 { return true }
        return creditBalance >= feature.creditCost
    }

    func recordUse(of feature: PenpalCloudFeature) {
        guard feature.isStudio else { return }
        if remainingFreeStudioToday > 0 {
            usedFreeToday = quota.recordUsage()
            if let serverRemainingStudio {
                self.serverRemainingStudio = max(0, serverRemainingStudio - 1)
            }
        } else {
            creditBalance = max(0, creditBalance - feature.creditCost)
        }
    }

    func refreshServerQuota() async {
        do {
            let snapshot = try await PenpalAPI.cloudQuotaSnapshot(
                baseURL: HandwritingSettings.shared.apiBaseURL
            )
            serverRemainingStudio = snapshot.remainingStudio
            creditBalance = snapshot.creditBalance
        } catch {
            serverRemainingStudio = nil
        }
    }

    func refreshCreditBalance() async {
        await syncUnfinishedCreditPurchases()
        await refreshServerQuota()
    }

    func loadProducts() async {
        guard !isLoadingProducts else { return }
        isLoadingProducts = true
        defer { isLoadingProducts = false }
        do {
            let loaded = try await Product.products(for: PenpalProductID.all)
            products = loaded.sorted {
                (PenpalProductID.all.firstIndex(of: $0.id) ?? 99)
                    < (PenpalProductID.all.firstIndex(of: $1.id) ?? 99)
            }
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = "Credit packs couldn’t load. Check your connection and try again."
        }
    }

    private func refreshAppTransaction() async {
        do {
            let result = try await AppTransaction.shared
            if case .verified(let appTransaction) = result {
                UserDefaults.standard.set(result.jwsRepresentation, forKey: "penpal.storekit.appJWS")
                UserDefaults.standard.set(appTransaction.appTransactionID, forKey: "penpal.storekit.appTransactionID")
            }
        } catch {
            // The signed app transaction is verified by the Worker on each request.
        }
    }

    private func listenForTransactions() {
        updatesTask?.cancel()
        updatesTask = Task { [weak self] in
            for await update in Transaction.updates {
                guard let self else { break }
                guard case .verified(let transaction) = update,
                      PenpalProductID.credits(for: transaction.productID) > 0 else { continue }
                do {
                    try await self.deliverCreditPurchase(
                        signedTransaction: update.jwsRepresentation,
                        transaction: transaction
                    )
                } catch {
                    self.lastErrorMessage = "Purchase is saved with Apple. Penpal will add the credits when it reconnects."
                }
            }
        }
    }

    private func syncUnfinishedCreditPurchases() async {
        for await result in Transaction.unfinished {
            guard case .verified(let transaction) = result,
                  PenpalProductID.credits(for: transaction.productID) > 0 else { continue }
            do {
                try await deliverCreditPurchase(
                    signedTransaction: result.jwsRepresentation,
                    transaction: transaction
                )
            } catch {
                lastErrorMessage = "Purchase is saved with Apple. Penpal will add the credits when it reconnects."
            }
        }
    }

    func purchase(_ product: Product) async -> PurchaseOutcome {
        guard !isPurchasing else { return .cancelled }
        guard PenpalProductID.credits(for: product.id) > 0 else {
            return .failed("This credit pack is not configured.")
        }
        isPurchasing = true
        lastErrorMessage = nil
        defer { isPurchasing = false }
        do {
            switch try await product.purchase() {
            case .success(let verification):
                guard case .verified(let transaction) = verification else {
                    return .failed("Apple couldn’t verify that purchase.")
                }
                try await deliverCreditPurchase(
                    signedTransaction: verification.jwsRepresentation,
                    transaction: transaction
                )
                return .purchased
            case .pending:
                return .pending
            case .userCancelled:
                return .cancelled
            @unknown default:
                return .cancelled
            }
        } catch {
            lastErrorMessage = error.localizedDescription
            return .failed(error.localizedDescription)
        }
    }

    private func deliverCreditPurchase(
        signedTransaction: String,
        transaction: Transaction
    ) async throws {
        let snapshot = try await PenpalAPI.addPurchasedCredits(
            signedTransaction: signedTransaction,
            baseURL: HandwritingSettings.shared.apiBaseURL
        )
        creditBalance = snapshot.creditBalance
        await transaction.finish()
        await refreshServerQuota()
    }

}
