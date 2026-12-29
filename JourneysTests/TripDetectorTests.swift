//
//  TripDetectorTests.swift
//  JourneysTests
//

import CoreLocation
import XCTest
@testable import Journeys

@MainActor
final class TripDetectorTests: XCTestCase {
    private let store = Store.inMemory()
    private let defaults = makeTestDefaults()
    private let departures = FakeDepartures()
    private let prompter = FakePrompter()
    private let motion = FakeMotion()
    private var manager: LocationManager!
    private var detector: TripDetector!
    /// Noon today, so no test straddles midnight.
    private let start = Calendar.current.startOfDay(for: .now).addingTimeInterval(12 * 3600)

    override func setUp() async throws {
        defaults.set(true, forKey: TripDetector.enabledKey)
        rest(since: start)
        launch()
    }

    private func rest(since: Date) {
        let place = RestingPlace(makeFix(at: since), since: since)
        defaults.set(try? JSONEncoder().encode(place), forKey: TripDetector.restingPlaceKey)
    }

    /// Starts the app, as iOS does for a departure when it was terminated.
    private func launch(now: Date? = nil) {
        manager = makeManager(store: store, motion: motion, defaults: defaults)
        detector = TripDetector(locationManager: manager, departures: departures, motion: motion, prompter: prompter,
                                defaults: defaults, usesLiveUpdates: false)
        detector.resume(now: now ?? start)
    }

    private func fix(metresNorth: Double, at time: Date) -> CLLocation {
        makeFix(latitude: -33.8688 + metresNorth / 111_320, at: time)
    }

    /// Sets off at `time`, walking 1.5 m/s from `metres` north of the resting place.
    private func setOff(at time: Date, from metres: Double = 150, seconds: Int = 40) {
        detector.departed(now: time)
        for second in 0...seconds {
            let now = time.addingTimeInterval(Double(second))
            detector.checkReceived(fix(metresNorth: metres + 1.5 * Double(second), at: now), now: now)
        }
    }

    private func later(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    // MARK: - Starting

    func testSettingOffAfterAStopStartsATripAndAsks() throws {
        XCTAssertNotNil(departures.watched)
        XCTAssertTrue(detector.isWaiting)

        setOff(at: later(20))

        let journey = try XCTUnwrap(manager.currentJourney)
        XCTAssertTrue(journey.name.hasSuffix(" - New Trip"), journey.name)
        XCTAssertTrue(journey.awaitingAnswer)
        XCTAssertTrue(manager.isTracking)
        XCTAssertEqual(journey.createdAt, later(20), "Dated from the first fix, not from when it was confirmed")
        XCTAssertEqual(store.waypoints(of: journey).map(\.recordedAt), [later(20)])
        XCTAssertEqual(prompter.prompts.map(\.id), [journey.id])
        XCTAssertNil(departures.watched)
    }

    func testMovingOnAfterAShortStopStartsNothing() {
        departures.currentLocation = fix(metresNorth: 150, at: later(5))

        setOff(at: later(5))

        XCTAssertNil(manager.currentJourney)
        XCTAssertEqual(departures.watched?.coordinate.latitude, departures.currentLocation?.coordinate.latitude,
                       "The next stop is timed from here")
    }

    func testNothingStartsWhileAJourneyIsCurrent() {
        manager.createJourney(name: "Paused", notes: "")

        setOff(at: later(20))

        XCTAssertEqual(manager.currentJourney?.name, "Paused")
        XCTAssertTrue(prompter.prompts.isEmpty)
    }

    func testNothingStartsWhenSwitchedOff() {
        detector.setEnabled(false)

        setOff(at: later(20))

        XCTAssertNil(manager.currentJourney)
        XCTAssertFalse(departures.isStarted)
    }

    /// The geofence can fire on drift: fixes near the resting place are not a trip.
    func testAFalseDepartureStartsNothingAndWaitsAgain() {
        setOff(at: later(20), from: 0, seconds: 40)
        XCTAssertNil(manager.currentJourney)

        let end = later(20).addingTimeInterval(TripDetector.checkLimit)
        detector.checkReceived(fix(metresNorth: 0, at: end), now: end)
        XCTAssertFalse(motion.isRunning)

        setOff(at: later(30))
        XCTAssertNotNil(manager.currentJourney, "The stop still counts from when it began")
    }

    func testNothingStartsWhileTheMotionSensorsSayStill() {
        motion.state = .stationary

        setOff(at: later(20))

        XCTAssertNil(manager.currentJourney)
    }

    func testASignificantMoveStandsInForAMissedDeparture() {
        let there = fix(metresNorth: 900, at: later(20))
        detector.movedSignificantly(to: there, now: later(20))
        for second in [0.0, 30, 31] {
            let now = later(20).addingTimeInterval(second)
            detector.checkReceived(fix(metresNorth: 900 + 10 * second, at: now), now: now)
        }

        XCTAssertNotNil(manager.currentJourney)
    }

    // MARK: - Answering

    func testRenameKeepsTheTripUnderItsNewName() throws {
        setOff(at: later(20))
        let journey = try XCTUnwrap(manager.currentJourney)

        prompter.onAnswer?(.rename("  To the beach "), journey.id)

        XCTAssertEqual(journey.name, "To the beach")
        XCTAssertFalse(journey.awaitingAnswer)
        XCTAssertTrue(manager.isTracking)
        XCTAssertEqual(prompter.withdrawn, [journey.id])
    }

    func testDiscardDeletesTheTripAndDoesNotAskAgainOnTheSameDrive() throws {
        setOff(at: later(20))
        let id = try XCTUnwrap(manager.currentJourney).id

        prompter.onAnswer?(.discard, id)

        XCTAssertNil(manager.currentJourney)
        XCTAssertFalse(manager.isTracking)
        XCTAssertNil(store.journey(id: id))
        XCTAssertTrue(store.waypoints(of: nil).isEmpty, "Its waypoints go with it")
        XCTAssertNotNil(departures.watched)

        setOff(at: later(22), from: 400)
        XCTAssertNil(manager.currentJourney)
    }

    func testAnAnswerAfterTheTripEndedChangesNothing() throws {
        setOff(at: later(20))
        let journey = try XCTUnwrap(manager.currentJourney)
        manager.endJourney()

        prompter.onAnswer?(.discard, journey.id)

        XCTAssertNotNil(store.journey(id: journey.id))
        XCTAssertEqual(prompter.withdrawn, [journey.id])
    }

    // MARK: - Overnight

    func testAnUnansweredTripEndsOvernightAndTheMorningStartsAnother() throws {
        setOff(at: later(20))
        let first = try XCTUnwrap(manager.currentJourney)

        let morning = later(20 * 60)
        setOff(at: morning, from: 300)

        XCTAssertFalse(manager.isTracking && manager.currentJourney == first)
        XCTAssertFalse(first.awaitingAnswer, "Kept, so it can upload")
        // The departure ended the old journey; the phone was still there, so it counts as setting off.
        let second = try XCTUnwrap(manager.currentJourney)
        XCTAssertNotEqual(second.id, first.id)
        XCTAssertNotEqual(second.name, first.name)
    }

    // MARK: - Relaunch

    func testTrackingResumesAfterIOSTerminatesTheApp() {
        setOff(at: later(20))
        let id = manager.currentJourney?.id

        launch(now: later(25))

        XCTAssertTrue(manager.isTracking)
        XCTAssertEqual(manager.currentJourney?.id, id)
    }

    func testTrackingStaysOffAfterItWasStopped() {
        setOff(at: later(20))
        manager.stopTracking()

        launch(now: later(25))

        XCTAssertFalse(manager.isTracking)
    }

    // MARK: - Uploading

    func testATripIsHeldBackUntilAnswered() async throws {
        let engine = SyncEngine(store: store, api: makeStubAPI(), uploader: FakeUploader(),
                                network: FakeNetwork(wifi: true), auth: FakeAuth(), defaults: defaults)
        setOff(at: later(20))
        let journey = try XCTUnwrap(manager.currentJourney)

        engine.refreshCounts()
        XCTAssertEqual(engine.pendingCount, 0)
        var batch = await engine.makeBatch()
        XCTAssertTrue(batch.isEmpty)

        manager.keepTrip(id: journey.id)
        engine.refreshCounts()
        XCTAssertEqual(engine.pendingCount, 2)
        batch = await engine.makeBatch()
        XCTAssertEqual(batch.journeys.map(\.id), [journey.id])
        XCTAssertEqual(batch.waypoints.count, 1)
    }
}
