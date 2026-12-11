import Foundation

/// The future history reader must construct this value only from complete, authorized
/// shared records. There is deliberately no initializer or conversion from a scorecard,
/// GroupGameSnapshot, journal entry, receipt, or projected completion.
struct AuthoritativeGroupRecordsHistory {
    struct Game {
        enum Status {
            case active, cancelled, deleted
            case completed(at: Date)
        }

        let scope: GroupSummary.Scope
        let id: UUID
        let status: Status
        let createdAt: Date?
        let participants: [GroupGameParticipant]
        let roundCount: Int
        let rounds: [Round]
    }

    struct Round {
        let record: GroupGameRound
        let recordCreatedAt: Date?
    }

    let scope: GroupSummary.Scope
    let games: [Game]
    // Labels from this exact group's authorized roster, including retired players when available.
    let rosterNames: [UUID: String]
}

enum GroupRecordsAdapter {
    enum Issue: Error, Equatable {
        case wrongScope, duplicateGame, invalidGameDate, invalidParticipants, invalidRounds, invalidHand, numericOverflow
    }

    struct Result: Equatable {
        let scope: GroupSummary.Scope
        let statistics: RecordsStatistics
        let playerNames: [UUID: String]
    }

    static func calculate(_ history: AuthoritativeGroupRecordsHistory) throws -> Result {
        var seen: Set<UUID> = []
        var games: [RecordsHistory.Game] = []
        var rounds: [RecordsHistory.Round] = []
        var historicalNames: [UUID: HistoricalName] = [:]
        var gameByRoundDate: [Date: UUID] = [:]
        var hasReliableRoundOrder = true

        for game in history.games {
            guard game.scope == history.scope else { throw Issue.wrongScope }
            guard seen.insert(game.id).inserted else { throw Issue.duplicateGame }
            guard case .completed(let completedAt) = game.status else { continue }
            guard completedAt.timeIntervalSinceReferenceDate.isFinite else { throw Issue.invalidGameDate }
            let createdAt = game.createdAt.flatMap { $0.timeIntervalSinceReferenceDate.isFinite ? $0 : nil }
            let normalized = try normalize(game)
            games.append(normalized.game)
            rounds.append(contentsOf: normalized.rounds)
            hasReliableRoundOrder = hasReliableRoundOrder &&
                hasConsistentDates(normalized.rounds, gameByDate: &gameByRoundDate)

            for player in game.participants {
                let candidate = HistoricalName(name: player.displayName, date: createdAt ?? completedAt, gameID: game.id)
                if historicalNames[player.playerID].map({ $0.precedes(candidate) }) ?? true {
                    historicalNames[player.playerID] = candidate
                }
            }
        }
        let statistics = RecordsStatistics(history: RecordsHistory(
            source: .group,
            playerIDs: Set(historicalNames.keys),
            completedGames: games,
            completedRounds: rounds,
            hasReliableRoundOrder: hasReliableRoundOrder
        ))
        let names = historicalNames.mapValues(\.name).merging(history.rosterNames.filter {
            historicalNames[$0.key] != nil && !PlayerName.trimmed($0.value).isEmpty
        }) { _, rosterName in rosterName }
        return Result(scope: history.scope, statistics: statistics, playerNames: names)
    }

    private struct HistoricalName {
        let name: String
        let date: Date
        let gameID: UUID

        func precedes(_ other: Self) -> Bool {
            date == other.date ? gameID.uuidString < other.gameID.uuidString : date < other.date
        }
    }

    private static func normalize(_ game: AuthoritativeGroupRecordsHistory.Game) throws
        -> (game: RecordsHistory.Game, rounds: [RecordsHistory.Round]) {
        let participants = game.participants
        let ids = Set(participants.map(\.playerID))
        guard ids.count >= GroupGameSelection.minimumPlayers, ids.count == participants.count,
              participants.allSatisfy({ !PlayerName.trimmed($0.displayName).isEmpty }) else {
            throw Issue.invalidParticipants
        }
        let ordered = game.rounds.sorted { $0.record.id.number < $1.record.id.number }
        guard game.roundCount > 0, ordered.count == game.roundCount else { throw Issue.invalidRounds }

        var gameTotals: [UUID: Int128] = [:]
        var rounds: [RecordsHistory.Round] = []
        for (index, input) in ordered.enumerated() {
            let round = input.record
            let handCount = LevelDefinition.all.count
            let full = round.hands.count == handCount
            guard round.id.gameID == game.id, round.id.number == index + 1,
                  full || index == ordered.count - 1 else { throw Issue.invalidRounds }
            var roundTotals: [UUID: Int128] = [:]
            var levelSeven: [RecordsHistory.Score] = []
            for (handIndex, hand) in round.hands.enumerated() {
                guard hand.number == handIndex + 1 else { throw Issue.invalidHand }
                do { try GroupGameScoringTransition.validate(hand, participants: participants) }
                catch { throw Issue.invalidHand }
                for score in hand.scores {
                    let points = Int128(score.points)
                    roundTotals[score.playerID, default: 0] += points
                    if hand.number == handCount {
                        levelSeven.append(RecordsHistory.Score(playerID: score.playerID, points: points))
                    }
                }
            }
            for (id, points) in roundTotals {
                let sum = gameTotals[id, default: 0].addingReportingOverflow(points)
                guard !sum.overflow else { throw Issue.numericOverflow }
                gameTotals[id] = sum.partialValue
            }
            if full {
                rounds.append(RecordsHistory.Round(gameID: game.id, number: round.id.number,
                                                   createdAt: input.recordCreatedAt, totals: scores(roundTotals),
                                                   levelSeven: levelSeven))
            }
        }
        let completed = RecordsHistory.Game(id: game.id, totalsForWins: gameTotals.isEmpty ? nil : scores(gameTotals))
        return (completed, rounds)
    }

    private static func scores(_ totals: [UUID: Int128]) -> [RecordsHistory.Score] {
        totals.map { RecordsHistory.Score(playerID: $0.key, points: $0.value) }
    }

    private static func hasConsistentDates(_ rounds: [RecordsHistory.Round], gameByDate: inout [Date: UUID]) -> Bool {
        var previous: Date?
        for round in rounds {
            guard let date = round.createdAt, date.timeIntervalSinceReferenceDate.isFinite,
                  previous.map({ $0 <= date }) ?? true,
                  gameByDate[date, default: round.gameID] == round.gameID else { return false }
            gameByDate[date] = round.gameID
            previous = date
        }
        return true
    }
}
