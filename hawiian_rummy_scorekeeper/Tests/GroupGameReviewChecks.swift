import CloudKit
import Foundation
import Network
import Observation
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
        try await discardWholeChangeSet()
        try await discardMembershipAndLifecycle()
        try await discardRejectsInvalidEvidence()
        try await resolutionReservations()
        try await resolutionAuthorizationFences()
        try await reconcileBlockedReceipts()
        try await reconcileReadback()
        try await ordinaryRefreshAfterDiscard()
        try await ordinaryRefreshScopeFences()
        try await recoverCompatibleChangeSet()
        try await recoveryRejectsIneligibleChanges()
        try await recoveryFencesAndReservations()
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

    private static func discardWholeChangeSet() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let journal = try sample.open()
        let actions = (1...7).map { reviewHand(sample, number: $0, points: $0) } +
            [reviewHand(sample, number: 1, points: 55), .startNextRound,
             reviewHand(sample, round: 2, number: 1, points: 99), .complete]
        let pending = try sample.queue(actions, in: journal)
        try await expect(GroupGameJournalError.invalidEntry, "Ordinary pending work cannot be explicitly discarded") {
            try journal.discard(pending)
        }
        try journal.deferRetry(until: .now.addingTimeInterval(120))
        let blocked = try require(journal.flagForReview(), "Local-only change set")
        let group = reviewGroup(sample)
        let creation = sample.fixture.creation()
        _ = try await sample.member.perform(creation)
        let sibling = GroupGameJournal.Game(store: journal.store,
            scope: .init(namespace: sample.scope.namespace, route: .init(group: group, gameID: creation.gameID)))
        let access = try await sample.member.authorize()
        let siblingBase = try await sample.member.load(creation.gameID)
        let siblingEntry = try require(sibling.recordConfirmed(siblingBase, access: access), "Unrelated journal")
        let groups = await reviewGroups(sample, journal: journal.store)
        let siblingContext = try require(groups.gameResolutionContext(for: sibling.scope), "Sibling game context")
        try await expect(GroupGameResolutionError.stale, "A different game’s context cannot authorize this change set") {
            _ = try await groups.resolveGameReview(blocked, context: siblingContext, action: .discard,
                reads: discardReads { throw ReviewFailure("A sibling game reached authorization") }, isRequested: { true })
        }
        var membershipReads = 0
        let reads = discardReads {
            membershipReads += 1
            return access
        }
        let review = GroupGameReviewModel(scope: sample.scope, groups: groups,
            readShared: { (sample.base, access) }, resolutionReads: reads)
        await review.refresh()
        guard case .discard(let confirmation) = review.resolutionOffer else { throw ReviewFailure("Discard offer missing") }
        let original = try persistedJournalBytes(sample)
        let before = sample.fixture.transport.commits
        try check(confirmation.changeCount == actions.count && membershipReads == 0,
                  "Reviewing the confirmation, then cancelling it, performs no resolution work")
        try check(try persistedJournalBytes(sample) == original, "Presenting the confirmation preserves journal bytes")

        sample.failNextSave = true
        await review.discard(confirmation)
        try check(try sample.open().load() == blocked && persistedJournalBytes(sample) == original &&
                  membershipReads == 1 && review.resolutionMessage?.contains("still here") == true &&
                  !groups.gameSync.isRunning(sample.scope), "Failed local save preserves every operation on reopen and releases the scope")
        let changeID = groups.gameSync.changeID
        await review.discard(confirmation)
        guard case .resolved("Local changes discarded.") = review.state else { throw ReviewFailure("Discard success state missing") }
        let saved = try require(sample.open().load(), "Reopened discarded journal")
        try check(saved.operations.isEmpty && !saved.needsReview && !saved.canResume && !saved.isEligible &&
                  saved.confirmed == blocked.confirmed && saved.lastSequence == blocked.lastSequence &&
                  saved.editID != blocked.editID && saved.retryNotBefore == nil && groups.gameSync.changeID != changeID,
                  "One durable save removes the full set, preserves the checkpoint and clears obsolete local eligibility")
        try check(try sibling.load() == siblingEntry && sample.fixture.transport.commits == before && membershipReads == 2,
                  "Discard leaves the sibling and authoritative records intact")
        try await expect(GroupGameError.invalidTransition, "Offline append cannot reuse discarded eligibility") {
            _ = try journal.append(actions[0], editID: saved.editID, submitImmediately: false)
        }
        let verified = try require(journal.recordConfirmed(sample.base, access: access), "Fresh ordinary read")
        let subsequent = try journal.append(actions[0], editID: verified.editID, submitImmediately: false)
        _ = try journal.flagForReview()
        await review.discard(confirmation)
        try check(try sample.open().load()?.operations.first?.request.id == subsequent.operations.first?.request.id,
                  "Stale or repeated confirmation leaves subsequent scoring work alone")
    }

    private enum DiscardRefreshScenario: String, CaseIterable {
        case unobservedConflict, observedConflict, oldFailure, oldCancellation, freshFailure, failedDiscard, newerConflict, newerPendingWork

        var observesConflict: Bool { self != .unobservedConflict }
    }

    private static func ordinaryRefreshAfterDiscard() async throws {
        var failures: [String] = []
        for scenario in DiscardRefreshScenario.allCases {
            do {
                try await ordinaryRefreshAfterDiscard(scenario)
            } catch {
                failures.append("\(scenario.rawValue): \(error)")
            }
        }
        if !failures.isEmpty { throw ReviewFailure(failures.joined(separator: "\n")) }
    }

    private static func ordinaryRefreshAfterDiscard(_ scenario: DiscardRefreshScenario) async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let journal = try sample.open()
        let access = try await sample.member.authorize()
        let seeded = try require(journal.recordConfirmed(sample.base, access: access), "Confirmed scorecard before the conflict")
        let oldContext = try journal.refreshContext()
        let groups = await reviewGroups(sample, journal: journal.store)
        let reads = RequestGate<GroupGameScoring.Detail>()
        let oldDetail = GroupGameScoring.Detail(game: sample.base, access: access, scorekeeperName: "You")
        let makeReview = {
            GroupGameReviewModel(scope: sample.scope, groups: groups, readShared: {
                try await sample.member.loadWithAccess(sample.gameID)
            }, resolutionReads: discardReads(authorize: sample.member.authorize))
        }
        let scoring = GroupGameScoring(hasGroup: { groups.containsGroup(reviewGroup(sample)) }, load: reads.read,
            perform: { _ in throw ReviewFailure("A refresh attempted an authoritative write") },
            journal: { journal }, coordinator: groups.gameSync,
            noteGameUnavailable: { groups.noteGameUnavailableForReview(sample.scope) },
            makeConflictReview: { _ in makeReview() })
        scoring.online = true
        let olderRefresh = Task { await scoring.refresh() }
        await reads.waitForRequest(1)

        let action = reviewHand(sample, number: 1, points: 42)
        _ = try journal.append(action, editID: seeded.editID, submitImmediately: false)
        let blocked = try require(journal.flagForReview(), "Local-only conflict while ordinary refresh waits")
        if scenario.observesConflict { scoring.journalDidChange() }
        try check(scoring.hasWorkToReview == scenario.observesConflict, "Only a notified model observes the conflict")
        let review = scoring.conflictReview ?? makeReview()
        await review.refresh()
        guard case .discard(let confirmation) = review.resolutionOffer else { throw ReviewFailure("No discard offer") }

        if scenario == .failedDiscard { sample.failNextSave = true }
        await review.discard(confirmation)
        let discarded = try require(journal.load(), "Journal after the discard attempt")
        if scenario == .newerConflict || scenario == .newerPendingWork {
            let fresh = try require(journal.recordConfirmed(sample.base, access: access), "Fresh read after discard")
            _ = try journal.append(action, editID: fresh.editID, submitImmediately: false)
            if scenario == .newerConflict { _ = try journal.flagForReview() }
        }
        if scenario.observesConflict { scoring.journalDidChange() }
        let stillShowsConflict = scoring.hasWorkToReview
        if scenario == .oldCancellation { olderRefresh.cancel() }
        let oldResponse: Result<GroupGameScoring.Detail, Error> = switch scenario {
        case .oldFailure: .failure(GroupGameError.gameNotFound)
        case .oldCancellation: .failure(CancellationError())
        default: .success(oldDetail)
        }
        reads.finish(0, with: oldResponse)
        await olderRefresh.value

        if scenario == .failedDiscard {
            try check(try journal.load() == blocked && scoring.hasWorkToReview && scoring.conflictReview === review &&
                      review.resolutionMessage?.contains("still here") == true && reads.count == 1,
                      "Failed discard preserves the original conflict and keeps it inspectable")
            return
        }
        guard case .resolved("Local changes discarded.") = review.state else {
            throw ReviewFailure("The existing review sheet lost its successful result")
        }
        if scenario == .newerConflict {
            let newer = try require(journal.load(), "Newer conflict")
            try check(stillShowsConflict && scoring.hasWorkToReview && newer.hasWorkToReview &&
                      newer.operations.first?.request.id != blocked.operations.first?.request.id && reads.count == 1,
                      "An old resolution notification cannot clear a newer conflict")
            let newerReview = try require(scoring.conflictReview, "Review of newer local work")
            await newerReview.refreshIfNeeded()
            guard case .ready(let inspection, _, _) = newerReview.state else {
                throw ReviewFailure("The new conflict inherited the previous review’s resolved state")
            }
            try check(inspection.operations.first?.id == newer.operations.first?.request.id, "Open the newer conflict")
            return
        }
        if scenario == .newerPendingWork {
            let newer = try require(journal.load(), "Newer ordinary work")
            try check(!stillShowsConflict && !scoring.hasWorkToReview && !newer.operations.isEmpty &&
                      !newer.needsReview && newer.operations.first?.request.id != blocked.operations.first?.request.id &&
                      reads.count == 1, "A delayed resolution notification preserves newer ordinary work")
            return
        }

        try check(discarded.confirmed.header.version == oldDetail.game.header.version && discarded.editID != blocked.editID &&
                  (try journal.load()) == discarded && !discarded.isEligible && !scoring.canScore && !scoring.hasLiveSnapshot,
                  "The equal-revision reply cannot restore old authority or alter the cleared journal")
        try check(!stillShowsConflict && !scoring.hasWorkToReview && scoring.conflictReview == nil,
                  "The parent clears the conflict while its older refresh is still suspended")
        try check(groups.gameReviewContext(for: sample.scope)?.gameUnavailable == false,
                  "An obsolete game-read error cannot mark the resolved game unavailable")
        if scenario == .unobservedConflict {
            try await expect(GroupGameJournalError.staleEditor, "Persistence independently rejects the old refresh context") {
                _ = try journal.recordConfirmed(oldDetail.game, access: oldDetail.access, refreshing: oldContext)
            }
            try check(try journal.load() == discarded, "Rejected writeback leaves the post-discard row intact")
        }
        let refresh = scenario.observesConflict ? nil : Task { await scoring.refresh() }
        await reads.waitForRequest(2)
        // The follow-up was started from the clean journal. It can establish current eligibility on success.
        reads.finish(1, with: scenario == .freshFailure ? .failure(CKError(.networkFailure)) : .success(oldDetail))
        await refresh?.value
        while scoring.isRefreshing {
            await withCheckedContinuation { continuation in
                withObservationTracking { _ = scoring.isRefreshing } onChange: { continuation.resume() }
            }
        }
        let current = try require(journal.load(), "Journal after the fresh ordinary refresh")
        try check(current.operations.isEmpty && !current.needsReview && current.lastSequence == discarded.lastSequence &&
                  !scoring.hasWorkToReview && reads.count == 2, "Exactly one follow-up converges without restoring old work")
        if scenario == .freshFailure {
            try check(current == discarded && !scoring.canScore && !scoring.hasLiveSnapshot && scoring.loadIssue != nil,
                      "Failed follow-up leaves offline scoring disabled")
        } else {
            try check(current.isEligible && scoring.canScore && scoring.hasLiveSnapshot && scoring.detail?.game == sample.base,
                      "A read begun after discard can establish the current scorekeeper’s eligibility")
        }
    }

    private static func ordinaryRefreshScopeFences() async throws {
        for scenario in ["different game", "different account", "old membership denial", "current membership denial", "current unavailable game"] {
            let sample = try await ReplayFixture()
            defer { sample.cleanup() }
            let journal = try sample.open()
            let access = try await sample.member.authorize()
            let seeded = try require(journal.recordConfirmed(sample.base, access: access), "Original scorecard")
            let sibling = try await ReplayFixture()
            defer { sibling.cleanup() }
            let siblingJournal = try sibling.open()
            let siblingAccess = try await sibling.member.authorize()
            let siblingEntry = try require(siblingJournal.recordConfirmed(sibling.base, access: siblingAccess), "Unrelated game")
            let groups = await reviewGroups(sample, journal: journal.store)
            let reads = RequestGate<GroupGameScoring.Detail>()
            var current = journal
            let scoring = GroupGameScoring(
                hasGroup: { groups.scoringAccount == sample.scope.namespace.account && groups.containsGroup(reviewGroup(sample)) },
                load: reads.read, perform: { _ in throw ReviewFailure("Read attempted a write") },
                journal: { current }, coordinator: groups.gameSync,
                noteGameUnavailable: { groups.noteGameUnavailableForReview(sample.scope) })
            scoring.online = true
            let prior = Task { await scoring.refresh() }
            await reads.waitForRequest(1)
            switch scenario {
            case "different game", "old membership denial": current = siblingJournal
            case "different account":
                await groups.refresh(accountID: { "Replacement account" }, discover: { .init(groups: []) })
            default: break
            }
            let response: Result<GroupGameScoring.Detail, Error> = switch scenario {
            case "old membership denial", "current membership denial": .failure(GroupRosterError.accessLost)
            case "current unavailable game": .failure(GroupGameError.gameNotFound)
            default: .success(.init(game: sample.base, access: access, scorekeeperName: "You"))
            }
            reads.finish(0, with: response)
            await prior.value
            let isCurrentDenial = scenario == "current membership denial"
            let isCurrentUnavailable = scenario == "current unavailable game"
            try check(!scoring.hasLiveSnapshot && (try siblingJournal.load()) == siblingEntry && reads.count == 1,
                      "A fenced refresh cannot publish stale authority or mutate an unrelated game")
            if isCurrentDenial || isCurrentUnavailable {
                try check(try journal.load()?.isEligible == false, "A current definitive error preserves the ordinary journal hide behavior")
            } else {
                try check(try journal.load() == seeded, "A superseded callback leaves the original journal intact")
            }
            if isCurrentDenial || scenario == "old membership denial" {
                try check(scoring.canView != isCurrentDenial, "Only a current membership denial invalidates the model")
            }
            if isCurrentUnavailable {
                try check(groups.gameReviewContext(for: sample.scope)?.gameUnavailable == true,
                          "A current missing-game result still updates the exact scope")
            }
        }
    }

    private static func discardMembershipAndLifecycle() async throws {
        for scenario in ["former scorekeeper", "completed", "cancelled", "deleted", "missing", "transient"] {
            let sample = try await ReplayFixture()
            defer { sample.cleanup() }
            let journal = try blockedJournal(sample)
            let group = reviewGroup(sample)
            let reader = sample.fixture.games(.reader, account: sample.scope.namespace.account)
            func operation(_ action: GroupGameOperation.Action) -> GroupGameOperation {
                .init(id: UUID(), groupID: group.id, gameID: sample.gameID, expectedVersion: sample.base.header.version, action: action)
            }
            switch scenario {
            case "former scorekeeper":
                _ = try await sample.owner.perform(operation(.reassignScorekeeper(participantKey: sample.fixture.scorekeeperKey("owner-participant"))))
            case "completed":
                _ = try await sample.member.perform(operation(.complete))
            case "cancelled":
                _ = try await sample.owner.perform(operation(.cancel))
            case "deleted":
                _ = try await sample.owner.perform(operation(.delete))
            default: break
            }
            let groups = await reviewGroups(sample, journal: journal.store)
            let resolution = discardReads(authorize: reader.authorize)
            let review = GroupGameReviewModel(scope: sample.scope, groups: groups, readShared: {
                try await GroupGameReviewModel.readAuthorized(load: {
                    if scenario == "missing" { throw GroupGameError.gameNotFound }
                    if scenario == "transient" { throw CKError(.networkFailure) }
                    return try await reader.load(sample.gameID)
                }, authorize: reader.authorize)
            }, resolutionReads: resolution)
            await review.refresh()
            if scenario == "transient" {
                guard case .connectionRequired = review.state, case .hidden = review.resolutionOffer else {
                    throw ReviewFailure("A transient game read must not enable generic discard")
                }
                continue
            }
            let generic = scenario == "deleted" || scenario == "missing"
            if generic {
                guard case .gameUnavailable = review.state, case .unavailable = review.resolutionOffer else {
                    throw ReviewFailure("Game unavailability alone must not authorize discard")
                }
                await review.refreshIfNeeded()
                guard case .gameUnavailable = review.state, !groups.isGameReviewVerified(sample.scope),
                      try groups.loadGameReviewEntry(sample.scope) == nil else {
                    throw ReviewFailure("Membership-only authorization exposed unavailable game details")
                }
            }
            guard case .discard(let confirmation) = review.resolutionOffer else {
                throw ReviewFailure("Verified reader could not discard in scenario \(scenario)")
            }
            try check(confirmation.changeCount == (generic ? nil : 1), "The unavailable-game confirmation is generic")
            let before = sample.fixture.transport.commits
            await review.discard(confirmation)
            guard case .resolved = review.state else { throw ReviewFailure("Reader discard did not resolve \(scenario)") }
            try check(try sample.open().load()?.operations.isEmpty == true && sample.fixture.transport.commits == before,
                      "Membership-only discard sends zero authoritative writes in \(scenario)")
            if generic {
                let reopened = GroupGameReviewModel(scope: sample.scope, groups: groups, readShared: {
                    throw ReviewFailure("A deleted-game review attempted to load protected details")
                }, resolutionReads: resolution)
                await reopened.refresh()
                guard case .gameUnavailable = reopened.state, case .unavailable = reopened.resolutionOffer,
                      reopened.resolutionMessage == nil else {
                    throw ReviewFailure("A cleared deleted-game journal must not be reported as damaged or unverified")
                }
            }
        }
    }

    private static func discardRejectsInvalidEvidence() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let journal = try blockedJournal(sample)
        let valid = try require(journal.load(), "Valid change set")
        let context = try journalContext(sample)
        let row = try require(context.fetch(FetchDescriptor<GroupGameJournalRecord>()).first, "Persisted change set")
        var inconsistent = valid
        inconsistent.operations[0].committedVersion = sample.base.header.version
        var boundary = valid
        boundary.lastSequence += 1
        var dependency = valid
        let first = valid.operations[0].request
        dependency.operations[0].request = .init(id: first.id, groupID: first.groupID, gameID: first.gameID,
            expectedVersion: nil, action: reviewHand(sample, number: 2, points: 2))
        for entry in [inconsistent, boundary, dependency] {
            row.payload = try JSONEncoder().encode(entry)
            try context.save()
            try await expect(GroupGameResolutionError.ineligible, "Inconsistent or invalid local sequence must be retained") {
                try journal.discard(entry)
            }
            try check(try journal.load() == entry, "Rejected discard preserves the invalid entry")
        }
        row.payload = Data("invalid JSON".utf8)
        try context.save()
        do {
            try journal.discard(valid)
            throw ReviewFailure("Unreadable journal was discarded")
        } catch is DecodingError {
            try check(try persistedJournalBytes(sample).values.first == row.payload, "Unreadable bytes are preserved")
        }
    }

    private static func discardReads(authorize: @escaping () async throws -> GroupRosterAccess) -> GroupsModel.GameResolutionReads {
        .init(authorize: authorize, receipt: { _ in throw ReviewFailure("Discard read a receipt") },
              load: { throw ReviewFailure("Discard read a game") })
    }

    private static func resolutionReservations() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let journal = try sample.open()
        let groups = await reviewGroups(sample, journal: journal.store)
        groups.setGameSyncForeground(false)
        let sync = groups.gameSync
        let wasPaused = sync.automaticReplayPaused
        if wasPaused { sync.setAutomaticReplayPaused(false) }
        defer { if wasPaused { sync.setAutomaticReplayPaused(true) } }
        let access = try await sample.member.authorize()
        let actions = [reviewHand(sample, number: 1, points: 12), reviewHand(sample, number: 2, points: 24)]
        _ = try sample.queue(actions, in: journal)
        let preflight = ReviewReadGate()
        var submissions = 0
        let replay = sample.job(journal, load: preflight.read, send: { _ in
            submissions += 1
            throw ReviewFailure("Replay submitted a head after the conflict changed")
        })
        let activeReplay = Task { await sync.run(replay, automatic: true) }
        await preflight.waitForRequest(1)
        let blocked = try require(journal.flagForReview(), "Review state while replay is suspended before prepare")
        groups.setGameSyncForeground(true)
        let context = try require(groups.gameResolutionContext(for: sample.scope), "Online context")
        let auth = RequestGate<GroupRosterAccess>()
        let reads = discardReads(authorize: auth.read)
        try await expect(GroupGameResolutionError.busy, "Discard must respect active automatic replay") {
            _ = try await groups.resolveGameReview(blocked, context: context, action: .discard,
                                                   reads: discardReads { access }, isRequested: { true })
        }
        try check(sync.isRunning(sample.scope), "Discard must leave the preflight reservation intact")
        preflight.finish(0, with: .success((sample.base, access)))
        _ = await activeReplay.value
        try check(try journal.load() == blocked && submissions == 0, "Obsolete preflight cannot freeze or submit the head")

        let discard = Task {
            try await groups.resolveGameReview(blocked, context: context, action: .discard, reads: reads, isRequested: { true })
        }
        await auth.waitForRequest(1)
        try check(sync.isRunning(sample.scope), "Fresh authorization holds the same scope reservation")
        _ = await sync.run(replay)
        _ = await sync.run(replay, automatic: true)
        try await expect(GroupGameResolutionError.busy, "A duplicate discard cannot take over the reservation") {
            _ = try await groups.resolveGameReview(blocked, context: context, action: .discard,
                                                   reads: discardReads { access }, isRequested: { true })
        }

        let other = try await ReplayFixture()
        defer { other.cleanup() }
        let otherJournal = try other.open()
        _ = try other.queue([reviewHand(other, number: 1, points: 7)], in: otherJournal)
        _ = await sync.run(other.job(otherJournal), automatic: true)
        try check(try otherJournal.load()?.operations.isEmpty == true && other.fixture.transport.commits == 2,
                  "Unrelated automatic replay can finish while the discard scope is reserved")
        auth.finish(0, with: .success(access))
        _ = try await discard.value
        _ = await sync.run(replay, automatic: true)
        try check(try journal.load()?.operations.isEmpty == true && !sync.isRunning(sample.scope) && submissions == 0,
                  "Manual and queued automatic jobs reload the journal and cannot freeze a cleared head")

        let saved = try require(otherJournal.load(), "Unrelated replay checkpoint")
        let queued = try otherJournal.append(reviewHand(other, number: 2, points: 18), editID: saved.editID, submitImmediately: false)
        let scheduler = GroupGameSyncCoordinator()
        if scheduler.automaticReplayPaused { scheduler.setAutomaticReplayPaused(false) }
        defer { if wasPaused { scheduler.setAutomaticReplayPaused(true) } }
        let scan = AsyncStream<Void>.makeStream()
        let barrier = GroupGameSyncCoordinator.Job(journal: journal, isCurrent: {
            scan.continuation.finish()
            return true
        }, load: replay.load, receipt: replay.receipt, submit: replay.submit)
        try await scheduler.withResolution(other.scope) {
            scheduler.schedule { [other.job(otherJournal), barrier] }
            for await _ in scan.stream {}
            try check(try otherJournal.load() == queued && other.fixture.transport.commits == 2,
                      "The automatic worker leaves a pending head untouched while a resolution owns its scope")
        }
        _ = await scheduler.run(other.job(otherJournal), automatic: true)
        try check(try otherJournal.load()?.operations.isEmpty == true && other.fixture.transport.commits == 3,
                  "A pending job can proceed after the reservation releases")
    }

    private static func resolutionAuthorizationFences() async throws {
        for scenario in ["path", "foreground", "account", "denial", "request", "verification", "journal", "cancellation", "verified denial"] {
            let sample = try await ReplayFixture()
            defer { sample.cleanup() }
            let journal = try blockedJournal(sample)
            let entry = try require(journal.load(), "Discard authorization fixture")
            let groups = await reviewGroups(sample, journal: journal.store)
            let context = try require(groups.gameResolutionContext(for: sample.scope), "Verified scoring identity")
            let access = try await sample.member.authorize()
            let gate = RequestGate<GroupRosterAccess>()
            let attempt = Task {
                try await groups.resolveGameReview(entry, context: context, action: .discard,
                    reads: discardReads(authorize: gate.read), isRequested: { true })
            }
            await gate.waitForRequest(1)
            switch scenario {
            case "path":
                groups.updateDiscoveryPath(available: false)
                groups.updateDiscoveryPath(available: true)
            case "foreground":
                groups.setGameSyncForeground(false)
                groups.setGameSyncForeground(true)
            case "account":
                groups.prepareForAccountRefresh()
                try check(groups.gameResolutionContext(for: sample.scope) == nil, "Unverified identity blocks resolution")
            case "denial":
                groups.invalidateReviewMembership(sample.scope)
            case "request":
                _ = groups.beginGameReviewRequest(sample.scope)
            case "verification":
                let sibling = GroupGameJournal.Scope(namespace: sample.scope.namespace,
                    route: .init(group: reviewGroup(sample), gameID: UUID()))
                let current = try require(groups.gameReviewContext(for: sibling), "Current group context")
                let verification = groups.beginGameReviewRequest(sibling)
                groups.recordGameReviewVerification(verification, scope: sibling, context: current)
            case "journal":
                let data = try journalContext(sample)
                let row = try require(data.fetch(FetchDescriptor<GroupGameJournalRecord>()).first, "Journal being confirmed")
                var newer = entry
                let head = entry.operations[0].request
                newer.operations[0].request = .init(id: head.id, groupID: head.groupID, gameID: head.gameID,
                    expectedVersion: entry.confirmed.header.version, action: head.action)
                row.payload = try JSONEncoder().encode(newer)
                try data.save()
                try check(try journal.load()?.editID == entry.editID, "Frozen evidence can change without rotating the editor ID")
            case "cancellation":
                attempt.cancel()
            default: break
            }
            let before = try persistedJournalBytes(sample)
            let sendsDenial = ["request", "verification", "verified denial"].contains(scenario)
            gate.finish(0, with: sendsDenial ? .failure(GroupRosterError.accessLost) : .success(access))
            switch await attempt.result {
            case .failure(let error) where scenario == "cancellation" && error is CancellationError: break
            case .failure(let error) where scenario == "verified denial" && (error as? GroupRosterError) == .accessLost: break
            case .failure(let error) where (error as? GroupGameResolutionError) == .stale: break
            default: throw ReviewFailure("Resolution context fence failed in \(scenario)")
            }
            try check(try persistedJournalBytes(sample) == before && !groups.gameSync.isRunning(sample.scope),
                      "Rejected \(scenario) result preserves data and releases the reservation")
            if ["request", "verification"].contains(scenario) {
                try check(groups.containsGroup(reviewGroup(sample)), "Superseded denial must not revoke current membership")
            }
            if ["denial", "verified denial"].contains(scenario) {
                let denied = try require(groups.gameReviewContext(for: sample.scope), "Denied review context")
                try check(denied.membershipDenied && !groups.containsGroup(reviewGroup(sample)),
                          "Current membership denial reaches centralized redaction")
                try await expect(GroupGameResolutionError.stale, "A denied member cannot start discard") {
                    let context = try require(groups.gameResolutionContext(for: sample.scope), "Denied resolution context")
                    _ = try await groups.resolveGameReview(entry, context: context, action: .discard,
                        reads: discardReads { throw ReviewFailure("Denied member reached verification") }, isRequested: { true })
                }
            }
        }
    }

    private static func reconcileBlockedReceipts() async throws {
        for scenario in ["missing", "malformed", "actor", "fingerprint", "revision", "reader", "network", "acknowledgment save", "stale receipt"] {
            let sample = try await ReplayFixture()
            defer { sample.cleanup() }
            let journal = try sample.open()
            let (request, blocked) = try frozenChangeSet(sample, journal: journal, withTail: true)
            try await expect(GroupGameResolutionError.ineligible, "An uncertain frozen head blocks the whole discard") {
                try journal.discard(blocked)
            }
            let recordID = sample.member.receiptID(for: request)
            if !["missing", "reader", "network"].contains(scenario) {
                _ = try await sample.member.perform(request)
                let receipt = try require(sample.fixture.transport.records[recordID], "Test receipt")
                switch scenario {
                case "malformed": receipt.record["revision"] = nil
                case "actor": receipt.record["actorKey"] = "different actor"
                case "fingerprint": receipt.record["fingerprint"] = "different request"
                case "revision": receipt.record["revision"] = 3
                default: break
                }
            }
            let groups = await reviewGroups(sample, journal: journal.store)
            let role: GroupRosterAccess.Role = scenario == "reader" ? .reader : .editor
            let games = sample.fixture.games(role, account: sample.scope.namespace.account)
            let context = try require(groups.gameResolutionContext(for: sample.scope), "Receipt reconciliation context")
            let before = sample.fixture.transport.commits
            let beforeReads = sample.fixture.transport.receiptReads
            let receiptGate = RequestGate<GroupGameReceipt?>()
            let reads = GroupsModel.GameResolutionReads(authorize: games.authorize, receipt: { frozen in
                try check(frozen == request, "Receipt lookup keeps the original frozen identity and payload")
                if scenario == "network" { throw CKError(.networkFailure) }
                if scenario == "stale receipt" { return try await receiptGate.read() }
                return try await games.receipt(for: frozen)
            }, load: { throw ReviewFailure("An unresolved receipt must not reach shared score readback") })
            if scenario == "acknowledgment save" { sample.failNextSave = true }
            let attempt = Task {
                try await groups.resolveGameReview(blocked, context: context, action: .checkReceipt, reads: reads, isRequested: { true })
            }
            if scenario == "stale receipt" {
                await receiptGate.waitForRequest(1)
                let receipt = try require(try await sample.member.receipt(for: request), "Matching frozen receipt")
                let acknowledged = try require(journal.acknowledge(receipt, reviewing: blocked), "Concurrent local acknowledgment")
                try check(acknowledged.editID == blocked.editID, "Acknowledgment changes evidence without rotating the editor ID")
                receiptGate.finish(0, with: .success(receipt))
                try await expect(GroupGameResolutionError.stale, "Stale receipt cannot apply to a changed head") {
                    _ = try await attempt.value
                }
                try check(try journal.load() == acknowledged, "A superseded receipt callback must keep the newer evidence")
            } else {
                if scenario == "network" {
                    do {
                        _ = try await attempt.value
                        throw ReviewFailure("Network failure was treated as a verified receipt")
                    } catch let error as CKError {
                        try check(error.code == .networkFailure, "Inconclusive transport error remains separate from receipt absence")
                    }
                } else {
                    let expected: GroupGameResolutionError = switch scenario {
                    case "missing": .receiptMissing
                    case "acknowledgment save": .persistence
                    default: .receiptUnverified
                    }
                    try await expect(expected, "Preserve the blocked frozen request for \(scenario)") { _ = try await attempt.value }
                }
                try check(try sample.open().load() == blocked && GroupGameReviewInspection(entry: blocked).resolution == .checkReceipt,
                          "Unverified receipt or failed acknowledgment preserves the original frozen request and tail")
            }
            try check(sample.fixture.transport.commits == before && !groups.gameSync.isRunning(sample.scope),
                      "Receipt reconciliation never submits scoring and releases the reservation")
            if scenario == "reader" {
                try check(sample.fixture.transport.receiptReads == beforeReads, "Readers cannot look up frozen scoring receipts")
            }
        }
    }

    private static func reconcileReadback() async throws {
        for scenario in ["matching tail", "newer tail", "newer final", "older", "conflicting scores", "read failure",
                         "checkpoint save", "interrupted", "deleted"] {
            let sample = try await ReplayFixture()
            defer { sample.cleanup() }
            let journal = try sample.open()
            let withTail = scenario != "newer final"
            let (request, blocked) = try frozenChangeSet(sample, journal: journal, withTail: withTail)
            let committedReceipt = try await sample.member.perform(request)
            let reviewed = scenario == "deleted"
                ? try require(journal.acknowledge(committedReceipt, reviewing: blocked), "Acknowledge before deletion removes the receipt")
                : blocked
            let committed = try await sample.member.load(sample.gameID)
            if ["newer tail", "newer final", "deleted"].contains(scenario) {
                let action: GroupGameOperation.Action = scenario == "deleted" ? .delete :
                    .reassignScorekeeper(participantKey: sample.fixture.scorekeeperKey("owner-participant"))
                _ = try await sample.owner.perform(.init(id: UUID(), groupID: request.groupID, gameID: request.gameID,
                                                        expectedVersion: committed.header.version, action: action))
            }
            let groups = await reviewGroups(sample, journal: journal.store)
            let context = try require(groups.gameResolutionContext(for: sample.scope), "Readback context")
            let gate = RequestGate<GroupGameSnapshot>()
            let before = sample.fixture.transport.commits
            let reads = GroupsModel.GameResolutionReads(authorize: sample.member.authorize, receipt: sample.member.receipt(for:), load: {
                switch scenario {
                case "older": return sample.base
                case "conflicting scores": return .init(header: committed.header, rounds: sample.base.rounds)
                case "interrupted": return try await gate.read()
                case "read failure": throw CKError(.networkFailure)
                case "checkpoint save": sample.failNextSave = true
                default: break
                }
                return try await sample.member.load(sample.gameID)
            })
            let attempt = Task {
                try await groups.resolveGameReview(reviewed, context: context, action: scenario == "deleted" ? .refreshSaved : .checkReceipt,
                                                   reads: reads, isRequested: { true })
            }
            if scenario == "interrupted" {
                await gate.waitForRequest(1)
                try check(try sample.open().load()?.operations.first?.state == .synced(revision: committed.header.version.revision),
                          "Acknowledgment is durable while authoritative readback is suspended")
                attempt.cancel()
                gate.finish(0, with: .success(committed))
            }
            let stored: GroupGameJournal.Entry
            switch await attempt.result {
            case .success(let result):
                try check(["matching tail", "newer final"].contains(scenario), "Unexpected successful readback for \(scenario)")
                stored = try require(result, "Successful reconciliation checkpoint")
                let authoritative = try await sample.member.load(sample.gameID)
                try check(try sample.open().load() == stored && stored.confirmed == authoritative &&
                          stored.operations == Array(blocked.operations.dropFirst()) && stored.needsReview == withTail &&
                          stored.lastSequence == blocked.lastSequence, "Checkpoint retains the entire blocked tail or resolves the final head")
                if withTail {
                    try check(try GroupGameReviewInspection(entry: stored).resolution == .discard, "A checkpointed tail can be reviewed for discard")
                    try await expect(GroupGameResolutionError.stale, "Reconciliation requires a new confirmation for the tail") {
                        try journal.discard(blocked)
                    }
                }
            case .failure(let error):
                let expected: GroupGameResolutionError? = switch scenario {
                case "newer tail": .newerSharedScores
                case "older", "conflicting scores": .refreshPending
                case "checkpoint save": .persistence
                default: nil
                }
                if let expected {
                    try check((error as? GroupGameResolutionError) == expected, "Readback failure classification for \(scenario)")
                } else {
                    try check((scenario == "interrupted" && error is CancellationError) ||
                              (scenario == "read failure" && (error as? CKError)?.code == .networkFailure) ||
                              (scenario == "deleted" && (error as? GroupGameError) == .gameDeleted),
                              "Readback failure classification for \(scenario)")
                }
                stored = try require(sample.open().load(), "Acknowledged head survived interrupted readback")
                try check(try stored.operations.first?.state == .synced(revision: committed.header.version.revision) &&
                          stored.operations.first?.request == request && stored.confirmed == blocked.confirmed &&
                          Array(stored.operations.dropFirst()) == Array(blocked.operations.dropFirst()) &&
                          GroupGameReviewInspection(entry: stored).resolution == .refreshSaved,
                          "Preserve the confirmed base, durable acknowledgment, and entire blocked tail")
            }
            try check(sample.fixture.transport.commits == before && !groups.gameSync.isRunning(sample.scope),
                      "Explicit readback does not submit or automatically reactivate the tail")
            if scenario == "interrupted" || scenario == "checkpoint save" {
                let reader = sample.fixture.games(.reader, account: sample.scope.namespace.account)
                let refreshOnly = GroupsModel.GameResolutionReads(authorize: reader.authorize,
                    receipt: { _ in throw ReviewFailure("An acknowledged save must not read its receipt again") },
                    load: { try await reader.load(sample.gameID) })
                let current = try require(groups.gameResolutionContext(for: sample.scope), "Refresh-only context")
                let remaining = try await groups.resolveGameReview(stored, context: current, action: .refreshSaved,
                                                                   reads: refreshOnly, isRequested: { true })
                try check(remaining?.operations == Array(blocked.operations.dropFirst()) && remaining?.needsReview == true,
                          "A reader can refresh a durable acknowledgment while retaining the blocked tail")
            }
        }
    }

    static func renameRacingPreparedScore() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let journal = try sample.open()
        let actions = [reviewHand(sample, number: 1, points: 8), reviewHand(sample, number: 2, points: 12)]
        let queued = try sample.queue(actions, in: journal)
        let rename = change(sample.base, .rename(title: "Renamed during score replay"))
        sample.fixture.transport.beforeSave = { _ = try await sample.owner.perform(rename) }
        var submissions: [GroupGameOperation] = []
        let job = sample.job(journal, send: { operation in
            submissions.append(operation)
            return try await sample.member.perform(operation)
        })
        await GroupGameSyncCoordinator().run(job)
        let attempted = try require(submissions.first, "The first score was submitted against the old version")
        let shared = try await sample.member.load(sample.gameID)
        let receipt = try await sample.member.receipt(for: attempted)
        let reopened = try sample.open()
        let retained = try require(reopened.load(), "Reopen the retained scoring sequence")
        try check(submissions.count == 1 && attempted.expectedVersion == sample.base.header.version &&
                  receipt == nil && shared.header.title == "Renamed during score replay" &&
                  shared.rounds == sample.base.rounds && retained.confirmed == sample.base && retained.needsReview &&
                  retained.operations.map(\.request) == queued.operations.map(\.request) &&
                  retained.operations.allSatisfy(\.isLocalOnly),
                  "The definitive first-attempt rejection durably preserves the whole sequence for recovery")

        let groups = await reviewGroups(sample, journal: reopened.store)
        let wasPaused = groups.gameSync.automaticReplayPaused
        groups.gameSync.setAutomaticReplayPaused(true)
        defer { groups.gameSync.setAutomaticReplayPaused(wasPaused) }
        let review = GroupGameReviewModel(scope: sample.scope, groups: groups, readShared: {
            try await sample.member.loadWithAccess(sample.gameID)
        }, resolutionReads: .init(authorize: sample.member.authorize,
                                  receipt: { _ in throw ReviewFailure("Definitively rejected work needs no receipt reconciliation") },
                                  load: { try await sample.member.load(sample.gameID) }))
        await review.refresh()
        guard case .available(let confirmation) = review.recoveryOffer else {
            throw ReviewFailure("A rejected first submission should offer Recover Local Changes")
        }
        let commitsAfterRename = sample.fixture.transport.commits
        await review.recover(confirmation)
        let recovered = try require(reopened.load(), "Recovery queued both original hands")
        let projected = try recovered.scorecard()
        try check(recovered.confirmed == shared && !recovered.needsReview && confirmation.changeCount == actions.count &&
                  recovered.operations.map(\.request) == queued.operations.map(\.request) &&
                  sample.fixture.transport.commits == commitsAfterRename,
                  "Recovery adopts the renamed scorecard and queues the same requests without a server write")

        let restart = GroupGameSyncCoordinator()
        await restart.run(job, oneOperation: true)
        await GroupGameSyncCoordinator().run(job)
        await restart.run(job)
        let final = try await sample.owner.load(sample.gameID)
        try check(try reopened.load()?.operations.isEmpty == true && final.header.title == shared.header.title &&
                  final.rounds == projected.rounds && sample.fixture.transport.commits == commitsAfterRename + actions.count &&
                  submissions.dropFirst().map(\.id) == queued.operations.map(\.request.id) &&
                  submissions.dropFirst().compactMap { $0.expectedVersion?.revision } ==
                      actions.indices.map { shared.header.version.revision + $0 },
                  "Each recovered score is applied once on the new revision and the renamed title survives")
        let scoring = GroupGameScoring(hasGroup: { true }, load: {
            let (game, access) = try await sample.member.loadWithAccess(sample.gameID)
            return .init(game: game, access: access, scorekeeperName: "You")
        }, perform: sample.member.perform, journal: { reopened })
        scoring.online = true
        await scoring.refresh()
        scoring.beginScores(round: 1, hand: 3)
        try check(scoring.draft?.hand == 3 && scoring.navigationTitle == shared.header.title,
                  "Normal score entry resumes at the next hand after recovery")
    }

    static func renameRacingAmbiguousScoreRetry() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let journal = try sample.open()
        let queued = try sample.queue([reviewHand(sample, number: 1, points: 9)], in: journal)
        sample.fixture.transport.beforeSave = { throw GroupAtomicWriteError.unconfirmed(CKError(.networkFailure)) }
        await GroupGameSyncCoordinator().run(sample.job(journal))
        let unresolved = try require(journal.load()?.operations.first, "An ambiguous attempt remains frozen")
        try check(unresolved.state == .pendingConfirmation && unresolved.request.expectedVersion == sample.base.header.version &&
                  unresolved.request.id == queued.operations.first?.request.id,
                  "A missing receipt after a transport failure does not reclassify the prepared request")

        let rename = change(sample.base, .rename(title: "Renamed during a score retry"))
        sample.fixture.transport.beforeSave = { _ = try await sample.owner.perform(rename) }
        let reopened = try sample.open()
        await GroupGameSyncCoordinator().run(sample.job(reopened, send: { operation in
            try check(operation == unresolved.request, "A retry must submit the original frozen request")
            return try await sample.member.perform(operation)
        }))
        let retained = try require(reopened.load(), "The unresolved score survives a definitive rejection on retry")
        let shared = try await sample.member.load(sample.gameID)
        try check(retained.needsReview && retained.operations.first?.request == unresolved.request &&
                  (try GroupGameReviewInspection(entry: retained)).resolution == .checkReceipt &&
                  shared.header.title == "Renamed during a score retry" && shared.rounds == sample.base.rounds,
                  "A later stale rejection does not resolve the earlier ambiguous submission")
        let groups = await reviewGroups(sample, journal: reopened.store)
        let review = GroupGameReviewModel(scope: sample.scope, groups: groups, readShared: {
            try await sample.member.loadWithAccess(sample.gameID)
        }, resolutionReads: .init(authorize: sample.member.authorize, receipt: sample.member.receipt(for:),
                                  load: { try await sample.member.load(sample.gameID) }))
        await review.refresh()
        guard case .checkReceipt = review.resolutionOffer, review.recoveryOffer == nil else {
            throw ReviewFailure("An ambiguous submission must offer receipt reconciliation")
        }
        let commits = sample.fixture.transport.commits
        await review.reconcile()
        try check(try reopened.load() == retained && sample.fixture.transport.commits == commits &&
                  review.resolutionMessage?.contains("awaiting confirmation") == true,
                  "An absent receipt keeps the frozen scores on-device and prevents any rewrite or replay")
    }

    private static func recoverCompatibleChangeSet() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let journal = try sample.open()
        let scorer = sample.fixture.games(.editor, account: sample.scope.namespace.account, participantID: "member-participant")
        let access = try await scorer.authorize()
        func perform(_ action: GroupGameOperation.Action, by store: GroupGameStore) async throws {
            let current = try await store.load(sample.gameID)
            _ = try await store.perform(.init(id: UUID(), groupID: sample.scope.groupID, gameID: sample.gameID,
                                              expectedVersion: current.header.version, action: action))
        }
        try await perform(reviewHand(sample, number: 1, points: 11), by: scorer)
        let base = try await scorer.load(sample.gameID)
        _ = try journal.recordConfirmed(base, access: access)

        let groups = await reviewGroups(sample, journal: journal.store)
        let coordinator = groups.gameSync
        let wasPaused = coordinator.automaticReplayPaused
        coordinator.setAutomaticReplayPaused(true)
        defer { coordinator.setAutomaticReplayPaused(wasPaused) }
        let reads = RequestGate<GroupGameScoring.Detail>()
        let scoring = GroupGameScoring(hasGroup: { groups.containsGroup(reviewGroup(sample)) }, load: reads.read,
            perform: { _ in throw ReviewFailure("An ordinary read attempted a write") }, journal: { journal },
            coordinator: coordinator, makeConflictReview: { scope in
                GroupGameReviewModel(scope: scope, groups: groups, readShared: { try await scorer.loadWithAccess(sample.gameID) },
                    resolutionReads: .init(authorize: scorer.authorize, receipt: { _ in throw ReviewFailure("Recovery read a receipt") },
                                           load: { try await scorer.load(sample.gameID) }))
            })
        scoring.online = true
        let oldRefresh = Task { await scoring.refresh() }
        await reads.waitForRequest(1)
        defer { reads.finish(0, with: .failure(CancellationError())) }

        let actions = (2...7).map { reviewHand(sample, number: $0, points: $0) } +
            [reviewHand(sample, number: 2, points: 42), .startNextRound, reviewHand(sample, round: 2, number: 1, points: 23)]
        _ = try sample.queue(actions, in: journal)
        try journal.deferRetry(until: .now.addingTimeInterval(120))
        try await perform(.reassignScorekeeper(participantKey: sample.fixture.scorekeeperKey("owner-participant")), by: sample.owner)
        _ = try journal.flagForReview(hide: true)
        scoring.journalDidChange()
        let review = try require(scoring.conflictReview, "Conflict displayed while an ordinary read waits")
        await review.refresh()
        guard case .unavailable = review.recoveryOffer, case .discard = review.resolutionOffer else {
            throw ReviewFailure("A former scorer can discard but cannot recover")
        }

        try await perform(.reassignScorekeeper(participantKey: sample.fixture.scorekeeperKey("member-participant")), by: sample.owner)
        try await perform(.rename(title: "Renamed while scores were offline"), by: sample.owner)
        let shared = try await scorer.load(sample.gameID)
        await review.refresh()
        guard case .available(let superseded) = review.recoveryOffer else { throw ReviewFailure("Missing recovery offer") }
        let blocked = try require(journal.load(), "Conflict before recovery")
        let bytes = try persistedJournalBytes(sample)
        let before = sample.fixture.transport.commits
        await review.refresh()
        guard case .available(let confirmation) = review.recoveryOffer,
              case .discard(let discard) = review.resolutionOffer else { throw ReviewFailure("Missing recovery or discard offer") }
        await review.recover(superseded)
        await review.recover(discard)
        try check(try persistedJournalBytes(sample) == bytes && confirmation.changeCount == actions.count,
                  "Presenting, superseding or using the wrong confirmation preserves the exact sequence")

        sample.failNextSave = true
        await review.recover(confirmation)
        try check(try persistedJournalBytes(sample) == bytes && sample.open().load() == blocked &&
                  !coordinator.isRunning(sample.scope) && review.resolutionMessage?.contains("still here") == true,
                  "Failed activation leaves the original journal intact on reopen and releases the reservation")
        let saves = sample.journalSaves
        await review.recover(confirmation)
        guard case .resolved("Local changes queued to sync.") = review.state else { throw ReviewFailure("Recovery did not resolve review") }
        let reopened = try sample.open()
        let recovered = try require(reopened.load(), "Recovered journal on relaunch")
        let projection = try recovered.scorecard()
        try check(sample.journalSaves == saves + 1 && sample.fixture.transport.commits == before &&
                  recovered.confirmed == shared && shared.header.version != base.header.version && recovered.access == access &&
                  recovered.editID != blocked.editID && recovered.lastSequence == blocked.lastSequence &&
                  recovered.retryNotBefore == nil && !recovered.needsReview && recovered.canResume &&
                  recovered.operations.map(\.request) == blocked.operations.map(\.request) &&
                  recovered.operations.map(\.sequence) == blocked.operations.map(\.sequence) &&
                  recovered.operations.allSatisfy { $0.state == .pendingSync && $0.isLocalOnly },
                  "One local save adopts the compatible version and preserves every unfrozen command in order")
        await review.recover(confirmation)
        try check(try reopened.load() == recovered && sample.journalSaves == saves + 1,
                  "Repeating the successful confirmation cannot reactivate work")

        scoring.journalDidChange()
        try check(scoring.isRefreshing && scoring.conflictReview == nil && !scoring.hasWorkToReview &&
                  scoring.canPresentOrdinaryGame && scoring.detail?.game == projection,
                  "The open detail leaves Needs review while the older read is still waiting")
        reads.finish(0, with: .success(.init(game: base, access: access, scorekeeperName: "You")))
        await oldRefresh.value
        try check(try reopened.load() == recovered && scoring.detail?.game == projection && !scoring.hasLiveSnapshot,
                  "The superseded detail response cannot restore the old base or replace the projection")

        var submissions: [GroupGameOperation] = []
        let job = GroupGameSyncCoordinator.Job(journal: reopened, isCurrent: { true },
            load: { try await scorer.loadWithAccess(sample.gameID) }, receipt: scorer.receipt(for:), submit: { operation in
                submissions.append(operation)
                return try await scorer.perform(operation)
            })
        let restarted = GroupGameSyncCoordinator()
        _ = await restarted.run(job, oneOperation: true)
        try check(try reopened.load()?.operations.count == actions.count - 1, "Ordinary replay checkpoints before an interruption")
        _ = await GroupGameSyncCoordinator().run(job)
        let ownerView = try await sample.owner.load(sample.gameID)
        try check(try reopened.load()?.operations.isEmpty == true && ownerView.rounds == projection.rounds &&
                  ownerView.header.title == "Renamed while scores were offline" &&
                  submissions.map(\.id) == blocked.operations.map(\.request.id) && submissions.map(\.action) == actions &&
                  submissions.compactMap { $0.expectedVersion?.revision } == actions.indices.map { shared.header.version.revision + $0 } &&
                  sample.fixture.transport.commits == before + actions.count,
                  "Fresh replay coordinators apply the original requests once, chain revisions, and converge on the shared scorecard")
    }

    private static func recoveryRejectsIneligibleChanges() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let journal = try blockedJournal(sample)
        let entry = try require(journal.load(), "Local-only conflict")
        let access = try await sample.member.authorize()
        let base = sample.base
        let groups = await reviewGroups(sample, journal: journal.store)
        var live = base
        var liveAccess = access
        let review = GroupGameReviewModel(scope: sample.scope, groups: groups, readShared: { (live, liveAccess) },
            resolutionReads: .init(authorize: { liveAccess }, receipt: { _ in throw ReviewFailure("Recovery queried a receipt") },
                                   load: { live }))
        await review.refresh()
        guard case .available(let confirmation) = review.recoveryOffer else { throw ReviewFailure("Missing recovery before scores change") }
        try GroupGameScoringTransition.apply(reviewHand(sample, number: 1, points: 15), to: &live, at: .now)
        let bytes = try persistedJournalBytes(sample)
        await review.recover(confirmation)
        guard case .unavailable = review.recoveryOffer, case .discard = review.resolutionOffer else {
            throw ReviewFailure("The changed scorecard still offers recovery or lost discard")
        }
        try check(try persistedJournalBytes(sample) == bytes, "A change after confirmation is offered cannot alter the journal")

        live = base
        await review.refresh()
        guard case .available(let authorized) = review.recoveryOffer else { throw ReviewFailure("Missing authorized offer") }
        liveAccess = .init(role: .reader, groupID: sample.scope.groupID, account: sample.scope.namespace.account)
        await review.recover(authorized)
        try check(try persistedJournalBytes(sample) == bytes && review.resolutionMessage?.contains("write access") == true,
                  "Fresh reader authorization cannot activate a previously offered sequence")
        let otherAccount = GroupRosterAccess(role: .editor, groupID: sample.scope.groupID, account: "different account")
        for (snapshot, writer, issue) in [
            (base, otherAccount, GroupGameResolutionError.ineligible),
            (GroupGameSnapshot(header: base.header, rounds: []), access, .incompatibleScorecard)
        ] {
            try await expect(issue, "Wrong-account or malformed scorecard evidence is rejected at the persistence boundary") {
                _ = try journal.recover(entry, onto: snapshot, access: writer)
            }
        }

        try journal.discard(entry)
        _ = try sample.queue([reviewHand(sample, number: 1, points: 18), .complete], in: journal)
        let completion = try require(journal.flagForReview(), "Conflict includes a local game completion")
        try await expect(GroupGameResolutionError.recoveryIncludesCompletion, "Recovery rejects the whole completion sequence") {
            _ = try journal.recover(completion, onto: base, access: access)
        }
        try check(try journal.load() == completion, "A retained completion and scores are preserved")
        try journal.discard(completion)
        let (frozen, uncertain) = try frozenChangeSet(sample, journal: journal, withTail: true)
        let frozenBytes = try persistedJournalBytes(sample)
        try await expect(GroupGameResolutionError.ineligible, "A frozen request excludes the whole sequence from recovery") {
            _ = try journal.recover(uncertain, onto: base, access: access)
        }
        try check(try journal.load()?.operations.first?.request == frozen && persistedJournalBytes(sample) == frozenBytes &&
                  GroupGameReviewInspection(entry: uncertain).resolution == .checkReceipt,
                  "The unchanged frozen request remains available for receipt reconciliation")
    }

    private static func recoveryFencesAndReservations() async throws {
        let sample = try await ReplayFixture()
        defer { sample.cleanup() }
        let journal = try blockedJournal(sample)
        let entry = try require(journal.load(), "Conflict before contending recovery")
        let groups = await reviewGroups(sample, journal: journal.store)
        let access = try await sample.member.authorize()
        let gate = RequestGate<GroupGameSnapshot>()
        let reads = GroupsModel.GameResolutionReads(authorize: { access }, receipt: { _ in throw ReviewFailure("Unexpected receipt") },
                                                    load: gate.read)
        func startRecovery() throws -> Task<GroupGameJournal.Entry?, Error> {
            let context = try require(groups.gameResolutionContext(for: sample.scope), "Recovery context")
            return Task {
                try await groups.resolveGameReview(entry, context: context, action: .recover, reads: reads, isRequested: { true })
            }
        }
        let context = try require(groups.gameResolutionContext(for: sample.scope), "Competing resolution context")
        let bytes = try persistedJournalBytes(sample)
        let recovery = try startRecovery()
        await gate.waitForRequest(1)
        defer { gate.finish(0, with: .failure(CancellationError())) }
        for action in [GroupGameReviewInspection.Resolution.recover, .discard] {
            try await expect(GroupGameResolutionError.busy, "A competing resolution cannot enter the recovery reservation") {
                _ = try await groups.resolveGameReview(entry, context: context, action: action, reads: reads, isRequested: { true })
            }
        }
        _ = await groups.gameSync.run(sample.job(journal))
        try check(try persistedJournalBytes(sample) == bytes && gate.count == 1 && groups.gameSync.isRunning(sample.scope),
                  "The reservation excludes ordinary replay and all competing resolution reads")
        groups.updateDiscoveryPath(available: false)
        groups.updateDiscoveryPath(available: true)
        gate.finish(0, with: .success(sample.base))
        try await expect(GroupGameResolutionError.stale, "A read from the previous network path cannot activate recovery") {
            _ = try await recovery.value
        }
        try check(try persistedJournalBytes(sample) == bytes && !groups.gameSync.isRunning(sample.scope),
                  "A superseded response preserves every operation and releases the reservation")

        let changedRecovery = try startRecovery()
        await gate.waitForRequest(2)
        defer { gate.finish(1, with: .failure(CancellationError())) }
        let storage = try journalContext(sample)
        let row = try require(storage.fetch(FetchDescriptor<GroupGameJournalRecord>()).first, "Persisted journal record")
        var changed = entry
        let original = entry.operations[0].request
        changed.operations[0].request = .init(id: original.id, groupID: original.groupID, gameID: original.gameID,
                                              expectedVersion: nil, action: reviewHand(sample, number: 1, points: 29))
        row.payload = try JSONEncoder().encode(changed)
        try storage.save()
        gate.finish(1, with: .success(sample.base))
        try await expect(GroupGameResolutionError.stale, "The exact reviewed journal must still match at activation") {
            _ = try await changedRecovery.value
        }
        try check(try journal.load() == changed, "The obsolete request preserves newer journal state")
    }

    private static func frozenChangeSet(
        _ sample: ReplayFixture, journal: GroupGameJournal.Game, withTail: Bool
    ) throws -> (GroupGameOperation, GroupGameJournal.Entry) {
        let first = reviewHand(sample, number: 1, points: 12)
        let actions = withTail ? [first, reviewHand(sample, number: 2, points: 24)] : [first]
        let pending = try sample.queue(actions, in: journal)
        let head = try require(pending.operations.first, "Pending replay head")
        let request = try journal.prepare(head.request.id, against: sample.base.header.version)
        try check(try journal.load()?.editID == pending.editID && request.expectedVersion != nil,
                  "Prepare durably freezes a head without rotating the editor ID")
        return (request, try require(journal.flagForReview(), "Blocked frozen head"))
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

        var count: Int { requests.count }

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
