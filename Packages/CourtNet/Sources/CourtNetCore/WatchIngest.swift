//
//  WatchIngest.swift
//  CourtNetCore
//
//  The backend contract for Apple Watch matches (migration 4).
//
//  • Up: a finished Watch match goes to ingest_watch_match with the Watch's
//    attestation (account, owner device, authority epoch, final sequence,
//    rally-log checksum). The server checks the rally log against the
//    checksum, refuses a match recorded under another account, and treats
//    retries as retries.
//  • Receipts: what the server holds for each Watch match. The app shows
//    "Backed up" when a receipt matches its own record. Backed up is not
//    the opponent confirming.
//  • Workouts: optional, owner-only summaries (never on a shared match row).
//

import Foundation
import CourtKit

/// The Watch's word on a finished match, as ingest_watch_match takes it.
public struct JournalAttestation: Codable, Hashable, Sendable {
    public var schema: Int
    /// The account the match was recorded under.
    public var acct: UUID
    /// The device that owned scoring.
    public var device: UUID
    public var epoch: Int64
    public var finalSequence: Int64
    /// `MatchJournal.checksum` of the rally log.
    public var checksum: String

    public init(schema: Int = JournalProtocol.schemaVersion, acct: UUID, device: UUID, epoch: Int64,
                finalSequence: Int64, checksum: String) {
        self.schema = schema
        self.acct = acct
        self.device = device
        self.epoch = epoch
        self.finalSequence = finalSequence
        self.checksum = checksum
    }

    /// From a journal holding a whole finished match. Nil for a match that
    /// isn't complete, didn't finish (abandoned), or was recorded signed out.
    public init?(journal: MatchJournal) {
        guard journal.isComplete, let acct = journal.manifest.accountScopeID,
              let finish = journal.finishOperation,
              case .finished(let final, _, let checksum) = finish.payload else { return nil }
        self.init(acct: acct, device: journal.manifest.ownerDeviceID, epoch: journal.manifest.authorityEpoch,
                  finalSequence: final, checksum: checksum)
    }

    /// True when `rallies` is the log this attestation sealed.
    public func matches(_ rallies: [Rally]) -> Bool {
        MatchJournal.checksum(rallies) == checksum
    }

    enum CodingKeys: String, CodingKey {
        case schema, acct, device, epoch, checksum
        case finalSequence = "final_sequence"
    }
}

/// Everything ingest_watch_match takes, in its argument names.
public struct IngestWatchMatchRequest: Codable, Hashable, Sendable {
    public var m: MatchPayload
    public var participants: [ParticipantPayload]
    public var journal: JournalAttestation
    public var events: [ChatEvent]

    public init(_ request: SaveMatchRequest, journal: JournalAttestation) {
        self.m = request.m
        self.participants = request.participants
        self.journal = journal
        self.events = request.events
    }
}

/// A cloud receipt row (owner-readable only).
public struct IngestReceiptRow: Codable, Hashable, Sendable, Identifiable {
    public var matchID: UUID
    public var checksum: String
    public var finalSequence: Int64
    public var attempts: Int
    public var firstReceivedAt: Date
    public var updatedAt: Date

    public var id: UUID { matchID }

    public init(matchID: UUID, checksum: String, finalSequence: Int64, attempts: Int = 1,
                firstReceivedAt: Date, updatedAt: Date) {
        self.matchID = matchID
        self.checksum = checksum
        self.finalSequence = finalSequence
        self.attempts = attempts
        self.firstReceivedAt = firstReceivedAt
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case checksum, attempts
        case matchID = "match_id"
        case finalSequence = "final_sequence"
        case firstReceivedAt = "first_received_at"
        case updatedAt = "updated_at"
    }
}

/// Where a Watch match stands with the server.
public enum CloudBackup: Equatable, Sendable {
    /// Not uploaded yet (or no receipt has been read back).
    case pending
    /// The server holds exactly this result.
    case backedUp(Date)
    /// The server holds a different result for this match; this one was
    /// kept for review and changed nothing.
    case conflict

    public static func state(attestation: JournalAttestation, receipt: IngestReceiptRow?) -> CloudBackup {
        guard let receipt else { return .pending }
        return receipt.checksum == attestation.checksum ? .backedUp(receipt.firstReceivedAt) : .conflict
    }
}

/// One owner-only workout summary.
public struct WorkoutSummaryRow: Codable, Hashable, Sendable, Identifiable {
    public var matchID: UUID
    public var recordedAt: Date
    public var summary: WorkoutReport
    public var updatedAt: Date

    public var id: UUID { matchID }

    public init(matchID: UUID, recordedAt: Date, summary: WorkoutReport, updatedAt: Date) {
        self.matchID = matchID
        self.recordedAt = recordedAt
        self.summary = summary
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case summary
        case matchID = "match_id"
        case recordedAt = "recorded_at"
        case updatedAt = "updated_at"
    }
}

struct SaveWorkoutSummaryParams: Codable, Hashable, Sendable {
    var mid: UUID
    var recordedAt: Date
    var summary: WorkoutReport

    enum CodingKeys: String, CodingKey {
        case mid, summary
        case recordedAt = "recorded_at"
    }
}

/// A read-only rollout switch.
public struct AppFlagRow: Codable, Hashable, Sendable {
    public var key: String
    public var enabled: Bool

    public init(key: String, enabled: Bool) {
        self.key = key
        self.enabled = enabled
    }
}

extension Operations {
    /// Uploads a finished Watch match with its attestation. Shares the
    /// match's outbox key, so it replaces a queued plain save of the same
    /// match (and a later re-queue replaces it).
    public static func ingestWatchMatch(_ request: IngestWatchMatchRequest) throws -> OutboxOperation {
        try .rpc("ingest_watch_match", request, key: "match:\(request.m.id)")
    }

    /// Backs up one workout summary (owner-only on the server).
    public static func saveWorkoutSummary(matchID: UUID, recordedAt: Date, report: WorkoutReport) throws -> OutboxOperation {
        try .rpc("save_workout_summary", SaveWorkoutSummaryParams(mid: matchID, recordedAt: recordedAt, summary: report),
                 key: "workout:\(matchID)")
    }
}
