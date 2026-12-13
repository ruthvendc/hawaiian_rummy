import CloudKit
import CryptoKit
#if DEBUG
import Observation
import OSLog
#endif
import Foundation
#if canImport(UIKit)
import UIKit
#endif

struct GroupDetails {
    let group: GroupSummary
    let share: CKShare
    let invitationURL: URL?
    var memberDisplayNames: [CKShare.Participant.ID: String] = [:]
    var memberNamesUnavailable = false

    var members: [CKShare.Participant] {
        share.participants.filter { $0.role != .owner && $0.acceptanceStatus != .removed }
    }

    var requests: [CKShare.AccessRequester] {
        group.isOwner ? share.requesters : []
    }

    var canEditMyDisplayName: Bool {
        guard let current = share.currentUserParticipant else { return false }
        return current.role == .owner || (current.acceptanceStatus == .accepted && current.permission == .readWrite)
    }

    var myDisplayName: String? {
        share.currentUserParticipant.flatMap { memberDisplayNames[$0.participantID] }
    }

    func isCurrentUser(_ participant: CKShare.Participant) -> Bool {
        if participant.role == .owner { return group.isOwner }
        guard let current = share.currentUserParticipant else { return false }
        return participant.participantID == current.participantID || participant.isEqual(current)
    }

    func displayName(for participant: CKShare.Participant) -> String? {
        GroupMemberDisplayName.preferredName(
            custom: memberDisplayNames[participant.participantID],
            cloudKit: participant.userIdentity.nameComponents?.formatted()
        )
    }

    var cachedDetails: CachedGroupDetails {
        let participants = [share.owner] + members
        return CachedGroupDetails(members: participants.map { participant in
            let isYou = isCurrentUser(participant)
            let role = participant.role == .owner ? "Owner" :
                participant.acceptanceStatus == .accepted ? "Member" : "Invited"
            let fallback = participant.role == .owner ? "Group Owner" :
                participant.acceptanceStatus == .accepted ? "Member" : "Invited Member"
            // Only explicitly entered names are safe to persist. Apple identity names
            // are for live display and may come from Extended Share Access.
            let name = memberDisplayNames[participant.participantID]
            return CachedGroupDetails.Member(
                id: participant.participantID,
                name: name.map { isYou ? "\($0) (You)" : $0 } ?? (isYou ? "You" : fallback),
                role: name != nil || isYou ? role : nil
            )
        }, savedAt: .now)
    }
}

enum GroupMembershipChange {
    case approve(CKUserIdentity.LookupInfo)
    case deny(CKUserIdentity.LookupInfo)
    case block(CKUserIdentity.LookupInfo)
    case revoke(CKShare.Participant.ID)
    case allowRequests(Bool)
}

enum GroupRepositoryError: LocalizedError {
    case accountChanged, unavailable, accountTemporarilyUnavailable
    case invalidGroup, groupScopeUnavailable, invalidLink, approvalRequired, ownerRequired, requestChanged
    case memberNameNotWritable, memberNameInvalid

    var errorDescription: String? {
        switch self {
        case .accountChanged: "Your iCloud account changed. Refresh Groups and try again."
        case .unavailable: "Sign in to iCloud to use Groups."
        case .accountTemporarilyUnavailable: "Couldn’t verify your iCloud account. Check your connection and try again."
        case .invalidGroup: "This group is unavailable or uses an unsupported format."
        case .groupScopeUnavailable: "Couldn’t verify access to this group. Refresh Groups and try again."
        case .invalidLink: "Enter a Hawaiian Rummy group invitation link."
        case .approvalRequired: "The owner must approve your request before you can join."
        case .ownerRequired: "Only the group owner can do this."
        case .requestChanged: "This request or membership changed. Refresh and try again."
        case .memberNameNotWritable: "You can only change your own display name while you have access to this group."
        case .memberNameInvalid: "Use one line of up to \(GroupMemberDisplayName.maximumLength) characters."
        }
    }
}

struct GroupDiscoveryResult {
    let groups: [GroupSummary]
    var unresolvedRootCount = 0
    var missingPrivateRoots: [GroupSummary.Scope] = []

    var skippedRoots: Int { unresolvedRootCount + missingPrivateRoots.count }

    // The list alone cannot prove that a previously cached scope has disappeared.
    func reconcile(
        cached: [GroupSummary], confirmRemoval: (GroupSummary) async throws -> Bool,
        trace: GroupAccountLaunchDiagnostic.RefreshTrace?
    ) async throws -> (groups: [GroupSummary], incomplete: Bool, duplicates: Int, retainedOmissions: Int) {
        let byID = Dictionary(grouping: groups, by: \.id)
        let found = groups.filter { byID[$0.id]?.count == 1 }
        let scopes = Set(found.map(\.scope))
        var retained: [GroupSummary] = []
        for group in cached where !scopes.contains(group.scope) {
            let scope = group.isOwner ? "Private" : "Shared"
            let target = trace?.isTarget(group.id) == true ? " · test group" : ""
            let removed = try await confirmRemoval(group)
            if !removed { retained.append(group) }
            trace?.record("\(scope) omitted scope\(target) · \(removed ? "removal confirmed" : "cached scope retained")")
        }
        let retainedIDs = Set(retained.map(\.id))
        return (found.filter { !retainedIDs.contains($0.id) } + retained,
                skippedRoots > 0 || found.count != groups.count || !retained.isEmpty,
                groups.count - found.count, retained.count)
    }
}

struct GroupRepository {
    struct DiscoveryDatabase {
        let listZones: () async throws -> [CKRecordZone]
        let fetchRoot: (CKRecord.ID) async throws -> CKRecord

        init(listZones: @escaping () async throws -> [CKRecordZone],
             fetchRoot: @escaping (CKRecord.ID) async throws -> CKRecord) {
            self.listZones = listZones
            self.fetchRoot = fetchRoot
        }

        init(_ database: CKDatabase) {
            self.init(listZones: { try await database.allRecordZones() },
                      fetchRoot: { try await database.record(for: $0) })
        }
    }

    private static let zonePrefix = "RummyGroup-"
    private static let rootName = "group"
    private static let memberNamePrefix = "member-name-"
    private static let accountNamePrefix = memberNamePrefix + "account-"
    #if DEBUG
    private static let logger = Logger(subsystem: "com.davidruthven.hawiian-rummy-scorekeeper", category: "GroupDisplayNames")
    #endif
    private let container: CKContainer

    init(containerIdentifier: String) {
        container = CKContainer(identifier: containerIdentifier)
    }

    func accountID(diagnostic: GroupAccountLaunchDiagnostic? = nil) async throws -> String {
        let status = try await GroupAccountLaunchDiagnostic.measure(
            .accountStatus, diagnostic: diagnostic, describe: GroupAccountLaunchDiagnostic.statusName
        ) {
            try await container.accountStatus()
        }
        if status != .available { diagnostic?.skipUserRecordID() }
        switch status {
        case .available:
            return try await GroupAccountLaunchDiagnostic.measure(
                .userRecordID, diagnostic: diagnostic, describe: { account in
                    diagnostic?.compareAccount(account)
                    return "Succeeded"
                }
            ) {
                try await container.userRecordID().recordName
            }
        case .noAccount, .restricted: throw GroupRepositoryError.unavailable
        default: throw GroupRepositoryError.accountTemporarilyUnavailable
        }
    }

    func verifyAccount(_ account: String) async throws {
        guard try await accountID() == account else { throw GroupRepositoryError.accountChanged }
    }

    func discover() async throws -> [GroupSummary] { try await discoverGroups().groups }

    func discoverGroups(
        trace: GroupAccountLaunchDiagnostic.RefreshTrace? = nil,
        scan: GroupRefreshDiagnostics.DiscoveryScan? = nil
    ) async throws -> GroupDiscoveryResult {
        try await Self.discoverGroups(privateDatabase: .init(container.privateCloudDatabase),
                                      sharedDatabase: .init(container.sharedCloudDatabase), trace: trace, scan: scan)
    }

    static func discoverGroups(
        privateDatabase: DiscoveryDatabase, sharedDatabase: DiscoveryDatabase,
        trace: GroupAccountLaunchDiagnostic.RefreshTrace? = nil,
        scan: GroupRefreshDiagnostics.DiscoveryScan? = nil
    ) async throws -> GroupDiscoveryResult {
        async let owned = discover(in: privateDatabase, scope: .privateDatabase, trace: trace, scan: scan)
        async let joined = discover(in: sharedDatabase, scope: .sharedDatabase, trace: trace, scan: scan)
        let results = try await (owned, joined)
        let (privateResult, sharedResult) = results
        let groups = (privateResult.groups + sharedResult.groups).sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
        return GroupDiscoveryResult(groups: groups,
                                    unresolvedRootCount: privateResult.unresolvedRootCount + sharedResult.unresolvedRootCount,
                                    missingPrivateRoots: privateResult.missingPrivateRoots)
    }

    func confirmGroupRemoval(_ group: GroupSummary, account: String) async throws -> Bool {
        do {
            _ = try await verifiedMembership(for: group, account: account)
            return false
        } catch GroupRosterError.accessLost {
            return true
        }
    }

    func create(
        name: String, displayName: String, id: UUID, account: String,
        authorizeMutation: () async throws -> Void
    ) async throws -> GroupSummary {
        let memberName = try validatedMemberName(displayName)
        let database = container.privateCloudDatabase
        let zone = CKRecordZone(zoneName: Self.zoneName(id))
        let rootID = CKRecord.ID(recordName: Self.rootName, zoneID: zone.zoneID)

        // Keep the same identity when retrying after an ambiguous server response.
        if let existing = try await existingRoot(rootID, in: database) {
            let group = try Self.summary(for: existing, isOwner: true)
            let details = try await details(for: group, account: account)
            guard let url = details.share.url else { throw GroupRepositoryError.invalidGroup }
            try await publishInvitationURL(url, on: existing, authorizeMutation: authorizeMutation)
            return group
        }

        try await authorizeMutation()
        _ = try await database.save(zone)
        let root = CKRecord(recordType: GroupRecordTypes.group, recordID: rootID)
        root["groupID"] = id.uuidString
        root["name"] = name
        root["createdAt"] = Date.now
        root["schemaVersion"] = 1

        let share = CKShare(rootRecord: root)
        share[CKShare.SystemFieldKey.title] = name
        #if canImport(UIKit)
        share[CKShare.SystemFieldKey.thumbnailImageData] = UIImage(resource: .groupInvitationIcon).pngData()
        #endif
        share.publicPermission = .none
        share.allowsAccessRequests = true

        try await authorizeMutation()
        var records: [CKRecord] = [root, share]
        if !memberName.isEmpty { records.append(makeNameRecord(memberName, account: account, root: rootID)) }
        let result = try await database.modifyRecords(
            saving: records, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true
        )
        for record in records {
            guard let saved = result.saveResults[record.recordID] else { throw GroupRepositoryError.invalidGroup }
            _ = try saved.get()
        }
        guard let savedRoot = try result.saveResults[rootID]?.get(),
              let savedShare = try result.saveResults[share.recordID]?.get() as? CKShare,
              let url = savedShare.url, savedShare.publicPermission == .none else {
            throw GroupRepositoryError.invalidGroup
        }
        try await publishInvitationURL(url, on: savedRoot, authorizeMutation: authorizeMutation)
        return try Self.summary(for: savedRoot, isOwner: true)
    }

    func details(for group: GroupSummary, account: String) async throws -> GroupDetails {
        let (root, share, _) = try await verifiedMembership(for: group, account: account)
        var invitationURL = share.url
        // A member may receive a share with restricted fields. Verify the link from the
        // shared root before surfacing it, since group writers can edit that record.
        if invitationURL == nil, let value = root["invitationURL"] as? String,
           let url = GroupsModel.invitationURL(from: value),
           let metadata = try? await container.shareMetadata(for: url),
           acceptsMetadata(metadata), metadata.share.recordID == share.recordID,
           metadata.hierarchicalRootRecordID == root.recordID {
            invitationURL = url
        }
        return try GroupDetails(
            group: Self.summary(for: root, isOwner: group.isOwner), share: share, invitationURL: invitationURL
        )
    }

    private func groupShare(for group: GroupSummary) async throws -> (CKRecord, CKShare?) {
        let database = database(for: group)
        let trace = GroupAccountLaunchDiagnostic.activeTrace
        let scope = group.isOwner ? "Private" : "Shared"
        var stage = "group root fetch"
        do {
            let root = try await database.record(for: rootID(for: group))
            guard let shareID = root.share?.recordID else {
                trace?.record("\(scope) group root has no share · test group \(trace?.isTarget(group.id) == true ? "yes" : "unknown or other")")
                return (root, nil)
            }
            stage = "share fetch"
            return (root, try await database.record(for: shareID) as? CKShare)
        } catch {
            trace?.record("\(scope) \(stage) failed · \(GroupAccountLaunchDiagnostic.errorCode(error)) · test group \(trace?.isTarget(group.id) == true ? "yes" : "unknown or other")")
            throw error
        }
    }

    func roster(for group: GroupSummary, account: String) -> GroupRoster {
        let root = rootID(for: group)
        let verify = { try await self.verifyAccount(account) }
        return GroupRoster(
            groupID: group.id, root: root,
            store: GroupRosterCloudStore(database: database(for: group), root: root, verifyAccount: verify),
            authorize: { try await self.rosterAccess(for: group, account: account) },
            verifyAccount: verify
        )
    }

    func cloudStore(for group: GroupSummary, account: String) -> GroupCloudStore {
        GroupCloudStore(database: database(for: group), zoneID: rootID(for: group).zoneID,
                        verifyAccount: { try await self.verifyAccount(account) })
    }

    private func rosterAccess(for group: GroupSummary, account: String) async throws -> GroupRosterAccess {
        try await verifiedMembership(for: group, account: account).access
    }

    func gameManagementShare(for group: GroupSummary, account: String) async throws -> CKShare {
        let (_, share, access) = try await verifiedMembership(for: group, account: account)
        try access.requireOwner()
        return share
    }

    private func verifiedMembership(
        for group: GroupSummary, account: String
    ) async throws -> (root: CKRecord, share: CKShare, access: GroupRosterAccess) {
        try await Self.verifiedMembership(for: group, account: account, expectedRoot: rootID(for: group),
                                          verify: verifyAccount, fetch: groupShare)
    }

    static func verifiedMembership(
        for group: GroupSummary, account: String, expectedRoot: CKRecord.ID,
        verify: (String) async throws -> Void, fetch: (GroupSummary) async throws -> (CKRecord, CKShare?)
    ) async throws -> (root: CKRecord, share: CKShare, access: GroupRosterAccess) {
        try await verify(account)
        let root: CKRecord
        let fetchedShare: CKShare?
        do {
            (root, fetchedShare) = try await fetch(group)
        } catch where Self.isConfirmedGroupAbsence(error) {
            try await verify(account)
            throw GroupRosterError.accessLost
        }
        try await verify(account)
        guard root.recordID == expectedRoot,
              try Self.summary(for: root, isOwner: group.isOwner).id == group.id else {
            throw GroupRepositoryError.invalidGroup
        }
        guard let shareID = root.share?.recordID else { throw GroupRosterError.accessLost }
        guard let share = fetchedShare, share.recordID == shareID, shareID.zoneID == root.recordID.zoneID,
              share.publicPermission == .none else { throw GroupRepositoryError.invalidGroup }
        guard let participant = share.currentUserParticipant,
              participant.role == .owner || participant.acceptanceStatus == .accepted else {
            throw GroupRosterError.accessLost
        }
        let isOwner = participant.role == .owner
        guard isOwner == group.isOwner else { throw GroupRepositoryError.invalidGroup }
        // These roles govern app actions. A read/write participant has broader CloudKit permissions.
        let role: GroupRosterAccess.Role = isOwner ? .owner : participant.permission == .readWrite ? .editor : .reader
        return (root, share, GroupRosterAccess(role: role, groupID: group.id, account: account,
                                        participantID: participant.participantID))
    }

    // Use only for errors from a direct lookup of the expected group root or share.
    static func isConfirmedGroupAbsence(_ error: Error) -> Bool {
        guard let code = (error as? CKError)?.code else { return false }
        return [.zoneNotFound, .unknownItem, .permissionFailure].contains(code)
    }

    func loadMemberDisplayNames(in details: GroupDetails, account: String) async -> GroupDetails {
        var updated = details
        let root = rootID(for: details.group)
        let participants = [details.share.owner] + details.members.filter { $0.acceptanceStatus == .accepted }
        do {
            let records = try await memberNameRecords(in: root, database: database(for: details.group))
            for participant in participants {
                let isYou = details.isCurrentUser(participant)
                let userID = isYou ? account : participant.role == .owner ? root.zoneID.ownerName :
                    participant.userIdentity.userRecordID?.recordName
                if let record = latestNameRecord(
                    for: participant, account: userID, viewer: account, in: records
                ),
                   let name = GroupMemberDisplayName.visibleName(record["displayName"] as? String) {
                    updated.memberDisplayNames[participant.participantID] = name
                    if isYou, let current = details.share.currentUserParticipant {
                        updated.memberDisplayNames[current.participantID] = name
                    }
                }
            }
            #if DEBUG
            Self.logger.debug("Read \(records.count, privacy: .public) member name records, resolved \(updated.memberDisplayNames.count, privacy: .public) names; owner view: \(details.group.isOwner, privacy: .public)")
            #endif
        } catch {
            // Optional names should never prevent reading the share or managing memberships.
            updated.memberNamesUnavailable = true
            #if DEBUG
            Self.logger.error("Member name fetch failed; error code: \((error as NSError).code, privacy: .public)")
            #endif
        }
        return updated
    }

    func saveMyDisplayName(_ input: String, in group: GroupSummary, account: String) async throws {
        let name = try validatedMemberName(input)
        try await verifyAccount(account)
        let current = try await details(for: group, account: account)
        // CloudKit identifies this participant for the current session. Its exposed
        // identity can be an alias and need not match the container account record ID.
        guard current.canEditMyDisplayName, let participant = current.share.currentUserParticipant else {
            throw GroupRepositoryError.memberNameNotWritable
        }

        let root = rootID(for: current.group)
        let database = database(for: group)
        let records = try await memberNameRecords(in: root, database: database)
        let record: CKRecord
        if let existing = latestNameRecord(for: participant, account: account, viewer: account, in: records) {
            record = existing
        } else {
            if name.isEmpty { return }
            record = makeNameRecord(name, account: account, root: root)
        }
        try await verifyAccount(account)
        record["displayName"] = name
        let result = try await database.modifyRecords(
            saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true
        )
        guard let saved = result.saveResults[record.recordID] else { throw GroupRepositoryError.invalidGroup }
        _ = try saved.get()
    }

    private func validatedMemberName(_ input: String) throws -> String {
        let name = GroupMemberDisplayName.trimmed(input)
        guard name.isEmpty || GroupMemberDisplayName.visibleName(name) != nil else {
            throw GroupRepositoryError.memberNameInvalid
        }
        return name
    }

    private func makeNameRecord(_ name: String, account: String, root: CKRecord.ID) -> CKRecord {
        let key = nameRecordKey(for: account, prefix: Self.accountNamePrefix)
        let id = CKRecord.ID(recordName: key, zoneID: root.zoneID)
        let record = CKRecord(recordType: GroupRecordTypes.memberDisplayName, recordID: id)
        record.setParent(root)
        record["displayName"] = name
        return record
    }

    private func nameRecordKey(for identity: String, prefix: String) -> String {
        prefix + SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func memberNameRecords(in root: CKRecord.ID, database: CKDatabase) async throws -> [CKRecord] {
        // Read the same shared children in the owner's private database and the member's shared database.
        // Existing records can then be found using their CloudKit creator even if a participant key differs.
        var records: [CKRecord.ID: CKRecord] = [:]
        var token: CKServerChangeToken?
        while true {
            let page = try await database.recordZoneChanges(inZoneWith: root.zoneID, since: token)
            for (id, result) in page.modificationResultsByID where id.recordName.hasPrefix(Self.memberNamePrefix) {
                let record = try result.get().record
                if Self.isMemberNameRecord(record, in: root) { records[id] = record }
            }
            for deletion in page.deletions { records.removeValue(forKey: deletion.recordID) }
            guard page.moreComing else { return Array(records.values) }
            token = page.changeToken
        }
    }

    private static func isMemberNameRecord(_ record: CKRecord, in root: CKRecord.ID) -> Bool {
        // This fetch is already scoped to the verified group zone. CloudKit may represent
        // the zone owner differently in the private and shared databases.
        record.recordType == GroupRecordTypes.memberDisplayName &&
            record.parent?.recordID.recordName == root.recordName &&
            record.parent?.recordID.zoneID.zoneName == root.zoneID.zoneName
    }

    private func latestNameRecord(
        for participant: CKShare.Participant, account: String?, viewer: String, in records: [CKRecord]
    ) -> CKRecord? {
        let accountKey = account.map { nameRecordKey(for: $0, prefix: Self.accountNamePrefix) }
        let legacyKey = nameRecordKey(for: participant.participantID, prefix: Self.memberNamePrefix)
        return records.filter {
            GroupMemberDisplayName.matchesRecord(
                directMatch: $0.recordID.recordName == accountKey || $0.recordID.recordName == legacyKey,
                account: account,
                creator: Self.memberNameAccountID($0.creatorUserRecordID?.recordName, viewer: viewer),
                lastEditor: Self.memberNameAccountID($0.lastModifiedUserRecordID?.recordName, viewer: viewer)
            )
        }.max {
            let lhs = $0.modificationDate ?? .distantPast
            let rhs = $1.modificationDate ?? .distantPast
            return lhs == rhs ? $0.recordID.recordName < $1.recordID.recordName : lhs < rhs
        }
    }

    static func memberNameAccountID(_ recordName: String?, viewer: String) -> String? {
        recordName == CKCurrentUserDefaultName ? viewer : recordName
    }

    func changeMembership(_ change: GroupMembershipChange, group: GroupSummary, account: String) async throws {
        let details = try await ownerDetails(for: group, account: account)
        let share = details.share
        switch change {
        case .approve(let lookup):
            _ = try requester(lookup, in: share)
            let result = try await container.shareParticipants(for: [lookup])
            guard let participant = try result[lookup]?.get() else { throw GroupRepositoryError.requestChanged }
            participant.role = .privateUser
            participant.permission = .readWrite
            share.addParticipant(participant)
        case .deny(let lookup):
            share.denyRequesters([try requester(lookup, in: share)])
        case .block(let lookup):
            share.blockRequesters([try requester(lookup, in: share)])
        case .revoke(let id):
            guard let participant = details.members.first(where: { $0.participantID == id }) else {
                throw GroupRepositoryError.requestChanged
            }
            share.removeParticipant(participant)
        case .allowRequests(let enabled):
            share.allowsAccessRequests = enabled
        }
        try await verifyAccount(account)
        _ = try await container.privateCloudDatabase.save(share)
    }

    func leave(_ group: GroupSummary, account: String) async throws {
        guard !group.isOwner else { throw GroupRepositoryError.invalidGroup }
        let details = try await self.details(for: group, account: account)
        try await verifyAccount(account)
        _ = try await container.sharedCloudDatabase.deleteRecord(withID: details.share.recordID)
    }

    func delete(_ group: GroupSummary, account: String) async throws {
        _ = try await ownerDetails(for: group, account: account)
        try await verifyAccount(account)
        _ = try await container.privateCloudDatabase.deleteRecordZone(withID: rootID(for: group).zoneID)
    }

    func requestAccess(to url: URL, account: String) async throws {
        try await verifyAccount(account)
        do {
            let results = try await container.requestShareAccess(for: [url])
            guard let result = results[url] else { throw GroupRepositoryError.invalidLink }
            try result.get()
        } catch where Self.invitationError(error, for: url)?.code == .participantAlreadyInvited {
            // A prior request or invitation can already have been approved.
            // The normal refresh still verifies and accepts the private share.
        }
    }

    func invitationMetadata(for url: URL) async throws -> CKShare.Metadata {
        do {
            return try await container.shareMetadata(for: url)
        } catch {
            let cloud = Self.invitationError(error, for: url)
            throw cloud ?? error
        }
    }

    private static func invitationError(_ error: Error, for url: URL) -> CKError? {
        guard let cloud = error as? CKError else { return nil }
        return (cloud.partialErrorsByItemID?[url] as? CKError) ?? cloud
    }

    func acceptsMetadata(_ metadata: CKShare.Metadata) -> Bool {
        Self.isGroupInvitation(container: container.containerIdentifier, from: metadata.containerIdentifier,
                               root: metadata.hierarchicalRootRecordID)
    }

    func resolveNativeInvitation(_ metadata: CKShare.Metadata) async throws -> CKShare.Metadata {
        guard acceptsMetadata(metadata), let url = metadata.share.url else { throw GroupRepositoryError.invalidLink }
        // Resolve the link through the verified app container before using system-delivered metadata.
        let current = try await invitationMetadata(for: url)
        guard acceptsMetadata(current), current.share.publicPermission == .none,
              current.share.recordID == metadata.share.recordID,
              current.hierarchicalRootRecordID == metadata.hierarchicalRootRecordID else {
            throw GroupRepositoryError.invalidLink
        }
        return current
    }

    static func isGroupInvitation(container: String?, from invitationContainer: String, root: CKRecord.ID?) -> Bool {
        guard let container, invitationContainer == container, let root else { return false }
        return root.recordName == Self.rootName && Self.groupID(in: root.zoneID) != nil
    }

    func accept(_ metadata: CKShare.Metadata, account: String) async throws -> UUID {
        guard acceptsMetadata(metadata), metadata.share.publicPermission == .none,
              let zone = metadata.hierarchicalRootRecordID?.zoneID,
              let groupID = Self.groupID(in: zone) else {
            throw GroupRepositoryError.invalidLink
        }
        try await verifyAccount(account)
        switch metadata.participantStatus {
        case .pending: _ = try await container.accept(metadata)
        case .accepted: break
        default: throw GroupRepositoryError.approvalRequired
        }
        return groupID
    }

    private static func discover(
        in database: DiscoveryDatabase, scope: GroupRefreshDiagnostics.DiscoveryScan.Database,
        trace: GroupAccountLaunchDiagnostic.RefreshTrace?, scan: GroupRefreshDiagnostics.DiscoveryScan?
    ) async throws -> GroupDiscoveryResult {
        let isOwner = scope == .privateDatabase
        let label = isOwner ? "Private" : "Shared"
        let zones: [CKRecordZone]
        do {
            trace?.record("\(label) zone list started")
            zones = try await database.listZones()
        } catch {
            scan?.record(failureReason(error), in: scope, error: error)
            trace?.record("\(label) zone list failed · \(GroupAccountLaunchDiagnostic.errorCode(error))")
            throw error
        }
        let groupZones = zones.compactMap { zone in
            groupID(in: zone.zoneID).map { (zone: zone.zoneID, groupID: $0) }
        }
        scan?.listed(groupZones.count, in: scope)
        if let trace {
            let listed = trace.knowsTarget
                ? (groupZones.contains { trace.isTarget($0.groupID) } ? "yes" : "no")
                : "test group not identified yet"
            trace.record("\(label) zone list returned \(groupZones.count) group zone(s) · test zone listed \(listed)")
        }
        var groups: [GroupSummary] = []
        var unresolvedRootCount = 0
        var missingPrivateRoots: [GroupSummary.Scope] = []
        for (zone, groupID) in groupZones {
            try Task.checkCancellation()
            let id = CKRecord.ID(recordName: rootName, zoneID: zone)
            do {
                let root = try await database.fetchRoot(id)
                guard root.recordID == id else { throw GroupRepositoryError.invalidGroup }
                let group = try summary(for: root, isOwner: isOwner)
                guard root.share != nil else {
                    unresolvedRootCount += 1
                    scan?.record(.missingShareReferences, in: scope, skipped: true)
                    trace?.skipped("\(label) group root", groupID: groupID, reason: "share reference absent")
                    continue
                }
                groups.append(group)
                scan?.record(.validGroups, in: scope)
            } catch let error as CKError where error.code == .unknownItem && isOwner {
                if zone.zoneName == zoneName(groupID) {
                    missingPrivateRoots.append(.init(id: groupID, zoneOwner: zone.ownerName, isOwner: true))
                } else {
                    unresolvedRootCount += 1
                }
                scan?.record(.missingRoots, in: scope, error: error, skipped: true)
                trace?.skipped("\(label) group root fetch", groupID: groupID, reason: GroupAccountLaunchDiagnostic.errorCode(error))
            } catch {
                let outcome = failureReason(error)
                let reason = GroupAccountLaunchDiagnostic.errorCode(error)
                if outcome == .missingZones || (!isOwner && GroupsModel.isAccessLoss(error)) {
                    unresolvedRootCount += 1
                    scan?.record(outcome, in: scope, error: error, skipped: true)
                    trace?.skipped("\(label) group root fetch", groupID: groupID, reason: reason)
                    continue
                }
                scan?.record(outcome, in: scope, error: error)
                let stage = outcome == .invalidRoots ? "group root validation" : "group root fetch"
                trace?.record("\(label) \(stage) failed · \(reason) · test group \(trace?.isTarget(groupID) == true ? "yes" : "unknown or other")")
                throw error
            }
        }
        trace?.record("\(label) discovery returned · \(GroupAccountLaunchDiagnostic.groupSummary(groups))")
        return GroupDiscoveryResult(groups: groups, unresolvedRootCount: unresolvedRootCount,
                                    missingPrivateRoots: missingPrivateRoots)
    }

    private static func failureReason(_ error: Error) -> GroupRefreshDiagnostics.DiscoveryScan.Reason {
        if case GroupRepositoryError.invalidGroup = error { return .invalidRoots }
        if error is CancellationError { return .cancelled }
        return switch (error as? CKError)?.code {
        case .unknownItem: .missingRoots
        case .zoneNotFound: .missingZones
        case .permissionFailure: .permissionFailures
        case .participantMayNeedVerification: .participantVerificationRequired
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy, .serverResponseLost:
            .transientFailures
        case .operationCancelled: .cancelled
        default: .otherFailures
        }
    }

    private func existingRoot(_ id: CKRecord.ID, in database: CKDatabase) async throws -> CKRecord? {
        do {
            return try await database.record(for: id)
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
            return nil
        }
    }

    private func publishInvitationURL(
        _ url: URL, on root: CKRecord, authorizeMutation: () async throws -> Void
    ) async throws {
        guard root["invitationURL"] as? String != url.absoluteString else { return }
        root["invitationURL"] = url.absoluteString
        try await authorizeMutation()
        _ = try await container.privateCloudDatabase.save(root)
    }

    private static func summary(for root: CKRecord, isOwner: Bool) throws -> GroupSummary {
        let zone = root.recordID.zoneID
        guard root.recordType == GroupRecordTypes.group,
              root.recordID.recordName == Self.rootName,
              let id = Self.groupID(in: zone),
              let rawID = root["groupID"] as? String, UUID(uuidString: rawID) == id,
              let name = root["name"] as? String,
              root["schemaVersion"] as? Int == 1 else {
            throw GroupRepositoryError.invalidGroup
        }
        return GroupSummary(id: id, zoneOwner: zone.ownerName, name: name, isOwner: isOwner)
    }

    private func ownerDetails(for group: GroupSummary, account: String) async throws -> GroupDetails {
        guard group.isOwner else { throw GroupRepositoryError.ownerRequired }
        return try await details(for: group, account: account)
    }

    private func requester(_ lookup: CKUserIdentity.LookupInfo, in share: CKShare) throws -> CKShare.AccessRequester {
        guard let requester = share.requesters.first(where: { $0.participantLookupInfo == lookup }) else {
            throw GroupRepositoryError.requestChanged
        }
        return requester
    }

    static func databaseScope(for group: GroupSummary) -> CKDatabase.Scope {
        group.isOwner ? .private : .shared
    }

    private func database(for group: GroupSummary) -> CKDatabase {
        container.database(with: Self.databaseScope(for: group))
    }

    private func rootID(for group: GroupSummary) -> CKRecord.ID {
        let zone = CKRecordZone.ID(zoneName: Self.zoneName(group.id), ownerName: group.zoneOwner)
        return CKRecord.ID(recordName: Self.rootName, zoneID: zone)
    }

    private static func zoneName(_ id: UUID) -> String { zonePrefix + id.uuidString }

    private static func groupID(in zone: CKRecordZone.ID) -> UUID? {
        guard zone.zoneName.hasPrefix(zonePrefix) else { return nil }
        return UUID(uuidString: String(zone.zoneName.dropFirst(zonePrefix.count)))
    }
}

#if DEBUG
@MainActor
@Observable
final class GroupAccountLaunchDiagnostic {
    struct TraceEvent: Identifiable {
        let id: Int
        let text: String
        let scoringAccount: String?
        let journalScope: GroupGameJournal.Scope?
    }

    final class RefreshTrace {
        private let diagnostic: GroupAccountLaunchDiagnostic
        private let number: Int
        private var targetIDs: Set<UUID> = []

        init(diagnostic: GroupAccountLaunchDiagnostic, number: Int) {
            self.diagnostic = diagnostic
            self.number = number
        }

        func identifyTarget(account: String, groups: [GroupSummary]) {
            diagnostic.identifyTarget(account: account, groups: groups)
            targetIDs = diagnostic.targetGroupIDs
        }

        var knowsTarget: Bool { !targetIDs.isEmpty }

        func isTarget(_ id: UUID) -> Bool { targetIDs.contains(id) }

        func skipped(_ stage: String, groupID: UUID, reason: String) {
            record("\(stage) skipped · \(reason) · test group \(isTarget(groupID) ? "yes" : "unknown or other")")
        }

        func record(_ message: String) { diagnostic.record("Refresh \(number) · \(message)") }
    }

    enum Mode: String, CaseIterable {
        case off, baseline, offline

        var title: String {
            switch self {
            case .off: "Off"
            case .baseline: "Online Baseline"
            case .offline: "Offline Lookup"
            }
        }
    }

    enum Lookup: String {
        case accountStatus, userRecordID
    }

    struct LookupResult {
        let summary: String
        var elapsedMs: Int64?
        var error: String?
    }

    enum CacheResult {
        case read(groupsPresent: Bool), unavailable, failed, reusedInMemory, notAttempted

        var title: String {
            switch self {
            case .read(let present): present ? "Read using resolved account · groups found" : "Read using resolved account · no groups"
            case .unavailable: "Couldn’t open the disk cache for the resolved account"
            case .failed: "Couldn’t read the disk cache for the resolved account"
            case .reusedInMemory: "Reused in-memory snapshot"
            case .notAttempted: "Not attempted"
            }
        }

        var logDetails: String {
            switch self {
            case .read(let present): "result=read source=resolved-account groupsPresent=\(present)"
            case .unavailable: "result=unavailable source=resolved-account"
            case .failed: "result=failed source=resolved-account"
            case .reusedInMemory: "result=reused-in-memory"
            case .notAttempted: "result=not-attempted"
            }
        }
    }

    static let shared = GroupAccountLaunchDiagnostic()
    static var activeTrace: GroupAccountLaunchDiagnostic? { shared.mode == .off ? nil : shared }
    static let nextLaunchModeKey = "debug.groupAccountDiagnostic.nextLaunchMode"
    private static let baselineKey = "debug.groupAccountDiagnostic.baselineDigest"
    let mode: Mode
    let usesLaunchEnvironment: Bool
    let refreshTimeline = GroupRefreshDiagnostics()
    private(set) var lookups: [Lookup: LookupResult] = [:]
    private(set) var comparison = "unknown"
    private(set) var cacheResult: CacheResult?
    private(set) var traceEvents: [TraceEvent] = []
    private var eventNumber = 0
    private var refreshNumber = 0
    private var targetGroupIDs: Set<UUID> = []
    @ObservationIgnored private var journalNumbers: [UUID: Int] = [:]
    private let preferences: UserDefaults
    private let baseline: String?
    private var started = false
    private var lookupStarted = false
    private var baselineRecorded = false
    private var finished = false

    private convenience init() {
        let preferences = UserDefaults.standard
        let launchMode = ProcessInfo.processInfo.environment["RUMMY_GROUP_ACCOUNT_DIAGNOSTIC"].flatMap(Mode.init(rawValue:))
        let savedMode = preferences.string(forKey: Self.nextLaunchModeKey).flatMap(Mode.init(rawValue:))
        self.init(mode: launchMode ?? savedMode ?? .off, preferences: preferences, usesLaunchEnvironment: launchMode != nil)
    }

    init(mode: Mode, preferences: UserDefaults, usesLaunchEnvironment: Bool = false) {
        self.mode = mode
        self.preferences = preferences
        self.usesLaunchEnvironment = usesLaunchEnvironment
        baseline = mode == .baseline ? nil : preferences.string(forKey: Self.baselineKey)
    }

    var baselineStatus: String {
        if baselineRecorded { return "Recorded" }
        if mode == .baseline { return finished ? "Not recorded" : "Waiting for online verification" }
        return baseline == nil ? "Missing" : "Present"
    }

    func startRefresh(pendingOnly: Bool, groups: [GroupSummary]) -> RefreshTrace {
        refreshNumber += 1
        let trace = RefreshTrace(diagnostic: self, number: refreshNumber)
        trace.record("\(pendingOnly ? "Invitation refresh" : "Groups refresh") started · memory \(Self.groupSummary(groups))")
        return trace
    }

    private func identifyTarget(account: String, groups: [GroupSummary]) {
        // Remember only the disposable test group's identity so a later launch can recognize
        // its journal after the group disappears from the Groups cache.
        let key = "debug.groupAccountDiagnostic.testGroups.\(Self.digest(account))"
        let known = Set((UserDefaults.standard.stringArray(forKey: key) ?? []).compactMap(UUID.init(uuidString:)))
        let current = Set(groups.filter { $0.name == Self.targetName }.map(\.id))
        targetGroupIDs = known.union(current)
        if targetGroupIDs != known {
            UserDefaults.standard.set(targetGroupIDs.map(\.uuidString).sorted(), forKey: key)
        }
    }

    func forgetTargetContext() { targetGroupIDs = [] }

    var knowsTarget: Bool { !targetGroupIDs.isEmpty }

    func isTarget(_ id: UUID) -> Bool { targetGroupIDs.contains(id) }

    func recordJournal(_ entry: GroupGameJournal.Entry, outcome: String) {
        if entry.needsReview {
            record("A local scoring journal needs review.", journalScope: entry.scope)
            return
        }
        let game = entry.scope.gameID
        let number = journalNumbers[game] ?? journalNumbers.count + 1
        journalNumbers[game] = number
        record("Journal \(number) · \(isTarget(entry.scope.groupID) ? "test group" : "other or unidentified group") · eligible \(entry.isEligible ? "yes" : "no") · \(entry.operations.count) queued operation(s) · \(outcome)",
               journalScope: entry.scope)
    }

    static let targetName = "Game-Verification-3B1"

    static func groupSummary(_ groups: [GroupSummary]) -> String {
        "\(groups.count) group(s) · test group \(groups.contains { $0.name == targetName } ? "present" : "absent")"
    }

    static func errorCode(_ error: Error) -> String {
        if let cloud = error as? CKError {
            let partial = Set((cloud.partialErrorsByItemID ?? [:]).values.compactMap { ($0 as? CKError)?.code.rawValue })
            let details = partial.isEmpty ? "" : " · item codes \(partial.sorted().map(String.init).joined(separator: ", "))"
            return "CKError(\(cloud.code.rawValue))\(details)"
        }
        if let repository = error as? GroupRepositoryError { return "\(repository)" }
        if let roster = error as? GroupRosterError { return "\(roster)" }
        if let game = error as? GroupGameError { return "\(game)" }
        if error is CancellationError { return "Cancelled" }
        return "Non-CloudKit error"
    }

    func record(_ message: String, scoringAccount: String? = nil, journalScope: GroupGameJournal.Scope? = nil) {
        eventNumber += 1
        traceEvents.append(TraceEvent(id: eventNumber, text: message, scoringAccount: scoringAccount, journalScope: journalScope))
        if traceEvents.count > 160 { traceEvents.removeFirst(traceEvents.count - 160) }
    }

    func begin() -> GroupAccountLaunchDiagnostic? {
        guard !started else { return nil }
        started = true
        guard mode != .off else { return nil }
        if mode == .baseline { preferences.removeObject(forKey: Self.baselineKey) }
        log("first Groups refresh mode=\(mode.rawValue) baseline=\(baseline == nil ? "missing" : "present")")
        return self
    }

    func takeInitialLookup() -> GroupAccountLaunchDiagnostic? {
        guard !lookupStarted else { return nil }
        lookupStarted = true
        return self
    }

    static func measure<Value>(
        _ stage: Lookup, diagnostic: GroupAccountLaunchDiagnostic?, describe: (Value) -> String,
        lookup: () async throws -> Value
    ) async rethrows -> Value {
        guard let diagnostic else { return try await lookup() }
        diagnostic.lookups[stage] = LookupResult(summary: "In progress")
        diagnostic.log("\(stage.rawValue) result=started")
        let start = ContinuousClock.now
        do {
            let value = try await lookup()
            let elapsed = elapsedMilliseconds(since: start)
            let summary = describe(value)
            diagnostic.lookups[stage] = LookupResult(summary: summary, elapsedMs: elapsed)
            let result = stage == .accountStatus ? "status=\(summary)" : "comparison=\(diagnostic.comparison)"
            diagnostic.log("\(stage.rawValue) result=success elapsedMs=\(elapsed) \(result)")
            return value
        } catch {
            let cause = (error as? CKError).map { "CKError(\($0.code.rawValue))" } ?? "other"
            let elapsed = elapsedMilliseconds(since: start)
            diagnostic.lookups[stage] = LookupResult(summary: "Failed", elapsedMs: elapsed, error: cause)
            diagnostic.log("\(stage.rawValue) result=failed elapsedMs=\(elapsed) error=\(cause) comparison=unknown")
            if stage == .accountStatus { diagnostic.skipUserRecordID() }
            throw error
        }
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int64 {
        let elapsed = start.duration(to: .now).components
        return elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
    }

    static func statusName(_ status: CKAccountStatus) -> String {
        switch status {
        case .available: ".available"
        case .noAccount: ".noAccount"
        case .restricted: ".restricted"
        case .couldNotDetermine: ".couldNotDetermine"
        case .temporarilyUnavailable: ".temporarilyUnavailable"
        @unknown default: "unrecognized"
        }
    }

    func skipUserRecordID() {
        lookups[.userRecordID] = LookupResult(summary: "Skipped")
        log("userRecordID result=skipped comparison=unknown")
    }

    func compareAccount(_ account: String) {
        guard let baseline else { return }
        comparison = Self.digest(account) == baseline ? "match" : "mismatch"
    }

    func recordOnlineBaseline(account: String) {
        guard mode == .baseline else { return }
        preferences.set(Self.digest(account), forKey: Self.baselineKey)
        baselineRecorded = true
        log("baseline=recorded after CloudKit group discovery and account recheck")
    }

    private static func digest(_ account: String) -> String {
        GroupRoster.digest("debug-group-account-baseline-v1:\(account)")
    }

    func reportCache(_ result: CacheResult) {
        cacheResult = result
        log("cache \(result.logDetails)")
    }

    func finish() {
        finished = true
        if cacheResult == nil { reportCache(.notAttempted) }
        if mode == .baseline && !baselineRecorded { log("baseline=not-recorded") }
    }

    private func log(_ message: String) {
        print("[Group account diagnostic] \(message)")
    }
}
#else
// No Release diagnostic instance exists. These signatures keep instrumentation out of the core workflow.
final class GroupAccountLaunchDiagnostic {
    private init() {}

    final class RefreshTrace {
        private init() {}
        var knowsTarget: Bool { false }
        func identifyTarget(account: String, groups: [GroupSummary]) {}
        func isTarget(_ id: UUID) -> Bool { false }
        func skipped(_ stage: @autoclosure () -> String, groupID: UUID, reason: @autoclosure () -> String) {}
        func record(_ message: @autoclosure () -> String) {}
    }

    enum Lookup { case accountStatus, userRecordID }
    enum CacheResult { case read(groupsPresent: Bool), unavailable, failed, reusedInMemory }

    static let activeTrace: GroupAccountLaunchDiagnostic? = nil
    static func groupSummary(_ groups: [GroupSummary]) -> String { "" }
    static func errorCode(_ error: Error) -> String { "" }
    static func statusName(_ status: CKAccountStatus) -> String { "" }

    static func measure<Value>(
        _ stage: Lookup, diagnostic: GroupAccountLaunchDiagnostic?, describe: (Value) -> String,
        lookup: () async throws -> Value
    ) async rethrows -> Value { try await lookup() }

    var knowsTarget: Bool { false }
    func isTarget(_ id: UUID) -> Bool { false }
    func startRefresh(pendingOnly: Bool, groups: [GroupSummary]) -> RefreshTrace? { nil }
    func forgetTargetContext() {}
    func compareAccount(_ account: String) {}
    func skipUserRecordID() {}
    func takeInitialLookup() -> GroupAccountLaunchDiagnostic? { nil }
    func reportCache(_ result: CacheResult) {}
    func recordOnlineBaseline(account: String) {}
    func finish() {}
    func record(_ message: @autoclosure () -> String, scoringAccount: String? = nil) {}
    func recordJournal(_ entry: GroupGameJournal.Entry, outcome: @autoclosure () -> String) {}
}
#endif
