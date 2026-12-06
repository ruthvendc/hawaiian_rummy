#if DEBUG
import Foundation
import Observation

enum GroupGameResolutionError: Error, Equatable {
    case busy, stale, ineligible, receiptMissing, receiptUnverified, refreshPending, newerSharedScores, persistence
    case recoveryRequiresScorekeeper, recoveryIncludesCompletion, incompatibleScorecard
}

struct GroupGameReviewInspection {
    enum Resolution {
        case discard, recover, checkReceipt, refreshSaved, unavailable
    }

    struct Operation: Identifiable {
        enum Status: String {
            case localOnly = "Local only"
            case awaitingConfirmation = "Awaiting confirmation"
            case refreshPending = "Saved to iCloud · Refresh pending"
            case unknown = "Sync status unavailable"
        }

        struct Score: Identifiable {
            let id: UUID
            let player: String
            let points: Int
            let previous: Int?
        }

        let id: UUID
        let title: String
        let status: Status
        let scores: [Score]
        let explanation: String?
    }

    let confirmed: GroupGameSnapshot
    let operations: [Operation]
    let wasScorekeeper: Bool
    let hadWriteAccess: Bool
    let resolution: Resolution
    private let includesCompletion: Bool

    init(entry: GroupGameJournal.Entry) throws {
        let base = entry.confirmed
        let participants = base.header.participants
        guard entry.hasWorkToReview, base.header.id == entry.scope.gameID,
              base.header.groupID == entry.scope.groupID,
              base.header.version.revision > 0, !base.header.version.changeTag.isEmpty,
              base.header.cancelledAt == nil || base.header.completedAt == nil,
              participants.count >= GroupGameSelection.minimumPlayers,
              Set(participants.map(\.playerID)).count == participants.count,
              participants.allSatisfy({ !PlayerName.trimmed($0.displayName).isEmpty }),
              base.header.roundCount == base.rounds.count, !base.rounds.isEmpty else {
            throw GroupGameJournalError.invalidEntry
        }
        for (index, round) in base.rounds.enumerated() {
            guard round.id.gameID == entry.scope.gameID, round.id.number == index + 1,
                  index == base.rounds.count - 1 || round.hands.count == LevelDefinition.all.count else {
                throw GroupGameJournalError.invalidEntry
            }
            for (index, hand) in round.hands.enumerated() {
                guard hand.number == index + 1 else { throw GroupGameJournalError.invalidEntry }
                try GroupGameScoringTransition.validate(hand, participants: participants)
            }
        }
        confirmed = base
        wasScorekeeper = entry.access.isScorekeeper(base.header.scorekeeperKey)
        hadWriteAccess = entry.access.canAdd
        includesCompletion = entry.operations.contains { $0.request.action == .complete }

        var preceding: GroupGameSnapshot? = base
        var lastSequence = 0
        var ids: Set<UUID> = []
        operations = try entry.operations.enumerated().map { index, stored in
            let command = stored.request
            guard command.groupID == entry.scope.groupID, command.gameID == entry.scope.gameID,
                  command.id != command.gameID, ids.insert(command.id).inserted,
                  stored.sequence > lastSequence, stored.sequence <= entry.lastSequence,
                  stored.roundNumber > 0 else { throw GroupGameJournalError.invalidEntry }
            lastSequence = stored.sequence
            var next = preceding
            if var snapshot = preceding {
                do {
                    try GroupGameScoringTransition.apply(command.action, to: &snapshot, at: stored.createdAt)
                    next = snapshot
                } catch {
                    next = nil
                }
            }
            defer { preceding = next }

            let title: String
            let scores: [Operation.Score]
            let explanation: String?
            switch command.action {
            case .saveHand(let round, let hand):
                guard round == stored.roundNumber else { throw GroupGameJournalError.invalidEntry }
                try GroupGameScoringTransition.validate(hand, participants: participants)
                let previous = next == nil ? nil : preceding?.rounds.first { $0.id.number == round }?
                    .hands.first { $0.number == hand.number }
                let action = if next == nil { "Saved hand" } else { previous == nil ? "New hand" : "Corrected hand" }
                title = "Round \(round) · Hand \(hand.number) — \(action)"
                explanation = nil
                let points = Dictionary(uniqueKeysWithValues: hand.scores.map { ($0.playerID, $0.points) })
                let oldPoints = Dictionary(uniqueKeysWithValues: (previous?.scores ?? []).map { ($0.playerID, $0.points) })
                scores = participants.compactMap { player in
                    points[player.playerID].map {
                        Operation.Score(id: player.playerID, player: player.displayName, points: $0,
                                        previous: oldPoints[player.playerID])
                    }
                }
            case .startNextRound:
                if let next, next.header.roundCount != stored.roundNumber { throw GroupGameJournalError.invalidEntry }
                title = "Start Round \(stored.roundNumber)"
                scores = []
                explanation = "The next round starts with no scores."
            case .complete:
                if let next, next.header.roundCount != stored.roundNumber { throw GroupGameJournalError.invalidEntry }
                title = "Complete game in Round \(stored.roundNumber)"
                scores = []
                explanation = "This change ends the game with the scores recorded so far."
            default:
                throw GroupGameJournalError.invalidEntry
            }
            let status = Self.status(for: stored, isHead: index == 0, base: base.header.version)
            return Operation(id: command.id, title: title, status: status, scores: scores, explanation: explanation)
        }
        let hasValidBoundary = entry.operations.last?.sequence == entry.lastSequence &&
            zip(entry.operations, entry.operations.dropFirst()).allSatisfy { $0.sequence == $1.sequence - 1 }
        // Every retained action must still have its original dependencies on the confirmed scorecard.
        if preceding == nil || !hasValidBoundary || base.header.roundCount > base.header.version.revision ||
            !GroupGameStore.isDigest(base.header.creatorKey) || !GroupGameStore.isDigest(base.header.scorekeeperKey) ||
            operations.dropFirst().contains(where: { $0.status != .localOnly }) {
            resolution = .unavailable
        } else {
            resolution = switch operations.first?.status {
            case .localOnly: .discard
            case .awaitingConfirmation: .checkReceipt
            case .refreshPending: .refreshSaved
            case .unknown, nil: .unavailable
            }
        }
    }

    func recoveryIssue(
        with game: GroupGameSnapshot, access: GroupRosterAccess, scope: GroupGameJournal.Scope
    ) -> GroupGameResolutionError? {
        guard resolution == .discard else { return .ineligible }
        let header = game.header
        guard header.id == scope.gameID, header.groupID == scope.groupID,
              access.creatorKey == GroupRosterAccess(role: access.role, groupID: scope.groupID,
                                                    account: scope.namespace.account).creatorKey else { return .ineligible }
        guard !includesCompletion else { return .recoveryIncludesCompletion }
        guard access.canAdd, access.isScorekeeper(header.scorekeeperKey) else { return .recoveryRequiresScorekeeper }
        guard matchesScoringState(of: game), header.version.revision >= confirmed.header.version.revision,
              !header.version.changeTag.isEmpty, operations.count <= Int.max - header.version.revision else {
            return .incompatibleScorecard
        }
        return nil
    }

    func matchesScoringState(of game: GroupGameSnapshot) -> Bool {
        let base = confirmed.header
        let live = game.header
        // Reassignment can change the scorekeeper, version, and modification date without changing scores.
        return live.id == base.id && live.groupID == base.groupID && live.creatorKey == base.creatorKey &&
            live.createdAt == base.createdAt && live.participants == base.participants &&
            live.status == .inProgress && base.status == .inProgress &&
            live.roundCount == base.roundCount && game.rounds == confirmed.rounds
    }

    private static func status(
        for operation: GroupGameJournal.Operation, isHead: Bool, base: GroupGameVersion
    ) -> Operation.Status {
        let prepared = isHead && operation.request.expectedVersion == base
        if operation.isLocalOnly { return .localOnly }
        switch operation.state {
        case .pendingSync:
            return .unknown
        case .pendingConfirmation, .needsReview:
            return prepared && base.revision < Int.max && operation.committedVersion == nil ? .awaitingConfirmation : .unknown
        case .synced(let revision):
            guard prepared, base.revision < Int.max, revision == base.revision + 1,
                  operation.committedVersion.map({ $0.revision == revision && !$0.changeTag.isEmpty }) != false else {
                return .unknown
            }
            return .refreshPending
        }
    }
}

@Observable
@MainActor
final class GroupGameReviewModel {
    typealias SharedRead = () async throws -> (game: GroupGameSnapshot, access: GroupRosterAccess)

    enum Shared {
        case current(GroupGameSnapshot, readAt: Date)
        case previouslyConfirmed(GroupGameSnapshot)
    }

    enum State {
        case checking, identityUnavailable, connectionRequired, accessUnverified, accessLost, gameUnavailable, journalUnavailable
        case ready(inspection: GroupGameReviewInspection, shared: Shared, currentCondition: String?)
        case resolved(String)
    }

    struct Confirmation {
        fileprivate let entry: GroupGameJournal.Entry
        fileprivate let context: GroupsModel.GameResolutionContext
        fileprivate let reviewRequest: UUID
        fileprivate let action: GroupGameReviewInspection.Resolution
        let changeCount: Int?
    }

    enum ResolutionOffer {
        case hidden, busy, unavailable(String)
        case discard(Confirmation), checkReceipt, refreshSaved
    }

    enum RecoveryOffer {
        case available(Confirmation)
        case unavailable(String)
    }

    private enum Source {
        case current(GroupGameSnapshot, GroupRosterAccess, Date)
        case cached
        case unavailable
    }

    let scope: GroupGameJournal.Scope
    private let groups: GroupsModel
    private let readShared: SharedRead
    private let resolutionReads: GroupsModel.GameResolutionReads?
    private var request = UUID()
    private var loadedContext: GroupsModel.GameReviewContext?
    private var source: Source?
    private var loadedState: State = .checking
    private var reviewedEntry: GroupGameJournal.Entry?
    private var checkedUnavailableScope = false
    private var resolutionRequest: UUID?
    private var resolved: (session: UUID, message: String)?
    private(set) var resolutionMessage: String?

    init(scope: GroupGameJournal.Scope, groups: GroupsModel, readShared: SharedRead? = nil,
         resolutionReads: GroupsModel.GameResolutionReads? = nil) {
        self.scope = scope
        self.groups = groups
        self.readShared = readShared ?? { try await groups.readSharedGameForReview(scope) }
        self.resolutionReads = resolutionReads
    }

    var context: GroupsModel.GameReviewContext? { groups.gameReviewContext(for: scope) }
    var journalChangeID: UUID { groups.gameSync.changeID }
    var isScopeRunning: Bool { groups.gameSync.isRunning(scope) }
    var hasResolved: Bool { resolved != nil }

    var state: State {
        guard let context else { return .identityUnavailable }
        if context.membershipDenied { return .accessLost }
        if context.isForeground, let resolved, resolved.session == context.session { return .resolved(resolved.message) }
        if context.gameUnavailable { return .gameUnavailable }
        guard context.isForeground, context == loadedContext else { return .checking }
        if case .ready = loadedState, !groups.isGameReviewVerified(scope) { return .connectionRequired }
        return loadedState
    }

    var resolutionOffer: ResolutionOffer {
        guard let context, context.isForeground, !context.membershipDenied else { return .hidden }
        switch state {
        case .ready, .gameUnavailable: break
        default: return .hidden
        }
        guard context.hasNetwork else { return .unavailable("Connect to the internet to resolve local changes.") }
        if resolutionRequest != nil || isScopeRunning { return .busy }
        guard context == loadedContext, let entry = reviewedEntry,
              let operationContext = groups.gameResolutionContext(for: scope) else {
            if context.gameUnavailable, checkedUnavailableScope {
                return .unavailable("There are no eligible local changes to discard.")
            }
            return .unavailable("Verify group access to resolve local changes.")
        }
        if context.gameUnavailable {
            return .discard(.init(entry: entry, context: operationContext, reviewRequest: request,
                                  action: .discard, changeCount: nil))
        }
        guard case .current(_, let access, _) = source,
              case .ready(let inspection, _, _) = state else {
            return .unavailable("Refresh to verify group access before resolving local changes.")
        }
        return switch inspection.resolution {
        case .discard:
            .discard(.init(entry: entry, context: operationContext, reviewRequest: request,
                           action: .discard, changeCount: inspection.operations.count))
        case .checkReceipt where access.canAdd: .checkReceipt
        case .checkReceipt: .unavailable("Your current group access doesn’t allow checking this save.")
        case .refreshSaved: .refreshSaved
        case .unavailable, .recover: .unavailable("The retained changes couldn’t be verified for resolution.")
        }
    }

    var recoveryOffer: RecoveryOffer? {
        guard case .discard(let discard) = resolutionOffer,
              case .ready(let inspection, _, _) = state, case .current(let game, let access, _) = source else { return nil }
        if let issue = inspection.recoveryIssue(with: game, access: access, scope: scope) {
            return .unavailable(Self.message(for: issue, action: .recover))
        }
        return .available(.init(entry: discard.entry, context: discard.context, reviewRequest: discard.reviewRequest,
                                action: .recover, changeCount: discard.changeCount))
    }

    func discard(_ confirmation: Confirmation) async { await confirm(.discard, with: confirmation) }

    func recover(_ confirmation: Confirmation) async { await confirm(.recover, with: confirmation) }

    private func confirm(_ action: GroupGameReviewInspection.Resolution, with confirmation: Confirmation) async {
        guard confirmation.action == action, confirmation.reviewRequest == request,
              reviewedEntry == confirmation.entry else {
            resolutionMessage = Self.message(for: GroupGameResolutionError.stale, action: action)
            return
        }
        await resolve(action, entry: confirmation.entry, operationContext: confirmation.context)
    }

    func reconcile() async {
        guard let entry = reviewedEntry, let operationContext = groups.gameResolutionContext(for: scope) else { return }
        switch resolutionOffer {
        case .checkReceipt: await resolve(.checkReceipt, entry: entry, operationContext: operationContext)
        case .refreshSaved: await resolve(.refreshSaved, entry: entry, operationContext: operationContext)
        default: break
        }
    }

    private func resolve(
        _ action: GroupGameReviewInspection.Resolution, entry: GroupGameJournal.Entry,
        operationContext: GroupsModel.GameResolutionContext
    ) async {
        guard resolutionRequest == nil else { return }
        let id = UUID()
        let session = context?.session
        resolutionRequest = id
        resolutionMessage = nil
        do {
            let remaining = try await groups.resolveGameReview(
                entry, context: operationContext, action: action, reads: resolutionReads, isRequested: { self.resolutionRequest == id }
            )
            guard resolutionRequest == id else { return }
            resolutionRequest = nil
            if let session, remaining?.hasWorkToReview != true {
                reviewedEntry = nil
                let message = switch action {
                case .discard: "Local changes discarded."
                case .recover: "Local changes queued to sync."
                default: "Shared scores confirmed."
                }
                resolved = (session, message)
            } else {
                await refresh()
                if self.context?.session == session {
                    resolutionMessage = "Shared scores confirmed. Review the remaining local changes."
                }
            }
        } catch {
            guard resolutionRequest == id else { return }
            resolutionRequest = nil
            let resolutionError = error as? GroupGameResolutionError
            if context != loadedContext || context?.gameUnavailable == true ||
                resolutionError == .recoveryRequiresScorekeeper || resolutionError == .incompatibleScorecard {
                await refresh()
            } else {
                journalDidChange()
            }
            guard context?.session == session, !(error is CancellationError) else { return }
            resolutionMessage = Self.message(for: error, action: action)
        }
    }

    private static func message(for error: Error, action: GroupGameReviewInspection.Resolution) -> String {
        switch error {
        case GroupGameResolutionError.busy: "Synchronization is currently in progress."
        case GroupGameResolutionError.stale: "The local changes or your session changed. Review them again before continuing."
        case GroupGameResolutionError.receiptMissing: "The save is still awaiting confirmation. The local changes are still on this device."
        case GroupGameResolutionError.receiptUnverified: "The save couldn’t be verified. The local changes are still on this device."
        case GroupGameResolutionError.refreshPending: "iCloud confirmed the save. The shared scores couldn’t be refreshed yet."
        case GroupGameResolutionError.newerSharedScores:
            "The shared scores changed after this save. The remaining local changes still need review."
        case GroupGameResolutionError.persistence: "Couldn’t save the update on this device. Your remaining changes are still here."
        case GroupGameResolutionError.ineligible: "The retained changes couldn’t be verified for resolution."
        case GroupGameResolutionError.recoveryRequiresScorekeeper: "Recovery requires write access as the current scorekeeper."
        case GroupGameResolutionError.recoveryIncludesCompletion: "Recovery is unavailable because these changes would complete the game."
        case GroupGameResolutionError.incompatibleScorecard: "The current shared scorecard is incompatible with these local changes."
        default:
            switch action {
            case .discard: "Couldn’t verify access to discard these changes. Try again."
            case .recover: "Couldn’t verify the shared game for recovery. Your local changes are still on this device."
            default: "Couldn’t check the save. Your remaining changes are still on this device."
            }
        }
    }

    func refreshIfNeeded() async {
        if context != loadedContext { await refresh() }
    }

    func refresh() async {
        guard resolutionRequest == nil else { return }
        if let resolved, resolved.session == context?.session { return }
        let id = UUID()
        request = id
        loadedContext = nil
        source = nil
        reviewedEntry = nil
        checkedUnavailableScope = false
        resolutionMessage = nil
        loadedState = .checking
        guard let context, context.isForeground, !context.membershipDenied else { return }
        loadedContext = context
        if context.gameUnavailable {
            guard context.hasNetwork, !isScopeRunning else { return }
            do {
                let entry = try await groups.unavailableGameDiscardEntry(
                    scope, reads: resolutionReads, isRequested: { self.request == id }
                )
                if request == id, self.context == context {
                    reviewedEntry = entry
                    checkedUnavailableScope = true
                }
            } catch {
                if request == id, self.context == context {
                    resolutionMessage = "Couldn’t verify access to discard these changes."
                }
            }
            return
        }
        guard readLocal() != nil else { return }
        guard context.hasNetwork else {
            source = .cached
            journalDidChange()
            return
        }

        let onlineRequest = groups.beginGameReviewRequest(scope)
        defer {
            if request == id, case .checking = loadedState { loadedContext = nil }
        }
        func isCurrent() -> Bool {
            request == id && !Task.isCancelled &&
                groups.isCurrentGameReviewRequest(onlineRequest, scope: scope, context: context)
        }

        do {
            let live = try await readShared()
            guard isCurrent() else { return }
            guard live.game.header.id == scope.gameID, live.game.header.groupID == scope.groupID else {
                throw GroupGameError.wrongGroup
            }
            // The journal may have disappeared or become invalid during the shared read.
            guard let (entry, inspection) = readLocal() else { return }
            groups.recordGameReviewVerification(onlineRequest, scope: scope, context: context)
            source = .current(live.game, live.access, .now)
            present(entry: entry, inspection: inspection, context: context)
            return
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent() else { return }
            switch error {
            case GroupRosterError.accessLost:
                groups.invalidateReviewMembership(scope)
                return
            case GroupGameError.gameDeleted, GroupGameError.gameNotFound:
                groups.noteGameUnavailableForReview(scope)
                return
            case GroupRepositoryError.accountChanged, GroupRepositoryError.unavailable:
                groups.invalidateAccount(cause: .reviewAccountInvalidation)
                return
            case GroupRepositoryError.accountTemporarilyUnavailable:
                groups.prepareForAccountRefresh(cause: .reviewAccountUnavailable)
                return
            case GroupRepositoryError.invalidGroup, GroupGameError.wrongGroup:
                groups.clearGameReviewVerification(scope)
                source = .unavailable
            default:
                source = .cached
            }
        }
        journalDidChange()
    }

    func journalDidChange() {
        guard let context, context == loadedContext, source != nil, let (entry, inspection) = readLocal() else { return }
        present(entry: entry, inspection: inspection, context: context)
    }

    private func present(entry: GroupGameJournal.Entry, inspection: GroupGameReviewInspection, context: GroupsModel.GameReviewContext) {
        reviewedEntry = nil
        guard let source else { return }
        guard groups.isGameReviewVerified(scope) else {
            if case .unavailable = source { loadedState = .accessUnverified }
            else { loadedState = .connectionRequired }
            return
        }
        switch source {
        case .current(let game, let access, let date):
            reviewedEntry = entry
            loadedState = .ready(inspection: inspection, shared: .current(game, readAt: date),
                                 currentCondition: Self.currentCondition(game, access: access, inspection: inspection))
        case .cached where context.hasCachedGroup && entry.isEligible:
            loadedState = .ready(inspection: inspection, shared: .previouslyConfirmed(inspection.confirmed),
                                 currentCondition: "Current shared information couldn’t be verified.")
        case .cached, .unavailable:
            loadedState = .accessUnverified
        }
    }

    func close() {
        cancelResolution()
        request = UUID()
        loadedContext = nil
        source = nil
        reviewedEntry = nil
        checkedUnavailableScope = false
        resolutionMessage = nil
        resolved = nil
        loadedState = .checking
    }

    func cancelResolution() { resolutionRequest = nil }

    private func readLocal() -> (GroupGameJournal.Entry, GroupGameReviewInspection)? {
        reviewedEntry = nil
        do {
            if let entry = try groups.loadGameReviewEntry(scope) {
                if entry.hasWorkToReview { return (entry, try GroupGameReviewInspection(entry: entry)) }
                if entry.operations.isEmpty {
                    loadedState = .resolved("There are no local changes to review.")
                    return nil
                }
                if source != nil, groups.isGameReviewVerified(scope) {
                    loadedState = .resolved("Local changes no longer need review.")
                    return nil
                }
            }
        } catch {
            // The journal bytes are kept for any future recovery.
        }
        groups.clearGameReviewVerification(scope)
        loadedState = .journalUnavailable
        return nil
    }

    private static func currentCondition(
        _ game: GroupGameSnapshot, access: GroupRosterAccess, inspection: GroupGameReviewInspection
    ) -> String? {
        if game.header.status == .completed { return "The shared game is complete." }
        if game.header.status == .cancelled { return "The shared game was cancelled." }
        if inspection.wasScorekeeper && !access.isScorekeeper(game.header.scorekeeperKey) {
            return "You’re no longer the scorekeeper for this game."
        }
        if inspection.hadWriteAccess && !access.canAdd { return "Your current access to this group is read-only." }
        if game.header.version != inspection.confirmed.header.version,
           inspection.resolution != .discard || !inspection.matchesScoringState(of: game) {
            return "The shared game has changed."
        }
        return nil
    }

    static func readAuthorized(
        load: () async throws -> GroupGameSnapshot, authorize: () async throws -> GroupRosterAccess
    ) async throws -> (game: GroupGameSnapshot, access: GroupRosterAccess) {
        let game: GroupGameSnapshot
        do {
            game = try await load()
        } catch is CancellationError {
            throw CancellationError()
        } catch GroupRosterError.accessLost {
            throw GroupRosterError.accessLost
        } catch {
            try Task.checkCancellation()
            _ = try await authorize()
            throw error
        }
        try Task.checkCancellation()
        return (game, try await authorize())
    }
}
#endif
