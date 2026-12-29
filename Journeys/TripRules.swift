//
//  TripRules.swift
//  Journeys
//
//  When a journey ends by itself, when moving starts a new trip, and what the trip is called.
//

import CoreLocation
import Foundation

enum TripRules {
    /// A journey ends overnight once the phone has not moved for this long.
    static let overnightStillness: TimeInterval = 30 * 60

    /// Moving starts a new trip only after staying in one place this long.
    static let minimumStop: TimeInterval = 10 * 60

    /// How far (metres) from where the phone stopped counts as leaving. iOS watches circles of about
    /// 100 m at the smallest, and usually notices some way outside them.
    static let departureRadius: CLLocationDistance = 100

    /// Whether a journey has ended by `now`: from the first midnight after it started, it ends as soon
    /// as there has been no move for `overnightStillness`. One still moving at midnight carries on.
    /// `lastMovedAt` is read only after that midnight, as it may need a fetch.
    static func hasEndedOvernight(startedAt: Date, now: Date, calendar: Calendar = .current,
                                  lastMovedAt: () -> Date?) -> Bool {
        let startDay = calendar.startOfDay(for: startedAt)
        guard let midnight = calendar.date(byAdding: .day, value: 1, to: startDay), now >= midnight else {
            return false
        }
        return now.timeIntervalSince(lastMovedAt() ?? startedAt) >= overnightStillness
    }

    /// "20261228 - New Trip", then "20261228 - New Trip 2" if that is taken.
    static func tripName(for date: Date, calendar: Calendar = .current, isTaken: (String) -> Bool) -> String {
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        let name = String(format: "%04d%02d%02d - New Trip", day.year ?? 0, day.month ?? 0, day.day ?? 0)
        guard isTaken(name) else { return name }
        var number = 2
        while isTaken("\(name) \(number)") { number += 1 }
        return "\(name) \(number)"
    }
}

/// Where the phone stopped and since when; saved, because iOS may relaunch the app when it leaves.
struct RestingPlace: Codable, Equatable {
    let latitude: Double
    let longitude: Double
    let since: Date

    init(_ location: CLLocation, since: Date) {
        latitude = location.coordinate.latitude
        longitude = location.coordinate.longitude
        self.since = since
    }

    var location: CLLocation { CLLocation(latitude: latitude, longitude: longitude) }
}
