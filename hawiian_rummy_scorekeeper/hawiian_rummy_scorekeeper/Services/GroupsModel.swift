import CloudKit
import Foundation
import Network
import Observation

enum PendingInvitationState: Equatable {
    case waiting, joining, joined, needsVerification, unavailable, retrying
}

enum GroupRosterChange {
    case add(GroupPlayerDraft)
    case rename(GroupPlayerIdentity, String)
    case setRetired(GroupPlayerIdentity, Bool)
}

@Observable
final class GroupsModel {
    struct NetworkPathObserver<Configuration: Equatable> {
        fileprivate var previous: (status: NWPath.Status, configuration: Configuration?, generation: UUID)?

        init() {}
    }

    struct NetworkPathConfiguration: Equatable {
        let path: NWPath

        static func == (lhs: Self, rhs: Self) -> Bool {
            let left = lhs.path
            let right = rhs.path
            // Require whole-path equality even when every explicitly observed characteristic matches.
            return left == right &&
                left.availableInterfaces == right.availableInterfaces && left.gateways == right.gateways &&
                left.isExpensive == right.isExpensive && left.isConstrained == right.isConstrained &&
                left.isUltraConstrained == right.isUltraConstrained &&
                left.supportsIPv4 == right.supportsIPv4 && left.supportsIPv6 == right.supportsIPv6 &&
                left.supportsDNS == right.supportsDNS &&
                (left.status != .unsatisfied || left.unsatisfiedReason == right.unsatisfiedReason) &&
                [NWInterface.InterfaceType.wifi, .cellular, .wiredEthernet, .loopback, .other].allSatisfy {
                    left.usesInterfaceType($0) == right.usesInterfaceType($0)
                }
        }
    }

    struct GameCreationSession: Equatable {
        let session: UUID
        let path: UUID
    }

    struct RefreshOperations {
        let accountID: (GroupAccountLaunchDiagnostic?) async throws -> String
        let discover: (GroupAccountLaunchDiagnostic.RefreshTrace?, GroupRefreshDiagnostics.DiscoveryScan?) async throws -> GroupDiscoveryResult
        let confirmRemoval: (GroupSummary, String) async throws -> Bool
        let resolveInvitation: (URL, String) async throws -> UUID
    }

    struct GroupCreationContext: Equatable {
        fileprivate let session: UUID
        fileprivate let account: String
    }

    enum GroupCreationIssue: LocalizedError, Equatable {
        case identityUnavailable, contextChanged, connectionRequired, refreshing, working, nameRequired

        var errorDescription: String? {
            switch self {
            case .identityUnavailable: "Let Groups verify your iCloud account, then close and reopen Create Group."
            case .contextChanged: "Your iCloud session changed. Close and reopen Create Group to continue."
            case .connectionRequired: "Connect to the internet to create a group."
            case .refreshing: "Groups is refreshing. Wait for it to finish, then try again."
            case .working: "Another group change is in progress. Wait for it to finish, then try again."
            case .nameRequired: "Enter a group name."
            }
        }
    }

    struct GameReviewContext: Equatable {
        let session: UUID
        let path: UUID
        let foreground: UUID
        let isForeground: Bool
        let hasNetwork: Bool
        let hasCachedGroup: Bool
        let membershipGeneration: UUID?
        let membershipDenied: Bool
        let gameUnavailable: Bool
    }

    struct GameResolutionContext: Equatable {
        fileprivate let scope: GroupGameJournal.Scope
        fileprivate let review: GameReviewContext
        fileprivate let verification: UUID?
    }

    struct GameResolutionReads {
        let authorize: () async throws -> GroupRosterAccess
        let receipt: (GroupGameOperation) async throws -> GroupGameReceipt?
        let load: () async throws -> GroupGameSnapshot
    }

    struct SavedGameReviewItem: Identifiable {
        let scope: GroupGameJournal.Scope
        let allowsCachedDisplay: Bool
        let gameDate: Date?

        var id: GroupGameJournal.Scope { scope }
    }

    struct SavedGames {
        var resumable: [GroupGameJournal.ResumeItem] = []
        var review: [SavedGameReviewItem] = []
        var hasUnreadableData = false
    }

    private struct ReviewMembershipKey: Hashable {
        let namespace: GroupGameJournal.Namespace
        let group: GroupSummary.Scope

        init(namespace: GroupGameJournal.Namespace, group: GroupSummary.Scope) {
            self.namespace = namespace
            self.group = GroupMembershipDenialStore.canonicalScope(group, in: namespace)
        }
    }

    private struct ReviewMembership {
        let denied: Bool
        let generation = UUID()
    }

    private struct MembershipRevision: Equatable {
        let decision: UUID?
        let verification: UUID?
    }

    private struct DiscoveryInterrupted: LocalizedError {
        let cause: GroupRefreshDiagnostics.Cause
        var errorDescription: String? { "Groups discovery was interrupted. Showing saved groups where available." }
    }

    @ObservationIgnored private lazy var repository = GroupRepository(containerIdentifier: containerIdentifier)
    @ObservationIgnored private lazy var cache: GroupCache? = {
        do {
            if let cacheURL {
                let directory = cacheURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            return try GroupCache(url: cacheURL)
        } catch {
            return nil
        }
    }()
    @ObservationIgnored private var scoringJournal: GroupGameJournal?
    @ObservationIgnored private let refreshDiagnostics: GroupRefreshDiagnostics?
    @ObservationIgnored private let refreshOperations: RefreshOperations?
    let gameSync = GroupGameSyncCoordinator()
    @ObservationIgnored private(set) lazy var groupRecords = GroupRecordsModel(
        context: { [weak self] in self?.recordsContext(for: $0) },
        load: { [weak self] group, context, isCurrent, noteRemovedGames in
            guard let self else { throw CancellationError() }
            return try await self.withSharedGroup(group, session: context.identity.accountGeneration, isCurrent: isCurrent) {
                try await $0.groupRecordsHistory(for: group, account: $1, noteRemovedGames: noteRemovedGames)
            }
        },
        canShow: { [weak self] group, contributors in
            guard let self, self.recordsContext(for: group) != nil else { return false }
            return contributors.allSatisfy { self.canShowGameHistorySummary(.init(group: group, gameID: $0)) }
        }
    )

    private func recordsContext(for group: GroupSummary) -> GroupRecordsModel.Context? {
        guard let account, scoringAccount == account, containsGroup(group) else { return nil }
        let namespace = journalNamespace(account)
        let scope = GroupMembershipDenialStore.canonicalScope(group.scope, in: namespace)
        return .init(identity: .init(namespace: namespace, group: scope, accountGeneration: generation,
                                     membershipGeneration: membershipRevision(group.scope, namespace: namespace).decision),
                     pathGeneration: discoveryPathGeneration, foregroundGeneration: gameReviewForegroundGeneration,
                     isOnline: hasDiscoveryPath, isForeground: gameSyncForeground)
    }
    private var gameSyncForeground = false
    private var gameReviewForegroundGeneration = UUID()
    private let containerIdentifier: String
    private let environment: GroupCloudEnvironment
    private let cacheURL: URL?
    private let journalURL: URL?
    private let persistCache: @MainActor (GroupCache, GroupCacheSnapshot, String) throws -> Void
    private let denialStore: GroupMembershipDenialStore
    private var deniedKeys: Set<String> = []
    private var fileDenials: Set<String>?
    private var onlineVerifiedKeys: Set<String> = []
    private(set) var authorizationIssue: String?
    private var reviewMembership: [ReviewMembershipKey: ReviewMembership] = [:]
    private var unavailableReviewGames: Set<GroupGameJournal.Scope> = []
    private var verifiedReviewGames: Set<GroupGameJournal.Scope> = []
    @ObservationIgnored private var reviewMembershipVerifications: [ReviewMembershipKey: UUID] = [:]
    @ObservationIgnored private var reviewRequests: [GroupGameJournal.Scope: (id: UUID, revision: MembershipRevision)] = [:]
    // A failed save can leave a zone without its root while the form can still retry the same ID.
    @ObservationIgnored private var unresolvedGroupCreations: [String: Set<UUID>] = [:]
    private var groupCacheWasRead = false

    private(set) var account: String?
    private(set) var scoringAccount: String? {
        didSet {
            if scoringAccount != oldValue {
                verifiedReviewGames.removeAll()
                reviewMembershipVerifications.removeAll()
                reviewRequests.removeAll()
            }
        }
    }
    private(set) var snapshot = GroupCacheSnapshot()
    private(set) var isStale = false
    private(set) var isRefreshing = false
    private(set) var isWorking = false
    private(set) var refreshIssue: String?
    private(set) var cacheIssue: String?
    private(set) var nativeInvitation: CKShare.Metadata?
    private(set) var invitationIssue: String?
    private var invitationStates: [String: PendingInvitationState] = [:]
    private var retryInvitationAfter: [String: Date] = [:]
    private var nativeRefreshQueued = false
    private var discoveryRefreshQueued = false
    @ObservationIgnored private var networkRefreshWakeScheduled = false
    private var discoveryPathAvailable: Bool?
    private var discoveryPathGeneration = UUID()
    private var gameCreationPathGeneration = UUID()
    private var groupCacheGeneration = UUID()
    var actionIssue: String?

    private var generation = UUID()
    @ObservationIgnored private var rosterRequests: [UUID: UUID] = [:]
    @ObservationIgnored private var rosterWrites: [UUID: UUID] = [:]
    @ObservationIgnored private var rosterCopies: Set<GroupSummary.Scope> = []

    var groups: [GroupSummary] {
        guard let account else { return [] }
        let namespace = journalNamespace(account)
        return snapshot.groups.filter { permitsGroup($0.scope, namespace: namespace) }
    }
    var recordsNamespace: GroupGameJournal.Namespace? {
        guard let account, scoringAccount == account else { return nil }
        return journalNamespace(account)
    }

    func recordsAccessWasLost(in namespace: GroupGameJournal.Namespace, group: GroupSummary.Scope) -> Bool {
        isReviewMembershipDenied(namespace, group: group)
    }

    var accountGeneration: UUID { generation }
    var hasDiscoveryPath: Bool { discoveryPathAvailable == true }
    var gameCreationSession: GameCreationSession? {
        guard hasDiscoveryPath, let account, scoringAccount == account else { return nil }
        return GameCreationSession(session: generation, path: gameCreationPathGeneration)
    }

    init(
        containerIdentifier: String, cacheURL: URL? = nil, journalURL: URL? = nil,
        environment: GroupCloudEnvironment = .development, storageDirectory: URL = .applicationSupportDirectory,
        journal: GroupGameJournal? = nil, refreshDiagnostics: GroupRefreshDiagnostics? = nil,
        refreshOperations: RefreshOperations? = nil, denialStore: GroupMembershipDenialStore? = nil,
        persistCache: @escaping @MainActor (GroupCache, GroupCacheSnapshot, String) throws -> Void = { try $0.save($1, account: $2) }
    ) {
        self.containerIdentifier = containerIdentifier
        self.environment = environment
        let storage = environment.storage(container: containerIdentifier, in: storageDirectory)
        self.cacheURL = cacheURL ?? storage.cache
        self.journalURL = journalURL ?? storage.journal
        scoringJournal = journal
        self.refreshDiagnostics = refreshDiagnostics
        self.refreshOperations = refreshOperations
        self.persistCache = persistCache
        let directory = storage.denials ?? cacheURL?.appendingPathExtension("authorization")
            ?? URL.applicationSupportDirectory.appending(path: "GroupAuthorization/v1", directoryHint: .isDirectory)
        self.denialStore = denialStore ?? GroupMembershipDenialStore(directory: directory)
    }

    func receiveNetworkPath(_ path: NWPath, observer: inout NetworkPathObserver<NetworkPathConfiguration>) {
        let comparable = switch path.status {
        case .satisfied, .requiresConnection: true
        case .unsatisfied:
            switch path.unsatisfiedReason {
            case .notAvailable, .cellularDenied, .wifiDenied, .localNetworkDenied, .vpnInactive: true
            @unknown default: false
            }
        @unknown default: false
        }
        receiveNetworkPath(status: path.status, configuration: comparable ? .init(path: path) : nil, observer: &observer)
    }

    @discardableResult
    func receiveNetworkPath<Configuration: Equatable>(
        status: NWPath.Status, configuration: Configuration?, observer: inout NetworkPathObserver<Configuration>
    ) -> Task<Void, Never>? {
        let available = status == .satisfied
        let cause: GroupRefreshDiagnostics.Cause
        if let previous = observer.previous {
            if available != discoveryPathAvailable {
                cause = .pathChanged
            } else if previous.generation != discoveryPathGeneration {
                cause = .pathEquivalenceUncertain
            } else if status != previous.status {
                cause = .pathChangedSameAvailability
            } else if let previousConfiguration = previous.configuration, let configuration {
                cause = previousConfiguration == configuration ? .pathEquivalent : .pathChangedSameAvailability
            } else {
                cause = .pathEquivalenceUncertain
            }
        } else {
            cause = .pathFirstObserved
        }
        if cause == .pathEquivalent {
            diagnoseRefresh(.suppressed, trigger: .networkPath, cause: cause)
            return nil
        }
        advanceDiscoveryPath(available: available, cause: cause)
        observer.previous = (status, configuration, discoveryPathGeneration)
        return scheduleNetworkRefreshIfNeeded()
    }

    // Availability-only inputs have no evidence that same-availability paths are equivalent.
    func updateDiscoveryPath(available: Bool) {
        let cause: GroupRefreshDiagnostics.Cause = if let previous = discoveryPathAvailable {
            previous == available ? .pathEquivalenceUncertain : .pathChanged
        } else { .pathFirstObserved }
        advanceDiscoveryPath(available: available, cause: cause)
    }

    private func advanceDiscoveryPath(available: Bool, cause: GroupRefreshDiagnostics.Cause) {
        let wasQueued = discoveryRefreshQueued
        // Discovery and replay fence path changes. Creation retains its independent availability guard.
        if available != discoveryPathAvailable { gameCreationPathGeneration = UUID() }
        discoveryPathAvailable = available
        discoveryPathGeneration = UUID()
        onlineVerifiedKeys.removeAll()
        discoveryRefreshQueued = true
        groupRecords.contextDidChange(refresh: available)
        if !available { isStale = !groups.isEmpty }
        diagnoseRefresh(.invalidated, trigger: .networkPath, cause: cause)
        diagnoseRefresh(wasQueued ? .coalesced : .queued, trigger: .networkPath,
                        cause: wasQueued ? .queueOccupied : nil)
        requestGameSync()
    }

    @discardableResult
    private func scheduleNetworkRefreshIfNeeded() -> Task<Void, Never>? {
        guard discoveryRefreshQueued, !isRefreshing, !isWorking, !networkRefreshWakeScheduled else { return nil }
        networkRefreshWakeScheduled = true
        return Task { [weak self] in
            guard let self else { return }
            self.networkRefreshWakeScheduled = false
            guard self.discoveryRefreshQueued, !self.isRefreshing, !self.isWorking else { return }
            await self.refresh(trigger: .networkPath)
        }
    }

    func receive(_ metadata: CKShare.Metadata) -> Bool {
        guard repository.acceptsMetadata(metadata) else { return false }
        let wasQueued = nativeRefreshQueued
        nativeInvitation = metadata
        nativeRefreshQueued = true
        invitationIssue = nil
        diagnoseRefresh(wasQueued ? .coalesced : .queued, trigger: .invitationDelivery,
                        cause: wasQueued ? .queueOccupied : nil)
        return true
    }

    func accountDidChange() async {
        prepareForAccountRefresh()
        await refresh(trigger: .accountNotification)
    }

    // Availability changes also post CKAccountChanged. Cancel responses from the old
    // session, then resolve the account before deciding whether its cache must be hidden.
    func prepareForAccountRefresh(cause: GroupRefreshDiagnostics.Cause = .accountNotification) {
        generation = UUID()
        groupRecords.invalidateAccount()
        onlineVerifiedKeys.removeAll()
        scoringAccount = nil
        isRefreshing = false
        isWorking = false
        isStale = !groups.isEmpty
        diagnoseRefresh(.invalidated, cause: cause)
        GroupAccountLaunchDiagnostic.activeTrace?.record("Account notification · scoring identity awaiting verification · memory kept \(GroupAccountLaunchDiagnostic.groupSummary(groups))")
    }

    func refresh(trigger: GroupRefreshDiagnostics.Trigger = .direct) async {
        await synchronizeGroups(trigger: trigger)
    }

    func pollPendingInvitations() async {
        await synchronizeGroups(trigger: .invitationPoll, pendingOnly: true)
    }

    private func synchronizeGroups(trigger: GroupRefreshDiagnostics.Trigger, pendingOnly: Bool = false) async {
        guard !isRefreshing, !isWorking else {
            let attempt = refreshDiagnostics?.attempt(trigger, work: pendingOnly && !discoveryRefreshQueued ? .invitations : .fullDiscovery)
            diagnoseRefresh(.dropped, attempt: attempt, cause: isRefreshing ? .busyRefreshing : .busyWorking)
            return
        }
        defer { scheduleNetworkRefreshIfNeeded() }
        let operations = refreshOperations ?? RefreshOperations(
            accountID: { try await self.repository.accountID(diagnostic: $0) },
            discover: { try await self.repository.discoverGroups(trace: $0, scan: $1) },
            confirmRemoval: { try await self.repository.confirmGroupRemoval($0, account: $1) },
            resolveInvitation: { url, account in
                let metadata = try await self.repository.invitationMetadata(for: url)
                return try await self.repository.accept(metadata, account: account)
            }
        )
        var source = trigger
        repeat {
            let invitationsOnly = pendingOnly && !discoveryRefreshQueued
            nativeRefreshQueued = false
            discoveryRefreshQueued = false
            #if DEBUG
            let diagnostic = invitationsOnly ? nil : GroupAccountLaunchDiagnostic.shared.begin()
            #else
            let diagnostic: GroupAccountLaunchDiagnostic? = nil
            #endif
            let trace = GroupAccountLaunchDiagnostic.activeTrace?.startRefresh(pendingOnly: invitationsOnly, groups: groups)
            let attempt = refreshDiagnostics?.attempt(source, work: invitationsOnly ? .invitations : .fullDiscovery)
            let scan = attempt.map { _ in GroupRefreshDiagnostics.DiscoveryScan() }
            await refresh(
                accountID: { try await operations.accountID(diagnostic?.takeInitialLookup()) },
                discover: { try await operations.discover(trace, scan) },
                confirmRemoval: operations.confirmRemoval,
                resolveInvitation: operations.resolveInvitation,
                pendingOnly: invitationsOnly,
                diagnostic: diagnostic,
                trace: trace,
                attempt: attempt,
                scan: scan
            )
            source = if discoveryRefreshQueued && nativeRefreshQueued { .queuedNetworkAndInvitation }
                else if discoveryRefreshQueued { .queuedNetwork }
                else { .queuedInvitation }
        } while (nativeRefreshQueued || discoveryRefreshQueued) && !Task.isCancelled && !isWorking && !isRefreshing
    }

    private func diagnoseRefresh(
        _ disposition: GroupRefreshDiagnostics.Disposition, attempt: GroupRefreshDiagnostics.Attempt? = nil,
        trigger: GroupRefreshDiagnostics.Trigger? = nil, stage: GroupRefreshDiagnostics.Stage? = nil,
        cause: GroupRefreshDiagnostics.Cause? = nil, counts: GroupRefreshDiagnostics.Counts? = nil, error: Error? = nil,
        scan: GroupRefreshDiagnostics.DiscoveryScan? = nil
    ) {
        #if DEBUG
        let failure: GroupRefreshDiagnostics.Failure?
        if let error {
            failure = switch error {
            case GroupRepositoryError.accountChanged: .accountChanged
            case GroupRepositoryError.unavailable: .accountUnavailable
            case GroupRepositoryError.accountTemporarilyUnavailable: .accountTemporarilyUnavailable
            case GroupRepositoryError.invalidGroup: .invalidGroup
            case is GroupRosterError: .roster
            case is CKError, is CancellationError, is DiscoveryInterrupted: nil
            default: .other
            }
        } else {
            failure = nil
        }
        refreshDiagnostics?.record(
            disposition, state: .init(path: discoveryPathAvailable, accountResolved: account != nil,
                                      scoringAccountResolved: scoringAccount != nil, isStale: isStale,
                                      isRefreshing: isRefreshing, isWorking: isWorking,
                                      groups: groups.count, pendingInvitations: snapshot.pendingLinks.count),
            attempt: attempt, trigger: trigger, stage: stage, cause: cause, counts: counts,
            cloudErrorCode: (error as? CKError)?.code.rawValue, failure: failure, scan: scan
        )
        #endif
    }

    func refresh(
        accountID: () async throws -> String,
        discover: () async throws -> GroupDiscoveryResult,
        confirmRemoval: (GroupSummary, String) async throws -> Bool = { _, _ in false },
        resolveInvitation: ((URL, String) async throws -> UUID)? = nil,
        pendingOnly: Bool = false,
        diagnostic: GroupAccountLaunchDiagnostic? = nil,
        trace: GroupAccountLaunchDiagnostic.RefreshTrace? = nil,
        attempt suppliedAttempt: GroupRefreshDiagnostics.Attempt? = nil,
        scan: GroupRefreshDiagnostics.DiscoveryScan? = nil
    ) async {
        let attempt = suppliedAttempt ?? refreshDiagnostics?.attempt(.direct, work: pendingOnly ? .invitations : .fullDiscovery)
        guard !isRefreshing, !isWorking else {
            diagnoseRefresh(.dropped, attempt: attempt, cause: isRefreshing ? .busyRefreshing : .busyWorking)
            return
        }
        var started = generation
        var disposition: GroupRefreshDiagnostics.Disposition = .interrupted
        var cause: GroupRefreshDiagnostics.Cause? = .accountGeneration
        var counts: GroupRefreshDiagnostics.Counts?
        var failure: Error?
        var stage = GroupRefreshDiagnostics.Stage.accountLookup
        var performedDiscovery = false
        defer {
            if generation == started {
                isRefreshing = false
                groupRecords.contextDidChange(refresh: false)
            }
            diagnostic?.finish()
            trace?.record("Refresh ended · memory \(GroupAccountLaunchDiagnostic.groupSummary(groups)) · scoring identity \(scoringAccount == nil ? "unresolved" : "resolved")")
            diagnoseRefresh(disposition, attempt: attempt, stage: stage, cause: cause, counts: counts, error: failure,
                            scan: performedDiscovery ? scan : nil)
        }
        func advance(to next: GroupRefreshDiagnostics.Stage) {
            stage = next
            diagnoseRefresh(.stage, attempt: attempt, stage: stage)
        }
        var resolvingAccount = true
        isRefreshing = true
        diagnoseRefresh(.started, attempt: attempt, stage: stage)
        do {
            let verified = try await accountID()
            guard generation == started else { return }
            resolvingAccount = false
            if account != verified {
                if account != nil {
                    invalidateAccount()
                    started = generation
                    isRefreshing = true
                }
                account = verified
                snapshot = GroupCacheSnapshot()
                groupCacheWasRead = false
                isStale = false
                do {
                    if let cache {
                        let loaded = try cache.load(account: verified)
                        snapshot = loaded
                        groupCacheWasRead = true
                        diagnostic?.reportCache(.read(groupsPresent: !snapshot.groups.isEmpty))
                    } else {
                        diagnostic?.reportCache(.unavailable)
                        trace?.record("Resolved account · disk cache unavailable")
                    }
                    snapshot.pendingLinks = Self.uniqueInvitationLinks(snapshot.pendingLinks)
                    cacheIssue = cache == nil ? "Groups could not open its local cache." : nil
                } catch {
                    diagnostic?.reportCache(.failed)
                    trace?.record("Resolved account · disk cache read failed")
                    cacheIssue = "Groups could not read its local cache."
                }
                loadDenials(for: journalNamespace(verified))
                if groupCacheWasRead {
                    trace?.record("Resolved account · disk cache read · \(GroupAccountLaunchDiagnostic.groupSummary(groups))")
                }
            } else {
                diagnostic?.reportCache(.reusedInMemory)
                trace?.record("Resolved account · reused memory · \(GroupAccountLaunchDiagnostic.groupSummary(groups))")
            }
            scoringAccount = verified
            trace?.identifyTarget(account: verified, groups: groups)
            requestGameSync()
            refreshIssue = nil
            guard discoveryPathAvailable == true else {
                isStale = !groups.isEmpty
                disposition = .completed
                cause = .pathUnavailable
                trace?.record("Discovery skipped · network path unavailable or unobserved · memory and disk cache kept")
                return
            }
            let path = discoveryPathGeneration
            advance(to: .invitationResolution)
            let resolved: [String: UUID]
            if let resolveInvitation {
                resolved = try await resolveInvitations(account: verified, generation: started, resolve: resolveInvitation)
            } else {
                resolved = [:]
            }
            guard generation == started else { return }
            if pendingOnly && resolved.isEmpty {
                disposition = .completed
                cause = .noInvitationResolved
                trace?.record("Discovery skipped · no invitation resolved")
                return
            }
            let membership = groupCacheGeneration
            func requireCurrentDiscovery() throws {
                try Task.checkCancellation()
                if generation != started { throw DiscoveryInterrupted(cause: .accountGeneration) }
                if !discoveryPathIsCurrent(path) { throw DiscoveryInterrupted(cause: .pathGeneration) }
                if groupCacheGeneration != membership { throw DiscoveryInterrupted(cause: .cacheGeneration) }
            }
            try requireCurrentDiscovery()
            advance(to: .discovery)
            performedDiscovery = true
            trace?.record("Before discovery · memory \(GroupAccountLaunchDiagnostic.groupSummary(self.groups))")
            let discovered = try await discover()
            counts = .init(skippedRoots: discovered.skippedRoots, duplicates: 0, inconclusive: 0, retainedOmissions: 0)
            trace?.record("Discovery returned · \(GroupAccountLaunchDiagnostic.groupSummary(discovered.groups)) · \(discovered.skippedRoots) skipped root(s) · memory still \(GroupAccountLaunchDiagnostic.groupSummary(self.groups))")
            try requireCurrentDiscovery()
            let namespace = journalNamespace(verified)
            let denied = Set(discovered.groups.map(\.scope).filter { isReviewMembershipDenied(namespace, group: $0) })
            var restored: Set<GroupSummary.Scope> = []
            var removed: Set<GroupSummary.Scope> = []
            var verifiedScopes: Set<GroupSummary.Scope> = []
            var checkedRevisions: [GroupSummary.Scope: MembershipRevision] = [:]
            var inconclusiveRestorations = 0
            // A root in discovery does not supersede a verified denial. Check the share before restoring it.
            for group in discovered.groups where denied.contains(group.scope) || !authorizationReadable {
                do {
                    checkedRevisions[group.scope] = membershipRevision(group.scope, namespace: namespace)
                    if try await confirmRemoval(group, verified) {
                        removed.insert(group.scope)
                    } else if denied.contains(group.scope) {
                        restored.insert(group.scope)
                    } else {
                        verifiedScopes.insert(group.scope)
                    }
                } catch where !Self.isAccountLoss(error) && !(error is CancellationError) {
                    inconclusiveRestorations += 1
                    counts?.inconclusiveRestorations = inconclusiveRestorations
                    trace?.record("Previously denied group verification inconclusive · \(GroupAccountLaunchDiagnostic.errorCode(error))")
                }
                try requireCurrentDiscovery()
            }
            let candidates = discovered.groups.filter {
                (authorizationReadable && !denied.contains($0.scope)) ||
                    restored.contains($0.scope) || verifiedScopes.contains($0.scope)
            }
            advance(to: .reconciliation)
            var inconclusiveRemovals = 0
            let filtered = GroupDiscoveryResult(groups: candidates, unresolvedRootCount: discovered.unresolvedRootCount)
            let cached = snapshot.groups.filter {
                !removed.contains($0.scope) && !isReviewMembershipDenied(namespace, group: $0.scope)
            }
            let result = try await filtered.reconcile(cached: cached, confirmRemoval: { group in
                try requireCurrentDiscovery()
                do {
                    checkedRevisions[group.scope] = membershipRevision(group.scope, namespace: namespace)
                    let confirmed = try await confirmRemoval(group, verified)
                    if confirmed { removed.insert(group.scope) }
                    else { verifiedScopes.insert(group.scope) }
                    return confirmed
                } catch where !Self.isAccountLoss(error) && !(error is CancellationError) {
                    inconclusiveRemovals += 1
                    trace?.record("Omitted group verification inconclusive · \(GroupAccountLaunchDiagnostic.errorCode(error))")
                    return false
                }
            }, trace: trace)
            counts = .init(skippedRoots: discovered.skippedRoots, duplicates: result.duplicates,
                           inconclusive: inconclusiveRemovals + inconclusiveRestorations,
                           retainedOmissions: result.retainedOmissions, inconclusiveRestorations: inconclusiveRestorations)
            try requireCurrentDiscovery()
            resolvingAccount = true
            advance(to: .accountRecheck)
            guard try await accountID() == verified else { throw GroupRepositoryError.accountChanged }
            guard generation == started else { return }
            resolvingAccount = false
            try requireCurrentDiscovery()
            guard checkedRevisions.allSatisfy({ membershipRevision($0.key, namespace: namespace) == $0.value }) else {
                throw DiscoveryInterrupted(cause: .cacheGeneration)
            }
            // A missing root is only final for this scan after rechecking the account and all publication fences.
            let absent = definitivelyAbsentPrivateRoots(in: discovered, account: verified)
            counts?.definitivelyAbsent = absent
            for scope in removed {
                removeCachedGroup(scope, reason: "Discovery confirmed access lost", save: false)
            }
            for group in result.groups where restored.contains(group.scope) {
                if !restoreMembership(group, namespace: namespace) { inconclusiveRestorations += 1 }
            }
            for scope in verifiedScopes where !isReviewMembershipDenied(namespace, group: scope) {
                recordReplayMembershipVerification(scope, namespace: namespace)
            }
            counts?.inconclusiveRestorations = inconclusiveRestorations
            counts?.inconclusive = inconclusiveRemovals + inconclusiveRestorations
            let incomplete = result.incomplete || absent < discovered.missingPrivateRoots.count ||
                inconclusiveRestorations > 0 || !authorizationReadable
            let groups = result.groups.filter { permitsGroup($0.scope, namespace: namespace) }
            let visible = Set(groups.map(\.id))
            let previousScopes = Set(snapshot.groups.map(\.scope))
            let sameScope = Set(groups.filter { previousScopes.contains($0.scope) }.map(\.id))
            trace?.record("Applying \(incomplete ? "partial" : "verified") discovery · \(previousScopes.count - sameScope.count) cached scope(s) removed after verification")
            if snapshot.groups != groups {
                groupCacheGeneration = UUID()
                diagnoseRefresh(.invalidated, attempt: attempt, cause: .discoveryApplied)
            }
            snapshot.groups = groups
            snapshot.groupDetails = snapshot.groupDetails?.filter { sameScope.contains($0.key) }
            snapshot.groupRosters = snapshot.groupRosters?.filter { sameScope.contains($0.key) }
            rosterRequests = rosterRequests.filter { sameScope.contains($0.key) }
            rosterWrites = rosterWrites.filter { sameScope.contains($0.key) }
            for url in snapshot.pendingLinks {
                let key = Self.invitationKey(url)
                if let id = resolved[key], visible.contains(id) {
                    removePendingLink(key)
                    invitationStates[key] = .joined
                }
            }
            isStale = incomplete
            if incomplete { refreshIssue = "Some groups couldn’t be verified. Showing saved groups where available." }
            let persisted = saveCache(retryDenials: removed.isEmpty && restored.isEmpty)
            trace?.identifyTarget(account: verified, groups: groups)
            trace?.record("Discovery applied · memory \(GroupAccountLaunchDiagnostic.groupSummary(groups)) · disk cache \(persisted ? "saved" : "save failed or unavailable")")
            if !incomplete { diagnostic?.recordOnlineBaseline(account: verified) }
            disposition = .completed
            cause = incomplete ? .partialDiscovery : .completeDiscovery
        } catch {
            trace?.record("\(stage.rawValue) failed · \(GroupAccountLaunchDiagnostic.errorCode(error)) · this refresh did not apply a discovery result")
            failure = error
            cause = if generation != started { .accountGeneration }
                else if let interruption = error as? DiscoveryInterrupted { interruption.cause }
                else if error is CancellationError { .cancelled }
                else { nil }
            disposition = cause == nil ? .failed : .interrupted
            guard generation == started else { return }
            if resolvingAccount { scoringAccount = nil }
            if Self.isAccountLoss(error) {
                invalidateAccount()
            } else {
                isStale = !groups.isEmpty
            }
            refreshIssue = Self.message(for: error)
        }
    }

    private func definitivelyAbsentPrivateRoots(in discovery: GroupDiscoveryResult, account: String) -> Int {
        guard groupCacheWasRead, !discovery.missingPrivateRoots.isEmpty else { return 0 }
        // Cached omissions go through targeted reconciliation. A confirmed removal can clear the next scan.
        let knownPrivateIDs = Set((groups + discovery.groups).filter(\.isOwner).map(\.id))
        let unresolvedCreations = unresolvedGroupCreations[account, default: []]
        return discovery.missingPrivateRoots.count { scope in
            (scope.zoneOwner == CKCurrentUserDefaultName || scope.zoneOwner == account) &&
                !knownPrivateIDs.contains(scope.id) && !unresolvedCreations.contains(scope.id)
        }
    }

    private func discoveryPathIsCurrent(_ generation: UUID) -> Bool {
        discoveryPathAvailable == true && discoveryPathGeneration == generation
    }

    var groupCreationContext: GroupCreationContext? {
        guard let account, scoringAccount == account else { return nil }
        return GroupCreationContext(session: generation, account: account)
    }

    func groupCreationIssue(for context: GroupCreationContext?) -> GroupCreationIssue? {
        guard let context else { return .identityUnavailable }
        guard groupCreationContext == context else { return .contextChanged }
        guard hasDiscoveryPath else { return .connectionRequired }
        if isRefreshing { return .refreshing }
        if isWorking { return .working }
        return nil
    }

    func create(_ name: String, displayName: String, id: UUID, context: GroupCreationContext?) async throws {
        try await create(name, displayName: displayName, id: id, context: context,
                         verifyAccount: { try await self.repository.verifyAccount($0) },
                         save: { name, displayName, id, account, authorize in
            try await self.repository.create(name: name, displayName: displayName, id: id, account: account,
                                             authorizeMutation: authorize)
        })
        await refresh(trigger: .afterCreate)
    }

    func create(
        _ name: String, displayName: String, id: UUID, context: GroupCreationContext?,
        verifyAccount: @escaping (String) async throws -> Void,
        save: (String, String, UUID, String, () async throws -> Void) async throws -> GroupSummary
    ) async throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw GroupCreationIssue.nameRequired }
        if let issue = groupCreationIssue(for: context) { throw issue }
        guard let context else { throw GroupCreationIssue.identityUnavailable }
        let path = gameCreationPathGeneration
        isWorking = true
        defer { finishMutation(started: context.session) }

        func requireCurrentIdentity() throws {
            try Task.checkCancellation()
            guard groupCreationContext == context else { throw GroupCreationIssue.contextChanged }
        }

        func requireCurrentPath() throws {
            try requireCurrentIdentity()
            guard hasDiscoveryPath, gameCreationPathGeneration == path else {
                throw GroupCreationIssue.connectionRequired
            }
        }

        func authorizeMutation() async throws {
            try requireCurrentPath()
            try await verifyAccount(context.account)
            try requireCurrentPath()
        }

        do {
            try await authorizeMutation()
            unresolvedGroupCreations[context.account, default: []].insert(id)
            let group = try await save(name, displayName, id, context.account, authorizeMutation)
            try requireCurrentIdentity()
            unresolvedGroupCreations[context.account]?.remove(id)
            upsert(group)
        } catch {
            if generation == context.session, Self.isAccountLoss(error) { invalidateAccount() }
            throw error
        }
    }

    func details(for group: GroupSummary) async throws -> GroupDetails {
        try await details(
            for: group,
            verifyAccount: { try await self.repository.verifyAccount($0) },
            fetch: { account in
                let shareDetails = try await self.repository.details(for: group, account: account)
                return await self.repository.loadMemberDisplayNames(in: shareDetails, account: account)
            }
        )
    }

    func details(
        for group: GroupSummary,
        verifyAccount: (String) async throws -> Void,
        fetch: (String) async throws -> GroupDetails
    ) async throws -> GroupDetails {
        guard let account else { throw GroupRepositoryError.unavailable }
        let started = generation
        let path = discoveryPathGeneration
        let namespace = journalNamespace(account)
        let revision = membershipRevision(group.scope, namespace: namespace)
        var checkingDetails = false
        do {
            try await verifyAccount(account)
            checkingDetails = true
            let details = try await fetch(account)
            checkingDetails = false
            try await verifyAccount(account)
            guard generation == started else { throw GroupRepositoryError.accountChanged }
            try Task.checkCancellation()
            guard containsGroup(group) else { throw GroupRepositoryError.groupScopeUnavailable }
            let currentRevision = membershipRevision(group.scope, namespace: namespace)
            guard discoveryPathGeneration == path, currentRevision.decision == revision.decision else { throw CancellationError() }
            if hasDiscoveryPath, currentRevision == revision {
                recordReplayMembershipVerification(group.scope, namespace: namespace)
            }
            var saved = snapshot.groupDetails ?? [:]
            let previous = saved[group.id]
            let refreshed = details.cachedDetails
            // Refresh membership even if optional names fail, retaining known names only
            // for participants who are still in the freshly fetched share.
            let members = refreshed.members.map { member in
                guard details.memberNamesUnavailable,
                      let known = previous?.members.first(where: { $0.id == member.id }) else { return member }
                return CachedGroupDetails.Member(id: member.id, name: known.name, role: member.role ?? known.role)
            }
            saved[group.id] = CachedGroupDetails(members: members, savedAt: refreshed.savedAt)
            snapshot.groupDetails = saved
            saveCache()
            return details
        } catch {
            guard generation == started else { throw GroupRepositoryError.accountChanged }
            if Self.isAccountLoss(error) {
                invalidateAccount()
            } else if checkingDetails, (error as? GroupRosterError) == .accessLost, !Task.isCancelled,
                      discoveryPathIsCurrent(path), membershipRevision(group.scope, namespace: namespace) == revision {
                removeCachedGroup(group.scope, reason: "Group details confirmed access lost")
            }
            throw error
        }
    }

    func cachedDetails(for group: GroupSummary) -> CachedGroupDetails? {
        guard account != nil, containsGroup(group),
              snapshot.groups.filter({ $0.id == group.id }).count == 1 else { return nil }
        return snapshot.groupDetails?[group.id]
    }

    func cachedRoster(for group: GroupSummary) -> CachedGroupRoster? {
        guard account != nil, containsGroup(group),
              snapshot.groups.filter({ $0.id == group.id && $0.zoneOwner == group.zoneOwner }).count == 1,
              let saved = snapshot.groupRosters?[group.id], saved.zoneOwner == group.zoneOwner else { return nil }
        return saved
    }

    func loadRoster(for group: GroupSummary) async throws -> GroupRosterContents {
        try await loadRoster(for: group) { account in
            try await self.withCloudRoster(for: group, account: account) { try await $0.contents() }
        }
    }

    func loadRoster(
        for group: GroupSummary, fetch: (String) async throws -> GroupRosterContents
    ) async throws -> GroupRosterContents {
        try Task.checkCancellation()
        guard containsGroup(group) else { throw GroupRosterError.accessLost }
        let request = UUID()
        rosterRequests[group.id] = request
        defer {
            if rosterRequests[group.id] == request { rosterRequests[group.id] = nil }
        }
        return try await withRosterSession(for: group, operation: fetch, isCurrent: {
            self.rosterRequests[group.id] == request && !Task.isCancelled
        }) { result in
            self.saveRoster(result.players.map { CachedGroupRoster.Player($0) }, for: group)
        }
    }

    func withPersonalPlayerCopy(in group: GroupSummary, session: UUID, copy: () async -> Void) async throws {
        guard generation == session else { throw GroupRepositoryError.accountChanged }
        guard containsGroup(group) else { throw GroupRosterError.accessLost }
        guard rosterCopies.insert(group.scope).inserted else { throw GroupRosterError.writeInProgress }
        defer { rosterCopies.remove(group.scope) }
        await copy()
    }

    func changeRoster(_ change: GroupRosterChange, in group: GroupSummary, session: UUID) async throws {
        try await changeRoster(in: group, session: session) { account in
            try await self.withCloudRoster(for: group, account: account) { roster in
                switch change {
                case .add(let draft): try await roster.add(draft)
                case .rename(let player, let name): try await roster.rename(player, to: name)
                case .setRetired(let player, let retired): try await roster.setRetired(retired, player: player)
                }
            }
        }
    }

    func changeRoster(
        in group: GroupSummary, session: UUID, save: (String) async throws -> GroupPlayerIdentity
    ) async throws {
        guard generation == session else { throw GroupRepositoryError.accountChanged }
        try Task.checkCancellation()
        guard containsGroup(group) else { throw GroupRosterError.accessLost }
        guard rosterWrites[group.id] == nil else { throw GroupRosterError.writeInProgress }
        let request = UUID()
        rosterWrites[group.id] = request
        defer {
            if rosterWrites[group.id] == request { rosterWrites[group.id] = nil }
        }
        _ = try await withRosterSession(for: group, operation: save, isCurrent: {
            self.rosterWrites[group.id] == request
        }) { player in
            guard player.groupID == group.id else { throw GroupRosterError.wrongGroup }
            self.rosterRequests[group.id] = nil
            guard var cached = self.cachedRoster(for: group)?.players else { return }
            cached.removeAll { $0.id == player.id }
            cached.append(CachedGroupRoster.Player(player))
            self.saveRoster(cached, for: group)
        }
        groupRecords.historyDidChange(group.scope)
    }

    private func withCloudRoster<Result>(
        for group: GroupSummary, account: String, operation: (GroupRoster) async throws -> Result
    ) async throws -> Result {
        let roster = repository.roster(for: group, account: account)
        do {
            return try await operation(roster)
        } catch where Self.isAccessLoss(error) {
            // A child record or a write can fail even when the share is still accessible.
            _ = try await roster.authorize()
            throw error
        }
    }

    private func withRosterSession<Result>(
        for group: GroupSummary, operation: (String) async throws -> Result,
        isCurrent: () -> Bool, apply: (Result) throws -> Void
    ) async throws -> Result {
        guard let account else { throw GroupRepositoryError.unavailable }
        let started = generation
        let path = discoveryPathGeneration
        let namespace = journalNamespace(account)
        let revision = membershipRevision(group.scope, namespace: namespace)
        do {
            let result = try await operation(account)
            guard generation == started else { throw GroupRepositoryError.accountChanged }
            guard isCurrent() else { throw CancellationError() }
            guard containsGroup(group) else {
                GroupAccountLaunchDiagnostic.activeTrace?.record("Shared group session ended · group scope missing from memory")
                throw GroupRepositoryError.groupScopeUnavailable
            }
            let currentRevision = membershipRevision(group.scope, namespace: namespace)
            guard discoveryPathGeneration == path, currentRevision.decision == revision.decision else { throw CancellationError() }
            try apply(result)
            if hasDiscoveryPath, currentRevision == revision {
                recordReplayMembershipVerification(group.scope, namespace: namespace)
            }
            return result
        } catch {
            guard generation == started else { throw GroupRepositoryError.accountChanged }
            // A superseded request cannot modify or remove a newly loaded roster.
            guard isCurrent() else { throw CancellationError() }
            if Self.isAccountLoss(error) {
                invalidateAccount()
            } else if (error as? GroupRosterError) == .accessLost {
                guard discoveryPathIsCurrent(path) else { throw GroupRepositoryError.groupScopeUnavailable }
                guard !Task.isCancelled,
                      membershipRevision(group.scope, namespace: namespace) == revision else { throw CancellationError() }
                removeCachedGroup(group.scope, reason: "Shared group session reported access lost")
            }
            throw error
        }
    }

    func containsGroup(_ group: GroupSummary) -> Bool {
        groups.contains { $0.scope == group.scope }
    }

    func gameCreationAccess(for group: GroupSummary, session: GameCreationSession) async throws -> GroupRosterAccess {
        try await gameCreationAccess(for: group, session: session) { account in
            try await self.repository.roster(for: group, account: account).authorize()
        }
    }

    func gameCreationAccess(
        for group: GroupSummary, session: GameCreationSession, authorize: (String) async throws -> GroupRosterAccess
    ) async throws -> GroupRosterAccess {
        guard gameCreationSession == session, let account else { throw CancellationError() }
        guard containsGroup(group) else { throw GroupRosterError.accessLost }
        let path = discoveryPathGeneration
        let namespace = journalNamespace(account)
        let revision = membershipRevision(group.scope, namespace: namespace)
        do {
            let access = try await authorize(account)
            try Task.checkCancellation()
            guard gameCreationSession == session, containsGroup(group) else { throw CancellationError() }
            if discoveryPathIsCurrent(path), membershipRevision(group.scope, namespace: namespace) == revision {
                recordReplayMembershipVerification(group.scope, namespace: namespace)
            }
            return access
        } catch {
            if !Task.isCancelled, gameCreationSession == session {
                if Self.isAccountLoss(error) {
                    invalidateAccount()
                } else if (error as? GroupRosterError) == .accessLost {
                    guard discoveryPathIsCurrent(path),
                          membershipRevision(group.scope, namespace: namespace) == revision else { throw CancellationError() }
                    removeCachedGroup(group.scope, reason: "Game picker confirmed access lost")
                }
            }
            throw error
        }
    }

    func gameJournal(for route: GroupGameRoute, account expectedAccount: String?) throws -> GroupGameJournal.Game {
        guard let scoringAccount, scoringAccount == expectedAccount, containsGroup(route.group) else {
            throw GroupRepositoryError.accountTemporarilyUnavailable
        }
        let store = try openScoringJournal()
        return GroupGameJournal.Game(store: store, scope: .init(namespace: journalNamespace(scoringAccount), route: route))
    }

    // Inspection uses the journal's exact scope even when discovery doesn't return the group.
    func gameReviewScope(for route: GroupGameRoute) -> GroupGameJournal.Scope? {
        scoringAccount.map { .init(namespace: journalNamespace($0), route: route) }
    }

    func gameReviewContext(for scope: GroupGameJournal.Scope) -> GameReviewContext? {
        guard let scoringAccount, journalNamespace(scoringAccount) == scope.namespace else { return nil }
        let membership = reviewMembership[.init(namespace: scope.namespace, group: scope.groupScope)]
        let denied = isReviewMembershipDenied(scope.namespace, group: scope.groupScope)
        return GameReviewContext(session: generation, path: discoveryPathGeneration, foreground: gameReviewForegroundGeneration,
                                 isForeground: gameSyncForeground, hasNetwork: hasDiscoveryPath,
                                 hasCachedGroup: groups.contains(where: scope.matches),
                                 membershipGeneration: membership?.generation,
                                 membershipDenied: denied,
                                 gameUnavailable: unavailableReviewGames.contains(scope))
    }

    func cachedGroupForGameReview(_ item: SavedGameReviewItem) -> GroupSummary? {
        guard item.allowsCachedDisplay, isGameReviewVerified(item.scope) else { return nil }
        return groups.first(where: item.scope.matches)
    }

    func isGameReviewVerified(_ scope: GroupGameJournal.Scope) -> Bool {
        guard let context = gameReviewContext(for: scope), context.isForeground,
              !context.membershipDenied, !context.gameUnavailable,
              permitsGroup(scope.groupScope, namespace: scope.namespace) else { return false }
        return verifiedReviewGames.contains(scope)
    }

    func beginGameReviewRequest(_ scope: GroupGameJournal.Scope) -> UUID {
        let id = UUID()
        reviewRequests[scope] = (id, membershipRevision(scope.groupScope, namespace: scope.namespace))
        return id
    }

    func isCurrentGameReviewRequest(_ id: UUID, scope: GroupGameJournal.Scope, context: GameReviewContext) -> Bool {
        guard let request = reviewRequests[scope], request.id == id, gameReviewContext(for: scope) == context else { return false }
        return request.revision == membershipRevision(scope.groupScope, namespace: scope.namespace)
    }

    func recordGameReviewVerification(_ id: UUID, scope: GroupGameJournal.Scope, context: GameReviewContext) {
        guard context.isForeground, context.hasNetwork, !context.membershipDenied, !context.gameUnavailable,
              isCurrentGameReviewRequest(id, scope: scope, context: context) else { return }
        verifiedReviewGames.insert(scope)
        recordReplayMembershipVerification(scope.groupScope, namespace: scope.namespace)
    }

    private func recordReplayMembershipVerification(_ group: GroupSummary.Scope, namespace: GroupGameJournal.Namespace) {
        reviewMembershipVerifications[.init(namespace: namespace, group: group)] = UUID()
        if !authorizationReadable && !isReviewMembershipDenied(namespace, group: group) {
            onlineVerifiedKeys.insert(GroupMembershipDenialStore.scopeKey(group, in: namespace))
        }
    }

    private func membershipRevision(_ group: GroupSummary.Scope, namespace: GroupGameJournal.Namespace) -> MembershipRevision {
        let key = ReviewMembershipKey(namespace: namespace, group: group)
        return .init(decision: reviewMembership[key]?.generation, verification: reviewMembershipVerifications[key])
    }

    func clearGameReviewVerification(_ scope: GroupGameJournal.Scope) {
        verifiedReviewGames.remove(scope)
        reviewRequests.removeValue(forKey: scope)
    }

    // History already has an independently authorized shared read. Only gate rows with
    // local conflicts, or whose local status cannot safely be established.
    func canShowGameHistorySummary(_ route: GroupGameRoute) -> Bool {
        guard let scope = gameReviewScope(for: route) else { return false }
        return canShowJournalMetadata(scope)
    }

    func canShowJournalMetadata(_ scope: GroupGameJournal.Scope) -> Bool {
        guard let context = gameReviewContext(for: scope), !context.gameUnavailable,
              permitsGroup(scope.groupScope, namespace: scope.namespace) else { return false }
        _ = gameSync.changeID
        do {
            let local = try GroupGameJournal.Game(store: openScoringJournal(), scope: scope).load()
            guard let local, local.needsReview else { return true }
            return isGameReviewVerified(scope) && (hasDiscoveryPath || local.isEligible)
        } catch {
            return false
        }
    }

    func loadGameReviewEntry(_ scope: GroupGameJournal.Scope) throws -> GroupGameJournal.Entry? {
        guard let context = gameReviewContext(for: scope), context.isForeground, !context.membershipDenied,
              !context.gameUnavailable else { return nil }
        return try GroupGameJournal.Game(store: openScoringJournal(), scope: scope).load()
    }

    func readSharedGameForReview(_ scope: GroupGameJournal.Scope) async throws
        -> (game: GroupGameSnapshot, access: GroupRosterAccess) {
        guard let context = gameReviewContext(for: scope), context.isForeground, context.hasNetwork,
              !context.membershipDenied, !context.gameUnavailable else { throw CancellationError() }
        let group = GroupSummary(id: scope.groupID, zoneOwner: scope.zoneOwner, name: "", isOwner: scope.isOwner)
        let store = repository.games(for: group, account: scope.namespace.account)
        return try await GroupGameReviewModel.readAuthorized(
            load: { try await store.loadWithAccess(scope.gameID).game },
            authorize: store.authorize
        )
    }

    func invalidateReviewMembership(_ scope: GroupGameJournal.Scope, reason: String = "Game review confirmed access lost") {
        guard let context = gameReviewContext(for: scope), context.isForeground, context.hasNetwork else { return }
        removeCachedGroup(scope.groupScope, reason: reason)
    }

    func noteGameUnavailableForReview(_ scope: GroupGameJournal.Scope) {
        guard gameReviewContext(for: scope) != nil else { return }
        let inserted = unavailableReviewGames.insert(scope).inserted
        clearGameReviewVerification(scope)
        if inserted {
            groupRecords.gameBecameUnavailable(namespace: scope.namespace, group: scope.groupScope, gameID: scope.gameID)
        }
    }

    func gameResolutionContext(for scope: GroupGameJournal.Scope) -> GameResolutionContext? {
        guard let review = gameReviewContext(for: scope) else { return nil }
        return .init(scope: scope, review: review,
                     verification: membershipRevision(scope.groupScope, namespace: scope.namespace).verification)
    }

    func unavailableGameDiscardEntry(
        _ scope: GroupGameJournal.Scope, reads: GameResolutionReads?, isRequested: @escaping @MainActor () -> Bool
    ) async throws -> GroupGameJournal.Entry? {
        guard let context = gameResolutionContext(for: scope), context.review.gameUnavailable,
              context.review.isForeground, context.review.hasNetwork, !context.review.membershipDenied,
              !gameSync.isRunning(scope) else { return nil }
        let journal = GroupGameJournal.Game(store: try openScoringJournal(), scope: scope)
        guard let entry = try journal.load(), entry.hasWorkToReview,
              try GroupGameReviewInspection(entry: entry).resolution == .discard else {
            return nil
        }
        let reads = reads ?? gameResolutionReads(for: scope)
        return try await withGameResolutionRequest(scope, context: context, isRequested: isRequested, checkJournal: {
            guard try journal.load() == entry, !self.gameSync.isRunning(scope) else { throw GroupGameResolutionError.stale }
        }) { requireCurrent in
            _ = try await reads.authorize()
            try requireCurrent()
            return entry
        }
    }

    func resolveGameReview(
        _ reviewed: GroupGameJournal.Entry, context: GameResolutionContext,
        action: GroupGameReviewInspection.Resolution, reads: GameResolutionReads? = nil,
        isRequested: @escaping @MainActor () -> Bool
    ) async throws -> GroupGameJournal.Entry? {
        let scope = reviewed.scope
        let result: GroupGameJournal.Entry? = try await gameSync.withResolution(scope) {
            guard gameResolutionContext(for: scope) == context, isRequested(), !Task.isCancelled else {
                throw GroupGameResolutionError.stale
            }
            let requiredEvidence: GroupGameReviewInspection.Resolution = action == .recover ? .discard : action
            guard action != .unavailable, try GroupGameReviewInspection(entry: reviewed).resolution == requiredEvidence,
                  !context.review.gameUnavailable || action == .discard else { throw GroupGameResolutionError.ineligible }
            let journal = GroupGameJournal.Game(store: try openScoringJournal(), scope: scope)
            let reads = reads ?? gameResolutionReads(for: scope)
            var expected = reviewed
            return try await withGameResolutionRequest(scope, context: context, isRequested: isRequested, checkJournal: {
                guard try journal.load() == expected else { throw GroupGameResolutionError.stale }
            }) { requireCurrent in
                let access = try await reads.authorize()
                try requireCurrent()
                if action == .discard {
                    try persistGameResolution { try journal.discard(expected) }
                    gameSync.didResolveLocalChanges(scope)
                    return nil
                }
                if action == .recover {
                    let live = try await GroupGameReviewModel.readAuthorized(load: reads.load, authorize: reads.authorize)
                    try requireCurrent()
                    let activated = try persistGameResolution {
                        try journal.recover(expected, onto: live.game, access: live.access)
                    }
                    recordReplayMembershipVerification(scope.groupScope, namespace: scope.namespace)
                    return activated
                }
                guard let head = expected.operations.first else { throw GroupGameResolutionError.ineligible }
                if action == .checkReceipt {
                    guard access.canAdd else { throw GroupGameResolutionError.receiptUnverified }
                    let receipt: GroupGameReceipt?
                    do {
                        receipt = try await reads.receipt(head.request)
                    } catch GroupGameError.invalidRecord {
                        throw GroupGameResolutionError.receiptUnverified
                    } catch GroupGameError.reusedOperation {
                        throw GroupGameResolutionError.receiptUnverified
                    } catch GroupRosterError.notAuthorized {
                        throw GroupGameResolutionError.receiptUnverified
                    }
                    try requireCurrent()
                    guard let receipt else { throw GroupGameResolutionError.receiptMissing }
                    guard let acknowledged = try persistGameResolution({ try journal.acknowledge(receipt, reviewing: expected) }) else {
                        throw GroupGameResolutionError.ineligible
                    }
                    expected = acknowledged
                    gameSync.journalChanged()
                }
                let live = try await GroupGameReviewModel.readAuthorized(load: reads.load, authorize: reads.authorize)
                try requireCurrent()
                let saved = try persistGameResolution {
                    try journal.checkpoint(live.game, access: live.access, operationID: head.request.id, reviewing: expected)
                }
                gameSync.journalChanged()
                if live.game.header.status == .completed { groupRecords.historyDidChange(scope.groupScope) }
                return saved
            }
        }
        if action == .recover {
            gameSync.didResolveLocalChanges(scope)
            requestGameSync()
        }
        return result
    }

    private func gameResolutionReads(for scope: GroupGameJournal.Scope) -> GameResolutionReads {
        let group = GroupSummary(id: scope.groupID, zoneOwner: scope.zoneOwner, name: "", isOwner: scope.isOwner)
        let games = repository.games(for: group, account: scope.namespace.account)
        return .init(authorize: games.authorize, receipt: games.receipt(for:), load: { try await games.load(scope.gameID) })
    }

    private func withGameResolutionRequest<Result>(
        _ scope: GroupGameJournal.Scope, context: GameResolutionContext, isRequested: @escaping @MainActor () -> Bool,
        checkJournal: @escaping @MainActor () throws -> Void, work: (@MainActor () throws -> Void) async throws -> Result
    ) async throws -> Result {
        guard gameResolutionContext(for: scope) == context, context.review.isForeground, context.review.hasNetwork,
              !context.review.membershipDenied, isRequested(), !Task.isCancelled else {
            throw GroupGameResolutionError.stale
        }
        let request = beginGameReviewRequest(scope)
        defer { if reviewRequests[scope]?.id == request { reviewRequests.removeValue(forKey: scope) } }
        func requireCurrent() throws {
            try Task.checkCancellation()
            guard isRequested(), isCurrentGameReviewRequest(request, scope: scope, context: context.review) else {
                throw GroupGameResolutionError.stale
            }
            try checkJournal()
        }
        try requireCurrent()
        do {
            return try await work(requireCurrent)
        } catch {
            try requireCurrent()
            switch error {
            case GroupRosterError.accessLost:
                invalidateReviewMembership(scope, reason: "Score resolution confirmed access lost")
            case GroupGameError.gameDeleted, GroupGameError.gameNotFound:
                noteGameUnavailableForReview(scope)
            case GroupRepositoryError.accountChanged, GroupRepositoryError.unavailable:
                invalidateAccount(cause: .reviewAccountInvalidation)
            case GroupRepositoryError.accountTemporarilyUnavailable:
                prepareForAccountRefresh(cause: .reviewAccountUnavailable)
            default: break
            }
            throw error
        }
    }

    private func persistGameResolution<Result>(_ save: () throws -> Result) throws -> Result {
        do { return try save() }
        catch let error as GroupGameResolutionError { throw error }
        catch GroupGameJournalError.readbackPending { throw GroupGameResolutionError.refreshPending }
        catch GroupGameError.staleGame { throw GroupGameResolutionError.refreshPending }
        catch { throw GroupGameResolutionError.persistence }
    }

    private func isReviewMembershipDenied(_ namespace: GroupGameJournal.Namespace, group: GroupSummary.Scope) -> Bool {
        reviewMembership[.init(namespace: namespace, group: group)]?.denied == true ||
            (account.map(journalNamespace) == namespace && deniedKeys.contains(GroupMembershipDenialStore.scopeKey(group, in: namespace)))
    }

    private var authorizationReadable: Bool { groupCacheWasRead && fileDenials != nil }

    private func permitsGroup(_ scope: GroupSummary.Scope, namespace: GroupGameJournal.Namespace) -> Bool {
        guard account.map(journalNamespace) == namespace, !isReviewMembershipDenied(namespace, group: scope) else { return false }
        return authorizationReadable || (hasDiscoveryPath && scoringAccount == namespace.account &&
            onlineVerifiedKeys.contains(GroupMembershipDenialStore.scopeKey(scope, in: namespace)))
    }

    private func loadDenials(for namespace: GroupGameJournal.Namespace) {
        let key = GroupMembershipDenialStore.namespaceKey(namespace)
        onlineVerifiedKeys.removeAll()
        fileDenials = try? denialStore.load(key)
        deniedKeys = (fileDenials ?? []).union(snapshot.membershipDenials?[key] ?? [])
        for (membership, result) in reviewMembership where membership.namespace == namespace && result.denied {
            deniedKeys.insert(GroupMembershipDenialStore.scopeKey(membership.group, in: namespace))
        }
        let deniedScopes = snapshot.groups.map(\.scope).filter {
            deniedKeys.contains(GroupMembershipDenialStore.scopeKey($0, in: namespace))
        }
        for scope in deniedScopes {
            evictCachedMetadata(for: scope, namespace: namespace, from: &snapshot)
        }
        authorizationIssue = authorizationReadable ? nil : "Saved group authorization could not be read. Connect to verify access."
    }

    private func setReviewMembership(_ namespace: GroupGameJournal.Namespace, group: GroupSummary.Scope, denied: Bool) {
        let key = ReviewMembershipKey(namespace: namespace, group: group)
        guard reviewMembership[key]?.denied != denied else { return }
        reviewMembership[key] = ReviewMembership(denied: denied)
        if denied {
            groupRecords.invalidateMembership(namespace: namespace, group: group)
            verifiedReviewGames = verifiedReviewGames.filter {
                $0.namespace != namespace || ReviewMembershipKey(namespace: namespace, group: $0.groupScope) != key
            }
            reviewRequests = reviewRequests.filter {
                $0.key.namespace != namespace || ReviewMembershipKey(namespace: namespace, group: $0.key.groupScope) != key
            }
        }
        groupCacheGeneration = UUID()
        diagnoseRefresh(.invalidated, cause: denied ? .membershipDenied : .membershipRestored)
    }

    func setGameSyncForeground(_ active: Bool) {
        let changed = active != gameSyncForeground
        if changed { gameReviewForegroundGeneration = UUID() }
        gameSyncForeground = active
        groupRecords.contextDidChange(refresh: changed && active)
        requestGameSync()
    }

    func requestGameSync() {
        guard gameSyncForeground, discoveryPathAvailable == true, scoringAccount != nil,
              !gameSync.automaticReplayPaused else { return }
        gameSync.schedule { [weak self] in
            guard let self, self.gameSyncForeground, self.discoveryPathAvailable == true,
                  let account = self.scoringAccount, !self.gameSync.automaticReplayPaused else { return [] }
            let journal = try self.openScoringJournal()
            var unreadable = 0
            let entries = try journal.entries(in: self.journalNamespace(account), onUnreadableEntry: { unreadable += 1 })
            if unreadable > 0 {
                GroupAccountLaunchDiagnostic.activeTrace?.record("Group sync skipped \(unreadable) unreadable journal row(s) · data kept",
                                                                scoringAccount: account)
            }
            return entries.compactMap { entry in
                guard !entry.operations.isEmpty, !entry.needsReview,
                      self.permitsGroup(entry.scope.groupScope, namespace: entry.scope.namespace) else { return nil }
                return self.gameSyncJob(for: .init(store: journal, scope: entry.scope))
            }
        }
    }

    func gameSyncJob(for journal: GroupGameJournal.Game) -> GroupGameSyncCoordinator.Job {
        let scope = journal.scope
        let session = generation
        let path = discoveryPathGeneration
        let account = scope.namespace.account
        let foreground = gameReviewForegroundGeneration
        let membershipKey = ReviewMembershipKey(namespace: scope.namespace, group: scope.groupScope)
        let membership = reviewMembership[membershipKey]?.generation
        let verification = reviewMembershipVerifications[membershipKey]
        let isCurrent = { [weak self] in
            guard let self else { return false }
            return self.gameSyncForeground && self.generation == session && self.scoringAccount == account &&
                scope.namespace == self.journalNamespace(account) && self.discoveryPathIsCurrent(path)
        }
        // The journal identifies the exact zone. A cache omission cannot stand in for a live membership check.
        let group = GroupSummary(id: scope.groupID, zoneOwner: scope.zoneOwner, name: "", isOwner: scope.isOwner)
        return .init(journal: journal, isCurrent: isCurrent, load: { [self] in
            try await repository.games(for: group, account: account).loadWithAccess(scope.gameID)
        }, receipt: { [self] operation in
            try await repository.games(for: group, account: account).receipt(for: operation)
        }, submit: { [self] operation in
            try await repository.games(for: group, account: account).perform(operation)
        }, noteAccessFailure: { [weak self] error in
            guard let self else { return false }
            switch error {
            case GroupRosterError.accessLost:
                guard !Task.isCancelled, isCurrent(), self.account == account,
                      self.gameReviewForegroundGeneration == foreground,
                      self.reviewMembership[membershipKey]?.generation == membership,
                      self.reviewMembershipVerifications[membershipKey] == verification else { return false }
                self.invalidateReviewMembership(scope, reason: "Score replay confirmed access lost")
            case GroupGameError.gameDeleted, GroupGameError.gameNotFound:
                self.noteGameUnavailableForReview(scope)
            default: break
            }
            return true
        }, scopeAllowed: { [weak self] in
            self?.permitsGroup(scope.groupScope, namespace: scope.namespace) == true
        }, didCheckpoint: { [weak self] snapshot in
            guard snapshot.header.status == .completed else { return }
            self?.groupRecords.historyDidChange(scope.groupScope)
        })
    }

    func savedGames() throws -> SavedGames {
        let trace = GroupAccountLaunchDiagnostic.activeTrace
        guard let scoringAccount else {
            trace?.record("Resume journal scan skipped · scoring identity unresolved")
            return SavedGames()
        }
        var listing = SavedGames()
        let entries: [GroupGameJournal.Entry]
        do {
            entries = try openScoringJournal().entries(in: journalNamespace(scoringAccount), onUnreadableEntry: {
                listing.hasUnreadableData = true
            })
        } catch {
            trace?.record("Resume journal scan failed · local store open, fetch, or decode error", scoringAccount: scoringAccount)
            throw error
        }
        if let trace {
            let matching = entries.filter { trace.isTarget($0.scope.groupID) }.count
            let targetRows = trace.knowsTarget ? "\(matching) for the test group" : "test group not identified yet"
            trace.record("Resume journal scan · \(entries.count) row(s) for verified account · \(targetRows) · memory \(GroupAccountLaunchDiagnostic.groupSummary(groups))",
                         scoringAccount: scoringAccount)
        }
        for entry in entries.sorted(by: {
            ($0.operations.last?.createdAt ?? $0.confirmed.header.updatedAt ?? .distantPast) >
                ($1.operations.last?.createdAt ?? $1.confirmed.header.updatedAt ?? .distantPast)
        }) {
            if entry.hasWorkToReview {
                do {
                    _ = try GroupGameReviewInspection(entry: entry)
                    listing.review.append(SavedGameReviewItem(scope: entry.scope, allowsCachedDisplay: entry.isEligible,
                                                             gameDate: entry.confirmed.header.createdAt))
                    trace?.recordJournal(entry, outcome: "included in review results")
                } catch {
                    listing.hasUnreadableData = true
                }
                continue
            }
            guard entry.canResume, !entry.needsReview else {
                trace?.recordJournal(entry, outcome: entry.isEligible ? "excluded · confirmed game is not in progress and queue is empty" : "excluded · saved eligibility is false")
                continue
            }
            guard let group = groups.first(where: entry.scope.matches) else {
                if let trace {
                    let sameGroup = groups.filter { $0.id == entry.scope.groupID }
                    let reason = if sameGroup.isEmpty {
                        "group absent from memory"
                    } else if !sameGroup.contains(where: { $0.zoneOwner == entry.scope.zoneOwner }) {
                        "cached zone owner differs"
                    } else {
                        "cached owner/member role differs"
                    }
                    trace.recordJournal(entry, outcome: "excluded · \(reason)")
                }
                continue
            }
            guard let game = try? entry.scorecard() else {
                trace?.recordJournal(entry, outcome: "excluded · local scorecard projection failed")
                continue
            }
            trace?.recordJournal(entry, outcome: "included in resume results")
            listing.resumable.append(.init(route: GroupGameRoute(group: group, gameID: entry.scope.gameID),
                                            header: game.header, syncStatus: gameSync.status(for: entry)))
        }
        return listing
    }

    #if DEBUG
    func diagnosticDiskCacheSummary() -> String {
        guard let scoringAccount else { return "Scoring identity unresolved" }
        guard let cache else { return "Cache unavailable" }
        guard let persisted = try? cache.load(account: scoringAccount) else { return "Cache read failed" }
        return GroupAccountLaunchDiagnostic.groupSummary(persisted.groups)
    }
    #endif

    private func openScoringJournal() throws -> GroupGameJournal {
        if let scoringJournal { return scoringJournal }
        if let journalURL {
            try FileManager.default.createDirectory(at: journalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        let opened = try GroupGameJournal(url: journalURL)
        scoringJournal = opened
        return opened
    }

    private func journalNamespace(_ account: String) -> GroupGameJournal.Namespace {
        .init(account: account, container: containerIdentifier, environment: environment.rawValue)
    }

    func withSharedGroup<Result>(
        _ group: GroupSummary, session: UUID? = nil, gameID: UUID? = nil,
        isCurrent: () -> Bool = { true }, operation: (GroupRepository, String) async throws -> Result
    ) async throws -> Result {
        if let session, session != generation { throw GroupRepositoryError.accountChanged }
        try Task.checkCancellation()
        guard containsGroup(group) else {
            GroupAccountLaunchDiagnostic.activeTrace?.record("Shared group session rejected · group scope missing from memory")
            throw GroupRepositoryError.groupScopeUnavailable
        }
        let path = discoveryPathGeneration
        let started = generation
        return try await withRosterSession(for: group, operation: { account in
            do {
                let result = try await operation(self.repository, account)
                try await self.repository.verifyAccount(account)
                return result
            } catch let error as GroupGameError where error == .gameNotFound || error == .gameDeleted {
                // An interrupted lookup cannot make the local scorecard ineligible.
                guard self.generation == started, self.discoveryPathIsCurrent(path), !Task.isCancelled else {
                    throw GroupRepositoryError.groupScopeUnavailable
                }
                if let gameID, self.scoringAccount == account {
                    self.noteGameUnavailableForReview(.init(namespace: self.journalNamespace(account),
                                                            route: .init(group: group, gameID: gameID)))
                }
                throw error
            } catch where Self.isAccessLoss(error) {
                // A missing game or child record alone does not establish loss of membership.
                _ = try await self.repository.roster(for: group, account: account).authorize()
                throw error
            }
        }, isCurrent: { isCurrent() && !Task.isCancelled }) { _ in }
    }

    private func saveRoster(_ players: [CachedGroupRoster.Player], for group: GroupSummary) {
        var rosters = snapshot.groupRosters ?? [:]
        let sorted = players.sorted {
            let order = $0.displayName.localizedStandardCompare($1.displayName)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
        rosters[group.id] = CachedGroupRoster(zoneOwner: group.zoneOwner, players: sorted)
        snapshot.groupRosters = rosters
        saveCache()
    }

    @discardableResult
    func keepMemberNameDraft(_ draft: String?, in group: GroupSummary, account editorAccount: String) -> Bool {
        guard account == editorAccount, containsGroup(group) else { return false }
        var drafts = snapshot.memberNameDrafts ?? [:]
        drafts[group.id] = draft
        snapshot.memberNameDrafts = drafts.isEmpty ? nil : drafts
        return saveCache()
    }

    func saveMyDisplayName(_ name: String, in group: GroupSummary, account editorAccount: String) async -> Bool {
        guard account == editorAccount, containsGroup(group) else {
            actionIssue = GroupRepositoryError.accountChanged.localizedDescription
            return false
        }
        return await perform(group: group, failureMessage: "Couldn’t save your display name.") { account in
            guard account == editorAccount else { throw GroupRepositoryError.accountChanged }
            try await self.repository.saveMyDisplayName(name, in: group, account: account)
            return { self.keepMemberNameDraft(nil, in: group, account: account) }
        }
    }

    func changeMembership(_ change: GroupMembershipChange, group: GroupSummary) async -> Bool {
        await changeMembership(change, group: group, verifyAccount: repository.verifyAccount) { account in
            try await self.repository.changeMembership(change, group: group, account: account)
        }
    }

    func changeMembership(
        _ change: GroupMembershipChange, group: GroupSummary,
        verifyAccount: @escaping (String) async throws -> Void, mutate: (String) async throws -> Void
    ) async -> Bool {
        let failureMessage = switch change {
        case .approve: "Couldn’t approve the request."
        default: "Couldn’t update membership."
        }
        return await perform(group: group, failureMessage: failureMessage, verifyAccount: verifyAccount) { account in
            try await mutate(account)
            return {}
        }
    }

    func remove(_ group: GroupSummary) async {
        await remove(group, verifyAccount: repository.verifyAccount) { account in
            if group.isOwner {
                try await self.repository.delete(group, account: account)
            } else {
                try await self.repository.leave(group, account: account)
            }
        }
    }

    func remove(
        _ group: GroupSummary, verifyAccount: @escaping (String) async throws -> Void, mutate: (String) async throws -> Void
    ) async {
        let success = await perform(group: group, verifyAccount: verifyAccount) { account in
            try await mutate(account)
            return {
                self.removeCachedGroup(group.scope, reason: "Explicit leave or delete succeeded")
            }
        }
        if success { await refresh(trigger: .afterRemoval) }
    }

    func requestAccess(to url: URL) async -> Bool {
        if let account, isPending(url) {
            // A repeated paste does not send the owner another request.
            return await perform { current in
                guard account == current else { throw GroupRepositoryError.accountChanged }
                return {}
            }
        }
        return await perform { account in
            try await self.repository.requestAccess(to: url, account: account)
            return {
                self.rememberLink(url)
                self.saveCache()
            }
        }
    }

    func invitationState(for url: URL) -> PendingInvitationState {
        invitationStates[Self.invitationKey(url)] ?? .waiting
    }

    func willVerifyInvitation(_ url: URL) {
        invitationStates[Self.invitationKey(url)] = .waiting
    }

    func isPending(_ url: URL) -> Bool {
        let key = Self.invitationKey(url)
        return snapshot.pendingLinks.contains { Self.invitationKey($0) == key }
    }

    var hasPollableInvitations: Bool {
        snapshot.pendingLinks.contains {
            let state = invitationState(for: $0)
            return state != .needsVerification && state != .unavailable
        }
    }

    private func resolveInvitations(
        account: String, generation started: UUID, resolve: (URL, String) async throws -> UUID
    ) async throws -> [String: UUID] {
        var resolved: [String: UUID] = [:]
        var nativeKey: String?
        if let metadata = nativeInvitation {
            do {
                guard let url = metadata.share.url.flatMap({ Self.invitationURL(from: $0.absoluteString) }) else {
                    throw GroupRepositoryError.invalidLink
                }
                let current = try await repository.resolveNativeInvitation(metadata)
                guard generation == started, !Task.isCancelled, nativeInvitation === metadata else { return [:] }
                nativeKey = Self.invitationKey(url)
                rememberLink(url)
                saveCache()
                let id = try await repository.accept(current, account: account)
                guard generation == started else { return [:] }
                let key = Self.invitationKey(url)
                resolved[key] = id
                invitationStates[key] = .joining
                if nativeInvitation === metadata { nativeInvitation = nil }
                invitationIssue = nil
            } catch {
                guard generation == started, !Task.isCancelled, nativeInvitation === metadata else { return [:] }
                if Self.isAccountLoss(error) { throw error }
                if let nativeKey {
                    noteInvitationFailure(error, for: nativeKey)
                    if nativeInvitation === metadata { nativeInvitation = nil }
                } else {
                    invitationIssue = "Couldn’t finish joining. Refresh Groups or reopen the original invitation."
                }
            }
        }

        for url in snapshot.pendingLinks {
            let key = Self.invitationKey(url)
            guard key != nativeKey, (retryInvitationAfter[key] ?? .distantPast) <= .now else { continue }
            guard generation == started, !Task.isCancelled else { return resolved }
            // If verification or a new link is needed, wait for the person to act.
            let state = invitationState(for: url)
            guard state != .needsVerification && state != .unavailable else { continue }
            do {
                let id = try await resolve(url, account)
                guard generation == started else { return [:] }
                resolved[key] = id
                invitationStates[key] = .joining
            } catch {
                guard generation == started else { return [:] }
                if Self.isAccountLoss(error) { throw error }
                noteInvitationFailure(error, for: key)
            }
        }
        return resolved
    }

    private func noteInvitationFailure(_ error: Error, for key: String) {
        let cloud = error as? CKError
        if let delay = cloud?.retryAfterSeconds, delay > 0 {
            retryInvitationAfter[key] = Date.now.addingTimeInterval(delay)
        }
        invitationStates[key] = switch (error as? GroupRepositoryError, cloud?.code) {
        case (_, .participantMayNeedVerification): .needsVerification
        case (.invalidLink, _): .unavailable
        case (.approvalRequired, _), (_, .permissionFailure), (_, .unknownItem): .waiting
        default: .retrying
        }
    }

    func forgetLink(_ url: URL) {
        guard !isRefreshing, !isWorking else { return }
        removePendingLink(Self.invitationKey(url))
        saveCache()
    }

    private func rememberLink(_ url: URL) {
        if !isPending(url) {
            invitationStates[Self.invitationKey(url)] = .waiting
            snapshot.pendingLinks.append(url)
        }
    }

    private func removePendingLink(_ key: String) {
        snapshot.pendingLinks.removeAll { Self.invitationKey($0) == key }
        invitationStates[key] = nil
        retryInvitationAfter[key] = nil
    }

    private func perform(
        group: GroupSummary? = nil,
        failureMessage: String? = nil,
        verifyAccount: ((String) async throws -> Void)? = nil,
        _ operation: (String) async throws -> (() -> Void)
    ) async -> Bool {
        guard !isWorking, !isRefreshing else { return false }
        guard let account else {
            actionIssue = "Connect to iCloud and refresh Groups first."
            return false
        }
        if let group, !containsGroup(group) {
            actionIssue = GroupRepositoryError.groupScopeUnavailable.localizedDescription
            return false
        }
        let started = generation
        let path = discoveryPathGeneration
        let namespace = journalNamespace(account)
        let revision = group.map { membershipRevision($0.scope, namespace: namespace) }
        isWorking = true
        defer { finishMutation(started: started) }
        do {
            if let verifyAccount { try await verifyAccount(account) }
            else { try await repository.verifyAccount(account) }
            let commit = try await operation(account)
            guard generation == started else { return false }
            // Server-confirmed operations may be followed immediately by loss of connectivity.
            // Their effects only apply to the snapshot for the account that started the operation.
            commit()
            return true
        } catch {
            guard generation == started else { return false }
            if Self.isAccountLoss(error) { invalidateAccount() }
            if let group, (error as? GroupRosterError) == .accessLost, !Task.isCancelled,
               discoveryPathIsCurrent(path), membershipRevision(group.scope, namespace: namespace) == revision {
                removeCachedGroup(group.scope, reason: "Management preflight confirmed access lost")
            }
            let reason = Self.message(for: error)
            actionIssue = failureMessage.map { "\($0) \(reason)" } ?? reason
            return false
        }
    }

    private func finishMutation(started: UUID) {
        guard generation == started else { return }
        isWorking = false
        if nativeRefreshQueued || discoveryRefreshQueued { Task { await refresh(trigger: .afterMutation) } }
    }

    private func upsert(_ group: GroupSummary) {
        groupCacheGeneration = UUID()
        diagnoseRefresh(.invalidated, cause: .groupUpserted)
        snapshot.groups.removeAll { $0.id == group.id }
        snapshot.groups.append(group)
        snapshot.groups.sort {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
        saveCache()
    }

    private func removeCachedGroup(_ scope: GroupSummary.Scope, reason: String, save: Bool = true) {
        guard let account else { return }
        let namespace = journalNamespace(account)
        let denied = GroupMembershipDenialStore.scopeKey(scope, in: namespace)
        deniedKeys.insert(denied)
        onlineVerifiedKeys.remove(denied)
        setReviewMembership(namespace, group: scope, denied: true)
        groupCacheGeneration = UUID()
        diagnoseRefresh(.invalidated, cause: .groupRemoved)
        _ = writeDenialFile(deniedKeys, namespace: GroupMembershipDenialStore.namespaceKey(namespace))
        let trace = GroupAccountLaunchDiagnostic.activeTrace
        trace?.record("Group cache removal started · \(reason) · memory \(GroupAccountLaunchDiagnostic.groupSummary(groups))")
        evictCachedMetadata(for: scope, namespace: namespace, from: &snapshot)
        snapshot.groups.removeAll { GroupMembershipDenialStore.scopeKey($0.scope, in: namespace) == denied }
        if !snapshot.groups.contains(where: { $0.id == scope.id }) {
            rosterRequests[scope.id] = nil
            rosterWrites[scope.id] = nil
        }
        if save { saveCache(retryDenials: false) }
    }

    private func evictCachedMetadata(for scope: GroupSummary.Scope, namespace: GroupGameJournal.Namespace,
                                     from snapshot: inout GroupCacheSnapshot) {
        // Legacy details have no zone identity. Legacy rosters have an owner but no database identity.
        snapshot.groupDetails?.removeValue(forKey: scope.id)
        if let roster = snapshot.groupRosters?[scope.id] {
            let rosterScope = GroupSummary.Scope(id: scope.id, zoneOwner: roster.zoneOwner, isOwner: scope.isOwner)
            if GroupMembershipDenialStore.canonicalScope(rosterScope, in: namespace) ==
                GroupMembershipDenialStore.canonicalScope(scope, in: namespace) {
                snapshot.groupRosters?.removeValue(forKey: scope.id)
            }
        }
    }

    private func writeDenialFile(_ keys: Set<String>, namespace: String) -> Bool {
        // An unreadable file may contain other scopes. Never overwrite it with a partial set.
        guard fileDenials != nil else { return false }
        if fileDenials == keys { return true }
        do {
            try denialStore.save(namespace, keys)
            fileDenials = keys
            authorizationIssue = authorizationReadable ? nil : "Saved group authorization could not be read. Connect to verify access."
            return true
        } catch {
            authorizationIssue = "Group authorization could not be saved. Refresh Groups to try again."
            return false
        }
    }

    private func cacheSnapshot(_ snapshot: GroupCacheSnapshot, marking keys: Set<String>, namespace: String) -> GroupCacheSnapshot {
        var result = snapshot
        var markers = result.membershipDenials ?? [:]
        markers[namespace] = keys.isEmpty ? nil : keys
        result.membershipDenials = markers.isEmpty ? nil : markers
        return result
    }

    private func restoreMembership(_ group: GroupSummary, namespace: GroupGameJournal.Namespace) -> Bool {
        guard authorizationReadable else { return false }
        let namespaceKey = GroupMembershipDenialStore.namespaceKey(namespace)
        let key = GroupMembershipDenialStore.scopeKey(group.scope, in: namespace)
        // Ensure a cache-only marker also survives interruption after the cache transaction.
        guard writeDenialFile(deniedKeys, namespace: namespaceKey) else { return false }
        let remaining = deniedKeys.subtracting([key])
        var replacement = cacheSnapshot(snapshot, marking: remaining, namespace: namespaceKey)
        evictCachedMetadata(for: group.scope, namespace: namespace, from: &replacement)
        replacement.groups.removeAll { GroupMembershipDenialStore.scopeKey($0.scope, in: namespace) == key }
        replacement.groups.append(group)
        guard writeCache(replacement, account: namespace.account) else {
            authorizationIssue = "Verified group access could not be saved. Refresh Groups to try again."
            return false
        }
        guard writeDenialFile(remaining, namespace: namespaceKey) else { return false }
        deniedKeys = remaining
        snapshot = replacement
        setReviewMembership(namespace, group: group.scope, denied: false)
        recordReplayMembershipVerification(group.scope, namespace: namespace)
        return true
    }

    func invalidateAccount(cause: GroupRefreshDiagnostics.Cause = .accountInvalidation) {
        let trace = GroupAccountLaunchDiagnostic.activeTrace
        trace?.record("Account invalidated · memory cleared from \(GroupAccountLaunchDiagnostic.groupSummary(groups)) to 0 groups · this action did not write the disk cache")
        trace?.forgetTargetContext()
        generation = UUID()
        account = nil
        scoringAccount = nil
        groupRecords.invalidateAccount()
        snapshot = GroupCacheSnapshot()
        groupCacheWasRead = false
        deniedKeys.removeAll()
        fileDenials = nil
        onlineVerifiedKeys.removeAll()
        authorizationIssue = nil
        rosterRequests.removeAll()
        rosterWrites.removeAll()
        isStale = false
        isRefreshing = false
        isWorking = false
        refreshIssue = nil
        cacheIssue = nil
        actionIssue = nil
        nativeInvitation = nil
        nativeRefreshQueued = false
        invitationIssue = nil
        invitationStates = [:]
        retryInvitationAfter = [:]
        diagnoseRefresh(.invalidated, cause: cause)
    }

    @discardableResult
    private func saveCache(retryDenials: Bool = true) -> Bool {
        guard let account else { return false }
        let namespace = GroupMembershipDenialStore.namespaceKey(journalNamespace(account))
        if retryDenials { _ = writeDenialFile(deniedKeys, namespace: namespace) }
        snapshot = cacheSnapshot(snapshot, marking: deniedKeys, namespace: namespace)
        return writeCache(snapshot, account: account)
    }

    private func writeCache(_ replacement: GroupCacheSnapshot, account: String) -> Bool {
        guard let cache, groupCacheWasRead else {
            cacheIssue = "Groups could not open its local cache."
            return false
        }
        do {
            try persistCache(cache, replacement, account)
            cacheIssue = nil
            return true
        } catch {
            cacheIssue = "Groups could not save its local cache."
            return false
        }
    }

    static func invitationURL(from input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: text),
              components.scheme == "https", components.user == nil, components.password == nil,
              components.port == nil,
              ["www.icloud.com", "icloud.com", "www.icloud.com.cn", "icloud.com.cn"].contains(components.host ?? ""),
              components.path.hasPrefix("/share/"), components.path.count > "/share/".count else { return nil }
        return components.url
    }

    private static func invitationKey(_ url: URL) -> String {
        let host = url.host()?.lowercased() ?? ""
        return (host.hasPrefix("www.") ? String(host.dropFirst(4)) : host) + url.path()
    }

    private static func uniqueInvitationLinks(_ urls: [URL]) -> [URL] {
        var seen: Set<String> = []
        return urls.filter {
            invitationURL(from: $0.absoluteString) != nil && seen.insert(invitationKey($0)).inserted
        }
    }

    static func isAccessLoss(_ error: Error) -> Bool {
        guard let error = error as? CKError else { return false }
        return [.zoneNotFound, .unknownItem, .permissionFailure, .participantMayNeedVerification].contains(error.code)
    }

    private static func isAccountLoss(_ error: Error) -> Bool {
        // Only an explicit account status or verified identity change confirms account loss.
        // A CloudKit request can fail authentication while the account is temporarily unavailable.
        guard let error = error as? GroupRepositoryError else { return false }
        return [.accountChanged, .unavailable].contains(error)
    }

    static func message(for error: Error) -> String {
        guard let error = error as? CKError else { return error.localizedDescription }
        switch error.code {
        case .serverRecordChanged: return "This group changed on another device. Refresh and try again."
        case .networkUnavailable, .networkFailure, .serviceUnavailable:
            return "Couldn’t reach iCloud. Check your connection and try again."
        case .notAuthenticated:
            return "Couldn’t verify iCloud right now. Connect and refresh to try again."
        default: return "\(error.localizedDescription) (CloudKit \(error.code.rawValue))"
        }
    }
}

extension GroupsModel {
    func exportData() async throws -> AppDataExport.Groups {
        guard let namespace = recordsNamespace else { return .unavailable }
        let session = accountGeneration
        let account = namespace.account
        func verifySession() throws {
            try Task.checkCancellation()
            guard session == accountGeneration, recordsNamespace == namespace else {
                throw GroupRepositoryError.accountChanged
            }
        }

        let discovery: GroupDiscoveryResult
        do {
            try await repository.verifyAccount(account)
            discovery = try await repository.discoverGroups()
        } catch GroupRepositoryError.accountChanged {
            throw GroupRepositoryError.accountChanged
        } catch {
            try verifySession()
            return .unavailable
        }
        try verifySession()

        var result = AppDataExport.Groups()
        var omissions = AppDataExport.Groups.Omission.discovery(discovery)
        var journalFailed = false
        let byID = Dictionary(grouping: discovery.groups, by: \.id)
        let entries: [GroupGameJournal.Entry]
        do {
            entries = try openScoringJournal().entries(in: namespace) { journalFailed = true }
        } catch {
            entries = []
            journalFailed = true
        }

        var loaded: [(GroupSummary, AppDataExport.SharedGroup)] = []
        for group in discovery.groups {
            try verifySession()
            guard byID[group.id]?.count == 1 else {
                omissions.insert(.duplicateGroup)
                continue
            }
            guard permitsGroup(group.scope, namespace: namespace) else {
                omissions.insert(.membership)
                continue
            }
            do {
                let details = try await repository.details(for: group, account: account)
                let names = await repository.loadMemberDisplayNames(in: details, account: account)
                if names.memberNamesUnavailable { omissions.insert(.memberNames) }
                let memberNames: [AppDataExport.SharedGroup.MemberName] = ([details.share.owner] + details.members)
                    .compactMap { member in
                        guard let name = names.memberDisplayNames[member.participantID] else { return nil }
                        return .init(name: name, role: member.role == .owner ? "Owner" : "Member",
                                     isYou: details.isCurrentUser(member))
                    }
                let contents = try await repository.roster(for: group, account: account).contents()
                let store = repository.games(for: group, account: account)
                let headers = try await repository.gameHistory(for: group, account: account)
                var games: [AppDataExport.SharedGame] = []
                for header in headers {
                    try verifySession()
                    do {
                        let game = try await store.loadWithAccess(header.id)
                        games.append(.init(game.game, access: game.access))
                    } catch {
                        // This game's history is unavailable. The group's final authorization
                        // check still applies to every record that could be read.
                        guard let omission = AppDataExport.Groups.Omission.game(error) else { throw error }
                        try verifySession()
                        omissions.insert(omission)
                    }
                }
                let gameIDs = Set(games.map(\.id))
                let pending = entries.filter { $0.isEligible && $0.scope.matches(group) && gameIDs.contains($0.scope.gameID) }
                    .sorted { $0.scope.gameID.uuidString < $1.scope.gameID.uuidString }
                    .flatMap { entry in
                        entry.operations.sorted { $0.sequence < $1.sequence }.compactMap {
                            AppDataExport.PendingChange(gameID: entry.scope.gameID, operation: $0)
                        }
                    }
                let roster = contents.players.map {
                    AppDataExport.Player(id: $0.id, name: $0.displayName, createdAt: nil, retiredAt: $0.retiredAt)
                }
                loaded.append((group, .init(scope: group.scope, id: group.id, name: details.group.name,
                                            yourRole: contents.access.role.rawValue, roster: roster, games: games,
                                            pendingLocalChanges: pending, memberDisplayNames: memberNames)))
            } catch GroupRepositoryError.accountChanged {
                throw GroupRepositoryError.accountChanged
            } catch {
                try verifySession()
                if (error as? GroupRosterError) == .accessLost || Self.isAccessLoss(error) {
                    omissions.insert(.membership)
                } else if (error as? GroupRosterError) == .reservationMismatch {
                    omissions.insert(.inconsistentRoster)
                } else {
                    omissions.insert(.groupRecords)
                }
            }
        }

        // Recheck groups after loading all records. A failed check must not fall back to cached access.
        for (group, record) in loaded {
            try verifySession()
            do {
                _ = try await repository.roster(for: group, account: account).authorize()
                if permitsGroup(group.scope, namespace: namespace) { result.confirmed.append(record) }
                else { omissions.insert(.membership) }
            } catch GroupRepositoryError.accountChanged {
                throw GroupRepositoryError.accountChanged
            } catch {
                try verifySession()
                omissions.insert(.membership)
            }
        }
        do {
            try await repository.verifyAccount(account)
        } catch GroupRepositoryError.accountChanged {
            throw GroupRepositoryError.accountChanged
        } catch {
            try verifySession()
            return .unavailable
        }
        try verifySession()
        let permitted = Set(loaded.map(\.0).filter { permitsGroup($0.scope, namespace: namespace) }.map(\.id))
        let count = result.confirmed.count
        result.confirmed.removeAll { !permitted.contains($0.id) }
        if result.confirmed.count != count { omissions.insert(.membership) }
        result.isIncomplete = !omissions.isEmpty || journalFailed
        result.notices = AppDataExport.Groups.Omission.allCases.filter { omissions.contains($0) }.map(\.notice)
        if journalFailed { result.notices.append("Some pending changes on this device could not be read.") }
        if result.confirmed.contains(where: { !$0.pendingLocalChanges.isEmpty }) {
            result.notices.append("Pending group changes are listed separately from confirmed scores.")
        }
        return result
    }

    func recheckExportAccess(_ scopes: Set<GroupSummary.Scope>, session: UUID) async throws {
        guard !scopes.isEmpty else { return }
        guard session == accountGeneration, let namespace = recordsNamespace else {
            throw GroupRepositoryError.accountChanged
        }
        try await repository.verifyAccount(namespace.account)
        let current = try await repository.discoverGroups().groups
        for scope in scopes {
            try Task.checkCancellation()
            guard let group = current.first(where: { $0.scope == scope }),
                  permitsGroup(scope, namespace: namespace) else {
                throw GroupRepositoryError.groupScopeUnavailable
            }
            _ = try await repository.roster(for: group, account: namespace.account).authorize()
        }
        try await repository.verifyAccount(namespace.account)
        guard session == accountGeneration, recordsNamespace == namespace,
              scopes.allSatisfy({ permitsGroup($0, namespace: namespace) }) else {
            throw GroupRepositoryError.accountChanged
        }
    }
}
