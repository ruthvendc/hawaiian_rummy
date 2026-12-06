import Foundation

enum RecordsPresentationChecks {
    private struct Failure: Error { let message: String }

    static func run() throws {
        let owner = GroupSummary(id: UUID(), zoneOwner: "account alias", name: "Friday Night", isOwner: true)
        let joined = GroupSummary(id: owner.id, zoneOwner: "another owner", name: owner.name, isOwner: false)
        let duplicate = GroupSummary(id: UUID(), zoneOwner: joined.zoneOwner, name: owner.name, isOwner: false)
        let namespace = GroupGameJournal.Namespace(account: "account", container: "container", environment: "Development")
        let choice = RecordsScopeSelection.GroupChoice(namespace: namespace, scope: owner.scope)

        try check(RecordsScopeSelection.resolve(nil, namespace: namespace, eligible: [owner], denied: false).destination == .personal,
                  "A fresh Records tab defaults to Personal")

        let eligible = [joined, owner, duplicate]
        let options = RecordsScopeSelection.options(namespace: namespace, eligible: eligible)
        try check(options.map(\.label) == RecordsScopeSelection.options(namespace: namespace, eligible: eligible.reversed()).map(\.label) &&
                  options.map { $0.id.isOwner } == [true, false, false] &&
                  options[0].label == "Owned · Friday Night" && Set(options.map(\.label)).count == 3,
                  "Owned and joined choices have stable, distinct human labels regardless of discovery order")
        try check(Set(options.map(\.id)).count == 3 &&
                  RecordsScopeSelection.options(namespace: nil, eligible: eligible).isEmpty,
                  "Choices use exact scope, and unresolved identity exposes no group choices")

        let current = RecordsScopeSelection.resolve(choice, namespace: namespace, eligible: eligible, denied: false)
        try check(current.activeGroup(recordsVisible: true) == owner && current.activeGroup(recordsVisible: false) == nil &&
                  current.activeGroup(recordsVisible: true) == owner,
                  "Leaving the tab deactivates the read and a still-permitted selection activates again on return")
        let other = RecordsScopeSelection.resolve(.init(namespace: namespace, scope: joined.scope), namespace: namespace,
                                                  eligible: eligible, denied: false)
        try check(other.activeGroup(recordsVisible: true) == joined, "Same-name group switching uses the selected scope")

        let transient = RecordsScopeSelection.resolve(choice, namespace: namespace, eligible: [], denied: false)
        let unresolved = RecordsScopeSelection.resolve(choice, namespace: nil, eligible: eligible, denied: false)
        try check(transient.destination == .checkingAccess && !transient.shouldClearSelection &&
                  unresolved.destination == .checkingAccess && !unresolved.shouldClearSelection,
                  "An uncertain discovery or account update hides group results without dropping the selection")
        let lost = RecordsScopeSelection.resolve(choice, namespace: namespace, eligible: [joined], denied: true)
        try check(lost.destination == .personal && lost.shouldClearSelection && lost.lostAccess,
                  "Definitive loss returns to Personal and clears the previous selection")
        let otherAccount = GroupGameJournal.Namespace(account: "other", container: namespace.container,
                                                      environment: namespace.environment)
        let otherEnvironment = GroupGameJournal.Namespace(account: namespace.account, container: namespace.container,
                                                          environment: "Production")
        for identity in [otherAccount, otherEnvironment] {
            let transition = RecordsScopeSelection.resolve(choice, namespace: identity, eligible: eligible, denied: false)
            try check(transition.destination == .personal && transition.shouldClearSelection && !transition.lostAccess,
                      "Even a matching group scope cannot carry a selection into a different namespace")
        }

        try holdersAndAvailability(group: owner, namespace: namespace)
        print("Records scope and presentation checks passed")
    }

    private static func holdersAndAvailability(group: GroupSummary, namespace: GroupGameJournal.Namespace) throws {
        let first = UUID()
        let second = UUID()
        let third = UUID()
        let names = RecordsHolderLabels(names: [first: "Alex", second: "Alex", third: "A very long player name"])
        let tied = names.holders(for: .record(.count(1), holders: [first, second, third]))
        let repeated = names.holders(for: .record(.count(1), holders: [second]))
        try check(Set(tied.map(\.id)) == [first, second, third] && Set(tied.map(\.label)) ==
                  ["Alex (player 1)", "Alex (player 2)", "A very long player name"] &&
                  repeated == tied.filter { $0.id == second },
                  "Duplicate names have distinct UUIDs and consistent labels across categories")
        let unavailable = RecordsOutcome.unavailable(.roundChronology)
        try check(names.holders(for: unavailable).isEmpty &&
                  RecordsFormatting.detail(for: .longestStreak, outcome: unavailable) == "Record unavailable",
                  "An unavailable streak preserves the category and is not described as a zero or no record")
        try check(names.holders(for: .record(.count(1), holders: [UUID()])).isEmpty,
                  "Filtering of unavailable personal profile labels is preserved")

        let statistics = RecordsStatistics(history: .init(source: .group, playerIDs: [],
                                                        completedGames: [], completedRounds: []))
        let snapshot = GroupRecordsModel.Snapshot(
            identity: .init(namespace: namespace, group: group.scope, accountGeneration: UUID(), membershipGeneration: nil),
            result: .init(scope: group.scope, statistics: statistics, playerNames: [:]),
            contributors: [], verifiedAt: Date(timeIntervalSince1970: 1)
        )
        let cases: [(GroupRecordsModel.State, GroupRecordsPresentation.Status, Bool, String?)] = [
            (.inactive, .loading, false, nil),
            (.loading(previous: nil), .loading, false, nil),
            (.loading(previous: snapshot), .refreshing, true, nil),
            (.available(snapshot), .verified, true, "Refresh records"),
            (.empty(snapshot), .empty, true, "Refresh records"),
            (.stale(snapshot), .stale, true, "Try again"),
            (.offline(previous: snapshot), .offline, true, nil),
            (.offline(previous: nil), .needsConnection, false, nil),
            (.unavailable(.access), .checkingAccess, false, "Try again"),
            (.unavailable(.history), .unavailable, false, "Try again"),
            (.unavailable(.refreshFailed), .refreshFailed, false, "Try again")
        ]
        for (state, status, displaysSnapshot, action) in cases {
            let view = GroupRecordsPresentation(state)
            try check(view.status == status && view.snapshot == (displaysSnapshot ? snapshot : nil) &&
                      view.refreshTitle == action, "Only verified or still-permitted previous results render counts")
        }
    }

    private static func check(_ condition: @autoclosure () -> Bool, _ text: String) throws {
        guard condition() else { throw Failure(message: text) }
    }
}
