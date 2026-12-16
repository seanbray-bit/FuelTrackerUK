import Foundation
import CoreLocation
import Combine

@MainActor
final class FuelViewModel: ObservableObject {
    @Published var stations: [FuelStation] = []
    @Published var selectedFuelType: FuelType = .unleaded
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var lastRefreshed: Date?
    @Published var searchRadiusMiles: Double = 10

    // Injectable seams make request races and timer ticks deterministic in tests.
    // Production callers continue to use the shared live service and 300-second sleep.
    private let stationLookup: (CLLocation, Double) async throws -> [FuelStation]
    private let sleepFor: (Duration) async throws -> Void
    private let uptime: () -> TimeInterval
    private var automaticRefreshActive = false
    private var automaticRetryAfter: TimeInterval?
    private static let automaticRetryCooldown: TimeInterval = 30
    private var pendingAutomaticReservation: UUID?
    private var refreshTask: Task<Void, Never>?
    private var activeAutomaticRequestID: UUID?
    private var activeLookup: Task<[FuelStation], Error>?
    // An older overlapping lookup must never replace the latest location's result.
    private var latestRequestID = UUID()
    // Identifies the most recent LOCATION EVENT, not the order queued Tasks start.
    private var latestLocationReservationID: UUID?
    // Compare GPS updates with the centre of the most recently attempted lookup,
    // including failed/in-flight requests, so tiny GPS changes don't flood Overpass.
    private(set) var lastRequestedSearchLocation: CLLocation?
    // Only a completed successful response (including zero stations) advances this centre.
    private(set) var lastSuccessfulSearchLocation: CLLocation?
    static let relocationRefreshDistanceMetres: CLLocationDistance = 2_000

    // Reserve the search centre synchronously before a Task is scheduled:
    // two GPS callbacks arriving in one UI cycle should not queue duplicate lookups.
    func reserveLocationRefreshIfNeeded(for location: CLLocation) -> UUID? {
        guard automaticRefreshActive else { return nil }
        if let previous = lastRequestedSearchLocation,
           location.distance(from: previous) < Self.relocationRefreshDistanceMetres {
            guard let retryAfter = automaticRetryAfter,
                  uptime() >= retryAfter else { return nil }
        }
        automaticRetryAfter = nil
        let reservationID = UUID()
        latestLocationReservationID = reservationID
        pendingAutomaticReservation = reservationID
        lastRequestedSearchLocation = location
        // Invalidate a running lookup immediately; the newest Task might start later.
        latestRequestID = UUID()
        activeLookup?.cancel()
        // Mark the old results stale immediately, even before the queued Task starts.
        isLoading = true
        errorMessage = nil
        return reservationID
    }

    init(
        stationLookup: @escaping (CLLocation, Double) async throws -> [FuelStation] = { location, radius in
            try await FuelAPIService.shared.fetchStations(near: location, radiusMetres: radius)
        },
        sleepFor: @escaping (Duration) async throws -> Void = { duration in
            try await Task<Never, Never>.sleep(for: duration)
        },
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.stationLookup = stationLookup
        self.sleepFor = sleepFor
        self.uptime = uptime
    }

    var searchRadiusMetres: Double {
        searchRadiusMiles * 1609.344
    }

    // Consistent list, map and detail paywall policy; rank counts priced stations.
    // Missing rank fails closed for a station that has a reported price.
    func canViewReportedPrice(for station: FuelStation, pricedRank: Int?, isSubscribed: Bool) -> Bool {
        guard station.price(for: selectedFuelType) != nil else { return true }
        return isSubscribed || (pricedRank.map { $0 <= 3 } ?? false)
    }

    // MARK: - Sorted stations (reported prices first, then unpriced locations)

    func sortedStations(from location: CLLocation?) -> [FuelStation] {
        stations.sorted { a, b in
            let priceA = a.price(for: selectedFuelType)?.pricePerLitre
            let priceB = b.price(for: selectedFuelType)?.pricePerLitre

            // An unavailable price is not a reason to hide a real station.
            if let priceA, let priceB, priceA != priceB { return priceA < priceB }
            if priceA != nil && priceB == nil { return true }
            if priceA == nil && priceB != nil { return false }

            // Order equally priced and unpriced stations consistently.
            if let location {
                let distanceA = a.distanceValue(from: location)
                let distanceB = b.distanceValue(from: location)
                if distanceA != distanceB { return distanceA < distanceB }
            }
            let nameOrder = a.name.localizedCaseInsensitiveCompare(b.name)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return a.id < b.id
        }
    }

    // MARK: - Fetch stations

    func invalidateLocationSearch() {
        latestRequestID = UUID()
        latestLocationReservationID = nil
        pendingAutomaticReservation = nil
        activeAutomaticRequestID = nil
        lastRequestedSearchLocation = nil
        lastSuccessfulSearchLocation = nil
        automaticRetryAfter = nil
        activeLookup?.cancel()
        activeLookup = nil
        stations = []
        lastRefreshed = nil
        errorMessage = nil
        isLoading = false
    }

    // Production callers provide the manager; nil retains the injected lookup test seam.
    func fetchStations(near location: CLLocation, locationReservationID: UUID? = nil, locationManager: LocationManager? = nil, automatic: Bool = false) async {
        let isAutomatic = automatic || locationReservationID != nil
        guard !isAutomatic || automaticRefreshActive else { return }
        // Reject superseded reservations before any state changes.
        if let locationReservationID {
            guard locationReservationID == latestLocationReservationID else { return }
        }
        let searchLocation: CLLocation
        if let locationManager {
            guard let currentLocation = locationManager.lookupLocation else {
                if locationReservationID != nil { invalidateLocationSearch() }
                return
            }
            // Manual tasks may have been queued before permission changed.
            searchLocation = currentLocation
        } else {
            searchLocation = location
        }
        let lookupEpoch = locationManager?.lookupEpoch
        // An unreserved periodic refresh must not supersede a pending GPS
        // event or an active lookup (including an explicit manual refresh).
        if isAutomatic && locationReservationID == nil {
            guard pendingAutomaticReservation == nil, activeLookup == nil, !isLoading else { return }
            if let previous = lastRequestedSearchLocation,
               searchLocation.distance(from: previous) < Self.relocationRefreshDistanceMetres,
               let retryAfter = automaticRetryAfter,
               uptime() < retryAfter {
                return
            }
        }
        // Reject an older queued location event BEFORE it can change state.
        guard !Task.isCancelled else {
            if let locationReservationID, locationReservationID == latestLocationReservationID {
                latestLocationReservationID = nil
                pendingAutomaticReservation = nil
                activeAutomaticRequestID = nil
                activeLookup?.cancel()
                activeLookup = nil
                // Keep the reserved centre and bound retries for a cancelled queued search.
                automaticRetryAfter = uptime() + Self.automaticRetryCooldown
                isLoading = false
                errorMessage = "The latest station search was interrupted. Retry to load current results."
            }
            return
        }
        if let locationReservationID {
            guard locationReservationID == latestLocationReservationID else { return }
        } else {
            // Manual refreshes take precedence; periodic refreshes were admitted only while idle.
            latestLocationReservationID = nil
            pendingAutomaticReservation = nil
        }
        lastRequestedSearchLocation = searchLocation
        automaticRetryAfter = nil

        // Calls may overlap when a location change, manual refresh and timer coincide.
        // Snapshot the radius and only publish results from the newest request.
        let requestID = UUID()
        latestRequestID = requestID
        activeAutomaticRequestID = isAutomatic ? requestID : nil
        let radiusMetres = searchRadiusMetres
        activeLookup?.cancel()
        isLoading = true
        errorMessage = nil
        // Only the current request may complete or mark its results incomplete.
        // A cancelled latest request must not look like a successful search.
        var completed = false
        defer {
            if latestRequestID == requestID {
                if let locationManager,
                   locationManager.lookupLocation == nil || locationManager.lookupEpoch != lookupEpoch {
                    invalidateLocationSearch()
                } else {
                    if pendingAutomaticReservation == locationReservationID {
                        pendingAutomaticReservation = nil
                    }
                    if !completed {
                        // Keep the attempted centre for either kind of current cancellation.
                        // A later automatic event can retry after the same cooldown as a failure.
                        automaticRetryAfter = uptime() + Self.automaticRetryCooldown
                        errorMessage = "The latest station search was interrupted. Retry to load current results."
                    }
                    isLoading = false
                    activeAutomaticRequestID = nil
                    activeLookup = nil
                }
            }
        }

        do {
            let lookup = Task { [stationLookup] in
                try Task.checkCancellation()
                guard self.latestRequestID == requestID,
                      !isAutomatic || self.automaticRefreshActive else { throw CancellationError() }
                if let locationReservationID, self.pendingAutomaticReservation == locationReservationID {
                    self.pendingAutomaticReservation = nil
                }
                if let locationManager {
                    guard locationManager.lookupLocation != nil,
                          locationManager.lookupEpoch == lookupEpoch else { throw CancellationError() }
                }
                return try await stationLookup(searchLocation, radiusMetres)
            }
            activeLookup = lookup
            let results = try await withTaskCancellationHandler {
                try await lookup.value
            } onCancel: {
                lookup.cancel()
            }
            guard latestRequestID == requestID, !Task.isCancelled else { return }
            if let locationManager {
                guard locationManager.lookupLocation != nil,
                      locationManager.lookupEpoch == lookupEpoch else { return }
            }

            // A successful empty response is still the latest station list.
            // Clear results from the previous location/radius rather than
            // displaying stations that are no longer in range.
            stations = results
            lastSuccessfulSearchLocation = searchLocation
            lastRefreshed = Date()
            completed = true

        } catch is CancellationError {
            // The defer marks only a still-current request as interrupted.
        } catch let error as URLError where error.code == .cancelled {
            // URLSession can express cancellation as URLError.cancelled.
        } catch {
            guard latestRequestID == requestID, !Task.isCancelled else { return }
            if let locationManager {
                guard locationManager.lookupLocation != nil,
                      locationManager.lookupEpoch == lookupEpoch else { return }
            }
            errorMessage = error.localizedDescription
            // Either kind of failed lookup can recover on a later automatic event.
            // Explicit manual retries remain unrestricted by this deadline.
            automaticRetryAfter = uptime() + Self.automaticRetryCooldown
            completed = true
        }
    }

    // MARK: - Auto-refresh (every 5 minutes)

    // Activate the event-driven state machine without starting a periodic timer.
    // Regression fixtures use synthetic events and never need a LocationManager.
    func activateAutomaticRefresh() {
        automaticRefreshActive = true
    }

    func startAutoRefresh(locationManager: LocationManager) {
        activateAutomaticRefresh()
        refreshTask?.cancel()
        refreshTask = Task { [weak self, weak locationManager, sleepFor] in
            while !Task.isCancelled {
                // Sleep throws when cancelled; never swallow it and fetch once more.
                do {
                    try await sleepFor(.seconds(300))
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                guard let self, let locationManager else { break }
                if let location = locationManager.lookupLocation {
                    await self.fetchStations(near: location, locationManager: locationManager, automatic: true)
                }
            }
        }
    }

    func stopAutoRefresh() {
        automaticRefreshActive = false
        if pendingAutomaticReservation != nil || activeAutomaticRequestID == latestRequestID {
            pendingAutomaticReservation = nil
            latestLocationReservationID = nil
            latestRequestID = UUID()
            activeAutomaticRequestID = nil
            activeLookup?.cancel()
            activeLookup = nil
            lastRequestedSearchLocation = nil
            // Stopping invalidates the request before its defer can report interruption.
            // Preserve the last successful results, but mark them as incomplete.
            errorMessage = "The latest station search was interrupted. Retry to load current results."
            isLoading = false
        }
        refreshTask?.cancel()
        refreshTask = nil
    }

    // MARK: - Stats

    var cheapestPrice: String? {
        let sorted = stations.compactMap { $0.price(for: selectedFuelType)?.pricePerLitre }
        guard let cheapest = sorted.min() else { return nil }
        return String(format: "%.1fp", cheapest)
    }

    var averagePrice: String? {
        let prices = stations.compactMap { $0.price(for: selectedFuelType)?.pricePerLitre }
        guard !prices.isEmpty else { return nil }
        let avg = prices.reduce(0, +) / Double(prices.count)
        return String(format: "%.1fp", avg)
    }

    var stationsInStock: Int {
        stations.filter { station in
            station.price(for: selectedFuelType)?.inStock == true
        }.count
    }
}
