//
//  TripDetector.swift
//  Journeys
//
//  Starts a journey by itself when the phone sets off after a stop, and asks the user about it.
//

import CoreLocation

/// While nothing is being recorded and there is no current journey, iOS watches the place where the
/// phone stopped. When it leaves after a stop of `TripRules.minimumStop`, the detector follows the
/// location for up to `checkLimit` to make sure it is really moving (a geofence can also fire on
/// drift), then starts a journey with the tracker and prompts to keep, rename or discard it.
@MainActor
final class TripDetector: ObservableObject {
    static let enabledKey = "detectTrips"
    static let restingPlaceKey = "restingPlace"
    /// How long to look for real movement after a departure before going back to waiting.
    static let checkLimit: TimeInterval = 3 * 60
    /// Fixes worse than this (metres) say too little about movement.
    static let worstAccuracy: CLLocationDistance = 100

    @Published private(set) var isEnabled: Bool
    @Published private(set) var isAuthorized: Bool

    /// Detection is on, permitted, and waiting for the phone to set off.
    var isWaiting: Bool { isEnabled && isAuthorized && isIdle }

    private let locationManager: LocationManager
    private let departures: DepartureMonitoring
    private let motion: MotionStateProviding
    private let prompter: TripPrompting
    private let defaults: UserDefaults
    private let minimumStop: TimeInterval
    /// False in unit tests, which hand over fixes themselves.
    private let usesLiveUpdates: Bool

    private var restingPlace: RestingPlace? {
        didSet { defaults.set(restingPlace.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.restingPlaceKey) }
    }

    /// A departure being checked for real movement.
    private struct Check {
        let startedAt: Date
        var first: CLLocation?
        var latest: CLLocation?
        /// One fix has shown movement; the next must too.
        var isUnconfirmed = false
    }
    private var check: Check?
    private var updatesTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var backgroundSession: CLBackgroundActivitySession?

    private var isIdle: Bool { !locationManager.isTracking && locationManager.currentJourney == nil }

    init(locationManager: LocationManager, departures: DepartureMonitoring, motion: MotionStateProviding,
         prompter: TripPrompting, defaults: UserDefaults = .standard,
         minimumStop: TimeInterval = TripRules.minimumStop, usesLiveUpdates: Bool = true) {
        self.locationManager = locationManager
        self.departures = departures
        self.motion = motion
        self.prompter = prompter
        self.defaults = defaults
        self.minimumStop = minimumStop
        self.usesLiveUpdates = usesLiveUpdates
        isEnabled = defaults.bool(forKey: Self.enabledKey)
        isAuthorized = departures.isAuthorized
        restingPlace = defaults.data(forKey: Self.restingPlaceKey)
            .flatMap { try? JSONDecoder().decode(RestingPlace.self, from: $0) }

        departures.onDeparture = { [weak self] in self?.departed() }
        departures.onSignificantMove = { [weak self] in self?.movedSignificantly(to: $0) }
        departures.onAuthorizationChange = { [weak self] in self?.authorizationChanged() }
        locationManager.onActivityChange = { [weak self] in self?.activityChanged() }
        locationManager.onTripSettled = { [weak self] in self?.prompter.withdraw(journeyID: $0) }
        prompter.onAnswer = { [weak self] in self?.answered($0, journeyID: $1) }
    }

    /// Picks up where the app left off. Called at every launch, including when iOS relaunches the
    /// app in the background, and must run at once for the location sessions to resume.
    func resume(now: Date = .now) {
        locationManager.endJourneyIfOvernight(now: now)
        guard isEnabled else {
            locationManager.forgetInterruptedTracking()
            return
        }
        departures.start()
        locationManager.resumeTrackingIfInterrupted()
        activityChanged()
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: Self.enabledKey)
        if enabled {
            // Location first: detection works without notifications, as the main screen asks too.
            departures.requestAuthorization()
            Task { await prompter.requestAuthorization() }
            departures.start()
            activityChanged()
        } else {
            cancelCheck()
            departures.stop()
            restingPlace = nil
        }
    }

    // MARK: - Waiting

    private func authorizationChanged() {
        isAuthorized = departures.isAuthorized
        guard isEnabled, isAuthorized else { return }
        departures.start()
        activityChanged()
    }

    /// Tracking started or stopped, or the current journey changed.
    private func activityChanged() {
        guard isEnabled else { return }
        objectWillChange.send()
        if locationManager.isTracking {
            cancelCheck()
            departures.stopWatching()
            restingPlace = nil
            return
        }
        if locationManager.currentJourney != nil { cancelCheck() }
        guard check == nil else { return }
        if let stopped = locationManager.takeRestingPlace() {
            restingPlace = stopped
        } else if restingPlace == nil, let here = departures.currentLocation {
            restingPlace = RestingPlace(here, since: .now)
        }
        // The phone may have left already, for example if the journey ended overnight but iOS only
        // ran the app again on the way to work.
        watchRestingPlace(reportIfOutside: true)
    }

    private func watchRestingPlace(reportIfOutside: Bool) {
        guard let restingPlace else { return }
        departures.watch(restingPlace.location, reportIfOutside: reportIfOutside)
    }

    private func rest(at location: CLLocation, since: Date) {
        restingPlace = RestingPlace(location, since: since)
        watchRestingPlace(reportIfOutside: false)
    }

    /// The backstop for the geofence, and the first location after detection is switched on.
    func movedSignificantly(to location: CLLocation, now: Date = .now) {
        guard isEnabled else { return }
        locationManager.endJourneyIfOvernight(now: now)
        guard !locationManager.isTracking, now.timeIntervalSince(location.timestamp) < 60 else { return }
        guard let restingPlace else {
            rest(at: location, since: now)
            return
        }
        if location.distance(from: restingPlace.location) > TripRules.departureRadius + location.horizontalAccuracy {
            departed(now: now, at: location)
        }
    }

    /// The phone left its resting place.
    func departed(now: Date = .now, at location: CLLocation? = nil) {
        guard isEnabled else { return }
        locationManager.endJourneyIfOvernight(now: now)
        guard !locationManager.isTracking, check == nil, let restingPlace else { return }
        guard isIdle, now.timeIntervalSince(restingPlace.since) >= minimumStop else {
            // On the move already, or a paused journey: wait for the next stop.
            if let here = location ?? departures.currentLocation { rest(at: here, since: now) }
            return
        }
        beginCheck(now: now)
    }

    // MARK: - Checking for real movement

    private func beginCheck(now: Date) {
        check = Check(startedAt: now)
        motion.start()
        guard usesLiveUpdates else { return }
        backgroundSession = CLBackgroundActivitySession()
        updatesTask = Task { [weak self] in
            do {
                for try await update in CLLocationUpdate.liveUpdates(.default) {
                    guard let self, !Task.isCancelled else { return }
                    if let location = update.location { self.checkReceived(location) }
                }
            } catch {
                print("Location updates ended with error: \(error.localizedDescription)")
            }
        }
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.checkLimit))
            guard !Task.isCancelled else { return }
            self?.giveUpCheck()
        }
    }

    /// A fix while checking a departure. A trip has started once two fixes in a row are outside the
    /// resting place and have moved on from the first fix, by the tracker's own rule for movement.
    func checkReceived(_ location: CLLocation, now: Date = .now) {
        guard var current = check, let restingPlace else { return }
        if now.timeIntervalSince(current.startedAt) >= Self.checkLimit {
            giveUpCheck()
            return
        }
        guard now.timeIntervalSince(location.timestamp) <= LocationManager.maxTrackedFixAge,
              location.horizontalAccuracy >= 0, location.horizontalAccuracy <= Self.worstAccuracy else { return }
        current.latest = location
        defer { if check != nil { check = current } }
        guard let first = current.first else {
            current.first = location
            return
        }
        let threshold = LocationManager.movementThreshold(from: first, to: location, motion: motion.state)
        let isMoving = motion.state != .stationary && location.distance(from: first) >= threshold
            && location.distance(from: restingPlace.location) >= TripRules.departureRadius
        guard isMoving else {
            current.isUnconfirmed = false
            return
        }
        guard current.isUnconfirmed else {
            current.isUnconfirmed = true
            return
        }
        // Starting the tracker ends the check, through `activityChanged`.
        let journey = locationManager.startTrip(from: first, latest: location)
        prompter.prompt(journeyID: journey.id, name: journey.name)
    }

    /// No real movement: wait again, here if the phone did leave, otherwise where it was.
    private func giveUpCheck() {
        guard let ended = check, let place = restingPlace else { return }
        cancelCheck()
        if let first = ended.first, let latest = ended.latest,
           latest.distance(from: place.location) > TripRules.departureRadius {
            rest(at: latest, since: first.timestamp)
        } else {
            watchRestingPlace(reportIfOutside: false)
        }
    }

    private func cancelCheck() {
        guard check != nil else { return }
        check = nil
        updatesTask?.cancel()
        updatesTask = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        backgroundSession?.invalidate()
        backgroundSession = nil
        if !locationManager.isTracking { motion.stop() }
    }

    // MARK: - Answers

    private func answered(_ answer: TripAnswer, journeyID: UUID) {
        switch answer {
        case .keep: locationManager.keepTrip(id: journeyID)
        case .rename(let name): locationManager.renameTrip(id: journeyID, to: name)
        case .discard: locationManager.discardTrip(id: journeyID)
        }
    }
}
