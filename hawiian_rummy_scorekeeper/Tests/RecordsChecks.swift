import Foundation
import SwiftData

@main
@MainActor
struct RecordsChecks {
    struct Failure: Error { let message: String }

    static func main() throws {
        try eligibilityAndStreaks()
        try averageThresholdAndPrecision()
        try emptyAndDetachedEntries()
        try identityAndEdits()
        try persistedScoresBeyondInt()
        print("Personal Records characterization passed")
    }

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw Failure(message: message) }
    }

    static func game(_ players: [PlayerProfile], scores: [[Int]], startingAt start: Int,
                     complete: Bool = true, lastRoundPartial: Bool = false) -> Game {
        let game = Game(title: "Disposable Records", players: players)
        game.rounds = scores.enumerated().map { index, points in
            let date = Date(timeIntervalSince1970: Double(start + index))
            let round = GameRound(number: index + 1, game: game, players: players)
            round.createdAt = date
            let completeRound = index < scores.count - 1 || !lastRoundPartial
            let hand = LevelResult(levelNumber: completeRound ? 7 : 1)
            hand.entries = zip(round.orderedParticipants, points).map { ScoreEntry(score: $0.1, participant: $0.0) }
            round.levels = [hand]
            if completeRound { round.completedAt = date }
            return round
        }
        if complete { game.completedAt = Date(timeIntervalSince1970: Double(start + scores.count)) }
        return game
    }

    static func eligibilityAndStreaks() throws {
        let a = PlayerProfile(name: "Zoe")
        let b = PlayerProfile(name: "Amy")
        let c = PlayerProfile(name: "Bea")
        let unused = PlayerProfile(name: "Unused")
        let first = game([a, b], scores: [[1, 1]], startingAt: 1)
        let sittingOut = game([b, c], scores: [[3, 2]], startingAt: 2, complete: false)
        let unfinished = game([a, b, c], scores: [[0, 4, 5], [6, 1, 5], [50, 0, 0]],
                              startingAt: 3, complete: false, lastRoundPartial: true)
        let partial = game([a, b], scores: [[2, 9], [20, 0]], startingAt: 8, lastRoundPartial: true)
        let scoreless = game([b, c], scores: [], startingAt: 10)
        let history = LifetimeRecords(players: [a, unused, c, b],
                                      games: [partial, unfinished, scoreless, sittingOut, first])

        try check(history.completedGameCount == 3 && history.completedRoundCount == 5, "Distinct game and round eligibility")
        try check(history.gameWinCounts == [a.id: 1, b.id: 3, c.id: 1], "Game tie, scoreless game and partial final game total")
        try check(history.gameWinsRecord == RecordResult(holders: ["Amy"], detail: "3 game wins"), "Most game wins")
        try check(history.roundWinsRecord == RecordResult(holders: ["Zoe"], detail: "3 round wins"), "Lowest round score earns full win")
        try check(history.bestSingleRoundRecord == RecordResult(holders: ["Zoe"], detail: "0 points"), "Lowest total and valid zero")
        try check(history.mostRoundsRecord == RecordResult(holders: ["Amy"], detail: "5 rounds"), "Rounds played counts only qualifying appearances")
        try check(history.longestStreakRecord == RecordResult(holders: ["Zoe"], detail: "2 rounds in a row"), "Cross-game tie and absence continue a streak, played loss resets")
        try check(history.levelSevenRecord == RecordResult(holders: ["Zoe"], detail: "0 points"), "Level 7 from qualifying rounds only")
        try check(history.bestAverageRecord.detail == "No one qualifies yet", "Small histories do not qualify for average")
        try check(history.rows.map { $0.player.id } == [a.id, c.id, b.id], "Row input order and exclusion of players without rounds")

        let tie = LifetimeRecords(players: [a, b], games: [first])
        try check(tie.gameWinsRecord == RecordResult(holders: ["Amy", "Zoe"], detail: "1 game win"), "Game winners and alphabetical holder order")
        try check(tie.roundWinsRecord == RecordResult(holders: ["Amy", "Zoe"], detail: "1 round win"), "Round tied winners")
        try check(tie.levelSevenRecord == RecordResult(holders: ["Amy", "Zoe"], detail: "1 point"), "Tied Level 7 record")
        try check(tie.bestSingleRoundRecord == tie.levelSevenRecord, "Tied single round")
        try check(tie.mostRoundsRecord.detail == "1 round", "One round")
        try check(tie.longestStreakRecord.detail == "1 round in a row", "One-round streak")
    }

    static func averageThresholdAndPrecision() throws {
        let a = PlayerProfile(name: "Nine")
        let b = PlayerProfile(name: "Ten")
        let c = PlayerProfile(name: "Eleven")
        let games = [
            game([a], scores: Array(repeating: [0], count: 9), startingAt: 0),
            game([b], scores: Array(repeating: [3], count: 9) + [[4]], startingAt: 10),
            game([c], scores: Array(repeating: [4], count: 11), startingAt: 20)
        ]
        let ten = LifetimeRecords(players: [a, b, c], games: games)
        try check(ten.bestAverageRecord == RecordResult(holders: ["Ten"], detail: "\(3.1.formatted(.number.precision(.fractionLength(1)))) average"),
                  "Nine excluded, ten and eleven qualify, winning average is rounded using the current locale")
        try check(LifetimeRecords(players: [a, c], games: [games[0], games[2]]).bestAverageRecord.holders == ["Eleven"],
                  "Eleven qualifies independently")

        let minimum = PlayerProfile(name: "Minimum")
        let below = PlayerProfile(name: "Below tolerance")
        let boundary = PlayerProfile(name: "At tolerance")
        let above = PlayerProfile(name: "Above tolerance")
        let common = game([minimum, below, boundary, above],
                          scores: [[0, 1, 1, 1]] + Array(repeating: [0, 0, 0, 0], count: 998), startingAt: 100)
        let lastTwo = game([minimum, below, boundary], scores: [[0, 0, 0]], startingAt: 1_200)
        let final = game([below], scores: [[0]], startingAt: 1_300)
        let records = LifetimeRecords(players: [minimum, below, boundary, above], games: [common, lastTwo, final])
        let byName = Dictionary(uniqueKeysWithValues: records.rows.map { ($0.player.name, $0.average) })
        try check(byName[below.name] == 1.0 / 1001 && byName[boundary.name] == 0.001 &&
                  byName[above.name] == 1.0 / 999, "Fixtures straddle the strict Double boundary")
        try check(records.bestAverageRecord.holders == [below.name, minimum.name], "Strictly less than 0.001 earns a tie")
        let precision = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(1))
        try check(byName.values.allSatisfy { $0.formatted(precision) == 0.0.formatted(precision) },
                  "Identical display rounding does not confer a tie")
    }

    static func emptyAndDetachedEntries() throws {
        let empty = LifetimeRecords(players: [], games: [])
        try check([empty.gameWinsRecord, empty.roundWinsRecord, empty.longestStreakRecord].allSatisfy {
            $0 == RecordResult(detail: "No record yet")
        }, "Zero wins and empty streak")
        try check(empty.bestAverageRecord.detail == "No one qualifies yet" &&
                  empty.bestSingleRoundRecord.detail == "No completed rounds yet" &&
                  empty.mostRoundsRecord.detail == "No completed rounds yet" &&
                  empty.levelSevenRecord.detail == "No Level 7 scores yet", "Empty messages")

        let player = PlayerProfile(name: "Linked")
        let other = PlayerProfile(name: "Detached")
        let history = game([player, other], scores: [[7, 1]], startingAt: 1)
        history.sortedRounds.first?.orderedParticipants.last?.player = nil
        let records = LifetimeRecords(players: [player], games: [history])
        try check(records.levelSevenRecord == RecordResult(detail: "1 point"),
                  "Detached minimum still counts as an observed Level 7 value without a holder")
        try check(records.roundWinsRecord.detail == "No record yet" && records.rows.first?.roundWins == 0,
                  "Detached round winner prevents the linked loser from receiving a win")
    }

    static func identityAndEdits() throws {
        let schema = Schema([PlayerProfile.self, Game.self, GameRound.self, RoundParticipant.self, LevelResult.self, ScoreEntry.self])
        let store = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let context = store.mainContext
        let a = PlayerProfile(name: "Former")
        let b = PlayerProfile(name: "Other")
        let active = game([a, b], scores: [[1, 3]], startingAt: 1, complete: false)
        let finished = game([a, b], scores: [[1, 3]], startingAt: 2)
        context.insert(active)
        context.insert(finished)
        try context.save()
        let records = LifetimeRecords(players: [a, b], games: [active, finished])

        try PersonalPlayers.rename(a, to: "Current", in: context)
        try PersonalPlayers.retire(a, in: context)
        try check(records.gameWinsRecord.holders == ["Current"] && records.roundWinsRecord.holders == ["Current"],
                  "Retirement keeps history, current name is used")
        let restored = try PersonalPlayers.restore(a, in: context)
        try check(restored.id == a.id && records.gameWinsRecord.holders == ["Current"] &&
                  finished.sortedRounds.first?.orderedParticipants.first?.displayName == "Former", "Restore preserves identity and snapshots")
        let earlier = LifetimeRecords(players: [a, b], games: [active, finished])
        for game in [active, finished] {
            guard let round = game.sortedRounds.first, let first = round.orderedParticipants.first,
                  let second = round.orderedParticipants.last else { throw Failure(message: "Missing fixture round") }
            try GameRules.save(scores: [first.id: 8, second.id: 2], for: 7, in: round, context: context)
        }
        try check(earlier.gameWinsRecord.holders == ["Other"] && earlier.roundWinsRecord.holders == ["Other"] &&
                  earlier.levelSevenRecord.holders == ["Other"], "Existing wrapper reads active and completed corrections")
        let visible = LifetimeRecords(players: [a], games: [active])
        try check(visible.completedGameCount == 0 && visible.completedRoundCount == 1 &&
                  visible.levelSevenRecord.holders.isEmpty, "Caller-filtered games and profiles remain excluded")

        let duplicate = PlayerProfile(name: "Current")
        let tie = game([a, duplicate], scores: [[2, 2]], startingAt: 3)
        try check(LifetimeRecords(players: [a, duplicate], games: [tie]).gameWinsRecord.holders == ["Current", "Current"],
                  "Identical names remain separate holders")
        let reused = PlayerProfile(name: "Former")
        try check(LifetimeRecords(players: [a, reused], games: [finished]).rows.map { $0.player.id } == [a.id],
                  "A reused former name does not inherit past participation")
    }

    private static func persistedScoresBeyondInt() throws {
        let schema = Schema([PlayerProfile.self, Game.self, GameRound.self, RoundParticipant.self, LevelResult.self, ScoreEntry.self])
        let store = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let context = store.mainContext
        let players = ["Amy", "Bea", "Zoe"].map { PlayerProfile(name: $0) }
        let game = Game(title: "Wide scores", players: players)
        context.insert(game)
        let firstRound = GameRules.createRound(in: game)
        let ids = firstRound.orderedParticipants.map(\.id)
        for hand in LevelDefinition.all {
            let input: [String] = switch hand.number {
            case 1: Array(repeating: String(Int.max), count: players.count)
            case 2: ["1", "1", "2"]
            default: ["0", "0", "0"]
            }
            let values = Dictionary(uniqueKeysWithValues: zip(ids, input))
            guard let scores = GameRules.parsedScores(for: ids, values: values) else {
                throw Failure(message: "Accepted score values failed to parse")
            }
            try GameRules.save(scores: scores, for: hand.number, in: firstRound, context: context)
        }
        let secondRound = GameRules.createRound(in: game)
        let ordinary = Dictionary(uniqueKeysWithValues: zip(secondRound.orderedParticipants.map(\.id), [3, 3, 0]))
        try GameRules.save(scores: ordinary, for: 1, in: secondRound, context: context)

        let readContext = ModelContext(store)
        guard let savedGame = try readContext.fetch(FetchDescriptor<Game>()).first,
              let savedFirstRound = savedGame.sortedRounds.first, let savedSecondRound = savedGame.sortedRounds.last,
              let savedPlayers = savedGame.players else { throw Failure(message: "Missing persisted scores") }
        let wide = Int128(Int.max)
        let standings = GameRules.standings(for: savedFirstRound)
        try check(standings.map(\.total) == [wide + 1, wide + 1, wide + 2] && standings.map(\.rank) == [1, 1, 3],
                  "Persisted Int.max plus one preserves exact round totals and ties")
        try check(GameRules.standings(for: savedSecondRound).map(\.total) == [0, 3, 3], "Ordinary active-round totals")
        let overall = GameRules.gameStandings(for: savedGame)
        try check(overall.map { $0.0.name } == ["Zoe", "Amy", "Bea"] &&
                  overall.map { $0.1 } == [wide + 2, wide + 4, wide + 4] && overall.map { $0.2 } == [1, 2, 2],
                  "Overall totals span both rounds and retain tied ranks")

        savedGame.completedAt = .now
        try readContext.save()
        let records = LifetimeRecords(players: savedPlayers, games: [savedGame])
        try check(records.gameWinsRecord.holders == ["Zoe"] &&
                  records.bestSingleRoundRecord == RecordResult(holders: ["Amy", "Bea"], detail: "\(wide + 1) points"),
                  "Personal Records keeps exact wide points and counts the partial final round only toward the game")
        let correction = PersonalScoreTarget(round: savedFirstRound, hand: 2, purpose: .completedCorrection)
        let firstRoundIDs = savedFirstRound.orderedParticipants.map(\.id)
        let corrected = Dictionary(uniqueKeysWithValues: zip(firstRoundIDs, [0, 1, 4]))
        try check(correction.isAvailable, "Completed personal hand accepts a historical correction")
        try GameRules.save(scores: corrected, for: correction.hand, in: savedFirstRound, context: readContext)
        let correctedOverall = GameRules.gameStandings(for: savedGame)
        try check(correctedOverall.map { $0.1 } == [wide + 3, wide + 4, wide + 4] &&
                  correctedOverall.map { $0.0.name } == ["Amy", "Bea", "Zoe"] &&
                  records.gameWinsRecord.holders == ["Amy"] &&
                  records.bestSingleRoundRecord == RecordResult(holders: ["Amy"], detail: "\(Int.max) points"),
                  "Completed standings and Records recompute the exact result after correcting an earlier round")
        print("Personal standings overflow and historical correction checks passed")
    }
}
