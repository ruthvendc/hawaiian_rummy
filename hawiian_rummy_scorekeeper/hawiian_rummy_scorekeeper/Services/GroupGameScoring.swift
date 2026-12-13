import Foundation
import Observation

@Observable
final class GroupGameScoring {
    struct Detail {
        let game: GroupGameSnapshot
        let access: GroupRosterAccess
        let scorekeeperName: String?

        var canScore: Bool {
            game.header.status == .inProgress && access.canAdd && access.isScorekeeper(game.header.scorekeeperKey)
        }
    }

    struct EditVersion: Equatable {
        let confirmed: GroupGameVersion
        let local: UUID
    }

    struct Draft {
        let id = UUID()
        let round: Int
        let hand: Int
        let participants: [GroupGameParticipant]
        let isCorrection: Bool
        let originalValues: [UUID: String]
        var version: EditVersion
        var values: [UUID: String]

        var scores: [UUID: Int]? {
            GameRules.parsedScores(for: participants.map(\.playerID), values: values)
        }
    }

    private let load: () async throws -> Detail
    private let perform: (GroupGameOperation) async throws -> GroupGameReceipt
    private let loadCandidates: () async throws -> [GroupGameScorekeeperCandidate]
    private let hasGroup: () -> Bool
    private let groupName: () -> String?
    private let gameIsUnavailable: () -> Bool
    private let noteGameUnavailable: () -> Void
    private let journal: () throws -> GroupGameJournal.Game
    private let coordinator: GroupGameSyncCoordinator
    private let makeSyncJob: (GroupGameJournal.Game) -> GroupGameSyncCoordinator.Job
    private let requestSync: () -> Void
    private let didRename: () -> Void
    private let makeConflictReview: ((GroupGameJournal.Scope) -> GroupGameReviewModel)?
    private var saved: GroupGameJournal.Entry?
    private var journalReadFailed = false
    private var showsLocalScorecard = false
    private var ownerPending: GroupGameOperation?
    private(set) var awaitingOnlineReadback = false
    private var accessLost = false
    private var isFresh = false
    private var connectionGeneration = UUID()
    @ObservationIgnored private var needsPostResolutionRead = false
    @ObservationIgnored private var postResolutionReadScheduled = false

    private(set) var detail: Detail?
    private(set) var draft: Draft?
    private(set) var suspendedEntry: Draft?
    private(set) var isRefreshing = false
    private(set) var isSubmitting = false {
        didSet { if !isSubmitting { schedulePostResolutionRead() } }
    }
    private(set) var loadIssue: String?
    private(set) var changeIssue: String?
    private(set) var isDeleted = false
    private(set) var journalWasRead = false
    private var classifiedJournalChange: UUID?
    private(set) var conflictReview: GroupGameReviewModel?
    private(set) var showsPreviouslyConfirmedScores = false
    var online = false {
        didSet {
            guard online != oldValue else { return }
            connectionGeneration = UUID()
            if !online {
                isFresh = false
                if canView, hasWorkToReview { restoreJournal() }
            }
        }
    }

    init(
        hasGroup: @escaping () -> Bool,
        groupName: @escaping () -> String? = { nil },
        load: @escaping () async throws -> Detail,
        perform: @escaping (GroupGameOperation) async throws -> GroupGameReceipt,
        journal: @escaping () throws -> GroupGameJournal.Game,
        coordinator: GroupGameSyncCoordinator? = nil,
        receipt: @escaping (GroupGameOperation) async throws -> GroupGameReceipt? = { _ in nil },
        makeSyncJob: ((GroupGameJournal.Game) -> GroupGameSyncCoordinator.Job)? = nil,
        requestSync: @escaping () -> Void = {},
        didRename: @escaping () -> Void = {},
        loadCandidates: @escaping () async throws -> [GroupGameScorekeeperCandidate] = { [] },
        gameIsUnavailable: @escaping () -> Bool = { false },
        noteGameUnavailable: @escaping () -> Void = {},
        makeConflictReview: ((GroupGameJournal.Scope) -> GroupGameReviewModel)? = nil
    ) {
        self.hasGroup = hasGroup
        self.groupName = groupName
        self.load = load
        self.perform = perform
        self.journal = journal
        self.coordinator = coordinator ?? GroupGameSyncCoordinator()
        self.makeSyncJob = makeSyncJob ?? { game in
            .init(journal: game, isCurrent: hasGroup, load: {
                let detail = try await load()
                return (detail.game, detail.access)
            }, receipt: receipt, submit: perform)
        }
        self.requestSync = requestSync
        self.didRename = didRename
        self.loadCandidates = loadCandidates
        self.gameIsUnavailable = gameIsUnavailable
        self.noteGameUnavailable = noteGameUnavailable
        self.makeConflictReview = makeConflictReview
    }

    convenience init(route: GroupGameRoute, groups: GroupsModel, didRename: @escaping () -> Void = {}) {
        let account = groups.scoringAccount ?? groups.account
        let group = route.group
        let reviewScope = { groups.scoringAccount == account ? groups.gameReviewScope(for: route) : nil }
        let hasGroup = {
            account != nil && groups.scoringAccount == account && groups.containsGroup(group) &&
                reviewScope().flatMap { groups.gameReviewContext(for: $0)?.membershipDenied } != true
        }
        self.init(hasGroup: hasGroup, groupName: {
            groups.groups.first { $0.scope == group.scope }?.name
        }, load: {
            guard hasGroup() else { throw GroupRepositoryError.accountChanged }
            return try await groups.withSharedGroup(group, session: groups.accountGeneration) { repository, account in
                let (game, access) = try await repository.games(for: group, account: account).loadWithAccess(route.gameID)
                let key = game.header.scorekeeperKey
                let name = access.isScorekeeper(key) ? "You" : try await repository.gameScorekeeperNames(for: group, account: account)[key]
                return Detail(game: game, access: access, scorekeeperName: name)
            }
        }, perform: { operation in
            guard hasGroup() else { throw GroupRepositoryError.accountChanged }
            let receipt = try await groups.withSharedGroup(group, session: groups.accountGeneration, gameID: route.gameID) { repository, account in
                try await repository.games(for: group, account: account).perform(operation)
            }
            if case .delete = operation.action, let scope = reviewScope() { groups.noteGameUnavailableForReview(scope) }
            return receipt
        }, journal: {
            try groups.gameJournal(for: route, account: account)
        }, coordinator: groups.gameSync, makeSyncJob: groups.gameSyncJob(for:), requestSync: groups.requestGameSync,
        didRename: didRename,
        loadCandidates: {
            guard hasGroup() else { throw GroupRepositoryError.accountChanged }
            return try await groups.withSharedGroup(group, session: groups.accountGeneration) { repository, account in
                try await repository.gameScorekeeperCandidates(for: group, account: account)
            }
        }, gameIsUnavailable: {
            reviewScope().flatMap { groups.gameReviewContext(for: $0)?.gameUnavailable } == true
        }, noteGameUnavailable: {
            if let scope = reviewScope() { groups.noteGameUnavailableForReview(scope) }
        }, makeConflictReview: {
            GroupGameReviewModel(scope: $0, groups: groups)
        })
    }

    var canView: Bool { !accessLost && hasGroup() }
    var navigationTitle: String {
        guard canView else { return "Group Game" }
        if canPresentOrdinaryGame, canShowGame, let title = detail?.game.header.title { return title }
        return groupName().flatMap(Game.normalizedTitle) ?? "Group Game"
    }
    var canShowGame: Bool { canView && !gameIsUnavailable() }
    var hasLiveSnapshot: Bool { canShowGame && online && isFresh }
    var hasWorkToReview: Bool { saved?.hasWorkToReview == true && !journalReadFailed }
    var canPresentOrdinaryGame: Bool {
        canView && journalWasRead && classifiedJournalChange == coordinator.changeID && !hasWorkToReview
    }
    var isBusy: Bool { isRefreshing || isSubmitting }
    var canScore: Bool {
        canShowGame && !isBusy && ownerPending == nil && showsLocalScorecard && detail?.canScore == true &&
            saved?.isEligible == true && saved?.needsReview == false
    }
    var canStartChange: Bool { canScore && draft == nil }
    var canBeginCorrection: Bool {
        canPresentOrdinaryGame && canScore && editVersion != nil && draft?.isCorrection != true && !draftNeedsReview
    }
    var editVersion: EditVersion? {
        guard let saved, let header = detail?.game.header, showsLocalScorecard else { return nil }
        return EditVersion(confirmed: header.version, local: saved.editID)
    }
    var managementHeader: GroupGameHeader? {
        guard canView, let detail, detail.access.role == .owner else { return nil }
        return detail.game.header
    }
    var canManage: Bool {
        hasLiveSnapshot && !isBusy && ownerPending == nil && managementHeader != nil && draft == nil &&
            saved?.operations.isEmpty != false
    }
    var renameHeader: GroupGameHeader? {
        guard canPresentOrdinaryGame, canShowGame, let detail,
              detail.access.canRename(detail.game.header) else { return nil }
        return detail.game.header
    }
    var canRename: Bool {
        hasLiveSnapshot && !isBusy && ownerPending == nil && renameHeader != nil &&
            saved?.operations.isEmpty != false
    }
    var pending: GroupGameOperation? {
        if let ownerPending { return ownerPending }
        guard let head = saved?.operations.first, head.state == .pendingConfirmation else { return nil }
        return head.request
    }
    var hasRetryRequest: Bool { ownerPending != nil || (saved?.operations.isEmpty == false && saved?.needsReview == false) }
    var canRetry: Bool {
        canView && (ownerPending != nil || !gameIsUnavailable()) && online && !isBusy && hasRetryRequest &&
            saved.map { !coordinator.isRunning($0.scope) } != false
    }
    var awaitingReadback: Bool {
        if awaitingOnlineReadback { return true }
        if case .synced = saved?.operations.first?.state { return true }
        return false
    }
    var syncStatus: String? {
        guard !journalReadFailed else { return nil }
        if let saved { return coordinator.status(for: saved) }
        return detail == nil ? nil : "Synced"
    }
    var draftNeedsReview: Bool {
        guard let draft, let editVersion else { return false }
        return draft.version != editVersion
    }
    var savedDraftHand: GroupGameHand? {
        guard let draft, let round = round(number: draft.round) else { return nil }
        return round.hands.first { $0.number == draft.hand }
    }
    var canReviewDraft: Bool {
        guard canScore, let draft, let round = round(number: draft.round), draftNeedsReview else { return false }
        if draft.isCorrection { return savedDraftHand != nil }
        return acceptsHand(draft.hand, in: round)
    }
    var canSaveDraft: Bool {
        guard canScore, let draft, !draftNeedsReview, draft.scores != nil else { return false }
        return !draft.isCorrection || savedDraftHand != nil
    }

    func refresh(forceConflictRead: Bool = false) async {
        guard canView, !isBusy else { return }
        restoreJournal()
        if forceConflictRead, let conflictReview {
            await conflictReview.refresh()
        } else {
            await reload()
        }
    }

    func journalDidChange() {
        guard canView else { return }
        restoreJournal(conflictsOnly: isBusy)
        conflictReview?.journalDidChange()
        schedulePostResolutionRead()
    }

    func discardInaccessibleGame() {
        if detail != nil || saved != nil {
            GroupAccountLaunchDiagnostic.activeTrace?.record("Open scorecard cleared from memory · \(accessLost ? "access lost reported" : "verified account or cached group scope unavailable")")
        }
        detail = nil
        draft = nil
        suspendedEntry = nil
        saved = nil
        journalReadFailed = false
        journalWasRead = false
        classifiedJournalChange = nil
        conflictReview?.close()
        conflictReview = nil
        needsPostResolutionRead = false
        showsLocalScorecard = false
        showsPreviouslyConfirmedScores = false
        ownerPending = nil
        loadIssue = nil
        changeIssue = nil
        awaitingOnlineReadback = false
        isFresh = false
        isDeleted = false
    }

    func beginScores(round number: Int, hand: Int) {
        guard canStartChange,
              let round = round(number: number), acceptsHand(hand, in: round) else { return }
        let existing = round.hands.first { $0.number == hand }
        startDraft(round: number, hand: hand, existing: existing)
    }

    func beginCorrection(round number: Int, hand: Int) {
        guard canBeginCorrection, let round = round(number: number), acceptsHand(hand, in: round),
              let existing = round.hands.first(where: { $0.number == hand }) else { return }
        suspendedEntry = draft
        startDraft(round: number, hand: hand, existing: existing)
    }

    private func startDraft(round number: Int, hand: Int, existing: GroupGameHand?) {
        guard let game = detail?.game, let version = editVersion else { return }
        let values = Dictionary(uniqueKeysWithValues: (existing?.scores ?? []).map { ($0.playerID, String($0.points)) })
        draft = Draft(round: number, hand: hand, participants: game.header.participants, isCorrection: existing != nil,
                      originalValues: values, version: version, values: values)
        changeIssue = nil
    }

    func updateScore(for id: UUID, value: String, draftID: UUID? = nil) {
        guard !isSubmitting, canView, detail?.canScore == true,
              draftID == nil || draft?.id == draftID else { return }
        draft?.values[id] = value
    }

    func closeDraft(draftID: UUID? = nil) {
        guard !isSubmitting, draftID == nil || draft?.id == draftID else { return }
        finishScoreDraft()
    }

    func reviewDraft(draftID: UUID? = nil) {
        guard canReviewDraft, let editVersion, draftID == nil || draft?.id == draftID else { return }
        draft?.version = editVersion
        changeIssue = nil
    }

    func saveDraft(draftID: UUID? = nil) async {
        guard canSaveDraft, let draft, draftID == nil || draft.id == draftID, let scores = draft.scores else { return }
        await saveScore(.saveHand(round: draft.round, hand: GroupGameHand(number: draft.hand, scores: scores)),
                        from: draft.version)
    }

    private func finishScoreDraft(afterCorrectionFrom original: EditVersion? = nil, to version: EditVersion? = nil) {
        draft = suspendedEntry
        suspendedEntry = nil
        // Only carry a still-open hand across the exact change made by its own correction.
        if let draft, let original, let version, draft.version == original, canShowGame,
           detail?.canScore == true, saved?.isEligible == true, saved?.needsReview == false,
           let activeRound = detail?.game.rounds.last, draft.round == activeRound.id.number,
           draft.hand == activeRound.hands.count + 1, acceptsHand(draft.hand, in: activeRound),
           draft.participants == detail?.game.header.participants {
            self.draft?.version = version
        }
    }

    func advance(from version: EditVersion) async {
        guard canStartChange, detail?.game.rounds.last?.hands.count == LevelDefinition.all.count else { return }
        await saveScore(.startNextRound, from: version)
    }

    func complete(from version: EditVersion) async {
        guard canStartChange else { return }
        await saveScore(.complete, from: version)
    }

    func scorekeeperCandidates() async throws -> [GroupGameScorekeeperCandidate] {
        guard canManage else { throw GroupGameError.invalidTransition }
        return try await loadCandidates()
    }

    func reassignScorekeeper(_ key: String, from version: GroupGameVersion) async {
        await manage(.reassignScorekeeper(participantKey: key), from: version)
    }

    func rename(to name: String, from version: GroupGameVersion) async {
        guard let title = Game.normalizedTitle(name), let header = renameHeader else { return }
        guard online else {
            changeIssue = "Connect to iCloud to rename this game."
            return
        }
        guard canRename, header.version == version else {
            changeIssue = "Refresh the game and finish syncing scores before renaming."
            return
        }
        guard title != header.title else { return }
        await sendOnlineChange(GroupGameOperation(id: UUID(), groupID: header.groupID, gameID: header.id,
                                                  expectedVersion: version, action: .rename(title: title)))
    }

    func cancel(from version: GroupGameVersion) async {
        await manage(.cancel, from: version)
    }

    func delete(from version: GroupGameVersion) async {
        await manage(.delete, from: version)
    }

    func retry() async {
        guard canRetry else { return }
        if let ownerPending {
            await sendOnlineChange(ownerPending)
        } else {
            do {
                let local = try journal()
                isSubmitting = true
                changeIssue = nil
                defer { isSubmitting = false }
                await synchronize(local, oneOperation: false)
            } catch {
                changeIssue = "Couldn’t open saved scoring on this device."
            }
        }
    }

    private func round(number: Int) -> GroupGameRound? {
        detail?.game.rounds.first { $0.id.number == number }
    }

    private func acceptsHand(_ hand: Int, in round: GroupGameRound) -> Bool {
        (1...LevelDefinition.all.count).contains(hand) &&
            (hand <= round.hands.count ||
             (round.id == detail?.game.rounds.last?.id && hand == round.hands.count + 1))
    }

    private func saveScore(_ action: GroupGameOperation.Action, from version: EditVersion) async {
        guard editVersion == version else {
            changeIssue = GroupGameJournalError.staleEditor.localizedDescription
            return
        }
        let submitImmediately = hasLiveSnapshot
        isSubmitting = true
        changeIssue = nil
        defer { isSubmitting = false }
        do {
            let local = try journal()
            let entry = try local.append(action, editID: version.local, submitImmediately: submitImmediately)
            try showLocal(entry)
            coordinator.journalChanged()
            var knownEntry = entry
            if let appended = entry.operations.last, appended.state == .pendingConfirmation {
                isFresh = false
                await synchronize(local, oneOperation: true, onExactCheckpoint: { operationID, checkpoint in
                    if operationID == appended.request.id { knownEntry = checkpoint }
                })
            } else {
                requestSync()
            }
            if case .saveHand = action {
                let resumeVersion = saved?.editID == knownEntry.editID ? editVersion : nil
                finishScoreDraft(afterCorrectionFrom: version, to: resumeVersion)
            }
        } catch GroupGameJournalError.staleEditor {
            restoreJournal()
            changeIssue = GroupGameJournalError.staleEditor.localizedDescription
        } catch {
            changeIssue = "Couldn’t save the change on this device. Try again."
        }
    }

    private func synchronize(
        _ local: GroupGameJournal.Game, oneOperation: Bool,
        onExactCheckpoint: (UUID, GroupGameJournal.Entry) -> Void = { _, _ in }
    ) async {
        let version = saved?.confirmed.header.version
        await coordinator.run(makeSyncJob(local), oneOperation: oneOperation, onExactCheckpoint: onExactCheckpoint)
        guard canView else { discardInaccessibleGame(); return }
        restoreJournal()
        if saved?.confirmed.header.version != version, saved?.needsReview == false { isFresh = online }
        if saved?.needsReview == true { await reload() }
        requestSync()
    }

    private func manage(_ action: GroupGameOperation.Action, from version: GroupGameVersion) async {
        guard canManage, let header = managementHeader else { return }
        guard header.version == version else {
            changeIssue = "This game changed. Review the latest information before trying again."
            return
        }
        await sendOnlineChange(GroupGameOperation(id: UUID(), groupID: header.groupID, gameID: header.id,
                                                  expectedVersion: version, action: action))
    }

    private func sendOnlineChange(_ operation: GroupGameOperation) async {
        let local = try? journal()
        let before = editVersion
        if operation.action.requiresOwner { ownerPending = operation }
        isFresh = false
        isSubmitting = true
        changeIssue = nil
        defer { isSubmitting = false }
        do {
            let receipt = try await perform(operation)
            if case .delete = operation.action {
                flagLocalChange(in: local, hide: true)
                markDeleted()
            }
            guard canView else { discardInaccessibleGame(); return }
            ownerPending = nil
            awaitingOnlineReadback = true
            if case .rename = operation.action { didRename() }
            await reload()
            if case .rename = operation.action, let before, before.confirmed == operation.expectedVersion,
               let after = editVersion, after.confirmed.revision == receipt.revision,
               receipt.committedVersion.map({ $0 == after.confirmed }) != false, hasLiveSnapshot {
                // Carry open score editors across this confirmed metadata-only revision.
                if draft?.version == before { draft?.version = after }
                if suspendedEntry?.version == before { suspendedEntry?.version = after }
            }
        } catch {
            guard handleAccess(error) else { return }
            switch error {
            case GroupGameError.staleGame, GroupGameError.scorekeeperUnavailable, GroupGameError.deletionTooLarge,
                 GroupGameError.notScorekeeper, GroupGameError.invalidTransition, GroupGameError.gameNotFound,
                 GroupGameError.renameNotAuthorized, GroupGameError.invalidTitle, GroupRosterError.notAuthorized:
                ownerPending = nil
                changeIssue = GroupsModel.message(for: error)
                await reload()
            case GroupGameError.gameDeleted:
                ownerPending = nil
                flagLocalChange(in: local, hide: true)
                markDeleted()
            default:
                if case .rename = operation.action {
                    changeIssue = "Couldn’t confirm the name change. Refresh the game before trying again."
                } else {
                    changeIssue = "Couldn’t confirm the change. Retry to check the same request."
                }
            }
        }
    }

    private func restoreJournal(conflictsOnly: Bool = false) {
        do {
            let entry = try journal().load()
            classifiedJournalChange = coordinator.changeID
            let wasReviewing = saved?.hasWorkToReview == true
            if conflictsOnly, entry?.needsReview != true, !wasReviewing { return }
            if let entry, entry.operations.isEmpty, !entry.needsReview {
                if wasReviewing { needsPostResolutionRead = true }
            } else {
                needsPostResolutionRead = false
            }
            saved = entry
            journalReadFailed = false
            journalWasRead = true
            if let entry, entry.hasWorkToReview, let makeConflictReview {
                if conflictReview?.scope != entry.scope || conflictReview?.hasResolved == true {
                    conflictReview = makeConflictReview(entry.scope)
                }
                detail = nil
                showsLocalScorecard = false
                showsPreviouslyConfirmedScores = false
                isFresh = false
                return
            }
            conflictReview = nil
            if let saved, saved.needsReview {
                if showsLocalScorecard || !hasLiveSnapshot {
                    isFresh = false
                    detail = saved.isEligible && canShowGame
                        ? Detail(game: saved.confirmed, access: saved.access, scorekeeperName: nil) : nil
                    showsPreviouslyConfirmedScores = detail != nil
                }
                showsLocalScorecard = false
                return
            }
            showsPreviouslyConfirmedScores = false
            if let saved, saved.canResume || (saved.operations.isEmpty && saved.confirmed.header.status == .completed &&
                (showsLocalScorecard || detail != nil)) {
                let version = saved.confirmed.header.version
                let displayed = detail?.game.header.version
                if !hasLiveSnapshot || version == displayed || version.revision > (displayed?.revision ?? 0) {
                    if version != displayed { isFresh = false }
                    try showLocal(saved)
                } else {
                    showsLocalScorecard = false
                }
            } else if showsLocalScorecard {
                detail = nil
                showsLocalScorecard = false
            }
        } catch {
            needsPostResolutionRead = false
            journalReadFailed = true
            journalWasRead = false
            classifiedJournalChange = nil
            conflictReview?.close()
            conflictReview = nil
            if showsLocalScorecard || showsPreviouslyConfirmedScores { detail = nil }
            showsLocalScorecard = false
            showsPreviouslyConfirmedScores = false
            loadIssue = "Couldn’t open saved scoring on this device."
        }
    }

    private func showLocal(_ entry: GroupGameJournal.Entry) throws {
        detail = Detail(game: try entry.scorecard(), access: entry.access, scorekeeperName: "You")
        saved = entry
        showsLocalScorecard = true
        showsPreviouslyConfirmedScores = false
        isDeleted = false
    }

    private func schedulePostResolutionRead() {
        guard needsPostResolutionRead, !postResolutionReadScheduled, !isBusy, canView, online else { return }
        postResolutionReadScheduled = true
        Task { [weak self] in
            guard let self else { return }
            self.postResolutionReadScheduled = false
            guard self.needsPostResolutionRead else { return }
            await self.refresh()
        }
    }

    private func reload() async {
        if let conflictReview {
            await conflictReview.refreshIfNeeded()
            return
        }
        guard canView, online, !isRefreshing, !Task.isCancelled else { return }
        let local = try? journal()
        let readContext = try? local?.refreshContext()
        let connection = connectionGeneration
        needsPostResolutionRead = false
        isFresh = false
        isRefreshing = true
        loadIssue = nil
        defer {
            isRefreshing = false
            schedulePostResolutionRead()
        }
        do {
            let loaded = try await load()
            guard conflictReview == nil, canShowGame, !Task.isCancelled, connection == connectionGeneration else { return }
            do {
                guard let readContext else { throw GroupGameJournalError.unavailable }
                let current = try journal()
                // Check before publishing the response. The writeback checks again in the journal transaction.
                guard try current.refreshContext() == readContext else { throw GroupGameJournalError.staleEditor }
                let previousEditID = saved?.editID
                if saved?.needsReview != true {
                    saved = try current.recordConfirmed(loaded.game, access: loaded.access, refreshing: readContext)
                }
                detail = loaded
                showsLocalScorecard = false
                showsPreviouslyConfirmedScores = false
                isFresh = true
                isDeleted = false
                awaitingOnlineReadback = false
                journalReadFailed = false
                if saved?.editID != previousEditID { coordinator.journalChanged() }
                classifiedJournalChange = coordinator.changeID
                if saved?.hasWorkToReview == true, makeConflictReview != nil {
                    restoreJournal()
                } else if let saved, !saved.needsReview,
                   saved.confirmed.header.version.revision >= loaded.game.header.version.revision,
                   saved.canResume || saved.confirmed.header.version != loaded.game.header.version {
                    try showLocal(saved)
                }
            } catch GroupGameJournalError.staleEditor {
                restoreJournal()
            } catch {
                journalReadFailed = true
                loadIssue = "Couldn’t save this scorecard on this device."
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, connection == connectionGeneration else { return }
            if case GroupRosterError.accessLost = error {
                // The shared-group loader fences membership denials independently of journal edits.
                if let current = try? journal(), current.scope != local?.scope { return }
                if let readContext, let local, (try? local.refreshContext()) == readContext, conflictReview == nil {
                    flagLocalChange(in: local, hide: true)
                }
                _ = handleAccess(error)
                return
            }
            guard conflictReview == nil else { return }
            if let readContext, (try? journal().refreshContext()) != readContext {
                restoreJournal()
                return
            }
            GroupAccountLaunchDiagnostic.activeTrace?.record("Group game read failed · \(GroupAccountLaunchDiagnostic.errorCode(error))")
            if (error as? GroupGameError) == .gameDeleted || (error as? GroupGameError) == .gameNotFound {
                noteGameUnavailable()
            }
            if Self.hidesLocalGame(error) { flagLocalChange(in: local, hide: true) }
            guard handleAccess(error), !Task.isCancelled else { return }
            switch error {
            case GroupGameError.gameDeleted:
                markDeleted()
            case GroupGameError.gameNotFound:
                detail = nil
                showsLocalScorecard = false
                showsPreviouslyConfirmedScores = false
                loadIssue = GroupsModel.message(for: error)
            default:
                loadIssue = GroupsModel.message(for: error)
            }
        }
    }

    private func flagLocalChange(in local: GroupGameJournal.Game?, operationID: UUID? = nil, hide: Bool = false) {
        guard let local else { return }
        do {
            // Replay owns classification for pending work while its CloudKit request is in flight.
            guard !coordinator.isRunning(local.scope) else { return }
            saved = try local.flagForReview(operationID: operationID, hide: hide)
            coordinator.journalChanged()
            if let saved { GroupAccountLaunchDiagnostic.activeTrace?.recordJournal(saved, outcome: "after access or game-state error") }
        } catch {
            GroupAccountLaunchDiagnostic.activeTrace?.record("Couldn’t record journal review or eligibility after a game error")
            loadIssue = "Couldn’t update the local scoring journal."
        }
        showsLocalScorecard = false
        showsPreviouslyConfirmedScores = false
    }

    private static func hidesLocalGame(_ error: Error) -> Bool {
        switch error {
        case GroupGameError.gameDeleted, GroupGameError.gameNotFound, GroupRosterError.accessLost: true
        default: false
        }
    }

    private func markDeleted() {
        detail = nil
        draft = nil
        suspendedEntry = nil
        showsLocalScorecard = false
        showsPreviouslyConfirmedScores = false
        awaitingOnlineReadback = false
        isFresh = false
        isDeleted = true
    }

    private func handleAccess(_ error: Error) -> Bool {
        if (error as? GroupRosterError) == .accessLost { accessLost = true }
        guard canView else {
            discardInaccessibleGame()
            return false
        }
        return true
    }
}
