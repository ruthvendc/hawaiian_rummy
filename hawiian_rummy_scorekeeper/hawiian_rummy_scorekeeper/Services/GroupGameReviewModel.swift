#if DEBUG
import Foundation
import Observation

struct GroupGameReviewInspection {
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
    }

    private static func status(
        for operation: GroupGameJournal.Operation, isHead: Bool, base: GroupGameVersion
    ) -> Operation.Status {
        let prepared = isHead && operation.request.expectedVersion == base
        let unsent = operation.request.expectedVersion == nil && operation.committedVersion == nil
        switch operation.state {
        case .pendingSync:
            return unsent ? .localOnly : .unknown
        case .needsReview where unsent:
            return .localOnly
        case .pendingConfirmation, .needsReview:
            return prepared && operation.committedVersion == nil ? .awaitingConfirmation : .unknown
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
    }

    private enum Source {
        case current(GroupGameSnapshot, GroupRosterAccess, Date)
        case cached
        case unavailable
    }

    let scope: GroupGameJournal.Scope
    private let groups: GroupsModel
    private let readShared: SharedRead
    private var request = UUID()
    private var loadedContext: GroupsModel.GameReviewContext?
    private var source: Source?
    private var loadedState: State = .checking

    init(scope: GroupGameJournal.Scope, groups: GroupsModel, readShared: SharedRead? = nil) {
        self.scope = scope
        self.groups = groups
        self.readShared = readShared ?? { try await groups.readSharedGameForReview(scope) }
    }

    var context: GroupsModel.GameReviewContext? { groups.gameReviewContext(for: scope) }
    var journalChangeID: UUID { groups.gameSync.changeID }

    var state: State {
        guard let context else { return .identityUnavailable }
        if context.membershipDenied { return .accessLost }
        if context.gameUnavailable { return .gameUnavailable }
        guard context.isForeground, context == loadedContext else { return .checking }
        if case .ready = loadedState, !groups.isGameReviewVerified(scope) { return .connectionRequired }
        return loadedState
    }

    func refreshIfNeeded() async {
        if context != loadedContext { await refresh() }
    }

    func refresh() async {
        let id = UUID()
        request = id
        loadedContext = nil
        source = nil
        loadedState = .checking
        guard let context, context.isForeground, !context.membershipDenied, !context.gameUnavailable else { return }
        loadedContext = context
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
        guard let source else { return }
        guard groups.isGameReviewVerified(scope) else {
            if case .unavailable = source { loadedState = .accessUnverified }
            else { loadedState = .connectionRequired }
            return
        }
        switch source {
        case .current(let game, let access, let date):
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
        request = UUID()
        loadedContext = nil
        source = nil
        loadedState = .checking
    }

    private func readLocal() -> (GroupGameJournal.Entry, GroupGameReviewInspection)? {
        do {
            if let entry = try groups.loadGameReviewEntry(scope), entry.hasWorkToReview {
                return (entry, try GroupGameReviewInspection(entry: entry))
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
        if game.header.version != inspection.confirmed.header.version { return "The shared game has changed." }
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
