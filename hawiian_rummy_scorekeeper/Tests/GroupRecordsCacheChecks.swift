import CloudKit
import Foundation

enum GroupRecordsCacheChecks {
    private struct Failure: Error { let message: String }

    static func run() async throws {
        try await offlineAndRefresh()
        try await isolationAndInvalidation()
        try await inactiveWithdrawal()
        try await journalVisibility()
    }

    private static func offlineAndRefresh() async throws {
        let f = Fixture()
        f.online = false
        f.model.activate(f.first)
        try check(f.model.state == .offline(previous: nil) && f.starts == 0, "Cold offline does not fetch or fabricate results")

        f.online = true
        f.path = UUID()
        f.model.contextDidChange(refresh: true)
        try await f.waitFor(1)
        var waiting = 0
        let one = Task {
            waiting += 1
            await f.model.refresh()
        }
        let two = Task {
            waiting += 1
            await f.model.refresh()
        }
        try await f.waitUntil { waiting == 2 }
        try check(f.starts == 1 && f.model.state == .loading(previous: nil), "Overlapping refreshes coalesce and publish no partial result")
        f.complete(1, with: .success(f.history(f.first, games: [f.gameID])))
        await one.value
        await two.value
        guard case .available(let previous) = f.model.state else { throw Failure(message: "Expected complete cache") }
        try check(previous.contributors == [f.gameID] && previous.verifiedAt == f.now, "Cache includes exact contributors and timestamp")

        f.online = false
        f.path = UUID()
        f.model.contextDidChange(refresh: false)
        try check(f.model.state == .offline(previous: previous), "Warm offline keeps an allowed aggregate")
        f.online = true
        f.path = UUID()
        f.model.contextDidChange(refresh: true)
        try await f.waitFor(2)
        try check(f.model.state == .loading(previous: previous), "A verified result can remain visible while refreshing")
        f.complete(2, with: .failure(CKError(.networkFailure)))
        try await f.waitUntil { f.model.state == .stale(previous) }
        f.restricted.insert(f.gameID)
        f.model.visibilityDidChange()
        try check(f.model.state == .unavailable(.history), "A newly restricted game suppresses a cached aggregate")

        f.model.historyDidChange(f.first.scope)
        try await f.waitFor(3)
        f.complete(3, with: .success(f.history(f.first, games: [f.gameID])))
        try await f.waitUntil { f.model.state == .unavailable(.history) }
        f.restricted.removeAll()
        f.model.historyDidChange(f.first.scope)
        try await f.waitFor(4)
        f.complete(4, with: .success(f.history(f.first, games: [])))
        try await f.waitUntil {
            if case .empty = f.model.state { return true }
            return false
        }
        f.model.activate(nil)
        f.model.contextDidChange(refresh: true)
        f.model.historyDidChange(f.first.scope)
        try check(f.model.state == .inactive && f.starts == 4, "Inactive groups are not scanned")
    }

    private static func isolationAndInvalidation() async throws {
        let f = Fixture()
        f.model.activate(f.first)
        try await f.waitFor(1)
        f.model.activate(f.second)
        try await f.waitFor(2)
        await f.model.refresh(for: f.first.scope)
        try check(f.model.state(for: f.first.scope) == .inactive && f.starts == 2,
                  "A previous scope can neither read a state nor refresh the active group")
        f.complete(1, with: .success(f.history(f.first, games: [UUID()])))
        await Task.yield()
        try check(f.model.state == .loading(previous: nil), "Late results from the previous group cannot populate the current scope")
        f.complete(2, with: .success(f.history(f.second, games: [f.gameID])))
        try await f.waitUntil { f.available?.identity.group == f.second.scope }

        f.model.historyDidChange(f.second.scope)
        try await f.waitFor(3)
        f.model.historyDidChange(f.second.scope)
        f.model.historyDidChange(f.second.scope)
        f.complete(3, with: .success(f.history(f.second, games: [UUID()])))
        try await f.waitFor(4)
        try check(f.available == nil, "Change hints supersede the in-flight candidate and coalesce one follow-up")
        // History may reveal a deletion before a later page fails. The prior cached result must be withdrawn.
        f.requests[4]?.removed([f.gameID])
        try check(f.model.state == .loading(previous: nil), "Known deletion purges the previous result before publication")
        f.complete(4, with: .failure(CKError(.networkFailure)))
        try await f.waitUntil { f.model.state == .unavailable(.refreshFailed) }

        f.model.historyDidChange(f.second.scope)
        try await f.waitFor(5)
        f.complete(5, with: .success(f.history(f.second, games: [f.gameID])))
        try await f.waitUntil { f.available != nil }

        f.model.historyDidChange(f.second.scope)
        try await f.waitFor(6)
        f.model.gameBecameUnavailable(namespace: f.namespace, group: f.second.scope, gameID: f.gameID)
        try await f.waitFor(7)
        f.complete(6, with: .success(f.history(f.second, games: [f.gameID])))
        try check(f.model.state == .loading(previous: nil), "Known local deletion supersedes a still-running scan")
        f.complete(7, with: .success(f.history(f.second, games: [])))
        try await f.waitUntil {
            if case .empty = f.model.state { return true }
            return false
        }

        f.model.historyDidChange(f.second.scope)
        try await f.waitFor(8)
        f.allowed.remove(f.second.scope)
        f.model.invalidateMembership(namespace: f.namespace, group: f.second.scope)
        f.complete(8, with: .success(f.history(f.second, games: [f.gameID])))
        try check(f.model.state == .unavailable(.access), "Revocation immediately hides even a previously complete scope")

        f.model.activate(f.first)
        try await f.waitFor(9)
        f.namespace = .init(account: "another account", container: "another container", environment: "Production")
        f.account = UUID()
        f.model.invalidateAccount()
        f.model.contextDidChange(refresh: true)
        try await f.waitFor(10)
        f.complete(9, with: .success(f.history(f.first, games: [UUID()])))
        f.complete(10, with: .success(f.history(f.first, games: [f.gameID])))
        try await f.waitUntil { f.available?.identity.namespace == f.namespace && f.available?.contributors == [f.gameID] }

        f.model.historyDidChange(f.first.scope)
        try await f.waitFor(11)
        f.model.historyDidChange(f.first.scope)
        f.complete(11, with: .failure(GroupRosterError.accessLost))
        try await f.waitUntil { f.model.state == .unavailable(.access) }
        f.online = false
        f.model.contextDidChange(refresh: false)
        try check(f.model.state == .unavailable(.access) && f.starts == 11,
                  "A terminal authorization error wins over refresh hints and cannot fall back to an offline aggregate")
    }

    private static func inactiveWithdrawal() async throws {
        let f = Fixture()
        f.model.activate(f.first)
        try await f.waitFor(1)
        f.complete(1, with: .success(f.history(f.first, games: [f.gameID])))
        try await f.waitUntil { f.available != nil }

        f.model.activate(f.second)
        try await f.waitFor(2)
        let secondGame = UUID()
        f.complete(2, with: .success(f.history(f.second, games: [secondGame])))
        try await f.waitUntil { f.available?.contributors == [secondGame] }
        f.model.gameBecameUnavailable(namespace: f.namespace, group: f.first.scope, gameID: f.gameID)
        try check(f.available?.contributors == [secondGame] && f.starts == 2,
                  "A deletion in an inactive scope neither hides nor refreshes the active group")
        f.online = false
        f.path = UUID()
        f.model.activate(f.first)
        try check(f.model.state == .offline(previous: nil), "The inactive group's withdrawn aggregate was evicted")
    }

    private static func journalVisibility() async throws {
        let f = Fixture()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let journal = try GroupGameJournal(url: directory.appendingPathComponent("journal.store"))
        let groups = GroupsModel(containerIdentifier: "fixture", cacheURL: directory.appendingPathComponent("cache.store"),
                                 journal: journal)
        groups.updateDiscoveryPath(available: true)
        await groups.refresh(accountID: { "test-account" }, discover: { GroupDiscoveryResult(groups: [f.first]) })
        let route = GroupGameRoute(group: f.first, gameID: f.gameID)
        let local = try groups.gameJournal(for: route, account: "test-account")
        let access = GroupRosterAccess(role: .owner, groupID: f.first.id, account: "test-account")
        let header = GroupGameHeader(id: f.gameID, groupID: f.first.id, participants: f.players,
                                     creatorKey: access.creatorKey, scorekeeperKey: access.creatorKey, roundCount: 1,
                                     completedAt: nil, cancelledAt: nil, createdAt: nil, updatedAt: nil,
                                     version: .init(revision: 1, changeTag: "fixture"))
        let shared = GroupGameSnapshot(header: header, rounds: [.init(id: .init(gameID: f.gameID, number: 1), hands: [])])
        guard let saved = try local.recordConfirmed(shared, access: access) else {
            throw Failure(message: "Expected fake journal baseline")
        }
        let projected = try local.append(.complete, editID: saved.editID, submitImmediately: false)
        let localScorecard = try projected.scorecard()
        try check(localScorecard.header.status == .completed && groups.canShowGameHistorySummary(route),
                  "A local pending completion still allows authorized shared summary visibility")

        f.additionalVisibility = { group, games in
            games.allSatisfy { groups.canShowGameHistorySummary(.init(group: group, gameID: $0)) }
        }
        f.model.activate(f.first)
        try await f.waitFor(1)
        f.complete(1, with: .success(f.history(f.first, games: [])))
        try await f.waitUntil {
            if case .empty = f.model.state { return true }
            return false
        }

        f.model.historyDidChange(f.first.scope)
        try await f.waitFor(2)
        f.complete(2, with: .success(f.history(f.first, games: [f.gameID])))
        try await f.waitUntil { f.available?.contributors == [f.gameID] }
        _ = try local.flagForReview()
        f.model.visibilityDidChange()
        try check(!groups.canShowGameHistorySummary(route) && f.model.state == .unavailable(.history),
                  "Existing blocked-journal visibility withholds the aggregate without changing the journal")
        let persisted = try local.load()
        try check(persisted?.needsReview == true && persisted?.operations.count == 1,
                  "Statistics do not replay, reconcile or discard a journal operation")
    }

    private static func check(_ allowed: @autoclosure () -> Bool, _ message: String) throws {
        guard allowed() else { throw Failure(message: message) }
    }

    private final class Fixture {
        struct Pending {
            let reply: CheckedContinuation<AuthoritativeGroupRecordsHistory, any Error>
            let removed: (Set<UUID>) -> Void
        }

        let first = GroupSummary(id: UUID(), zoneOwner: "owner A", name: "A", isOwner: true)
        let second = GroupSummary(id: UUID(), zoneOwner: "owner B", name: "B", isOwner: false)
        let gameID = UUID()
        let players = [GroupGameParticipant(playerID: UUID(), displayName: "A"),
                       GroupGameParticipant(playerID: UUID(), displayName: "B")]
        let now = Date(timeIntervalSince1970: 123)
        var namespace = GroupGameJournal.Namespace(account: "test-account", container: "fixture", environment: "Development")
        var account = UUID()
        var path = UUID()
        var foreground = UUID()
        var membership = UUID()
        var online = true
        var starts = 0
        var requests: [Int: Pending] = [:]
        var restricted: Set<UUID> = []
        var allowed: Set<GroupSummary.Scope> = []
        var additionalVisibility: (GroupSummary, Set<UUID>) -> Bool = { _, _ in true }

        init() { allowed = [first.scope, second.scope] }

        lazy var model = GroupRecordsModel(
            context: { [weak self] group in
                guard let self, self.allowed.contains(group.scope) else { return nil }
                return .init(identity: .init(namespace: self.namespace, group: group.scope,
                                             accountGeneration: self.account, membershipGeneration: self.membership),
                             pathGeneration: self.path, foregroundGeneration: self.foreground,
                             isOnline: self.online, isForeground: true)
            },
            load: { [weak self] _, _, _, removed in
                guard let self else { throw CancellationError() }
                self.starts += 1
                let id = self.starts
                // Intentionally do not observe cancellation to exercise stale replies.
                return try await withCheckedThrowingContinuation { self.requests[id] = Pending(reply: $0, removed: removed) }
            },
            canShow: { [weak self] group, games in
                guard let self else { return false }
                return self.restricted.isDisjoint(with: games) && self.additionalVisibility(group, games)
            },
            now: { [now] in now }
        )

        var available: GroupRecordsModel.Snapshot? {
            if case .available(let snapshot) = model.state { return snapshot }
            return nil
        }

        func history(_ group: GroupSummary, games: [UUID]) -> AuthoritativeGroupRecordsHistory {
            let history: [AuthoritativeGroupRecordsHistory.Game] = games.map {
                .init(scope: group.scope, id: $0, status: .completed(at: now), createdAt: now, participants: players, roundCount: 1,
                      rounds: [.init(record: .init(id: .init(gameID: $0, number: 1), hands: []), recordCreatedAt: now)])
            }
            return .init(scope: group.scope, games: history, rosterNames: [:])
        }

        func complete(_ index: Int, with result: Result<AuthoritativeGroupRecordsHistory, any Error>) {
            requests.removeValue(forKey: index)?.reply.resume(with: result)
        }

        func waitFor(_ count: Int) async throws {
            try await waitUntil { self.starts >= count }
            try check(starts == count, "Expected exactly \(count) requests")
        }

        func waitUntil(_ condition: () -> Bool) async throws {
            for _ in 0..<1000 {
                if condition() { return }
                await Task.yield()
            }
            throw Failure(message: "Expected async state did not arrive: \(model.state)")
        }
    }
}
