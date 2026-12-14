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
}
