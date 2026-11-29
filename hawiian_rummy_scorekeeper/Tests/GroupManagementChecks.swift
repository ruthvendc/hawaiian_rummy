import CloudKit
import Foundation

extension GroupsFoundationChecks {
    static func groupManagementChecks(directory: URL) async throws {
        try await creationChecks(directory: directory)
        try await creationContextChecks(directory: directory)
        try await refreshDiagnosticChecks(directory: directory)
        try await groupDiscoveryChecks(directory: directory)
        try await groupNetworkPathChecks(directory: directory)
    }

    private static func creationChecks(directory: URL) async throws {
        let cloud = GroupManagementCloud()
        let existing = GroupSummary(id: UUID(), zoneOwner: "existing-owner", name: "Existing group", isOwner: false)
        cloud.discovery = .init(groups: [existing], unresolvedRootCount: 1)
        let groups = groupManagementModel(cloud, directory: directory, database: "create")
        groups.updateDiscoveryPath(available: true)
        await groups.refresh(trigger: .groupsScreen)
        try check(groups.isStale, "Existing group discovery is incomplete")

        let context = groups.groupCreationContext
        try check(groups.groupCreationIssue(for: context) == nil, "Partial discovery does not block Create Group")
        // Presenting and cancelling only reads this context. No transport call is needed.
        try check(cloud.accountChecks == 2 && cloud.writes == 0, "Capturing and reading the form context performs no writes")
        try await expectCreationIssue(.identityUnavailable) {
            try await submitGroup(groups, cloud: cloud, context: nil)
        }

        let scope = try require(groups.gameReviewScope(for: .init(group: existing, gameID: UUID())), "Scope for review isolation")
        try check(!groups.isGameReviewVerified(scope), "The session has no game review verification")
        do {
            _ = try await groups.loadRoster(for: existing) { _ in throw GroupRosterError.accessLost }
        } catch GroupRosterError.accessLost {}
        try check(!groups.containsGroup(existing) && groups.groupCreationIssue(for: context) == nil,
                  "Loss of access to an unrelated group does not block group creation")

        let requestID = UUID()
        cloud.loseCreateResponse = true
        do {
            try await submitGroup(groups, cloud: cloud, context: context, id: requestID)
            throw ManagementFailure("Expected ambiguous creation response")
        } catch let error as CKError where error.code == .networkFailure {}
        try check(cloud.writes == 1 && groups.groups.isEmpty, "A lost response leaves a committed fake group awaiting retry")
        try await submitGroup(groups, cloud: cloud, context: context, id: requestID)
        try check(cloud.requests == [requestID, requestID] && cloud.writes == 1 && groups.groups.map(\.id) == [requestID] &&
                  groups.groups.first?.name == "New group",
                  "Retry reuses the creation UUID and discovers the sole committed group")
    }

    private static func creationContextChecks(directory: URL) async throws {
        let cloud = GroupManagementCloud()
        let groups = groupManagementModel(cloud, directory: directory, database: "create-context")
        groups.updateDiscoveryPath(available: false)
        await groups.refresh(trigger: .groupsScreen)
        let offline = groups.groupCreationContext
        try check(offline != nil && groups.groupCreationIssue(for: offline) == .connectionRequired,
                  "Verified offline identity still requires a usable path")
        try await expectCreationIssue(.connectionRequired) {
            try await submitGroup(groups, cloud: cloud, context: offline)
        }
        groups.updateDiscoveryPath(available: true)
        await groups.refresh(trigger: .networkPath)

        let oldForm = groups.groupCreationContext
        groups.prepareForAccountRefresh()
        cloud.account = "updated-account"
        await groups.refresh(trigger: .accountNotification)
        try await expectCreationIssue(.contextChanged) {
            try await submitGroup(groups, cloud: cloud, context: oldForm)
        }
        try check(cloud.writes == 0 && cloud.requests.isEmpty, "An old form cannot submit after the account changes")

        let current = groups.groupCreationContext
        var rejectedDuringRefresh = false
        cloud.beforeDiscovery = {
            try await expectCreationIssue(.refreshing) {
                try await submitGroup(groups, cloud: cloud, context: current)
            }
            rejectedDuringRefresh = true
        }
        await groups.refresh(trigger: .refreshButton)
        try check(rejectedDuringRefresh && cloud.requests.isEmpty &&
                  GroupsModel.GroupCreationIssue.refreshing.errorDescription?.contains("try again") == true,
                  "A refresh race returns actionable feedback before group creation starts")

        try await expectCreationIssue(.contextChanged) {
            try await groups.create("New group", displayName: "", id: UUID(), context: current, verifyAccount: { _ in
                groups.prepareForAccountRefresh()
                cloud.account = "third-account"
                await groups.refresh(trigger: .accountNotification)
            }, save: cloud.save)
        }
        try check(cloud.requests.isEmpty && !groups.isWorking, "An account change during live verification prevents all writes")

        let third = groups.groupCreationContext
        try await expectCreationIssue(.connectionRequired) {
            try await groups.create("New group", displayName: "", id: UUID(), context: third, verifyAccount: { _ in
                groups.updateDiscoveryPath(available: false)
                groups.updateDiscoveryPath(available: true)
            }, save: cloud.save)
        }
        try check(cloud.requests.isEmpty, "A disconnect and reconnect during verification invalidates the old attempt")

        try await expectCreationIssue(.contextChanged) {
            try await groups.create("New group", displayName: "", id: UUID(), context: third, verifyAccount: cloud.verify,
                                    save: { name, display, id, account, authorize in
                groups.prepareForAccountRefresh()
                await groups.refresh(trigger: .accountNotification)
                return try await cloud.save(name, display, id, account, authorize)
            })
        }
        try check(cloud.writes == 0, "Rechecking the form's session at the write boundary blocks a same-account reset")
    }

    private static func refreshDiagnosticChecks(directory: URL) async throws {
        var time = ContinuousClock.now
        let trace = GroupRefreshDiagnostics(now: { time })
        let cloud = GroupManagementCloud()
        let privateName = "Private group name"
        let privateID = UUID()
        let group = GroupSummary(id: privateID, zoneOwner: cloud.account, name: privateName, isOwner: true)
        cloud.discovery = .init(groups: [group])
        let groups = groupManagementModel(cloud, directory: directory, database: "refresh-trace", trace: trace)
        groups.updateDiscoveryPath(available: true)
        await groups.refresh(trigger: .groupsScreen)
        try check(trace.export.contains("reason=completeDiscovery"), "A complete Groups discovery is traced")
        let duplicate = GroupSummary(id: UUID(), zoneOwner: "other-owner", name: "Duplicate group", isOwner: false)
        cloud.discovery = .init(groups: [duplicate, duplicate], unresolvedRootCount: 2)
        cloud.membershipError = CKError(.participantMayNeedVerification)
        cloud.beforeDiscovery = {
            time = time.advanced(by: .milliseconds(17))
            groups.updateDiscoveryPath(available: true)
            groups.updateDiscoveryPath(available: true)
            await groups.refresh(trigger: .refreshButton)
        }
        await groups.refresh(trigger: .foreground)
        try check(cloud.discoveryReads == 3 && groups.groups == [group] && groups.isStale,
                  "Tracing preserves the interrupted pass, one queued pass, and cached group")
        try check(trace.export.contains("+17ms") && trace.export.contains("elapsed=17ms") &&
                  trace.export.contains("queued") && trace.export.contains("coalesced") &&
                  trace.export.contains("reason=pathEquivalenceUncertain") && trace.export.contains("trigger=queuedNetwork") &&
                  trace.export.contains("dropped") && trace.export.contains("trigger=refreshButton") &&
                  trace.export.contains("reason=pathGeneration") && trace.export.contains("interrupted"),
                  "Trace records timing, ingress, queue disposition and the cause of interruption")
        try check(trace.export.contains("reason=partialDiscovery") &&
                  trace.export.contains("skippedRoots=2 duplicates=2 inconclusive=1 retainedOmissions=1") &&
                  trace.export.contains("account=true scoringAccount=true stale=true"),
                  "Trace reports aggregate partial discovery and eligibility state")
        await groups.pollPendingInvitations()
        try check(trace.export.contains("work=invitations") && trace.export.contains("reason=noInvitationResolved") &&
                  trace.summary?.contains("partialDiscovery") == true && cloud.discoveryReads == 3,
                  "The invitation-only pass skips discovery and preserves the last discovery summary")
        cloud.discoveryError = CKError(.serviceUnavailable)
        await groups.refresh(trigger: .pullToRefresh)
        let beforeExport = cloud.discoveryReads
        try check(trace.export.contains("failed") && trace.export.contains("stage=group discovery") &&
                  trace.export.contains("cloudError=\(CKError.Code.serviceUnavailable.rawValue)"),
                  "Trace captures a failed discovery stage and numeric error")
        groups.prepareForAccountRefresh(cause: .reviewAccountUnavailable)
        groups.prepareForAccountRefresh()
        let exported = trace.export
        try check(exported.contains("reason=reviewAccountUnavailable") && exported.contains("reason=accountNotification") &&
                  !exported.contains(cloud.account) && !exported.contains(privateName) && !exported.contains(privateID.uuidString) &&
                  cloud.discoveryReads == beforeExport && cloud.writes == 0,
                  "Reading the sanitized trace excludes identifiers and triggers no refresh or writes")

        let bounded = GroupRefreshDiagnostics(capacity: 3, now: { time })
        let state = GroupRefreshDiagnostics.State(path: nil, accountResolved: false, scoringAccountResolved: false,
                                                  isStale: false, isRefreshing: false, isWorking: false, groups: 0,
                                                  pendingInvitations: 0)
        for _ in 0..<5 {
            let attempt = bounded.attempt(.groupsScreen, work: .fullDiscovery)
            bounded.record(.completed, state: state, attempt: attempt)
        }
        try check(bounded.entries.count == 3 && bounded.entries.first?.contains("refresh=3") == true &&
                  bounded.entries.last?.contains("refresh=5") == true, "The trace retains a bounded set of recent events")
    }

    private static func groupManagementModel(
        _ cloud: GroupManagementCloud, directory: URL, database: String, trace: GroupRefreshDiagnostics? = nil
    ) -> GroupsModel {
        GroupsModel(containerIdentifier: "management-fixture", cacheURL: directory.appending(path: "\(database).store"),
                    refreshDiagnostics: trace, refreshOperations: .init(
                        accountID: { _ in cloud.accountChecks += 1; return cloud.account },
                        discover: { _, _ in try await cloud.discover() },
                        confirmRemoval: { _, _ in
                            if let error = cloud.membershipError { throw error }
                            return false
                        },
                        resolveInvitation: { _, _ in throw ManagementFailure("Unexpected invitation resolution") }
                    ))
    }

    private static func submitGroup(
        _ groups: GroupsModel, cloud: GroupManagementCloud, context: GroupsModel.GroupCreationContext?, id: UUID = UUID()
    ) async throws {
        try await groups.create(" New group ", displayName: "", id: id, context: context,
                                verifyAccount: cloud.verify, save: cloud.save)
    }

    private static func expectCreationIssue(_ expected: GroupsModel.GroupCreationIssue, action: () async throws -> Void) async throws {
        do {
            try await action()
        } catch let issue as GroupsModel.GroupCreationIssue {
            try check(issue == expected, "Create Group reports \(expected)")
            return
        }
        throw ManagementFailure("Create Group unexpectedly proceeded")
    }

    private struct ManagementFailure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private final class GroupManagementCloud {
        var account = "management-test-account"
        var accountChecks = 0
        var discovery = GroupDiscoveryResult(groups: [])
        var discoveryError: Error?
        var membershipError: Error?
        var beforeDiscovery: (() async throws -> Void)?
        var discoveryReads = 0
        var loseCreateResponse = false
        var requests: [UUID] = []
        private var saved: [UUID: GroupSummary] = [:]
        private(set) var writes = 0

        func discover() async throws -> GroupDiscoveryResult {
            discoveryReads += 1
            let before = beforeDiscovery
            beforeDiscovery = nil
            try await before?()
            if let discoveryError { throw discoveryError }
            return discovery
        }

        func verify(_ expected: String) async throws {
            guard expected == account else { throw GroupRepositoryError.accountChanged }
        }

        func save(
            _ name: String, _ display: String, _ id: UUID, _ account: String, _ authorize: () async throws -> Void
        ) async throws -> GroupSummary {
            requests.append(id)
            if let group = saved[id] { return group }
            try await authorize()
            let group = GroupSummary(id: id, zoneOwner: account, name: name, isOwner: true)
            saved[id] = group
            writes += 1
            if loseCreateResponse {
                loseCreateResponse = false
                throw CKError(.networkFailure)
            }
            return group
        }
    }
}
