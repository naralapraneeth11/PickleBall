import XCTest
import CourtKit
@testable import CourtNetCore

final class WatchIngestTests: XCTestCase {
    private let account = UUID()
    private let watchID = UUID()
    private let start = Date(timeIntervalSince1970: 1_790_489_720)

    private func lineup() -> Lineup {
        Lineup(teamA: [PlayerRef(id: PlayerID(rawValue: account), kind: .user, displayName: "Lou")],
               teamB: [PlayerRef(id: PlayerID(rawValue: UUID()), kind: .guest, displayName: "Pat")])
    }

    /// A Watch match finished 11-3 (with an undo), and the iPhone's mirror of it.
    private func finishedMatch(account: UUID?) throws -> (owner: MatchJournal, mirror: MatchJournal) {
        let rules = MatchRules.pickleball(.rally, PickleballConfig(pointsToWin: 11, isDoubles: false))
        let setup = MatchSetup(rules: rules, lineup: lineup(), startedAt: start, host: .watch)
        let manifest = MatchManifest(setup: setup, accountScopeID: account, ownerDeviceID: watchID, ownerRole: .watch,
                                     authorityEpoch: 1, wearerTeam: .a, createdAt: start)
        var owner = MatchJournal.owned(manifest, startedAt: start)
        var t = start
        func tick() -> Date { t = t.addingTimeInterval(20); return t }
        for _ in 0..<3 { try owner.append(.rallyWon(.b), at: tick()) }
        try owner.append(.rallyWon(.a), at: tick())
        try owner.append(.undo(target: UUID()), at: tick())
        for _ in 0..<11 { try owner.append(.rallyWon(.a), at: tick()) }
        try owner.append(.finished(finalSequence: 0, winner: .a, checksum: ""), at: tick())
        var mirror = MatchJournal.mirror(manifest)
        try mirror.ingest(owner.operations)
        return (owner, mirror)
    }

    func testAttestationComesFromACompleteFinishedMatch() throws {
        let (owner, mirror) = try finishedMatch(account: account)
        let attestation = try XCTUnwrap(JournalAttestation(journal: mirror))
        XCTAssertEqual(attestation.schema, 2)
        XCTAssertEqual(attestation.acct, account)
        XCTAssertEqual(attestation.device, watchID)
        XCTAssertEqual(attestation.epoch, 1)
        XCTAssertEqual(attestation.finalSequence, owner.committedSequence)
        XCTAssertEqual(attestation.checksum, MatchJournal.checksum(owner.rallies))
        XCTAssertTrue(attestation.matches(mirror.rallies))
        XCTAssertFalse(attestation.matches(Array(mirror.rallies.dropLast())))
        XCTAssertGreaterThanOrEqual(attestation.finalSequence, Int64(mirror.rallies.count + 2),
                                    "the server's sanity check holds for real journals")
    }

    func testNoAttestationWithoutAWholeFinishedMatchOrAnAccount() throws {
        let (owner, mirror) = try finishedMatch(account: account)
        var partial = MatchJournal.mirror(owner.manifest)
        try partial.ingest(Array(owner.operations.dropLast()))
        XCTAssertNil(JournalAttestation(journal: partial), "not until every operation up to the finish is saved")
        XCTAssertNil(JournalAttestation(journal: MatchJournal.mirror(owner.manifest)), "an empty mirror has nothing to attest")
        XCTAssertNotNil(JournalAttestation(journal: mirror))

        let signedOut = try finishedMatch(account: nil).mirror
        XCTAssertNil(JournalAttestation(journal: signedOut), "a match recorded signed out has no account to upload under")

        var abandoned = MatchJournal.owned(owner.manifest, startedAt: start)
        try abandoned.append(.abandoned, at: start)
        var abandonedMirror = MatchJournal.mirror(owner.manifest)
        try abandonedMirror.ingest(abandoned.operations)
        XCTAssertNil(JournalAttestation(journal: abandonedMirror), "an abandoned match isn't uploaded")
    }

    func testRequestUsesTheDatabaseArgumentNames() throws {
        let (_, mirror) = try finishedMatch(account: account)
        let attestation = try XCTUnwrap(JournalAttestation(journal: mirror))
        let save = MatchWire.payload(id: mirror.matchID, rules: mirror.manifest.setup.rules, lineup: mirror.manifest.setup.lineup,
                                     rallies: mirror.rallies, startedAt: start, endedAt: mirror.finishOperation?.occurredAt,
                                     source: .watch)
        let operation = try Operations.ingestWatchMatch(IngestWatchMatchRequest(save, journal: attestation))
        XCTAssertEqual(operation.key, "match:\(mirror.matchID)")
        guard case .rpc(let name, let params) = operation.action else { return XCTFail("not an rpc") }
        XCTAssertEqual(name, "ingest_watch_match")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: WireCoding.encoder.encode(params)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["m", "participants", "journal", "events"])
        let journal = try XCTUnwrap(json["journal"] as? [String: Any])
        XCTAssertEqual(Set(journal.keys), ["schema", "acct", "device", "epoch", "final_sequence", "checksum"])
        XCTAssertEqual(journal["checksum"] as? String, attestation.checksum)
        let m = try XCTUnwrap(json["m"] as? [String: Any])
        XCTAssertEqual(m["source"] as? String, "watch")
        // The rally log the server re-checks is the one the Watch sealed.
        let winners = try XCTUnwrap(m["rally_winners"] as? String)
        XCTAssertEqual(winners, String(mirror.rallies.map(\.winner.code)))
        XCTAssertNil(m["workout"], "health data never rides on the match")
    }

    func testIngestReplacesAQueuedPlainSaveOfTheSameMatch() async throws {
        let (_, mirror) = try finishedMatch(account: account)
        let save = MatchWire.payload(id: mirror.matchID, rules: mirror.manifest.setup.rules, lineup: mirror.manifest.setup.lineup,
                                     rallies: mirror.rallies, startedAt: start, endedAt: start, source: .watch)
        let outbox = Outbox(storage: MemoryOutboxStorage())
        await outbox.enqueue(try Operations.saveMatch(save))
        await outbox.enqueue(try Operations.ingestWatchMatch(IngestWatchMatchRequest(save, journal: try XCTUnwrap(JournalAttestation(journal: mirror)))))
        await outbox.enqueue(try Operations.ingestWatchMatch(IngestWatchMatchRequest(save, journal: try XCTUnwrap(JournalAttestation(journal: mirror)))))
        let pending = await outbox.pending
        XCTAssertEqual(pending.count, 1, "one upload per match, however often it's queued")
        guard case .rpc(let name, _) = pending.first?.action else { return XCTFail("not an rpc") }
        XCTAssertEqual(name, "ingest_watch_match")
    }

    func testReceiptsDecodeAndDecideBackedUp() throws {
        let receipt = try WireCoding.decoder.decode(IngestReceiptRow.self, from: Data("""
        {"match_id":"70000000-0000-0000-0000-000000000401","owner_id":"00000000-0000-0000-0000-000000000401",
         "owner_device_id":"00000000-0000-0000-0000-0000000004d1","authority_epoch":1,"final_sequence":13,
         "rally_count":11,"checksum":"11-ddeb99194c32693a","attempts":3,
         "first_received_at":"2026-12-26 10:00:00.5+00","updated_at":"2026-12-26T10:05:00+00:00"}
        """.utf8))
        XCTAssertEqual(receipt.attempts, 3)
        XCTAssertEqual(receipt.finalSequence, 13)
        let same = JournalAttestation(acct: account, device: watchID, epoch: 1, finalSequence: 13, checksum: "11-ddeb99194c32693a")
        let other = JournalAttestation(acct: account, device: watchID, epoch: 1, finalSequence: 13, checksum: "11-0")
        XCTAssertEqual(CloudBackup.state(attestation: same, receipt: receipt), .backedUp(receipt.firstReceivedAt))
        XCTAssertEqual(CloudBackup.state(attestation: other, receipt: receipt), .conflict)
        XCTAssertEqual(CloudBackup.state(attestation: same, receipt: nil), .pending)
    }

    func testWorkoutSummaryUsesOnlyTheCheckedFields() throws {
        let report = WorkoutReport(duration: 1_800, averageHeartRate: 128, peakHeartRate: 171, calories: 310,
                                   secondsInZone: [60, 400, 800, 400, 140], maxHeartRate: nil, shots: nil)
        let matchID = UUID()
        let operation = try Operations.saveWorkoutSummary(matchID: matchID, recordedAt: start, report: report)
        XCTAssertEqual(operation.key, "workout:\(matchID)")
        guard case .rpc(let name, let params) = operation.action else { return XCTFail("not an rpc") }
        XCTAssertEqual(name, "save_workout_summary")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: WireCoding.encoder.encode(params)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["mid", "recorded_at", "summary"])
        let summary = try XCTUnwrap(json["summary"] as? [String: Any])
        // Exactly the keys private.valid_workout accepts (optional ones left out).
        XCTAssertTrue(Set(summary.keys).isSubset(of: ["duration", "averageHeartRate", "peakHeartRate", "calories",
                                                      "secondsInZone", "maxHeartRate", "shots"]))
        XCTAssertEqual(Set(summary.keys), ["duration", "averageHeartRate", "peakHeartRate", "calories", "secondsInZone"])

        let row = try WireCoding.decoder.decode(WorkoutSummaryRow.self, from: Data("""
        {"match_id":"\(matchID.uuidString)","recorded_at":"2026-12-26T10:00:00Z",
         "summary":{"duration":1800,"averageHeartRate":128,"peakHeartRate":171,"calories":310,"secondsInZone":[60,400,800,400,140]},
         "updated_at":"2026-12-26T10:00:01Z"}
        """.utf8))
        XCTAssertEqual(row.summary, report)
    }

    func testAppFlagsDecode() throws {
        let rows = try WireCoding.decoder.decode([AppFlagRow].self, from: Data(#"[{"key":"watch_handoff","enabled":false}]"#.utf8))
        XCTAssertEqual(rows, [AppFlagRow(key: "watch_handoff", enabled: false)])
    }
}
