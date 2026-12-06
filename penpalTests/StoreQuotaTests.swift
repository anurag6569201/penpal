//
//  StoreQuotaTests.swift
//  penpalTests
//
//  Verifies StoreKit 2 product catalog constants, savings math, that Penpal
//  writing is NEVER paywalled, and that Pro Studio powers (Ink Illustrator,
//  Photo Tracing, Interactive Blocks, Arranger, Page Scans) enforce the daily
//  free allowance with midnight rollover and Pro bypass.
//

import XCTest
@testable import penpal

final class StoreQuotaTests: XCTestCase {

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "penpal.tests.quota.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    func testWritingIsNeverBlockedEvenWhenFreeStudioQuotaIsExhausted() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tracker = CloudQuotaTracker(dailyLimit: 2, defaults: defaults)

        // Writing never consumes quota and is always allowed on the free tier.
        for _ in 0..<25 {
            XCTAssertTrue(tracker.canConsume(feature: .writing, isPro: false))
            tracker.recordUsage(feature: .writing, isPro: false)
        }
        XCTAssertEqual(tracker.usedToday(), 0)
        XCTAssertEqual(tracker.remainingToday(), 2)

        // Exhaust all free Pro Studio creations.
        tracker.recordUsage(feature: .proStudio, isPro: false)
        tracker.recordUsage(feature: .proStudio, isPro: false)
        XCTAssertEqual(tracker.remainingToday(), 0)
        XCTAssertFalse(tracker.canConsume(feature: .proStudio, isPro: false))

        // Writing STILL remains 100% unblocked!
        XCTAssertTrue(tracker.canConsume(feature: .writing, isPro: false))
    }

    func testProStudioQuotaAllowsDailyLimitThenResetsNextDayAndBypassesForPro() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let day1 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 10))!
        let day2 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 0, minute: 5))!

        let tracker = CloudQuotaTracker(dailyLimit: PenpalStore.freeDailyStudioLimit, defaults: defaults)
        XCTAssertEqual(tracker.remainingToday(now: day1, calendar: calendar), 2)
        XCTAssertTrue(tracker.canConsume(feature: .proStudio, isPro: false, now: day1, calendar: calendar))

        XCTAssertEqual(tracker.recordUsage(feature: .proStudio, isPro: false, now: day1, calendar: calendar), 1)
        XCTAssertEqual(tracker.recordUsage(feature: .proStudio, isPro: false, now: day1, calendar: calendar), 2)
        XCTAssertEqual(tracker.remainingToday(now: day1, calendar: calendar), 0)
        XCTAssertFalse(tracker.canConsume(feature: .proStudio, isPro: false, now: day1, calendar: calendar))

        // Pro bypasses the free daily Studio cap immediately.
        XCTAssertTrue(tracker.canConsume(feature: .proStudio, isPro: true, now: day1, calendar: calendar))

        // Quota resets automatically on the next calendar day.
        XCTAssertEqual(tracker.usedToday(now: day2, calendar: calendar), 0)
        XCTAssertEqual(tracker.remainingToday(now: day2, calendar: calendar), 2)
        XCTAssertTrue(tracker.canConsume(feature: .proStudio, isPro: false, now: day2, calendar: calendar))
    }

    func testProUsageDoesNotConsumeFreeStudioCounter() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tracker = CloudQuotaTracker(dailyLimit: 2, defaults: defaults)
        tracker.recordUsage(feature: .proStudio, isPro: true)
        tracker.recordUsage(feature: .proStudio, isPro: true)
        XCTAssertEqual(tracker.usedToday(), 0)
        XCTAssertEqual(tracker.remainingToday(), 2)
    }

    func testAnnualSavingsPercentCalculation() {
        let savings = PenpalStore.annualSavingsPercent(
            monthlyPrice: Decimal(string: "4.99")!,
            yearlyPrice: Decimal(string: "39.99")!
        )
        XCTAssertEqual(savings, 33)

        XCTAssertNil(PenpalStore.annualSavingsPercent(
            monthlyPrice: Decimal(string: "4.99")!,
            yearlyPrice: Decimal(string: "59.88")!
        ))
    }

    func testProductIDsAreConsistentAndOrderedBestValueFirst() {
        XCTAssertEqual(PenpalProductID.all, [PenpalProductID.yearly, PenpalProductID.monthly])
        XCTAssertTrue(PenpalProductID.yearly.hasPrefix("anurag.penpal."))
        XCTAssertTrue(PenpalProductID.monthly.hasPrefix("anurag.penpal."))
    }
}
