//
//  TripRulesTests.swift
//  JourneysTests
//

import CoreData
import XCTest
@testable import Journeys

final class TripRulesTests: XCTestCase {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Australia/Sydney")!
        return calendar
    }()

    private func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private func hasEnded(started: Date, moved: Date?, now: Date) -> Bool {
        TripRules.hasEndedOvernight(startedAt: started, now: now, calendar: calendar, lastMovedAt: { moved })
    }

    func testALongStopTheSameDayDoesNotEndAJourney() {
        XCTAssertFalse(hasEnded(started: at(28, 8), moved: at(28, 9), now: at(28, 23, 59)))
    }

    func testAStillJourneyEndsAtMidnight() {
        XCTAssertTrue(hasEnded(started: at(28, 8), moved: at(28, 18), now: at(29, 0)))
    }

    func testAJourneyStillMovingAtMidnightEndsHalfAnHourAfterItStops() {
        XCTAssertFalse(hasEnded(started: at(28, 22), moved: at(28, 23, 50), now: at(29, 0, 19)))
        XCTAssertTrue(hasEnded(started: at(28, 22), moved: at(28, 23, 50), now: at(29, 0, 20)))
        XCTAssertFalse(hasEnded(started: at(28, 22), moved: at(29, 1, 15), now: at(29, 1, 44)))
        XCTAssertTrue(hasEnded(started: at(28, 22), moved: at(29, 1, 15), now: at(29, 1, 45)))
    }

    func testAJourneyThatNeverMovedEndsOvernightToo() {
        XCTAssertTrue(hasEnded(started: at(28, 20), moved: nil, now: at(29, 0)))
    }

    func testNamesAreDatedAndNumberedWhenTaken() {
        XCTAssertEqual(TripRules.tripName(for: at(28, 8), calendar: calendar, isTaken: { _ in false }),
                       "20261228 - New Trip")
        let taken = ["20261228 - New Trip", "20261228 - New Trip 2"]
        XCTAssertEqual(TripRules.tripName(for: at(28, 8), calendar: calendar, isTaken: taken.contains),
                       "20261228 - New Trip 3")
    }
}

@MainActor
final class StoreMigrationTests: XCTestCase {
    /// A database written by 1.6.0 opens, with its journeys intact and none awaiting an answer.
    func testAStoreFromTheFirstModelVersionIsMigrated() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Journeys.sqlite")
        let modelURL = try XCTUnwrap(Bundle(for: Journey.self).url(forResource: "Journeys", withExtension: "mom",
                                                                   subdirectory: "Journeys.momd"))
        let oldModel = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelURL))
        oldModel.entities.forEach { $0.managedObjectClassName = "NSManagedObject" }
        XCTAssertNil(oldModel.entitiesByName["Journey"]?.attributesByName["awaitingAnswer"])

        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: oldModel)
        let old = try coordinator.addPersistentStore(type: .sqlite, at: url)
        let context = NSManagedObjectContext(.mainQueue)
        context.persistentStoreCoordinator = coordinator
        let journey = NSEntityDescription.insertNewObject(forEntityName: "Journey", into: context)
        let id = UUID()
        journey.setValuesForKeys(["id": id, "name": "Old trip", "createdAt": Date.now])
        try context.save()
        try coordinator.remove(old)

        let migrated = try XCTUnwrap(Store(url: url).journey(id: id))
        XCTAssertEqual(migrated.name, "Old trip")
        XCTAssertFalse(migrated.awaitingAnswer)
    }
}
