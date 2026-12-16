import Foundation
import CoreLocation
import XCTest
@testable import FuelRegressionCore

final class FuelRegressionTests: XCTestCase {
    private let centre = CLLocation(latitude: 53.65, longitude: -1.78)

    func testParserRejectsPartialResponse() {
        let data = Data(#"{"elements":[],"remark":"runtime error"}"#.utf8)
        XCTAssertThrowsError(try FuelAPIService.parseOverpassResponse(data: data)) {
            guard case FuelAPIError.incompleteResponse = $0 else {
                XCTFail("Expected incompleteResponse, got \($0)")
                return
            }
        }
    }

    func testParserDeduplicatesWithinTypeAndPreservesSeparateNamespaces() throws {
        let data = Data(#"{"elements":[{"type":"node","id":7,"lat":53.65,"lon":-1.78},{"type":"node","id":7,"lat":53.65,"lon":-1.78},{"type":"way","id":7,"center":{"lat":53.65,"lon":-1.78}}]}"#.utf8)
        let stations = try FuelAPIService.parseOverpassResponse(data: data)
        XCTAssertEqual(stations.map(\.id), ["osm:node:7", "osm:way:7"])
        XCTAssertTrue(stations.allSatisfy { $0.prices.isEmpty })
    }

    func testParserAcceptsEmptyResponse() throws {
        XCTAssertTrue(try FuelAPIService.parseOverpassResponse(data: Data(#"{"elements":[]}"#.utf8)).isEmpty)
    }

    @MainActor
    func testCancelledManualSearchRespectsAutomaticCooldown() async {
        await exerciseCancellationCooldown(automatic: false, error: CancellationError())
    }

    @MainActor
    func testCancelledAutomaticSearchRespectsAutomaticCooldown() async {
        await exerciseCancellationCooldown(automatic: true, error: URLError(.cancelled))
    }

    @MainActor
    private func exerciseCancellationCooldown(automatic: Bool, error: Error) async {
        var clock: TimeInterval = 100
        var calls = 0
        let model = FuelViewModel(stationLookup: { _, _ in
            calls += 1
            if calls == 1 { throw error }
            return []
        }, uptime: { clock })
        // Synthetic events only: no hardware manager, periodic timer or network.
        model.activateAutomaticRefresh()
        defer { model.stopAutoRefresh() }

        await model.fetchStations(near: centre, automatic: automatic)
        XCTAssertEqual(calls, 1)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertNil(model.lastRefreshed)
        XCTAssertFalse(model.isLoading)

        clock = 129
        await model.fetchStations(near: centre, automatic: true)
        XCTAssertEqual(calls, 1, "Same-centre retry must wait")
        clock = 130
        await model.fetchStations(near: centre, automatic: true)
        XCTAssertEqual(calls, 2, "Next eligible event at deadline may retry")
        XCTAssertNil(model.errorMessage)
        XCTAssertNotNil(model.lastRefreshed)
        XCTAssertFalse(model.isLoading)
    }

    @MainActor
    func testManualRetryBypassesAutomaticCooldown() async {
        var calls = 0
        let model = FuelViewModel(stationLookup: { _, _ in
            calls += 1
            if calls == 1 { throw CancellationError() }
            return []
        }, uptime: { 100 })
        await model.fetchStations(near: centre)
        XCTAssertNotNil(model.errorMessage)
        await model.fetchStations(near: centre)
        XCTAssertEqual(calls, 2)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testQueuedReservationCancellationAllowsRetryAtDeadline() async throws {
        var clock: TimeInterval = 100
        var calls = 0
        let model = FuelViewModel(stationLookup: { _, _ in
            calls += 1
            return []
        }, uptime: { clock })
        model.activateAutomaticRefresh()
        defer { model.stopAutoRefresh() }
        let reservation = try XCTUnwrap(model.reserveLocationRefreshIfNeeded(for: centre))
        let task = Task { @MainActor in
            await model.fetchStations(near: self.centre, locationReservationID: reservation)
        }
        task.cancel()
        await task.value
        XCTAssertEqual(calls, 0)
        XCTAssertFalse(model.isLoading)
        XCTAssertNotNil(model.errorMessage)
        clock = 129
        XCTAssertNil(model.reserveLocationRefreshIfNeeded(for: centre))
        clock = 130
        let retry = try XCTUnwrap(model.reserveLocationRefreshIfNeeded(for: centre))
        await model.fetchStations(near: centre, locationReservationID: retry)
        XCTAssertEqual(calls, 1)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testStoppingSyntheticRefreshRejectsFurtherAutomaticEvents() async {
        var calls = 0
        let model = FuelViewModel(stationLookup: { _, _ in
            calls += 1
            return []
        }, sleepFor: { _ in XCTFail("Synthetic activation must not start a timer") })
        model.activateAutomaticRefresh()
        XCTAssertNotNil(model.reserveLocationRefreshIfNeeded(for: centre))
        model.stopAutoRefresh()
        XCTAssertFalse(model.isLoading)
        XCTAssertNil(model.reserveLocationRefreshIfNeeded(for: centre))
        await model.fetchStations(near: centre, automatic: true)
        XCTAssertEqual(calls, 0)
    }

    @MainActor
    func testPriceRankFailsClosedAndUnpricedStationRemainsVisible() {
        let now = Date(timeIntervalSince1970: 0)
        let priced = FuelStation(id: "priced", name: "Fixture", brand: "Fixture",
            address: "", postcode: "", latitude: 53.65, longitude: -1.78,
            prices: [FuelPrice(fuelType: .unleaded, pricePerLitre: 140,
                               inStock: nil, lastUpdated: now)], lastUpdated: now)
        let model = FuelViewModel(stationLookup: { _, _ in [] })
        XCTAssertTrue(model.canViewReportedPrice(for: priced, pricedRank: 3, isSubscribed: false))
        XCTAssertFalse(model.canViewReportedPrice(for: priced, pricedRank: 4, isSubscribed: false))
        XCTAssertFalse(model.canViewReportedPrice(for: priced, pricedRank: nil, isSubscribed: false))
        XCTAssertTrue(model.canViewReportedPrice(for: priced, pricedRank: 4, isSubscribed: true))
        model.selectedFuelType = .diesel
        XCTAssertTrue(model.canViewReportedPrice(for: priced, pricedRank: nil, isSubscribed: false))
    }

    @MainActor
    func testStoppedQueuedSearchPreservesResultsAndRecoversImmediately() async throws {
        let previous = stationFixture("previous")
        let replacement = stationFixture("replacement")
        var calls = 0
        let model = FuelViewModel(stationLookup: { _, _ in
            calls += 1
            return calls == 1 ? [previous] : [replacement]
        }, uptime: { 100 })
        await model.fetchStations(near: centre)
        let timestamp = try XCTUnwrap(model.lastRefreshed)
        let destination = CLLocation(latitude: 53.70, longitude: -1.78)
        model.activateAutomaticRefresh()
        defer { model.stopAutoRefresh() }
        let reservation = try XCTUnwrap(model.reserveLocationRefreshIfNeeded(for: destination))
        XCTAssertTrue(model.isLoading)
        model.stopAutoRefresh()
        XCTAssertEqual(model.stations.map(\.id), [previous.id])
        XCTAssertEqual(model.lastRefreshed, timestamp)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.errorMessage, interruptedMessage)

        model.activateAutomaticRefresh()
        await model.fetchStations(near: destination, locationReservationID: reservation)
        XCTAssertEqual(calls, 1, "Stopped reservation must not restart after activation")
        XCTAssertEqual(model.errorMessage, interruptedMessage)
        let retry = try XCTUnwrap(model.reserveLocationRefreshIfNeeded(for: destination))
        await model.fetchStations(near: destination, locationReservationID: retry)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(model.stations.map(\.id), [replacement.id])
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isLoading)
    }

    @MainActor
    func testStoppedInFlightSearchCannotPublishLateResults() async throws {
        let previous = stationFixture("previous")
        let late = stationFixture("late")
        let replacement = stationFixture("replacement")
        let suspended = SuspendedStationLookup(started: expectation(description: "Automatic lookup suspended"))
        var calls = 0
        let model = FuelViewModel(stationLookup: { _, _ in
            calls += 1
            if calls == 1 { return [previous] }
            if calls == 2 { return await suspended.evaluate() }
            return [replacement]
        })
        await model.fetchStations(near: centre)
        let timestamp = try XCTUnwrap(model.lastRefreshed)
        let destination = CLLocation(latitude: 53.70, longitude: -1.78)
        model.activateAutomaticRefresh()
        defer { model.stopAutoRefresh(); suspended.resolve([late]) }
        let reservation = try XCTUnwrap(model.reserveLocationRefreshIfNeeded(for: destination))
        let task = Task { await model.fetchStations(near: destination, locationReservationID: reservation) }
        await fulfillment(of: [suspended.started], timeout: 5)
        model.stopAutoRefresh()
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.errorMessage, interruptedMessage)
        XCTAssertEqual(model.stations.map(\.id), [previous.id])
        XCTAssertEqual(model.lastRefreshed, timestamp)

        // A deliberately cancellation-insensitive lookup returns after stop.
        suspended.resolve([late])
        await task.value
        XCTAssertEqual(model.stations.map(\.id), [previous.id])
        XCTAssertEqual(model.lastRefreshed, timestamp)
        XCTAssertEqual(model.errorMessage, interruptedMessage)
        XCTAssertFalse(model.isLoading)

        model.activateAutomaticRefresh()
        let retry = try XCTUnwrap(model.reserveLocationRefreshIfNeeded(for: destination))
        await model.fetchStations(near: destination, locationReservationID: retry)
        XCTAssertEqual(model.stations.map(\.id), [replacement.id])
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isLoading)
    }

    @MainActor
    func testStoppingIdleRefreshDoesNotInventInterruption() async {
        let previous = stationFixture("previous")
        let model = FuelViewModel(stationLookup: { _, _ in [previous] })
        await model.fetchStations(near: centre)
        let timestamp = model.lastRefreshed
        model.activateAutomaticRefresh()
        model.stopAutoRefresh()
        XCTAssertEqual(model.stations.map(\.id), [previous.id])
        XCTAssertEqual(model.lastRefreshed, timestamp)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isLoading)
    }

    @MainActor
    func testStoppingAutomaticRefreshDoesNotCancelCurrentManualLookup() async {
        let replacement = stationFixture("manual")
        let suspended = SuspendedStationLookup(started: expectation(description: "Manual lookup suspended"))
        let model = FuelViewModel(stationLookup: { _, _ in await suspended.evaluate() })
        let location = centre
        model.activateAutomaticRefresh()
        defer { suspended.resolve([replacement]); model.stopAutoRefresh() }
        let task = Task { await model.fetchStations(near: location) }
        await fulfillment(of: [suspended.started], timeout: 5)
        model.stopAutoRefresh()
        XCTAssertTrue(model.isLoading)
        XCTAssertNil(model.errorMessage)
        suspended.resolve([replacement])
        await task.value
        XCTAssertEqual(model.stations.map(\.id), [replacement.id])
        XCTAssertNotNil(model.lastRefreshed)
        XCTAssertFalse(model.isLoading)
        XCTAssertNil(model.errorMessage)
    }

    private var interruptedMessage: String {
        "The latest station search was interrupted. Retry to load current results."
    }

    private func stationFixture(_ id: String) -> FuelStation {
        FuelStation(id: id, name: id, brand: "Fixture", address: "", postcode: "",
                    latitude: 53.65, longitude: -1.78, prices: [],
                    lastUpdated: Date(timeIntervalSince1970: 0))
    }
}


// One-shot synthetic lookup, intentionally insensitive to cancellation.
// An early resolution is retained so a timeout cannot strand a continuation.
@MainActor
private final class SuspendedStationLookup {
    let started: XCTestExpectation
    private var pending: CheckedContinuation<[FuelStation], Never>?
    private var resolved: [FuelStation]?

    init(started: XCTestExpectation) { self.started = started }

    func evaluate() async -> [FuelStation] {
        await withCheckedContinuation { continuation in
            if let resolved {
                continuation.resume(returning: resolved)
            } else {
                pending = continuation
            }
            started.fulfill()
        }
    }

    func resolve(_ stations: [FuelStation]) {
        guard resolved == nil else { return }
        resolved = stations
        if let pending {
            self.pending = nil
            pending.resume(returning: stations)
        }
    }
}
