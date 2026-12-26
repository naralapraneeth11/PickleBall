//
//  PilotDiagnostics.swift
//  PickleBall
//
//  The device pilot's report on the iPhone: this phone's sync measurements
//  (from its MatchCoordinator), the latest report the Watch sent over
//  WatchConnectivity, and where Watch matches stand with the server.
//  Identifiers are redacted and no health values or names are included,
//  so a tester can paste the report into a bug as is.
//

import Foundation
import Observation
import UIKit
import os
import CourtKit
import CourtNet

@MainActor
@Observable
final class PilotDiagnostics {
    static let shared = PilotDiagnostics()

    private(set) var phone: DiagnosticsSnapshot?
    private(set) var watch: DiagnosticsSnapshot?
    /// When the Watch's report arrived here.
    private(set) var watchReceivedAt: Date?

    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Diagnostics", isDirectory: true)
    }
    static var phoneTotalsURL: URL { directory.appendingPathComponent("phone.json") }
    private static var watchReportURL: URL { directory.appendingPathComponent("watch-report.json") }

    private init() {
        if let data = try? Data(contentsOf: Self.watchReportURL), let snapshot = DiagnosticsSnapshot.decode(data) {
            watch = snapshot
            watchReceivedAt = (try? FileManager.default.attributesOfItem(atPath: Self.watchReportURL.path))?[.modificationDate] as? Date
        }
    }

    /// A report the Watch published in its application context.
    func receiveWatch(_ data: Data) {
        guard let snapshot = DiagnosticsSnapshot.decode(data) else { return }
        // Context updates can arrive out of order; keep the newest.
        if let current = watch, current.generatedAt > snapshot.generatedAt { return }
        watch = snapshot
        watchReceivedAt = Date()
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        try? data.write(to: Self.watchReportURL, options: .atomic)
    }

    func refresh() async {
        phone = await MatchCenter.shared.diagnosticsSnapshot()
    }

    /// Starts this phone's totals again (the Watch resets its own).
    func resetPhone() async {
        await MatchCenter.shared.resetDiagnostics()
        await refresh()
    }

    // MARK: Cloud

    struct CloudSummary: Equatable {
        var backedUp = 0
        var pending = 0
        var conflicts = 0
    }

    /// Watch-scored matches for the signed-in account, by server state.
    var cloud: CloudSummary {
        var summary = CloudSummary()
        for record in MatchStore.shared.allRecordsForDiagnostics() {
            switch record.cloudBackup {
            case .backedUp: summary.backedUp += 1
            case .pending: summary.pending += 1
            case .conflict: summary.conflicts += 1
            case nil: break
            }
        }
        return summary
    }

    // MARK: Report

    var report: String {
        var lines: [String] = ["PickleBall Apple Watch pilot report"]
        lines.append("iPhone \(Self.modelIdentifier) · iOS \(UIDevice.current.systemVersion) · app \(DiagnosticsFile.appVersion())")
        lines.append("generated \(ISO8601DateFormatter().string(from: Date()))")
        let link = WatchConnectivityManager.shared
        lines.append("Watch paired \(link.isWatchPaired) · app installed \(link.isWatchAppInstalled) · reachable \(link.isWatchReachable)")
        let cloud = self.cloud
        lines.append("cloud: backed up \(cloud.backedUp) · not yet \(cloud.pending) · conflicts \(cloud.conflicts) · outbox \(Social.shared.outboxCount)")
        lines.append("")
        lines.append("── iPhone")
        lines.append(phone?.report ?? "no report")
        if let findings = phone?.findings, !findings.isEmpty { lines.append("findings: " + findings.joined(separator: "; ")) }
        lines.append("")
        lines.append("── Apple Watch")
        if let watch {
            if let received = watchReceivedAt { lines.append("received \(ISO8601DateFormatter().string(from: received))") }
            lines.append(watch.report)
            if !watch.findings.isEmpty { lines.append("findings: " + watch.findings.joined(separator: "; ")) }
        } else {
            lines.append("No report from the Watch yet. Open PickleBall on the Watch, then come back.")
        }
        return lines.joined(separator: "\n")
    }

    /// e.g. "iPhone17,1".
    static var modelIdentifier: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { buffer in
            String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

/// Intervals for Instruments (os_signpost, "Points of Interest"): how long a
/// Watch operation takes to be saved and acknowledged on this phone.
enum PilotSignpost {
    static let sync = OSSignposter(subsystem: Bundle.main.bundleIdentifier ?? "PickleBall", category: "WatchSync")
}
