import Foundation
import CoreLocation
import Combine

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
              let deadline = fixDeadline,
              ProcessInfo.processInfo.systemUptime < deadline,
              abs(Date().timeIntervalSince(clockSample.wall) - (ProcessInfo.processInfo.systemUptime - clockSample.uptime)) <= 5 else { return nil }
        return userLocation
    }

    private(set) var permissionEpoch = UUID()
    // Changes whenever a previously usable fix becomes invalid, not just on permission changes.
    private(set) var lookupEpoch = UUID()
    private var minimumFixTimestamp: Date?
    private var clockSample = (wall: Date(), uptime: ProcessInfo.processInfo.systemUptime)
    private var fixDeadline: TimeInterval?

    // Reset the wall-clock watermark only when wall and monotonic time diverge.
    @discardableResult
    private func reconcileClock() -> Bool {
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        let divergence = now.timeIntervalSince(clockSample.wall) - (uptime - clockSample.uptime)
        guard abs(divergence) > 5 else { return false }
        clockSample = (now, uptime)
        minimumFixTimestamp = nil
        invalidateFix(at: now)
        if canUseLocation {
            stopUpdating()
            startUpdating()
        }
        return true
    }
    private var expiryTask: Task<Void, Never>?
    private var expiryID = UUID()
    private static let maximumFixAge: TimeInterval = 120

    private func scheduleExpiry(for location: CLLocation) {
        expiryTask?.cancel()
        let id = UUID()
        expiryID = id
        let delay = max(0, Self.maximumFixAge - max(0, Date().timeIntervalSince(location.timestamp)))
        fixDeadline = ProcessInfo.processInfo.systemUptime + delay
        expiryTask = Task { [weak self] in
            do { try await Task<Never, Never>.sleep(for: .seconds(delay)) }
            catch { return }
            guard !Task.isCancelled, let self, self.expiryID == id else { return }
            if self.reconcileClock() { return }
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
        reconcileClock()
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

    private func invalidateFix(at time: Date, advanceWatermark: Bool = true) {
        expiryTask?.cancel()
        expiryTask = nil
        fixDeadline = nil
        expiryID = UUID()
        lookupEpoch = UUID()
        if advanceWatermark {
            minimumFixTimestamp = max(minimumFixTimestamp ?? time, time)
        }
        userLocation = nil
    }

    func requireFreshFix() {
        guard canUseLocation else { return }
        if reconcileClock() { return }
        invalidateFix(at: Date())
        locationError = nil
        stopUpdating()
        startUpdating()
    }

    func retryLocation() {
        guard canUseLocation else { return }
        if reconcileClock() { return }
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
            if self.reconcileClock() { return }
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
            if let current = self.userLocation, location.timestamp <= current.timestamp { return }
            self.scheduleExpiry(for: location)
            self.userLocation = location
            self.locationError = nil
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let failureTime = Date()
        let failureUptime = ProcessInfo.processInfo.systemUptime
        Task { @MainActor in
            guard self.canUseLocation else {
                self.synchronizeAuthorization()
                return
            }
            if self.reconcileClock() { return }
            // A delayed failure must not erase a fix observed after that failure.
            guard abs(Date().timeIntervalSince(failureTime) - (ProcessInfo.processInfo.systemUptime - failureUptime)) <= 5 else { return }
            if let minimum = self.minimumFixTimestamp, failureTime < minimum { return }
            if let current = self.userLocation, current.timestamp > failureTime { return }
            if (error as? CLError)?.code == .locationUnknown {
                // A transient failure is not a permission or explicit reset boundary.
                if self.lookupLocation != nil { return }
                if let previous = self.userLocation {
                    // Preserve the last observation watermark to reject duplicates.
                    let observed = previous.timestamp
                    self.minimumFixTimestamp = max(self.minimumFixTimestamp ?? observed, observed.addingTimeInterval(0.000001))
                    self.invalidateFix(at: failureTime, advanceWatermark: false)
                }
                self.locationError = "Unable to get your location. Try again."
                return
            }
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
