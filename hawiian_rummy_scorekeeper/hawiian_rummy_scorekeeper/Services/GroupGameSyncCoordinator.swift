import CloudKit
import Foundation
import Observation

/// Owns all scoring submissions in this process. CloudKit receipts also protect retries across processes.
@MainActor
@Observable
final class GroupGameSyncCoordinator {
    struct Job {
        let journal: GroupGameJournal.Game
        let isCurrent: () -> Bool
        let load: () async throws -> (game: GroupGameSnapshot, access: GroupRosterAccess)
        let receipt: (GroupGameOperation) async throws -> GroupGameReceipt?
        let submit: (GroupGameOperation) async throws -> GroupGameReceipt
        var noteAccessFailure: (Error) -> Bool = { _ in true }
        var scopeAllowed: () -> Bool = { true }
        var didCheckpoint: (GroupGameSnapshot) -> Void = { _ in }
    }

    private struct Backoff {
        let attempts: Int
        let automaticUntil: Date
        let serverUntil: Date
    }

    #if DEBUG
    static let pauseKey = "debug.groupGameSync.pauseAutomaticReplay"
    private(set) var automaticReplayPaused: Bool
    #else
    let automaticReplayPaused = false
    #endif
    private(set) var changeID = UUID()
    private var active: [GroupGameJournal.Scope: String] = [:]
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var wake: Task<Void, Never>?
    @ObservationIgnored private var rescan = false
    @ObservationIgnored private var backoff: [GroupGameJournal.Scope: Backoff] = [:]
    private let now: () -> Date

    init(now: @escaping () -> Date = { .now }) {
        self.now = now
        #if DEBUG
        automaticReplayPaused = ProcessInfo.processInfo.environment["RUMMY_PAUSE_GROUP_SCORE_REPLAY"] == "1" ||
            UserDefaults.standard.bool(forKey: Self.pauseKey)
        if automaticReplayPaused { UserDefaults.standard.set(true, forKey: Self.pauseKey) }
        #endif
    }

    #if DEBUG
    func setAutomaticReplayPaused(_ paused: Bool) {
        automaticReplayPaused = paused
        UserDefaults.standard.set(paused, forKey: Self.pauseKey)
        changeID = UUID()
    }
    #endif

    func isRunning(_ scope: GroupGameJournal.Scope) -> Bool { active[scope] != nil }

    func withResolution<Result>(
        _ scope: GroupGameJournal.Scope, action: () async throws -> Result
    ) async throws -> Result {
        guard !isRunning(scope) else { throw GroupGameResolutionError.busy }
        active[scope] = "Checking local changes"
        defer { active[scope] = nil }
        return try await action()
    }

    func didResolveLocalChanges(_ scope: GroupGameJournal.Scope) {
        backoff[scope] = nil
        journalChanged()
    }

    func status(for entry: GroupGameJournal.Entry) -> String {
        if entry.needsReview { return entry.syncStatus }
        if let progress = active[entry.scope], !entry.operations.isEmpty { return progress }
        #if DEBUG
        if automaticReplayPaused, entry.operations.first?.state == .pendingSync {
            return "Waiting to sync · Automatic replay paused"
        }
        #endif
        return entry.syncStatus
    }

    func journalChanged() { changeID = UUID() }

    func schedule(_ makeJobs: @escaping () throws -> [Job]) {
        wake?.cancel()
        wake = nil
        rescan = true
        guard worker == nil else { return }
        worker = Task { [weak self] in await self?.drain(makeJobs) }
    }

    private func drain(_ makeJobs: @escaping () throws -> [Job]) async {
        var nextRetry: Date?
        repeat {
            rescan = false
            nextRetry = nil
            do {
                for job in try makeJobs() {
                    guard !Task.isCancelled, !automaticReplayPaused, job.isCurrent() else { break }
                    guard job.scopeAllowed() else { continue }
                    if let next = await run(job, automatic: true), canContinue(job, automatic: true) {
                        // Keep a deadline observed by the worker even if it has already passed.
                        nextRetry = min(nextRetry ?? next, next)
                    }
                }
            } catch {
                GroupAccountLaunchDiagnostic.activeTrace?.record("Group sync couldn’t open or fetch the local journal store")
            }
        } while rescan && !Task.isCancelled
        worker = nil
        if let nextRetry {
            let delay = max(0, nextRetry.timeIntervalSince(now()))
            wake = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                self?.schedule(makeJobs)
            }
        }
    }

    @discardableResult
    func run(
        _ job: Job, automatic: Bool = false, oneOperation: Bool = false,
        onExactCheckpoint: (UUID, GroupGameJournal.Entry) -> Void = { _, _ in }
    ) async -> Date? {
        let scope = job.journal.scope
        guard !isRunning(scope), canContinue(job, automatic: automatic) else { return nil }
        active[scope] = "Checking shared scores"
        defer {
            active[scope] = nil
            journalChanged()
        }
        var operationID: UUID?
        do {
            while canContinue(job, automatic: automatic),
                  let entry = try job.journal.load(), !entry.needsReview, let head = entry.operations.first {
                let retry = retryDate(for: entry, automatic: automatic)
                if retry > now() { return retry }
                operationID = head.request.id
                try validate(entry, head: head)
                let committed: GroupGameJournal.Operation
                if case .synced = head.state {
                    committed = head
                } else {
                    guard let submitted = try await submitHead(head, entry: entry, job: job, automatic: automatic) else {
                        return nil
                    }
                    committed = submitted
                }

                try requireCurrent(job, automatic: automatic)
                show("Refreshing shared scores", scope: scope)
                let live = try await job.load()
                try requireCurrent(job, automatic: automatic)
                let saved = try job.journal.checkpoint(live.game, access: live.access, operationID: committed.request.id)
                if let saved, case .synced(let revision) = committed.state, live.game.header.version.revision == revision {
                    onExactCheckpoint(committed.request.id, saved)
                }
                backoff[scope] = nil
                journalChanged()
                job.didCheckpoint(live.game)
                trace(saved ?? entry, "Checkpoint at revision \(live.game.header.version.revision) · \(saved?.operations.count ?? 0) remaining")
                if oneOperation { return nil }
            }
        } catch is CancellationError {
            return nil
        } catch {
            guard !Task.isCancelled, job.isCurrent(), job.scopeAllowed() else { return nil }
            if Self.requiresReview(error) {
                if case GroupRosterError.accessLost = error {
                    // A reply for an operation that has already moved on cannot change authorization.
                    guard let operationID, let entry = try? job.journal.load(),
                          !entry.needsReview, entry.operations.first?.request.id == operationID else { return nil }
                }
                guard job.noteAccessFailure(error) else { return nil }
                do {
                    if let saved = try job.journal.flagForReview(operationID: operationID, hide: Self.hidesGame(error)) {
                        trace(saved, "Stopped for review · \(GroupAccountLaunchDiagnostic.errorCode(error))")
                    }
                    return nil
                } catch {
                    // Keep the existing head if recording the failure itself fails.
                }
            }
            return scheduleRetry(error, job: job)
        }
        return nil
    }

    private func submitHead(
        _ head: GroupGameJournal.Operation, entry: GroupGameJournal.Entry, job: Job, automatic: Bool
    ) async throws -> GroupGameJournal.Operation? {
        let scope = job.journal.scope
        var request = head.request
        if head.state == .pendingConfirmation {
            show("Pending confirmation · \(entry.operations.count) remaining", scope: scope)
            if let recovered = try await job.receipt(request) {
                try requireCurrent(job, automatic: automatic)
                trace(entry, "Recovered receipt for operation \(head.sequence) at revision \(recovered.revision)")
                return try acknowledge(recovered, in: job)
            }
        }

        try requireCurrent(job, automatic: automatic)
        let live = try await job.load()
        try requireCurrent(job, automatic: automatic)
        guard live.access.canAdd && live.access.isScorekeeper(live.game.header.scorekeeperKey) else {
            throw GroupGameError.notScorekeeper
        }
        guard live.game.header.status == .inProgress else { throw GroupGameError.invalidTransition }
        let version = request.expectedVersion ?? entry.confirmed.header.version
        guard version == entry.confirmed.header.version, live.game.header.version == version else {
            throw GroupGameError.staleGame
        }
        if head.state == .pendingSync {
            request = try job.journal.prepare(request.id, against: version)
        }
        show("Syncing · \(entry.operations.count) remaining", scope: scope)
        trace(entry, "Submitting operation \(head.sequence) from revision \(version.revision) with its saved change tag")
        let receipt: GroupGameReceipt
        do {
            receipt = try await job.submit(request)
        } catch GroupGameError.staleGame where head.state == .pendingSync {
            // This invocation prepared the first attempt. The store reports staleGame for a rejected
            // submission only after checking receipts. A stale retry can't settle an earlier attempt.
            try requireCurrent(job, automatic: automatic)
            if let saved = try job.journal.reviewRejectedSubmission(request) {
                trace(saved, "First submission rejected · Scores kept for review")
            }
            return nil
        }
        try requireCurrent(job, automatic: automatic)
        return try acknowledge(receipt, in: job)
    }

    private func acknowledge(_ receipt: GroupGameReceipt, in job: Job) throws -> GroupGameJournal.Operation {
        guard let entry = try job.journal.acknowledge(receipt), let head = entry.operations.first else {
            throw GroupGameJournalError.invalidEntry
        }
        journalChanged()
        trace(entry, "Acknowledged operation \(head.sequence) at revision \(receipt.revision)")
        return head
    }

    private func validate(_ entry: GroupGameJournal.Entry, head: GroupGameJournal.Operation) throws {
        guard head.request.gameID == entry.scope.gameID, head.request.groupID == entry.scope.groupID,
              head.request.id != entry.scope.gameID, head.sequence > 0, head.sequence <= entry.lastSequence else {
            throw GroupGameJournalError.invalidEntry
        }
        if entry.operations.count > 1, head.sequence >= entry.operations[1].sequence { throw GroupGameJournalError.invalidEntry }
        switch head.request.action {
        case .saveHand, .startNextRound, .complete: break
        default: throw GroupGameJournalError.invalidEntry
        }
        switch head.state {
        case .pendingSync where head.request.expectedVersion == nil: break
        case .pendingConfirmation, .synced:
            guard head.request.expectedVersion == entry.confirmed.header.version else {
                throw GroupGameJournalError.invalidEntry
            }
        default: throw GroupGameJournalError.invalidEntry
        }
    }

    private func canContinue(_ job: Job, automatic: Bool) -> Bool {
        !Task.isCancelled && job.isCurrent() && job.scopeAllowed() && (!automatic || !automaticReplayPaused)
    }

    private func requireCurrent(_ job: Job, automatic: Bool) throws {
        guard canContinue(job, automatic: automatic) else { throw CancellationError() }
    }

    private func retryDate(for entry: GroupGameJournal.Entry, automatic: Bool) -> Date {
        let retry = backoff[entry.scope]
        return max(entry.retryNotBefore ?? .distantPast, retry?.serverUntil ?? .distantPast,
                   automatic ? retry?.automaticUntil ?? .distantPast : .distantPast)
    }

    private func scheduleRetry(_ error: Error, job: Job) -> Date {
        let scope = job.journal.scope
        let previous = backoff[scope]
        let attempts = min((previous?.attempts ?? 0) + 1, 7)
        let delay = min(60, pow(2, Double(attempts))) * Double.random(in: 0.85...1.0)
        let start = now()
        let hint = Self.retryHint(error)
        let serverUntil = max(previous?.serverUntil ?? .distantPast, hint.map(start.addingTimeInterval) ?? .distantPast)
        let automaticUntil = start.addingTimeInterval(delay)
        backoff[scope] = Backoff(attempts: attempts, automaticUntil: automaticUntil, serverUntil: serverUntil)
        if hint != nil {
            do {
                try job.journal.deferRetry(until: serverUntil)
            } catch {
                GroupAccountLaunchDiagnostic.activeTrace?.record("Group sync could not save CloudKit’s retry deadline · kept in memory")
            }
        }
        let retry = max(automaticUntil, serverUntil)
        let seconds = retry.timeIntervalSince(start).rounded(.up).formatted()
        GroupAccountLaunchDiagnostic.activeTrace?.record("Group sync retry in \(seconds) seconds · \(GroupAccountLaunchDiagnostic.errorCode(error))")
        return retry
    }

    private static func retryHint(_ error: Error) -> TimeInterval? {
        if case GroupAtomicWriteError.unconfirmed(let cause) = error { return retryHint(cause) }
        guard let cloud = error as? CKError else { return nil }
        let nested = cloud.partialErrorsByItemID?.values.compactMap(retryHint).max()
        let direct = cloud.retryAfterSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        return [nested, direct].compactMap { $0 }.max()
    }

    private func show(_ progress: String, scope: GroupGameJournal.Scope) {
        active[scope] = progress
        journalChanged()
    }

    private func trace(_ entry: GroupGameJournal.Entry, _ event: String) {
        GroupAccountLaunchDiagnostic.activeTrace?.recordJournal(entry, outcome: event)
    }

    private static func requiresReview(_ error: Error) -> Bool {
        switch error {
        case GroupGameError.staleGame, GroupGameError.gameDeleted, GroupGameError.gameNotFound,
             GroupGameError.notScorekeeper, GroupGameError.invalidTransition, GroupGameError.invalidScores,
             GroupGameError.reusedOperation, GroupGameError.invalidRecord, GroupGameJournalError.invalidEntry,
             GroupRosterError.notAuthorized, GroupRosterError.accessLost: true
        default: false
        }
    }

    private static func hidesGame(_ error: Error) -> Bool {
        switch error {
        case GroupGameError.gameDeleted, GroupGameError.gameNotFound, GroupRosterError.accessLost: true
        default: false
        }
    }
}
