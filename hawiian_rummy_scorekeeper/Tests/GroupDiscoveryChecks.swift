import CloudKit
import Foundation

extension GroupsFoundationChecks {
    static func groupDiscoveryChecks(directory: URL) async throws {
        try await discoveryRepositoryChecks(directory: directory)
        try await missingCachedRootChecks(directory: directory)
        try await unresolvedCreationDiscoveryChecks(directory: directory)
        try await deniedMembershipDiscoveryChecks(directory: directory)
    }

    private static func discoveryRepositoryChecks(directory: URL) async throws {
        let cloud = DiscoveryFixture()
        let owned = cloud.owned.addGroup(name: "Private diagnostic sentinel")
        let joined = cloud.shared.addGroup(name: "Shared diagnostic sentinel")
        let missing = cloud.owned.addFailure(.unknownItem)
        _ = cloud.owned.addFailure(.unknownItem, owner: cloud.account)
        cloud.owned.zones.append(CKRecordZone(zoneName: "Unrelated private zone"))
        cloud.shared.zones.append(CKRecordZone(zoneName: "RummyGroup-not-a-UUID"))
        let trace = GroupRefreshDiagnostics(capacity: 12)
        let groups = cloud.model(trace: trace, cacheURL: directory.appending(path: "discovery-branches.store"))
        groups.updateDiscoveryPath(available: true)
        await groups.refresh()

        try check(Set(groups.groups) == [owned, joined] && !groups.isStale,
                  "Valid private and shared roots coexist with exact absent private roots")
        try check(cloud.owned.reads.count == 3 && cloud.owned.reads.contains(missing) && cloud.shared.reads.count == 1,
                  "Discovery reads the exact group roots and skips unrelated zones")
        let firstSummary = try require(trace.latestCompletedDiscovery, "Completed full discovery summary")
        try check(firstSummary.contains("private{groupZones=3 validGroups=1 missingRoots=2") &&
                  firstSummary.contains("shared{groupZones=1 validGroups=1 missingRoots=0") &&
                  firstSummary.contains("missingRoots[\(CKError.Code.unknownItem.rawValue):2]") &&
                  firstSummary.contains("definitivelyAbsentSkips=2 incompleteSkips=0") &&
                  firstSummary.contains("discoveryCompleteness=complete"), "The summary includes per-database counts and numeric codes")

        _ = cloud.owned.addFailure(.unknownItem, owner: "Unverified zone owner")
        _ = cloud.owned.addFailure(.zoneNotFound)
        _ = cloud.shared.addFailure(.unknownItem)
        _ = cloud.shared.addFailure(.permissionFailure)
        _ = cloud.shared.addFailure(.participantMayNeedVerification)
        _ = cloud.shared.addGroup(name: "Root without share", share: false)
        await groups.refresh()
        try check(Set(groups.groups) == [owned, joined] && groups.isStale,
                  "Unknown scope, missing zone, missing shared root or share, and shared access failures keep discovery partial")
        let partial = try require(trace.latestCompletedDiscovery, "Partial discovery summary")
        try check(partial.contains("private{groupZones=5 validGroups=1 missingRoots=3 missingZones=1") &&
                  partial.contains("shared{groupZones=5 validGroups=1 missingRoots=1 missingZones=0 missingShareReferences=1") &&
                  partial.contains("permissionFailures[\(CKError.Code.permissionFailure.rawValue):1]") &&
                  partial.contains("participantVerificationRequired[\(CKError.Code.participantMayNeedVerification.rawValue):1]") &&
                  partial.contains("definitivelyAbsentSkips=2 incompleteSkips=6") &&
                  partial.contains("discoveryCompleteness=partial"), "Partial summary distinguishes unresolved outcomes and exact absences")

        let invalid = cloud.owned.addGroup(name: "Invalid sentinel", version: 2)
        await groups.refresh()
        try check(Set(groups.groups) == [owned, joined] && trace.entries.last?.contains("invalidRoots=1") == true &&
                  trace.entries.last?.contains("discoveryCompleteness=failed") == true,
                  "Malformed roots fail the scan and leave the previously published groups intact")
        cloud.owned.zones.removeAll { $0.zoneID.zoneName == "RummyGroup-\(invalid.id.uuidString)" }
        _ = cloud.owned.addFailure(.serviceUnavailable)
        await groups.refresh()
        try check(Set(groups.groups) == [owned, joined] &&
                  trace.entries.last?.contains("transientFailures[\(CKError.Code.serviceUnavailable.rawValue):1]") == true &&
                  trace.entries.last?.contains("discoveryCompleteness=failed") == true,
                  "A transient root error fails discovery")
        cloud.owned.zones.removeLast()
        cloud.owned.listError = CKError(.internalError)
        await groups.refresh()
        try check(trace.entries.last?.contains("private{groupZones=unavailable") == true &&
                  trace.entries.last?.contains("otherFailures[\(CKError.Code.internalError.rawValue):1]") == true,
                  "Failed zone listing does not report an empty database")
        cloud.owned.listError = nil

        let scan = GroupRefreshDiagnostics.DiscoveryScan()
        cloud.owned.beforeFetch = {
            groups.prepareForAccountRefresh()
            cloud.account = "Replacement account sentinel"
            await groups.refresh(accountID: { cloud.account }, discover: { .init(groups: []) })
        }
        await groups.refresh(accountID: { "Discovery account sentinel" }, discover: { try await cloud.discover(scan) }, scan: scan)
        try check(groups.account == cloud.account && groups.groups.isEmpty &&
                  trace.entries.last?.contains("discoveryCompleteness=interrupted") == true &&
                  trace.entries.last?.contains("definitivelyAbsentSkips=0") == true &&
                  trace.entries.last?.contains("private{groupZones=5") == true,
                  "An old account's read may be counted in an interrupted scan but cannot publish absence or old groups")

        for _ in 0..<15 { groups.prepareForAccountRefresh() }
        let readsBeforeExport = cloud.owned.reads.count + cloud.shared.reads.count
        let writesBeforeExport = cloud.cacheWrites
        let exported = trace.export
        try check(trace.entries.count == 12 && exported.contains("Latest completed full discovery") &&
                  exported.contains("discoveryCompleteness=complete"), "The most recent completed scan survives timeline rollover")
        try check(!exported.localizedCaseInsensitiveContains("sentinel") && !exported.contains(owned.id.uuidString) &&
                  !exported.contains(missing.zoneID.zoneName) && !exported.contains(joined.zoneOwner) &&
                  cloud.owned.reads.count + cloud.shared.reads.count == readsBeforeExport && cloud.cacheWrites == writesBeforeExport,
                  "Copying the trace exposes no fixture data and causes no reads or writes")
    }

    private static func missingCachedRootChecks(directory: URL) async throws {
        let cloud = DiscoveryFixture()
        let cacheURL = directory.appending(path: "discovery-cached.store")
        let trace = GroupRefreshDiagnostics()
        let cachedID = UUID()
        let target = cloud.owned.addFailure(.unknownItem, id: cachedID)
        let cached = GroupSummary(id: cachedID, zoneOwner: target.zoneID.ownerName, name: "Cached", isOwner: true)
        try GroupCache(url: cacheURL).save(.init(groups: [cached]), account: cloud.account)
        let groups = cloud.model(trace: trace, cacheURL: cacheURL)
        groups.updateDiscoveryPath(available: true)
        cloud.membershipCheck = { _, _ in throw CKError(.participantMayNeedVerification) }
        await groups.refresh()
        try check(groups.groups == [cached] && groups.isStale && cloud.membershipReads == [cached.scope] &&
                  trace.latestCompletedDiscovery?.contains("definitivelyAbsentSkips=0 incompleteSkips=1") == true &&
                  trace.latestCompletedDiscovery?.contains("inconclusive=1 retainedOmissions=1") == true,
                  "An inconclusive targeted check preserves the exact cached scope and partial state")
        cloud.membershipCheck = { _, _ in true }
        await groups.refresh()
        try check(groups.groups.isEmpty && groups.isStale && cloud.membershipReads == [cached.scope, cached.scope],
                  "Only confirmed removal evicts the cached group, keeping the scan conservative")
        await groups.refresh()
        try check(!groups.isStale && cloud.membershipReads.count == 2 &&
                  trace.latestCompletedDiscovery?.contains("definitivelyAbsentSkips=1 incompleteSkips=0") == true,
                  "A later scan may classify the absent root after the cached omission is resolved")
    }

    private static func unresolvedCreationDiscoveryChecks(directory: URL) async throws {
        let cloud = DiscoveryFixture()
        let trace = GroupRefreshDiagnostics()
        let groups = cloud.model(trace: trace, cacheURL: directory.appending(path: "discovery-creation.store"))
        groups.updateDiscoveryPath(available: true)
        await groups.refresh()
        let context = groups.groupCreationContext
        let id = UUID()
        do {
            try await groups.create("Retryable", displayName: "", id: id, context: context, verifyAccount: { _ in },
                                    save: { _, _, attemptID, _, authorize in
                try await authorize()
                _ = cloud.owned.addFailure(.unknownItem, id: attemptID)
                let reads = cloud.owned.reads.count
                await groups.refresh()
                try check(cloud.owned.reads.count == reads, "Discovery cannot overlap the active creation mutation")
                throw CKError(.networkFailure)
            })
            try check(false, "Creation should report the ambiguous save")
        } catch let error as CKError where error.code == .networkFailure {}
        await groups.refresh()
        try check(groups.isStale && groups.groups.isEmpty && groups.groupCreationIssue(for: context) == nil &&
                  trace.latestCompletedDiscovery?.contains("definitivelyAbsentSkips=0 incompleteSkips=1") == true,
                  "An unresolved creation blocks harmless-absence classification without blocking retry")
        try await groups.create("Retryable", displayName: "", id: id, context: context, verifyAccount: { _ in },
                                save: { name, _, attemptID, _, authorize in
            try await authorize()
            try check(attemptID == id, "Retry uses the same creation ID")
            return cloud.owned.addGroup(id: attemptID, name: name)
        })
        await groups.refresh()
        try check(!groups.isStale && cloud.owned.zones.count == 1 && groups.groups.map(\.id) == [id],
                  "Completing the same attempt recovers the one group and restores complete discovery")
    }

    private static func deniedMembershipDiscoveryChecks(directory: URL) async throws {
        let cloud = DiscoveryFixture()
        let trace = GroupRefreshDiagnostics()
        let groups = cloud.model(trace: trace, cacheURL: directory.appending(path: "discovery-denied.store"))
        let joined = cloud.shared.addGroup(name: "Revocable")
        groups.updateDiscoveryPath(available: true)
        await groups.refresh()
        let scope = try require(groups.gameReviewScope(for: .init(group: joined, gameID: UUID())), "Review scope")
        do {
            _ = try await groups.loadRoster(for: joined) { _ in throw GroupRosterError.accessLost }
            try check(false, "The roster read should confirm revocation")
        } catch GroupRosterError.accessLost {}
        try check(groups.gameReviewContext(for: scope)?.membershipDenied == true, "The roster denial scopes game review")

        let suite = "RummyDiscoveryChecks.\(UUID())"
        let preferences = try require(UserDefaults(suiteName: suite), "Isolated baseline preferences")
        defer { preferences.removePersistentDomain(forName: suite) }
        let baseline = GroupAccountLaunchDiagnostic(mode: .baseline, preferences: preferences)
        let scan = GroupRefreshDiagnostics.DiscoveryScan()
        await groups.refresh(accountID: { cloud.account }, discover: { try await cloud.discover(scan) },
                             confirmRemoval: { target, account in
            try check(target.scope == joined.scope && account == cloud.account, "Restoration is scoped to the verified account and zone")
            throw CKError(.participantMayNeedVerification)
        }, diagnostic: baseline, scan: scan)
        try check(groups.isStale && groups.groups.isEmpty && groups.gameReviewContext(for: scope)?.membershipDenied == true &&
                  trace.latestCompletedDiscovery?.contains("inconclusiveRestorations=1") == true &&
                  trace.latestCompletedDiscovery?.contains("discoveryCompleteness=partial") == true &&
                  baseline.baselineStatus == "Not recorded" &&
                  GroupAccountLaunchDiagnostic(mode: .offline, preferences: preferences).baselineStatus == "Missing",
                  "Inconclusive restoration hides the denied scope and cannot establish a baseline, even with no skips")

        cloud.membershipCheck = { _, _ in true }
        await groups.refresh()
        try check(!groups.isStale && groups.groups.isEmpty && groups.gameReviewContext(for: scope)?.membershipDenied == true,
                  "Definitive denial keeps the scope hidden without an inconclusive result")
        cloud.membershipCheck = { _, _ in
            groups.updateDiscoveryPath(available: false)
            return false
        }
        await groups.refresh(accountID: { cloud.account }, discover: { try await cloud.discover(nil) },
                             confirmRemoval: { try await cloud.confirmRemoval($0, account: $1) })
        try check(groups.groups.isEmpty && groups.gameReviewContext(for: scope)?.membershipDenied == true,
                  "A superseded positive verification cannot restore visibility")

        groups.updateDiscoveryPath(available: true)
        await groups.refresh(accountID: { cloud.account }, discover: { try await cloud.discover(nil) },
                             confirmRemoval: { _, _ in false }, diagnostic: baseline)
        try check(!groups.isStale && groups.groups == [joined] && groups.gameReviewContext(for: scope)?.membershipDenied == false &&
                  !groups.isGameReviewVerified(scope) && baseline.baselineStatus == "Recorded" &&
                  GroupAccountLaunchDiagnostic(mode: .offline, preferences: preferences).baselineStatus == "Present",
                  "Current authorization restores membership and qualifies for a baseline without verifying the game")
    }
}

private final class DiscoveryFixture {
    final class Database {
        let owner: String
        var zones: [CKRecordZone] = []
        var roots: [CKRecord.ID: Result<CKRecord, CKError>] = [:]
        var reads: [CKRecord.ID] = []
        var listError: CKError?
        var beforeFetch: (() async -> Void)?

        init(owner: String) { self.owner = owner }

        var transport: GroupRepository.DiscoveryDatabase {
            .init(listZones: {
                if let listError = self.listError { throw listError }
                return self.zones
            }, fetchRoot: { id in
                self.reads.append(id)
                if let beforeFetch = self.beforeFetch {
                    self.beforeFetch = nil
                    await beforeFetch()
                }
                guard let result = self.roots[id] else { throw CKError(.unknownItem) }
                return try result.get()
            })
        }

        private func rootID(_ id: UUID, owner: String) -> CKRecord.ID {
            let zone = CKRecordZone.ID(zoneName: "RummyGroup-\(id.uuidString)", ownerName: owner)
            if !zones.contains(where: { $0.zoneID == zone }) { zones.append(CKRecordZone(zoneID: zone)) }
            return CKRecord.ID(recordName: "group", zoneID: zone)
        }

        func addFailure(_ code: CKError.Code, id: UUID = UUID(), owner: String? = nil) -> CKRecord.ID {
            let root = rootID(id, owner: owner ?? self.owner)
            roots[root] = .failure(CKError(code))
            return root
        }

        func addGroup(id: UUID = UUID(), name: String, version: Int = 1, share: Bool = true) -> GroupSummary {
            let root = CKRecord(recordType: GroupRecordTypes.group, recordID: rootID(id, owner: owner))
            root["name"] = name
            root["groupID"] = id.uuidString
            root["schemaVersion"] = version
            if share { _ = CKShare(rootRecord: root) }
            roots[root.recordID] = .success(root)
            return .init(id: id, zoneOwner: owner, name: name, isOwner: owner == CKCurrentUserDefaultName)
        }
    }

    let owned = Database(owner: CKCurrentUserDefaultName)
    let shared = Database(owner: "Different owner")
    var account = "Discovery account sentinel"
    var membershipReads: [GroupSummary.Scope] = []
    var membershipCheck: (GroupSummary, String) async throws -> Bool = { _, _ in false }
    var cacheWrites = 0

    func discover(_ scan: GroupRefreshDiagnostics.DiscoveryScan?) async throws -> GroupDiscoveryResult {
        try await GroupRepository.discoverGroups(privateDatabase: owned.transport, sharedDatabase: shared.transport, scan: scan)
    }

    func confirmRemoval(_ group: GroupSummary, account: String) async throws -> Bool {
        membershipReads.append(group.scope)
        return try await membershipCheck(group, account)
    }

    func model(trace: GroupRefreshDiagnostics, cacheURL: URL) -> GroupsModel {
        GroupsModel(containerIdentifier: "discovery-fixture", cacheURL: cacheURL, refreshDiagnostics: trace,
                    refreshOperations: .init(accountID: { _ in self.account }, discover: { _, scan in try await self.discover(scan) },
                                             confirmRemoval: { try await self.confirmRemoval($0, account: $1) },
                                             resolveInvitation: { _, _ in throw CKError(.internalError) }),
                    persistCache: { cache, snapshot, account in
            self.cacheWrites += 1
            try cache.save(snapshot, account: account)
        })
    }
}
