import XCTest
@testable import CourtKit

/// The device pilot's measurements: what each coordinator records, and that
/// a shared report never exposes identities or health data.
final class SyncDiagnosticsTests: XCTestCase {
    private let watchID = UUID()
    private let phoneID = UUID()

    private func setup() -> MatchSetup {
        MatchSetup(rules: rally(to: 11, doubles: false), lineup: Lineup(teamA: [player("Me")], teamB: [player("Them")]),
                   startedAt: t0, host: .watch)
    }

    func testRedactedTagsAreStableAndOneWay() {
        let id = UUID()
        XCTAssertEqual(Redact.tag(id), Redact.tag(id), "the same match reads the same on both devices")
        XCTAssertEqual(Redact.tag(id).count, 8)
        XCTAssertNotEqual(Redact.tag(id), Redact.tag(UUID()))
        XCTAssertFalse(id.uuidString.lowercased().contains(Redact.tag(id)), "a tag isn't a slice of the ID")
    }

    func testLatencyPercentiles() {
        var samples = LatencySamples()
        XCTAssertNil(samples.percentile(50))
        for ms in 1...100 { samples.add(Double(ms)) }
        XCTAssertEqual(samples.percentile(50), 50)
        XCTAssertEqual(samples.percentile(95), 95)
        XCTAssertEqual(samples.max, 100)
        samples.add(-1)
        samples.add(.nan)
        XCTAssertEqual(samples.count, 100, "nonsense readings are ignored")
        for _ in 0..<500 { samples.add(1) }
        XCTAssertEqual(samples.samples.count, LatencySamples.capacity, "only recent samples are kept")
        XCTAssertEqual(samples.count, 600)
    }

    func testOwnerRecordsSavesAndWhatIsWaiting() async throws {
        let watch = try MatchCoordinator(store: InMemoryMatchEventStore(), deviceID: watchID)
        let match = try await watch.startMatch(setup: setup(), accountScopeID: nil, wearerTeam: .a, role: .watch, at: t0)
        for _ in 0..<11 { try await watch.perform(.rallyWon(.a), in: match.matchID, at: t0.addingTimeInterval(30)) }
        try await watch.perform(.finished(finalSequence: 0, winner: .a, checksum: ""), in: match.matchID, at: t0.addingTimeInterval(60))

        let snapshot = await watch.diagnosticsSnapshot(device: "watch", appVersion: "1.0 (1)", now: t0.addingTimeInterval(20 * 60))
        XCTAssertEqual(snapshot.counters.commits, 13, "start, eleven rallies and the finish")
        XCTAssertNotNil(snapshot.counters.commitLatency.percentile(95))
        XCTAssertEqual(snapshot.pendingOperations, 13, "nothing confirmed yet")
        XCTAssertEqual(snapshot.oldestPendingAge, 20 * 60)
        XCTAssertEqual(snapshot.matches.first?.status, .finished)
        XCTAssertTrue(snapshot.findings.contains { $0.contains("waiting 20 min") }, "a long wait is flagged")
        XCTAssertEqual(snapshot.counters.events.map(\.kind), [.matchStarted, .matchFinished])
    }

    func testMirrorCountsDuplicatesConflictsAndGaps() async throws {
        let watch = try MatchCoordinator(store: InMemoryMatchEventStore(), deviceID: watchID)
        let phone = try MatchCoordinator(store: InMemoryMatchEventStore(), deviceID: phoneID)
        let match = try await watch.startMatch(setup: setup(), accountScopeID: nil, wearerTeam: .a, role: .watch, at: t0)
        for _ in 0..<4 { try await watch.perform(.rallyWon(.a), in: match.matchID) }
        let ops = try await XCTUnwrapAsync(await watch.journal(match.matchID)).operations

        let manifest = try await XCTUnwrapAsync(await watch.journal(match.matchID)).manifest
        // Operations before their manifest are parked.
        _ = try await phone.receive(.operations(matchID: match.matchID, [ops[0]]))
        _ = try await phone.receive(.manifest(manifest))
        // A gap, then duplicates.
        _ = try await phone.receive(.operations(matchID: match.matchID, [ops[2]]))
        _ = try await phone.receive(.operations(matchID: match.matchID, [ops[0], ops[1], ops[2], ops[3], ops[4]]))
        // A forged operation for a slot already held.
        let forged = MatchOperation(accountScopeID: nil, matchID: match.matchID, ownerDeviceID: watchID,
                                    authorityEpoch: 1, sequence: 2, occurredAt: t0, payload: .rallyWon(.b))
        _ = try await phone.receive(.operations(matchID: match.matchID, [forged]))

        let counters = await phone.diagnostics
        XCTAssertEqual(counters.inboxed, 1)
        XCTAssertEqual(counters.gapRequests, 1)
        XCTAssertEqual(counters.duplicates, 2, "sequence 1 and the buffered 3")
        XCTAssertEqual(counters.conflicts, 1)
        let snapshot = await phone.diagnosticsSnapshot(device: "phone", appVersion: "1.0 (1)")
        XCTAssertTrue(snapshot.findings.contains { $0.contains("conflicting") })
        XCTAssertEqual(snapshot.matches.first?.committed, 5)
        XCTAssertEqual(snapshot.matches.first?.pending, 0)

        // The owner sees receipts and serves resends.
        let receipt = try await XCTUnwrapAsync(await phone.journal(match.matchID)).receipt
        _ = try await watch.receive(.receipt(receipt))
        _ = try await watch.receive(.resend(matchID: match.matchID, fromSequence: 3, needsManifest: false))
        let owner = await watch.diagnostics
        XCTAssertEqual(owner.receipts, 1)
        XCTAssertEqual(owner.resendsServed, 3)
    }

    func testFailedSavesAreCountedAndNothingChanges() async throws {
        let store = InMemoryMatchEventStore()
        let watch = try MatchCoordinator(store: store, deviceID: watchID)
        let match = try await watch.startMatch(setup: setup(), accountScopeID: nil, wearerTeam: .a, role: .watch)
        store.failWrites = true
        do {
            try await watch.perform(.rallyWon(.a), in: match.matchID)
            XCTFail("the save should fail")
        } catch {}
        let counters = await watch.diagnostics
        XCTAssertEqual(counters.storeFailures, 1)
        XCTAssertEqual(counters.commits, 1, "only the start was saved")
        let journal = await watch.journal(match.matchID)
        XCTAssertEqual(journal?.rallies.count, 0)
    }

    func testTotalsContinueAcrossLaunchesAndCanBeReset() async throws {
        let store = InMemoryMatchEventStore()
        let first = try MatchCoordinator(store: store, deviceID: watchID)
        let match = try await first.startMatch(setup: setup(), accountScopeID: nil, wearerTeam: .a, role: .watch)
        await first.note(.workoutSaved, match: match.matchID)
        let saved = await first.diagnostics

        let second = try MatchCoordinator(store: store, deviceID: watchID, diagnostics: saved)
        try await second.perform(.rallyWon(.a), in: match.matchID)
        var counters = await second.diagnostics
        XCTAssertEqual(counters.commits, 2)
        XCTAssertEqual(counters.workoutsSaved, 1)
        await second.resetDiagnostics(at: t0)
        counters = await second.diagnostics
        XCTAssertEqual(counters.commits, 0)
        XCTAssertEqual(counters.since, t0)
    }

    func testReportsCarryNoIdentitiesAndRoundTrip() async throws {
        let account = UUID()
        let named = MatchSetup(rules: rally(to: 11, doubles: false), lineup: Lineup(teamA: [player("Zelda")], teamB: [player("Quincy")]),
                               startedAt: t0, host: .watch)
        let watch = try MatchCoordinator(store: InMemoryMatchEventStore(), deviceID: watchID)
        let match = try await watch.startMatch(setup: named, accountScopeID: account, wearerTeam: .a, role: .watch)
        try await watch.perform(.rallyWon(.a), in: match.matchID)
        await watch.note(.workoutSaveFailed, match: match.matchID, detail: "finish")
        let snapshot = await watch.diagnosticsSnapshot(device: "watch", appVersion: "1.0 (1)")

        let data = try XCTUnwrap(snapshot.encoded)
        let text = String(decoding: data, as: UTF8.self) + snapshot.report
        for id in [match.matchID, account, watchID] {
            XCTAssertFalse(text.lowercased().contains(id.uuidString.lowercased()), "no raw identifiers in a report")
        }
        XCTAssertFalse(text.contains("Zelda") || text.contains("Quincy"), "no player names")
        XCTAssertTrue(text.contains(Redact.tag(match.matchID)))
        XCTAssertEqual(DiagnosticsSnapshot.decode(data), snapshot)
        XCTAssertTrue(snapshot.findings.contains { $0.contains("Health") })
        XCTAssertLessThan(data.count, 32_000, "small enough for the WatchConnectivity application context")
    }

    func testTotalsFileRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("diag-\(UUID().uuidString)/watch.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        XCTAssertNil(DiagnosticsFile.load(from: url))
        var diagnostics = SyncDiagnostics(since: t0)
        diagnostics.recordCommit(milliseconds: 4.2)
        diagnostics.record(.workoutRecovered, at: t0)
        DiagnosticsFile.save(diagnostics, to: url)
        XCTAssertEqual(DiagnosticsFile.load(from: url), diagnostics)
    }

    func testEventLogIsBounded() {
        var diagnostics = SyncDiagnostics(since: t0)
        for i in 0..<200 { diagnostics.record(.gapRequested, detail: String(i), at: t0) }
        diagnostics.record(.receiptReceived, at: t0)
        XCTAssertEqual(diagnostics.events.count, SyncDiagnostics.eventCapacity)
        XCTAssertEqual(diagnostics.events.last?.detail, "199", "receipts are counted, not logged")
        XCTAssertEqual(diagnostics.gapRequests, 200)
        XCTAssertEqual(diagnostics.receipts, 1)
    }
}
