import Foundation

enum RecordsScopeSelection {
    struct GroupChoice: Equatable {
        let namespace: GroupGameJournal.Namespace
        let scope: GroupSummary.Scope
    }

    enum Destination: Equatable {
        case personal
        case checkingAccess
        case group(GroupSummary)
    }

    struct Resolution: Equatable {
        let destination: Destination
        var shouldClearSelection = false
        var lostAccess = false

        func activeGroup(recordsVisible: Bool) -> GroupSummary? {
            guard recordsVisible, case .group(let group) = destination else { return nil }
            return group
        }
    }

    struct Option: Identifiable {
        let choice: GroupChoice
        let label: String
        var id: GroupSummary.Scope { choice.scope }
    }

    static func resolve(
        _ selected: GroupChoice?, namespace: GroupGameJournal.Namespace?, eligible: [GroupSummary], denied: Bool
    ) -> Resolution {
        guard let selected else { return Resolution(destination: .personal) }
        if let namespace, selected.namespace != namespace {
            return Resolution(destination: .personal, shouldClearSelection: true)
        }
        if denied {
            return Resolution(destination: .personal, shouldClearSelection: true, lostAccess: true)
        }
        guard namespace != nil, let group = eligible.first(where: { $0.scope == selected.scope }) else {
            return Resolution(destination: .checkingAccess)
        }
        return Resolution(destination: .group(group))
    }

    static func options(namespace: GroupGameJournal.Namespace?, eligible: [GroupSummary]) -> [Option] {
        guard let namespace else { return [] }
        var seen: Set<GroupSummary.Scope> = []
        let sorted = eligible.sorted { left, right in
            if left.isOwner != right.isOwner { return left.isOwner }
            let order = left.name.localizedStandardCompare(right.name)
            if order != .orderedSame { return order == .orderedAscending }
            if left.id != right.id { return left.id.uuidString < right.id.uuidString }
            return left.zoneOwner < right.zoneOwner
        }.filter { seen.insert($0.scope).inserted }
        let byName = Dictionary(grouping: sorted) { $0.name.lowercased() }
        return sorted.map { group in
            let matches = byName[group.name.lowercased()] ?? []
            let label: String
            if matches.count <= 1 {
                label = group.name
            } else {
                let role = group.isOwner ? "Owned" : "Joined"
                let sameRole = matches.filter { $0.isOwner == group.isOwner }
                if sameRole.count > 1, let index = sameRole.firstIndex(of: group) {
                    label = "\(role) \(index + 1) · \(group.name)"
                } else {
                    label = "\(role) · \(group.name)"
                }
            }
            return Option(choice: GroupChoice(namespace: namespace, scope: group.scope), label: label)
        }
    }
}

struct GroupRecordsPresentation {
    enum Status: Equatable {
        case loading, refreshing, verified, empty, stale
        case offline, needsConnection, checkingAccess, unavailable, refreshFailed
    }

    let status: Status
    let snapshot: GroupRecordsModel.Snapshot?

    init(_ state: GroupRecordsModel.State) {
        switch state {
        case .inactive, .loading(previous: nil):
            (status, snapshot) = (.loading, nil)
        case .loading(previous: let previous?):
            (status, snapshot) = (.refreshing, previous)
        case .available(let verified):
            (status, snapshot) = (.verified, verified)
        case .empty(let verified):
            (status, snapshot) = (.empty, verified)
        case .stale(let verified):
            (status, snapshot) = (.stale, verified)
        case .offline(previous: let previous?):
            (status, snapshot) = (.offline, previous)
        case .offline(previous: nil):
            (status, snapshot) = (.needsConnection, nil)
        case .unavailable(.access):
            (status, snapshot) = (.checkingAccess, nil)
        case .unavailable(.history):
            (status, snapshot) = (.unavailable, nil)
        case .unavailable(.refreshFailed):
            (status, snapshot) = (.refreshFailed, nil)
        }
    }

    var refreshTitle: String? {
        switch status {
        case .verified, .empty: "Refresh records"
        case .stale, .checkingAccess, .unavailable, .refreshFailed: "Try again"
        case .loading, .refreshing, .offline, .needsConnection: nil
        }
    }
}

struct RecordsHolder: Equatable, Identifiable {
    let id: UUID
    let label: String
}

struct RecordsHolderLabels {
    private let names: [UUID: String]
    private let duplicates: [String: [UUID]]

    init(names: [UUID: String]) {
        self.names = names
        duplicates = Dictionary(grouping: names.keys) { names[$0]?.lowercased() ?? "" }
            .mapValues { $0.sorted { $0.uuidString < $1.uuidString } }
    }

    func holders(for outcome: RecordsOutcome) -> [RecordsHolder] {
        guard case .record(_, let ids) = outcome else { return [] }
        let visible: [(id: UUID, name: String)] = ids.compactMap { id in
            guard let name = names[id] else { return nil }
            return (id, name)
        }
        let sorted = visible.sorted { left, right in
            if left.name == right.name { return left.id.uuidString < right.id.uuidString }
            return left.name < right.name
        }
        return sorted.map { holder in
            let sameName = duplicates[holder.name.lowercased()] ?? []
            let label: String
            if sameName.count > 1, let index = sameName.firstIndex(of: holder.id) {
                label = "\(holder.name) (player \(index + 1))"
            } else {
                label = holder.name
            }
            return RecordsHolder(id: holder.id, label: label)
        }
    }
}
