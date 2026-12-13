import Foundation
import SwiftData

/// An allowlist of user-visible fields. Never serialize CloudKit records, cache or journal objects directly.
struct AppDataExport: Encodable {
    let formatVersion = 1
    let exportedAt: Date
    let personal: Personal
    var groups: Groups

    struct Player: Encodable {
        let id: UUID
        let name: String
        let createdAt: Date?
        let retiredAt: Date?
    }

    struct Personal: Encodable {
        let completeness = "On-device snapshot. iCloud may contain changes this device has not received."
        let syncNotice: String?
        let players: [Player]
        let games: [PersonalGame]

        init(context: ModelContext, syncNotice: String?) throws {
            let deleted = try PersonalDeletionReceipt.targets(from: context.fetch(FetchDescriptor<PersonalDeletionReceipt>()))
            self.syncNotice = syncNotice
            players = try context.fetch(FetchDescriptor<PlayerProfile>(sortBy: [SortDescriptor(\.createdAt)]))
                .filter { !deleted.players.contains($0.id) }
                .map { Player(id: $0.id, name: $0.name, createdAt: $0.createdAt, retiredAt: $0.retiredAt) }
            games = try context.fetch(FetchDescriptor<Game>(sortBy: [SortDescriptor(\.createdAt)]))
                .filter { !deleted.games.contains($0.id) }
                .map { game in
                    PersonalGame(id: game.id, title: game.title, createdAt: game.createdAt, completedAt: game.completedAt,
                                 playerIDs: (game.players ?? []).map(\.id).filter { !deleted.players.contains($0) },
                                 rounds: game.sortedRounds.filter { !deleted.rounds.contains($0.id) }.map {
                                     PersonalRound($0, excluding: deleted)
                                 })
                }
        }
    }

    struct PersonalGame: Encodable {
        let id: UUID
        let title: String
        let createdAt: Date
        let completedAt: Date?
        let playerIDs: [UUID]
        let rounds: [PersonalRound]
    }

    struct PersonalRound: Encodable {
        struct Participant: Encodable {
            let id: UUID
            let playerID: UUID?
            let name: String
        }

        struct Hand: Encodable {
            struct Score: Encodable {
                let participantID: UUID?
                let points: Int
            }

            let number: Int
            let scores: [Score]
        }

        let number: Int
        let createdAt: Date
        let completedAt: Date?
        let participants: [Participant]
        let hands: [Hand]

        init(_ round: GameRound, excluding deleted: PersonalDeletionTargets) {
            number = round.number
            createdAt = round.createdAt
            completedAt = round.completedAt
            participants = round.orderedParticipants.filter { !deleted.participants.contains($0.id) }.map {
                Participant(id: $0.id, playerID: $0.player?.id, name: $0.displayName)
            }
            hands = round.sortedLevels.filter { !deleted.levels.contains($0.id) }.map { level in
                let scores = (level.entries ?? []).filter { entry in
                    !deleted.scores.contains(entry.id) && entry.participant.map { !deleted.participants.contains($0.id) } != false
                }
                return Hand(number: level.levelNumber, scores: scores.map {
                    Hand.Score(participantID: $0.participant?.id, points: $0.score)
                })
            }
        }
    }

    struct Groups: Encodable {
        enum Omission: CaseIterable, Hashable {
            case missingOwnedGroup, unresolvedGroup, duplicateGroup, membership, memberNames
            case inconsistentRoster, groupRecords, changedGames, invalidGameHistory

            var notice: String {
                switch self {
                case .missingOwnedGroup: "iCloud listed an owned group location with no group record. It was omitted."
                case .unresolvedGroup: "Some iCloud group locations could not be resolved and were omitted."
                case .duplicateGroup: "Some iCloud groups had conflicting identities and were omitted."
                case .membership: "Some groups were omitted because access could not be verified."
                case .memberNames: "Some member display names could not be read. Available group records are included."
                case .inconsistentRoster: "Some groups were omitted because their roster records were inconsistent."
                case .groupRecords: "Some groups were omitted because their records could not be read."
                case .changedGames: "Some games were omitted because they changed or were removed during export."
                case .invalidGameHistory: "Some games were omitted because their history was incomplete or had an unexpected format."
                }
            }

            static func discovery(_ result: GroupDiscoveryResult) -> Set<Self> {
                var omissions: Set<Self> = []
                if !result.missingPrivateRoots.isEmpty { omissions.insert(.missingOwnedGroup) }
                if result.unresolvedRootCount > 0 { omissions.insert(.unresolvedGroup) }
                return omissions
            }

            static func game(_ error: any Error) -> Self? {
                switch error as? GroupGameError {
                case .gameNotFound, .gameDeleted, .staleGame: .changedGames
                case .invalidRecord: .invalidGameHistory
                default: nil
                }
            }
        }

        var confirmed: [SharedGroup] = []
        var notices: [String] = []
        var isIncomplete = false

        static var unavailable: Self {
            .init(notices: ["Groups and pending group changes could not be verified. Connect to iCloud and try again."],
                  isIncomplete: true)
        }
    }

    struct SharedGroup: Encodable {
        struct MemberName: Encodable {
            let name: String
            let role: String
            let isYou: Bool
        }

        let scope: GroupSummary.Scope
        let id: UUID
        let name: String
        let yourRole: String
        let roster: [Player]
        let games: [SharedGame]
        var pendingLocalChanges: [PendingChange] = []
        var memberDisplayNames: [MemberName] = []

        private enum CodingKeys: String, CodingKey {
            case id, name, yourRole, roster, games, pendingLocalChanges, memberDisplayNames
        }
    }

    struct SharedGame: Encodable {
        struct Round: Encodable {
            let number: Int
            let hands: [GroupGameHand]
        }

        let id: UUID
        let title: String?
        let status: String
        let createdAt: Date?
        let updatedAt: Date?
        let completedAt: Date?
        let cancelledAt: Date?
        let participants: [GroupGameParticipant]
        let rounds: [Round]
        let youAreScorekeeper: Bool

        init(_ snapshot: GroupGameSnapshot, access: GroupRosterAccess) {
            let header = snapshot.header
            id = header.id
            title = header.title
            status = header.status.title
            createdAt = header.createdAt
            updatedAt = header.updatedAt
            completedAt = header.completedAt
            cancelledAt = header.cancelledAt
            participants = header.participants
            rounds = snapshot.rounds.map { Round(number: $0.id.number, hands: $0.hands) }
            youAreScorekeeper = access.isScorekeeper(header.scorekeeperKey)
        }
    }

    struct PendingChange: Encodable {
        let gameID: UUID
        let sequence: Int
        let createdAt: Date
        let status: String
        let action: String
        let round: Int
        let hand: GroupGameHand?

        init?(gameID: UUID, operation: GroupGameJournal.Operation) {
            switch operation.request.action {
            case .saveHand(_, let value): action = "Save hand"; hand = value
            case .startNextRound: action = "Start next round"; hand = nil
            case .complete: action = "Complete game"; hand = nil
            default: return nil
            }
            switch operation.state {
            case .pendingSync: status = "Pending sync"
            case .pendingConfirmation: status = "Pending confirmation"
            case .needsReview: status = "Needs review"
            case .synced: return nil
            }
            self.gameID = gameID
            sequence = operation.sequence
            createdAt = operation.createdAt
            round = operation.roundNumber
        }
    }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}
