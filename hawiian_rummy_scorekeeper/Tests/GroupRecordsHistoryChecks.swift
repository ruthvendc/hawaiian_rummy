import CloudKit
import Foundation

enum GroupRecordsHistoryChecks {
    private typealias Loader = GroupRecordsHistoryLoader<Int>
    private typealias Page = Loader.Page
    private struct Failure: Error { let message: String }

    static func run() async throws {
        try await coverageAndEfficiency()
        try await reconciliation()
        try await rejectsIncompleteHistory()
        try await membershipChecks()
        try await GroupRecordsCacheChecks.run()
        print("Authoritative group Records history and cache checks passed")
    }

    private static func coverageAndEfficiency() async throws {
        for count in [0, 1, 10, 100, 500] {
            let fixture = Fixture()
            var entries: [GroupStoredRecord] = []
            for _ in 0..<count {
                let id = UUID()
                entries.append(try fixture.header(id))
                entries.append(try fixture.round(id, hands: 7))
            }
            if count > 0 { entries.append(fixture.rosterLabel()) }
            // 40 records per simulated page. Each game contributes one header and one round.
            var pages = stride(from: 0, to: entries.count, by: 40).map { start in
                let end = min(start + 40, entries.count)
                return page(start / 40 + 1, Array(entries[start..<end]), more: end < entries.count)
            }
            if pages.isEmpty { pages = [page(1)] }
            let initialPageCount = pages.count
            pages.append(page(initialPageCount))
            let feed = Feed(pages)
            let history = try await fixture.load(feed)
            let result = try GroupRecordsAdapter.calculate(history)
            try check(feed.tokens.count == initialPageCount + 1 && feed.tokens.first == .some(nil) &&
                      feed.directReads.isEmpty && fixture.authorizationReads == 2,
                      "One complete traversal and one quiet catch-up, two authorization checks, no detail fetches")
            try check(result.statistics.completedGameCount == count && result.statistics.completedRoundCount == count,
                      "Every counted game and round reaches the calculator")
            if count > 0 {
                try check(result.playerNames[fixture.players[0].playerID] == "Current roster label" &&
                          result.statistics[.longestStreak] == .unavailable(.roundChronology),
                          "Validated retired roster labels and missing round chronology flow through the adapter")
            }
            print("Records history simulated \(count) games: \(feed.tokens.count) zone-page reads, \(feed.directReads.count) targeted batches")
        }

        let f = Fixture()
        let id = UUID()
        let extra = CKRecord(recordType: GroupRecordTypes.gameOperation, recordID: f.games.receiptID(game: id, operationID: UUID()))
        let feed = Feed([
            page(1, [try f.header(id, rounds: 2), GroupStoredRecord(extra, changeTag: "receipt")], more: true),
            page(2, more: true),
            page(3, [try f.round(id, hands: 7), try f.round(id, number: 2, hands: 1)]),
            page(3)
        ])
        let history = try await f.load(feed)
        let statistics = try GroupRecordsAdapter.calculate(history).statistics
        try check(feed.tokens == [nil, 1, 2, 3] && statistics.completedGameCount == 1 && statistics.completedRoundCount == 1,
                  "An empty advancing page is followed and a partial final round affects the game winner only")
        try check(statistics[.gameWins] == .record(.count(1), holders: [f.players[1].playerID]),
                  "Partial round score was included in totals")
    }

    private static func reconciliation() async throws {
        let f = Fixture()
        let completed = UUID()
        let deleted = UUID()
        let changed = UUID()
        let unfinished = try f.header(completed, revision: 7, status: .inProgress)
        let finished = try f.header(completed, revision: 8)
        let old = try f.header(changed, revision: 8)
        let updated = try f.header(changed, revision: 9)
        let removedChild = try f.round(deleted, hands: 7)
        let feed = Feed([
            page(1, [unfinished, try f.header(deleted), old, try f.round(changed, hands: 7)], more: true),
            page(2, [try f.round(completed, hands: 7), removedChild]),
            page(3, [finished, updated, try f.round(changed, hands: 7, tag: "edited", reversed: true), try f.tombstone(deleted)],
                 deleting: [removedChild.record.recordID]),
            page(4, [updated]), // Duplicate version in a later page.
            page(4)
        ])
        var invalidations: Set<UUID> = []
        let history = try await f.load(feed) { invalidations.formUnion($0) }
        let stats = try GroupRecordsAdapter.calculate(history).statistics
        try check(Set(history.games.map(\.id)) == [changed, completed] && invalidations == [deleted],
                  "Catch-up includes new completions and removes deleted headers and children")
        try check(stats.gameWinCounts == [f.players[0].playerID: 1, f.players[1].playerID: 1] && feed.tokens.count == 4,
                  "Catch-up applies the changed round once and the duplicate does not extend reconciliation")

        let missing = UUID()
        let round = try f.round(missing, hands: 7)
        let direct = Feed([page(1, [try f.header(missing)]), page(1), page(1)],
                          verified: [round.record.recordID: .success(round)])
        let recovered = try await f.load(direct)
        try check(recovered.games.count == 1 && direct.directReads == [[round.record.recordID]] &&
                  direct.tokens == [nil, 1, 1], "Missing round gets one targeted read followed by another quiet boundary")

        let contested = try f.header(missing)
        let conflict = Feed([page(1, [contested, round], deleting: [contested.record.recordID]), page(1), page(1)],
                            verified: [contested.record.recordID: .success(contested)])
        _ = try await f.load(conflict)
        try check(conflict.directReads == [[contested.record.recordID]],
                  "Same-page modification and deletion are reconciled by a targeted read")

        let failureRound = try f.round(missing, hands: 7)
        let recoveredFailure = Feed([
            page(1, [try f.header(missing)], more: true, failures: [failureRound.record.recordID: CKError(.networkFailure)]),
            page(2, [failureRound]), page(2)
        ])
        let afterFailure = try await f.load(recoveredFailure)
        try check(afterFailure.games.count == 1 && recoveredFailure.directReads.isEmpty,
                  "A later valid feed event resolves an earlier per-record failure")
    }

    private static func rejectsIncompleteHistory() async throws {
        let f = Fixture()
        let id = UUID()
        let header = try f.header(id)
        let round = try f.round(id, hands: 7)
        try await rejects(GroupRecordsHistoryIssue.paginationDidNotAdvance, fixture: f,
                          feed: Feed([page(1, more: true), page(1, more: true)]))
        try await rejects(GroupRecordsHistoryIssue.paginationDidNotAdvance, fixture: f,
                          feed: Feed([page(1, more: true), page(2, more: true), page(1)]))
        try await rejects(GroupRecordsHistoryIssue.incomplete, fixture: f,
                          feed: Feed([page(1, [header]), page(1), page(1)],
                                     verified: [round.record.recordID: .failure(CKError(.unknownItem))]))
        try await rejects(GroupRecordsHistoryIssue.incomplete, fixture: f,
                          feed: Feed([page(1, [header], failures: [round.record.recordID: CKError(.networkFailure)]), page(1)],
                                     verified: [round.record.recordID: .failure(CKError(.networkFailure))]))
        try await rejects(GroupGameError.invalidRecord, fixture: f,
                          feed: Feed([page(1, [header, try f.round(id, hands: 1, malformed: true)]), page(1)]))
        try await rejects(GroupRecordsHistoryIssue.invalidRecord, fixture: f,
                          feed: Feed([page(1, [header, try f.round(id, hands: 7, wrongParent: true)]), page(1)]))
        try await rejects(GroupRecordsHistoryIssue.invalidRecord, fixture: f,
                          feed: Feed([page(1, [try Fixture().header(id)]), page(1)]))
        let withdrawn = Feed([page(1, [try f.tombstone(id)], more: true)], failAt: 1)
        var removals: Set<UUID> = []
        do {
            _ = try await f.load(withdrawn) { removals.formUnion($0) }
            throw Failure(message: "A later page failure cannot publish")
        } catch let error as CKError where error.code == .networkFailure {
            try check(removals == [id], "Confirmed deletion is reported even if a later page fails")
        }
        let stillChanging = Feed(try (1...5).map {
            page($0, [try f.header(id, revision: $0 + 7), round])
        })
        try await rejects(GroupRecordsHistoryIssue.historyStillChanging, fixture: f, feed: stillChanging)
        try check(stillChanging.tokens.count == 5, "Concurrent changes cannot exceed the bounded catch-up")
        let overPageBudget = Feed([page(1)] + (2...35).map { page($0, more: true) })
        try await rejects(GroupRecordsHistoryIssue.historyStillChanging, fixture: f, feed: overPageBudget)
        try check(overPageBudget.tokens.count == 33, "A catch-up pass has a bounded page count")
    }

    private static func membershipChecks() async throws {
        for role in [GroupRosterAccess.Role.owner, .editor, .reader] {
            let f = Fixture(role: role)
            let result = try await f.load(Feed([page(1), page(1)]))
            let database = GroupRepository.databaseScope(for: f.group)
            try check(result.scope == f.group.scope && f.authorizationReads == 2 &&
                      database == (role == .owner ? .private : .shared),
                      "Current owner and accepted read-only or read/write members use the proper database")
        }
        let pending = Fixture(role: .reader, denyAt: 1)
        let noRead = Feed([])
        try await rejects(GroupRosterError.accessLost, fixture: pending, feed: noRead)
        try check(noRead.tokens.isEmpty, "Pending or unauthorized access stops before reading history")
        let revoked = Fixture(role: .reader, denyAt: 2)
        try await rejects(GroupRosterError.accessLost, fixture: revoked, feed: Feed([page(1), page(1)]))
        try check(revoked.authorizationReads == 2, "Revocation before publication withholds even complete data")
    }

    private static func page(
        _ token: Int, _ records: [GroupStoredRecord] = [], more: Bool = false,
        deleting: [CKRecord.ID] = [], failures: [CKRecord.ID: any Error] = [:]
    ) -> Page {
        var changes = failures.mapValues { Result<GroupStoredRecord, any Error>.failure($0) }
        for entry in records { changes[entry.record.recordID] = .success(entry) }
        return Page(modifications: changes, deletions: deleting, token: token, moreComing: more)
    }

    private static func rejects<E: Error & Equatable>(_ issue: E, fixture: Fixture, feed: Feed) async throws {
        do { _ = try await fixture.load(feed) }
        catch let error as E where error == issue { return }
        throw Failure(message: "Expected \(issue)")
    }

    private static func check(_ allowed: @autoclosure () -> Bool, _ message: String) throws {
        guard allowed() else { throw Failure(message: message) }
    }

    private final class Feed {
        let pages: [Page]
        let verified: [CKRecord.ID: Result<GroupStoredRecord, any Error>]
        let failAt: Int?
        var tokens: [Int?] = []
        var directReads: [Set<CKRecord.ID>] = []

        init(_ pages: [Page], verified: [CKRecord.ID: Result<GroupStoredRecord, any Error>] = [:], failAt: Int? = nil) {
            self.pages = pages
            self.verified = verified
            self.failAt = failAt
        }

        func next(_ token: Int?) throws -> Page {
            if tokens.count == failAt { throw CKError(.networkFailure) }
            guard tokens.count < pages.count else { throw Failure(message: "Unexpected extra page") }
            let next = pages[tokens.count]
            tokens.append(token)
            return next
        }
    }

    private struct NoRecordWrites: GroupGameRecordStore, GroupRosterStore {
        func record(for id: CKRecord.ID) async throws -> GroupStoredRecord? { try unexpected() }
        func records() async throws -> [GroupStoredRecord] { try unexpected() }
        func gameChildren(of id: CKRecord.ID) async throws -> [GroupStoredRecord] { try unexpected() }
        func saveAtomically(_ records: [GroupStoredRecord]) async throws -> [CKRecord.ID: GroupStoredRecord] { try unexpected() }
        func saveManagement(_ records: [GroupStoredRecord], deleting ids: [CKRecord.ID],
                            checking share: GroupStoredRecord) async throws -> [CKRecord.ID: GroupStoredRecord] { try unexpected() }
        private func unexpected<T>() throws -> T { throw Failure(message: "Unexpected detail read or write") }
    }

    private final class Fixture {
        let group: GroupSummary
        let role: GroupRosterAccess.Role
        let denyAt: Int?
        let players = [
            GroupGameParticipant(playerID: UUID(), displayName: "Historic A"),
            GroupGameParticipant(playerID: UUID(), displayName: "Historic B")
        ]
        private(set) var authorizationReads = 0

        init(role: GroupRosterAccess.Role = .owner, denyAt: Int? = nil) {
            self.role = role
            self.denyAt = denyAt
            group = GroupSummary(id: UUID(), zoneOwner: "Fixture owner", name: "Records fixture", isOwner: role == .owner)
        }

        var root: CKRecord.ID {
            .init(recordName: "group", zoneID: .init(zoneName: "RummyGroup-\(group.id.uuidString)", ownerName: group.zoneOwner))
        }

        var games: GroupGameStore {
            .init(groupID: group.id, root: root, store: NoRecordWrites(), authorize: authorize,
                  verifyAccount: {}, loadPlayers: { [] }, loadOwnerAuthority: { throw Failure(message: "Unexpected write") })
        }

        var roster: GroupRoster {
            .init(groupID: group.id, root: root, store: NoRecordWrites(), authorize: authorize, verifyAccount: {})
        }

        func authorize() throws -> GroupRosterAccess {
            authorizationReads += 1
            if authorizationReads == denyAt { throw GroupRosterError.accessLost }
            return GroupRosterAccess(role: role, groupID: group.id, account: "fixture", participantID: "approved")
        }

        func load(_ feed: Feed, note: @escaping (Set<UUID>) -> Void = { _ in }) async throws -> AuthoritativeGroupRecordsHistory {
            try await Loader(scope: group.scope, games: games, roster: roster, page: { try feed.next($0) },
                             verifyRecords: { ids in
                                 feed.directReads.append(Set(ids))
                                 return feed.verified
                             }, noteRemovedGames: note).load()
        }

        func header(_ id: UUID, rounds: Int = 1, revision: Int = 8, status: GroupGameStatus = .completed) throws -> GroupStoredRecord {
            let record = CKRecord(recordType: GroupRecordTypes.game, recordID: games.gameID(id))
            record.setParent(root)
            record["participants"] = try JSONEncoder().encode(players)
            record["creatorKey"] = String(repeating: "a", count: 64)
            record["scorekeeperKey"] = String(repeating: "b", count: 64)
            record["roundCount"] = rounds
            record["revision"] = revision
            if status == .completed { record["completedAt"] = Date(timeIntervalSince1970: 10) }
            if status == .cancelled { record["cancelledAt"] = Date(timeIntervalSince1970: 10) }
            return GroupStoredRecord(record, changeTag: "header-\(revision)")
        }

        func tombstone(_ id: UUID) throws -> GroupStoredRecord {
            let record = CKRecord(recordType: GroupRecordTypes.game, recordID: games.gameID(id))
            record.setParent(root)
            record["deletedAt"] = Date(timeIntervalSince1970: 20)
            record["revision"] = 20
            return GroupStoredRecord(record, changeTag: "deleted")
        }

        func round(_ id: UUID, number: Int = 1, hands: Int, tag: String = "round", reversed: Bool = false,
                   malformed: Bool = false, wrongParent: Bool = false) throws -> GroupStoredRecord {
            let record = CKRecord(recordType: GroupRecordTypes.gameRound, recordID: games.roundID(game: id, number: number))
            record.setParent(wrongParent ? root : games.gameID(id))
            let points = reversed || number == 2 ? [100, 0] : [0, 5]
            let scores = Dictionary(uniqueKeysWithValues: zip(players.map(\.playerID), points))
            record["hands"] = try JSONEncoder().encode((0..<hands).map {
                GroupGameHand(number: $0 + 1, scores: malformed ? [:] : scores)
            })
            return GroupStoredRecord(record, changeTag: tag)
        }

        func rosterLabel() -> GroupStoredRecord {
            let record = CKRecord(recordType: GroupRecordTypes.player, recordID: roster.playerID(players[0].playerID))
            record.setParent(root)
            record["displayName"] = "Current roster label"
            record["creatorKey"] = String(repeating: "a", count: 64)
            record["retiredAt"] = Date(timeIntervalSince1970: 3)
            return GroupStoredRecord(record, changeTag: "label")
        }
    }
}
