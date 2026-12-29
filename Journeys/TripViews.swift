//
//  TripViews.swift
//  Journeys
//
//  Trips the app starts by itself: the question on the main screen, and the setting.
//

import SwiftUI

/// The same choices as the notification, for when it was missed or notifications are off.
struct TripPromptView: View {
    @ObservedObject var journey: Journey
    let locationManager: LocationManager

    @State private var isRenaming = false
    @State private var isConfirmingDiscard = false
    @State private var name = ""

    var body: some View {
        if journey.awaitingAnswer {
            VStack(spacing: 8) {
                Text("Started automatically")
                    .font(.subheadline.bold())
                    .accessibilityIdentifier("tripPrompt")
                Text("Uploads once you answer, or when the trip ends.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    Button("Keep") { locationManager.keepTrip(id: journey.id) }
                        .accessibilityIdentifier("tripKeep")
                    Button("Rename") {
                        name = journey.name
                        isRenaming = true
                    }
                    .accessibilityIdentifier("tripRename")
                    Button("Discard", role: .destructive) { isConfirmingDiscard = true }
                        .accessibilityIdentifier("tripDiscard")
                }
                .buttonStyle(.bordered)
            }
            .padding(12)
            .frame(maxWidth: .infinity)
            .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
            .alert("Rename Trip", isPresented: $isRenaming) {
                TextField("Journey name", text: $name)
                Button("Cancel", role: .cancel) {}
                Button("Save") { locationManager.renameTrip(id: journey.id, to: name) }
            }
            .confirmationDialog("Discard this trip?", isPresented: $isConfirmingDiscard, titleVisibility: .visible) {
                Button("Discard Trip", role: .destructive) { locationManager.discardTrip(id: journey.id) }
            } message: {
                Text("Its waypoints are deleted and the tracker stops.")
            }
        }
    }
}

/// Switches trip detection on, and says so when iOS's permission is not enough for it.
struct TripDetectionSection: View {
    @ObservedObject var detector: TripDetector
    @Environment(\.openURL) private var openURL

    var body: some View {
        Section {
            Toggle("Start trips automatically",
                   isOn: Binding(get: { detector.isEnabled }, set: { detector.setEnabled($0) }))
                .accessibilityIdentifier("detectTrips")
            if detector.isEnabled, !detector.isAuthorized {
                Label("Needs location access set to Always.", systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("detectTripsWarning")
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
        } header: {
            Text("Trips")
        } footer: {
            Text("""
                When you set off after a stop of ten minutes or more with no current journey, a new one starts and \
                you are asked about it.
                """)
        }
    }
}
