import Foundation

struct ScoresheetHandTarget: Equatable {
    let round: Int
    let hand: Int
}

struct GameplayStanding: Identifiable {
    let id: UUID
    let name: String
    let total: String
    let rank: Int

    static func personalRound(_ round: GameRound) -> [Self] {
        GameRules.standings(for: round).map {
            Self(id: $0.id, name: $0.participant.displayName, total: String($0.total), rank: $0.rank)
        }
    }

    static func personalOverall(_ game: Game) -> [Self] {
        GameRules.gameStandings(for: game).map { player, total, rank in
            Self(id: player.id, name: player.name, total: String(total), rank: rank)
        }
    }

    static func group(_ game: GroupGameSnapshot, round: GroupGameRound? = nil) -> [Self] {
        game.standings(round: round).map {
            Self(id: $0.player.playerID, name: $0.player.displayName, total: String($0.total), rank: $0.rank)
        }
    }
}

/// Adapts saved rounds for display. Totals and ranks come from the existing scoring rules.
struct GameplayScorecard {
    struct Column: Identifiable {
        let id: UUID
        let name: String
        let total: String
        let isLeader: Bool
    }

    struct Hand: Identifiable {
        let number: Int
        let recordedScores: [UUID: Int]?
        var scores: [UUID: Int] { recordedScores ?? [:] }
        var isRecorded: Bool { recordedScores != nil }
        var id: Int { number }
    }

    let columns: [Column]
    let hands: [Hand]

    init(personal round: GameRound) {
        let levels = round.sortedLevels
        self.init(players: round.orderedParticipants.map { ($0.id, $0.displayName) },
                  standings: GameplayStanding.personalRound(round)) { number in
            guard let level = levels.first(where: { $0.levelNumber == number }) else { return nil }
            let entries = level.entries ?? []
            return Dictionary(entries.compactMap { entry in
                entry.participant.map { ($0.id, entry.score) }
            }, uniquingKeysWith: { first, _ in first })
        }
    }

    init(group round: GroupGameRound, in game: GroupGameSnapshot) {
        self.init(players: game.header.participants.map { ($0.playerID, $0.displayName) },
                  standings: GameplayStanding.group(game, round: round)) { number in
            guard let hand = round.hands.first(where: { $0.number == number }) else { return nil }
            return Dictionary(hand.scores.map { ($0.playerID, $0.points) }, uniquingKeysWith: { first, _ in first })
        }
    }

    private init(players: [(id: UUID, name: String)], standings: [GameplayStanding], scores: (Int) -> [UUID: Int]?) {
        let hands = LevelDefinition.all.map { Hand(number: $0.number, recordedScores: scores($0.number)) }
        let hasScores = hands.contains { !$0.scores.isEmpty }
        let standingsByID = Dictionary(standings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.hands = hands
        self.columns = players.compactMap { player in
            guard let standing = standingsByID[player.id] else { return nil }
            return Column(id: player.id, name: player.name, total: standing.total,
                          isLeader: hasScores && standing.rank == 1)
        }
    }
}

struct ScoresheetRoundSelection {
    private var previousRound: Int?

    func displayedRound(current: Int, available: [Int]) -> Int {
        if let previousRound, available.contains(previousRound) { return previousRound }
        return current
    }

    mutating func select(_ round: Int, current: Int) {
        previousRound = round == current ? nil : round
    }
}
