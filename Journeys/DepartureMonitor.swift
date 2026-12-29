//
//  DepartureMonitor.swift
//  Journeys
//
//  Asks iOS to say when the phone leaves a place, even if the app is suspended or was terminated.
//

import CoreLocation

/// A protocol so tests can say when the phone leaves.
@MainActor
protocol DepartureMonitoring: AnyObject {
    /// iOS only wakes the app for a departure with "Always" permission.
    var isAuthorized: Bool { get }
    var currentLocation: CLLocation? { get }
    /// The phone has left the place being watched.
    var onDeparture: (() -> Void)? { get set }
    /// The phone moved some way (about 500 m), whatever is being watched.
    var onSignificantMove: ((CLLocation) -> Void)? { get set }
    var onAuthorizationChange: (() -> Void)? { get set }

    func requestAuthorization()
    /// Starts reporting significant moves; safe to call again.
    func start()
    func stop()
    /// Watches one place, replacing any other. `reportIfOutside` also reports a departure that has
    /// already happened, which iOS otherwise would not.
    func watch(_ place: CLLocation, reportIfOutside: Bool)
    func stopWatching()
}

/// A geofence around the resting place, with the significant-change service as a backstop: both use
/// little power, and both relaunch the app in the background.
@MainActor
final class DepartureMonitor: NSObject, DepartureMonitoring, CLLocationManagerDelegate {
    private static let regionIdentifier = "restingPlace"

    var onDeparture: (() -> Void)?
    var onSignificantMove: ((CLLocation) -> Void)?
    var onAuthorizationChange: (() -> Void)?

    private let manager = CLLocationManager()
    /// Holds "Always" in effect while the app is in the background; iOS 18 wants it recreated at launch.
    private var serviceSession: CLServiceSession?
    private var isStarted = false
    private var reportIfOutside = false

    override init() {
        super.init()
        manager.delegate = self
    }

    var isAuthorized: Bool { manager.authorizationStatus == .authorizedAlways }
    var currentLocation: CLLocation? { manager.location }

    func requestAuthorization() {
        manager.requestAlwaysAuthorization()
    }

    func start() {
        guard isAuthorized, !isStarted else { return }
        isStarted = true
        serviceSession = CLServiceSession(authorization: .always)
        manager.startMonitoringSignificantLocationChanges()
    }

    func stop() {
        isStarted = false
        stopWatching()
        manager.stopMonitoringSignificantLocationChanges()
        serviceSession?.invalidate()
        serviceSession = nil
    }

    func watch(_ place: CLLocation, reportIfOutside: Bool) {
        guard isAuthorized, CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) else { return }
        self.reportIfOutside = reportIfOutside
        let region = CLCircularRegion(center: place.coordinate, radius: TripRules.departureRadius,
                                      identifier: Self.regionIdentifier)
        region.notifyOnEntry = false
        region.notifyOnExit = true
        manager.startMonitoring(for: region)
    }

    func stopWatching() {
        reportIfOutside = false
        for region in manager.monitoredRegions where region.identifier == Self.regionIdentifier {
            manager.stopMonitoring(for: region)
        }
    }

    // MARK: - CLLocationManagerDelegate
    // The delegate is called on the main thread because the manager was created there.

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated { onAuthorizationChange?() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didStartMonitoringFor region: CLRegion) {
        MainActor.assumeIsolated {
            if reportIfOutside { self.manager.requestState(for: region) }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didDetermineState state: CLRegionState,
                                     for region: CLRegion) {
        MainActor.assumeIsolated {
            guard reportIfOutside, state != .unknown else { return }
            reportIfOutside = false
            if state == .outside { onDeparture?() }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        MainActor.assumeIsolated { onDeparture?() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        MainActor.assumeIsolated { onSignificantMove?(location) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?,
                                     withError error: Error) {
        print("Could not watch for a departure: \(error.localizedDescription)")
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        print("Departure monitoring failed: \(error.localizedDescription)")
    }
}
