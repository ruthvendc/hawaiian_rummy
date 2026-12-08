import SwiftUI
import SwiftData

struct LifetimeLeaderboardView: View {
    let destination: RecordsScopeSelection.Destination
    let options: [RecordsScopeSelection.Option]
    let groupRecords: GroupRecordsModel?
    let accessLost: Bool
    let select: (RecordsScopeSelection.GroupChoice?) -> Void

    var body: some View {
        NavigationStack {
            List {
                if !options.isEmpty || destination == .checkingAccess {
                    Section {
                        RecordsScopeMenu(destination: destination, options: options, select: select)
                    }
                }
                switch destination {
                case .personal:
                    if accessLost {
                        Section {
                            Label("Group access is no longer available.", systemImage: "lock")
                                .font(.subheadline)
                        }
                    }
                    PersonalRecordsContent()
                case .checkingAccess:
                    Section {
                        Label("Group access couldn’t be verified. Choose Personal to view Family Records.",
                              systemImage: "lock")
                    }
                case .group(let group):
                    if let groupRecords {
                        GroupRecordsContent(group: group, model: groupRecords)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 6, for: .scrollContent)
            .listSectionSpacing(10)
            .background(Color.softPurpleBackground)
            .navigationTitle(destination == .personal ? "Family Records" : "Group Records")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color.softPurpleBackground, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
        }
    }
}

private struct RecordsScopeMenu: View {
    let destination: RecordsScopeSelection.Destination
    let options: [RecordsScopeSelection.Option]
    let select: (RecordsScopeSelection.GroupChoice?) -> Void

    private var selectedScope: GroupSummary.Scope? {
        if case .group(let group) = destination { return group.scope }
        return nil
    }

    private var currentLabel: String {
        switch destination {
        case .personal: "Personal"
        case .checkingAccess: "Group unavailable"
        case .group(let group): options.first { $0.id == group.scope }?.label ?? group.name
        }
    }

    var body: some View {
        Menu {
            choice("Personal", value: nil, isSelected: destination == .personal)
            choices("Owned Groups", options: options.filter { $0.id.isOwner })
            choices("Joined Groups", options: options.filter { !$0.id.isOwner })
        } label: {
            HStack(spacing: 8) {
                Text("Records For")
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Text(currentLabel)
                    .fontWeight(.medium)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Records For")
        .accessibilityValue(currentLabel)
        .accessibilityIdentifier("records.scope")
    }

    @ViewBuilder
    private func choices(_ title: String, options: [RecordsScopeSelection.Option]) -> some View {
        if !options.isEmpty {
            Section(title) {
                ForEach(options) { option in
                    choice(option.label, value: option.choice, isSelected: option.id == selectedScope)
                }
            }
        }
    }

    private func choice(_ label: String, value: RecordsScopeSelection.GroupChoice?, isSelected: Bool) -> some View {
        Button {
            select(value)
        } label: {
            if isSelected {
                Label(label, systemImage: "checkmark")
            } else {
                Text(label)
            }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct PersonalRecordsContent: View {
    @Query(sort: \PlayerProfile.name) private var players: [PlayerProfile]
    @Query private var games: [Game]
    @Environment(\.personalDeletionTargets) private var deletionTargets

    var body: some View {
        let records = LifetimeRecords(players: players.filter { !deletionTargets.players.contains($0.id) },
                                      games: games.filter { !deletionTargets.games.contains($0.id) })
        let statistics = records.statistics
        let names = Dictionary(records.players.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        Section {
            SectionIntroCard(title: "Family Records", subtitle: statistics.summary, icon: "trophy.fill",
                             subtitleColor: .grammyPurple)
                .listRowBackground(Color.clear)
        }
        RecordSections(statistics: statistics, names: names, isGroup: false)
    }
}

private struct GroupRecordsContent: View {
    let group: GroupSummary
    let model: GroupRecordsModel

    var body: some View {
        let presentation = GroupRecordsPresentation(model.state(for: group.scope))
        if let snapshot = presentation.snapshot {
            Section {
                SectionIntroCard(title: group.name, subtitle: snapshot.result.statistics.summary, icon: "trophy.fill",
                                 subtitleColor: .grammyPurple)
                    .fixedSize(horizontal: false, vertical: true)
                    .listRowBackground(Color.clear)
            } footer: {
                Text("Records count confirmed completed games and rounds with all seven hands.")
                    .foregroundStyle(Color.grammyPurple)
            }
            availability(presentation)
            RecordSections(statistics: snapshot.result.statistics, names: snapshot.result.playerNames, isGroup: true)
        } else {
            Section {
                Text(group.name)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
            }
            availability(presentation)
        }
    }

    private func availability(_ presentation: GroupRecordsPresentation) -> some View {
        Section {
            switch presentation.status {
            case .loading:
                ProgressView("Loading group records…")
            case .refreshing:
                ProgressView("Refreshing records…")
            case .verified:
                EmptyView()
            case .empty:
                Text("No completed group games yet.")
            case .stale:
                status("Couldn’t refresh group records.", icon: "clock", snapshot: presentation.snapshot)
            case .offline:
                status("Offline", icon: "wifi.slash", snapshot: presentation.snapshot,
                       note: "Pending scores will appear after they’re confirmed in a completed game.")
            case .needsConnection:
                Label("Connect to the internet to load group records.", systemImage: "wifi.slash")
            case .checkingAccess:
                Label("Group access couldn’t be verified.", systemImage: "lock")
            case .unavailable:
                Label("Some group history couldn’t be verified.", systemImage: "exclamationmark.circle")
            case .refreshFailed:
                Label("Couldn’t load group records.", systemImage: "exclamationmark.circle")
            }
            if let refreshTitle = presentation.refreshTitle {
                Button(refreshTitle, systemImage: "arrow.clockwise") {
                    Task { await model.refresh(for: group.scope) }
                }
                .frame(minHeight: 44)
                .accessibilityIdentifier("records.refresh")
            }
        }
    }

    private func status(_ title: String, icon: String, snapshot: GroupRecordsModel.Snapshot?, note: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: icon).font(.headline)
            if let snapshot {
                Text("Last updated \(snapshot.verifiedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.subheadline)
            }
            if let note { Text(note).font(.subheadline) }
        }
        .accessibilityElement(children: .combine)
    }
}

private extension RecordsStatistics {
    var summary: String { RecordsFormatting.summary(games: completedGameCount, rounds: completedRoundCount) }
}

private struct RecordSections: View {
    let statistics: RecordsStatistics
    let names: [UUID: String]
    let isGroup: Bool

    var body: some View {
        let labels = RecordsHolderLabels(names: names)
        Section {
            row("Most Game Wins", .gameWins, labels)
            row("Most Round Wins", .roundWins, labels)
            row("Best Average Round", .bestAverage, labels, note: "Requires at least 10 completed rounds")
            row("Best Single Round", .bestSingleRound, labels)
        } header: {
            Text("Competitive Records").foregroundStyle(Color.grammyPurple)
        }
        Section {
            row("Most Rounds Played", .mostRounds, labels)
            row("Longest Winning Streak", .longestStreak, labels, note: isGroup
                ? "Streaks use when each round was first saved to iCloud. Offline play can change that order."
                : nil)
            row("Level 7 Record", .levelSeven, labels, note: isGroup ? nil : "The wheat from the chaff")
        } header: {
            Text(isGroup ? "Group Moments" : "Family Moments").foregroundStyle(Color.grammyPurple)
        }
    }

    private func row(_ title: String, _ category: RecordsCategory, _ labels: RecordsHolderLabels, note: String? = nil) -> some View {
        let outcome = statistics[category]
        return RecordRow(title: title, detail: RecordsFormatting.detail(for: category, outcome: outcome),
                         holders: labels.holders(for: outcome), note: note)
    }
}

private struct RecordRow: View {
    let title: String
    let detail: String
    let holders: [RecordsHolder]
    let note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Text(detail).font(.body.weight(.medium))
            if !holders.isEmpty {
                NameChipFlowLayout(spacing: 6) {
                    ForEach(holders) { holder in
                        Text(holder.label)
                            .font(.subheadline.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.grammyLavender.opacity(0.7), in: RoundedRectangle(cornerRadius: 16))
                    }
                }
                .padding(.top, 2)
            }
            if let note { Text(note).font(.caption).foregroundStyle(Color.primary.opacity(0.78)) }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

private struct NameChipFlowLayout: Layout {
    let spacing: CGFloat

    private struct Chip {
        let origin: CGPoint
        let proposal: ProposedViewSize
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = arrange(subviews, width: proposal.width).size
        return CGSize(width: proposal.width ?? size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let chips = arrange(subviews, width: bounds.width).chips
        for (view, chip) in zip(subviews, chips) {
            view.place(at: CGPoint(x: bounds.minX + chip.origin.x, y: bounds.minY + chip.origin.y),
                       anchor: .topLeading, proposal: chip.proposal)
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat?) -> (size: CGSize, chips: [Chip]) {
        let maxWidth = width ?? .infinity
        var chips: [Chip] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            let proposal = ideal.width > maxWidth ? ProposedViewSize(width: maxWidth, height: nil) : .unspecified
            let size = ideal.width > maxWidth ? subview.sizeThatFits(proposal) : ideal
            if x > 0, x + spacing + size.width > maxWidth {
                y += rowHeight + spacing
                x = 0
                rowHeight = 0
            }
            if x > 0 { x += spacing }
            chips.append(Chip(origin: CGPoint(x: x, y: y), proposal: proposal))
            x += size.width
            rowHeight = max(rowHeight, size.height)
            usedWidth = max(usedWidth, x)
        }
        return (CGSize(width: usedWidth, height: y + rowHeight), chips)
    }
}
