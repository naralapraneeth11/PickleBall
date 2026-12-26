//
//  PickleBallApp.swift
//  PickleBall
//
//  Created by sai praneeth reddy narala on 1/12/26.
//

import SwiftUI
import UIKit
import SwiftData
import CourtKit
import CourtNet

@main
struct PickleBallApp: App {
    @State private var sportMode = SportMode()
    @AppStorage(AppearanceStyle.storageKey) private var appearance: AppearanceStyle = .standard
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Order matters: the local player must exist before any match is
        // recorded, and the match centre must be listening before
        // WatchConnectivity delivers anything queued while the phone slept.
        // Mirrored Watch workouts can launch the app in the background, so
        // the handler goes in first.
        PhoneWorkoutMirror.shared.install()
        _ = PlayerDirectory.shared
        MatchStore.shared.reload()
        WorkoutStore.shared.reload()
        MatchCenter.shared.boot()
        Social.shared.boot()
        Telemetry.shared.start()
        Nudger.shared.register()

        // Kill the ~100ms tap-vs-drag delay on every ScrollView in the app.
        UIScrollView.appearance().delaysContentTouches = false
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(sportMode)
                .environment(\.appearanceStyle, appearance)
                .onAppear {
                    MatchCenter.shared.publishPreferences(sport: sportMode.sport)
                }
                .onOpenURL { url in
                    if let link = InviteLink(url: url) {
                        Social.shared.open(link)
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        Nudger.shared.withdraw()
                        Task {
                            await Social.shared.drainOutbox()
                            await Social.shared.refreshAll()
                            await Telemetry.shared.pingIfNeeded()
                        }
                    case .background:
                        MatchCenter.shared.saveDiagnostics()
                        Nudger.shared.scheduleRefresh()
                        Task { await Nudger.shared.plan() }
                    default:
                        break
                    }
                }
        }
        .modelContainer(AppDatabase.container)
    }
}
