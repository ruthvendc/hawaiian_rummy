import CloudKit
import Foundation
import Network

extension GroupsFoundationChecks {
    static func groupNetworkPathChecks(directory: URL) async throws {
        try await equivalentPaths(directory: directory)
        try await changedPaths(directory: directory)
        try await independentAccountAndCloudKitFailures(directory: directory)
        try await independentInvitationPolling(directory: directory)
    }

    private static func equivalentPaths(directory: URL) async throws {
        let fixture = NetworkRefreshFixture(directory: directory, name: "equivalent")
        let wifi = NetworkProfile()
        let disconnected = NetworkProfile(transport: "Private offline network", dns: false)
        fixture.beforeDiscovery = {
            try check(fixture.trace.export.contains("reason=pathFirstObserved · pathGeneration=advanced"),
                      "First path advances the generation and starts account verification and discovery")
            let context = fixture.reviewContext
            try check((0..<64).allSatisfy { _ in fixture.receive(.satisfied, wifi) == nil },
                      "Equivalent events never schedule a refresh")
            try check(fixture.reviewContext == context, "Equivalent paths preserve in-flight review and membership context")
        }
        let boot = try require(fixture.receive(.satisfied, wifi), "Initial path schedules discovery")
        await boot.value
        let established = fixture.reviewContext
        try check(fixture.groups.groups == [fixture.group] && !fixture.groups.isStale &&
                  fixture.discoveries == 1 && fixture.accountReads == 2, "An in-flight equivalent burst leaves one current discovery")
        try check(fixture.receive(.satisfied, wifi) == nil && fixture.reviewContext == established && !fixture.groups.isStale,
                  "Equivalent paths after discovery preserve freshness and do not schedule work")
        let offline = try require(fixture.receive(.unsatisfied, disconnected), "Offline transition schedules path handling")
        try check(fixture.receive(.unsatisfied, disconnected) == nil && !fixture.groups.hasDiscoveryPath,
                  "An equivalent unavailable event leaves the real offline transition pending")
        await offline.value
        try check(fixture.receive(.unsatisfied, disconnected) == nil && fixture.groups.groups == [fixture.group] &&
                  fixture.groups.isStale && fixture.accountReads == 3 && fixture.discoveries == 1,
                  "Equivalent unavailable events avoid refresh and retain the full cache")

        let reads = fixture.accountReads
        let writes = fixture.cacheWrites
        let export = fixture.trace.export
        try check(export.contains("pathGenerationsAdvanced=2 · equivalentPathsSuppressed=67") &&
                  export.contains("reason=pathEquivalent · pathGeneration=preserved · redundantRefresh=avoided") &&
                  export.contains("Latest completed full discovery") && fixture.trace.entries.count == 24 &&
                  !export.contains("Private offline network") && !export.contains(wifi.transport) &&
                  !export.contains(fixture.group.id.uuidString) && !export.contains(fixture.account) &&
                  fixture.accountReads == reads && fixture.cacheWrites == writes,
                  "Bounded diagnostics retain accurate counts and export without identifiers or work")
    }

    private static func changedPaths(directory: URL) async throws {
        let fixture = NetworkRefreshFixture(directory: directory, name: "changed")
        let wifi = NetworkProfile()
        let boot = try require(fixture.receive(.satisfied, wifi), "First available path")
        await boot.value
        let connection = fixture.groups.gameCreationSession
        let oldPath = fixture.reviewContext?.path
        let obsolete = GroupSummary(id: UUID(), zoneOwner: "Private other owner", name: "Obsolete result", isOwner: false)
        let latest = GroupSummary(id: UUID(), zoneOwner: "Private other owner", name: "Latest result", isOwner: false)
        fixture.group = obsolete
        fixture.beforeDiscovery = {
            let cellular = NetworkProfile(transport: "Private cellular network", expensive: true)
            let lowData = NetworkProfile(transport: cellular.transport, expensive: true, constrained: true, dns: false)
            try check(fixture.receive(.satisfied, cellular) == nil && fixture.reviewContext?.path != oldPath &&
                      fixture.groups.gameCreationSession == connection, "A transport change fences discovery without changing creation's availability guard")
            let cellularPath = fixture.reviewContext?.path
            _ = fixture.receive(.satisfied, lowData)
            let policyPath = fixture.reviewContext?.path
            try check(policyPath != cellularPath && fixture.groups.hasDiscoveryPath,
                      "Same-availability changes in policy or DNS still advance the generation")
            _ = fixture.receive(.unsatisfied, lowData)
            let offlinePath = fixture.reviewContext?.path
            try check(offlinePath != policyPath && !fixture.groups.hasDiscoveryPath &&
                      fixture.groups.groupCreationIssue(for: fixture.groups.groupCreationContext) == .connectionRequired,
                      "An intermediate offline event immediately restricts operations")
            _ = fixture.receive(.requiresConnection, lowData)
            try check(fixture.reviewContext?.path != offlinePath && !fixture.groups.hasDiscoveryPath,
                      "A different unavailable status is a meaningful change")
            _ = fixture.receive(.satisfied, lowData)
            let recoveredPath = fixture.reviewContext?.path
            try check(recoveredPath != policyPath && fixture.groups.hasDiscoveryPath && fixture.groups.gameCreationSession != connection,
                      "A return to the same available configuration retains both generations of an offline transition")
            try check(fixture.receive(.satisfied, lowData) == nil && fixture.reviewContext?.path == recoveredPath,
                      "An equivalent event cannot clear pending recovery")
            fixture.group = latest
        }
        await fixture.groups.refresh(trigger: .refreshButton)
        try check(fixture.discoveries == 3 && fixture.groups.groups == [latest] && !fixture.groups.isStale &&
                  fixture.savedGroups.allSatisfy { !$0.contains(obsolete) } &&
                  fixture.trace.export.contains("reason=pathChangedSameAvailability · pathGeneration=advanced") &&
                  fixture.trace.export.contains("reason=queueOccupied") &&
                  fixture.trace.export.contains("reason=pathGeneration") && fixture.trace.export.contains("trigger=queuedNetwork"),
                  "Meaningful changes replace one obsolete discovery with one current pass")

        let currentPath = fixture.reviewContext?.path
        let wake = try require(fixture.receive(.satisfied, nil), "An uncomparable callback starts recovery")
        let uncertainPath = fixture.reviewContext?.path
        _ = fixture.receive(.satisfied, nil)
        try check(uncertainPath != currentPath && fixture.reviewContext?.path != uncertainPath,
                  "Repeated callbacks without comparable data conservatively advance the generation")
        await wake.value
        try check(fixture.discoveries == 4 && fixture.trace.export.contains("reason=pathEquivalenceUncertain") &&
                  !fixture.groups.isStale, "Multiple pending uncertain observations share one scheduled network wake")

        let primary = try require(fixture.receive(.satisfied, wifi), "Re-establish a comparable path")
        await primary.value
        var newObserver = GroupsModel.NetworkPathObserver<NetworkProfile>()
        let newStream = try require(
            fixture.groups.receiveNetworkPath(status: .satisfied, configuration: wifi, observer: &newObserver),
            "First observation from a new stream"
        )
        let replacedPath = fixture.reviewContext?.path
        _ = fixture.receive(.satisfied, wifi)
        try check(fixture.reviewContext?.path != replacedPath,
                  "An observer with a superseded comparison cannot suppress its next callback")
        await newStream.value
        try check(fixture.discoveries == 6, "The pending wake uses the latest observer context once")
    }

    private static func independentAccountAndCloudKitFailures(directory: URL) async throws {
        let fixture = NetworkRefreshFixture(directory: directory, name: "account")
        let wifi = NetworkProfile()
        let boot = try require(fixture.receive(.satisfied, wifi), "Initial path for account fencing")
        await boot.value
        let session = fixture.groups.accountGeneration
        let oldGroup = fixture.group
        fixture.beforeDiscovery = {
            try check(fixture.receive(.satisfied, wifi) == nil, "The equivalent path itself does no work")
            fixture.account = "Private second account"
            fixture.group = .init(id: UUID(), zoneOwner: "Private second owner", name: "Different group", isOwner: true)
            await fixture.groups.accountDidChange()
        }
        await fixture.groups.refresh()
        try check(fixture.groups.account == fixture.account && fixture.groups.accountGeneration != session &&
                  fixture.groups.groups == [fixture.group] && fixture.savedGroups.last == [fixture.group] &&
                  fixture.savedGroups.filter { $0 == [oldGroup] }.count == 1 &&
                  fixture.trace.export.contains("reason=accountGeneration"),
                  "Account notifications supersede old results independently of equivalent paths")

        fixture.failure = CKError(.serviceUnavailable)
        await fixture.groups.refresh(trigger: .pullToRefresh)
        let calls = fixture.discoveries
        try check(fixture.groups.isStale && fixture.groups.groups == [fixture.group] &&
                  fixture.receive(.satisfied, wifi) == nil && fixture.discoveries == calls &&
                  fixture.trace.entries.contains { $0.contains("discoveryCompleteness=failed") },
                  "Equivalent paths cannot turn CloudKit failure into success or clear stale state")
        fixture.failure = nil
        await fixture.groups.refresh(trigger: .pullToRefresh)
        try check(fixture.discoveries == calls + 1 && !fixture.groups.isStale, "Manual refresh still recovers independently")
    }

    private static func independentInvitationPolling(directory: URL) async throws {
        let fixture = NetworkRefreshFixture(directory: directory, name: "invitations")
        let wifi = NetworkProfile()
        let link = try require(URL(string: "https://www.icloud.com/share/fixture"), "Fake pending invitation")
        try GroupCache(url: fixture.cacheURL).save(.init(pendingLinks: [link]), account: fixture.account)
        let boot = try require(fixture.receive(.satisfied, wifi), "Initial path resolves pending invitation state")
        await boot.value
        try check(fixture.invitationReads == 1 && fixture.groups.isPending(link) &&
                  fixture.receive(.satisfied, wifi) == nil, "A suppressed network callback leaves a pending invitation intact")
        await fixture.groups.pollPendingInvitations()
        try check(fixture.invitationReads == 2 && fixture.discoveries == 1 && fixture.groups.isPending(link) &&
                  fixture.trace.export.contains("trigger=invitationPoll"), "Invitation polling can still run independently of network callbacks")
    }
}

private struct NetworkProfile: Equatable {
    var transport = "Private Wi-Fi network"
    var expensive = false
    var constrained = false
    var dns = true
}

private final class NetworkRefreshFixture {
    let trace = GroupRefreshDiagnostics(capacity: 24)
    let cacheURL: URL
    let gameID = UUID()
    let reviewGroup: GroupSummary
    var group = GroupSummary(id: UUID(), zoneOwner: "Private zone owner", name: "Private group", isOwner: true)
    var account = "Private account sentinel"
    var observer = GroupsModel.NetworkPathObserver<NetworkProfile>()
    var accountReads = 0
    var discoveries = 0
    var invitationReads = 0
    var cacheWrites = 0
    var savedGroups: [[GroupSummary]] = []
    var beforeDiscovery: (() async throws -> Void)?
    var failure: CKError?

    init(directory: URL, name: String) {
        cacheURL = directory.appending(path: "network-\(name).store")
        reviewGroup = group
    }

    var reviewContext: GroupsModel.GameReviewContext? {
        groups.gameReviewScope(for: .init(group: reviewGroup, gameID: gameID)).flatMap(groups.gameReviewContext(for:))
    }

    lazy var groups = GroupsModel(containerIdentifier: "network-test", cacheURL: cacheURL, refreshDiagnostics: trace,
                                  refreshOperations: .init(accountID: { [unowned self] _ in
        accountReads += 1
        return account
    }, discover: { [unowned self] _, _ in
        discoveries += 1
        let discovered = group
        if let beforeDiscovery {
            self.beforeDiscovery = nil
            try await beforeDiscovery()
        }
        if let failure { throw failure }
        return .init(groups: [discovered])
    }, confirmRemoval: { _, _ in true }, resolveInvitation: { [unowned self] _, _ in
        invitationReads += 1
        throw GroupRepositoryError.approvalRequired
    }),
                                  persistCache: { [unowned self] cache, snapshot, account in
        cacheWrites += 1
        savedGroups.append(snapshot.groups)
        try cache.save(snapshot, account: account)
    })

    @discardableResult
    func receive(_ status: NWPath.Status, _ configuration: NetworkProfile?) -> Task<Void, Never>? {
        groups.receiveNetworkPath(status: status, configuration: configuration, observer: &observer)
    }
}
