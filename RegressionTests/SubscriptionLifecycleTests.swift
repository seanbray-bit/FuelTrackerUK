import StoreKit
import XCTest
@testable import FuelRegressionCore

// An observable idle stream: no live transactions, account access or purchases.
private struct IdleTransactionUpdates: AsyncSequence {
    typealias Element = VerificationResult<Transaction>
    let stream: AsyncStream<Element>
    let onStart: () -> Void

    func makeAsyncIterator() -> AsyncStream<Element>.Iterator {
        onStart()
        return stream.makeAsyncIterator()
    }
}

final class SubscriptionLifecycleTests: XCTestCase {
    @MainActor
    func testIdleTransactionListenerReleasesManagerAndCancels() async {
        let (stream, continuation) = AsyncStream<VerificationResult<Transaction>>.makeStream()
        defer { continuation.finish() }
        let started = expectation(description: "Listener started iterating")
        let cancelled = expectation(description: "Idle listener cancelled")
        continuation.onTermination = { reason in
            if case .cancelled = reason { cancelled.fulfill() }
        }
        var manager: SubscriptionManager? = SubscriptionManager(
            transactionUpdates: IdleTransactionUpdates(stream: stream, onStart: { started.fulfill() }),
            startInitialCheck: false
        )
        weak var weakManager = manager
        await fulfillment(of: [started], timeout: 5)
        XCTAssertFalse(manager?.canRevealPremium ?? true)
        manager = nil
        XCTAssertNil(weakManager, "An idle transaction task must not own the manager")
        await fulfillment(of: [cancelled], timeout: 5)
    }

    @MainActor
    func testRepeatedManagerCreationCancelsEachIdleListener() async {
        for index in 0..<3 {
            let (stream, continuation) = AsyncStream<VerificationResult<Transaction>>.makeStream()
            defer { continuation.finish() }
            let started = expectation(description: "Listener started: \(index)")
            let cancelled = expectation(description: "Listener cancelled: \(index)")
            continuation.onTermination = { reason in
                if case .cancelled = reason { cancelled.fulfill() }
            }
            var manager: SubscriptionManager? = SubscriptionManager(
                transactionUpdates: IdleTransactionUpdates(stream: stream, onStart: { started.fulfill() }),
                startInitialCheck: false
            )
            weak var weakManager = manager
            await fulfillment(of: [started], timeout: 5)
            XCTAssertNotNil(manager)
            manager = nil
            XCTAssertNil(weakManager)
            await fulfillment(of: [cancelled], timeout: 5)
        }
    }

    @MainActor
    func testSyntheticManagerStartsLockedAndNewPurchasesRemainPaused() async {
        let (stream, continuation) = AsyncStream<VerificationResult<Transaction>>.makeStream()
        defer { continuation.finish() }
        let manager = SubscriptionManager(transactionUpdates: stream, startInitialCheck: false)
        XCTAssertTrue(manager.isRevalidating)
        XCTAssertFalse(manager.isSubscribed)
        XCTAssertFalse(manager.canRevealPremium)
        XCTAssertFalse(SubscriptionManager.newPurchasesAvailable)
        await manager.purchase()
        XCTAssertNotNil(manager.errorMessage)
        XCTAssertFalse(manager.isLoading)
        XCTAssertFalse(manager.canRevealPremium)
    }

    @MainActor
    func testOlderPositiveCompletionCannotOverrideNewerNegative() async {
        let evaluator = ControlledEntitlements(started: [
            expectation(description: "Older check started"),
            expectation(description: "Newer check started")
        ])
        let (stream, continuation) = AsyncStream<VerificationResult<Transaction>>.makeStream()
        defer { continuation.finish(); evaluator.finish() }
        let manager = SubscriptionManager(transactionUpdates: stream, startInitialCheck: false,
                                          entitlementEvaluator: { await evaluator.evaluate() })
        let older = Task { await manager.checkSubscriptionStatus() }
        await fulfillment(of: [evaluator.started[0]], timeout: 5)
        let newer = Task { await manager.checkSubscriptionStatus() }
        await fulfillment(of: [evaluator.started[1]], timeout: 5)
        evaluator.resolve(1, false)
        await newer.value
        XCTAssertFalse(manager.canRevealPremium)
        XCTAssertFalse(manager.isRevalidating)
        evaluator.resolve(0, true)
        await older.value
        XCTAssertFalse(manager.isSubscribed)
        XCTAssertFalse(manager.isRevalidating)
        XCTAssertFalse(manager.canRevealPremium)
    }

    @MainActor
    func testOlderNegativeCompletionCannotOverrideNewerPositive() async {
        let evaluator = ControlledEntitlements(started: [
            expectation(description: "Older check started"),
            expectation(description: "Newer check started")
        ])
        let (stream, continuation) = AsyncStream<VerificationResult<Transaction>>.makeStream()
        defer { continuation.finish(); evaluator.finish() }
        let manager = SubscriptionManager(transactionUpdates: stream, startInitialCheck: false,
                                          entitlementEvaluator: { await evaluator.evaluate() })
        let older = Task { await manager.checkSubscriptionStatus() }
        await fulfillment(of: [evaluator.started[0]], timeout: 5)
        let newer = Task { await manager.checkSubscriptionStatus() }
        await fulfillment(of: [evaluator.started[1]], timeout: 5)
        XCTAssertFalse(manager.canRevealPremium)
        evaluator.resolve(1, true)
        await newer.value
        XCTAssertTrue(manager.canRevealPremium)
        XCTAssertFalse(manager.isRevalidating)
        evaluator.resolve(0, false)
        await older.value
        XCTAssertTrue(manager.isSubscribed)
        XCTAssertTrue(manager.canRevealPremium)
        XCTAssertFalse(manager.isRevalidating)
    }

    @MainActor
    func testRevalidationClosesGateSynchronouslyAndNegativeResultRelocks() async {
        let evaluator = ControlledEntitlements(started: [
            expectation(description: "Seed entitlement started"),
            expectation(description: "Revalidation started")
        ])
        let (stream, continuation) = AsyncStream<VerificationResult<Transaction>>.makeStream()
        defer { continuation.finish(); evaluator.finish() }
        let manager = SubscriptionManager(transactionUpdates: stream, startInitialCheck: false,
                                          entitlementEvaluator: { await evaluator.evaluate() })
        let seed = Task { await manager.checkSubscriptionStatus() }
        await fulfillment(of: [evaluator.started[0]], timeout: 5)
        XCTAssertFalse(manager.canRevealPremium)
        evaluator.resolve(0, true)
        await seed.value
        XCTAssertTrue(manager.canRevealPremium)

        let checkID = manager.beginEntitlementRevalidation()
        XCTAssertTrue(manager.isRevalidating)
        XCTAssertFalse(manager.canRevealPremium)
        let check = Task { await manager.completeEntitlementRevalidation(for: checkID) }
        await fulfillment(of: [evaluator.started[1]], timeout: 5)
        XCTAssertFalse(manager.canRevealPremium)
        evaluator.resolve(1, false)
        await check.value
        XCTAssertFalse(manager.isSubscribed)
        XCTAssertFalse(manager.isRevalidating)
        XCTAssertFalse(manager.canRevealPremium)
    }

    @MainActor
    func testCancelledPositiveEvaluationCannotRevealPremiumAndNextCheckRecovers() async {
        let evaluator = ControlledEntitlements(started: [
            expectation(description: "Cancelled evaluation started"),
            expectation(description: "Recovery evaluation started")
        ])
        let (stream, continuation) = AsyncStream<VerificationResult<Transaction>>.makeStream()
        defer { continuation.finish(); evaluator.finish() }
        let manager = SubscriptionManager(transactionUpdates: stream, startInitialCheck: false,
                                          entitlementEvaluator: { await evaluator.evaluate() })
        let cancelled = Task { await manager.checkSubscriptionStatus() }
        await fulfillment(of: [evaluator.started[0]], timeout: 5)
        cancelled.cancel()
        // The evaluator deliberately returns true even after cancellation.
        evaluator.resolve(0, true)
        await cancelled.value
        XCTAssertFalse(manager.isSubscribed)
        XCTAssertTrue(manager.isRevalidating)
        XCTAssertFalse(manager.canRevealPremium)

        let recovery = Task { await manager.checkSubscriptionStatus() }
        await fulfillment(of: [evaluator.started[1]], timeout: 5)
        evaluator.resolve(1, false)
        await recovery.value
        XCTAssertFalse(manager.isSubscribed)
        XCTAssertFalse(manager.isRevalidating)
        XCTAssertFalse(manager.canRevealPremium)
    }
}

// A deterministic, cancellation-insensitive evaluator. Resolution may precede
// arrival, so even an expectation timeout cannot strand a checked continuation.
@MainActor
private final class ControlledEntitlements {
    let started: [XCTestExpectation]
    private var nextIndex = 0
    private var pending: [Int: CheckedContinuation<Bool, Never>] = [:]
    private var earlyResults: [Int: Bool] = [:]

    init(started: [XCTestExpectation]) {
        self.started = started
    }

    func evaluate() async -> Bool {
        let index = nextIndex
        nextIndex += 1
        guard started.indices.contains(index) else {
            XCTFail("Unexpected entitlement evaluation")
            return false
        }
        return await withCheckedContinuation { continuation in
            if let result = earlyResults.removeValue(forKey: index) {
                continuation.resume(returning: result)
            } else {
                pending[index] = continuation
            }
            started[index].fulfill()
        }
    }

    func resolve(_ index: Int, _ value: Bool) {
        if let continuation = pending.removeValue(forKey: index) {
            continuation.resume(returning: value)
        } else {
            earlyResults[index] = value
        }
    }

    func finish() {
        for index in started.indices { resolve(index, false) }
    }
}
