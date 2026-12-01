import Foundation
import CoreLocation

@MainActor
final class LocationManager: NSObject, ObservableObject {
    @Published var userLocation: CLLocation?
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published var locationError: String?

    private let manager = CLLocationManager()

    static func isAuthorized(_ status: CLAuthorizationStatus) -> Bool {
        status == .authorizedWhenInUse || status == .authorizedAlways
    }

    var canUseLocation: Bool {
        Self.isAuthorized(authorizationStatus) && Self.isAuthorized(manager.authorizationStatus)
    }

    var lookupLocation: CLLocation? {
        guard canUseLocation, let userLocation,
              Date().timeIntervalSince(userLocation.timestamp) >= -5,
              Date().timeIntervalSince(userLocation.timestamp) < Self.maximumFixAge else { return nil }
        return userLocation
    }

    private(set) var permissionEpoch = UUID()
    // Changes whenever a previously usable fix becomes invalid, not just on permission changes.
    private(set) var lookupEpoch = UUID()
    private var minimumFixTimestamp: Date?
    private var expiryTask: Task<Void, Never>?
    private var expiryID = UUID()
    private static let maximumFixAge: TimeInterval = 120

    private func scheduleExpiry(for location: CLLocation) {
        expiryTask?.cancel()
        let id = UUID()
        expiryID = id
        let delay = max(0, Self.maximumFixAge - Date().timeIntervalSince(location.timestamp))
        expiryTask = Task { [weak self] in
            do { try await Task<Never, Never>.sleep(for: .seconds(delay)) }
            catch { return }
            guard !Task.isCancelled, let self, self.expiryID == id else { return }
            self.invalidateFix(at: Date())
            if self.canUseLocation {
                self.locationError = "Waiting for a current location. Try again."
                self.stopUpdating()
                self.startUpdating()
            }
        }
    }

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 500 // Update every 500m
        synchronizeAuthorization()
    }

    func requestPermission() {
        guard manager.authorizationStatus == .notDetermined else { return }
        manager.requestWhenInUseAuthorization()
    }

    func startUpdating() {
        guard canUseLocation else { return }
        manager.startUpdatingLocation()
    }

    func stopUpdating() {
        manager.stopUpdatingLocation()
    }

    func synchronizeAuthorization() {
        let status = manager.authorizationStatus
        let changed = status != authorizationStatus
        if !Self.isAuthorized(status) {
            stopUpdating()
            if changed {
                permissionEpoch = UUID()
                invalidateFix(at: Date())
            } else if userLocation != nil {
                invalidateFix(at: Date())
            }
            locationError = nil
        } else if changed {
            locationError = nil
        }
        if changed { authorizationStatus = status }
        if canUseLocation { startUpdating() }
    }

    private func invalidateFix(at time: Date) {
        expiryTask?.cancel()
        expiryTask = nil
        expiryID = UUID()
        lookupEpoch = UUID()
        minimumFixTimestamp = max(minimumFixTimestamp ?? time, time)
        userLocation = nil
    }

    func requireFreshFix() {
        guard canUseLocation else { return }
        invalidateFix(at: Date())
        locationError = nil
        stopUpdating()
        startUpdating()
    }

    func retryLocation() {
        guard canUseLocation else { return }
        locationError = nil
        stopUpdating()
        startUpdating()
    }
}

extension LocationManager: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        Task { @MainActor in
            guard self.canUseLocation else { return }
            // Core Location may initially deliver a cached fix or a queued older
            // callback. Accept approximate accuracy, but require valid coordinates
            // and an observation no older than 120 seconds (5s future tolerance).
            guard location.horizontalAccuracy.isFinite, location.horizontalAccuracy >= 0,
                  CLLocationCoordinate2DIsValid(location.coordinate),
                  Date().timeIntervalSince(location.timestamp) >= -5,
                  Date().timeIntervalSince(location.timestamp) < Self.maximumFixAge else {
                if self.userLocation == nil {
                    self.locationError = "Waiting for a current location. Try again."
                }
                return
            }
            if let minimum = self.minimumFixTimestamp, location.timestamp < minimum { return }
            if let current = self.userLocation, location.timestamp < current.timestamp { return }
            self.userLocation = location
            self.scheduleExpiry(for: location)
            self.locationError = nil
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let failureTime = Date()
        Task { @MainActor in
            guard self.canUseLocation else {
                self.synchronizeAuthorization()
                return
            }
            // A delayed failure must not erase a fix observed after that failure.
            if let minimum = self.minimumFixTimestamp, failureTime < minimum { return }
            if let current = self.userLocation, current.timestamp > failureTime { return }
            self.invalidateFix(at: failureTime)
            self.locationError = "Unable to get your location. Try again."
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            self.synchronizeAuthorization()
        }
    }
}
