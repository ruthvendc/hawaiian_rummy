import CloudKit
import Foundation
import Network
import SwiftData

extension GroupGameChecks {
    static func conflictReviewChecks() async throws {
        try await reviewExtraction()
        try await reviewReadOnly()
        try await networkPathReplay()
        try await reviewSessionVerification()
        try await reviewContextChanges()
        try await reviewRevocation(cacheWriteFails: false)
        try await reviewRevocation(cacheWriteFails: true)
        try await replayRevocation(cacheWriteFails: false)
        try await replayRevocation(cacheWriteFails: true)
        try await staleReplayDenial()
        try await reviewGameAvailability()
        try await ownerDeletionRetryAfterRead()
    }

    private static func networkPathReplay() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let journal = try sample.open()
        let group = reviewGroup(sample)
        // Only the test jobs below can see the queued operations. The application's own
        // coordinator wake-ups scan a separate, empty local journal.
        let groups = GroupsModel(containerIdentifier: sample.scope.namespace.container, cacheURL: reviewCacheURL(sample),
                                 journalURL: sample.directory.appending(path: "network-test-empty.store"),
                                 refreshOperations: .init(accountID: { _ in sample.scope.namespace.account },
                                                          discover: { _, _ in .init(groups: [group]) },
                                                          confirmRemoval: { _, _ in false },
                                                          resolveInvitation: { _, _ in throw CKError(.internalError) }))
        var observer = GroupsModel.NetworkPathObserver<String>()
        let first = try require(groups.receiveNetworkPath(status: .unsatisfied, configuration: "offline", observer: &observer),
                                "Initial offline observation")
        await first.value
        groups.setGameSyncForeground(true)
        let coordinator = groups.gameSync
        let wasPaused = coordinator.automaticReplayPaused
        if wasPaused { coordinator.setAutomaticReplayPaused(false) }
        defer { if wasPaused { coordinator.setAutomaticReplayPaused(true) } }
        let queued = try sample.queue([reviewHand(sample, number: 1, points: 11),
                                       reviewHand(sample, number: 2, points: 12)], in: journal)
        try check(try sample.open().load()?.operations.map(\.request.id) == queued.operations.map(\.request.id) &&
                  !groups.gameSyncJob(for: journal).isCurrent(), "Offline work is durable and a job created offline is ineligible")

        func receive(_ status: NWPath.Status, _ configuration: String) -> Task<Void, Never>? {
            groups.receiveNetworkPath(status: status, configuration: configuration, observer: &observer)
        }

        let recovery = try require(receive(.satisfied, "wifi"), "Reconnect schedules recovery")
        await recovery.value
        let activeFence = groups.gameSyncJob(for: journal)
        let fake = sample.job(journal)
        var submissions: [UUID] = []
        let firstJob = GroupGameSyncCoordinator.Job(journal: journal, isCurrent: activeFence.isCurrent, load: fake.load,
                                                   receipt: fake.receipt, submit: { operation in
            try check((0..<10).allSatisfy { _ in receive(.satisfied, "wifi") == nil } && activeFence.isCurrent(),
                      "Equivalent callbacks cannot obsolete or duplicate a current replay")
            submissions.append(operation.id)
            return try await fake.submit(operation)
        })
        _ = await coordinator.run(firstJob, automatic: true, oneOperation: true)
        let offline = try require(receive(.unsatisfied, "offline"), "Disconnect schedules offline handling")
        try check(!activeFence.isCurrent() && !groups.hasDiscoveryPath, "Disconnect immediately fences a current replay job")
        await offline.value
        let reconnect = try require(receive(.satisfied, "wifi"), "Same Wi-Fi can recover after disconnect")
        await reconnect.value
        let currentFence = groups.gameSyncJob(for: journal)
        try check(currentFence.isCurrent() && !activeFence.isCurrent(), "Reconnect allows only a new current replay job")
        _ = await coordinator.run(firstJob, automatic: true)
        let nextJob = GroupGameSyncCoordinator.Job(journal: journal, isCurrent: currentFence.isCurrent, load: fake.load,
                                                  receipt: fake.receipt, submit: { operation in
            submissions.append(operation.id)
            return try await fake.submit(operation)
        })
        _ = await coordinator.run(nextJob, automatic: true)
        try check(try journal.load()?.operations.isEmpty == true && submissions == queued.operations.map(\.request.id) &&
                  sample.fixture.transport.commits == 3, "Reconnect replays and checkpoints each queued operation once, in order")
    }

    private static func reviewExtraction() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let local = try sample.open()
        let actions = (1...7).map { reviewHand(sample, number: $0, points: $0) } +
            [reviewHand(sample, number: 1, points: 15), reviewHand(sample, number: 1, points: 25),
             .startNextRound, reviewHand(sample, round: 2, number: 1, points: 35), .complete]
        _ = try sample.queue(actions, in: local)
        var legacy = try require(local.flagForReview(), "Conflict is persisted")
        legacy.replayBlocked = nil
        let payload = try JSONEncoder().encode(legacy)
        let json = try JSONSerialization.jsonObject(with: payload) as? [String: Any]
        let operationJSON = json?["operations"] as? [[String: Any]]
        try check(json?["formatVersion"] as? Int == 1 && json?["replayBlocked"] == nil && json?["retryNotBefore"] == nil &&
                  operationJSON?.allSatisfy { $0["committedVersion"] == nil } == true, "Legacy optional fields are absent")
        let data = try journalContext(sample)
        let row = try require(data.fetch(FetchDescriptor<GroupGameJournalRecord>()).first, "Legacy journal row")
        row.payload = payload
        try data.save()
        let decoded = try require(sample.open().load(), "Read the legacy journal through the normal entry point")
        let player = sample.fixture.players[0]
        sample.fixture.players[0] = GroupPlayerIdentity(id: player.id, groupID: player.groupID, creatorKey: player.creatorKey,
                                                       displayName: "Current roster rename", retiredAt: nil, changeTag: "renamed")
        let review = try GroupGameReviewInspection(entry: decoded)
        try check(review.operations.map(\.id) == legacy.operations.map(\.request.id) &&
                  review.operations.allSatisfy { $0.status == .localOnly }, "Preserve order and stable identities")
        try check(review.operations[0].title == "Round 1 · Hand 1 — New hand" &&
                  review.operations[0].scores.map(\.points) == [1, 101] &&
                  review.operations[0].scores.map(\.player) == sample.base.header.participants.map(\.displayName),
                  "Use the exact retained scores and frozen names after a roster rename")
        try check(review.operations[7].title == "Round 1 · Hand 1 — Corrected hand" &&
                  review.operations[7].scores.map(\.previous) == [1, 101] &&
                  review.operations[8].scores.map(\.previous) == [15, 115] &&
                  review.operations[8].scores.map(\.points) == [25, 125], "Repeated corrections compare to the preceding local state")
        try check(review.operations[9].title == "Start Round 2" &&
                  review.operations.last?.title == "Complete game in Round 2" && review.confirmed == sample.base,
                  "Round advance and completion remain local actions")

        var uncertainPrefix = decoded
        let first = uncertainPrefix.operations[0].request
        uncertainPrefix.operations[0].request = .init(id: first.id, groupID: first.groupID, gameID: first.gameID,
                                                       expectedVersion: nil, action: reviewHand(sample, number: 4, points: 8))
        let partial = try GroupGameReviewInspection(entry: uncertainPrefix)
        try check(partial.operations[7].title.hasSuffix("Saved hand") &&
                  partial.operations[7].scores.map(\.points) == [15, 115] &&
                  partial.operations[7].scores.allSatisfy { $0.previous == nil },
                  "An unreliable prefix suppresses comparison while preserving exact score values")

        for badID in [first.gameID, decoded.operations[1].request.id] {
            var invalid = decoded
            invalid.operations[0].request = .init(id: badID, groupID: first.groupID, gameID: first.gameID,
                                                   expectedVersion: nil, action: first.action)
            try await expect(GroupGameJournalError.invalidEntry, "Reject invalid stable operation IDs") {
                _ = try GroupGameReviewInspection(entry: invalid)
            }
        }
        uncertainPrefix.operations[0].request = .init(id: first.id, groupID: UUID(), gameID: first.gameID,
                                                       expectedVersion: nil, action: first.action)
        try await expect(GroupGameJournalError.invalidEntry, "Reject a command in the wrong group") {
            _ = try GroupGameReviewInspection(entry: uncertainPrefix)
        }
        var reordered = decoded
        reordered.operations.swapAt(0, 1)
        try await expect(GroupGameJournalError.invalidEntry, "Reject a reordered journal") {
            _ = try GroupGameReviewInspection(entry: reordered)
        }
    }

    private static func reviewReadOnly() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let local = try sample.open()
        let queued = try sample.queue([reviewHand(sample, number: 1, points: 8), reviewHand(sample, number: 2, points: 14)], in: local)
        let request = try local.prepare(queued.operations[0].request.id, against: sample.base.header.version)
        var prepared = try require(local.load(), "Frozen request")
        prepared.replayBlocked = true
        try check(try GroupGameReviewInspection(entry: prepared).operations.map(\.status) ==
                  [.awaitingConfirmation, .localOnly], "Preparation alone gives an uncertain result")
        prepared.operations[0].state = .needsReview
        try check(try GroupGameReviewInspection(entry: prepared).operations[0].status == .awaitingConfirmation,
                  "A blocked prepared request is still uncertain")
        prepared.operations[0].state = .pendingSync
        try check(try GroupGameReviewInspection(entry: prepared).operations[0].status == .unknown,
                  "An unexpected prepared pendingSync combination is unknown")

        _ = try await sample.member.perform(request)
        let live = try await sample.member.load(sample.gameID)
        prepared.operations[0].state = .needsReview
        try check(try GroupGameReviewInspection(entry: prepared).operations[0].status == .awaitingConfirmation,
                  "A committed request without local evidence remains uncertain even with matching live scores")
        let receipt = try require(try await sample.member.receipt(for: request), "Recover fixture receipt")
        try check(receipt.committedVersion == nil, "Recovered receipt has no committed tag")
        _ = try local.acknowledge(receipt)
        try local.deferRetry(until: Date(timeIntervalSince1970: 2_000_000_000))
        _ = try local.flagForReview()

        let context = try journalContext(sample)
        let valid = try require(context.fetch(FetchDescriptor<GroupGameJournalRecord>()).first, "Valid journal")
        let invalid = ["unreadable": Data([0xFF]), "scope-mismatch": valid.payload]
        for (key, payload) in invalid {
            context.insert(GroupGameJournalRecord(key: key, namespace: valid.namespace, payload: payload))
        }
        try context.save()
        let groups = await reviewGroups(sample, journal: local.store)
        let listing = try groups.savedGames()
        try check(listing.review.map(\.scope) == [sample.scope] && listing.resumable.isEmpty && listing.hasUnreadableData,
                  "Invalid rows are isolated and a blocked journal is reviewable only")
        let before = try persistedJournalBytes(sample)
        let saves = sample.journalSaves
        let transport = sample.fixture.transport
        let commits = transport.commits
        let receiptReads = transport.receiptReads
        let syncChange = groups.gameSync.changeID
        let review = reviewModel(sample, groups: groups)
        for _ in 0..<3 {
            await review.refresh()
            guard case .ready(let inspection, .current(let shared, _), _) = review.state else {
                throw ReviewFailure("Expected current shared scores alongside retained operations")
            }
            try check(shared == live && shared.rounds[0].hands.count == 1 &&
                      inspection.confirmed == sample.base && inspection.confirmed.rounds[0].hands.isEmpty &&
                      inspection.operations.map(\.status) == [.refreshPending, .localOnly] &&
                      inspection.operations[1].scores.map(\.points) == [14, 114],
                      "Shared results and acknowledged and unresolved work remain separate")
            review.close()
        }
        try check(try persistedJournalBytes(sample) == before && sample.journalSaves == saves &&
                  groups.gameSync.changeID == syncChange && transport.commits == commits && transport.receiptReads == receiptReads,
                  "Opening, refreshing, inspecting, closing, and reopening preserves bytes without writes, receipts, or replay")

        let scoring = reviewScoring(sample, groups: groups, journal: local)
        groups.updateDiscoveryPath(available: false)
        await scoring.refresh()
        guard case .ready(_, .previouslyConfirmed(let cached), _) = scoring.conflictReview?.state else {
            throw ReviewFailure("Verified ordinary detail must show specifically labeled offline shared scores")
        }
        try check(cached == sample.base && scoring.detail == nil &&
                  !scoring.canScore && !scoring.canRetry, "Ordinary offline detail shows only last confirmed scores")
        groups.updateDiscoveryPath(available: true)
        scoring.online = true
        await scoring.refresh()
        guard case .ready(_, .current(let current, _), _) = scoring.conflictReview?.state else {
            throw ReviewFailure("Verified ordinary detail must show current shared scores online")
        }
        try check(current == live && scoring.detail == nil &&
                  !scoring.canScore && scoring.hasWorkToReview, "Online detail shows only shared scores")
        try check(try persistedJournalBytes(sample) == before && sample.journalSaves == saves &&
                  transport.commits == commits && transport.receiptReads == receiptReads,
                  "Ordinary conflicted detail verifies through the same read-only boundary")

        let unrelated = try await ReplayFixture()
        defer { unrelated.cleanup() }
        let other = try unrelated.open()
        _ = try unrelated.queue([reviewHand(unrelated, number: 1, points: 77)], in: other)
        let gate = ReviewReadGate()
        let concurrentReview = GroupGameReviewModel(scope: sample.scope, groups: groups) { try await gate.read() }
        let inspection = Task { await concurrentReview.refresh() }
        await gate.waitForRequest(1)
        groups.gameSync.schedule { [unrelated.job(other)] }
        for _ in 0..<1_000 {
            if try other.load()?.operations.isEmpty == true { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        gate.finish(0, with: .success((live, try await sample.member.authorize())))
        await inspection.value
        try check(try other.load()?.operations.isEmpty == true && unrelated.fixture.transport.commits == 2 &&
                  persistedJournalBytes(sample) == before, "Unrelated automatic replay checkpoints while review is open")
        let checkpointed = try require(other.load(), "Checkpointed journal")
        try check(!checkpointed.hasWorkToReview && checkpointed.confirmed.rounds.first?.hands.count == 1,
                  "Checkpointed operations are represented only in the confirmed snapshot")
    }

    private static func reviewSessionVerification() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let local = try blockedJournal(sample)
        let group = reviewGroup(sample)
        let route = GroupGameRoute(group: group, gameID: sample.gameID)
        let cache = try GroupCache(url: reviewCacheURL(sample))
        try cache.save(GroupCacheSnapshot(groups: [group]), account: sample.scope.namespace.account)
        let groups = await reviewGroups(sample, journal: local.store, online: false)
        let item = try require(try groups.savedGames().review.first, "Expected a generic review route on cold launch")
        let review = reviewModel(sample, groups: groups)
        await review.refresh()
        guard case .connectionRequired = review.state else { throw ReviewFailure("Cached membership alone authorized review") }
        try check(groups.cachedGroupForGameReview(item) == nil && !groups.canShowGameHistorySummary(route),
                  "Listing and navigation summaries hide metadata before current-process verification")
        let scoring = reviewScoring(sample, groups: groups, journal: local)
        await scoring.refresh()
        guard case .connectionRequired = scoring.conflictReview?.state else {
            throw ReviewFailure("Cold ordinary detail exposed a conflicted scorecard")
        }
        try check(!scoring.canPresentOrdinaryGame && scoring.detail == nil && !scoring.canScore,
                  "The regular scorecard and controls are inaccessible for the conflicted route")
        let unrelated = GroupGameRoute(group: group, gameID: UUID())
        try check(groups.canShowGameHistorySummary(unrelated), "Unrelated authorized history needs no conflict verification")

        groups.updateDiscoveryPath(available: true)
        var membershipChecks = 0
        let onlyMembership = GroupGameReviewModel(scope: sample.scope, groups: groups) {
            try await GroupGameReviewModel.readAuthorized(load: { throw CKError(.networkFailure) }, authorize: {
                membershipChecks += 1
                return try await sample.member.authorize()
            })
        }
        await onlyMembership.refresh()
        guard case .connectionRequired = onlyMembership.state else { throw ReviewFailure("Membership alone authorized review") }
        try check(membershipChecks == 1 && !groups.isGameReviewVerified(sample.scope), "Require a successful game fetch as well as membership")
        await review.refresh()
        guard case .ready(_, .current, _) = review.state else { throw ReviewFailure("Reconnect must allow verified review") }
        try check(groups.cachedGroupForGameReview(item) == group && groups.canShowGameHistorySummary(route),
                  "Online verification releases metadata to both summaries")
        let another = GroupGameJournal.Scope(namespace: sample.scope.namespace, route: unrelated)
        try check(!groups.isGameReviewVerified(another), "Verification does not cover a second game")
        let wrongAccount = GroupGameJournal.Scope(namespace: .init(account: "other", container: sample.scope.namespace.container,
                                                                  environment: sample.scope.namespace.environment), route: route)
        try check(!groups.isGameReviewVerified(wrongAccount), "Verification does not cover another account")

        review.close()
        groups.updateDiscoveryPath(available: false)
        groups.setGameSyncForeground(false)
        try check(groups.cachedGroupForGameReview(item) == nil, "Background presentation hides protected metadata")
        groups.setGameSyncForeground(true)
        let reopened = reviewModel(sample, groups: groups)
        await reopened.refresh()
        guard case .ready(_, .previouslyConfirmed(let snapshot), _) = reopened.state, snapshot == sample.base else {
            throw ReviewFailure("Reopening offline after a valid background transition must retain authorization in this process")
        }
        await scoring.refresh()
        guard case .ready(_, .previouslyConfirmed, _) = scoring.conflictReview?.state else {
            throw ReviewFailure("Ordinary detail must share the valid session with the dedicated destination")
        }
        let cold = await reviewGroups(sample, online: false)
        let coldReview = reviewModel(sample, groups: cold)
        await coldReview.refresh()
        guard case .connectionRequired = coldReview.state, cold.containsGroup(group) else {
            throw ReviewFailure("A prior process's verification carried across restart")
        }
        groups.prepareForAccountRefresh()
        guard case .identityUnavailable = reopened.state, try groups.savedGames().review.isEmpty else {
            throw ReviewFailure("Unresolved identity kept previously verified review visible")
        }
        await groups.refresh(accountID: { sample.scope.namespace.account }, discover: { .init(groups: [group]) })
        await reopened.refresh()
        guard case .connectionRequired = reopened.state else { throw ReviewFailure("Resolving the same account restored an invalidated verification") }
    }

    private static func reviewContextChanges() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let local = try blockedJournal(sample)
        let groups = await reviewGroups(sample, journal: local.store, cached: [])
        let access = try await sample.member.authorize()
        try check(try groups.savedGames().review.map(\.scope) == [sample.scope],
                  "Discovery finds blocked journals without a cached group")
        for namespace in [
            GroupGameJournal.Namespace(account: "different", container: sample.scope.namespace.container, environment: "Development"),
            .init(account: sample.scope.namespace.account, container: "different", environment: "Development"),
            .init(account: sample.scope.namespace.account, container: sample.scope.namespace.container, environment: "Production")
        ] {
            let wrong = GroupGameJournal.Scope(namespace: namespace, route: .init(group: reviewGroup(sample), gameID: sample.gameID))
            try check(try groups.loadGameReviewEntry(wrong) == nil, "Reject a different account, container, or environment")
        }
        let wrongZone = GroupSummary(id: sample.scope.groupID, zoneOwner: "different", name: "", isOwner: sample.scope.isOwner)
        for route in [GroupGameRoute(group: wrongZone, gameID: sample.gameID),
                      .init(group: reviewGroup(sample), gameID: UUID())] {
            let wrong = GroupGameJournal.Scope(namespace: sample.scope.namespace, route: route)
            try check(try groups.loadGameReviewEntry(wrong) == nil, "Reject a different game or zone")
        }

        let earlierRequest = ReviewReadGate()
        let earlierDestination = GroupGameReviewModel(scope: sample.scope, groups: groups) { try await earlierRequest.read() }
        let earlierRefresh = Task { await earlierDestination.refresh() }
        await earlierRequest.waitForRequest(1)
        let newerDestination = GroupGameReviewModel(scope: sample.scope, groups: groups) { throw CKError(.networkUnavailable) }
        await newerDestination.refresh()
        earlierRequest.finish(0, with: .success((sample.base, access)))
        await earlierRefresh.value
        try check(!groups.isGameReviewVerified(sample.scope),
                  "An older reply from another destination cannot establish process verification")

        let gate = ReviewReadGate()
        let review = GroupGameReviewModel(scope: sample.scope, groups: groups) { try await gate.read() }
        let old = Task { await review.refresh() }
        await gate.waitForRequest(1)
        let new = Task { await review.refresh() }
        await gate.waitForRequest(2)
        gate.finish(1, with: .success((sample.base, access)))
        await new.value
        gate.finish(0, with: .failure(GroupRosterError.accessLost))
        await old.value
        guard case .ready = review.state else { throw ReviewFailure("The older request replaced a newer authorized result") }

        let pathRequest = Task { await review.refresh() }
        await gate.waitForRequest(3)
        groups.updateDiscoveryPath(available: false)
        groups.updateDiscoveryPath(available: true)
        gate.finish(2, with: .success((sample.base, access)))
        await pathRequest.value
        guard case .checking = review.state else { throw ReviewFailure("A response survived a disconnect/reconnect") }

        let sameAccount = Task { await review.refresh() }
        await gate.waitForRequest(4)
        groups.prepareForAccountRefresh()
        guard case .identityUnavailable = review.state, try groups.savedGames().review.isEmpty else {
            throw ReviewFailure("Unresolved identity can discover or read a conflict")
        }
        await groups.refresh(accountID: { sample.scope.namespace.account }, discover: { .init(groups: []) })
        gate.finish(3, with: .success((sample.base, access)))
        await sameAccount.value
        guard case .checking = review.state else { throw ReviewFailure("An older generation populated the same account") }

        let changedAccount = Task { await review.refresh() }
        await gate.waitForRequest(5)
        groups.prepareForAccountRefresh()
        await groups.refresh(accountID: { "other account" }, discover: { .init(groups: []) })
        gate.finish(4, with: .success((sample.base, access)))
        await changedAccount.value
        guard case .identityUnavailable = review.state, try groups.savedGames().review.isEmpty else {
            throw ReviewFailure("Another account can discover or view the old journal")
        }

        await groups.refresh(accountID: { sample.scope.namespace.account }, discover: { .init(groups: []) })
        let missingJournal = Task { await review.refresh() }
        await gate.waitForRequest(6)
        let data = try journalContext(sample)
        for row in try data.fetch(FetchDescriptor<GroupGameJournalRecord>()) { data.delete(row) }
        try data.save()
        gate.finish(5, with: .success((sample.base, access)))
        await missingJournal.value
        guard case .journalUnavailable = review.state, !groups.isGameReviewVerified(sample.scope) else {
            throw ReviewFailure("A disappeared journal was presented or verified")
        }
    }

    private static func reviewRevocation(cacheWriteFails: Bool) async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let local = try blockedJournal(sample)
        let group = reviewGroup(sample)
        let sibling = GroupSummary(id: UUID(), zoneOwner: "Other zone", name: "Another Group", isOwner: false)
        let cache = try GroupCache(url: reviewCacheURL(sample))
        try cache.save(GroupCacheSnapshot(groups: [group]), account: "Different account")
        var failSave = false
        var cacheSaveAttempts = 0
        var currentError: Error?
        let groups = await reviewGroups(sample, journal: local.store, cached: [group, sibling], persistCache: { cache, snapshot, account in
            cacheSaveAttempts += 1
            if failSave { throw ReviewFailure("Injected authorization-cache write failure") }
            try cache.save(snapshot, account: account)
        })
        let gate = ReviewReadGate()
        let access = try await sample.member.authorize()
        let review = GroupGameReviewModel(scope: sample.scope, groups: groups) {
            if let currentError { throw currentError }
            return (sample.base, access)
        }
        let staleDenial = GroupGameReviewModel(scope: sample.scope, groups: groups) { try await gate.read() }
        let pendingDenial = Task { await staleDenial.refresh() }
        await gate.waitForRequest(1)
        _ = try await groups.loadRoster(for: group) { _ in .init(access: access, players: []) }
        gate.finish(0, with: .failure(GroupRosterError.accessLost))
        await pendingDenial.value
        try check(groups.containsGroup(group), "A newer roster verification supersedes an older conflict-inspection denial")

        currentError = CKError(.networkUnavailable)
        let initialSaves = cacheSaveAttempts
        await review.refresh()
        guard case .connectionRequired = review.state else {
            throw ReviewFailure("Temporary unavailability before verification bypassed the gate")
        }
        currentError = nil
        await review.refresh()
        currentError = CKError(.networkUnavailable)
        await review.refresh()
        guard case .ready(_, .previouslyConfirmed(let saved), _) = review.state, saved == sample.base else {
            throw ReviewFailure("Temporary unavailability should allow previously confirmed scores with cached authorization")
        }
        try check(cacheSaveAttempts == initialSaves && groups.containsGroup(group), "Temporary failure leaves cache intact")
        let oldReview = GroupGameReviewModel(scope: sample.scope, groups: groups) { try await gate.read() }
        let oldRead = Task { await oldReview.refresh() }
        await gate.waitForRequest(2)
        let discovery = RequestGate<GroupDiscoveryResult>()
        let oldDiscovery = Task {
            await groups.refresh(accountID: { sample.scope.namespace.account }, discover: { try await discovery.read() })
        }
        await discovery.waitForRequest(1)

        // Simulate definitive denial from the review adapter. A stale accepted read is already in flight.
        failSave = cacheWriteFails
        let before = try persistedJournalBytes(sample)
        currentError = GroupRosterError.accessLost
        await review.refresh()
        gate.finish(1, with: .success((sample.base, access)))
        discovery.finish(0, with: .success(.init(groups: [group, sibling])))
        await oldRead.value
        await oldDiscovery.value
        guard case .accessLost = review.state, case .accessLost = oldReview.state else {
            throw ReviewFailure("Definitive denial must redact visible data and reject older replies")
        }
        let item = try require(try groups.savedGames().review.first, "A generic review route survives revocation")
        try check(groups.cachedGroupForGameReview(item) == nil && !groups.containsGroup(group) && groups.containsGroup(sibling) &&
                  cacheSaveAttempts == initialSaves + 1 && (try persistedJournalBytes(sample)) == before &&
                  (try cache.load(account: "Different account")).groups == [group], "Evict only the denied scope and preserve journals")

        let reopened = await reviewGroups(sample, online: false)
        let offline = GroupGameReviewModel(scope: sample.scope, groups: reopened) { throw GroupRosterError.accessLost }
        await offline.refresh()
        guard case .accessLost = offline.state, reopened.cachedGroupForGameReview(item) == nil else {
            throw ReviewFailure("Cold launch exposed details after revocation")
        }
        if cacheWriteFails {
            try check(groups.cacheIssue != nil && !reopened.containsGroup(group),
                      "The durable marker overrides stale membership after the failed eviction")
        } else {
            try check(reopened.groups == [sibling], "The persisted eviction preserves the sibling membership")
        }
        reopened.updateDiscoveryPath(available: true)
        await offline.refresh()
        guard case .accessLost = offline.state, !reopened.isGameReviewVerified(sample.scope) else {
            throw ReviewFailure("Reconnecting restored revoked access")
        }
        try check(try persistedJournalBytes(sample) == before, "Revocation cache failure and cold reconnect preserve the journal")

        await groups.refresh(accountID: { sample.scope.namespace.account },
                             discover: { .init(groups: [group, sibling]) }, confirmRemoval: { target, _ in
            try check(target.scope == group.scope, "Only the denied scope needs targeted verification")
            return true
        })
        try check(!groups.containsGroup(group) && groups.containsGroup(sibling), "Rediscovery cannot restore denied access")
    }

    private static func replayRevocation(cacheWriteFails: Bool) async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let other = try await ReplayFixture()
        defer { other.cleanup() }
        let journal = try sample.open()
        let group = reviewGroup(sample)
        let account = sample.scope.namespace.account
        let primaryRoute = GroupGameRoute(group: group, gameID: sample.gameID)
        let creation = sample.fixture.creation()
        _ = try await sample.member.perform(creation)
        let siblingRoute = GroupGameRoute(group: group, gameID: creation.gameID)
        let sibling = GroupGameJournal.Game(store: journal.store,
                                            scope: .init(namespace: sample.scope.namespace, route: siblingRoute))
        let siblingGame = try await sample.member.load(creation.gameID)
        let access = try await sample.member.authorize()
        let siblingEntry = try require(sibling.recordConfirmed(siblingGame, access: access), "Sibling game journal")
        _ = try sibling.append(reviewHand(sample, number: 1, points: 17), editID: siblingEntry.editID, submitImmediately: false)

        let otherGroup = reviewGroup(other)
        let otherRoute = GroupGameRoute(group: otherGroup, gameID: other.gameID)
        let otherJournal = GroupGameJournal.Game(store: journal.store, scope: other.scope)
        _ = try other.queue([reviewHand(other, number: 1, points: 21)], in: otherJournal)
        let queued = try sample.queue([reviewHand(sample, number: 1, points: 42),
                                       reviewHand(sample, number: 2, points: 53)], in: journal)
        let cacheURL = reviewCacheURL(sample)
        let cache = try GroupCache(url: cacheURL)
        try cache.save(.init(groups: [group]), account: "Other account")
        var rejectSave = false
        let groups = GroupsModel(containerIdentifier: sample.scope.namespace.container, cacheURL: cacheURL,
                                 journal: journal.store, persistCache: { cache, snapshot, account in
            if rejectSave { throw ReviewFailure("Injected replay eviction failure") }
            try cache.save(snapshot, account: account)
        })
        let wasPaused = groups.gameSync.automaticReplayPaused
        groups.gameSync.setAutomaticReplayPaused(true)
        defer { groups.gameSync.setAutomaticReplayPaused(wasPaused) }
        groups.updateDiscoveryPath(available: true)
        await groups.refresh(accountID: { account }, discover: { .init(groups: [group, otherGroup]) })
        groups.setGameSyncForeground(true)
        let primaryScoring = GroupGameScoring(route: primaryRoute, groups: groups)
        let siblingScoring = GroupGameScoring(route: siblingRoute, groups: groups)
        let unrelatedScoring = GroupGameScoring(route: otherRoute, groups: groups)
        let scoring = [primaryScoring, siblingScoring, unrelatedScoring]
        for window in scoring { await window.refresh() }
        try check(scoring.allSatisfy { $0.canPresentOrdinaryGame && $0.canScore } &&
                  (try groups.savedGames().resumable).count == 3, "All three saved games begin with current authorization")

        let journalBytes = try persistedJournalBytes(sample)
        let commits = sample.fixture.transport.commits
        var submissions = 0
        rejectSave = cacheWriteFails
        sample.authorizeError = GroupRosterError.accessLost
        _ = await groups.gameSync.run(replayJob(sample, journal: journal, groups: groups, submit: { _ in
            submissions += 1
            throw ReviewFailure("Unexpected submission after membership denial")
        }))
        try check(submissions == 0 && sample.fixture.transport.commits == commits && !groups.containsGroup(group) &&
                  groups.gameReviewContext(for: sample.scope)?.membershipDenied == true &&
                  [primaryScoring, siblingScoring].allSatisfy { !$0.canView && !$0.canScore && !$0.canPresentOrdinaryGame },
                  "Definitive replay denial revokes already-open scorecards without submitting scoring")
        unrelatedScoring.journalDidChange()
        try check(unrelatedScoring.canPresentOrdinaryGame && unrelatedScoring.canScore,
                  "The ordinary journal-change observer keeps unrelated scoring accessible")
        let result = try groups.savedGames()
        try check(result.resumable.map(\.route) == [otherRoute] && result.review.map(\.scope) == [sample.scope] &&
                  result.review.first.flatMap(groups.cachedGroupForGameReview) == nil,
                  "Resume keeps only the unrelated game and the revoked conflict remains generic")

        let retained = try require(journal.load(), "Retained replay journal")
        let retainedBytes = try persistedJournalBytes(sample)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let retainedRequests = try encoder.encode(retained.operations.map(\.request))
        let queuedRequests = try encoder.encode(queued.operations.map(\.request))
        try check(retained.hasWorkToReview && !retained.isEligible && retained.confirmed == queued.confirmed &&
                  retainedRequests == queuedRequests &&
                  retained.operations.map(\.createdAt) == queued.operations.map(\.createdAt) &&
                  retained.operations.map(\.roundNumber) == queued.operations.map(\.roundNumber) &&
                  retained.operations.map(\.sequence) == queued.operations.map(\.sequence) &&
                  retainedBytes.keys == journalBytes.keys &&
                  journalBytes.filter { retainedBytes[$0.key] != $0.value }.count == 1,
                  "Existing conflict classification retains exact pending operations and changes no sibling journal bytes")
        try check((try cache.load(account: account)).groups == (cacheWriteFails ? [group, otherGroup] : [otherGroup]) &&
                  (try cache.load(account: "Other account")).groups == [group] &&
                  (groups.cacheIssue != nil) == cacheWriteFails,
                  "Eviction writes the exact account cache or reports the injected failure")

        let reopened = GroupsModel(containerIdentifier: sample.scope.namespace.container, cacheURL: cacheURL, journal: journal.store)
        reopened.updateDiscoveryPath(available: false)
        await reopened.refresh(accountID: { account }, discover: { throw ReviewFailure("Unexpected offline discovery") })
        let coldPrimary = GroupGameScoring(route: primaryRoute, groups: reopened)
        let coldSibling = GroupGameScoring(route: siblingRoute, groups: reopened)
        let coldUnrelated = GroupGameScoring(route: otherRoute, groups: reopened)
        for window in [coldPrimary, coldSibling, coldUnrelated] { await window.refresh() }
        try check(coldPrimary.detail == nil && !coldPrimary.canScore && coldUnrelated.canScore,
                  "Cold launch redacts the retained conflict and preserves unrelated offline scoring")
        try check(!coldSibling.canView && coldSibling.detail == nil && !coldSibling.canScore &&
                  (try reopened.savedGames().resumable).map(\.route) == [otherRoute],
                  "The surviving durable deny blocks both revoked games after an offline cold launch")
        try check(!reopened.gameSyncJob(for: sibling).scopeAllowed(),
                  "A sibling journal in the denied group is ineligible for replay after startup")

        let replay = GroupGameSyncCoordinator()
        replay.setAutomaticReplayPaused(false)
        var deniedLoads = 0
        replay.schedule {
            [replayJob(sample, journal: sibling, groups: groups, load: {
                deniedLoads += 1
                throw ReviewFailure("Unexpected load for denied replay job")
            }), replayJob(other, journal: otherJournal, groups: groups)]
        }
        for _ in 0..<1000 {
            if try otherJournal.load()?.operations.isEmpty == true { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let afterReplay = try persistedJournalBytes(sample)
        let changedRows = afterReplay.values.filter { !retainedBytes.values.contains($0) }
        let updated = try require(changedRows.first, "Checkpoint updates the authorized journal")
        try check(deniedLoads == 0 && (try otherJournal.load()?.operations.isEmpty) == true &&
                  other.fixture.transport.commits == 2 && afterReplay.keys == retainedBytes.keys && changedRows.count == 1 &&
                  (try JSONDecoder().decode(GroupGameJournal.Entry.self, from: updated)).scope == other.scope,
                  "Automatic replay skips a denied sibling, preserves its work and checkpoints an unrelated group")

        rejectSave = false
        await groups.refresh(accountID: { account }, discover: { .init(groups: [group, otherGroup]) },
                             confirmRemoval: { _, _ in throw CKError(.participantMayNeedVerification) })
        try check(groups.isStale && !groups.containsGroup(group), "Inconclusive restoration stays hidden and incomplete")
        await groups.refresh(accountID: { account }, discover: { .init(groups: [group, otherGroup]) },
                             confirmRemoval: { target, verified in
            try check(target.scope == group.scope && verified == account, "Restoration checks the exact denied scope")
            return false
        })
        try check(!groups.isStale && groups.containsGroup(group) && siblingScoring.canView &&
                  !groups.isGameReviewVerified(sample.scope) && (try journal.load()?.hasWorkToReview) == true,
                  "Verified restoration reopens ordinary access without resolving or verifying the conflict")
    }

    private static func staleReplayDenial() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let group = reviewGroup(sample)
        let journal = try sample.open()
        let groups = GroupsModel(containerIdentifier: sample.scope.namespace.container, cacheURL: reviewCacheURL(sample),
                                 journal: journal.store)
        let wasPaused = groups.gameSync.automaticReplayPaused
        groups.gameSync.setAutomaticReplayPaused(true)
        defer { groups.gameSync.setAutomaticReplayPaused(wasPaused) }
        let account = sample.scope.namespace.account
        groups.updateDiscoveryPath(available: true)
        await groups.refresh(accountID: { account }, discover: { .init(groups: [group]) })
        groups.setGameSyncForeground(true)
        let entry = try sample.queue([reviewHand(sample, number: 1, points: 17),
                                      reviewHand(sample, number: 2, points: 29)], in: journal)
        let before = try persistedJournalBytes(sample)

        for failure in [CKError.Code.networkUnavailable, .participantMayNeedVerification, .permissionFailure] {
            _ = await groups.gameSync.run(replayJob(sample, journal: journal, groups: groups,
                                                  load: { throw CKError(failure) }))
        }
        try check(groups.containsGroup(group) && (try persistedJournalBytes(sample)) == before,
                  "Transient or raw CloudKit failures do not evict authorization or classify a conflict")

        let gate = ReviewReadGate()
        func delayed() -> Task<Date?, Never> {
            let job = replayJob(sample, journal: journal, groups: groups, load: gate.read)
            return Task { await groups.gameSync.run(job) }
        }
        let cancelled = delayed()
        await gate.waitForRequest(1)
        cancelled.cancel()
        gate.finish(0, with: .failure(GroupRosterError.accessLost))
        _ = await cancelled.value
        let oldPath = delayed()
        await gate.waitForRequest(2)
        groups.updateDiscoveryPath(available: false)
        groups.updateDiscoveryPath(available: true)
        gate.finish(1, with: .failure(GroupRosterError.accessLost))
        _ = await oldPath.value
        let oldAccount = delayed()
        await gate.waitForRequest(3)
        groups.prepareForAccountRefresh()
        await groups.refresh(accountID: { "Replacement account" }, discover: { .init(groups: [group]) })
        gate.finish(2, with: .failure(GroupRosterError.accessLost))
        _ = await oldAccount.value
        let cache = try GroupCache(url: reviewCacheURL(sample))
        try check(groups.containsGroup(group) && (try cache.load(account: "Replacement account")).groups == [group] &&
                  (try cache.load(account: account)).groups == [group] && (try persistedJournalBytes(sample)) == before,
                  "Cancellation, path changes and account changes cannot apply old replay denial to either cache")
        await groups.refresh(accountID: { account }, discover: { .init(groups: [group]) })

        let oldForeground = delayed()
        await gate.waitForRequest(4)
        groups.setGameSyncForeground(false)
        groups.setGameSyncForeground(true)
        gate.finish(3, with: .failure(GroupRosterError.accessLost))
        _ = await oldForeground.value
        try check(groups.containsGroup(group) && (try persistedJournalBytes(sample)) == before,
                  "An old foreground session cannot apply a replay denial")

        let olderAccess = delayed()
        await gate.waitForRequest(5)
        _ = try await groups.loadRoster(for: group) { verified in
            try check(verified == account, "The newer membership read is scoped to the same account")
            return GroupRosterContents(access: try await sample.member.authorize(), players: [])
        }
        gate.finish(4, with: .failure(GroupRosterError.accessLost))
        _ = await olderAccess.value
        try check(groups.containsGroup(group) && (try persistedJournalBytes(sample)) == before,
                  "A newer exact-scope positive verification supersedes replay denial")

        let superseded = delayed()
        await gate.waitForRequest(6)
        let head = try journal.prepare(entry.operations[0].request.id, against: entry.confirmed.header.version)
        _ = try await journal.acknowledge(sample.member.perform(head))
        _ = try await journal.checkpoint(sample.member.load(sample.gameID), access: sample.member.authorize(), operationID: head.id)
        let afterCheckpoint = try persistedJournalBytes(sample)
        gate.finish(5, with: .failure(GroupRosterError.accessLost))
        _ = await superseded.value
        try check(groups.containsGroup(group) && (try persistedJournalBytes(sample)) == afterCheckpoint,
                  "A denial from an operation with a superseded head cannot evict membership or touch the next operation")

        _ = await groups.gameSync.run(replayJob(sample, journal: journal, groups: groups,
                                              load: { throw GroupGameError.gameDeleted }))
        try check(groups.containsGroup(group) && (try cache.load(account: account)).groups == [group] &&
                  groups.gameReviewContext(for: sample.scope)?.gameUnavailable == true &&
                  groups.gameReviewContext(for: sample.scope)?.membershipDenied == false,
                  "Replay game deletion hides only the game and preserves group membership")
    }

    private static func replayJob(
        _ fixture: ReplayFixture, journal: GroupGameJournal.Game, groups: GroupsModel,
        load: (() async throws -> (GroupGameSnapshot, GroupRosterAccess))? = nil,
        submit: ((GroupGameOperation) async throws -> GroupGameReceipt)? = nil
    ) -> GroupGameSyncCoordinator.Job {
        let production = groups.gameSyncJob(for: journal)
        let fake = fixture.job(journal, load: load, send: submit)
        return .init(journal: journal, isCurrent: production.isCurrent, load: fake.load, receipt: fake.receipt,
                     submit: fake.submit, noteAccessFailure: production.noteAccessFailure, scopeAllowed: production.scopeAllowed)
    }

    private static func reviewGameAvailability() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let local = try blockedJournal(sample)
        let group = reviewGroup(sample)
        let otherCreation = sample.fixture.creation()
        _ = try await sample.member.perform(otherCreation)
        let otherScope = GroupGameJournal.Scope(namespace: sample.scope.namespace,
                                                route: .init(group: group, gameID: otherCreation.gameID))
        let otherGame = GroupGameJournal.Game(store: local.store, scope: otherScope)
        let otherSnapshot = try await sample.member.load(otherCreation.gameID)
        let editor = try await sample.member.authorize()
        let otherEntry = try require(otherGame.recordConfirmed(otherSnapshot, access: editor), "Other game in the same group")
        _ = try otherGame.append(reviewHand(sample, number: 1, points: 15), editID: otherEntry.editID, submitImmediately: false)
        _ = try otherGame.flagForReview()
        let groups = await reviewGroups(sample, journal: local.store)
        let reader = GroupRosterAccess(role: .reader, groupID: group.id, account: sample.scope.namespace.account)
        let replacement = GroupGameHeader(id: sample.gameID, groupID: group.id, participants: sample.base.header.participants,
                                          creatorKey: sample.base.header.creatorKey, scorekeeperKey: "owner",
                                          roundCount: 1, completedAt: nil, cancelledAt: nil, createdAt: nil, updatedAt: nil,
                                          version: .init(revision: 2, changeTag: "new"))
        let newer = GroupGameSnapshot(header: replacement, rounds: sample.base.rounds)
        var error: Error?
        var membershipChecks = 0
        let review = GroupGameReviewModel(scope: sample.scope, groups: groups) {
            try await GroupGameReviewModel.readAuthorized(load: {
                if let error { throw error }
                return newer
            }, authorize: {
                membershipChecks += 1
                return reader
            })
        }
        let sibling = GroupGameReviewModel(scope: otherScope, groups: groups) {
            try await GroupGameReviewModel.readAuthorized(load: { try await sample.member.loadWithAccess(otherScope.gameID).game },
                                                          authorize: sample.member.authorize)
        }
        await review.refresh()
        guard case .ready(_, .current(let live, _), let condition) = review.state else {
            throw ReviewFailure("A read-only former scorekeeper should have review access")
        }
        try check(live == newer && condition == "You’re no longer the scorekeeper for this game." && membershipChecks == 1,
                  "Fresh authorization and assignment are current conditions")
        error = CKError(.networkFailure)
        await review.refresh()
        guard case .ready(_, .previouslyConfirmed, _) = review.state else {
            throw ReviewFailure("An unavailable game fetch is not a membership denial")
        }
        try check(!groups.isGameReviewVerified(otherScope), "One game does not grant verification to a sibling in the same group")
        await sibling.refresh()
        let disk = try persistedJournalBytes(sample)
        error = GroupGameError.gameDeleted
        await review.refresh()
        guard case .gameUnavailable = review.state else { throw ReviewFailure("Definitive deletion must restrict game data") }
        let items = try groups.savedGames().review
        let item = try require(items.first { $0.scope == sample.scope }, "Deleted game remains discoverable generically")
        let otherItem = try require(items.first { $0.scope == otherScope }, "The other game's review remains discoverable")
        try check(groups.containsGroup(group) && groups.cachedGroupForGameReview(item) == nil &&
                  groups.cachedGroupForGameReview(otherItem) == group &&
                  membershipChecks == 3 && (try persistedJournalBytes(sample)) == disk,
                  "Deletion rechecks membership, redacts only the game, and preserves the journal")
        let offline = await reviewGroups(sample, online: false)
        let reopened = GroupGameReviewModel(scope: sample.scope, groups: offline) {
            try await GroupGameReviewModel.readAuthorized(load: { throw GroupGameError.gameDeleted }, authorize: { reader })
        }
        await reopened.refresh()
        guard case .connectionRequired = reopened.state, offline.containsGroup(group) else {
            throw ReviewFailure("A stale cached game exposed protected data after relaunch")
        }
        offline.updateDiscoveryPath(available: true)
        await reopened.refresh()
        guard case .gameUnavailable = reopened.state, !offline.isGameReviewVerified(sample.scope) else {
            throw ReviewFailure("A deleted game established a new session verification")
        }
        try check(offline.containsGroup(group) && (try persistedJournalBytes(sample)) == disk,
                  "Game unavailability after reconnect is scoped and leaves the journal unchanged")

        _ = try local.flagForReview(hide: true)
        let external = await reviewGroups(sample, journal: local.store)
        let open = reviewModel(sample, groups: external)
        await open.refresh()
        guard case .ready = open.state else { throw ReviewFailure("A successful exact-scope read permits a hidden journal") }
        external.updateDiscoveryPath(available: false)
        await open.refresh()
        guard case .accessUnverified = open.state else { throw ReviewFailure("Session verification bypassed a durable hide flag") }
        external.updateDiscoveryPath(available: true)
        let externalSibling = GroupGameReviewModel(scope: otherScope, groups: external) { (otherSnapshot, reader) }
        await externalSibling.refresh()
        try await expect(GroupRosterError.accessLost, "Share denial is propagated from another application path") {
            _ = try await external.loadRoster(for: group) { _ in throw GroupRosterError.accessLost }
        }
        guard case .accessLost = open.state, case .accessLost = externalSibling.state else {
            throw ReviewFailure("External permission loss did not redact both games in the group")
        }
    }

    private static func ownerDeletionRetryAfterRead() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let local = try sample.open()
        var deletionObserved = false
        var attempts: [UUID] = []
        let scoring = GroupGameScoring(hasGroup: { true }, load: {
            let result = try await sample.owner.loadWithAccess(sample.gameID)
            return .init(game: result.game, access: result.access, scorekeeperName: nil)
        }, perform: { operation in
            let receipt = try await sample.owner.perform(operation)
            attempts.append(operation.id)
            if attempts.count == 1 { throw GroupAtomicWriteError.unconfirmed(CKError(.networkFailure)) }
            return receipt
        }, journal: { local }, gameIsUnavailable: { deletionObserved })
        scoring.online = true
        await scoring.refresh()
        await scoring.delete(from: sample.base.header.version)
        deletionObserved = true
        try check(!scoring.canShowGame && scoring.canRetry, "A known deletion does not suppress an owner's pending receipt recovery")
        await scoring.retry()
        try check(scoring.isDeleted && attempts.count == 2 && Set(attempts).count == 1 && sample.fixture.transport.commits == 2,
                  "Retry recovers the same owner deletion receipt without another write")
    }

    private static func blockedJournal(_ sample: ReplayFixture) throws -> GroupGameJournal.Game {
        let local = try sample.open()
        _ = try sample.queue([reviewHand(sample, number: 1, points: 6)], in: local)
        _ = try local.flagForReview()
        return local
    }

    private static func reviewHand(_ sample: ReplayFixture, round: Int = 1, number: Int, points: Int) -> GroupGameOperation.Action {
        .saveHand(round: round, hand: GroupGameHand(number: number, scores: [
            sample.fixture.playerIDs[0]: points, sample.fixture.playerIDs[1]: points + 100
        ]))
    }

    private static func reviewGroup(_ sample: ReplayFixture) -> GroupSummary {
        GroupSummary(id: sample.scope.groupID, zoneOwner: sample.scope.zoneOwner, name: "Review group", isOwner: sample.scope.isOwner)
    }

    private static func reviewCacheURL(_ sample: ReplayFixture) -> URL {
        sample.directory.appending(path: "review-cache.store")
    }

    private static func reviewGroups(
        _ sample: ReplayFixture, journal: GroupGameJournal? = nil, cached: [GroupSummary]? = nil, online: Bool = true,
        persistCache: @escaping @MainActor (GroupCache, GroupCacheSnapshot, String) throws -> Void = { try $0.save($1, account: $2) }
    ) async -> GroupsModel {
        let groups = GroupsModel(containerIdentifier: sample.scope.namespace.container, cacheURL: reviewCacheURL(sample),
                                 journalURL: sample.directory.appending(path: "journal.store"), journal: journal,
                                 persistCache: persistCache)
        groups.updateDiscoveryPath(available: online)
        await groups.refresh(accountID: { sample.scope.namespace.account }, discover: { .init(groups: cached ?? [reviewGroup(sample)]) })
        groups.setGameSyncForeground(true)
        return groups
    }

    private static func reviewModel(_ sample: ReplayFixture, groups: GroupsModel) -> GroupGameReviewModel {
        GroupGameReviewModel(scope: sample.scope, groups: groups) {
            try await GroupGameReviewModel.readAuthorized(load: { try await sample.member.loadWithAccess(sample.gameID).game },
                                                          authorize: sample.member.authorize)
        }
    }

    private static func reviewScoring(
        _ sample: ReplayFixture, groups: GroupsModel, journal: GroupGameJournal.Game
    ) -> GroupGameScoring {
        GroupGameScoring(hasGroup: { groups.containsGroup(reviewGroup(sample)) }, load: {
            throw ReviewFailure("Conflicted detail used an ordinary scoring read")
        }, perform: { _ in
            throw ReviewFailure("Conflicted detail attempted a write")
        }, journal: { journal }, coordinator: groups.gameSync, makeConflictReview: { _ in
            reviewModel(sample, groups: groups)
        })
    }

    private static func journalContext(_ sample: ReplayFixture) throws -> ModelContext {
        let schema = Schema([GroupGameJournalRecord.self])
        let configuration = ModelConfiguration("GroupGameJournal", schema: schema,
                                               url: sample.directory.appending(path: "journal.store"), cloudKitDatabase: .none)
        return ModelContext(try ModelContainer(for: schema, configurations: configuration))
    }

    private static func persistedJournalBytes(_ sample: ReplayFixture) throws -> [String: Data] {
        let rows = try journalContext(sample).fetch(FetchDescriptor<GroupGameJournalRecord>())
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0.payload) })
    }

    private struct ReviewFailure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private typealias ReviewReadGate = RequestGate<(GroupGameSnapshot, GroupRosterAccess)>

    private final class RequestGate<Reply> {
        private var requests: [CheckedContinuation<Reply, Error>?] = []
        private var requestWaiter: CheckedContinuation<Void, Never>?

        func read() async throws -> Reply {
            try await withCheckedThrowingContinuation { continuation in
                requests.append(continuation)
                requestWaiter?.resume()
                requestWaiter = nil
            }
        }

        func waitForRequest(_ count: Int) async {
            while requests.count < count {
                await withCheckedContinuation { requestWaiter = $0 }
            }
        }

        func finish(_ index: Int, with result: Result<Reply, Error>) {
            requests[index]?.resume(with: result)
            requests[index] = nil
        }
    }
}
