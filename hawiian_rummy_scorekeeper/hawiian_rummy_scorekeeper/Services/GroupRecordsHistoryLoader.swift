import CloudKit
import Foundation

enum GroupRecordsHistoryIssue: Error, Equatable {
    case invalidRecord, incomplete, paginationDidNotAdvance, historyStillChanging, restricted
}

/// Access to the feed is exclusively read-only. The token type lets deterministic tests
/// exercise the same page and reconciliation logic as the CloudKit transport.
struct GroupRecordsHistoryLoader<Token: Hashable> {
    struct Page {
        let modifications: [CKRecord.ID: Result<GroupStoredRecord, any Error>]
        let deletions: [CKRecord.ID]
        let token: Token
        let moreComing: Bool
    }

    let scope: GroupSummary.Scope
    let games: GroupGameStore
    let roster: GroupRoster
    let page: (Token?) async throws -> Page
    let verifyRecords: ([CKRecord.ID]) async throws -> [CKRecord.ID: Result<GroupStoredRecord, any Error>]
    var noteRemovedGames: (Set<UUID>) -> Void = { _ in }

    private var root: CKRecord.ID { games.root }
    private var verificationLimit: Int { 32 }

    func load() async throws -> AuthoritativeGroupRecordsHistory {
        guard games.groupID == scope.id, roster.groupID == scope.id, roster.root == root,
              root.zoneID.ownerName == scope.zoneOwner,
              root.zoneID.zoneName == "RummyGroup-\(scope.id.uuidString)", root.recordName == "group" else {
            throw GroupRecordsHistoryIssue.invalidRecord
        }
        let initialAccess = try await games.authorize()
        guard (initialAccess.role == .owner) == scope.isOwner else { throw GroupRosterError.notAuthorized }

        var feed = Feed()
        try await traverse(&feed, pageLimit: nil)

        var verifiedGaps = false
        // An unchanged catch-up traversal is an observed feed boundary, not an atomic snapshot.
        // More than one pass allows completions and deletions seen in the first catch-up to settle.
        for _ in 0..<4 {
            if try await traverse(&feed, pageLimit: 32) { continue }
            let inspection = try inspect(feed)
            if inspection.gaps.isEmpty {
                let access = try await games.authorize()
                guard access == initialAccess else { throw GroupRecordsHistoryIssue.historyStillChanging }
                try Task.checkCancellation()
                return inspection.history
            }
            guard !verifiedGaps, inspection.gaps.count <= verificationLimit else {
                throw GroupRecordsHistoryIssue.incomplete
            }
            verifiedGaps = true
            try await verify(inspection.gaps, feed: &feed)
        }
        throw GroupRecordsHistoryIssue.historyStillChanging
    }

    private struct Feed {
        var token: Token?
        var seenTokens: Set<Token> = []
        var records: [CKRecord.ID: GroupStoredRecord] = [:]
        var priorVersions: [CKRecord.ID: Set<String>] = [:]
        var uncertain: Set<CKRecord.ID> = []
        var deletions: Set<CKRecord.ID> = []
    }

    @discardableResult
    private func traverse(_ feed: inout Feed, pageLimit: Int?) async throws -> Bool {
        var count = 0
        var changed = false
        while pageLimit.map({ count < $0 }) ?? true {
            try Task.checkCancellation()
            let next = try await page(feed.token)
            try Task.checkCancellation()
            count += 1
            if next.token == feed.token {
                guard !next.moreComing, next.modifications.isEmpty, next.deletions.isEmpty else {
                    throw GroupRecordsHistoryIssue.paginationDidNotAdvance
                }
            } else {
                guard feed.seenTokens.insert(next.token).inserted else {
                    throw GroupRecordsHistoryIssue.paginationDidNotAdvance
                }
            }
            if try apply(next, to: &feed) { changed = true }
            feed.token = next.token
            if !next.moreComing { return changed }
        }
        throw GroupRecordsHistoryIssue.historyStillChanging
    }

    private func apply(_ page: Page, to feed: inout Feed) throws -> Bool {
        let deletions = Set(page.deletions)
        var removedGames: Set<UUID> = []
        var changed = false
        for id in deletions where Self.knownStatisticalID(id) || feed.records[id] != nil || feed.uncertain.contains(id) {
            guard id.zoneID == root.zoneID else { throw GroupRecordsHistoryIssue.invalidRecord }
            if let game = Self.owningGameID(id) { removedGames.insert(game) }
            if feed.records.removeValue(forKey: id) != nil { changed = true }
            if feed.uncertain.remove(id) != nil { changed = true }
            if feed.deletions.insert(id).inserted { changed = true }
        }
        if !removedGames.isEmpty { noteRemovedGames(removedGames) }

        for (id, result) in page.modifications {
            switch result {
            case .failure(let error):
                guard !Self.knownUnrelatedID(id) else { continue }
                guard id.zoneID == root.zoneID else { throw GroupRecordsHistoryIssue.invalidRecord }
                // Permission-like failures go through the existing exact-share recheck.
                if (error as? CKError)?.code != .unknownItem, GroupsModel.isAccessLoss(error) { throw error }
                if feed.uncertain.insert(id).inserted { changed = true }
            case .success(let entry):
                let record = entry.record
                guard Self.knownStatisticalID(id) || Self.recordTypes.contains(record.recordType) else {
                    if feed.uncertain.contains(id) {
                        guard record.recordID == id, id.zoneID == root.zoneID else {
                            throw GroupRecordsHistoryIssue.invalidRecord
                        }
                        feed.uncertain.remove(id)
                        changed = true
                    }
                    continue
                }
                guard record.recordID == id, id.zoneID == root.zoneID, let tag = entry.changeTag else {
                    throw GroupRecordsHistoryIssue.invalidRecord
                }
                if record.recordType == GroupRecordTypes.game, let game = GroupGameStore.gameUUID(id),
                   try games.isDeleted(entry, game: game) { noteRemovedGames([game]) }

                // CloudKit separates modifications and deletions within a page and does not
                // order them relative to each other. A collision needs an authoritative lookup.
                if deletions.contains(id) {
                    if feed.uncertain.insert(id).inserted { changed = true }
                    continue
                }
                if feed.priorVersions[id]?.contains(tag) == true {
                    if feed.records[id]?.changeTag == tag, feed.uncertain.remove(id) != nil { changed = true }
                    continue
                }
                if Self.regressed(entry, from: feed.records[id]) {
                    if feed.uncertain.insert(id).inserted { changed = true }
                    continue
                }
                if feed.uncertain.remove(id) != nil { changed = true }
                feed.priorVersions[id, default: []].insert(tag)
                feed.records[id] = entry
                feed.deletions.remove(id)
                changed = true
            }
        }
        return changed
    }

    private static func regressed(_ replacement: GroupStoredRecord, from previous: GroupStoredRecord?) -> Bool {
        guard let previous, replacement.changeTag != previous.changeTag else { return false }
        if let revision = replacement.record["revision"] as? Int,
           let last = previous.record["revision"] as? Int { return revision <= last }
        if let date = replacement.record.modificationDate, let last = previous.record.modificationDate { return date < last }
        return false
    }

    private func verify(_ ids: Set<CKRecord.ID>, feed: inout Feed) async throws {
        let results = try await verifyRecords(Array(ids))
        try Task.checkCancellation()
        guard Set(results.keys) == ids else { throw GroupRecordsHistoryIssue.incomplete }
        for (id, result) in results {
            switch result {
            case .success(let entry):
                guard id == entry.record.recordID, id.zoneID == root.zoneID,
                      let tag = entry.changeTag else { throw GroupRecordsHistoryIssue.invalidRecord }
                if entry.record.recordType == GroupRecordTypes.game, let game = GroupGameStore.gameUUID(id),
                   try games.isDeleted(entry, game: game) { noteRemovedGames([game]) }
                if Self.knownStatisticalID(id) || Self.recordTypes.contains(entry.record.recordType) {
                    feed.records[id] = entry
                    feed.priorVersions[id, default: []].insert(tag)
                    feed.deletions.remove(id)
                }
            case .failure(let error as CKError) where error.code == .unknownItem:
                // A feed deletion can establish absence. A missing direct read alone
                // cannot tell whether an unseen parent was deleted or never accessible.
                feed.records.removeValue(forKey: id)
                if let game = Self.owningGameID(id) { noteRemovedGames([game]) }
                if feed.uncertain.contains(id), !feed.deletions.contains(id) { continue }
            case .failure(let error):
                if GroupsModel.isAccessLoss(error) { throw error }
                throw GroupRecordsHistoryIssue.incomplete
            }
            feed.uncertain.remove(id)
        }
    }

    private func inspect(_ feed: Feed) throws -> (history: AuthoritativeGroupRecordsHistory, gaps: Set<CKRecord.ID>) {
        var headers: [UUID: GroupGameHeader] = [:]
        var removed: Set<UUID> = []
        var rounds: [UUID: [Int: GroupStoredRecord]] = [:]
        var names: [UUID: String] = [:]
        var gaps = feed.uncertain

        for entry in feed.records.values where !gaps.contains(entry.record.recordID) {
            let id = entry.record.recordID
            switch entry.record.recordType {
            case GroupRecordTypes.game:
                guard let gameID = GroupGameStore.gameUUID(id) else { throw GroupRecordsHistoryIssue.invalidRecord }
                if try games.isDeleted(entry, game: gameID) { removed.insert(gameID) }
                else { headers[gameID] = try games.decodeHeader(entry, game: gameID) }
            case GroupRecordTypes.gameRound:
                guard let (gameID, number) = Self.roundIdentity(id),
                      id == games.roundID(game: gameID, number: number),
                      entry.record.parent?.recordID == games.gameID(gameID) else {
                    throw GroupRecordsHistoryIssue.invalidRecord
                }
                rounds[gameID, default: [:]][number] = entry
            case GroupRecordTypes.player:
                let player = try roster.player(from: entry)
                names[player.id] = player.displayName
            default:
                throw GroupRecordsHistoryIssue.invalidRecord
            }
        }

        for game in rounds.keys where headers[game] == nil && !removed.contains(game) {
            let id = games.gameID(game)
            if !feed.deletions.contains(id) { gaps.insert(id) }
        }

        var history: [AuthoritativeGroupRecordsHistory.Game] = []
        for header in headers.values {
            guard let completedAt = header.completedAt else { continue }
            let children = rounds[header.id] ?? [:]
            guard children.keys.allSatisfy({ $0 <= header.roundCount }) else {
                throw GroupRecordsHistoryIssue.invalidRecord
            }
            guard header.roundCount - children.count <= verificationLimit else {
                throw GroupRecordsHistoryIssue.incomplete
            }
            var decoded: [AuthoritativeGroupRecordsHistory.Round] = []
            for number in 1...header.roundCount {
                guard let entry = children[number] else {
                    gaps.insert(games.roundID(game: header.id, number: number))
                    continue
                }
                let round = try games.decodeRound(entry, number: number, header: header)
                guard number == header.roundCount || round.hands.count == LevelDefinition.all.count else {
                    throw GroupRecordsHistoryIssue.invalidRecord
                }
                decoded.append(.init(record: round, recordCreatedAt: entry.record.creationDate))
            }
            history.append(.init(scope: scope, id: header.id, status: .completed(at: completedAt),
                                 createdAt: header.createdAt, participants: header.participants,
                                 roundCount: header.roundCount, rounds: decoded))
        }
        return (.init(scope: scope, games: history, rosterNames: names), gaps)
    }

    private static var recordTypes: Set<String> { [GroupRecordTypes.game, GroupRecordTypes.gameRound, GroupRecordTypes.player] }

    private static func knownStatisticalID(_ id: CKRecord.ID) -> Bool {
        let name = id.recordName
        return (name.hasPrefix("game-") && !name.hasPrefix("game-op-")) ||
            (name.hasPrefix(GroupRoster.playerPrefix) && !name.hasPrefix(GroupRoster.reservationPrefix))
    }

    private static func knownUnrelatedID(_ id: CKRecord.ID) -> Bool {
        let name = id.recordName
        return name.hasPrefix("game-op-") || name.hasPrefix(GroupRoster.reservationPrefix) ||
            name.hasPrefix("member-name-")
    }

    private static func owningGameID(_ id: CKRecord.ID) -> UUID? {
        GroupGameStore.gameUUID(id) ?? roundIdentity(id)?.game
    }

    private static func roundIdentity(_ id: CKRecord.ID) -> (game: UUID, number: Int)? {
        let name = id.recordName
        let prefix = "game-round-"
        guard name.hasPrefix(prefix) else { return nil }
        let suffix = name.dropFirst(prefix.count)
        let game = suffix.prefix(36)
        let number = suffix.dropFirst(36)
        guard let uuid = UUID(uuidString: String(game)), number.first == "-",
              let index = Int(number.dropFirst()), index > 0 else { return nil }
        return (uuid, index)
    }
}

private struct GroupRecordsCloudToken: Hashable {
    let value: CKServerChangeToken
    private let encoded: Data

    init(_ value: CKServerChangeToken) throws {
        self.value = value
        encoded = try NSKeyedArchiver.archivedData(withRootObject: value, requiringSecureCoding: true)
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.encoded == rhs.encoded }
    func hash(into hasher: inout Hasher) { hasher.combine(encoded) }
}

extension GroupRepository {
    func groupRecordsHistory(
        for group: GroupSummary, account: String, noteRemovedGames: @escaping (Set<UUID>) -> Void
    ) async throws -> AuthoritativeGroupRecordsHistory {
        let cloud = cloudStore(for: group, account: account)
        let keys = ["participants", "creatorKey", "scorekeeperKey", "revision", "roundCount", "completedAt",
                    "cancelledAt", "deletedAt", "hands", "displayName", "retiredAt"]
        let loader = GroupRecordsHistoryLoader<GroupRecordsCloudToken>(
            scope: group.scope, games: games(for: group, account: account), roster: roster(for: group, account: account),
            page: { token in
                let page = try await cloud.database.recordZoneChanges(inZoneWith: cloud.zoneID, since: token?.value, desiredKeys: keys)
                return .init(modifications: page.modificationResultsByID.mapValues { $0.map { GroupStoredRecord($0.record) } },
                             deletions: page.deletions.map(\.recordID), token: try GroupRecordsCloudToken(page.changeToken),
                             moreComing: page.moreComing)
            },
            verifyRecords: { ids in
                try await cloud.database.records(for: ids, desiredKeys: keys).mapValues { $0.map { GroupStoredRecord($0) } }
            },
            noteRemovedGames: noteRemovedGames
        )
        return try await loader.load()
    }
}
