import CloudKit
import Foundation
import Observation

/// In-memory read state for the future Records scope selector. Only the active scope
/// can start a request. The production context and visibility checks come from GroupsModel.
@MainActor
@Observable
final class GroupRecordsModel {
    struct Identity: Hashable {
        let namespace: GroupGameJournal.Namespace
        let group: GroupSummary.Scope
        let accountGeneration: UUID
        let membershipGeneration: UUID?
    }

    struct Context: Equatable {
        let identity: Identity
        let pathGeneration: UUID
        let foregroundGeneration: UUID
        let isOnline: Bool
        let isForeground: Bool
    }

    struct Snapshot: Equatable {
        let identity: Identity
        let result: GroupRecordsAdapter.Result
        let contributors: Set<UUID>
        let verifiedAt: Date
    }

    enum Unavailability: Equatable {
        case access, history, refreshFailed
    }

    enum State: Equatable {
        case inactive
        case loading(previous: Snapshot?)
        case available(Snapshot)
        case empty(Snapshot)
        case stale(Snapshot)
        case offline(previous: Snapshot?)
        case unavailable(Unavailability)
    }

    typealias Load = (GroupSummary, Context, @escaping () -> Bool, @escaping (Set<UUID>) -> Void) async throws
        -> AuthoritativeGroupRecordsHistory

    private enum Failure { case transient, unavailable(Unavailability) }
    private struct Request {
        let id: UUID
        let context: Context
        let task: Task<Void, Never>
    }

    @ObservationIgnored private let context: (GroupSummary) -> Context?
    @ObservationIgnored private let load: Load
    @ObservationIgnored private let canShow: (GroupSummary, Set<UUID>) -> Bool
    @ObservationIgnored private let now: () -> Date
    private var active: GroupSummary?
    @ObservationIgnored private var lastContext: Context?
    private var request: Request?
    private var failure: Failure?
    private var cache: [Identity: Snapshot] = [:]

    init(
        context: @escaping (GroupSummary) -> Context?,
        load: @escaping Load,
        canShow: @escaping (GroupSummary, Set<UUID>) -> Bool,
        now: @escaping () -> Date = { .now }
    ) {
        self.context = context
        self.load = load
        self.canShow = canShow
        self.now = now
    }

    var state: State {
        guard let active else { return .inactive }
        guard let context = context(active) else { return .unavailable(.access) }
        if case .unavailable(.access) = failure { return .unavailable(.access) }
        let cached = cache[context.identity]
        let visible = permittedSnapshot(for: active, identity: context.identity)
        if cached != nil, visible == nil { return .unavailable(.history) }
        if !context.isOnline { return .offline(previous: visible) }
        if request?.context == context { return .loading(previous: visible) }
        if let failure {
            switch failure {
            case .transient: return visible.map(State.stale) ?? .unavailable(.refreshFailed)
            case .unavailable(let reason): return .unavailable(reason)
            }
        }
        guard let visible else { return .unavailable(.refreshFailed) }
        return visible.contributors.isEmpty ? .empty(visible) : .available(visible)
    }

    func state(for scope: GroupSummary.Scope) -> State {
        guard active?.scope == scope else { return .inactive }
        return state
    }

    func activate(_ group: GroupSummary?) {
        guard active?.scope != group?.scope else { return }
        cancel()
        active = group
        lastContext = group.flatMap(context)
        failure = nil
        start()
    }

    func refresh(for scope: GroupSummary.Scope? = nil) async {
        if let scope, active?.scope != scope { return }
        await start()?.value
    }

    /// Foreground and network changes should call this after the owning model updates its context.
    /// Discovery can call it when an active group's identity becomes available.
    func contextDidChange(refresh shouldRefresh: Bool) {
        guard let active else { return }
        let current = context(active)
        let becameAvailable = lastContext == nil && current != nil
        lastContext = current
        if request?.context != current { cancel() }
        visibilityDidChange()
        guard current != nil else { return }
        if shouldRefresh || becameAvailable { start() }
    }

    func invalidateAccount() {
        cancel()
        lastContext = nil
        failure = nil
        cache.removeAll()
    }

    func invalidateMembership(namespace: GroupGameJournal.Namespace, group: GroupSummary.Scope) {
        let canonical = GroupMembershipDenialStore.canonicalScope(group, in: namespace)
        cache = cache.filter { $0.key.namespace != namespace || $0.key.group != canonical }
        guard let active,
              GroupMembershipDenialStore.canonicalScope(active.scope, in: namespace) == canonical,
              lastContext?.identity.namespace == namespace else { return }
        cancel()
        lastContext = nil
        failure = .unavailable(.access)
    }

    func gameBecameUnavailable(namespace: GroupGameJournal.Namespace, group: GroupSummary.Scope, gameID: UUID) {
        let canonical = GroupMembershipDenialStore.canonicalScope(group, in: namespace)
        let affected = cache.keys.filter { $0.namespace == namespace && $0.group == canonical }
        for identity in affected { removeContributors([gameID], from: identity) }
        guard let active, let current = context(active), current.identity.namespace == namespace,
              current.identity.group == canonical else { return }
        // A local confirmed deletion also supersedes any still-running scan.
        cancel()
        start()
    }

    func historyDidChange(_ group: GroupSummary.Scope) {
        guard active?.scope == group else { return }
        // A confirmed change may have happened after the current scan's last observed token.
        // Coalesce such hints into one follow-up instead of allowing the old result to publish.
        if let request {
            pendingChange = request.id
        } else {
            start()
        }
    }

    func visibilityDidChange() {
        guard let active, let context = context(active), cache[context.identity] != nil,
              permittedSnapshot(for: active, identity: context.identity) == nil else { return }
        cache.removeValue(forKey: context.identity)
        failure = .unavailable(.history)
    }

    @ObservationIgnored private var pendingChange: UUID?

    @discardableResult
    private func start() -> Task<Void, Never>? {
        guard let active, let context = context(active), context.isOnline, context.isForeground else { return nil }
        if let request, request.context == context { return request.task }
        cancel()
        visibilityDidChange()
        failure = nil
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(group: active, context: context, id: id)
        }
        request = Request(id: id, context: context, task: task)
        return task
    }

    private func run(group: GroupSummary, context captured: Context, id: UUID) async {
        let isCurrent = { [weak self] in
            guard let self, self.request?.id == id, self.active?.scope == group.scope,
                  self.context(group) == captured else { return false }
            return !Task.isCancelled
        }
        defer {
            if request?.id == id {
                request = nil
                if pendingChange == id {
                    pendingChange = nil
                    start()
                }
            }
        }
        do {
            let history = try await load(group, captured, isCurrent) { [weak self] removed in
                guard isCurrent() else { return }
                self?.removeContributors(removed, from: captured.identity)
            }
            guard isCurrent(), pendingChange != id else { return }
            guard history.scope == group.scope else { throw GroupRecordsHistoryIssue.invalidRecord }
            let contributors = Set(history.games.compactMap {
                if case .completed = $0.status { return $0.id }
                return nil
            })
            guard canShow(group, contributors) else { throw GroupRecordsHistoryIssue.restricted }
            let result = try GroupRecordsAdapter.calculate(history)
            guard isCurrent() else { return }
            failure = nil
            cache[captured.identity] = Snapshot(identity: captured.identity, result: result, contributors: contributors,
                                                verifiedAt: now())
        } catch {
            guard isCurrent(), !(error is CancellationError) else { return }
            let outcome = Self.classify(error)
            if case .unavailable(.access) = outcome {
                // A same-scope refresh hint can supersede the data, but not a definitive denial.
                pendingChange = nil
            } else if pendingChange == id {
                return
            }
            failure = outcome
            if case .unavailable = outcome { cache.removeValue(forKey: captured.identity) }
            visibilityDidChange()
        }
    }

    private func cancel() {
        request?.task.cancel()
        request = nil
        pendingChange = nil
    }

    private func permittedSnapshot(for group: GroupSummary, identity: Identity) -> Snapshot? {
        guard let previous = cache[identity], canShow(group, previous.contributors) else { return nil }
        return previous
    }

    private func removeContributors(_ removed: Set<UUID>, from identity: Identity) {
        guard let previous = cache[identity], !previous.contributors.isDisjoint(with: removed) else { return }
        cache.removeValue(forKey: identity)
    }

    private static func classify(_ error: Error) -> Failure {
        switch error {
        case GroupRosterError.accessLost, GroupRosterError.notAuthorized,
             GroupRepositoryError.accountChanged, GroupRepositoryError.unavailable,
             GroupRepositoryError.accountTemporarilyUnavailable, GroupRepositoryError.groupScopeUnavailable:
            return .unavailable(.access)
        case let cloud as CKError where [.networkUnavailable, .networkFailure, .serviceUnavailable,
                                          .requestRateLimited, .zoneBusy, .serverResponseLost].contains(cloud.code):
            return .transient
        default:
            return .unavailable(.history)
        }
    }
}
