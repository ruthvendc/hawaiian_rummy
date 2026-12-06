import CloudKit
#if DEBUG
import Foundation
import Observation
#endif

/// This export accepts only app-defined categories, booleans, timings and counts.
@MainActor
#if DEBUG
@Observable
#endif
final class GroupRefreshDiagnostics {
    enum Trigger: String {
        case foreground, networkPath, groupsScreen, refreshButton, pullToRefresh, invitationPoll, invitationDelivery
        case accountNotification, groupDetailAccess, gamePicker, afterCreate, afterRemoval, afterMutation
        case queuedNetwork, queuedInvitation, queuedNetworkAndInvitation, direct
    }

    enum Disposition: String {
        case started, queued, coalesced, dropped, stage, completed, interrupted, failed, invalidated, suppressed
    }

    enum Stage: String {
        case accountLookup = "initial account lookup"
        case invitationResolution = "invitation resolution"
        case discovery = "group discovery"
        case reconciliation = "verification of omitted groups"
        case accountRecheck = "account recheck after discovery"
    }

    enum Cause: String {
        case pathFirstObserved, pathChanged, pathChangedSameAvailability, pathEquivalent, pathEquivalenceUncertain
        case pathUnavailable, pathGeneration
        case accountNotification, reviewAccountUnavailable, reviewAccountInvalidation, accountInvalidation, accountGeneration
        case membershipDenied, membershipRestored, cacheGeneration, discoveryApplied, groupUpserted, groupRemoved
        case queueOccupied, busyRefreshing, busyWorking, noInvitationResolved, completeDiscovery, partialDiscovery, cancelled
    }

    enum Work: String {
        case invitations, fullDiscovery
    }

    enum Failure: String {
        case accountChanged, accountUnavailable, accountTemporarilyUnavailable, invalidGroup, roster, other
    }

    struct State {
        let path: Bool?
        let accountResolved: Bool
        let scoringAccountResolved: Bool
        let isStale: Bool
        let isRefreshing: Bool
        let isWorking: Bool
        let groups: Int
        let pendingInvitations: Int

        #if DEBUG
        var text: String {
            let network = path.map { $0 ? "available" : "unavailable" } ?? "unobserved"
            return "path=\(network) account=\(accountResolved) scoringAccount=\(scoringAccountResolved) stale=\(isStale) refreshing=\(isRefreshing) working=\(isWorking) groups=\(groups) pendingInvitations=\(pendingInvitations)"
        }
        #endif
    }

    struct Counts {
        let skippedRoots: Int
        let duplicates: Int
        var inconclusive: Int
        let retainedOmissions: Int
        var definitivelyAbsent = 0
        var inconclusiveRestorations = 0
    }

    enum Completeness: String {
        case complete, partial, interrupted, failed
    }

    final class DiscoveryScan {
        enum Database: String, CaseIterable {
            case privateDatabase = "private"
            case sharedDatabase = "shared"
        }

        enum Reason: String, CaseIterable {
            case validGroups, missingRoots, missingZones, missingShareReferences, invalidRoots
            case permissionFailures, participantVerificationRequired, transientFailures, otherFailures, cancelled
        }

        #if DEBUG
        private struct Bucket {
            var count = 0
            var codes: [Int: Int] = [:]
        }

        private var zoneCounts: [Database: Int] = [:]
        private var outcomes: [Database: [Reason: Bucket]] = [:]
        private(set) var skippedRoots = 0

        func listed(_ count: Int, in database: Database) {
            zoneCounts[database] = count
        }

        func record(_ reason: Reason, in database: Database, error: Error? = nil, skipped: Bool = false) {
            if skipped { skippedRoots += 1 }
            var bucket = outcomes[database]?[reason] ?? Bucket()
            bucket.count += 1
            if let code = (error as? CKError)?.code.rawValue, bucket.codes[code] != nil || bucket.codes.count < 8 {
                bucket.codes[code, default: 0] += 1
            }
            outcomes[database, default: [:]][reason] = bucket
        }

        var text: String {
            Database.allCases.map { database in
                let buckets = outcomes[database] ?? [:]
                let zones = zoneCounts[database].map(String.init) ?? "unavailable"
                let counts = Reason.allCases.map { reason in
                    "\(reason.rawValue)=\(buckets[reason]?.count ?? 0)"
                }
                let codes = Reason.allCases.compactMap { reason -> String? in
                    guard let bucket = buckets[reason], !bucket.codes.isEmpty else { return nil }
                    let entries = bucket.codes.sorted(by: { $0.key < $1.key }).map { "\($0.key):\($0.value)" }
                    return "\(reason.rawValue)[\(entries.joined(separator: ","))]"
                }
                let fields = ["groupZones=\(zones)"] + counts + ["cloudCodes=\(codes.joined(separator: ","))"]
                return "\(database.rawValue){\(fields.joined(separator: " "))}"
            }.joined(separator: " · ")
        }
        #else
        func listed(_ count: Int, in database: Database) {}
        func record(_ reason: Reason, in database: Database, error: Error? = nil, skipped: Bool = false) {}
        #endif
    }

    #if DEBUG
    struct Attempt {
        let number: Int
        let trigger: Trigger
        let work: Work
        let start: ContinuousClock.Instant
    }

    private let now: () -> ContinuousClock.Instant
    private let start: ContinuousClock.Instant
    private let capacity: Int
    private var nextAttempt = 0
    private(set) var entries: [String] = []
    private(set) var summary: String?
    private(set) var latestCompletedDiscovery: String?
    private var pathGenerationsAdvanced = 0
    private var equivalentPathsSuppressed = 0

    init(capacity: Int = 160, now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
        start = now()
        self.capacity = max(1, capacity)
    }

    func attempt(_ trigger: Trigger, work: Work) -> Attempt {
        nextAttempt += 1
        return Attempt(number: nextAttempt, trigger: trigger, work: work, start: now())
    }

    func record(
        _ disposition: Disposition, state: State, attempt: Attempt? = nil, trigger: Trigger? = nil,
        stage: Stage? = nil, cause: Cause? = nil, counts: Counts? = nil, cloudErrorCode: Int? = nil,
        failure: Failure? = nil, scan: DiscoveryScan? = nil
    ) {
        let end = now()
        var fields = ["+\(Self.milliseconds(start.duration(to: end)))ms", disposition.rawValue]
        if let attempt {
            fields.append("refresh=\(attempt.number)")
            fields.append("work=\(attempt.work.rawValue)")
            fields.append("elapsed=\(Self.milliseconds(attempt.start.duration(to: end)))ms")
        }
        if let source = attempt?.trigger ?? trigger { fields.append("trigger=\(source.rawValue)") }
        if let stage { fields.append("stage=\(stage.rawValue)") }
        if let cause { fields.append("reason=\(cause.rawValue)") }
        if trigger == .networkPath {
            switch disposition {
            case .invalidated:
                pathGenerationsAdvanced += 1
                fields.append("pathGeneration=advanced")
            case .suppressed:
                equivalentPathsSuppressed += 1
                fields.append("pathGeneration=preserved · redundantRefresh=avoided")
            default: break
            }
        }
        let completeness: Completeness? = switch (disposition, cause) {
        case (.completed, .completeDiscovery): .complete
        case (.completed, .partialDiscovery): .partial
        case (.interrupted, _): .interrupted
        case (.failed, _): .failed
        default: nil
        }
        var discoveryFields: [String] = []
        if let counts {
            discoveryFields.append("skippedRoots=\(counts.skippedRoots) duplicates=\(counts.duplicates) inconclusive=\(counts.inconclusive) retainedOmissions=\(counts.retainedOmissions)")
            discoveryFields.append("inconclusiveRestorations=\(counts.inconclusiveRestorations)")
        }
        if let skipped = counts?.skippedRoots ?? scan?.skippedRoots {
            let absent = counts?.definitivelyAbsent ?? 0
            discoveryFields.append("definitivelyAbsentSkips=\(absent) incompleteSkips=\(skipped - absent)")
        }
        if let completeness { discoveryFields.append("discoveryCompleteness=\(completeness.rawValue)") }
        if let scan { discoveryFields.append(scan.text) }
        fields += discoveryFields
        if let cloudErrorCode { fields.append("cloudError=\(cloudErrorCode)") }
        if let failure { fields.append("error=\(failure.rawValue)") }
        fields.append(state.text)
        entries.append(fields.joined(separator: " · "))
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        let completedDiscovery = completeness == .complete || completeness == .partial
        if let attempt, completedDiscovery || (attempt.work == .fullDiscovery &&
                                                [.completed, .failed, .interrupted].contains(disposition)) {
            let reason = cause.map { " · \($0.rawValue)" } ?? ""
            summary = "Refresh \(attempt.number) · \(attempt.trigger.rawValue) · \(disposition.rawValue)\(reason)"
            if let summary, completedDiscovery {
                latestCompletedDiscovery = ([summary] + discoveryFields).joined(separator: " · ")
            }
        }
    }

    var export: String {
        let latest = latestCompletedDiscovery.map { ["Latest completed full discovery · \($0)", ""] } ?? []
        let pathSummary = "Network path totals · pathGenerationsAdvanced=\(pathGenerationsAdvanced) · equivalentPathsSuppressed=\(equivalentPathsSuppressed)"
        return (latest + [pathSummary, ""] + entries).joined(separator: "\n")
    }

    private static func milliseconds(_ duration: Duration) -> Int64 {
        duration.components.seconds * 1_000 + duration.components.attoseconds / 1_000_000_000_000_000
    }
    #else
    // Keep the refresh call sites shared without a release trace, recorder, or export.
    struct Attempt {}
    func attempt(_ trigger: Trigger, work: Work) -> Attempt? { nil }
    #endif
}
