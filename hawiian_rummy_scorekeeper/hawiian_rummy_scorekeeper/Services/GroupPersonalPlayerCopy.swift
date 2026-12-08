import Foundation
import Observation

@Observable
final class GroupPersonalPlayerCopy {
    struct Candidate: Identifiable {
        let id: UUID
        let name: String
    }

    struct Outcome: Identifiable {
        let id: UUID
        let name: String
        let issue: String?
    }

    private(set) var selected: Set<UUID> = []
    private(set) var outcomes: [Outcome] = []
    private(set) var isCopying = false
    private var attempts: [UUID: GroupPlayerDraft] = [:]

    func name(for player: Candidate) -> String {
        attempts[player.id]?.displayName ?? player.name
    }

    func unavailableReason(for player: Candidate, roster: [CachedGroupRoster.Player]) -> String? {
        if outcomes.contains(where: { $0.id == player.id && $0.issue == nil }) { return "Copied" }
        let name = name(for: player)
        guard !PlayerName.trimmed(name).isEmpty else { return "This player needs a name." }
        return Self.nameConflict(name, excluding: attempts[player.id]?.id, roster: roster)
    }

    static func nameConflict(_ name: String, excluding id: UUID?, roster: [CachedGroupRoster.Player]) -> String? {
        let key = PlayerName.comparisonKey(name)
        guard !key.isEmpty, let match = roster.first(where: {
            $0.id != id && PlayerName.comparisonKey($0.displayName) == key
        }) else { return nil }
        return match.isRetired
            ? "A retired player in this group already has that name."
            : "An active player in this group already has that name."
    }

    func toggle(_ player: Candidate, among players: [Candidate], roster: [CachedGroupRoster.Player]) {
        guard !isCopying else { return }
        if selected.remove(player.id) != nil { return }
        guard unavailableReason(for: player, roster: roster) == nil,
              !selectedPlayers(from: players, roster: roster).contains(where: {
                  PlayerName.comparisonKey(name(for: $0)) == PlayerName.comparisonKey(name(for: player))
              }) else { return }
        selected.insert(player.id)
    }

    func selectAll(_ players: [Candidate], roster: [CachedGroupRoster.Player]) {
        guard !isCopying else { return }
        // Keep a selected player when another personal profile has the same normalized name.
        let existing = selectedPlayers(from: players, roster: roster)
        selected = Set(eligiblePlayers(from: existing + players, roster: roster).map(\.id))
    }

    func deselectAll() {
        guard !isCopying else { return }
        selected.removeAll()
    }

    func selectedPlayers(from players: [Candidate], roster: [CachedGroupRoster.Player]) -> [Candidate] {
        eligiblePlayers(from: players.filter { selected.contains($0.id) }, roster: roster)
    }

    func submit(
        _ players: [Candidate], roster: [CachedGroupRoster.Player],
        save: (GroupPlayerDraft) async throws -> Void, refresh: () async -> Void
    ) async {
        guard !isCopying else { return }
        let batch = selectedPlayers(from: players, roster: roster)
        guard !batch.isEmpty else { return }
        isCopying = true
        defer { isCopying = false }
        for player in batch {
            let draft = attempts[player.id] ?? GroupPlayerDraft(id: UUID(), displayName: player.name)
            attempts[player.id] = draft
            let issue: String?
            do {
                try await save(draft)
                selected.remove(player.id)
                issue = nil
            } catch {
                issue = GroupsModel.message(for: error)
            }
            let outcome = Outcome(id: player.id, name: draft.displayName, issue: issue)
            if let index = outcomes.firstIndex(where: { $0.id == player.id }) {
                outcomes[index] = outcome
            } else {
                outcomes.append(outcome)
            }
        }
        await refresh()
    }

    private func eligiblePlayers(from players: [Candidate], roster: [CachedGroupRoster.Player]) -> [Candidate] {
        var names = Set<String>()
        return players.filter {
            unavailableReason(for: $0, roster: roster) == nil &&
                names.insert(PlayerName.comparisonKey(name(for: $0))).inserted
        }
    }
}
