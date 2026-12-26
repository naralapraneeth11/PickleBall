//
//  Social+WatchBackup.swift
//  PickleBall
//
//  Two optional pieces of the Apple Watch backend contract:
//
//  • Workout summaries: off unless the player turns it on. Owner-only on
//    the server (nobody else can read them, not even friends), never on a
//    match row, and restored onto a new iPhone from there.
//  • Rollout switches: read-only flags (app_flags) so a feature such as
//    "Score on Apple Watch" can be turned off without an app update. The
//    last value read is kept; until one is read, features stay on.
//

import Foundation
import SwiftData
import CourtKit
import CourtNet

enum WorkoutBackup {
    private static let key = "workoutBackup.enabled"

    /// Off by default: health data leaves the phone only when asked.
    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

enum AppFlags {
    static let watchHandoff = "watch_handoff"
    private static let storageKey = "appFlags.cache"

    static func load() -> [String: Bool] {
        (UserDefaults.standard.dictionary(forKey: storageKey) as? [String: Bool]) ?? [:]
    }

    static func save(_ flags: [String: Bool]) {
        UserDefaults.standard.set(flags, forKey: storageKey)
    }
}

extension Social {
    // MARK: Workout summaries

    /// Uploads summaries not yet on the server and restores ones this
    /// phone doesn't have. Does nothing unless backup is on.
    func syncWorkoutSummaries() async {
        guard WorkoutBackup.isEnabled, let backend, phase == .ready, let userID else { return }
        do {
            let rows = try await backend.workoutSummaries(updatedSince: nil)
            let byMatch = Dictionary(rows.map { ($0.matchID, $0) }, uniquingKeysWith: { a, b in a.updatedAt > b.updatedAt ? a : b })
            let local = WorkoutStore.shared.records(ownedBy: userID)
            let localIDs = Set(local.compactMap(\.matchID))

            // Restore what this phone is missing (a new or reset iPhone).
            for row in rows where !localIDs.contains(row.matchID) {
                WorkoutStore.shared.add(row.summary, matchID: row.matchID, date: row.recordedAt, backedUpAt: row.updatedAt)
            }
            // Mark what the server has; queue the rest.
            for record in local {
                guard let matchID = record.matchID, let summary = record.summary else { continue }
                if let row = byMatch[matchID], row.summary == summary {
                    if record.backedUpAt == nil { record.backedUpAt = row.updatedAt }
                    continue
                }
                await enqueue(try Operations.saveWorkoutSummary(matchID: matchID, recordedAt: record.date, report: summary))
            }
            AppDatabase.save()
        } catch {
            report(error)
        }
    }

    /// Backs up one new summary right away (when backup is on).
    func backUpWorkout(_ summary: WorkoutReport, matchID: UUID, date: Date) async {
        guard WorkoutBackup.isEnabled, phase == .ready, userID != nil else { return }
        do {
            await enqueue(try Operations.saveWorkoutSummary(matchID: matchID, recordedAt: date, report: summary))
        } catch {
            report(error)
        }
    }

    /// Deletes every backed-up summary for this account. Local copies stay.
    func deleteBackedUpWorkouts() async -> Bool {
        guard let backend, phase == .ready, let userID else { return false }
        do {
            try await backend.deleteWorkoutSummaries()
            for record in WorkoutStore.shared.records(ownedBy: userID) { record.backedUpAt = nil }
            AppDatabase.save()
            return true
        } catch {
            report(error)
            return false
        }
    }

    // MARK: Rollout switches

    func refreshFlags() async {
        guard let backend else { return }
        do {
            let rows = try await backend.appFlags()
            var flags: [String: Bool] = [:]
            for row in rows { flags[row.key] = row.enabled }
            appFlags = flags
            AppFlags.save(flags)
        } catch {
            // Keep the last known values.
        }
    }

    /// "Score on Apple Watch" when setting up a match. On unless switched off.
    var isWatchHandoffEnabled: Bool { appFlags[AppFlags.watchHandoff] ?? true }
}
