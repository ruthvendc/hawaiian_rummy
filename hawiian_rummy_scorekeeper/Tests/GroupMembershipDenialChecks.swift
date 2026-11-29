import CloudKit
import Foundation

extension GroupsFoundationChecks {
    static func membershipDenialChecks(directory: URL) async throws {
        for (fileFails, cacheFails) in [(false, false), (false, true), (true, false), (true, true)] {
            try await denialPersistence(directory: directory, fileFails: fileFails, cacheFails: cacheFails)
        }
        try await unreadableDenials(directory: directory)
        try await denialProducers(directory: directory)
        try await exactScopeIsolation(directory: directory)
        try await targetedMembershipEvidence()
    }

    private static func denialPersistence(directory: URL, fileFails: Bool, cacheFails: Bool) async throws {
        let fixture = try MembershipFixture(directory: directory)
        let groups = fixture.model()
        await fixture.discover(groups)
        let session = try require(groups.gameCreationSession, "Picker session for denied membership")
        fixture.failFile = fileFails
        fixture.failCache = cacheFails
        do {
            _ = try await groups.gameCreationAccess(for: fixture.target, session: session) { _ in throw GroupRosterError.accessLost }
            try check(false, "The picker should report current membership denial")
        } catch GroupRosterError.accessLost {}
        try check(!groups.containsGroup(fixture.target) && groups.gameReviewContext(for: fixture.scope)?.membershipDenied == true,
                  "Picker denial redacts the group before considering either persistence result")
        let raw = try fixture.cache.load(account: fixture.account)
        let file = try fixture.realStore.load(fixture.namespaceKey)
        let fallback = raw.membershipDenials?[fixture.namespaceKey] ?? []
        try check(file.contains(fixture.targetKey) == !fileFails &&
                  fallback.contains(fixture.targetKey) == !cacheFails &&
                  raw.groups.contains(fixture.target) == cacheFails &&
                  (groups.authorizationIssue != nil) == fileFails &&
                  (groups.cacheIssue != nil) == cacheFails,
                  "The atomic file and cache fallback report their independent persistence results")

        // Even a stale snapshot that still contains a denied group cannot override either marker.
        var stale = raw
        stale.groups = [fixture.target, fixture.sibling]
        try fixture.cache.save(stale, account: fixture.account)
        let reopened = fixture.model()
        await fixture.offline(reopened)
        try check(reopened.containsGroup(fixture.target) == (fileFails && cacheFails) &&
                  reopened.containsGroup(fixture.sibling),
                  "A fresh offline model requires only one surviving marker and preserves an unrelated scope")
        let otherAccount = fixture.model()
        try fixture.cache.save(.init(groups: [fixture.target]), account: "Other account")
        await fixture.offline(otherAccount, account: "Other account")
        try check(otherAccount.containsGroup(fixture.target), "Denied keys never cross account namespaces")

        if fileFails && cacheFails {
            fixture.failFile = false
            fixture.failCache = false
            await groups.refresh(accountID: { fixture.account }, discover: { .init(groups: [fixture.sibling]) })
            let afterRetry = fixture.model()
            await fixture.offline(afterRetry)
            try check(!afterRetry.containsGroup(fixture.target) && afterRetry.containsGroup(fixture.sibling) &&
                      (try fixture.realStore.load(fixture.namespaceKey)).contains(fixture.targetKey),
                      "A later cache save retries an in-memory denial with the current authorization state")
            return
        }

        fixture.failCache = false
        reopened.updateDiscoveryPath(available: true)
        await fixture.discover(reopened, verify: { _ in throw CKError(.participantMayNeedVerification) })
        try check(!reopened.containsGroup(fixture.target) && reopened.isStale,
                  "A rediscovered denied group remains hidden when membership verification is inconclusive")
        if fileFails {
            await fixture.discover(reopened, verify: { _ in false })
            try check(!reopened.containsGroup(fixture.target) && reopened.isStale &&
                      (try fixture.cache.load(account: fixture.account)).membershipDenials?[fixture.namespaceKey]?.contains(fixture.targetKey) == true,
                      "A cache-only denial stays durable when promotion to the file fails")
        }

        fixture.failFile = false
        fixture.failCache = true
        await fixture.discover(reopened, verify: { _ in false })
        try check(!reopened.containsGroup(fixture.target) && reopened.isStale &&
                  (try fixture.realStore.load(fixture.namespaceKey)).contains(fixture.targetKey),
                  "A failed restoration cache write cannot clear the independent marker")
        fixture.failCache = false
        fixture.failClear = true
        await fixture.discover(reopened, verify: { _ in false })
        let interrupted = try require(fixture.beforeClear, "Snapshot recorded between restoration writes")
        try check(interrupted.groups.contains(fixture.target) &&
                  interrupted.membershipDenials?[fixture.namespaceKey]?.contains(fixture.targetKey) != true &&
                  !reopened.containsGroup(fixture.target), "Restoration can stop after the cache write without publishing access")
        try fixture.cache.save(interrupted, account: fixture.account)
        let interruptedRestart = fixture.model()
        await fixture.offline(interruptedRestart)
        try check(!interruptedRestart.containsGroup(fixture.target) && interruptedRestart.containsGroup(fixture.sibling),
                  "The promoted marker protects an offline restart between restoration writes")

        fixture.failClear = false
        await fixture.discover(reopened, verify: { _ in false })
        let restored = fixture.model()
        await fixture.offline(restored)
        try check(restored.containsGroup(fixture.target) && !reopened.isStale &&
                  (try fixture.realStore.load(fixture.namespaceKey)).isEmpty &&
                  (try fixture.cache.load(account: fixture.account)).membershipDenials?[fixture.namespaceKey] == nil,
                  "Fresh verified restoration clears both persistence mechanisms before access reappears")
    }

    private static func unreadableDenials(directory: URL) async throws {
        let fixture = try MembershipFixture(directory: directory)
        let file = fixture.denialDirectory.appending(path: fixture.namespaceKey + ".json")
        let corrupt = Data("{\"version\":999,\"denied\":[]}".utf8)
        try FileManager.default.createDirectory(at: fixture.denialDirectory, withIntermediateDirectories: true)
        try corrupt.write(to: file)
        try fixture.cache.save(.init(groups: [fixture.target, fixture.sibling]), account: fixture.account)
        let groups = fixture.model()
        await fixture.offline(groups)
        try check(groups.groups.isEmpty && groups.authorizationIssue != nil,
                  "Unreadable authorization metadata cannot authorize cached scopes")
        groups.updateDiscoveryPath(available: true)
        await fixture.discover(groups, verify: { group in
            if group == fixture.target { throw CKError(.participantMayNeedVerification) }
            return false
        })
        try check(groups.groups == [fixture.sibling] && groups.isStale &&
                  (try Data(contentsOf: file)) == corrupt,
                  "Only an individually proven scope is usable online and the unreadable file stays intact")
        groups.updateDiscoveryPath(available: false)
        try check(groups.groups.isEmpty, "Live proof during metadata failure cannot grant offline access")
        let otherAccount = fixture.model()
        try fixture.cache.save(.init(groups: [fixture.sibling]), account: "Other account")
        await fixture.offline(otherAccount, account: "Other account")
        try check(otherAccount.groups == [fixture.sibling], "An unreadable file does not affect another namespace")
    }

    private static func exactScopeIsolation(directory: URL) async throws {
        let fixture = try MembershipFixture(directory: directory)
        let sameID = GroupSummary(id: fixture.target.id, zoneOwner: CKCurrentUserDefaultName,
                                  name: "Same UUID in the private database", isOwner: true)
        let anotherOwner = GroupSummary(id: fixture.target.id, zoneOwner: "Different shared owner",
                                        name: "Same UUID in a different shared zone", isOwner: false)
        let sameOwner = GroupSummary(id: fixture.target.id, zoneOwner: fixture.target.zoneOwner,
                                     name: "Same UUID and owner in another database", isOwner: true)
        let raw = GroupCacheSnapshot(groups: [fixture.target, sameID, anotherOwner, sameOwner],
                                     groupDetails: [fixture.target.id: .init(members: [], savedAt: .now)],
                                     groupRosters: [fixture.target.id: .init(zoneOwner: fixture.target.zoneOwner, players: [])])
        try fixture.cache.save(raw, account: fixture.account)
        let groups = fixture.model()
        await fixture.offline(groups)
        groups.updateDiscoveryPath(available: true)
        fixture.failCache = true
        do {
            _ = try await groups.loadRoster(for: fixture.target) { _ in throw GroupRosterError.accessLost }
        } catch GroupRosterError.accessLost {}
        let restarted = fixture.model()
        await fixture.offline(restarted)
        try check(restarted.groups == [sameID, anotherOwner, sameOwner] && restarted.cachedRoster(for: sameOwner) == nil &&
                  restarted.cachedDetails(for: sameOwner) == nil,
                  "A scoped denial leaves same-UUID groups accessible and drops ambiguous legacy metadata after restart")
        let ownerAlias = GroupSummary(id: sameID.id, zoneOwner: fixture.account, name: sameID.name, isOwner: true)
        try check(GroupMembershipDenialStore.scopeKey(sameID.scope, in: fixture.namespace) ==
                  GroupMembershipDenialStore.scopeKey(ownerAlias.scope, in: fixture.namespace),
                  "The CloudKit private-owner alias resolves to the verified account in denial keys")
    }

    private static func denialProducers(directory: URL) async throws {
        let fixture = try MembershipFixture(directory: directory)
        let groups = fixture.model()
        await fixture.discover(groups)
        do {
            _ = try await groups.details(for: fixture.target, verifyAccount: { _ in }, fetch: { account in
                _ = try await groups.loadRoster(for: fixture.target) { _ in
                    .init(access: .init(role: .reader, groupID: fixture.target.id, account: account), players: [])
                }
                throw GroupRosterError.accessLost
            })
            try check(false, "Expected the superseded details reply")
        } catch GroupRosterError.accessLost {}
        try check(groups.containsGroup(fixture.target), "Newer roster verification fences a stale details denial")
        let picker = try require(groups.gameCreationSession, "Current picker session")
        do {
            _ = try await groups.gameCreationAccess(for: fixture.target, session: picker) { _ in
                groups.updateDiscoveryPath(available: true)
                throw GroupRosterError.accessLost
            }
            try check(false, "Expected a stale-path picker denial")
        } catch is CancellationError {}
        try check(groups.containsGroup(fixture.target), "A same-availability path change fences an old picker denial")

        _ = await groups.changeMembership(.allowRequests(true), group: fixture.target, verifyAccount: { _ in },
                                          mutate: { _ in throw CKError(.permissionFailure) })
        try check(groups.containsGroup(fixture.target), "A raw mutation failure cannot establish group revocation")
        _ = await groups.changeMembership(.allowRequests(true), group: fixture.target, verifyAccount: { _ in },
                                          mutate: { _ in throw GroupRosterError.accessLost })
        try check(!groups.containsGroup(fixture.target) && groups.containsGroup(fixture.sibling),
                  "A verified management preflight routes exact membership loss through the central handler")
        await fixture.discover(groups, verify: { _ in false })

        for group in [fixture.target, fixture.sibling] {
            groups.updateDiscoveryPath(available: true)
            await groups.remove(group, verifyAccount: { _ in }) { _ in
                groups.updateDiscoveryPath(available: false)
            }
            try check(!groups.containsGroup(group), "Same-session server-confirmed leave or deletion survives disconnect")
        }
        let reopened = fixture.model()
        await fixture.offline(reopened)
        try check(reopened.groups.isEmpty, "Explicit removals persist across offline restart")
    }

    private static func targetedMembershipEvidence() async throws {
        let account = "Membership test account"
        let group = GroupSummary(id: UUID(), zoneOwner: "Other owner", name: "Exact scope", isOwner: false)
        let rootID = CKRecord.ID(recordName: "group", zoneID: .init(zoneName: "RummyGroup-\(group.id.uuidString)", ownerName: group.zoneOwner))
        let root = CKRecord(recordType: GroupRecordTypes.group, recordID: rootID)
        root["groupID"] = group.id.uuidString
        root["name"] = group.name
        root["schemaVersion"] = 1
        do {
            _ = try await GroupRepository.verifiedMembership(for: group, account: account, expectedRoot: rootID,
                                                             verify: { _ in }, fetch: { _ in (root, nil) })
            try check(false, "Expected missing share association on the verified root")
        } catch GroupRosterError.accessLost {}
        let share = CKShare(rootRecord: root)
        do {
            _ = try await GroupRepository.verifiedMembership(for: group, account: account, expectedRoot: rootID,
                                                             verify: { _ in }, fetch: { _ in throw CKError(.permissionFailure) })
            try check(false, "Expected definitive permission denial from the targeted root/share fetch")
        } catch GroupRosterError.accessLost {}
        share.publicPermission = .readOnly
        do {
            _ = try await GroupRepository.verifiedMembership(for: group, account: account, expectedRoot: rootID,
                                                             verify: { _ in }, fetch: { _ in (root, share) })
            try check(false, "Expected public-share mismatch to be invalid")
        } catch GroupRepositoryError.invalidGroup {}
        do {
            _ = try await GroupRepository.verifiedMembership(for: group, account: account, expectedRoot: rootID,
                                                             verify: { _ in },
                                                             fetch: { _ in throw CKError(.participantMayNeedVerification) })
            try check(false, "Expected inconclusive verification")
        } catch let error as CKError where error.code == .participantMayNeedVerification {}
    }
}

private final class MembershipFixture {
    let account = "Membership fixture account"
    let target = GroupSummary(id: UUID(), zoneOwner: "Shared owner", name: "Target", isOwner: false)
    let sibling: GroupSummary
    let cacheURL: URL
    let cache: GroupCache
    let denialDirectory: URL
    let realStore: GroupMembershipDenialStore
    var failCache = false
    var failFile = false
    var failClear = false
    var beforeClear: GroupCacheSnapshot?

    init(directory: URL) throws {
        let base = directory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        cacheURL = base.appending(path: "groups.store")
        cache = try GroupCache(url: cacheURL)
        denialDirectory = base.appending(path: "authorization")
        realStore = GroupMembershipDenialStore(directory: denialDirectory)
        sibling = .init(id: UUID(), zoneOwner: CKCurrentUserDefaultName, name: "Other exact scope", isOwner: true)
    }

    var namespace: GroupGameJournal.Namespace { .init(account: account, container: "Denial fixture", environment: "Development") }
    var scope: GroupGameJournal.Scope { .init(namespace: namespace, route: .init(group: target, gameID: UUID())) }
    var namespaceKey: String { GroupMembershipDenialStore.namespaceKey(namespace) }
    var targetKey: String { GroupMembershipDenialStore.scopeKey(target.scope, in: namespace) }

    func model() -> GroupsModel {
        GroupsModel(containerIdentifier: namespace.container, cacheURL: cacheURL,
                    refreshOperations: .init(accountID: { [self] _ in account },
                                             discover: { [self] _, _ in .init(groups: [target, sibling]) },
                                             confirmRemoval: { _, _ in true },
                                             resolveInvitation: { _, _ in throw CKError(.internalError) }),
                    denialStore: .init(load: realStore.load, save: { [self] namespace, keys in
            if failFile { throw CocoaError(.fileWriteUnknown) }
            if keys.isEmpty && failClear {
                beforeClear = try cache.load(account: account)
                throw CocoaError(.fileWriteUnknown)
            }
            try realStore.save(namespace, keys)
        }), persistCache: { [self] cache, snapshot, account in
            if failCache { throw CocoaError(.fileWriteUnknown) }
            try cache.save(snapshot, account: account)
        })
    }

    func discover(_ groups: GroupsModel, verify: ((GroupSummary) async throws -> Bool)? = nil) async {
        groups.updateDiscoveryPath(available: true)
        await groups.refresh(accountID: { self.account }, discover: { .init(groups: [self.target, self.sibling]) },
                             confirmRemoval: { target, _ in try await verify?(target) ?? false })
    }

    func offline(_ groups: GroupsModel, account: String? = nil) async {
        groups.updateDiscoveryPath(available: false)
        await groups.refresh(accountID: { account ?? self.account }, discover: { .init(groups: []) })
    }
}
