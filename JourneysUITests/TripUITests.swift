//
//  TripUITests.swift
//  JourneysUITests
//
//  Setting off after a stop starts a trip by itself. The tests move the simulated location themselves.
//  The iOS 27.2 and 27.3 simulators never show the notification permission prompt, to any app, so
//  there the tests check everything but the notification; run them on iOS 26 to cover it.
//  Each test needs a fresh install, so scripts/run-tests.sh runs them one at a time.
//

import CoreLocation
import XCTest

final class TripUITests: TrackerUITestCase {
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private var allowsNotifications = false

    private var notification: XCUIElement {
        springboard.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'New trip started'")).firstMatch
    }

    override func setUp() {
        place(metresNorth: 0)
        app.launchEnvironment["MINIMUM_STOP_SECONDS"] = "5"
        super.setUp()
    }

    override func tearDown() {
        XCUIDevice.shared.location = nil
    }

    private func place(metresNorth: Double) {
        let coordinate = CLLocationCoordinate2D(latitude: -33.8688 + metresNorth / 111_320, longitude: 151.2093)
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(
            coordinate: coordinate, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: .now))
    }

    private func switchOnDetection() {
        app.buttons["About"].tap()
        let toggle = app.switches["detectTrips"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.switches.firstMatch.tap()
        // iOS shows the two prompts one after the other, in either order.
        let always = springboard.buttons["Change to Always Allow"]
        let allow = springboard.buttons["Allow"]
        for _ in 0..<2 {
            let prompt = springboard.alerts.firstMatch
            guard prompt.waitForExistence(timeout: 10) else { break }
            let button = always.exists ? always : allow
            allowsNotifications = allowsNotifications || button == allow
            button.tap()
            XCTAssertTrue(button.waitForNonExistence(timeout: 5))
        }
        if #unavailable(iOS 27) {
            XCTAssertTrue(allowsNotifications, "Expected the notification prompt")
        }
        XCTAssertTrue(app.staticTexts["detectTripsWarning"].waitForNonExistence(timeout: 5))
        attachScreenshot("Trip detection on")
        app.buttons["Done"].tap()
        XCTAssertTrue(app.staticTexts["waitingForTrip"].waitForExistence(timeout: 5))
        attachScreenshot("Waiting for a trip")
    }

    /// With the app in the background, driving off starts a trip and a notification asks about it;
    /// the app then shows the same question, and the trip can be renamed.
    func testSettingOffInTheBackgroundStartsATrip() throws {
        switchOnDetection()
        XCUIDevice.shared.press(.home)
        driveOffUntilNotified()

        app.activate()
        XCTAssertTrue(app.staticTexts["tripPrompt"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Stop Tracker"].exists)
        let title = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@",
                                                         "Current Journey: \\d{8} - New Trip")).firstMatch
        XCTAssertTrue(title.exists)
        XCTAssertGreaterThanOrEqual(recordCount, 1)
        attachScreenshot("Trip started")

        app.buttons["tripRename"].tap()
        let field = app.alerts.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText(" to town")
        app.alerts.buttons["Save"].tap()
        XCTAssertTrue(app.staticTexts["tripPrompt"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label ENDSWITH 'New Trip to town'"))
            .firstMatch.exists)

        app.buttons["End Journey"].tap()
        app.buttons["End"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["waitingForTrip"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Start Tracker"].exists)
        attachScreenshot("Journey ended")
    }

    /// Drives off from the home screen until the notification comes, or for 40 s without notifications.
    private func driveOffUntilNotified() {
        sleep(8)
        var metres = 0.0
        for _ in 0..<(allowsNotifications ? 60 : 40) where !notification.exists {
            metres += 25
            place(metresNorth: metres)
            sleep(1)
        }
        guard allowsNotifications else { return }
        XCTAssertTrue(notification.exists, "No notification after \(metres) m")
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "Trip notification"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    /// The notification's own Discard removes the trip without opening the app.
    func testDiscardingFromTheNotification() throws {
        switchOnDetection()
        try XCTSkipUnless(allowsNotifications, "This simulator cannot allow notifications")
        XCUIDevice.shared.press(.home)
        driveOffUntilNotified()

        notification.press(forDuration: 1.5)
        let discard = springboard.buttons["Discard"]
        XCTAssertTrue(discard.waitForExistence(timeout: 5))
        XCTAssertTrue(springboard.buttons["Keep"].exists)
        XCTAssertTrue(springboard.buttons["Rename"].exists)
        discard.tap()
        sleep(2)
        // Reopening the app would hide a crash while it handled the answer.
        XCTAssertNotEqual(app.state, .notRunning, "The app stopped after the notification was answered")

        app.activate()
        XCTAssertTrue(app.staticTexts["No current journey"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Start Tracker"].exists)
    }

    /// Discarding from the main screen removes the trip and stops the tracker.
    func testDiscardingATrip() throws {
        switchOnDetection()
        sleep(6)
        var metres = 0.0
        let prompt = app.staticTexts["tripPrompt"]
        for _ in 0..<60 where !prompt.exists {
            metres += 25
            place(metresNorth: metres)
            sleep(1)
        }
        XCTAssertTrue(prompt.exists, "No trip after \(metres) m")

        app.buttons["tripDiscard"].tap()
        app.buttons["Discard Trip"].firstMatch.tap()

        XCTAssertTrue(app.staticTexts["No current journey"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Start Tracker"].exists)
        XCTAssertEqual(recordCount, 0)
    }
}
