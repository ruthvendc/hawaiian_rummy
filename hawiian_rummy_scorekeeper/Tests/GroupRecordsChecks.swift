import Foundation

enum GroupRecordsChecks {
    private typealias History = AuthoritativeGroupRecordsHistory
    private struct Failure: Error { let message: String }

    static func run() throws {
        try eligibilityAndNames()
        try chronology()
        try averagesAndWideScores()
        try malformedHistory()
        try scopeIsolation()
        print("Group Records calculation checks passed")
    }

    private static let owner = GroupSummary.Scope(id: id(100), zoneOwner: "test owner", isOwner: true)
    private static let a = GroupGameParticipant(playerID: id(1), displayName: "Early name")
    private static let b = GroupGameParticipant(playerID: id(2), displayName: "Second")
    private static let c = GroupGameParticipant(playerID: id(3), displayName: "Early name")

    private static func eligibilityAndNames() throws {
        let aRenamed = GroupGameParticipant(playerID: a.playerID, displayName: "New historical name")
        let first = game(10, players: [a, b], rounds: [([1, 4], 7, 10), ([30, 0], 1, nil)])
        let zero = game(11, players: [aRenamed, b, c], rounds: [([0, 0, 0], 7, 11)])
        let scoreless = game(12, players: [b, c], rounds: [([0, 0], 0, nil)])
        let active = game(13, players: [a, b], rounds: [([0, 1], 7, 11)], status: .active)
        let cancelled = game(14, players: [a, b], rounds: [([0, 1], 7, 11)], status: .cancelled)
        let tombstone = game(15, players: [], rounds: [], status: .deleted)
        let result = try calculate([first, zero, scoreless, active, cancelled, tombstone],
                                   names: [a.playerID: "Current roster label"])
        let stats = result.statistics
        try check(stats.completedGameCount == 3 && stats.completedRoundCount == 2, "Only confirmed games and their full rounds count")
        try check(stats[.gameWins] == .record(.count(2), holders: [b.playerID]),
                  "Partial round changes the game winner and an actual zero-score game awards tied wins")
        try check(stats.gameWinCounts == [a.playerID: 1, b.playerID: 2, c.playerID: 1],
                  "Scoreless completions do not award wins, every actual zero-score winner gets full credit")
        try check(stats[.roundWins] == .record(.count(2), holders: [a.playerID]), "Most round wins")
        try check(stats[.mostRounds] == .record(.count(2), holders: [a.playerID, b.playerID]), "Tied participation record")
        try check(stats[.bestSingleRound] == .record(.points(0), holders: [a.playerID, b.playerID, c.playerID]), "Exact tied low score")
        try check(stats[.levelSeven] == stats[.bestSingleRound], "Level 7 includes a legitimate zero")
        try check(stats[.bestAverage] == .noRecord && stats[.longestStreak] == .record(.count(2), holders: [a.playerID]),
                  "Average threshold and longest streak")
        try check(result.playerNames[a.playerID] == "Current roster label" && result.playerNames[c.playerID] == c.displayName,
                  "Roster override, including retired/restored labels, and historical-only player")
        let latest = try calculate([zero, first])
        let reordered = try calculate([first, zero])
        try check(latest == reordered && latest.playerNames[a.playerID] == aRenamed.displayName,
                  "Most recent eligible historical name independent of input order")
        let sameDate = game(16, players: [a, c], rounds: [([0, 0], 7, 20)], createdAt: 11)
        let duplicateLabels = try calculate([sameDate, zero])
        try check(duplicateLabels.playerNames[a.playerID] == duplicateLabels.playerNames[c.playerID] &&
                  duplicateLabels.statistics[.gameWins] == .record(.count(2), holders: [a.playerID, c.playerID]),
                  "Equal timestamps use stable game ID for name fallback, identical labels keep distinct holders")
        let noScores = try calculate([scoreless])
        try check(noScores.statistics.completedGameCount == 1 &&
                  RecordsCategory.allCases.allSatisfy { noScores.statistics[$0] == .noRecord },
                  "A scoreless completion does not establish any record")
        let empty = try calculate([])
        try check(empty.statistics.completedGameCount == 0 && empty.statistics.completedRoundCount == 0 &&
                  RecordsCategory.allCases.allSatisfy { empty.statistics[$0] == .noRecord }, "Empty group history")

        let header = GroupGameHeader(id: active.id, groupID: owner.id, participants: active.participants, creatorKey: "",
                                     scorekeeperKey: "", roundCount: active.roundCount, completedAt: nil,
                                     cancelledAt: nil, createdAt: active.createdAt, updatedAt: nil,
                                     version: .init(revision: 8, changeTag: "test"))
        var projection = GroupGameSnapshot(header: header, rounds: active.rounds.map(\.record))
        try GroupGameScoringTransition.apply(.complete, to: &projection, at: date(20))
        let shared = try calculate([active])
        // Only the independent authoritative input is accepted by the adapter, never a projected snapshot.
        try check(projection.header.status == .completed && shared.statistics.completedGameCount == 0,
                  "A local completion does not change the authoritative history or the group records")
    }

    private static func chronology() throws {
        let first = game(10, players: [a, b], rounds: [([0, 1], 7, 1), ([0, 0], 7, 1), ([4, 0], 7, 8)], reverseRounds: true)
        let second = game(11, players: [b, c], rounds: [([2, 0], 7, 2)])
        let third = game(12, players: [a, b], rounds: [([0, 4], 7, 4)])
        let delayedReplay = game(13, players: [a, b], rounds: [([0, 4], 7, 9)], createdAt: 0)
        let records = try calculate([delayedReplay, third, first, second])
        let reordered = try calculate([first, third, second, delayedReplay])
        try check(records == reordered && records.statistics[.longestStreak] == .record(.count(3), holders: [a.playerID]),
                  "Server date, ascending within-game round number, tied win, absence, and loss with delayed replay")
        let missing = game(14, players: [a, b], rounds: [([0, 1], 7, nil)])
        let inconsistent = game(15, players: [a, b], rounds: [([0, 1], 7, 5), ([1, 0], 7, 3)])
        for badChronology in [missing, inconsistent] {
            let result = try calculate([first, badChronology])
            let reversed = try calculate([badChronology, first])
            try check(result == reversed && result.statistics[.longestStreak] == .unavailable(.roundChronology) &&
                      result.statistics[.roundWins] != .noRecord,
                      "Unreliable chronology withholds streaks only, independent of input order")
        }
        let lowID = game(20, players: [a, b], rounds: [([0, 4], 7, 1)])
        let highID = game(21, players: [a, b], rounds: [([4, 0], 7, 1)])
        let later = game(22, players: [a, b], rounds: [([0, 4], 7, 2)])
        let equalTimes = try calculate([later, highID, lowID])
        let reversedEqualTimes = try calculate([lowID, highID, later])
        try check(equalTimes == reversedEqualTimes && equalTimes.statistics[.longestStreak] == .unavailable(.roundChronology),
                  "Equal timestamps across games withhold the streak regardless of input order")
        let distinctHigh = game(21, players: [a, b], rounds: [([4, 0], 7, 0)])
        let distinctTimes = try calculate([later, distinctHigh, lowID])
        try check(distinctTimes.statistics[.longestStreak] == .record(.count(2), holders: [a.playerID]) &&
                  RecordsCategory.allCases.filter { $0 != .longestStreak }.allSatisfy {
                      equalTimes.statistics[$0] == distinctTimes.statistics[$0]
                  } && equalTimes.playerNames == distinctTimes.playerNames,
                  "Unambiguous chronology restores the streak without changing other categories or player labels")
        let oneGame = game(23, players: [a, b], rounds: [([0, 4], 7, 1), ([4, 0], 7, 1)], reverseRounds: true)
        let sameTimeWithinGame = try calculate([game(24, players: [a, b], rounds: [([0, 4], 7, 2)]), oneGame])
        try check(sameTimeWithinGame.statistics[.longestStreak] == .record(.count(1), holders: [a.playerID, b.playerID]),
                  "Equal timestamps within a game must preserve round numbers even if input is reversed")
    }

    private static func averagesAndWideScores() throws {
        let almostMax = Int.max - 1
        for count in 9...11 {
            let rounds = (1...count).map { ([almostMax, Int.max], 7, Optional($0)) }
            let records = try calculate([game(30, players: [a, b], rounds: rounds)]).statistics
            let wideRound = Int128(almostMax) * 7
            try check(records[.gameWins] == .record(.count(1), holders: [a.playerID]) &&
                      records[.bestSingleRound] == .record(.points(wideRound), holders: [a.playerID]),
                      "Integer comparisons remain exact beyond Int and Double precision")
            try check(records.playerTotals[a.playerID]?.total == wideRound * Int128(count), "Wide lifetime accumulation")
            let expected: RecordsOutcome = count == 9 ? .noRecord :
                .record(.groupAverage(RecordsAverage(total: wideRound * Int128(count), rounds: count)), holders: [a.playerID])
            try check(records[.bestAverage] == expected, "Exact average ranking and 9, 10, 11 round boundary")
            if count == 10 {
                let english = RecordsFormatting.detail(for: .bestAverage, outcome: expected, locale: Locale(identifier: "en_US"))
                try check(english == "64,563,604,257,983,430,642.0 average", "Wide group formatting retains exact digits")
            }
        }
        let minimum = RecordsAverage(total: Int128(Int.max) * 1000, rounds: 1000)
        try check(RecordsAverage(total: Int128(Int.max) * 1001 + 1, rounds: 1001).isWithinTolerance(of: minimum) &&
                  !RecordsAverage(total: Int128(Int.max) * 1000 + 1, rounds: 1000).isWithinTolerance(of: minimum) &&
                  !RecordsAverage(total: Int128(Int.max) * 999 + 1, rounds: 999).isWithinTolerance(of: minimum),
                  "Strict average boundary holds even when all values round identically at large magnitudes")
        let fraction = RecordsAverage(total: 125, rounds: 100)
        try check(RecordsFormatting.detail(for: .bestAverage, outcome: .record(.groupAverage(fraction), holders: [a.playerID]),
                                           locale: Locale(identifier: "fr_FR")) == "1,2 average",
                  "Group averages format using locale and nearest-even tie rounding")

        let rounds = (1...10).map {
            RecordsHistory.Round(gameID: id(50), number: $0, createdAt: date($0),
                                 totals: [.init(playerID: a.playerID, points: .max)], levelSeven: [])
        }
        let overflow = RecordsStatistics(history: .init(source: .group, playerIDs: [a.playerID],
                                                        completedGames: [], completedRounds: rounds))
        try check(overflow[.bestAverage] == .unavailable(.numericOverflow) &&
                  overflow[.bestSingleRound] == .record(.points(.max), holders: [a.playerID]),
                  "Unrepresentable accumulation is explicit and exact independent records survive")
    }

    private static func malformedHistory() throws {
        let good = game(40, players: [a, b], rounds: [([0, 5], 7, 5)])
        try rejects(.duplicateGame, [good, good])
        try rejects(.invalidGameDate, [game(41, players: [a, b], rounds: [],
                                            status: .completed(at: Date(timeIntervalSince1970: .infinity)))])
        try rejects(.invalidParticipants, [game(40, players: [a, a], rounds: [])])
        try rejects(.invalidRounds, [game(40, players: [a, b], rounds: [([0, 5], 7, 5)], roundCount: 2)])
        try rejects(.invalidRounds, [game(40, players: [a, b], rounds: [([0, 5], 6, 5), ([0, 5], 7, 6)])])
        try rejects(.invalidHand, [game(40, players: [a, b], rounds: [([0], 1, 5)])])
        try rejects(.invalidHand, [game(40, players: [a, b], rounds: [([-1, 0], 1, 5)])])
        try rejects(.invalidHand, [game(40, players: [a, b], rounds: [([0, 0], 8, 5)])])
        let wrongRound = History.Round(record: GroupGameRound(id: .init(gameID: id(99), number: 1), hands: []),
                                       recordCreatedAt: nil)
        let wrongParent = History.Game(scope: owner, id: good.id, status: good.status, createdAt: good.createdAt,
                                       participants: good.participants, roundCount: 1, rounds: [wrongRound])
        try rejects(.invalidRounds, [wrongParent])
    }

    private static func scopeIsolation() throws {
        let other = GroupSummary.Scope(id: owner.id, zoneOwner: "different owner", isOwner: false)
        let first = game(10, players: [a, b], rounds: [([0, 9], 7, 5)])
        let second = game(10, players: [a, b], rounds: [([9, 0], 7, 5)], scope: other)
        let one = try calculate([first])
        let two = try calculate([second], scope: other)
        let empty = try calculate([], scope: other)
        let repeated = try calculate([first])
        try check(one == repeated && one.scope != two.scope && empty.statistics.gameWinCounts.isEmpty &&
                  one.statistics.gameWinCounts == [a.playerID: 1] && two.statistics.gameWinCounts == [b.playerID: 1],
                  "Same group, game and player UUIDs in different scopes keep separate results")
        try rejects(.wrongScope, [first, second])

        let personal = PlayerProfile(name: a.displayName)
        personal.id = a.playerID
        let game = Game(title: "Disposable Personal", players: [personal])
        game.completedAt = date(5)
        try check(LifetimeRecords(players: [personal], games: [game]).gameWinCounts == [a.playerID: 1] &&
                  two.statistics.gameWinCounts == [b.playerID: 1], "Personal and group calls have no shared state")
        for (games, rounds, expected) in [(0, 0, "0 completed games · 0 completed rounds"),
                                           (1, 1, "1 completed game · 1 completed round"),
                                           (2, 2, "2 completed games · 2 completed rounds")] {
            try check(RecordsFormatting.summary(games: games, rounds: rounds) == expected, "Summary pluralization")
        }
    }

    private static func game(
        _ key: UInt8, players: [GroupGameParticipant], rounds: [(points: [Int], handCount: Int, date: Int?)],
        scope: GroupSummary.Scope = owner, status: History.Game.Status = .completed(at: date(100)),
        createdAt: Int? = nil, roundCount: Int? = nil, reverseRounds: Bool = false
    ) -> History.Game {
        let gameID = id(key)
        let values = rounds.enumerated().map { index, fixture in
            let points = Dictionary(zip(players.map(\.playerID), fixture.points), uniquingKeysWith: { first, _ in first })
            let hands = (0..<fixture.handCount).map { GroupGameHand(number: $0 + 1, scores: points) }
            return History.Round(record: GroupGameRound(id: .init(gameID: gameID, number: index + 1), hands: hands),
                                 recordCreatedAt: fixture.date.map(date))
        }
        return History.Game(scope: scope, id: gameID, status: status, createdAt: date(createdAt ?? Int(key)),
                            participants: players, roundCount: roundCount ?? rounds.count,
                            rounds: reverseRounds ? Array(values.reversed()) : values)
    }

    private static func calculate(_ games: [History.Game], scope: GroupSummary.Scope = owner,
                                  names: [UUID: String] = [:]) throws -> GroupRecordsAdapter.Result {
        try GroupRecordsAdapter.calculate(.init(scope: scope, games: games, rosterNames: names))
    }

    private static func rejects(_ issue: GroupRecordsAdapter.Issue, _ games: [History.Game]) throws {
        do { _ = try calculate(games) }
        catch let actual as GroupRecordsAdapter.Issue where actual == issue { return }
        throw Failure(message: "Expected \(issue)")
    }

    private static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }

    private static func date(_ seconds: Int) -> Date { Date(timeIntervalSince1970: Double(seconds)) }

    private static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw Failure(message: message) }
    }
}
