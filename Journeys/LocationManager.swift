//
//  LocationManager.swift
//  Journeys
//
//  Created by Peter Harding on 14/10/2024.
//

import Foundation
import CoreLocation

@MainActor
class LocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    /// Used for authorization and for one-off "Check Location" requests.
    private let locationManager = CLLocationManager()

    /// While tracking, at most one location is recorded per interval.
    /// When the device is stationary, Core Location stops delivering updates, so nothing is recorded.
    static let trackingRecordInterval: TimeInterval = 60

    /// The tracker ignores fixes older than this. The first update after Start Tracker is often
    /// a cached fix from before tracking began (24 s old in a device test).
    static let maxTrackedFixAge: TimeInterval = 10

    /// The tracker records a fix only this far (metres) from the last one it recorded, or twice the
    /// worse of the two fixes' accuracies if that is further. iOS does not reliably report a still
    /// device as stationary: outdoors its fixes drift by a metre or so, indoors by 25 to 36 m with
    /// accuracies of 12 to 20 m (an iPhone at a club, 2026-11-19), which twice the accuracy covers.
    static let minTrackedDistance: CLLocationDistance = 25

    /// How far a fix must be from `lastTracked` to count as movement. On foot, the motion sensors
    /// already say the user is moving, so poor indoor accuracy does not hide a walk across a building.
    static func movementThreshold(from last: CLLocation, to location: CLLocation,
                                  motion: MotionState) -> CLLocationDistance {
        if motion == .onFoot { return minTrackedDistance }
        return max(minTrackedDistance, 2 * max(location.horizontalAccuracy, last.horizontalAccuracy))
    }

    @Published var permissionDenied: Bool = false
    /// The journey new fixes are added to; remembered by id in `UserDefaults` across relaunches.
    @Published private(set) var currentJourney: Journey?
    @Published private(set) var isTracking: Bool = false

    let store: Store
    /// Told about every saved record, so it can upload them; nil in tests that only check recording.
    let syncEngine: SyncEngine?
    /// Tracking started or stopped, or the current journey changed (for the `TripDetector`).
    var onActivityChange: (() -> Void)?
    /// A trip was kept, renamed or discarded, or it ended (its id).
    var onTripSettled: ((UUID) -> Void)?
    /// What the motion sensors say the user is doing, read while tracking.
    private let motion: MotionStateProviding
    private let defaults: UserDefaults
    /// False in unit tests, which hand over fixes themselves.
    private let usesLiveUpdates: Bool

    private var trackingTask: Task<Void, Never>?
    /// Keeps the app running in the background while tracking (shows the location indicator).
    private var backgroundSession: CLBackgroundActivitySession?
    private var lastTracked: CLLocation?
    /// The newest fix seen while tracking, recorded or not: where the phone is.
    private var lastSeen: CLLocation?
    /// Where the last tracking or journey stopped, until the `TripDetector` takes it.
    private var restingPlace: RestingPlace?
    /// Set when one fix has moved past the threshold; the next must too before a record is made,
    /// so a single wild fix (one jumped 160 m and straight back indoors) is not taken for movement.
    private var movementUnconfirmed = false
    /// The last fix recorded, to ignore Core Location handing the same fix over again.
    private var lastRecorded: CLLocation?
    /// Set by a Check Location tap until its fix is recorded: only the first fresh fix is wanted.
    private var awaitingCheckLocation = false
    /// Stops a Check Location that never gets a usable fix, so location updates do not run on.
    private var checkLocationTimeout: Task<Void, Never>?
    static let checkLocationTimeLimit: Duration = .seconds(30)
    /// The newest older-than-fresh fix seen since the tap, recorded if no fresh one arrives in time.
    private var checkLocationFallback: CLLocation?
    private var checkLocationFallbackTask: Task<Void, Never>?
    /// How long to wait for a fresh fix before settling for the fallback (tests shorten it).
    var checkLocationGrace: Duration = .seconds(5)
    /// A fix older than this is not the current location and is never recorded by Check Location.
    static let maxCheckLocationFixAge: TimeInterval = 120

    /// A nil store or motion source means the app's own; tests pass an in-memory store, their own
    /// defaults and a motion source they control.
    init(store: Store? = nil, syncEngine: SyncEngine? = nil, motion: MotionStateProviding? = nil,
         defaults: UserDefaults = .standard, usesLiveUpdates: Bool = true) {
        self.store = store ?? .shared
        self.syncEngine = syncEngine
        self.motion = motion ?? MotionMonitor()
        self.defaults = defaults
        self.usesLiveUpdates = usesLiveUpdates
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBest
        locationManager.requestWhenInUseAuthorization()

        loadCurrentJourney()
    }

    /// Records the current location once, whether or not tracking is running.
    ///
    /// `requestLocation()` was not used: it can answer with a stale cached fix, take 15 s or more to
    /// produce a fresh one, and deliver more than one fix for a single request. Continuous updates give
    /// a fresh fix within a second or two; they stop as soon as it is recorded.
    func requestLocation() {
        startCheckLocation()
        locationManager.startUpdatingLocation()
        checkLocationTimeout?.cancel()
        checkLocationTimeout = Task { [weak self] in
            try? await Task.sleep(for: Self.checkLocationTimeLimit)
            guard !Task.isCancelled else { return }
            self?.finishCheckLocation()
        }
    }

    private func finishCheckLocation() {
        awaitingCheckLocation = false
        checkLocationTimeout?.cancel()
        checkLocationTimeout = nil
        checkLocationFallbackTask?.cancel()
        checkLocationFallbackTask = nil
        checkLocationFallback = nil
        locationManager.stopUpdatingLocation()
    }

    /// Marks a Check Location as asked for, so its fix is recorded (tests call this directly).
    func startCheckLocation() {
        checkLocationFallbackTask?.cancel()
        checkLocationFallbackTask = nil
        checkLocationFallback = nil
        awaitingCheckLocation = true
    }

    /// Records one fix per Check Location tap: the first fresh one (`maxTrackedFixAge`) if it comes,
    /// otherwise, after `checkLocationGrace`, the newest fix seen that is under two minutes old.
    /// Indoors, or in the simulator with a fixed location, iOS may only ever send an older fix.
    private func checkLocationReceived(_ location: CLLocation, now: Date = .now) {
        guard awaitingCheckLocation else { return }
        let age = now.timeIntervalSince(location.timestamp)
        if age <= Self.maxTrackedFixAge {
            finishCheckLocation()
            record(location, source: .checkLocation)
            return
        }
        guard age <= Self.maxCheckLocationFixAge else { return }
        if let fallback = checkLocationFallback, fallback.timestamp >= location.timestamp { return }
        checkLocationFallback = location
        guard checkLocationFallbackTask == nil else { return }
        checkLocationFallbackTask = Task { [weak self, checkLocationGrace] in
            try? await Task.sleep(for: checkLocationGrace)
            guard !Task.isCancelled, let self, self.awaitingCheckLocation,
                  let fallback = self.checkLocationFallback,
                  Date.now.timeIntervalSince(fallback.timestamp) <= Self.maxCheckLocationFixAge else { return }
            self.finishCheckLocation()
            self.record(fallback, source: .checkLocation)
        }
    }

    /// Starts recording the location while the device is moving, including in the background.
    func startTracking() {
        guard !isTracking else { return }
        isTracking = true
        defaults.set(true, forKey: Self.wasTrackingKey)
        lastTracked = nil
        lastSeen = nil
        movementUnconfirmed = false
        motion.start()
        defer { onActivityChange?() }
        guard usesLiveUpdates else { return }
        backgroundSession = CLBackgroundActivitySession()
        trackingTask = Task { [weak self] in
            do {
                for try await update in CLLocationUpdate.liveUpdates(.default) {
                    guard let self, !Task.isCancelled else { return }
                    self.handle(update)
                }
            } catch {
                print("Location updates ended with error: \(error.localizedDescription)")
            }
        }
    }

    /// Tracks on from a trip already under way: `first` is recorded, and the next record is due
    /// a `trackingRecordInterval` after it.
    func continueTracking(from first: CLLocation, latest: CLLocation) {
        lastTracked = first
        lastSeen = latest
        record(first, source: .tracker)
    }

    /// Set while tracking, so tracking can carry on if iOS terminated the app meanwhile.
    static let wasTrackingKey = "wasTracking"

    func resumeTrackingIfInterrupted() {
        if defaults.bool(forKey: Self.wasTrackingKey) { startTracking() }
    }

    func forgetInterruptedTracking() {
        defaults.removeObject(forKey: Self.wasTrackingKey)
    }

    func stopTracking() {
        noteRestingPlace()
        defaults.set(false, forKey: Self.wasTrackingKey)
        trackingTask?.cancel()
        trackingTask = nil
        backgroundSession?.invalidate()
        backgroundSession = nil
        motion.stop()
        isTracking = false
        lastTracked = nil
        lastSeen = nil
        onActivityChange?()
    }

    /// Notes where the phone is and since when, from the tracker or else the journey's last waypoint.
    /// Called again as a journey ends, once there is nothing left to go by, it keeps the first note.
    func noteRestingPlace() {
        let lastWaypoint = currentJourney.flatMap { store.waypoints(of: $0).last?.location }
        guard let place = lastSeen ?? lastWaypoint else { return }
        restingPlace = RestingPlace(place, since: (lastTracked ?? lastWaypoint ?? place).timestamp)
    }

    func takeRestingPlace() -> RestingPlace? {
        defer { restingPlace = nil }
        return restingPlace
    }

    private func handle(_ update: CLLocationUpdate) {
        if update.authorizationDenied || update.authorizationDeniedGlobally || update.authorizationRestricted {
            permissionDenied = true
            return
        }
        endJourneyIfOvernight()
        guard isTracking, let location = update.location, !update.stationary else { return }
        trackerReceived(location)
    }

    /// Records a fix delivered while tracking: at most once per `trackingRecordInterval`, never while
    /// the motion sensors say the user is stationary, only after moving past `movementThreshold`,
    /// confirmed by the next fix, and never a stale cached fix. `now` is injectable for tests.
    func trackerReceived(_ location: CLLocation, now: Date = .now) {
        guard now.timeIntervalSince(location.timestamp) <= Self.maxTrackedFixAge else { return }
        lastSeen = location
        if let lastTracked {
            guard location.timestamp.timeIntervalSince(lastTracked.timestamp) >= Self.trackingRecordInterval
            else { return }
            let threshold = Self.movementThreshold(from: lastTracked, to: location, motion: motion.state)
            guard motion.state != .stationary, location.distance(from: lastTracked) >= threshold else {
                movementUnconfirmed = false
                return
            }
            guard movementUnconfirmed else {
                movementUnconfirmed = true
                return
            }
        }
        movementUnconfirmed = false
        lastTracked = location
        record(location, source: .tracker)
    }

    /// Saves a fix to the current journey (or with no journey); the sync engine uploads it later.
    /// Core Location can deliver the same cached fix more than once; repeats are ignored.
    private func record(_ location: CLLocation, source: Waypoint.Source) {
        if let lastRecorded, location.isSameFix(as: lastRecorded) {
            return
        }
        lastRecorded = location
        let waypoint = store.addWaypoint(location, source: source, journey: currentJourney)
        if waypoint.journey != nil {
            syncEngine?.recordSaved()
        }
    }

    // MARK: - CLLocationManagerDelegate
    // The delegate is called on the main thread because the manager was created there.

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        MainActor.assumeIsolated {
            permissionDenied = status == .denied || status == .restricted
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        MainActor.assumeIsolated {
            checkLocationReceived(location)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        print("Failed to find user's location: \(error.localizedDescription)")
    }

    /// Saves a new journey and makes it the current journey at once, online or not;
    /// the sync engine uploads it later.
    func createJourney(name: String, notes: String) {
        let journey = store.addJourney(name: name, notes: notes, syncState: .pending)
        // The new journey ends the one before.
        if let currentJourney { settle(currentJourney) }
        setCurrentJourney(journey)
        syncEngine?.recordSaved()
    }

    // MARK: - Current journey

    static let currentJourneyIDKey = "currentJourneyID"
    /// Where versions before 1.2.0 kept the whole current journey, as JSON.
    static let legacyCurrentJourneyKey = "currentJourney"

    func setCurrentJourney(_ journey: Journey?) {
        currentJourney = journey
        defaults.set(journey?.id.uuidString, forKey: Self.currentJourneyIDKey)
        onActivityChange?()
    }

    private func loadCurrentJourney() {
        importLegacyCurrentJourney()
        guard let idString = defaults.string(forKey: Self.currentJourneyIDKey),
              let id = UUID(uuidString: idString) else { return }
        currentJourney = store.journey(id: id)
    }

    /// Moves a current journey saved by a version before 1.2.0 into the store.
    /// Its upload state is unknown, so it is pending; the sync endpoint makes re-sending it harmless.
    private func importLegacyCurrentJourney() {
        guard let data = defaults.data(forKey: Self.legacyCurrentJourneyKey) else { return }
        defer { defaults.removeObject(forKey: Self.legacyCurrentJourneyKey) }
        guard let legacy = try? JSONDecoder().decode(JourneyData.self, from: data) else { return }
        let journey = store.journey(id: legacy.id)
            ?? store.addJourney(id: legacy.id, name: legacy.name, notes: legacy.notes, syncState: .pending)
        setCurrentJourney(journey)
    }
}
