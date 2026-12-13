import Foundation
import SwiftData

extension GroupsFoundationChecks {
    static func privacyDataChecks(in directory: URL, group: GroupSummary) throws {
        let schema = Schema([PlayerProfile.self, Game.self, GameRound.self,
                             RoundParticipant.self, LevelResult.self, ScoreEntry.self, PersonalDeletionReceipt.self])
        let store = try ModelContainer(
            for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        )
        let context = ModelContext(store)
        let empty = try AppDataExport.Personal(context: context, syncNotice: nil)
        try check(empty.players.isEmpty && empty.games.isEmpty, "Export an empty Personal database")

        let player = PlayerProfile(name: "Round name")
        let game = Game(title: "Finished game", players: [player])
        let round = GameRound(number: 1, game: game, players: [player])
        let participant = round.orderedParticipants[0]
        let hand = LevelResult(levelNumber: 1)
        hand.entries = [ScoreEntry(score: 25, participant: participant)]
        round.levels = [hand]
        game.rounds = [round]
        game.completedAt = .now
        player.name = "Retired name"
        player.retiredAt = .now
        let removed = Game(title: "Deleted game", players: [])
        context.insert(game)
        context.insert(removed)
        context.insert(try PersonalDeletionReceipt(.init(games: [removed.id])))
        try context.save()
        let personal = try AppDataExport.Personal(context: context, syncNotice: "Synthetic sync notice")
        try check(personal.players.first?.retiredAt != nil && personal.games.count == 1,
                  "Include retired players and exclude games covered by deletion receipts")
        try check(personal.games.first?.rounds.first?.participants.first?.name == "Round name" &&
                  personal.games.first?.rounds.first?.hands.first?.scores.first?.points == 25,
                  "Include historical Personal names and scores")

        let scope = GroupSummary.Scope(id: group.id, zoneOwner: "private-account-identifier", isOwner: group.isOwner)
        typealias Omission = AppDataExport.Groups.Omission
        try check(Omission.discovery(.init(groups: [group], missingPrivateRoots: [scope])) == [.missingOwnedGroup] &&
                  Omission.discovery(.init(groups: [], unresolvedRootCount: 1)) == [.unresolvedGroup],
                  "Distinguish missing owned roots from other unresolved CloudKit locations")
        try check(Omission.game(GroupGameError.staleGame) == .changedGames &&
                  Omission.game(GroupGameError.invalidRecord) == .invalidGameHistory &&
                  Omission.game(GroupRosterError.accessLost) == nil,
                  "Distinguish a changed game from malformed history and fail closed on membership loss")
        let gameID = UUID()
        let scoringHand = GroupGameHand(number: 1, scores: [player.id: 40])
        let operation = GroupGameJournal.Operation(
            request: .init(id: UUID(), groupID: group.id, gameID: gameID, expectedVersion: nil,
                           action: .saveHand(round: 1, hand: scoringHand)),
            sequence: 1, roundNumber: 1, createdAt: .now, state: .pendingSync
        )
        guard let pending = AppDataExport.PendingChange(gameID: gameID, operation: operation) else {
            throw CocoaError(.coderInvalidValue)
        }
        let access = GroupRosterAccess(role: .owner, groupID: group.id, account: "export fixture")
        let players = [GroupGameParticipant(playerID: player.id, displayName: "Group snapshot"),
                       GroupGameParticipant(playerID: UUID(), displayName: "Second player")]
        func sharedGame(id: UUID, title: String?) -> AppDataExport.SharedGame {
            let header = GroupGameHeader(
                id: id, groupID: group.id, participants: players, creatorKey: access.creatorKey,
                scorekeeperKey: access.creatorKey, roundCount: 1, completedAt: nil, cancelledAt: nil,
                createdAt: nil, updatedAt: nil, version: .init(revision: 1, changeTag: "export fixture"), title: title
            )
            return .init(.init(header: header, rounds: []), access: access)
        }
        var groups = AppDataExport.Groups.unavailable
        groups.confirmed = [.init(scope: scope, id: group.id, name: group.name, yourRole: "owner",
                                  roster: [], games: [sharedGame(id: gameID, title: "Friday Rummy"),
                                                      sharedGame(id: UUID(), title: nil)], pendingLocalChanges: [pending])]
        let data = try AppDataExport(exportedAt: .now, personal: personal, groups: groups).json()
        let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let sharedGroups = (payload?["groups"] as? [String: Any])?["confirmed"] as? [[String: Any]]
        let sharedGames = sharedGroups?.first?["games"] as? [[String: Any]]
        try check(sharedGames?.count == 2 && sharedGames?.first?["title"] as? String == "Friday Rummy" &&
                  sharedGames?.last?["title"] == nil, "Export native group names and omit the field for legacy unnamed games")
        let json = String(decoding: data, as: UTF8.self)
        try check(json.contains("Pending sync") && json.contains("isIncomplete") && json.contains("Synthetic sync notice"),
                  "Expose pending changes and incomplete/sync notices")
        try check(!json.contains("private-account-identifier") && !json.contains("expectedVersion") &&
                  !json.contains("Deleted game") && !json.contains(access.creatorKey) && !json.contains("changeTag"),
                  "Keep authorization details and deleted content out of export JSON")

        let url = directory.appending(path: "legacy-privacy.store")
        let cacheSchema = Schema([GroupAccountCache.self])
        do {
            let oldStore = try ModelContainer(
                for: cacheSchema, configurations: ModelConfiguration("GroupsCache", schema: cacheSchema, url: url,
                                                                        cloudKitDatabase: .none)
            )
            let context = ModelContext(oldStore)
            let snapshot = GroupCacheSnapshot(groups: [group], memberNameDrafts: [group.id: "My draft"],
                                              groupDetails: [group.id: .init(
                                                members: [.init(id: "participant", name: "Unverified Apple name", role: nil)],
                                                savedAt: .now
                                              )])
            let legacy = try JSONEncoder().encode(snapshot)
            context.insert(GroupAccountCache(accountID: "current", payload: legacy))
            context.insert(GroupAccountCache(accountID: "previous", payload: legacy))
            try context.save()
        }
        let cache = try GroupCache(url: url)
        for account in ["current", "previous"] {
            let migrated = try cache.load(account: account)
            try check(migrated.groupDetails == nil &&
                      migrated.memberNameDrafts?[group.id] == "My draft" && migrated.groups == [group],
                      "Purge old cached names across accounts while preserving unrelated cached data")
        }
    }
}
