import CloudKit
import Foundation
import SwiftData

@main
struct GroupGameChecks {
    static func main() async throws {
        try await groupGameNaming()
        try await renameWithOpenScoreDrafts()
        try await renameRacingPreparedScore()
        try await renameRacingAmbiguousScoreRetry()
        if CommandLine.arguments.contains("--naming") {
            print("Game naming checks passed (simulated CloudKit transport).")
            return
        }
        try RecordsPresentationChecks.run()
        try GroupRecordsChecks.run()
        try await GroupRecordsHistoryChecks.run()
        try personalScoresheet()
        try personalHandCorrections()
        try scoresheetRoundSelection()
        try await identityAndLifecycle()
        try await scoringSession()
        try await directGroupCorrections()
        try await correctionWithNewerReadback()
        try await personalPlayerBatchCopies()
        try await scoringProgression()
        try await offlineJournal()
        try await syncReplayAndRecovery()
        try await syncReservationAndThrottling()
        try await syncWakesWhenCooldownExpiresDuringScan()
        try await syncHonorsRetryAfterFailedDeadlineSave()
        try await syncIsolatesUnreadableJournalRows()
        try await syncStopsOnConflicts()
        try await conflictReviewChecks()
        try await ownerReassignment()
        try await ownerCancellation()
        try await ownerDeletion()
        try await staleAndFailedWrites()
        try await lostAcknowledgmentsAndAccess()
        try await retryVerificationPreflight()
        try await historyAndSelection()
        print("Group game checks passed (simulated CloudKit transport).")
    }

    private static func groupGameNaming() async throws {
        let fixture = Fixture()
        let owner = fixture.games(.owner, account: "owner")
        let member = fixture.games(.editor, account: "member")
        let other = fixture.games(.editor, account: "other", participantID: "other-participant")
        let reader = fixture.games(.reader, account: "member")
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let suggested = Game.defaultTitle(for: date)
        let name = Game.titleForCreation(" \n Family Night \t", suggestedTitle: suggested)
        let first = GroupGameOperation.create(groupID: fixture.id, gameID: UUID(), playerIDs: fixture.playerIDs, title: name)
        let firstReceipt = try await member.perform(first)
        try check(try await member.perform(first) == firstReceipt, "Named creation recovers the original receipt")
        let active = try await owner.load(first.gameID)
        try check(active.header.title == "Family Night", "The custom name syncs to the other account")

        let blank = Game.titleForCreation(" \n\t ", suggestedTitle: suggested)
        let second = GroupGameOperation.create(groupID: fixture.id, gameID: UUID(), playerIDs: fixture.playerIDs, title: blank)
        _ = try await member.perform(second)
        let secondGame = try await other.load(second.gameID)
        let numbered = Game.nextDefaultTitle(for: date, existingTitles: [name, blank])
        try check(secondGame.header.title == suggested && Game.titleForCreation(nil, suggestedTitle: numbered) == "\(suggested) · Game 2",
                  "Group and personal creation share blank fallback and numbered default names")
        let personal = Game(title: name, players: [])
        personal.title = try require(Game.normalizedTitle("  New personal name  "), "The personal rename is valid")
        try check(personal.title == "New personal name" && Game.normalizedTitle("\n \t") == nil,
                  "Personal rename still trims input and rejects blank names")

        let legacy = fixture.creation()
        _ = try await member.perform(legacy)
        let legacyGame = try await owner.load(legacy.gameID)
        let legacyAction = try JSONEncoder().encode(legacy.action)
        let encodedHeader = try JSONEncoder().encode(legacyGame.header)
        try check(legacyGame.header.title == nil &&
                  (try JSONDecoder().decode(GroupGameHeader.self, from: encodedHeader)).title == nil &&
                  !String(decoding: legacyAction, as: UTF8.self).contains("title"),
                  "Legacy headers decode without a title and legacy creation fingerprints keep their original payload")
        let legacyHand = scored(1, points: 5, legacyGame)
        _ = try await member.perform(change(legacyGame, .saveHand(round: 1, hand: legacyHand)))
        let scoredLegacy = try await owner.load(legacy.gameID)
        try check(scoredLegacy.header.title == nil && scoredLegacy.rounds.first?.hands == [legacyHand],
                  "An unnamed legacy game stays playable")
        _ = try await owner.perform(change(scoredLegacy, .rename(title: "Legacy Game")))
        let namedLegacy = try await member.load(legacy.gameID)
        try check(namedLegacy.header.title == "Legacy Game" && namedLegacy.rounds == scoredLegacy.rounds,
                  "The first rename of an unnamed game preserves its existing scores")

        _ = try await owner.perform(change(active, .reassignScorekeeper(participantKey: fixture.scorekeeperKey("other-participant"))))
        let reassigned = try await other.load(first.gameID)
        let rename = change(reassigned, .rename(title: "  Finals Night  "))
        try await expect(GroupGameError.renameNotAuthorized, "An unrelated member cannot rename even as scorekeeper") {
            _ = try await other.perform(rename)
        }
        try await expect(GroupRosterError.notAuthorized, "A creator with read-only permission cannot write") {
            _ = try await reader.perform(rename)
        }
        var membershipChecks = 0
        let revoked = fixture.games {
            membershipChecks += 1
            guard membershipChecks == 1 else { throw GroupRosterError.accessLost }
            return try await member.authorize()
        }
        let beforeRevocation = fixture.transport.commits
        try await expect(GroupRosterError.accessLost, "Rename rechecks membership before writing") {
            _ = try await revoked.perform(rename)
        }
        try check(fixture.transport.commits == beforeRevocation, "A revoked member writes neither the title nor a receipt")
        try await expect(GroupGameError.invalidTitle, "The mutation rejects a blank rename") {
            _ = try await member.perform(change(reassigned, .rename(title: " \n ")))
        }
        let renamed = try await member.perform(rename)
        let activeReadback = try await other.load(first.gameID)
        try check(activeReadback.header.title == "Finals Night" && activeReadback.header.scorekeeperKey == reassigned.header.scorekeeperKey,
                  "An approved creator can rename after reassignment without changing the scorekeeper")
        try await expect(GroupGameError.notScorekeeper, "Creator naming access does not grant scoring access") {
            _ = try await member.perform(change(activeReadback, .complete))
        }

        let hand = scored(1, points: 4, activeReadback)
        fixture.transport.beforeSave = {
            _ = try await other.perform(change(activeReadback, .saveHand(round: 1, hand: hand)))
        }
        try await expect(GroupGameError.staleGame, "Rename cannot overwrite a concurrent scoring write") {
            _ = try await owner.perform(change(activeReadback, .rename(title: "Stale name")))
        }
        let scoredGame = try await owner.load(first.gameID)
        try check(scoredGame.header.title == "Finals Night" && scoredGame.rounds[0].hands == [hand],
                  "The concurrent score and last saved name both survive")
        _ = try await other.perform(change(scoredGame, .complete))
        let finished = try await owner.load(first.gameID)
        _ = try await member.perform(change(finished, .rename(title: "Completed by the group")))
        let renamedByCreator = try await owner.load(first.gameID)
        try check(renamedByCreator.header.title == "Completed by the group" && renamedByCreator.rounds == finished.rounds,
                  "An approved creator can rename their completed game after scorekeeper reassignment")
        let completedRename = change(renamedByCreator, .rename(title: "Championship"))
        fixture.transport.afterSave = { throw GroupAtomicWriteError.unconfirmed(CKError(.networkFailure)) }
        let completedReceipt = try await owner.perform(completedRename)
        let recoveredCompleted = try await owner.perform(completedRename)
        let recoveredActive = try await member.perform(rename)
        try check(recoveredCompleted == completedReceipt && recoveredActive == renamed,
                  "Active and completed rename receipts remain recoverable after later writes")
        let completed = try await other.load(first.gameID)
        let headers = fixture.transport.records.values.filter { GroupGameStore.gameUUID($0.record.recordID) != nil }
        let history = try await other.list { Array(headers) }
        try check(history.first { $0.id == first.gameID }?.title == "Championship" && completed.header.title == "Championship" &&
                  completed.header.status == .completed && completed.header.completedAt == finished.header.completedAt &&
                  completed.header.participants == finished.header.participants && completed.header.creatorKey == finished.header.creatorKey &&
                  completed.header.scorekeeperKey == finished.header.scorekeeperKey && completed.header.roundCount == finished.header.roundCount &&
                  completed.rounds == finished.rounds && completed.standings().map(\.total) == finished.standings().map(\.total) &&
                  completed.standings().map(\.rank) == finished.standings().map(\.rank),
                  "The owner can rename a completed game and other accounts see the same scores, snapshots, and results")
        try await expect(GroupGameError.invalidTransition, "Completed scores remain immutable after renaming") {
            _ = try await other.perform(change(completed, .saveHand(round: 1, hand: scored(1, points: 8, completed))))
        }
        _ = try await owner.perform(change(completed, .delete))
        let tombstone = try await fixture.transport.record(for: owner.gameID(first.gameID))
        try check(tombstone?.record["title"] == nil, "Deletion removes the title and handles rename receipts")
        _ = try await owner.perform(change(secondGame, .cancel))
        let cancelled = try await owner.load(second.gameID)
        _ = try await owner.perform(change(cancelled, .rename(title: "Cancelled meetup")))
        let renamedCancelled = try await member.load(second.gameID)
        try check(renamedCancelled.header.title == "Cancelled meetup" && renamedCancelled.header.cancelledAt == cancelled.header.cancelledAt,
                  "The owner can rename a cancelled game while preserving its status")
    }

    private static func renameWithOpenScoreDrafts() async throws {
        let fixture = Fixture()
        let member = fixture.games(.editor, account: "member")
        let owner = fixture.games(.owner, account: "owner")
        let create = fixture.creation()
        _ = try await member.perform(create)
        let initial = try await member.load(create.gameID)
        _ = try await member.perform(change(initial, .saveHand(round: 1, hand: scored(1, points: 1, initial))))
        let directory = try temporaryJournalDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try journalGame(in: directory, fixture: fixture, gameID: create.gameID)
        let scoring = GroupGameScoring(hasGroup: { true }, load: {
            let (game, access) = try await member.loadWithAccess(create.gameID)
            return .init(game: game, access: access, scorekeeperName: "You")
        }, perform: member.perform, journal: { journal }, receipt: member.receipt(for:))
        scoring.online = true
        await scoring.refresh()
        scoring.beginScores(round: 1, hand: 2)
        scoring.updateScore(for: fixture.playerIDs[0], value: "17")
        scoring.beginCorrection(round: 1, hand: 1)
        scoring.updateScore(for: fixture.playerIDs[1], value: "23")
        let version = try require(scoring.renameHeader?.version, "The creator sees Rename while entering scores")
        let originalDraft = try require(scoring.draft, "The correction draft is open")
        let suspended = try require(scoring.suspendedEntry, "The original draft is suspended")
        scoring.online = false
        let writes = fixture.transport.commits
        await scoring.rename(to: "Offline rename", from: version)
        try check(!scoring.canRename && scoring.changeIssue == "Connect to iCloud to rename this game." &&
                  fixture.transport.commits == writes && (try journal.load())?.operations.isEmpty == true,
                  "Offline rename gives a connection message and queues no write")
        scoring.online = true
        await scoring.refresh()
        await scoring.rename(to: "Open score entry", from: version)
        try check(scoring.navigationTitle == "Open score entry" && scoring.draft?.id == originalDraft.id &&
                  scoring.draft?.values == originalDraft.values && scoring.canSaveDraft &&
                  scoring.suspendedEntry?.id == suspended.id && scoring.suspendedEntry?.values == suspended.values,
                  "Rename keeps the visible correction and suspended score-entry values and allows saving")
        await scoring.saveDraft()
        try check(scoring.draft?.id == suspended.id && scoring.draft?.values == suspended.values && !scoring.draftNeedsReview,
                  "Saving the correction resumes the same score-entry draft")

        let current = try await member.load(create.gameID)
        scoring.online = false
        scoring.updateScore(for: fixture.playerIDs[1], value: "5")
        await scoring.saveDraft()
        let queued = try require(journal.load()?.operations.first, "Offline scoring is still durable")
        _ = try await owner.perform(change(current, .rename(title: "Renamed on another device")))
        scoring.online = true
        await scoring.retry()
        let later = try require(journal.load(), "The offline score remains in the journal")
        try check(later.needsReview && later.operations.first?.request == queued.request,
                  "A concurrent remote rename leaves queued scores intact in the existing review flow")
    }

    private static func personalScoresheet() throws {
        let schema = Schema([Game.self, GameRound.self, PlayerProfile.self, RoundParticipant.self,
                             LevelResult.self, ScoreEntry.self])
        let container = try ModelContainer(for: schema, configurations: .init(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let context = container.mainContext
        let longName = "Alexandria With a Long Historical Player Name"
        let players = ["Wendy", longName, "Wendy"].map { PlayerProfile(name: $0) }
        let game = Game(title: "Disposable Personal Scoresheet", players: players)
        context.insert(game)
        let first = GameRules.createRound(in: game)
        let ids = first.orderedParticipants.map(\.id)

        func save(_ scores: [Int], hand: Int) throws {
            try GameRules.save(scores: Dictionary(uniqueKeysWithValues: zip(ids, scores)),
                               for: hand, in: first, context: context)
        }

        try save([5, 9, 15], hand: 2)
        try save([0, 2, 0], hand: 1)
        players[1].name = "Renamed after Round 1"
        let second = GameRules.createRound(in: game)
        let secondIDs = second.orderedParticipants.map(\.id)
        let empty = GameplayScorecard(personal: second)
        try check(empty.columns.map(\.total) == ["0", "0", "0"] && !empty.columns.contains(where: \.isLeader),
                  "An empty round shows zero totals without marking anyone as ahead")
        try GameRules.save(scores: Dictionary(uniqueKeysWithValues: zip(secondIDs, [3, 4, 5])),
                           for: 1, in: second, context: context)

        let initial = GameplayScorecard(personal: first)
        try check(initial.columns.map(\.id) == ids && initial.columns.map(\.name) == ["Wendy", longName, "Wendy"],
                  "Personal scores use historical name snapshots and keep duplicate names in distinct columns")
        try check(initial.hands.map(\.number) == LevelDefinition.all.map(\.number) &&
                  initial.hands[0].scores[ids[0]] == 0 && initial.hands[0].scores[ids[2]] == 0 &&
                  initial.hands[2].scores[ids[0]] == nil && initial.columns.map(\.total) == ["5", "11", "15"],
                  "The sheet orders hands numerically and distinguishes saved zeroes from unplayed hands")

        try save([5, 9, 5], hand: 2)
        let corrected = GameplayScorecard(personal: first)
        try check(corrected.hands[1].scores[ids[2]] == 5 && corrected.columns.filter(\.isLeader).map(\.id) == [ids[0], ids[2]] &&
                  corrected.columns.map(\.total) == ["5", "11", "5"] &&
                  GameplayScorecard(personal: second).columns.map(\.total) == ["3", "4", "5"] &&
                  GameplayStanding.personalOverall(game).map(\.total) == ["8", "10", "15"],
                  "A saved correction updates only the selected round and existing overall totals, including tied leaders")
    }

    private static func scoresheetRoundSelection() throws {
        var selection = ScoresheetRoundSelection()
        try check(selection.displayedRound(current: 2, available: [1, 2]) == 2, "The scoresheet defaults to the active round")
        selection.select(1, current: 2)
        try check(selection.displayedRound(current: 3, available: [1, 2, 3]) == 1 &&
                  selection.displayedRound(current: 3, available: [2, 3]) == 3,
                  "Viewing a previous round survives progression and falls back if the round is unavailable")
        selection.select(3, current: 3)
        try check(selection.displayedRound(current: 25, available: Array(1...25)) == 25,
                  "Selecting the active round follows future progression without a fixed round limit")
    }

    private static func personalHandCorrections() throws {
        let schema = Schema([Game.self, GameRound.self, PlayerProfile.self, RoundParticipant.self,
                             LevelResult.self, ScoreEntry.self])
        let container = try ModelContainer(for: schema, configurations: .init(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let context = container.mainContext
        let players = ["Wendy", "David"].map { PlayerProfile(name: $0) }
        let game = Game(title: "Disposable Corrections", players: players)
        context.insert(game)
        let earlier = GameRules.createRound(in: game)

        func save(_ scores: [Int], in round: GameRound, hand: Int) throws {
            try GameRules.save(scores: Dictionary(uniqueKeysWithValues: zip(round.orderedParticipants.map(\.id), scores)),
                               for: hand, in: round, context: context)
        }

        for hand in LevelDefinition.all { try save([1, 2], in: earlier, hand: hand.number) }
        let earlierCompletedAt = earlier.completedAt
        let current = GameRules.createRound(in: game)
        try save([5, 4], in: current, hand: 1)
        try save([3, 1], in: current, hand: 2)
        let next = PersonalScoreTarget(round: current, hand: 3, purpose: .enter)
        let currentIDs = current.orderedParticipants.map(\.id)
        var currentDraft = [currentIDs[0]: "6"]
        let unplayed = PersonalScoreTarget(round: current, hand: 3, purpose: .activeCorrection)
        let latest = PersonalScoreTarget(round: current, hand: 2, purpose: .activeCorrection)
        let oldest = PersonalScoreTarget(round: current, hand: 1, purpose: .activeCorrection)
        let historical = PersonalScoreTarget(round: earlier, hand: 2, purpose: .activeCorrection)
        let laterHandID = current.sortedLevels.last?.id
        try check(next.isAvailable && !unplayed.isAvailable && latest.isAvailable && oldest.isAvailable && historical.isAvailable,
                  "Only recorded hands are offered for correction, including older and earlier-round hands")

        var cancelledDraft = oldest.originalValues
        cancelledDraft[current.orderedParticipants[0].id] = "99"
        try check(cancelledDraft != oldest.originalValues && oldest.isAvailable &&
                  GameplayScorecard(personal: current).columns.map(\.total) == ["8", "5"],
                  "Discarding a correction draft leaves the original scores and totals intact")
        try save([0, 2], in: latest.round, hand: latest.hand)
        try save([1, 4], in: oldest.round, hand: oldest.hand)
        try save([4, 0], in: historical.round, hand: historical.hand)
        let currentCard = GameplayScorecard(personal: current)
        try check(current.sortedLevels.map(\.levelNumber) == [1, 2] && current.sortedLevels.last?.id == laterHandID &&
                  currentCard.hands[1].scores[current.orderedParticipants[0].id] == 0 && next.isAvailable &&
                  !latest.isAvailable && earlier.completedAt == earlierCompletedAt && game.sortedRounds.count == 2,
                  "Corrections preserve round completion and progression and stale correction forms cannot overwrite changes")
        try check(currentCard.columns.map(\.total) == ["1", "6"] &&
                  GameplayScorecard(personal: earlier).columns.map(\.total) == ["10", "12"] &&
                  GameplayStanding.personalOverall(game).map(\.total) == ["11", "18"],
                  "Historical corrections update the selected round and overall standings")
        currentDraft[currentIDs[1]] = "7"
        let savedCurrent = try require(GameRules.parsedScores(for: currentIDs, values: currentDraft),
                                       "The current hand still accepts scores entered before the corrections")
        try GameRules.save(scores: savedCurrent, for: next.hand, in: next.round, context: context)
        try check(GameplayScorecard(personal: current).hands[2].scores == savedCurrent &&
                  PersonalScoreTarget(round: current, hand: 4, purpose: .enter).isAvailable,
                  "The original personal entry saves its pre-correction and post-correction values and advances")
        game.completedAt = .now
        let completed = PersonalScoreTarget(round: earlier, hand: 1, purpose: .completedCorrection)
        try check(completed.isAvailable && !next.isAvailable && !historical.isAvailable,
                  "Completed games keep their existing correction path and close the active score editor")
        try save([2, 2], in: completed.round, hand: completed.hand)
        try check(game.isComplete && earlier.completedAt == earlierCompletedAt &&
                  GameplayStanding.personalOverall(game).map(\.total) == ["18", "25"],
                  "A completed personal game can still correct a recorded hand")
    }

    private static func identityAndLifecycle() async throws {
        let fixture = Fixture()
        let owner = fixture.games(.owner, account: "owner")
        let member = fixture.games(.editor, account: "member")
        let reader = fixture.games(.reader, account: "reader")
        let create = fixture.creation()
        try await expect(GroupRosterError.notAuthorized, "Read-only members cannot create") {
            _ = try await reader.perform(create)
        }
        let first = try await member.perform(create)
        let original = try await owner.load(create.gameID)
        try check(first.revision == 1 && original.header.id == create.gameID &&
                  original.header.participants.map(\.playerID) == fixture.playerIDs, "Creation preserves IDs and participant order")
        let key = GroupRosterAccess(role: .editor, groupID: fixture.id, account: "member").creatorKey
        try check(original.header.creatorKey == key && original.header.scorekeeperKey == key, "Creator is the initial scorekeeper")
        try check(original.rounds.map(\.id) == [.init(gameID: create.gameID, number: 1)] &&
                  original.rounds.first?.hands == [], "Initial round is attached and empty")
        try check(try await reader.load(create.gameID) == original, "Approved read-only access can see the same game")

        try await expect(GroupGameError.notScorekeeper, "Group owner cannot change another scorekeeper’s game") {
            _ = try await owner.perform(change(original, .complete))
        }
        try await expect(GroupGameError.wrongGroup, "A different group cannot write an operation") {
            _ = try await Fixture().games(.owner, account: "owner").perform(create)
        }
        let firstPlayer = fixture.players[0]
        fixture.players[0] = GroupPlayerIdentity(
            id: firstPlayer.id, groupID: fixture.id, creatorKey: firstPlayer.creatorKey,
            displayName: "Renamed", retiredAt: .now, changeTag: "new"
        )
        try await expect(GroupGameError.invalidPlayers, "New games reject retired participants") {
            _ = try await owner.perform(fixture.creation())
        }
        try check(try await member.load(create.gameID) == original, "Existing game keeps frozen names and participants")
        try await expect(GroupGameError.invalidTransition, "An incomplete round cannot be skipped") {
            _ = try await member.perform(change(original, .startNextRound))
        }
        try await expect(GroupGameError.invalidScores, "Reject incomplete or invalid scores") {
            let invalid = GroupGameHand(number: 1, scores: [firstPlayer.id: -1])
            _ = try await member.perform(change(original, .saveHand(round: 1, hand: invalid)))
        }
        var snapshot = original
        for level in LevelDefinition.all {
            let hand = scored(level.number, points: 3, snapshot)
            _ = try await member.perform(change(snapshot, .saveHand(round: 1, hand: hand)))
            snapshot = try await member.load(create.gameID)
        }
        let advance = change(snapshot, .startNextRound)
        let advanced = try await member.perform(advance)
        try check(try await member.perform(advance) == advanced, "Retrying advancement returns its original receipt")
        try await expect(GroupGameError.staleGame, "A second advancement from the same revision cannot add a round") {
            _ = try await member.perform(change(snapshot, .startNextRound))
        }
        let next = try await owner.load(create.gameID)
        try check(next.rounds.map(\.id) == [.init(gameID: create.gameID, number: 1), .init(gameID: create.gameID, number: 2)] &&
                  next.rounds.first?.hands.count == LevelDefinition.all.count && next.rounds.last?.hands == [],
                  "Starting another round preserves prior scores and attaches exactly one new round")
        try check(next.header.participants == original.header.participants, "Retired participants can continue their existing game")
        let corrected = scored(1, points: 7, next)
        _ = try await member.perform(change(next, .saveHand(round: 1, hand: corrected)))
        let reviewed = try await owner.load(create.gameID)
        try check(reviewed.rounds.first?.hands.first == corrected && reviewed.rounds.last?.hands.isEmpty == true &&
                  reviewed.standings().map(\.total) == [25, 25] && reviewed.standings().map(\.rank) == [1, 1],
                  "A prior round can be corrected and tied players retain a shared first place")
        let readOnly = try await reader.loadWithAccess(create.gameID)
        let readOnlyDetail = GroupGameScoring.Detail(game: readOnly.0, access: readOnly.1, scorekeeperName: "Member")
        let priorRound = readOnlyDetail.game.rounds[0]
        let card = GameplayScorecard(group: priorRound, in: readOnlyDetail.game)
        try check(!readOnlyDetail.canScore && card.columns.map(\.id) == fixture.playerIDs &&
                  card.columns.filter(\.isLeader).count == 2 && card.columns.map(\.total) == ["25", "25"],
                  "Read-only access sees corrected scores in saved column order with both leaders")
    }

    private static func scoringSession() async throws {
        let fixture = Fixture()
        let member = fixture.games(.editor, account: "member")
        let owner = fixture.games(.owner, account: "owner")
        let create = fixture.creation()
        _ = try await member.perform(create)
        var submitted: [GroupGameOperation] = []
        var loseResponse = false
        var failLoad = false
        var revoked = false
        let access = try await member.authorize()
        let directory = try temporaryJournalDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = try journalGame(in: directory, fixture: fixture, gameID: create.gameID)
        let scoring = GroupGameScoring(hasGroup: { true }, load: {
            if revoked { throw GroupRosterError.accessLost }
            if failLoad { throw CKError(.networkUnavailable) }
            let game = try await member.load(create.gameID)
            return .init(game: game, access: access, scorekeeperName: "You")
        }, perform: { operation in
            submitted.append(operation)
            let authorized = fixture.games {
                if revoked { throw GroupRosterError.accessLost }
                return access
            }
            let receipt = try await authorized.perform(operation)
            if loseResponse { throw CKError(.networkFailure) }
            return receipt
        }, journal: { local }, receipt: member.receipt(for:))
        scoring.online = true
        await scoring.refresh()
        guard let original = scoring.detail?.game else { throw Failure("No initial scoring snapshot") }
        let observer = GroupGameScoring.Detail(
            game: try await owner.load(create.gameID), access: try await owner.authorize(), scorekeeperName: "Member"
        )
        try check(scoring.canScore && scoring.managementHeader == nil && !observer.canScore,
                  "A member scorekeeper can edit scores and cannot see owner controls")
        scoring.beginScores(round: 1, hand: 1)
        let first = fixture.playerIDs[0], second = fixture.playerIDs[1]
        scoring.updateScore(for: first, value: "9")
        scoring.updateScore(for: second, value: "-1")
        try check(!scoring.canSaveDraft, "Every participant needs a non-negative score")
        scoring.updateScore(for: second, value: "10")
        scoring.online = false
        try check(submitted.isEmpty && scoring.draft?.values[first] == "9", "The editor retains entered values across a connection change")
        scoring.online = true
        await scoring.refresh()

        let competingHand = scored(1, points: 3, original)
        _ = try await member.perform(change(original, .saveHand(round: 1, hand: competingHand)))
        await scoring.refresh()
        await scoring.saveDraft()
        try check(scoring.pending == nil && scoring.draftNeedsReview && !scoring.canSaveDraft &&
                  scoring.draft?.values[first] == "9" && scoring.savedDraftHand == competingHand,
                  "A refreshed snapshot leaves the stale editor open with the entered score and latest saved score")
        await scoring.saveDraft()
        try check(submitted.isEmpty, "A newer version requires explicit review")
        scoring.reviewDraft()
        loseResponse = true
        await scoring.saveDraft()
        guard let pending = scoring.pending else { throw Failure("The unconfirmed operation was lost") }
        try check(scoring.canRetry && scoring.draft == nil && pending.id == submitted[0].id &&
                  pending.expectedVersion?.revision == original.header.version.revision + 1 &&
                  local.load()?.operations.first?.request.id == pending.id,
                  "A reviewed score is persisted with the exact request before submission")
        let reopenedLocal = try journalGame(in: directory, fixture: fixture, gameID: create.gameID)
        try check(try reopenedLocal.load()?.scorecard().standings().map(\.total) == [9, 10],
                  "An ambiguous write retains the same projected scores on disk")
        loseResponse = false
        failLoad = true
        await scoring.retry()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try check(try encoder.encode(submitted.last) == encoder.encode(pending) && submitted.count == 1 && fixture.transport.commits == 3 &&
                  scoring.pending == nil && scoring.draft == nil && scoring.awaitingReadback,
                  "Retry replays the exact operation and a failed readback is distinguished from a failed write")
        failLoad = false
        await scoring.retry()
        try check(scoring.detail?.game.standings().map(\.total) == [9, 10] && scoring.canScore &&
                  !scoring.awaitingReadback, "A successful refresh displays the acknowledged scores")

        scoring.beginScores(round: 1, hand: 2)
        scoring.updateScore(for: first, value: "6")
        scoring.updateScore(for: second, value: "0")
        revoked = true
        await scoring.saveDraft()
        try check(!scoring.canView && scoring.detail == nil && scoring.pending == nil &&
                  fixture.transport.commits == 3, "Live revocation removes the opened game and prevents submission")
        try check(try local.load()?.operations.first?.state == .needsReview && local.load()?.canResume == false,
                  "A rejected score survives revocation without making the game resumable")
    }

    private static func directGroupCorrections() async throws {
        let fixture = Fixture()
        let games = fixture.games(.editor, account: "member")
        let create = fixture.creation()
        _ = try await games.perform(create)
        var snapshot = try await games.load(create.gameID)
        for hand in 1...2 {
            _ = try await games.perform(change(snapshot, .saveHand(round: 1, hand: scored(hand, points: hand, snapshot))))
            snapshot = try await games.load(create.gameID)
        }

        let store = try temporaryJournalDirectory()
        defer { try? FileManager.default.removeItem(at: store) }
        let local = try journalGame(in: store, fixture: fixture, gameID: create.gameID)
        let scorekeeper = try await games.authorize()
        let reader = GroupRosterAccess(role: .reader, groupID: fixture.id, account: "member")
        var access = scorekeeper
        var hasGroup = true
        let longGroupName = "Disposable Group With a Long Name for Score Entry"
        var groupName: String? = longGroupName
        let scoring = GroupGameScoring(hasGroup: { hasGroup }, groupName: { groupName }, load: {
            .init(game: try await games.load(create.gameID), access: access, scorekeeperName: "Member")
        }, perform: games.perform, journal: { local }, receipt: games.receipt(for:))
        scoring.online = true
        await scoring.refresh()
        try check(scoring.navigationTitle == longGroupName,
                  "Gameplay uses the full authorized group name")
        scoring.online = false
        try check(scoring.navigationTitle == longGroupName, "Authorized cached metadata names offline gameplay")
        groupName = " \n "
        try check(scoring.navigationTitle == "Group Game", "Missing group metadata falls back to the generic title")
        groupName = longGroupName
        hasGroup = false
        try check(scoring.navigationTitle == "Group Game", "Unauthorized gameplay does not disclose the group name")
        hasGroup = true
        scoring.online = true
        await scoring.refresh()
        scoring.beginCorrection(round: 1, hand: 3)
        try check(scoring.draft == nil, "Unrecorded hands cannot start a correction")
        scoring.beginScores(round: 1, hand: 3)
        scoring.updateScore(for: fixture.playerIDs[0], value: "7")
        let current = try require(scoring.draft, "Open the current hand before correcting history")
        scoring.beginCorrection(round: 1, hand: 1)
        let correction = try require(scoring.draft, "The older hand should open for the scorekeeper")
        try check(correction.isCorrection && correction.hand == 1 && correction.originalValues.values.sorted() == ["1", "1"],
                  "The older-hand editor shows only the selected hand's saved scores")
        for id in fixture.playerIDs { scoring.updateScore(for: id, value: "4", draftID: correction.id) }
        await scoring.saveDraft(draftID: correction.id)
        let firstCorrection = try await games.load(create.gameID)
        try check(firstCorrection.rounds[0].hands == [scored(1, points: 4, snapshot), scored(2, points: 2, snapshot)] &&
                  scoring.draft?.id == current.id && scoring.draft?.values == current.values && !scoring.draftNeedsReview,
                  "The first online correction updates only its target and keeps the partially filled current draft")
        scoring.beginCorrection(round: 1, hand: 2)
        let secondCorrection = try require(scoring.draft, "A second historical hand can be corrected in the same session")
        for id in fixture.playerIDs { scoring.updateScore(for: id, value: "5", draftID: secondCorrection.id) }
        await scoring.saveDraft(draftID: secondCorrection.id)
        try check(scoring.draft?.id == current.id && scoring.draft?.values == current.values &&
                  scoring.detail?.game.standings().map(\.total) == [9, 9],
                  "Repeated online corrections preserve entered values and display recalculated totals")
        scoring.updateScore(for: fixture.playerIDs[1], value: "8", draftID: current.id)
        try check(scoring.canSaveDraft, "The resumed entry saves without a version review")
        await scoring.saveDraft(draftID: current.id)
        let corrected = try await games.load(create.gameID)
        try check(scoring.draft == nil && corrected.header.version.revision == snapshot.header.version.revision + 3 &&
                  corrected.rounds[0].hands.last == GroupGameHand(number: 3, scores: [
                    fixture.playerIDs[0]: 7, fixture.playerIDs[1]: 8
                  ]) &&
                  corrected.rounds[0].hands.count == 3 && local.load()?.operations.isEmpty == true,
                  "The current hand commits once after both corrections with the latest CloudKit revision")
        scoring.beginCorrection(round: 1, hand: 2)
        let nowReadOnly = try require(scoring.draft, "The recorded hand should open before the role changes")
        for id in fixture.playerIDs { scoring.updateScore(for: id, value: "9", draftID: nowReadOnly.id) }
        access = reader
        await scoring.refresh()
        await scoring.saveDraft(draftID: nowReadOnly.id)
        scoring.closeDraft(draftID: nowReadOnly.id)
        scoring.beginCorrection(round: 1, hand: 2)
        let afterDenial = try await games.load(create.gameID)
        try check(!scoring.canBeginCorrection && scoring.draft == nil && afterDenial == corrected &&
                  local.load()?.operations.isEmpty == true,
                  "Losing scoring authority blocks the open correction and subsequent attempts without queuing a write")
    }

    private static func correctionWithNewerReadback() async throws {
        let fixture = Fixture()
        let games = fixture.games(.editor, account: "member")
        let create = fixture.creation()
        _ = try await games.perform(create)
        let initial = try await games.load(create.gameID)
        _ = try await games.perform(change(initial, .saveHand(round: 1, hand: scored(1, points: 2, initial))))
        let directory = try temporaryJournalDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try journalGame(in: directory, fixture: fixture, gameID: create.gameID)
        let access = try await games.authorize()
        let scoring = GroupGameScoring(hasGroup: { true }, load: {
            .init(game: try await games.load(create.gameID), access: access, scorekeeperName: "You")
        }, perform: { operation in
            let receipt = try await games.perform(operation)
            let updated = try await games.load(create.gameID)
            _ = try await games.perform(change(updated, .saveHand(round: 1, hand: scored(2, points: 9, updated))))
            return receipt
        }, journal: { journal })
        scoring.online = true
        await scoring.refresh()
        scoring.beginScores(round: 1, hand: 2)
        for id in fixture.playerIDs { scoring.updateScore(for: id, value: "8") }
        let original = try require(scoring.draft, "Open the current group draft")
        scoring.beginCorrection(round: 1, hand: 1)
        for id in fixture.playerIDs { scoring.updateScore(for: id, value: "3") }
        await scoring.saveDraft()
        try check(scoring.draft?.id == original.id && scoring.draft?.version == original.version &&
                  scoring.draft?.values == original.values && scoring.draftNeedsReview && !scoring.canSaveDraft,
                  "A newer readback cannot silently make the old current draft writable")
        let confirmed = try await games.load(create.gameID)
        await scoring.saveDraft(draftID: original.id)
        try check(try await games.load(create.gameID) == confirmed &&
                  confirmed.rounds[0].hands.last == scored(2, points: 9, confirmed),
                  "Continuing the older session cannot overwrite the concurrently recorded hand")
    }

    private static func personalPlayerBatchCopies() async throws {
        let fixture = Fixture()
        let zone = CKRecordZone.ID(zoneName: "RummyGroup-\(fixture.id.uuidString)", ownerName: "owner")
        let root = CKRecord.ID(recordName: "group", zoneID: zone)
        var role = GroupRosterAccess.Role.owner
        let roster = GroupRoster(groupID: fixture.id, root: root, store: CopyRosterStore(transport: fixture.transport),
                                 authorize: { .init(role: role, groupID: fixture.id, account: "owner") },
                                 verifyAccount: {})
        let active = try await roster.add(.init(id: UUID(), displayName: "Existing"))
        let reserved = try await roster.add(.init(id: UUID(), displayName: "Reserved"))
        _ = try await roster.setRetired(true, player: reserved)
        var cached = try await roster.players().map(CachedGroupRoster.Player.init)
        let players: [GroupPersonalPlayerCopy.Candidate] = ["First", "Second", "Third", "  existing ", "RESERVED", "first"]
            .map { .init(id: UUID(), name: $0) }
        let batch = GroupPersonalPlayerCopy()
        try check(batch.unavailableReason(for: players[3], roster: cached)?.contains("active") == true &&
                  batch.unavailableReason(for: players[4], roster: cached)?.contains("retired") == true,
                  "Active and reserved names are excluded using the roster normalization rules")
        batch.selectAll(players, roster: cached)
        try check(batch.selectedPlayers(from: players, roster: cached).map(\.name) == ["First", "Second", "Third"],
                  "Select All chooses eligible unique names")
        batch.deselectAll()
        try check(batch.selected.isEmpty && fixture.transport.commits == 3, "Selection and cancellation make no changes")
        batch.selectAll(players, roster: cached)

        // Simulate a new reservation after the picker loaded and a response lost after a real add.
        let claimed = try await roster.add(.init(id: UUID(), displayName: "Second"))
        var attempted: [GroupPlayerDraft] = []
        var refreshes = 0
        await batch.submit(players, roster: cached, save: { draft in
            attempted.append(draft)
            await batch.submit(players, roster: cached, save: { _ in throw Failure("Overlapping copy") }, refresh: {
                refreshes += 100
            })
            _ = try await roster.add(draft)
            if draft.displayName == "Third" { throw CKError(.networkFailure) }
        }, refresh: { refreshes += 1 })
        try check(attempted.count == 3 && refreshes == 1 &&
                  batch.outcomes.map(\.name) == ["First", "Second", "Third"] &&
                  batch.outcomes.map { $0.issue == nil } == [true, false, false],
                  "A partial copy reports each outcome and rejects reentrant submission")
        cached = try await roster.players().map(CachedGroupRoster.Player.init)
        try check(batch.selectedPlayers(from: players, roster: cached).map(\.name) == ["Third"],
                  "Roster refresh blocks the competing name while allowing the same ambiguous draft to be retried")
        role = .reader
        await batch.submit(players, roster: cached, save: { _ = try await roster.add($0) }, refresh: {})
        try check(batch.outcomes.last?.issue == GroupRosterError.notAuthorized.localizedDescription,
                  "A permission change is revalidated for an existing retry draft")
        role = .owner
        let commits = fixture.transport.commits
        await batch.submit(players, roster: cached, save: { draft in
            attempted.append(draft)
            _ = try await roster.add(draft)
        }, refresh: { refreshes += 1 })
        let refreshed = try await roster.players()
        var gameSelection = GroupGameSelection()
        gameSelection.select(active.id, isSelected: true)
        gameSelection.select(claimed.id, isSelected: true)
        gameSelection.retainActivePlayers(refreshed)
        try check(attempted.last?.id == attempted[2].id && fixture.transport.commits == commits &&
                  batch.outcomes.map { $0.issue == nil } == [true, false, true] && batch.selected.contains(players[1].id) &&
                  gameSelection.playerIDs == [active.id, claimed.id],
                  "Retry confirms the same copy once and refreshing preserves existing game selections")
    }

    private struct CopyRosterStore: GroupRosterStore {
        let transport: MemoryStore

        func record(for id: CKRecord.ID) async throws -> GroupStoredRecord? { try await transport.record(for: id) }
        func records() async throws -> [GroupStoredRecord] {
            transport.records.values.filter { $0.record.recordType != "TestShare" }
        }
        func saveAtomically(_ values: [GroupStoredRecord]) async throws -> [CKRecord.ID: GroupStoredRecord] {
            try await transport.saveAtomically(values)
        }
    }

    private static func staleAndFailedWrites() async throws {
        let fixture = Fixture()
        let games = fixture.games(.owner, account: "owner")
        let create = fixture.creation()
        let transport = fixture.transport
        transport.beforeSave = { throw CKError(.permissionFailure) }
        do {
            _ = try await games.perform(create)
            throw Failure("Expected atomic create to fail")
        } catch let error as CKError where error.code == .permissionFailure {
            try check(transport.records[games.gameID(create.gameID)] == nil &&
                      transport.records[games.roundID(game: create.gameID, number: 1)] == nil &&
                      transport.records[games.receiptID(for: create)] == nil,
                      "Failed create leaves no header, round or receipt")
        }
        _ = try await games.perform(create)
        let initial = try await games.load(create.gameID)
        let lose = change(initial, .saveHand(round: 1, hand: scored(1, points: 9, initial)))
        let win = change(initial, .complete)
        transport.beforeSave = { _ = try await games.perform(win) }
        try await expect(GroupGameError.staleGame, "The header change tag rejects an already prepared stale batch") {
            _ = try await games.perform(lose)
        }
        let actual = try await games.load(create.gameID)
        try check(actual.header.completedAt != nil && actual.rounds == initial.rounds &&
                  transport.records[games.receiptID(for: lose)] == nil,
                  "Atomic rejection leaves the valid round and receipt writes unapplied")
        try await expect(GroupGameError.staleGame, "Replaying a rejected mutation cannot supersede a newer version") {
            _ = try await games.perform(lose)
        }
        try await expect(GroupGameError.invalidTransition, "Completion prevents new hands") {
            _ = try await games.perform(change(actual, .saveHand(round: 1, hand: scored(1, points: 2, actual))))
        }
        let roundID = games.roundID(game: create.gameID, number: 1)
        if let entry = transport.records[roundID] {
            entry.record.setParent(games.gameID(UUID()))
        }
        try await expect(GroupGameError.invalidRecord, "Reject a round associated with another game") {
            _ = try await games.load(create.gameID)
        }
    }

    private static func lostAcknowledgmentsAndAccess() async throws {
        let fixture = Fixture()
        let member = fixture.games(.editor, account: "member")
        let transport = fixture.transport
        let create = fixture.creation()
        transport.afterSave = { throw GroupAtomicWriteError.unconfirmed(CKError(.networkFailure)) }
        let created = try await member.perform(create)
        try check(created == (try await member.perform(create)) && transport.commits == 1,
                  "Lost create response recovers one game and round")
        try await expect(GroupGameError.reusedOperation, "Changing the creation payload cannot reuse the operation ID") {
            _ = try await member.perform(.create(
                groupID: fixture.id, gameID: create.gameID, playerIDs: Array(fixture.playerIDs.reversed())
            ))
        }
        let before = try await member.load(create.gameID)
        let original = change(before, .saveHand(round: 1, hand: scored(1, points: 7, before)))
        let newer = scored(1, points: 21, before)
        transport.afterSave = {
            let committed = try await member.load(create.gameID)
            _ = try await member.perform(change(committed, .saveHand(round: 1, hand: newer)))
            throw GroupAtomicWriteError.unconfirmed(CKError(.networkFailure))
        }
        let recovered = try await member.perform(original)
        let retry = try await member.perform(original)
        let latest = try await member.load(create.gameID)
        try check(recovered == retry && recovered.revision == 2 && latest.header.version.revision == 3 &&
                  latest.rounds.first?.hands == [newer] && transport.commits == 3,
                  "A delayed acknowledgment returns the earlier receipt and keeps the newer score untouched")
        let completed = try await member.perform(change(latest, .complete))
        let final = try await member.load(create.gameID)
        let corrected = scored(1, points: 23, final)
        try check(completed.revision == 4 && final.header.completedAt != nil &&
                  final.rounds.first?.hands == [newer], "Completion preserves saved scores from a partial round")
        for action in [GroupGameOperation.Action.saveHand(round: 1, hand: corrected), .startNextRound, .complete] {
            let mutation = change(final, action)
            try await expect(GroupGameError.invalidTransition, "Completed games reject all new mutations") {
                _ = try await member.perform(mutation)
            }
            try check(transport.records[member.receiptID(for: mutation)] == nil, "Rejected mutations leave no receipt")
        }
        let replayed = try await member.perform(original)
        let reloaded = try await member.load(create.gameID)
        try check(replayed == recovered && reloaded == final,
                  "Recovery can acknowledge an old receipt after completion without changing the game")

        var verifications = 0
        let editable = fixture.creation()
        _ = try await member.perform(editable)
        let editableGame = try await member.load(editable.gameID)
        let revoked = fixture.games(authorize: {
            verifications += 1
            guard verifications == 1 else { throw GroupRosterError.accessLost }
            return GroupRosterAccess(role: .editor, groupID: fixture.id, account: "member")
        })
        let pending = change(editableGame, .saveHand(round: 1, hand: newer))
        try await expect(GroupRosterError.accessLost, "Revocation between preparation and save stops the request") {
            _ = try await revoked.perform(pending)
        }
        try check(transport.commits == 5 && transport.records[member.receiptID(for: pending)] == nil,
                  "A revoked operation reaches no write")
        try await expect(GroupRosterError.accessLost, "Cached history cannot authorize replay of a receipt") {
            _ = try await revoked.perform(original)
        }
        let switched = fixture.games(
            authorize: { GroupRosterAccess(role: .editor, groupID: fixture.id, account: "member") },
            verifyAccount: { throw GroupRepositoryError.accountChanged }
        )
        try await expect(GroupRepositoryError.accountChanged, "Old-account receipt cannot be returned after an account change") {
            _ = try await switched.perform(original)
        }
    }

    private static func retryVerificationPreflight() async throws {
        let fixture = Fixture()
        guard let ownerGame = UUID(uuidString: "3B010000-0000-4000-8000-000000000001"),
              let memberGame = UUID(uuidString: "3B010000-0000-4000-8000-000000000002") else {
            throw Failure("Invalid verification game UUID")
        }
        let member = fixture.games(.editor, account: "member")
        let owner = fixture.games(.owner, account: "owner")
        _ = try await owner.perform(.create(groupID: fixture.id, gameID: ownerGame, playerIDs: fixture.playerIDs))
        _ = try await member.perform(.create(groupID: fixture.id, gameID: memberGame, playerIDs: fixture.playerIDs))
        let beforeWrite = fixture.transport.commits
        let early = try await GroupGameVerification.run("retry-status", games: member, isOwner: false)
        try check(early.hasPrefix("BLOCKED") && early.contains("revision 1") && fixture.transport.commits == beforeWrite,
                  "Wrong revision is reported without a write")
        _ = try await GroupGameVerification.run("write", games: member, isOwner: false)
        let reopened = fixture.games(.editor, account: "member")
        let afterWrite = fixture.transport.commits
        let ready = try await GroupGameVerification.run("retry-status", games: reopened, isOwner: false)
        try check(ready.hasPrefix("READY") && ready.contains("verified/missing/missing") &&
                  fixture.transport.commits == afterWrite,
                  "A new store instance recognizes the first saved hand without a write")
        let differentMember = fixture.games(.editor, account: "other")
        let wrongActor = try await GroupGameVerification.run("retry-status", games: differentMember, isOwner: false)
        try check(wrongActor.hasPrefix("BLOCKED") && wrongActor.contains("Scorekeeper matches: no"),
                  "An approved member cannot resume another scorekeeper’s probe")

        _ = try await GroupGameVerification.run("retry", games: reopened, isOwner: false)
        let afterRetry = fixture.transport.commits
        let advanced = try await GroupGameVerification.run("retry-status", games: reopened, isOwner: false)
        try check(advanced.hasPrefix("BLOCKED") && advanced.contains("revision 4") &&
                  advanced.contains("verified/verified/verified") && afterRetry == afterWrite + 2,
                  "The read-only status reports both retry receipts once Test 6 has written")
        do {
            _ = try await GroupGameVerification.run("retry", games: reopened, isOwner: false)
            throw Failure("A second retry run should have been blocked")
        } catch {
            try check(error.localizedDescription.contains("BLOCKED for retry") && fixture.transport.commits == afterRetry,
                      "An advanced game rejects a repeated retry probe before writing")
        }
        _ = try await GroupGameVerification.run("rollback", games: member, isOwner: false)
        let final = try await owner.load(memberGame)
        try check(final.header.version.revision == 5 && final.header.completedAt != nil &&
                  final.rounds.first?.hands == [scored(1, points: 21, final)] && fixture.transport.commits == afterRetry + 1,
                  "The revised rollback probe completes the game and retains the recovered scores")
    }

    private static func scoringProgression() async throws {
        let fixture = Fixture()
        let games = fixture.games(.owner, account: "owner")
        let create = fixture.creation()
        _ = try await games.perform(create)
        let directory = try temporaryJournalDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = try journalGame(in: directory, fixture: fixture, gameID: create.gameID)
        var loseCompletionResponse = false
        let scoring = GroupGameScoring(hasGroup: { true }, load: {
            let (game, access) = try await games.loadWithAccess(create.gameID)
            return .init(game: game, access: access, scorekeeperName: "You")
        }, perform: { operation in
            let receipt = try await games.perform(operation)
            if loseCompletionResponse { throw CKError(.networkFailure) }
            return receipt
        }, journal: { local })
        scoring.online = true
        await scoring.refresh()
        guard let initial = scoring.editVersion else { throw Failure("No initial revision") }
        await scoring.advance(from: initial)
        try check(fixture.transport.commits == 1, "Advancement is unavailable before all seven hands are saved")
        for level in LevelDefinition.all {
            scoring.beginScores(round: 1, hand: level.number)
            for id in fixture.playerIDs { scoring.updateScore(for: id, value: "3") }
            await scoring.saveDraft()
        }
        guard let version = scoring.editVersion else { throw Failure("No scored revision") }
        await scoring.advance(from: version)
        await scoring.advance(from: version)
        try check(scoring.detail?.game.rounds.map(\.hands.count) == [7, 0] && fixture.transport.commits == 9,
                  "The freshly loaded second round blocks a duplicate advancement")
        await scoring.complete(from: version)
        try check(scoring.detail?.game.header.completedAt == nil && fixture.transport.commits == 9,
                  "A completion confirmation uses the version the scorekeeper reviewed")
        guard let current = scoring.editVersion else { throw Failure("No advanced revision") }
        loseCompletionResponse = true
        await scoring.complete(from: current)
        guard let pending = scoring.pending else { throw Failure("Interrupted completion lost its request") }
        let reopened = try journalGame(in: directory, fixture: fixture, gameID: create.gameID)
        let resumed = GroupGameScoring(hasGroup: { true }, load: {
            let (game, access) = try await games.loadWithAccess(create.gameID)
            return .init(game: game, access: access, scorekeeperName: "You")
        }, perform: games.perform, journal: { reopened }, receipt: games.receipt(for:))
        resumed.online = true
        await resumed.refresh()
        try check(resumed.detail?.game.header.completedAt != nil && !resumed.canScore && resumed.canRetry &&
                  resumed.pending?.id == pending.id && fixture.transport.commits == 10,
                  "A completed shared snapshot preserves an interrupted completion request for explicit confirmation")
        resumed.beginCorrection(round: 1, hand: 1)
        try check(!resumed.canBeginCorrection && resumed.draft == nil, "Completed group games cannot open a correction")
        await resumed.retry()
        try check(try resumed.pending == nil && reopened.load()?.operations.isEmpty == true && fixture.transport.commits == 10,
                  "Retry after restart confirms the completion receipt without completing twice")
    }

    private static func offlineJournal() async throws {
        let fixture = Fixture()
        let games = fixture.games(.owner, account: "owner")
        let create = fixture.creation()
        _ = try await games.perform(create)
        let cloud = try await games.load(create.gameID)
        let access = try await games.authorize()
        let directory = try temporaryJournalDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "journal.store")
        let namespace = GroupGameJournal.Namespace(account: "owner", container: "verification", environment: "Development")
        let group = GroupSummary(id: fixture.id, zoneOwner: "owner", name: "Journal fixture", isOwner: true)
        let route = GroupGameRoute(group: group, gameID: create.gameID)
        let scope = GroupGameJournal.Scope(namespace: namespace, route: route)
        var failSave = false
        var forceOffline = false
        var verified = true
        var uploads: [GroupGameOperation] = []
        func makeScoring(_ local: GroupGameJournal.Game) -> GroupGameScoring {
            GroupGameScoring(hasGroup: { verified }, load: {
                if forceOffline { throw CKError(.networkUnavailable) }
                let snapshot = try await games.load(create.gameID)
                return .init(game: snapshot, access: access, scorekeeperName: "You")
            }, perform: { operation in
                uploads.append(operation)
                return try await games.perform(operation)
            }, journal: { local })
        }
        func enter(_ scoring: GroupGameScoring, round: Int, hand: Int, points: Int) {
            scoring.beginScores(round: round, hand: hand)
            for id in fixture.playerIDs { scoring.updateScore(for: id, value: String(points)) }
        }

        let storedIDs: [UUID]
        do {
            let store = try GroupGameJournal(url: url) { context in
                if failSave { throw Failure("Injected journal disk failure") }
                try context.save()
            }
            let local = GroupGameJournal.Game(store: store, scope: scope)
            let scoring = makeScoring(local)
            scoring.online = true
            await scoring.refresh()
            try check(scoring.canScore && scoring.canPresentOrdinaryGame && (try local.load()?.confirmed) == cloud,
                      "An authorized live game seeds the local journal")
            scoring.online = false

            let staleEditor = makeScoring(local)
            await staleEditor.refresh()
            enter(staleEditor, round: 1, hand: 1, points: 99)
            enter(scoring, round: 1, hand: 1, points: 3)
            failSave = true
            await scoring.saveDraft()
            try check(scoring.draft?.scores?.values.sorted() == [3, 3] && scoring.changeIssue != nil &&
                      scoring.detail?.game.rounds[0].hands.isEmpty == true && (try local.load()?.operations.isEmpty) == true,
                      "A failed disk save keeps the entered values and leaves the scorecard and journal unchanged")
            if let game = scoring.detail?.game, let round = game.rounds.first {
                let card = GameplayScorecard(group: round, in: game)
                try check(card.hands[0].scores.isEmpty, "Unsaved draft values never appear in the scoresheet")
            } else {
                throw Failure("No authorized offline scoresheet after failed save")
            }
            failSave = false

            await scoring.saveDraft()
            await scoring.saveDraft()
            await staleEditor.saveDraft()
            try check(try local.load()?.operations.count == 1 && staleEditor.draftNeedsReview &&
                      staleEditor.draft?.scores?.values.sorted() == [99, 99],
                      "A second save tap and a stale editor cannot add another hand or overwrite the first")

            for hand in 2...7 {
                enter(scoring, round: 1, hand: hand, points: 3)
                await scoring.saveDraft()
            }
            guard let nextRoundVersion = scoring.editVersion else { throw Failure("No round edit version") }
            await scoring.advance(from: nextRoundVersion)
            await scoring.advance(from: nextRoundVersion)
            scoring.journalDidChange()
            enter(scoring, round: 2, hand: 1, points: 88)
            let active = try require(scoring.draft, "The active draft should have unsaved scores")
            scoring.beginCorrection(round: 1, hand: 1)
            let cancelled = try require(scoring.draft, "Open the earlier-round correction")
            scoring.closeDraft(draftID: cancelled.id)
            try check(cancelled.isCorrection && scoring.draft?.id == active.id && scoring.draft?.values == active.values,
                      "Cancelling an earlier-round correction returns to the original offline draft")
            scoring.beginCorrection(round: 1, hand: 1)
            let correction = try require(scoring.draft, "Reopen the previous-round correction")
            await scoring.saveDraft(draftID: active.id)
            for id in fixture.playerIDs {
                scoring.updateScore(for: id, value: "99", draftID: active.id)
                scoring.updateScore(for: id, value: "6", draftID: correction.id)
            }
            failSave = true
            await scoring.saveDraft(draftID: correction.id)
            try check(scoring.draft?.id == correction.id && scoring.suspendedEntry?.values == active.values &&
                      scoring.changeIssue != nil && local.load()?.operations.count == 8,
                      "A failed correction preserves both editors and leaves pending mutations unchanged")
            failSave = false
            await scoring.saveDraft(draftID: correction.id)
            try check(scoring.draft?.id == active.id && scoring.draft?.values == active.values &&
                      scoring.canSaveDraft && !scoring.draftNeedsReview && local.load()?.operations.count == 9,
                      "Saving an earlier-round correction restores the same current draft ready to save without review")

            scoring.online = true
            await scoring.refresh()
            for id in fixture.playerIDs { scoring.updateScore(for: id, value: "4", draftID: active.id) }
            await scoring.saveDraft(draftID: active.id)
            try check(uploads.isEmpty && scoring.detail?.game.rounds.map(\.hands.count) == [7, 1],
                      "Refreshing the same CloudKit version preserves pending scores and a new online save joins the queue")
            guard let projected = scoring.detail?.game else { throw Failure("No authorized projected scoresheet") }
            let priorCard = GameplayScorecard(group: projected.rounds[0], in: projected)
            let currentCard = GameplayScorecard(group: projected.rounds[1], in: projected)
            try check(priorCard.hands[0].scores.values.sorted() == [6, 6] &&
                      priorCard.columns.map(\.total) == ["24", "24"] &&
                      currentCard.hands[0].scores.values.sorted() == [4, 4] &&
                      currentCard.hands[1].scores.isEmpty && currentCard.columns.map(\.total) == ["4", "4"] &&
                      GameplayStanding.group(projected).map(\.total) == ["28", "28"],
                      "The scoresheet uses authorized offline saves and corrections, with separate round and overall totals")

            scoring.online = false
            guard let completion = scoring.editVersion else { throw Failure("No completion edit version") }
            await scoring.complete(from: completion)
            await scoring.complete(from: completion)
            guard let entry = try local.load() else { throw Failure("No journal after local completion") }
            storedIDs = entry.operations.map(\.request.id)
            try check(entry.confirmed == cloud && entry.operations.map(\.sequence) == Array(1...11) &&
                      Set(storedIDs).count == 11 && entry.operations[7].roundNumber == 2 &&
                      entry.operations[8].request.action == .saveHand(round: 1, hand: scored(1, points: 6, cloud)) &&
                      entry.operations.allSatisfy { $0.state == .pendingSync && $0.request.expectedVersion == nil },
                      "The durable queue preserves attempt IDs, round order, and the original coordinates of corrections")
        }

        let reopened = try GroupGameJournal(url: url)
        let local = GroupGameJournal.Game(store: reopened, scope: scope)
        let resumed = makeScoring(local)
        verified = false
        await resumed.refresh()
        try check(!resumed.canView && resumed.detail == nil, "Unverified identity cannot open a journal")
        verified = true
        await resumed.refresh()
        try check(try local.load()?.operations.map(\.request.id) == storedIDs && resumed.canPresentOrdinaryGame &&
                  resumed.detail?.game.header.status == .completed && resumed.detail?.game.rounds.map(\.hands.count) == [7, 1] &&
                  resumed.detail?.game.standings().map(\.total) == [28, 28] && !resumed.canScore && uploads.isEmpty,
                  "An offline reopen restores exact queued IDs, corrected totals, and partial-round completion")

        for other in [GroupGameJournal.Namespace(account: "member", container: "verification", environment: "Development"),
                      .init(account: "owner", container: "different", environment: "Development"),
                      .init(account: "owner", container: "verification", environment: "Production")] {
            let otherGame = GroupGameJournal.Game(store: reopened, scope: .init(namespace: other, route: route))
            try check(try otherGame.load() == nil && reopened.entries(in: other).isEmpty,
                      "A different account, container, or environment cannot read the journal")
        }
        let otherZone = GroupSummary(id: group.id, zoneOwner: "other-owner", name: group.name, isOwner: group.isOwner)
        for otherRoute in [GroupGameRoute(group: group, gameID: UUID()), .init(group: otherZone, gameID: route.gameID)] {
            let otherGame = GroupGameJournal.Game(store: reopened, scope: .init(namespace: namespace, route: otherRoute))
            try check(try otherGame.load() == nil, "A different game or zone cannot read the journal")
        }

        resumed.online = true
        forceOffline = true
        await resumed.refresh()
        try check(resumed.detail?.game.header.status == .completed, "An unavailable CloudKit read leaves the local scorecard intact")
        forceOffline = false
        _ = try await games.perform(change(cloud, .saveHand(round: 1, hand: scored(1, points: 11, cloud))))
        await resumed.refresh()
        await resumed.retry()
        try check(try local.load()?.operations.map(\.request.id) == storedIDs && local.load()?.confirmed == cloud &&
                  local.load()?.needsReview == true && resumed.detail?.game.standings().map(\.total) == [11, 11] &&
                  !resumed.canScore && uploads.isEmpty,
                  "A changed shared version is displayed separately and keeps the complete dirty journal for review")
        _ = try await games.perform(change(try await games.load(create.gameID), .delete))
        await resumed.refresh()
        try check(try local.load()?.operations.map(\.request.id) == storedIDs && local.load()?.canResume == false &&
                  resumed.isDeleted && resumed.detail == nil && uploads.isEmpty,
                  "Deleting the shared game hides the scorecard and preserves offline work without recreating the game")
    }

    private static func syncReplayAndRecovery() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let journal = try sample.open()
        let actions = (1...7).map { GroupGameOperation.Action.saveHand(round: 1, hand: scored($0, points: 3, sample.base)) } +
            [.startNextRound, .saveHand(round: 1, hand: scored(1, points: 9, sample.base)),
             .saveHand(round: 2, hand: scored(1, points: 4, sample.base)), .complete]
        let old = try sample.queue(actions, in: journal)
        let v1Payload = try JSONEncoder().encode(old)
        let keys = try JSONSerialization.jsonObject(with: v1Payload) as? [String: Any]
        let serializedOperations = keys?["operations"] as? [[String: Any]]
        try check(keys?["formatVersion"] as? Int == 1 && keys?["retryNotBefore"] == nil && keys?["replayBlocked"] == nil &&
                  serializedOperations?.allSatisfy { $0["committedVersion"] == nil } == true,
                  "Increment 1 payloads omit the optional replay metadata")
        let reopened = try sample.open()
        try check(try reopened.load()?.operations.map(\.request.id) == old.operations.map(\.request.id),
                  "Existing version-1 disk rows retain every operation UUID")

        var sent: [GroupGameOperation] = []
        var loseReply = true
        func send(_ request: GroupGameOperation) async throws -> GroupGameReceipt {
            let live = try await sample.member.load(sample.gameID)
            try check(request.expectedVersion == live.header.version, "Replay must chain the exact server-issued version")
            sent.append(request)
            let receipt = try await sample.member.perform(request)
            if loseReply { loseReply = false; throw CKError(.networkFailure) }
            return receipt
        }
        sample.failNextSave = true
        await GroupGameSyncCoordinator().run(sample.job(reopened, send: send))
        try check(try sent.isEmpty && reopened.load()?.operations.first?.state == .pendingSync,
                  "A failed preparation save sends nothing")
        await GroupGameSyncCoordinator().run(sample.job(reopened, send: send))
        let frozen = try require(reopened.load()?.operations.first, "A lost reply leaves a frozen request")
        try check(frozen.state == .pendingConfirmation && sample.fixture.transport.commits == 2 && sent.count == 1,
                  "A committed write with no response remains pending confirmation")
        let originalReceiptRecord = sample.fixture.transport.records[sample.member.receiptID(for: frozen.request)]
        let fingerprint = originalReceiptRecord?.record["fingerprint"] as? String
        try check(fingerprint != nil, "The server stored a fingerprint for the original request")

        let afterTermination = try sample.open()
        await GroupGameSyncCoordinator().run(sample.job(afterTermination, load: {
            sample.failNextSave = true
            return try await sample.member.loadWithAccess(sample.gameID)
        }, send: send))
        let acknowledged = try require(afterTermination.load(), "Receipt survives checkpoint failure")
        try check(acknowledged.operations.first?.state == .synced(revision: 2) &&
                  acknowledged.syncStatus == "Refreshing shared scores" && acknowledged.operations.count == actions.count && sent.count == 1,
                  "Receipt recovery neither resends the head nor advances after checkpoint persistence fails")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try check(try encoder.encode(acknowledged.operations.first?.request) == encoder.encode(frozen.request),
                  "The originally prepared request, including its version, survives reopening")

        let finalJournal = try sample.open()
        await GroupGameSyncCoordinator().run(sample.job(finalJournal, send: send))
        let final = try require(finalJournal.load(), "Replay saves the final authoritative checkpoint")
        let live = try await sample.member.load(sample.gameID)
        try check(final.operations.isEmpty && final.syncStatus == "Synced" && final.confirmed == live &&
                  live.header.status == .completed && live.standings().map(\.total) == [31, 31] &&
                  sent.map(\.id) == old.operations.map(\.request.id) && sent.map(\.action) == actions &&
                  sample.fixture.transport.commits == actions.count + 1 &&
                  fingerprint == sample.fixture.transport.records[sample.member.receiptID(for: frozen.request)]?.record["fingerprint"] as? String,
                  "Ordered replay keeps exact payloads and UUIDs through round advance, earlier-round correction, and completion")
    }

    private static func syncReservationAndThrottling() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let journal = try sample.open()
        let queued = try sample.queue([.saveHand(round: 1, hand: scored(1, points: 5, sample.base))], in: journal)
        let controller = GroupGameSyncCoordinator()
        var release: CheckedContinuation<Void, Never>?
        var started = false
        let job = sample.job(journal, send: { request in
            await withCheckedContinuation { continuation in
                release = continuation
                started = true
            }
            return try await sample.member.perform(request)
        })
        controller.schedule { [job] }
        for _ in 0..<1000 where !started { await Task.yield() }
        try check(started, "The automatic worker reserved the journal and reached submission")
        controller.schedule { [job] }
        await controller.run(job)
        await controller.run(job, automatic: true)
        release?.resume()
        for _ in 0..<1000 where controller.isRunning(journal.scope) { await Task.yield() }
        try check(try sample.fixture.transport.commits == 2 && journal.load()?.operations.isEmpty == true,
                  "Manual retry and multiple triggers share a single reservation")

        let live = try require(journal.load(), "Read current checkpoint")
        let second = try journal.append(.saveHand(round: 1, hand: scored(2, points: 7, sample.base)),
                                        editID: live.editID, submitImmediately: false)
        var nextAttempt = Date(timeIntervalSince1970: 10_000)
        let throttled = GroupGameSyncCoordinator(now: { nextAttempt })
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var attemptedBytes: Data?
        var submissions = 0
        await throttled.run(sample.job(journal, send: { request in
            submissions += 1
            attemptedBytes = try encoder.encode(request)
            throw GroupAtomicWriteError.unconfirmed(CKError(.serviceUnavailable, userInfo: [CKErrorRetryAfterKey: 15.0]))
        }))
        let restart = try sample.open()
        let retry = GroupGameSyncCoordinator(now: { nextAttempt })
        let retryJob = sample.job(restart, send: { request in
            submissions += 1
            try check(try encoder.encode(request) == attemptedBytes, "Retry sends the exact same fingerprint input")
            let result = try await sample.member.perform(request)
            sample.current = false
            return result
        })
        await retry.run(retryJob)
        try check(try submissions == 1 && restart.load()?.retryNotBefore == nextAttempt.addingTimeInterval(15),
                  "A CloudKit throttle deadline survives restart and blocks early manual retry")
        nextAttempt.addTimeInterval(15)
        await retry.run(retryJob)
        try check(try submissions == 2 && restart.load()?.operations.first?.state == .pendingConfirmation &&
                  restart.load()?.operations.first?.request.id == second.operations.first?.request.id &&
                  second.operations.first?.request.id != queued.operations.first?.request.id,
                  "A changed account session after commit fences acknowledgment and preserves the frozen request")
        sample.current = true
        await retry.run(sample.job(restart, send: { _ in throw Failure("Receipt recovery must not resubmit") }))
        try check(try restart.load()?.operations.isEmpty == true && sample.fixture.transport.commits == 3,
                  "The original account can recover its receipt after the session fence clears")

        let checkpoint = try require(restart.load(), "Recover the latest checkpoint")
        _ = try restart.append(.saveHand(round: 1, hand: scored(3, points: 12, sample.base)),
                               editID: checkpoint.editID, submitImmediately: false)
        await retry.run(sample.job(restart, send: { request in
            let receipt = try await sample.member.perform(request)
            sample.failNextSave = true
            return receipt
        }))
        try check(try restart.load()?.operations.first?.state == .pendingConfirmation && sample.fixture.transport.commits == 4,
                  "A disk failure saving the receipt leaves the submitted request intact")
        let afterAckFailure = try sample.open()
        await GroupGameSyncCoordinator().run(sample.job(afterAckFailure, send: { _ in throw Failure("A receipt already exists") }))
        try check(try afterAckFailure.load()?.operations.isEmpty == true && sample.fixture.transport.commits == 4,
                  "Recovery after receipt persistence fails does not duplicate the hand")
    }

    private static func syncWakesWhenCooldownExpiresDuringScan() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let journal = try sample.open()
        _ = try sample.queue([.saveHand(round: 1, hand: scored(1, points: 7, sample.base))], in: journal)
        let deadline = Date(timeIntervalSince1970: 10_000)
        try journal.deferRetry(until: deadline)
        var time = deadline.addingTimeInterval(-1)
        let coordinator = GroupGameSyncCoordinator(now: {
            // The run sees a future deadline. The scan finishes at the deadline.
            defer { time = deadline }
            return time
        })
        var scans = 0
        let job = sample.job(journal)
        coordinator.schedule {
            scans += 1
            return [job]
        }
        for _ in 0..<1_000 {
            if try journal.load()?.operations.isEmpty == true { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        try check(try scans == 2 && journal.load()?.operations.isEmpty == true && sample.fixture.transport.commits == 2,
                  "An expired cooldown causes one automatic wake and one submission without another app event")
    }

    private static func syncHonorsRetryAfterFailedDeadlineSave() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let journal = try sample.open()
        _ = try sample.queue([.saveHand(round: 1, hand: scored(1, points: 7, sample.base))], in: journal)
        var time = Date(timeIntervalSince1970: 10_000)
        let coordinator = GroupGameSyncCoordinator(now: { time })
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var requests: [Data] = []
        let job = sample.job(journal, send: { request in
            requests.append(try encoder.encode(request))
            if requests.count == 1 {
                sample.failNextSave = true
                throw GroupAtomicWriteError.unconfirmed(CKError(.serviceUnavailable, userInfo: [CKErrorRetryAfterKey: 15.0]))
            }
            return try await sample.member.perform(request)
        })

        await coordinator.run(job)
        let frozen = try require(journal.load(), "The prepared operation survives the failed cooldown save")
        try check(requests.count == 1 && frozen.retryNotBefore == nil &&
                  frozen.operations.first?.state == .pendingConfirmation, "The server cooldown exists only in memory")
        time.addTimeInterval(14)
        await coordinator.run(job, automatic: true)
        await coordinator.run(job)
        await coordinator.run(job, oneOperation: true)
        try check(requests.count == 1 && sample.fixture.transport.commits == 1,
                  "Automatic, manual, and immediate scoring honor the in-memory CloudKit deadline")
        time.addTimeInterval(1)
        await coordinator.run(job)
        try check(try requests.count == 2 && Set(requests).count == 1 &&
                  journal.load()?.operations.isEmpty == true && sample.fixture.transport.commits == 2,
                  "Manual retry can submit the identical request at the deadline")
    }

    private static func syncIsolatesUnreadableJournalRows() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let journal = try sample.open()
        let action = GroupGameOperation.Action.saveHand(round: 1, hand: scored(1, points: 7, sample.base))
        _ = try sample.queue([action], in: journal)
        let other = GroupGameJournal.Game(store: journal.store, scope: .init(
            namespace: .init(account: "other account", container: sample.scope.namespace.container,
                             environment: sample.scope.namespace.environment),
            route: .init(group: .init(id: sample.scope.groupID, zoneOwner: sample.scope.zoneOwner,
                                      name: "Replay fixture", isOwner: sample.scope.isOwner), gameID: sample.gameID)
        ))
        let foreign = try sample.queue([action], in: other)

        let schema = Schema([GroupGameJournalRecord.self])
        let configuration = ModelConfiguration("GroupGameJournal", schema: schema,
                                               url: sample.directory.appending(path: "journal.store"), cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: configuration)
        let context = ModelContext(container)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let namespace = GroupRoster.digest(String(decoding: try encoder.encode(sample.scope.namespace), as: UTF8.self))
        let unreadable = ["damaged row": Data([0xFF]), "mismatched row": try encoder.encode(foreign)]
        for (key, payload) in unreadable {
            context.insert(GroupGameJournalRecord(key: key, namespace: namespace, payload: payload))
        }
        try context.save()

        let reopened = try sample.open()
        let coordinator = GroupGameSyncCoordinator()
        var skipped = 0
        coordinator.schedule {
            try reopened.store.entries(in: sample.scope.namespace, onUnreadableEntry: { skipped += 1 })
                .filter { !$0.operations.isEmpty && !$0.needsReview }
                .map { sample.job(.init(store: reopened.store, scope: $0.scope)) }
        }
        for _ in 0..<1_000 {
            if try reopened.load()?.operations.isEmpty == true { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        try check(try skipped == unreadable.count && reopened.load()?.operations.isEmpty == true &&
                  sample.fixture.transport.commits == 2,
                  "Replay skips undecodable and cross-account rows while syncing the valid row")
        let records = try ModelContext(container).fetch(FetchDescriptor<GroupGameJournalRecord>())
        let remaining = records.filter { unreadable[$0.key] != nil }
        try check(try remaining.count == unreadable.count && remaining.allSatisfy { unreadable[$0.key] == $0.payload } &&
                  other.load()?.operations.first?.request.id == foreign.operations.first?.request.id,
                  "Unreadable rows keep their exact bytes and the other account’s operation remains pending")
    }

    private static func syncStopsOnConflicts() async throws {
        for conflict in ["revision", "reassigned", "cancelled", "deleted", "revoked", "unknown authorization"] {
            let sample = try await ReplayFixture()
            defer { sample.cleanup() }
            let journal = try sample.open()
            let seeded = try sample.queue([.saveHand(round: 1, hand: scored(1, points: 1, sample.base))], in: journal)
            let action: GroupGameOperation.Action? = switch conflict {
            case "revision": .saveHand(round: 1, hand: scored(1, points: 9, sample.base))
            case "reassigned": .reassignScorekeeper(participantKey: sample.fixture.scorekeeperKey("owner-participant"))
            case "cancelled": .cancel
            case "deleted": .delete
            default: nil
            }
            if let action {
                let writer = conflict == "revision" ? sample.member : sample.owner
                _ = try await writer.perform(change(sample.base, action))
            }
            if conflict == "revoked" { sample.authorizeError = GroupRosterError.accessLost }
            if conflict == "unknown authorization" { sample.authorizeError = CKError(.notAuthenticated) }
            let before = sample.fixture.transport.commits
            await GroupGameSyncCoordinator().run(sample.job(journal))
            let held = try require(journal.load(), "Conflict must retain the journal")
            try check(held.operations.first?.request.id == seeded.operations.first?.request.id && held.confirmed == sample.base &&
                      held.needsReview == (conflict != "unknown authorization") && sample.fixture.transport.commits == before,
                      "\(conflict) preserves pending scores and cannot upload against the live change")
        }

        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let journal = try sample.open()
        let original = try sample.queue([.saveHand(round: 1, hand: scored(1, points: 3, sample.base)),
                                         .saveHand(round: 1, hand: scored(2, points: 4, sample.base))], in: journal)
        await GroupGameSyncCoordinator().run(sample.job(journal, send: { operation in
            let receipt = try await sample.member.perform(operation)
            let newer = try await sample.member.load(sample.gameID)
            _ = try await sample.member.perform(change(newer, .saveHand(round: 1, hand: scored(2, points: 22, newer))))
            return receipt
        }))
        let held = try require(journal.load(), "A newer snapshot after acknowledgment keeps the original base")
        try check(held.needsReview && held.operations.map(\.request.id) == original.operations.map(\.request.id) &&
                  held.operations.first?.state == .synced(revision: 2) && sample.fixture.transport.commits == 3,
                  "A later writer between receipt and readback stops the suffix without discarding it")
    }

    final class ReplayFixture {
        let fixture = Fixture()
        let directory: URL
        let gameID: UUID
        let scope: GroupGameJournal.Scope
        let base: GroupGameSnapshot
        let owner: GroupGameStore
        var current = true
        var failNextSave = false
        private(set) var journalSaves = 0
        var authorizeError: Error?
        private let access: GroupRosterAccess
        lazy var member = fixture.games { [weak self] in
            guard let self else { throw Failure("Replay fixture released") }
            if let authorizeError { throw authorizeError }
            return access
        }

        init() async throws {
            directory = try temporaryJournalDirectory()
            let create = fixture.creation()
            gameID = create.gameID
            owner = fixture.games(.owner, account: "owner", participantID: "owner-participant")
            access = GroupRosterAccess(role: .editor, groupID: fixture.id, account: "member")
            let namespace = GroupGameJournal.Namespace(account: "member", container: "verification", environment: "Development")
            let group = GroupSummary(id: fixture.id, zoneOwner: "owner", name: "Replay fixture", isOwner: false)
            scope = .init(namespace: namespace, route: .init(group: group, gameID: gameID))
            let store = fixture.games(.editor, account: "member")
            _ = try await store.perform(create)
            base = try await store.load(gameID)
        }

        func open() throws -> GroupGameJournal.Game {
            let store = try GroupGameJournal(url: directory.appending(path: "journal.store")) { [weak self] context in
                self?.journalSaves += 1
                if self?.failNextSave == true {
                    self?.failNextSave = false
                    throw Failure("Injected disk save failure")
                }
                try context.save()
            }
            return .init(store: store, scope: scope)
        }

        func queue(_ actions: [GroupGameOperation.Action], in journal: GroupGameJournal.Game) throws -> GroupGameJournal.Entry {
            var entry = try require(journal.recordConfirmed(base, access: access), "Seed the replay journal")
            for action in actions {
                entry = try journal.append(action, editID: entry.editID, submitImmediately: false)
            }
            return entry
        }

        func job(_ journal: GroupGameJournal.Game,
                 load: (() async throws -> (game: GroupGameSnapshot, access: GroupRosterAccess))? = nil,
                 send: ((GroupGameOperation) async throws -> GroupGameReceipt)? = nil) -> GroupGameSyncCoordinator.Job {
            .init(journal: journal, isCurrent: { self.current },
                  load: load ?? { try await self.member.loadWithAccess(self.gameID) },
                  receipt: member.receipt(for:), submit: send ?? member.perform)
        }

        func cleanup() { try? FileManager.default.removeItem(at: directory) }
    }

    private static func temporaryJournalDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func journalGame(in directory: URL, fixture: Fixture, gameID: UUID) throws -> GroupGameJournal.Game {
        let store = try GroupGameJournal(url: directory.appending(path: "journal.store"))
        let namespace = GroupGameJournal.Namespace(account: "fixture", container: "verification", environment: "Development")
        let group = GroupSummary(id: fixture.id, zoneOwner: "owner", name: "Journal fixture", isOwner: true)
        return GroupGameJournal.Game(store: store, scope: .init(namespace: namespace, route: .init(group: group, gameID: gameID)))
    }

    private static func ownerReassignment() async throws {
        let fixture = Fixture()
        let owner = fixture.games(.owner, account: "owner", participantID: "owner-participant")
        let member = fixture.games(.editor, account: "member", participantID: "member-participant")
        let other = fixture.games(.editor, account: "account-not-visible-to-owner", participantID: "other-participant")
        let create = fixture.creation()
        _ = try await member.perform(create)
        let initial = try await member.load(create.gameID)
        let firstHand = scored(1, points: 7, initial)
        _ = try await member.perform(change(initial, .saveHand(round: 1, hand: firstHand)))
        let before = try await owner.load(create.gameID)
        let ownerKey = fixture.scorekeeperKey("owner-participant")
        let memberKey = fixture.scorekeeperKey("member-participant")
        let otherKey = fixture.scorekeeperKey("other-participant")
        let directory = try temporaryJournalDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = try journalGame(in: directory, fixture: fixture, gameID: create.gameID)
        func openAsOwner(scorekeeperName: String?) async -> GroupGameScoring {
            let scoring = GroupGameScoring(hasGroup: { true }, load: {
                let (game, access) = try await owner.loadWithAccess(create.gameID)
                let name = access.isScorekeeper(game.header.scorekeeperKey) ? "You" : scorekeeperName
                return .init(game: game, access: access, scorekeeperName: name)
            }, perform: owner.perform, journal: { local })
            scoring.online = true
            await scoring.refresh()
            return scoring
        }
        let active = await openAsOwner(scorekeeperName: "Member")
        try check(active.managementHeader == before.header && active.canManage && !active.canScore,
                  "The owner's Manage Game row is available while an active member keeps score")
        let reassign = change(before, .reassignScorekeeper(participantKey: ownerKey))
        try await expect(GroupRosterError.notAuthorized, "A member cannot reassign even their own game") {
            _ = try await member.perform(reassign)
        }
        try await expect(GroupGameError.notScorekeeper, "The owner has no implicit scoring access") {
            _ = try await owner.perform(change(before, .saveHand(round: 1, hand: firstHand)))
        }
        fixture.setEligibleParticipants(["owner-participant", "other-participant"], version: "revoked")
        let scoring = await openAsOwner(scorekeeperName: nil)
        guard let abandoned = scoring.managementHeader else {
            throw Failure("Manage Game must be visible when the owner opens an abandoned game")
        }
        try check(abandoned.version == before.header.version && scoring.detail?.scorekeeperName == nil &&
                  scoring.canManage && !scoring.canScore,
                  "The revoked scorekeeper's missing name leaves owner management available and scores read-only")
        try await expect(GroupGameError.scorekeeperUnavailable, "The owner cannot assign a revoked participant") {
            _ = try await owner.perform(change(before, .reassignScorekeeper(participantKey: memberKey)))
        }
        await scoring.reassignScorekeeper(ownerKey, from: abandoned.version)
        let recovered = try await owner.load(create.gameID)
        try check(recovered.header.scorekeeperKey == ownerKey && recovered.header.creatorKey == before.header.creatorKey &&
                  recovered.header.participants == before.header.participants && recovered.rounds == before.rounds &&
                  scoring.detail?.game == recovered && scoring.canScore,
                  "Reassigning from Manage Game preserves history and enables scoring after reloading")
        let secondHand = scored(2, points: 5, recovered)
        _ = try await owner.perform(change(recovered, .saveHand(round: 1, hand: secondHand)))
        let continued = try await owner.load(create.gameID)
        let newAssignment = change(continued, .reassignScorekeeper(participantKey: otherKey))

        fixture.transport.beforeSave = {
            fixture.setEligibleParticipants(["owner-participant"], version: "revoked-during-reassignment")
        }
        try await expect(GroupGameError.staleGame, "Revocation after validation invalidates the share change tag") {
            _ = try await owner.perform(newAssignment)
        }
        try check(try await owner.load(create.gameID) == continued &&
                  fixture.transport.records[owner.receiptID(for: newAssignment)] == nil,
                  "A race against revocation changes neither the game nor its receipts")
        try await expect(GroupGameError.scorekeeperUnavailable, "Retry revalidates the target’s live eligibility") {
            _ = try await owner.perform(newAssignment)
        }
        fixture.setEligibleParticipants(["owner-participant", "other-participant"], version: "approved-again")
        let lateScore = change(continued, .saveHand(round: 1, hand: scored(3, points: 11, continued)))
        fixture.transport.beforeSave = { _ = try await owner.perform(newAssignment) }
        try await expect(GroupGameError.staleGame, "Reassignment wins against a prepared prior-scorekeeper write") {
            _ = try await owner.perform(lateScore)
        }
        let reassigned = try await other.load(create.gameID)
        try check(reassigned.header.scorekeeperKey == otherKey && reassigned.rounds == continued.rounds &&
                  fixture.transport.records[owner.receiptID(for: lateScore)] == nil,
                  "Reassign while an existing scorekeeper is active and leave that scorekeeper’s pending write unapplied")
        try await expect(GroupGameError.notScorekeeper, "Former scorekeeper loses scoring permissions even at the latest revision") {
            _ = try await owner.perform(change(reassigned, .saveHand(round: 1, hand: secondHand)))
        }
        let thirdHand = scored(3, points: 9, reassigned)
        _ = try await other.perform(change(reassigned, .saveHand(round: 1, hand: thirdHand)))
        let latest = try await owner.load(create.gameID)
        try check(latest.rounds.first?.hands == [firstHand, secondHand, thirdHand],
                  "The approved recipient can continue using the share participant ID despite account aliases")
    }

    private static func ownerCancellation() async throws {
        let fixture = Fixture()
        let owner = fixture.games(.owner, account: "owner")
        let member = fixture.games(.editor, account: "member")
        let create = fixture.creation()
        _ = try await member.perform(create)
        let original = try await member.load(create.gameID)
        let hand = scored(1, points: 4, original)
        _ = try await member.perform(change(original, .saveHand(round: 1, hand: hand)))
        let before = try await member.load(create.gameID)
        let cancel = change(before, .cancel)
        try await expect(GroupRosterError.notAuthorized, "A scorekeeper without ownership cannot cancel") {
            _ = try await member.perform(cancel)
        }
        let pendingScore = change(before, .saveHand(round: 1, hand: scored(2, points: 9, before)))
        fixture.transport.beforeSave = { _ = try await owner.perform(cancel) }
        try await expect(GroupGameError.staleGame, "Cancellation atomically invalidates a prepared scoring write") {
            _ = try await member.perform(pendingScore)
        }
        let cancelled = try await member.load(create.gameID)
        try check(cancelled.header.status == .cancelled && cancelled.header.completedAt == nil &&
                  cancelled.rounds == before.rounds && cancelled.header.participants == before.header.participants,
                  "Cancellation is a distinct status and preserves saved scores and snapshots")
        let acknowledged = try await owner.perform(cancel)
        try check(acknowledged.revision == cancelled.header.version.revision && fixture.transport.commits == 3,
                  "Cancellation retry reuses its receipt")
        for action in [GroupGameOperation.Action.saveHand(round: 1, hand: hand), .startNextRound, .complete] {
            try await expect(GroupGameError.invalidTransition, "A cancelled game rejects scoring and progression") {
                _ = try await member.perform(change(cancelled, action))
            }
        }
        try await expect(GroupGameError.invalidTransition, "A cancelled game cannot be reassigned") {
            _ = try await owner.perform(change(cancelled, .reassignScorekeeper(participantKey: fixture.scorekeeperKey("owner-participant"))))
        }
        let finished = fixture.creation()
        _ = try await owner.perform(finished)
        let active = try await owner.load(finished.gameID)
        _ = try await owner.perform(change(active, .complete))
        let completed = try await owner.load(finished.gameID)
        for action in [GroupGameOperation.Action.cancel, .reassignScorekeeper(participantKey: fixture.scorekeeperKey("other-participant"))] {
            try await expect(GroupGameError.invalidTransition, "Completed games cannot be cancelled or reassigned") {
                _ = try await owner.perform(change(completed, action))
            }
        }
        _ = try await owner.perform(change(completed, .delete))
        _ = try await owner.perform(change(cancelled, .delete))
        let headers = fixture.transport.records.values.filter { GroupGameStore.gameUUID($0.record.recordID) != nil }
        try check(try await owner.list { Array(headers) }.isEmpty, "The owner can permanently delete completed and cancelled games")
    }

    private static func ownerDeletion() async throws {
        let fixture = Fixture()
        let owner = fixture.games(.owner, account: "owner")
        let member = fixture.games(.editor, account: "member")
        let create = fixture.creation()
        _ = try await member.perform(create)
        let unrelated = fixture.creation()
        _ = try await owner.perform(unrelated)
        let untouched = try await owner.load(unrelated.gameID)
        let before = try await member.load(create.gameID)
        let score = change(before, .saveHand(round: 1, hand: scored(1, points: 3, before)))
        fixture.transport.beforeSave = { _ = try await member.perform(score) }
        try await expect(GroupGameError.staleGame, "A stale deletion cannot remove a newly scored game") {
            _ = try await owner.perform(change(before, .delete))
        }
        let current = try await member.load(create.gameID)
        let delete = change(current, .delete)
        try await expect(GroupRosterError.notAuthorized, "A member cannot delete even their own game") {
            _ = try await member.perform(delete)
        }
        fixture.transport.beforeSave = { throw CKError(.limitExceeded) }
        try await expect(GroupGameError.deletionTooLarge, "CloudKit batch limits fail without partially deleting the game") {
            _ = try await owner.perform(delete)
        }
        try check(try await member.load(create.gameID) == current &&
                  fixture.transport.records[owner.receiptID(for: delete)] == nil,
                  "A rejected delete preserves the header, scores, and previous receipts")

        let directory = try temporaryJournalDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = try journalGame(in: directory, fixture: fixture, gameID: create.gameID)
        let scoring = GroupGameScoring(hasGroup: { true }, load: {
            let result = try await owner.loadWithAccess(create.gameID)
            return .init(game: result.game, access: result.access, scorekeeperName: nil)
        }, perform: owner.perform, journal: { local })
        scoring.online = true
        await scoring.refresh()
        let recordsBeforeRejection = Set(fixture.transport.records.keys)
        fixture.transport.beforeSave = { throw CKError(.limitExceeded) }
        await scoring.delete(from: current.header.version)
        try check(scoring.changeIssue == GroupGameError.deletionTooLarge.errorDescription &&
                  !scoring.isDeleted && !scoring.hasRetryRequest && scoring.detail?.game == current &&
                  Set(fixture.transport.records.keys) == recordsBeforeRejection,
                  "Manage Game reports the delete limit and leaves the scorecard, tombstone state, and children intact")

        let lateScore = change(current, .saveHand(round: 1, hand: scored(2, points: 6, current)))
        fixture.transport.beforeSave = {
            fixture.transport.afterSave = { throw GroupAtomicWriteError.unconfirmed(CKError(.networkFailure)) }
            _ = try await owner.perform(delete)
        }
        try await expect(GroupGameError.staleGame, "Deletion invalidates a pending write before its atomic commit") {
            _ = try await member.perform(lateScore)
        }
        let recovered = try await owner.perform(delete)
        let ids = try await fixture.transport.gameChildren(of: owner.gameID(create.gameID)).map(\.record.recordID)
        try check(recovered.revision == current.header.version.revision + 1 &&
                  ids == [owner.receiptID(for: delete)] && fixture.transport.commits == 4,
                  "An ambiguous deletion keeps one receipt and deletes all previous rounds and receipts atomically")
        let tombstone = fixture.transport.records[owner.gameID(create.gameID)]?.record
        try check(tombstone?["deletedAt"] is Date && tombstone?["participants"] == nil &&
                  tombstone?["scorekeeperKey"] == nil, "The durable marker contains no players or scorekeeper identity")
        let headers = fixture.transport.records.values.filter { GroupGameStore.gameUUID($0.record.recordID) != nil }
        try check(try await member.list { Array(headers) } == [untouched.header], "Fresh history omits deleted games")
        try check(try await owner.load(unrelated.gameID) == untouched, "Deletion leaves other games alone")
        try await expect(GroupGameError.gameDeleted, "The old game route cannot reopen the game") {
            _ = try await member.load(create.gameID)
        }
        for operation in [create, score, lateScore] {
            try await expect(GroupGameError.gameDeleted, "A stale device cannot recreate or modify the deleted game") {
                _ = try await member.perform(operation)
            }
        }
        try await expect(GroupGameError.gameDeleted, "A different delete operation cannot delete the tombstone") {
            _ = try await owner.perform(change(current, .delete))
        }
    }

    private static func historyAndSelection() async throws {
        let fixture = Fixture()
        let owner = fixture.games(.owner, account: "owner")
        let member = fixture.games(.editor, account: "member")
        let ownerGame = fixture.creation()
        _ = try await owner.perform(ownerGame)

        var selection = GroupGameSelection()
        let first = fixture.playerIDs[0]
        let second = fixture.playerIDs[1]
        selection.select(second, isSelected: true)
        try check(!selection.canStart, "A group game needs at least two distinct players")
        selection.select(second, isSelected: true)
        selection.select(first, isSelected: true)
        try check(selection.canStart && selection.playerIDs == [second, first], "Selection follows tap order without duplicates")
        selection.select(second, isSelected: false)
        selection.select(second, isSelected: true)
        try check(selection.playerIDs == [first, second], "Reselecting moves the player to the end")
        selection.retainActivePlayers([fixture.players[0]])
        try check(selection.playerIDs == [second] && !selection.canStart, "Refreshing removes unavailable players")
        selection.select(first, isSelected: true)
        let memberGame = GroupGameOperation.create(
            groupID: fixture.id, gameID: UUID(), playerIDs: selection.playerIDs
        )
        _ = try await member.perform(memberGame)

        let headers = fixture.transport.records.values.filter { GroupGameStore.gameUUID($0.record.recordID) != nil }
        try check(headers.count == 2, "Game IDs exclude round and operation records")
        let listed = try await member.list { Array(headers) }
        let ownerListed = try await owner.list { Array(headers) }
        try check(listed == ownerListed && Set(listed.map(\.id)) == Set([ownerGame.gameID, memberGame.gameID]),
                  "Owner and member history both include games created by other members")
        try check(listed.first { $0.id == memberGame.gameID }?.participants.map(\.playerID) == [second, first],
                  "History preserves the selected seating order")
        let inaccessible = fixture.games(authorize: { throw GroupRosterError.accessLost })
        try await expect(GroupRosterError.accessLost, "Revoked membership cannot load game history") {
            _ = try await inaccessible.list { throw Failure("A denied request reached the fetch") }
        }
        let otherGroup = Fixture().games(.owner, account: "owner")
        try await expect(GroupGameError.invalidRecord, "History rejects headers from another group zone") {
            _ = try await otherGroup.list { Array(headers) }
        }
    }

    static func change(_ snapshot: GroupGameSnapshot, _ action: GroupGameOperation.Action) -> GroupGameOperation {
        let header = snapshot.header
        return GroupGameOperation(id: UUID(), groupID: header.groupID, gameID: header.id,
                                  expectedVersion: header.version, action: action)
    }

    private static func scored(_ number: Int, points: Int, _ snapshot: GroupGameSnapshot) -> GroupGameHand {
        let scores = Dictionary(uniqueKeysWithValues: snapshot.header.participants.map { ($0.playerID, points) })
        return GroupGameHand(number: number, scores: scores)
    }

    static func check(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure(message) }
    }

    static func require<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw Failure(message) }
        return value
    }

    static func expect<Issue: Error & Equatable>(
        _ issue: Issue, _ message: String, operation: () async throws -> Void
    ) async throws {
        do {
            try await operation()
            throw Failure(message)
        } catch let actual as Issue {
            try check(actual == issue, "\(message): received \(actual), expected \(issue)")
        }
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    final class Fixture {
        let id = UUID()
        let playerIDs = [UUID(), UUID()]
        let transport = MemoryStore()
        var players: [GroupPlayerIdentity] = []
        private var shareID: CKRecord.ID {
            CKRecord.ID(recordName: "test-share", zoneID: zone)
        }
        private var zone: CKRecordZone.ID {
            CKRecordZone.ID(zoneName: "RummyGroup-\(id.uuidString)", ownerName: "owner")
        }
        private var eligibleParticipantIDs = ["owner-participant", "member-participant", "other-participant"]

        init() {
            let key = GroupRosterAccess(role: .owner, groupID: id, account: "owner").creatorKey
            players = playerIDs.enumerated().reversed().map {
                GroupPlayerIdentity(id: $0.element, groupID: id, creatorKey: key,
                                    displayName: "Player \($0.offset)", retiredAt: nil, changeTag: "player")
            }
            setEligibleParticipants(eligibleParticipantIDs, version: "share-1")
        }

        func setEligibleParticipants(_ ids: [String], version: String) {
            eligibleParticipantIDs = ids
            let share = CKRecord(recordType: "TestShare", recordID: shareID)
            transport.records[shareID] = GroupStoredRecord(share, changeTag: version)
        }

        func scorekeeperKey(_ participantID: String) -> String {
            GroupRosterAccess.scorekeeperKey(groupID: id, participantID: participantID)
        }

        func creation() -> GroupGameOperation {
            GroupGameOperation.create(groupID: id, gameID: UUID(), playerIDs: playerIDs)
        }

        func games(_ role: GroupRosterAccess.Role, account: String, participantID: String? = nil) -> GroupGameStore {
            games(authorize: {
                GroupRosterAccess(role: role, groupID: self.id, account: account, participantID: participantID)
            })
        }

        func games(
            authorize: @escaping () async throws -> GroupRosterAccess,
            verifyAccount: @escaping () async throws -> Void = {}
        ) -> GroupGameStore {
            return GroupGameStore(groupID: id, root: CKRecord.ID(recordName: "group", zoneID: zone), store: transport,
                                  authorize: authorize, verifyAccount: verifyAccount, loadPlayers: { self.players },
                                  loadOwnerAuthority: {
                guard let share = try await self.transport.record(for: self.shareID) else {
                    throw Failure("Missing mock share")
                }
                return GroupGameOwnerAuthority(share: share, eligibleKeys: Set(self.eligibleParticipantIDs.map {
                    self.scorekeeperKey($0)
                }))
            })
        }
    }

    final class MemoryStore: GroupGameRecordStore {
        var records: [CKRecord.ID: GroupStoredRecord] = [:]
        var beforeSave: (() async throws -> Void)?
        var afterSave: (() async throws -> Void)?
        private(set) var commits = 0
        private(set) var receiptReads = 0

        func record(for id: CKRecord.ID) async throws -> GroupStoredRecord? {
            if id.recordName.hasPrefix("game-op-") { receiptReads += 1 }
            return try records[id].map { try copy($0, tag: $0.changeTag) }
        }

        func gameChildren(of game: CKRecord.ID) async throws -> [GroupStoredRecord] {
            try records.values.filter { $0.record.parent?.recordID == game }.map { try copy($0, tag: $0.changeTag) }
        }

        func saveAtomically(_ values: [GroupStoredRecord]) async throws -> [CKRecord.ID: GroupStoredRecord] {
            try await modify(values, deleting: [])
        }

        func saveManagement(
            _ values: [GroupStoredRecord], deleting ids: [CKRecord.ID], checking share: GroupStoredRecord
        ) async throws -> [CKRecord.ID: GroupStoredRecord] {
            try await modify(values + [share], deleting: ids)
        }

        private func modify(
            _ values: [GroupStoredRecord], deleting ids: [CKRecord.ID]
        ) async throws -> [CKRecord.ID: GroupStoredRecord] {
            let before = beforeSave
            beforeSave = nil
            try await before?()
            guard values.allSatisfy({ records[$0.record.recordID]?.changeTag == $0.changeTag }),
                  ids.allSatisfy({ records[$0] != nil }) else {
                throw GroupAtomicWriteError.conflict
            }
            let revision = commits + 1
            let saved = try Dictionary(uniqueKeysWithValues: values.map { entry in
                (entry.record.recordID, try copy(entry, tag: String(revision)))
            })
            let output = try saved.mapValues { try copy($0, tag: $0.changeTag) }
            for id in ids { records.removeValue(forKey: id) }
            records.merge(saved) { _, new in new }
            commits = revision
            let after = afterSave
            afterSave = nil
            try await after?()
            return output
        }

        private func copy(_ entry: GroupStoredRecord, tag: String?) throws -> GroupStoredRecord {
            guard let record = entry.record.copy() as? CKRecord else { throw Failure("Couldn’t copy test record") }
            return GroupStoredRecord(record, changeTag: tag)
        }
    }
}
