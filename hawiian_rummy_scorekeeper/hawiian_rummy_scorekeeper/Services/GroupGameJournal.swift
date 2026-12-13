import Foundation
import SwiftData

@Model
final class GroupGameJournalRecord {
    @Attribute(.unique) var key: String
    var namespace: String
    var payload: Data

    init(key: String, namespace: String, payload: Data) {
        self.key = key
        self.namespace = namespace
        self.payload = payload
    }
}

enum GroupGameJournalError: LocalizedError, Equatable {
    case unavailable, staleEditor, invalidEntry, readbackPending

    var errorDescription: String? {
        switch self {
        case .unavailable: "Couldn’t open saved scoring on this device."
        case .staleEditor: "This scorecard changed. Review the latest scores before saving."
        case .invalidEntry: "Couldn’t read saved scoring for this game."
        case .readbackPending: "Waiting for the confirmed shared scores."
        }
    }
}

@MainActor
final class GroupGameJournal {
    struct Namespace: Codable, Hashable {
        let account: String
        let container: String
        let environment: String
    }

    struct Scope: Codable, Hashable, Identifiable {
        let namespace: Namespace
        let groupID: UUID
        let zoneOwner: String
        let isOwner: Bool
        let gameID: UUID

        init(namespace: Namespace, route: GroupGameRoute) {
            self.namespace = namespace
            groupID = route.group.id
            zoneOwner = route.group.zoneOwner
            isOwner = route.group.isOwner
            gameID = route.gameID
        }

        func matches(_ group: GroupSummary) -> Bool {
            groupScope == group.scope
        }

        var groupScope: GroupSummary.Scope { .init(id: groupID, zoneOwner: zoneOwner, isOwner: isOwner) }
        var id: Self { self }
    }

    struct Operation: Codable, Equatable {
        enum State: Codable, Equatable {
            case pendingSync, pendingConfirmation, synced(revision: Int), needsReview
        }

        var request: GroupGameOperation
        let sequence: Int
        let roundNumber: Int
        let createdAt: Date
        var state: State
        var committedVersion: GroupGameVersion?

        var isLocalOnly: Bool {
            (state == .pendingSync || state == .needsReview) &&
                request.expectedVersion == nil && committedVersion == nil
        }
    }

    struct Entry: Codable, Equatable {
        let scope: Scope
        var formatVersion = 1
        var confirmed: GroupGameSnapshot
        var access: GroupRosterAccess
        var isEligible: Bool
        var editID = UUID()
        var lastSequence = 0
        var operations: [Operation] = []
        var replayBlocked: Bool?
        var retryNotBefore: Date?

        var canResume: Bool { isEligible && (confirmed.header.status == .inProgress || !operations.isEmpty) }
        var needsReview: Bool { replayBlocked == true || operations.contains { $0.state == .needsReview } }
        var hasWorkToReview: Bool { needsReview && !operations.isEmpty }
        var syncStatus: String {
            if needsReview { return "Needs review · Local scores kept on this device" }
            return switch operations.first?.state {
            case .pendingConfirmation: "Pending confirmation · \(operations.count) remaining"
            case .synced: "Refreshing shared scores"
            case .pendingSync: "Saved on this device · Waiting to sync (\(operations.count))"
            case .needsReview: "Needs review · Local scores kept on this device"
            case nil: "Synced"
            }
        }

        func scorecard() throws -> GroupGameSnapshot {
            var projected = confirmed
            for operation in operations {
                try GroupGameScoringTransition.apply(operation.request.action, to: &projected, at: operation.createdAt)
            }
            return projected
        }

        mutating func flagUnsentOperations(preserveConfirmation: Bool = false) {
            for index in operations.indices {
                switch operations[index].state {
                case .pendingSync: operations[index].state = .needsReview
                case .pendingConfirmation where !preserveConfirmation: operations[index].state = .needsReview
                case .pendingConfirmation, .synced, .needsReview: break
                }
            }
        }
    }

    struct ResumeItem: Identifiable {
        let route: GroupGameRoute
        let header: GroupGameHeader
        let syncStatus: String

        var id: GroupGameRoute { route }
    }

    struct Game {
        struct RefreshContext: Equatable {
            fileprivate let scope: Scope
            fileprivate let editID: UUID?
        }

        let store: GroupGameJournal
        let scope: Scope

        func load() throws -> Entry? {
            try store.load(scope)
        }

        func refreshContext() throws -> RefreshContext {
            .init(scope: scope, editID: try load()?.editID)
        }

        func recordConfirmed(
            _ snapshot: GroupGameSnapshot, access: GroupRosterAccess, refreshing context: RefreshContext? = nil
        ) throws -> Entry? {
            guard snapshot.header.id == scope.gameID, snapshot.header.groupID == scope.groupID else {
                throw GroupGameJournalError.invalidEntry
            }
            let assigned = access.canAdd && access.isScorekeeper(snapshot.header.scorekeeperKey)
            let eligible = snapshot.header.status == .inProgress && assigned
            return try store.update(scope) { previous in
                if let context, context != RefreshContext(scope: scope, editID: previous?.editID) {
                    throw GroupGameJournalError.staleEditor
                }
                guard var entry = previous else {
                    return eligible ? Entry(scope: scope, confirmed: snapshot, access: access, isEligible: true) : nil
                }
                // Only the replay checkpoint may advance the base of a dirty journal.
                guard entry.operations.isEmpty, snapshot.header.version.revision >= entry.confirmed.header.version.revision,
                      entry.confirmed != snapshot || entry.access != access || entry.isEligible != eligible else { return nil }
                entry.confirmed = snapshot
                entry.access = access
                entry.isEligible = eligible
                return entry
            }
        }

        func prepare(_ operationID: UUID, against version: GroupGameVersion) throws -> GroupGameOperation {
            let saved = try store.update(scope, changesScorecard: false) { previous in
                guard var entry = previous, !entry.needsReview, let head = entry.operations.first,
                      head.request.id == operationID, head.state == .pendingSync,
                      head.request.expectedVersion == nil, entry.confirmed.header.version == version else {
                    throw GroupGameJournalError.staleEditor
                }
                entry.operations[0].request = GroupGameOperation(id: operationID, groupID: scope.groupID,
                    gameID: scope.gameID, expectedVersion: version, action: head.request.action)
                entry.operations[0].state = .pendingConfirmation
                return entry
            }
            guard let request = saved?.operations.first?.request else { throw GroupGameJournalError.invalidEntry }
            return request
        }

        func reviewRejectedSubmission(_ prepared: GroupGameOperation) throws -> Entry? {
            try store.update(scope) { previous in
                guard var entry = previous, !entry.needsReview, let head = entry.operations.first,
                      head.request == prepared, head.state == .pendingConfirmation, head.committedVersion == nil,
                      prepared.expectedVersion == entry.confirmed.header.version else {
                    throw GroupGameJournalError.staleEditor
                }
                entry.operations[0].request = GroupGameOperation(id: prepared.id, groupID: prepared.groupID,
                    gameID: prepared.gameID, expectedVersion: nil, action: prepared.action)
                entry.flagUnsentOperations()
                entry.replayBlocked = true
                return entry
            }
        }

        func append(_ action: GroupGameOperation.Action, editID: UUID, submitImmediately: Bool) throws -> Entry {
            let saved = try store.update(scope) { previous in
                guard var entry = previous, entry.editID == editID else { throw GroupGameJournalError.staleEditor }
                guard entry.canResume, !entry.needsReview else { throw GroupGameError.invalidTransition }
                let now = Date.now
                var projected = try entry.scorecard()
                try GroupGameScoringTransition.apply(action, to: &projected, at: now)
                let sendNow = submitImmediately && entry.operations.isEmpty
                entry.lastSequence += 1
                let request = GroupGameOperation(id: UUID(), groupID: scope.groupID, gameID: scope.gameID,
                                                 expectedVersion: sendNow ? entry.confirmed.header.version : nil,
                                                 action: action)
                let roundNumber: Int
                if case .saveHand(let target, _) = action { roundNumber = target } else { roundNumber = projected.header.roundCount }
                entry.operations.append(Operation(request: request, sequence: entry.lastSequence, roundNumber: roundNumber, createdAt: now,
                                                  state: sendNow ? .pendingConfirmation : .pendingSync))
                return entry
            }
            guard let saved else { throw GroupGameJournalError.invalidEntry }
            return saved
        }

        func discard(_ reviewed: Entry) throws {
            _ = try store.update(scope) { previous in
                guard var entry = previous, entry == reviewed else { throw GroupGameResolutionError.stale }
                guard try GroupGameReviewInspection(entry: entry).resolution == .discard else {
                    throw GroupGameResolutionError.ineligible
                }
                entry.operations.removeAll()
                entry.replayBlocked = nil
                entry.retryNotBefore = nil
                entry.isEligible = false
                return entry
            }
        }

        func recover(_ reviewed: Entry, onto snapshot: GroupGameSnapshot, access: GroupRosterAccess) throws -> Entry {
            guard let saved = try store.update(scope, apply: { previous in
                guard var entry = previous, entry == reviewed else { throw GroupGameResolutionError.stale }
                if let issue = try GroupGameReviewInspection(entry: entry).recoveryIssue(with: snapshot, access: access, scope: scope) {
                    throw issue
                }
                entry.confirmed = snapshot
                entry.access = access
                entry.isEligible = true
                // The original requests are unfrozen. Ordinary replay will prepare them against each confirmed version.
                for index in entry.operations.indices { entry.operations[index].state = .pendingSync }
                entry.replayBlocked = nil
                entry.retryNotBefore = nil
                _ = try entry.scorecard()
                return entry
            }) else { throw GroupGameJournalError.invalidEntry }
            return saved
        }

        func acknowledge(_ receipt: GroupGameReceipt, reviewing reviewed: Entry? = nil) throws -> Entry? {
            try store.update(scope, changesScorecard: false) { previous in
                guard var entry = previous, let head = entry.operations.first else {
                    throw GroupGameJournalError.staleEditor
                }
                if let reviewed {
                    guard entry == reviewed else { throw GroupGameResolutionError.stale }
                    guard try GroupGameReviewInspection(entry: entry).resolution == .checkReceipt else {
                        throw GroupGameResolutionError.ineligible
                    }
                    entry.replayBlocked = true
                } else {
                    guard head.state == .pendingConfirmation else { throw GroupGameJournalError.staleEditor }
                }
                guard head.request.id == receipt.operationID, receipt.gameID == scope.gameID,
                      let version = head.request.expectedVersion, receipt.revision > version.revision,
                      receipt.revision - version.revision == 1,
                      receipt.committedVersion.map({ $0.revision == receipt.revision && !$0.changeTag.isEmpty }) != false else {
                    throw GroupGameJournalError.staleEditor
                }
                entry.operations[0].state = .synced(revision: receipt.revision)
                entry.operations[0].committedVersion = receipt.committedVersion
                return entry
            }
        }

        func checkpoint(
            _ snapshot: GroupGameSnapshot, access: GroupRosterAccess, operationID: UUID, reviewing reviewed: Entry? = nil
        ) throws -> Entry? {
            try store.update(scope) { previous in
                guard var entry = previous, let head = entry.operations.first,
                      head.request.id == operationID, case .synced(let revision) = head.state,
                      snapshot.header.id == scope.gameID, snapshot.header.groupID == scope.groupID else {
                    throw GroupGameJournalError.staleEditor
                }
                if let reviewed {
                    guard entry == reviewed else { throw GroupGameResolutionError.stale }
                    guard try GroupGameReviewInspection(entry: entry).resolution == .refreshSaved else {
                        throw GroupGameResolutionError.ineligible
                    }
                } else {
                    guard !entry.needsReview else { throw GroupGameJournalError.staleEditor }
                }
                let version = snapshot.header.version
                guard version.revision >= revision else { throw GroupGameJournalError.readbackPending }
                let assigned = access.canAdd && access.isScorekeeper(snapshot.header.scorekeeperKey)
                let eligible = assigned && snapshot.header.status == .inProgress
                if version.revision == revision {
                    var expected = entry.confirmed
                    try GroupGameScoringTransition.apply(head.request.action, to: &expected, at: head.createdAt)
                    guard (head.committedVersion == nil || head.committedVersion == version),
                          expected.rounds == snapshot.rounds, expected.header.status == snapshot.header.status,
                          expected.header.participants == snapshot.header.participants,
                          expected.header.scorekeeperKey == snapshot.header.scorekeeperKey,
                          expected.header.creatorKey == snapshot.header.creatorKey else {
                        throw GroupGameError.staleGame
                    }
                } else if entry.operations.count > 1 {
                    if reviewed != nil { throw GroupGameResolutionError.newerSharedScores }
                    entry.flagUnsentOperations()
                    entry.isEligible = eligible
                    return entry
                }
                entry.operations.removeFirst()
                entry.confirmed = snapshot
                entry.access = access
                entry.isEligible = eligible
                entry.retryNotBefore = nil
                if reviewed != nil { entry.replayBlocked = entry.operations.isEmpty ? nil : true }
                if !eligible { entry.flagUnsentOperations() }
                return entry
            }
        }

        func deferRetry(until date: Date) throws {
            _ = try store.update(scope, changesScorecard: false) { previous in
                guard var entry = previous, !entry.operations.isEmpty, !entry.needsReview,
                      date > (entry.retryNotBefore ?? .distantPast) else { return nil }
                entry.retryNotBefore = date
                return entry
            }
        }

        func flagForReview(operationID: UUID? = nil, hide: Bool = false) throws -> Entry? {
            try store.update(scope) { previous in
                guard var entry = previous else { return nil }
                if let operationID, entry.operations.first?.request.id != operationID { return nil }
                entry.flagUnsentOperations()
                if !entry.operations.isEmpty { entry.replayBlocked = true }
                if hide { entry.isEligible = false }
                if previous?.isEligible == entry.isEligible, previous?.replayBlocked == entry.replayBlocked,
                   previous?.operations.map(\.state) == entry.operations.map(\.state) { return nil }
                return entry
            }
        }
    }

    private let container: ModelContainer
    private let save: (ModelContext) throws -> Void

    init(url: URL? = nil, save: @escaping (ModelContext) throws -> Void = { try $0.save() }) throws {
        let schema = Schema([GroupGameJournalRecord.self])
        let configuration = if let url {
            ModelConfiguration("GroupGameJournal", schema: schema, url: url, cloudKitDatabase: .none)
        } else {
            ModelConfiguration("GroupGameJournal", schema: schema, cloudKitDatabase: .none)
        }
        container = try ModelContainer(for: schema, configurations: configuration)
        self.save = save
    }

    func entries(in namespace: Namespace, onUnreadableEntry: (() -> Void)? = nil) throws -> [Entry] {
        let key = try Self.key(for: namespace)
        let context = ModelContext(container)
        let records = try context.fetch(FetchDescriptor<GroupGameJournalRecord>(predicate: #Predicate { $0.namespace == key }))
        return try records.compactMap { record in
            do {
                let entry = try decode(record)
                guard entry.scope.namespace == namespace, try Self.key(for: entry.scope) == record.key else {
                    throw GroupGameJournalError.invalidEntry
                }
                return entry
            } catch {
                guard let onUnreadableEntry else { throw error }
                onUnreadableEntry()
                return nil
            }
        }
    }

    private func load(_ scope: Scope) throws -> Entry? {
        try decode(record(for: Self.key(for: scope), in: ModelContext(container)), scope: scope)
    }

    private func update(_ scope: Scope, changesScorecard: Bool = true, apply: (Entry?) throws -> Entry?) throws -> Entry? {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let key = try Self.key(for: scope)
        let record = try record(for: key, in: context)
        let previous = try decode(record, scope: scope)
        guard var entry = try apply(previous) else { return previous }
        if changesScorecard { entry.editID = UUID() }
        let payload = try JSONEncoder().encode(entry)
        if let record {
            record.payload = payload
        } else {
            context.insert(GroupGameJournalRecord(key: key, namespace: try Self.key(for: scope.namespace), payload: payload))
        }
        try save(context)
        return entry
    }

    private func record(for key: String, in context: ModelContext) throws -> GroupGameJournalRecord? {
        var descriptor = FetchDescriptor<GroupGameJournalRecord>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    private func decode(_ record: GroupGameJournalRecord?, scope: Scope) throws -> Entry? {
        guard let record else { return nil }
        let entry = try decode(record)
        guard entry.scope == scope, record.namespace == (try Self.key(for: scope.namespace)) else {
            throw GroupGameJournalError.invalidEntry
        }
        return entry
    }

    private func decode(_ record: GroupGameJournalRecord) throws -> Entry {
        let entry = try JSONDecoder().decode(Entry.self, from: record.payload)
        guard entry.formatVersion == 1, entry.confirmed.header.id == entry.scope.gameID,
              entry.confirmed.header.groupID == entry.scope.groupID else { throw GroupGameJournalError.invalidEntry }
        return entry
    }

    private static func key(for value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return GroupRoster.digest(String(decoding: try encoder.encode(value), as: UTF8.self))
    }
}
