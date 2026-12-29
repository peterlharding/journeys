//
//  LocationManager+Trips.swift
//  Journeys
//
//  Ending journeys, and the trips the app starts by itself (TripDetector).
//

import CoreLocation

extension LocationManager {
    /// Ends the current journey: the tracker stops, and there is no current journey.
    func endJourney() {
        guard let journey = currentJourney else { return }
        noteRestingPlace()
        settle(journey)
        setCurrentJourney(nil)
        stopTracking()
    }

    /// Ends a journey left over from an earlier day, if the phone has stopped moving.
    func endJourneyIfOvernight(now: Date = .now) {
        guard let journey = currentJourney,
              TripRules.hasEndedOvernight(startedAt: journey.createdAt, now: now,
                                          lastMovedAt: { store.lastTrackedAt(in: journey) }) else { return }
        endJourney()
    }

    /// Starts a journey for a trip already under way, with the tracker, awaiting the user's answer.
    func startTrip(from first: CLLocation, latest: CLLocation) -> Journey {
        let name = TripRules.tripName(for: first.timestamp, isTaken: store.hasJourney(named:))
        let journey = store.addJourney(name: name, notes: "", createdAt: first.timestamp, syncState: .pending,
                                       awaitingAnswer: true)
        // The tracker first: its background session must be running before the detector ends its own.
        startTracking()
        setCurrentJourney(journey)
        continueTracking(from: first, latest: latest)
        return journey
    }

    // MARK: - Answers. Only a trip still awaiting one can be answered; later ones may be uploaded.

    func keepTrip(id: UUID) {
        guard let journey = tripAwaitingAnswer(id: id) else { return }
        settle(journey)
    }

    func renameTrip(id: UUID, to name: String) {
        guard let journey = tripAwaitingAnswer(id: id) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            objectWillChange.send()
            // The API takes names of up to 256 characters.
            journey.name = String(trimmed.prefix(256))
        }
        settle(journey)
    }

    func discardTrip(id: UUID) {
        guard let journey = tripAwaitingAnswer(id: id) else { return }
        if journey == currentJourney {
            noteRestingPlace()
            setCurrentJourney(nil)
            stopTracking()
        }
        store.delete(journey)
        onTripSettled?(id)
    }

    private func tripAwaitingAnswer(id: UUID) -> Journey? {
        guard let journey = store.journey(id: id), journey.awaitingAnswer else { return nil }
        return journey
    }

    /// The trip needs no answer any more, so it can upload.
    func settle(_ journey: Journey) {
        guard journey.awaitingAnswer else { return }
        journey.awaitingAnswer = false
        store.save()
        onTripSettled?(journey.id)
        syncEngine?.recordSaved()
    }
}
