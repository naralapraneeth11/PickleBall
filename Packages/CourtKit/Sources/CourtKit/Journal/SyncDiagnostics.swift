//
//  SyncDiagnostics.swift
//  CourtKit
//
//  What the device pilot measures, kept by each device's MatchCoordinator:
//  how long a save takes before the tap is confirmed, what's still waiting
//  for the other device and for how long, duplicates and conflicts seen,
//  gaps asked about, and how workout saving went.
//
//  Privacy: match and device IDs only ever appear as short one-way tags,
//  and no health values, names or scores are recorded, so a report can be
//  shared for debugging without exposing anyone.
//

import Foundation

/// Short, one-way tags for identifiers in diagnostics.
public enum Redact {
    /// 8 hex characters from a 64-bit FNV-1a hash of the UUID. Stable, so
    /// the same match can be followed across both devices' reports.
    public static func tag(_ id: UUID) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in id.uuidString.lowercased().utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        let hex = String(hash >> 32, radix: 16)
        return String(repeating: "0", count: max(0, 8 - hex.count)) + hex
    }
}

/// Recent latency samples, in milliseconds, with percentiles.
public struct LatencySamples: Codable, Hashable, Sendable {
    public static let capacity = 256
    public private(set) var samples: [Double] = []
    public private(set) var count: Int = 0

    public init() {}

    public mutating func add(_ milliseconds: Double) {
        guard milliseconds.isFinite, milliseconds >= 0 else { return }
        samples.append(milliseconds)
        if samples.count > Self.capacity { samples.removeFirst(samples.count - Self.capacity) }
        count += 1
    }

    /// Nearest-rank percentile of the recent samples (0…100).
    public func percentile(_ p: Double) -> Double? {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.sorted()
        let rank = Int((p / 100 * Double(sorted.count)).rounded(.up))
        return sorted[Swift.min(Swift.max(rank, 1), sorted.count) - 1]
    }

    public var max: Double? { samples.max() }
}

public struct DiagnosticEvent: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case matchStarted, matchFinished, matchAbandoned
        case receiptReceived, gapRequested, resendServed
        case duplicateIgnored, conflictRejected, staleEpoch, inboxed
        case storeWriteFailed, reconciliationFailed
        case workoutSaved, workoutSaveFailed, workoutInterrupted, workoutRecovered
        case unsupportedVersion
    }

    public var at: Date
    public var kind: Kind
    /// `Redact.tag` of the match, if the event is about one.
    public var match: String?
    /// A count or short code, never personal data.
    public var detail: String?

    public init(at: Date, kind: Kind, match: String? = nil, detail: String? = nil) {
        self.at = at
        self.kind = kind
        self.match = match
        self.detail = detail
    }
}

/// Running totals since `since`, plus a short log of notable events.
public struct SyncDiagnostics: Codable, Hashable, Sendable {
    public static let eventCapacity = 60

    public var since: Date
    public var commitLatency = LatencySamples()
    public var commits = 0
    public var duplicates = 0
    public var conflicts = 0
    public var staleEpochs = 0
    public var gapRequests = 0
    public var resendsServed = 0
    public var receipts = 0
    public var inboxed = 0
    public var storeFailures = 0
    public var reconciliationFailures = 0
    public var workoutsSaved = 0
    public var workoutSaveFailures = 0
    public var workoutsInterrupted = 0
    public var workoutsRecovered = 0
    public private(set) var events: [DiagnosticEvent] = []

    public init(since: Date) {
        self.since = since
    }

    /// Counts `count` occurrences and logs one event for them.
    public mutating func record(_ kind: DiagnosticEvent.Kind, count: Int = 1, match: UUID? = nil, detail: String? = nil,
                                at date: Date) {
        guard count > 0 else { return }
        switch kind {
        case .duplicateIgnored: duplicates += count
        case .conflictRejected: conflicts += count
        case .staleEpoch: staleEpochs += count
        case .gapRequested: gapRequests += count
        case .resendServed: resendsServed += count
        case .receiptReceived: receipts += count
        case .inboxed: inboxed += count
        case .storeWriteFailed: storeFailures += count
        case .reconciliationFailed: reconciliationFailures += count
        case .workoutSaved: workoutsSaved += count
        case .workoutSaveFailed: workoutSaveFailures += count
        case .workoutInterrupted: workoutsInterrupted += count
        case .workoutRecovered: workoutsRecovered += count
        case .matchStarted, .matchFinished, .matchAbandoned, .unsupportedVersion: break
        }
        let detail = detail ?? (count > 1 ? String(count) : nil)
        // Receipts are routine; keep the log for what's worth reading.
        guard kind != .receiptReceived else { return }
        events.append(DiagnosticEvent(at: date, kind: kind, match: match.map(Redact.tag), detail: detail))
        if events.count > Self.eventCapacity { events.removeFirst(events.count - Self.eventCapacity) }
    }

    /// One save that a tap waited for.
    public mutating func recordCommit(milliseconds: Double) {
        commits += 1
        commitLatency.add(milliseconds)
    }
}

/// One match's sync position, as a report shows it.
public struct MatchSyncState: Codable, Hashable, Sendable {
    public var match: String
    public var role: MatchJournal.Role
    public var status: MatchJournal.Status
    /// Highest sequence saved here with no gaps.
    public var committed: Int64
    /// Owner: highest sequence the other device confirmed. Mirror: same as committed.
    public var acknowledged: Int64
    /// Owner: operations not yet confirmed. Mirror: operations waiting behind a gap.
    public var pending: Int
    /// Seconds since the oldest unconfirmed operation was made (owner only).
    public var oldestPendingAge: TimeInterval?
    public var conflicts: Int

    public init(journal: MatchJournal, now: Date) {
        match = Redact.tag(journal.matchID)
        role = journal.role
        status = journal.status
        committed = journal.committedSequence
        conflicts = journal.conflictCount
        switch journal.role {
        case .owner:
            let waiting = journal.unacknowledged
            acknowledged = journal.acknowledgedSequence
            pending = waiting.count
            oldestPendingAge = waiting.first.map { max(0, now.timeIntervalSince($0.occurredAt)) }
        case .mirror:
            acknowledged = journal.committedSequence
            pending = journal.buffered.count
            oldestPendingAge = nil
        }
    }
}

/// A point-in-time report from one device.
public struct DiagnosticsSnapshot: Codable, Hashable, Sendable {
    public var device: String
    public var appVersion: String
    public var generatedAt: Date
    public var counters: SyncDiagnostics
    public var matches: [MatchSyncState]

    public init(device: String, appVersion: String, generatedAt: Date, counters: SyncDiagnostics, matches: [MatchSyncState]) {
        self.device = device
        self.appVersion = appVersion
        self.generatedAt = generatedAt
        self.counters = counters
        self.matches = matches
    }

    /// Operations still waiting for the other device, across all matches.
    public var pendingOperations: Int { matches.filter { $0.role == .owner }.reduce(0) { $0 + $1.pending } }
    /// The longest anything has waited, in seconds.
    public var oldestPendingAge: TimeInterval? { matches.compactMap(\.oldestPendingAge).max() }

    /// Things a pilot tester should report, in plain words. Empty is good.
    public var findings: [String] {
        var result: [String] = []
        if counters.conflicts > 0 { result.append("\(counters.conflicts) conflicting operation(s) refused") }
        if counters.storeFailures > 0 { result.append("\(counters.storeFailures) save(s) failed on this device") }
        if counters.reconciliationFailures > 0 { result.append("\(counters.reconciliationFailures) match(es) couldn’t be filed") }
        if counters.workoutSaveFailures > 0 { result.append("\(counters.workoutSaveFailures) workout(s) not saved to Health") }
        if let age = oldestPendingAge, age > 15 * 60 { result.append("operations waiting \(Int(age / 60)) min for the other device") }
        if matches.contains(where: { $0.role == .mirror && $0.pending > 0 }) { result.append("a match is waiting behind a gap") }
        return result
    }

    public static let contextKey = "courtkit.diagnostics.v1"

    /// Machine-readable form (dates exact, for the iPhone and tooling).
    public var encoded: Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(self)
    }

    public static func decode(_ data: Data) -> DiagnosticsSnapshot? {
        try? JSONDecoder().decode(DiagnosticsSnapshot.self, from: data)
    }

    /// A readable report to paste into a bug or the pilot sheet.
    public var report: String {
        func ms(_ value: Double?) -> String { value.map { String(format: "%.1f ms", $0) } ?? "–" }
        var lines = [
            "\(device) · \(appVersion) · \(ISO8601DateFormatter().string(from: generatedAt))",
            "since \(ISO8601DateFormatter().string(from: counters.since))",
            "saves \(counters.commits) · p50 \(ms(counters.commitLatency.percentile(50))) · p95 \(ms(counters.commitLatency.percentile(95))) · max \(ms(counters.commitLatency.max))",
            "pending ops \(pendingOperations) · oldest \(oldestPendingAge.map { "\(Int($0)) s" } ?? "–")",
            "duplicates \(counters.duplicates) · conflicts \(counters.conflicts) · stale epoch \(counters.staleEpochs) · gaps asked \(counters.gapRequests) · resends \(counters.resendsServed) · parked \(counters.inboxed)",
            "save failures \(counters.storeFailures) · filing failures \(counters.reconciliationFailures)",
            "workouts saved \(counters.workoutsSaved) · failed \(counters.workoutSaveFailures) · interrupted \(counters.workoutsInterrupted) · recovered \(counters.workoutsRecovered)"
        ]
        for state in matches {
            lines.append("match \(state.match) \(state.role.rawValue) \(state.status.rawValue) committed \(state.committed) acked \(state.acknowledged) pending \(state.pending)")
        }
        for event in counters.events.suffix(20) {
            lines.append("\(ISO8601DateFormatter().string(from: event.at)) \(event.kind.rawValue) \(event.match ?? "") \(event.detail ?? "")")
        }
        return lines.joined(separator: "\n")
    }
}

/// Keeps a device's totals across launches (one small JSON file).
public enum DiagnosticsFile {
    public static func load(from url: URL) -> SyncDiagnostics? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SyncDiagnostics.self, from: data)
    }

    public static func save(_ diagnostics: SyncDiagnostics, to url: URL) {
        guard let data = try? JSONEncoder().encode(diagnostics) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// The version string a report carries, e.g. "1.2 (45)".
    public static func appVersion(_ bundle: Bundle = .main) -> String {
        let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}
