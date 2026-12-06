import Foundation

/// The personal adapter reads live model relationships whenever Records recomputes.
struct LifetimeRecords {
    let players: [PlayerProfile]
    let games: [Game]

    var completedGames: [Game] { games.filter(\.isComplete) }
    var completedRounds: [GameRound] { games.flatMap { $0.rounds ?? [] }.filter(\.isComplete) }

    var statistics: RecordsStatistics {
        RecordsStatistics(history: RecordsHistory(
            source: .personal,
            playerIDs: Set(players.map(\.id)),
            completedGames: completedGames.map { game in
                let entries = (game.rounds ?? []).flatMap { $0.levels ?? [] }.flatMap { $0.entries ?? [] }
                let totals = Self.totals(entries, identifiedBy: { $0.participant?.player?.id })
                let scores = (game.players ?? []).map {
                    RecordsHistory.Score(playerID: $0.id, points: totals[$0.id, default: 0])
                }
                return RecordsHistory.Game(id: game.id, totalsForWins: scores)
            },
            completedRounds: games.flatMap { game in
                (game.rounds ?? []).filter(\.isComplete).map { round in
                    let levels = round.levels ?? []
                    let totals = Self.totals(levels.flatMap { $0.entries ?? [] }, identifiedBy: { $0.participant?.id })
                    let scores = (round.participants ?? []).map {
                        RecordsHistory.Score(playerID: $0.player?.id, points: totals[$0.id, default: 0])
                    }
                    let levelSeven = (levels.first { $0.levelNumber == 7 }?.entries ?? []).map {
                        RecordsHistory.Score(playerID: $0.participant?.player?.id, points: Int128($0.score))
                    }
                    return RecordsHistory.Round(gameID: game.id, number: round.number, createdAt: round.createdAt,
                                                totals: scores, levelSeven: levelSeven)
                }
            }
        ))
    }

    private static func totals(_ entries: [ScoreEntry], identifiedBy id: (ScoreEntry) -> UUID?) -> [UUID: Int128] {
        // A single array has at most Int.max elements each holding an Int score, so its sum fits Int128.
        var totals: [UUID: Int128] = [:]
        for entry in entries {
            if let playerID = id(entry) { totals[playerID, default: 0] += Int128(entry.score) }
        }
        return totals
    }

    var rows: [LifetimeRow] {
        let totals = statistics.playerTotals
        return players.compactMap { player in
            guard let row = totals[player.id] else { return nil }
            return LifetimeRow(player: player, total: row.total, rounds: row.rounds,
                               roundWins: row.roundWins, bestRound: row.bestRound)
        }
    }

    var gameWinCounts: [UUID: Int] { statistics.gameWinCounts }
    var completedGameCount: Int { completedGames.count }
    var completedRoundCount: Int { completedRounds.count }
    var gameWinsRecord: RecordResult { record(.gameWins, in: statistics) }
    var roundWinsRecord: RecordResult { record(.roundWins, in: statistics) }
    var bestAverageRecord: RecordResult { record(.bestAverage, in: statistics) }
    var bestSingleRoundRecord: RecordResult { record(.bestSingleRound, in: statistics) }
    var mostRoundsRecord: RecordResult { record(.mostRounds, in: statistics) }
    var longestStreakRecord: RecordResult { record(.longestStreak, in: statistics) }
    var levelSevenRecord: RecordResult { record(.levelSeven, in: statistics) }

    func record(_ category: RecordsCategory, in statistics: RecordsStatistics) -> RecordResult {
        let outcome = statistics[category]
        let holders: [String]
        if case .record(_, let ids) = outcome {
            holders = players.filter { ids.contains($0.id) }.map(\.name).sorted()
        } else {
            holders = []
        }
        return RecordResult(holders: holders, detail: RecordsFormatting.detail(for: category, outcome: outcome))
    }
}

struct LifetimeRow {
    let player: PlayerProfile
    let total: Int128?
    let rounds: Int
    let roundWins: Int
    let bestRound: Int128

    var average: Double { total.map { Double($0) / Double(rounds) } ?? .nan }
}

struct RecordResult: Equatable {
    var holders: [String] = []
    let detail: String
}

enum RecordsFormatting {
    static func summary(games: Int, rounds: Int) -> String {
        "\(games) completed \(games == 1 ? "game" : "games") · \(rounds) completed \(rounds == 1 ? "round" : "rounds")"
    }

    static func detail(for category: RecordsCategory, outcome: RecordsOutcome, locale: Locale = .current) -> String {
        switch outcome {
        case .noRecord:
            switch category {
            case .gameWins, .roundWins, .longestStreak: "No record yet"
            case .mostRounds, .bestSingleRound: "No completed rounds yet"
            case .bestAverage: "No one qualifies yet"
            case .levelSeven: "No Level 7 scores yet"
            }
        case .unavailable:
            "Record unavailable"
        case .record(.points(let points), _):
            "\(points) \(points == 1 ? "point" : "points")"
        case .record(.count(let count), _):
            switch category {
            case .gameWins: "\(count) \(count == 1 ? "game win" : "game wins")"
            case .roundWins: "\(count) \(count == 1 ? "round win" : "round wins")"
            case .mostRounds: "\(count) \(count == 1 ? "round" : "rounds")"
            case .longestStreak: "\(count) \(count == 1 ? "round" : "rounds") in a row"
            case .bestAverage, .bestSingleRound, .levelSeven: "Record unavailable"
            }
        case .record(.personalAverage(let average), _):
            "\(average.formatted(.number.precision(.fractionLength(1)).locale(locale))) average"
        case .record(.groupAverage(let average), _):
            groupAverage(average, locale: locale)
        }
    }

    private static func groupAverage(_ average: RecordsAverage, locale: Locale) -> String {
        let (whole, digit) = average.roundedToTenths()
        // Valid group round totals contain at most seven Int scores, within Decimal's exact range.
        guard let value = Decimal(string: "\(whole).\(digit)", locale: Locale(identifier: "en_US_POSIX")) else {
            return "Record unavailable"
        }
        return "\(value.formatted(.number.precision(.fractionLength(1)).locale(locale))) average"
    }
}
