import Foundation

struct RecordsHistory {
    enum Source { case personal, group }

    struct Score {
        let playerID: UUID?
        let points: Int128
    }

    struct Game {
        let id: UUID
        // nil means this completed game counts in the summary without awarding wins.
        let totalsForWins: [Score]?
    }

    struct Round {
        let gameID: UUID
        let number: Int
        let createdAt: Date?
        let totals: [Score]
        let levelSeven: [Score]
    }

    let source: Source
    let playerIDs: Set<UUID>
    let completedGames: [Game]
    let completedRounds: [Round]
    var hasReliableRoundOrder = true
}

enum RecordsCategory: CaseIterable {
    case gameWins, roundWins, bestAverage, bestSingleRound, mostRounds, longestStreak, levelSeven
}

enum RecordsValue: Equatable {
    case count(Int)
    case points(Int128)
    case personalAverage(Double)
    case groupAverage(RecordsAverage)
}

enum RecordsOutcome: Equatable {
    enum Issue: Equatable { case roundChronology, numericOverflow }

    case record(RecordsValue, holders: Set<UUID>)
    case noRecord
    case unavailable(Issue)
}

struct RecordsStatistics: Equatable {
    struct PlayerTotals: Equatable {
        var rounds = 0
        var total: Int128? = 0
        var bestRound: Int128 = .max
        var roundWins = 0
        var currentStreak = 0
        var longestStreak = 0

        mutating func play(_ score: Int128, won: Bool, trackStreak: Bool) {
            rounds += 1
            if let total {
                let sum = total.addingReportingOverflow(score)
                self.total = sum.overflow ? nil : sum.partialValue
            }
            bestRound = min(bestRound, score)
            if won { roundWins += 1 }
            guard trackStreak else { return }
            currentStreak = won ? currentStreak + 1 : 0
            longestStreak = max(longestStreak, currentStreak)
        }
    }

    let completedGameCount: Int
    let completedRoundCount: Int
    let gameWinCounts: [UUID: Int]
    let playerTotals: [UUID: PlayerTotals]
    private let outcomes: [RecordsCategory: RecordsOutcome]

    subscript(category: RecordsCategory) -> RecordsOutcome { outcomes[category] ?? .noRecord }

    init(history: RecordsHistory) {
        completedGameCount = history.completedGames.count
        completedRoundCount = history.completedRounds.count

        var wins: [UUID: Int] = [:]
        for game in history.completedGames {
            guard let scores = game.totalsForWins, let low = scores.map(\.points).min() else { continue }
            for score in scores where score.points == low {
                if let id = score.playerID { wins[id, default: 0] += 1 }
            }
        }
        gameWinCounts = wins

        var totals: [UUID: PlayerTotals] = [:]
        var bestLevelSeven: Int128?
        var levelSevenHolders: Set<UUID> = []
        for round in Self.orderedRounds(history) {
            let low = round.totals.map(\.points).min()
            // Personal history can have detached participants or multiple links to the same profile.
            let winners = Set(round.totals.filter { $0.points == low }.compactMap(\.playerID))
            var seen: Set<UUID> = []
            for score in round.totals {
                guard let id = score.playerID, history.playerIDs.contains(id), seen.insert(id).inserted else { continue }
                totals[id, default: PlayerTotals()].play(
                    score.points, won: winners.contains(id), trackStreak: history.hasReliableRoundOrder
                )
            }
            for score in round.levelSeven {
                if bestLevelSeven.map({ score.points < $0 }) ?? true {
                    bestLevelSeven = score.points
                    levelSevenHolders.removeAll()
                }
                if score.points == bestLevelSeven, let id = score.playerID {
                    levelSevenHolders.insert(id)
                }
            }
        }
        playerTotals = totals
        let bestRound = totals.values.map(\.bestRound).min()
        outcomes = [
            .gameWins: Self.highestCount(wins),
            .roundWins: Self.highestCount(totals.mapValues(\.roundWins)),
            .mostRounds: Self.highestCount(totals.mapValues(\.rounds)),
            .longestStreak: history.hasReliableRoundOrder
                ? Self.highestCount(totals.mapValues(\.longestStreak)) : .unavailable(.roundChronology),
            .bestSingleRound: bestRound.map { value in
                .record(.points(value), holders: Set(totals.keys.filter { totals[$0]?.bestRound == value }))
            } ?? .noRecord,
            .levelSeven: bestLevelSeven.map { .record(.points($0), holders: levelSevenHolders) } ?? .noRecord,
            .bestAverage: Self.bestAverage(totals, source: history.source)
        ]
    }

    private static func orderedRounds(_ history: RecordsHistory) -> [RecordsHistory.Round] {
        guard history.hasReliableRoundOrder else { return history.completedRounds }
        return history.completedRounds.sorted { left, right in
            if left.createdAt != right.createdAt {
                return (left.createdAt ?? .distantPast) < (right.createdAt ?? .distantPast)
            }
            // The stable sort retains personal input order at equal timestamps, as before.
            guard history.source == .group else { return false }
            if left.gameID != right.gameID { return left.gameID.uuidString < right.gameID.uuidString }
            return left.number < right.number
        }
    }

    private static func highestCount(_ counts: [UUID: Int]) -> RecordsOutcome {
        guard let value = counts.values.max(), value > 0 else { return .noRecord }
        return .record(.count(value), holders: Set(counts.keys.filter { counts[$0] == value }))
    }

    private static func bestAverage(_ totals: [UUID: PlayerTotals], source: RecordsHistory.Source) -> RecordsOutcome {
        let qualified = totals.filter { $0.value.rounds >= 10 }
        guard !qualified.isEmpty else { return .noRecord }
        let inputs = qualified.compactMapValues { row in row.total.map { (total: $0, rounds: row.rounds) } }
        guard inputs.count == qualified.count else { return .unavailable(.numericOverflow) }
        switch source {
        case .personal:
            let averages = inputs.mapValues { Double($0.total) / Double($0.rounds) }
            guard let low = averages.values.min() else { return .noRecord }
            return .record(.personalAverage(low), holders: Set(averages.keys.filter {
                averages[$0].map { abs($0 - low) < 0.001 } ?? false
            }))
        case .group:
            let averages = inputs.mapValues {
                RecordsAverage(total: $0.total, rounds: $0.rounds)
            }
            guard let low = averages.values.min() else { return .noRecord }
            return .record(.groupAverage(low), holders: Set(averages.keys.filter {
                averages[$0]?.isWithinTolerance(of: low) == true
            }))
        }
    }
}

// A ratio of nonnegative group points. Its fractional products fit Int128 because
// both denominators are positive Int round counts and each remainder is smaller.
struct RecordsAverage: Comparable {
    let whole: Int128
    let remainder: Int128
    let divisor: Int128

    init(total: Int128, rounds: Int) {
        divisor = Int128(rounds)
        (whole, remainder) = total.quotientAndRemainder(dividingBy: divisor)
    }

    static func == (left: Self, right: Self) -> Bool {
        left.whole == right.whole && left.remainder * right.divisor == right.remainder * left.divisor
    }

    static func < (left: Self, right: Self) -> Bool {
        if left.whole != right.whole { return left.whole < right.whole }
        return left.remainder * right.divisor < right.remainder * left.divisor
    }

    func isWithinTolerance(of minimum: Self) -> Bool {
        let wholeDifference = whole - minimum.whole
        guard wholeDifference <= 1 else { return false }
        let denominator = divisor * minimum.divisor
        let difference = wholeDifference * denominator + remainder * minimum.divisor - minimum.remainder * divisor
        // Strict difference / denominator < 1/1000, without scaling the numerator past Int128.
        return difference <= (denominator - 1) / 1_000
    }

    // Match one-decimal, nearest-even display without narrowing the score.
    func roundedToTenths() -> (whole: Int128, digit: Int128) {
        let (digit, tail) = (remainder * 10).quotientAndRemainder(dividingBy: divisor)
        let roundUp = tail * 2 > divisor || (tail * 2 == divisor && digit % 2 != 0)
        let rounded = digit + (roundUp ? 1 : 0)
        return rounded == 10 ? (whole + 1, 0) : (whole, rounded)
    }
}
