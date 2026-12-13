import CloudKit
import SwiftUI
import SwiftData

struct GameNameSection: View {
    @Binding var title: String

    var body: some View {
        Section {
            TextField("Game name", text: $title)
                .accessibilityLabel("Game name")
        } header: {
            Text("Game")
        } footer: {
            Text("Optional: Tap to rename this game.")
        }
    }
}

struct NewGameView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Query(sort: \PlayerProfile.name) private var storedPlayers: [PlayerProfile]
    @Environment(\.personalDeletionTargets) private var deletionTargets
    @Query(sort: \Game.createdAt, order: .reverse) private var games: [Game]
    @State private var selectedIDs: [UUID] = []
    @State private var newPlayerName = ""
    @State private var customTitle: String?
    @State private var playerIssue: String?
    @State private var restoreScope: RestorePlayersView.Scope?
    @State private var personalCopyTarget: GroupPersonalPlayerCopyTarget?
    @State private var showingGameSaveError = false
    @FocusState private var isNameFieldFocused: Bool
    @ScaledMetric(relativeTo: .body) private var selectionBadgeSize: CGFloat = 34
    let onStart: (Game) -> Void
    let onStartGroup: (GroupGameRoute) -> Void
    @State private var scope = Scope.personal
    @State private var groupSetup: GroupGameSetup?

    private enum Scope { case personal, group }

    init(groups: GroupsModel?, onStart: @escaping (Game) -> Void, onStartGroup: @escaping (GroupGameRoute) -> Void) {
        self.onStart = onStart
        self.onStartGroup = onStartGroup
        _groupSetup = State(initialValue: groups.map { GroupGameSetup(groups: $0) })
    }

    private var players: [PlayerProfile] { storedPlayers.filter { !deletionTargets.players.contains($0.id) } }
    private var availablePlayers: [PlayerProfile] { PlayerProfile.orderedActivePlayers(players) }
    private var newNameStatus: PersonalPlayers.NameStatus {
        PersonalPlayers.nameStatus(for: newPlayerName, in: players)
    }
    private var canAddPlayer: Bool { newNameStatus == .available || newNameStatus == .retiredMatch }
    private var suggestedTitle: String {
        Game.nextDefaultTitle(for: .now, existingTitles: games.map(\.title))
    }
    private var titleBinding: Binding<String> {
        Binding(get: { customTitle ?? suggestedTitle }, set: { customTitle = $0 })
    }
    private var selection: [PlayerProfile] {
        selectedIDs.compactMap { selectedID in
            availablePlayers.first { $0.id == selectedID }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if let groupSetup {
                    Section("Game Type") {
                        Picker("Game Type", selection: $scope) {
                            Text("Personal Game").tag(Scope.personal)
                            Text("Group Game").tag(Scope.group)
                        }
                        .pickerStyle(.segmented)
                        .disabled(!groupSetup.canEditSelection)
                    }
                }
                if scope == .group, let groupSetup {
                    GroupGameSetupFields(setup: groupSetup) { group in
                        personalCopyTarget = GroupPersonalPlayerCopyTarget(group: group, session: groupSetup.groups.accountGeneration)
                    }
                } else {
                    personalSections
                }
            }
            .scrollContentBackground(.hidden)
            .listSectionSpacing(10)
            .background(Color.softPurpleBackground)
            .navigationTitle("New Game")
            .alert("Couldn't save player", isPresented: Binding(
                get: { playerIssue != nil }, set: { if !$0 { playerIssue = nil } }
            )) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(playerIssue ?? "")
            }
            .alert("Couldn't start game", isPresented: $showingGameSaveError) {
                Button("OK", role: .cancel) { }
            } message: {
                Text("The game wasn't saved. Please try again.")
            }
            .sheet(item: $restoreScope) { scope in
                RestorePlayersView(scope: scope) { player in
                    if !selectedIDs.contains(player.id) { selectedIDs.append(player.id) }
                    newPlayerName = ""
                }
            }
            .modifier(GroupGameSetupLifecycle(setup: groupSetup, showsGroups: scope == .group))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isStartingGroup)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: startGame) {
                        Text("Start Game")
                            .foregroundStyle(canStart ? Color.accentColor : Color.primary)
                    }
                    .disabled(!canStart)
                }
            }
        }
        .sheet(item: $personalCopyTarget) { target in
            groupPersonalCopy(for: target)
        }
        .onChange(of: groupSetup?.groups.accountGeneration) { _, _ in personalCopyTarget = nil }
        .onChange(of: groupSetup?.group?.scope) { _, _ in personalCopyTarget = nil }
    }

    @ViewBuilder
    private func groupPersonalCopy(for target: GroupPersonalPlayerCopyTarget) -> some View {
        if let setup = groupSetup {
            let hasAccess = isCurrent(target, in: setup)
            GroupPersonalPlayerCopyView(
                hasAccess: hasAccess,
                canCopy: hasAccess && setup.canCopyPlayers,
                roster: hasAccess ? setup.groups.cachedRoster(for: target.group)?.players ?? [] : [],
                copy: { draft in
                    guard isCurrent(target, in: setup) else { throw GroupRosterError.accessLost }
                    guard setup.online else { throw CKError(.networkUnavailable) }
                    try await setup.groups.changeRoster(.add(draft), in: target.group, session: target.session)
                },
                refresh: { if isCurrent(target, in: setup) { await setup.loadRoster() } },
                withCopySession: { copy in
                    try await setup.groups.withPersonalPlayerCopy(in: target.group, session: target.session, copy: copy)
                }
            )
        }
    }

    private func isCurrent(_ target: GroupPersonalPlayerCopyTarget, in setup: GroupGameSetup) -> Bool {
        setup.groups.accountGeneration == target.session && setup.group?.scope == target.group.scope
    }

    @ViewBuilder
    private var personalSections: some View {
        GameNameSection(title: titleBinding)
        Section("Select Players") {
            Text("Select players in scoring order.")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.primary)
            if availablePlayers.isEmpty {
                Text("Players you add below will appear here.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(availablePlayers) { player in
                let position = selectedIDs.firstIndex(of: player.id)
                HStack {
                    ZStack {
                        if let position {
                            Circle()
                                .fill(Color.grammyLavender)
                            Text("\(position + 1)")
                                .font(.subheadline.weight(.bold))
                                .monospacedDigit()
                                .foregroundStyle(Color.grammyPurple)
                                .accessibilityLabel("Score entry position \(position + 1)")
                        }
                    }
                    .frame(width: selectionBadgeSize, height: selectionBadgeSize)
                    Text(player.name)
                    Spacer()
                    Toggle("Select \(player.name)", isOn: Binding(
                        get: { selectedIDs.contains(player.id) },
                    set: { selected in
                        if selected {
                            selectedIDs.append(player.id)
                        } else {
                            selectedIDs.removeAll { $0 == player.id }
                        }
                    }
                    ))
                    .labelsHidden()
                }
            }
        }
        Section {
            VStack(alignment: .leading, spacing: 20) {
                TextField("Enter New Player Name", text: $newPlayerName)
                    .textInputAutocapitalization(.words)
                    .focused($isNameFieldFocused)
                    .onSubmit(addPlayer)
                    .accessibilityLabel("New player name")
                    .padding(.horizontal, 14)
                    .padding(.vertical, 14)
                    .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                Button(action: addPlayer) {
                    Text(newNameStatus == .retiredMatch ? "Restore Player" : "Add Player")
                        .foregroundStyle(canAddPlayer ? Color.white : Color.primary)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!canAddPlayer)
                .accessibilityHint(newNameStatus == .retiredMatch
                    ? "Opens the matching removed profiles"
                    : "Saves and selects this player for the game")
            }
            .listRowInsets(EdgeInsets(top: 14, leading: 16, bottom: 18, trailing: 16))
            .listRowSeparator(.hidden)
            if newNameStatus == .activeMatch {
                Text("That player is already in your list. Select them above.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if newNameStatus == .retiredMatch {
                Text("A removed player already has this name. You can restore their profile.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Add Player")
        } footer: {
            Text("You need at least two players to start.")
        }
    }

    private var canStart: Bool {
        if scope == .group { return groupSetup?.canStart == true }
        return selection.count >= 2
    }

    private var isStartingGroup: Bool { groupSetup?.isSaving == true }

    private func startGame() {
        if scope == .group, let groupSetup {
            Task {
                if let game = await groupSetup.start() { onStartGroup(game) }
            }
            return
        }
        let title = Game.titleForCreation(customTitle, suggestedTitle: suggestedTitle)
        let game = Game(title: title, players: selection)
        context.insert(game)
        _ = GameRules.createRound(in: game)
        do {
            try context.save()
            onStart(game)
        } catch {
            context.rollback()
            showingGameSaveError = true
        }
    }

    private func addPlayer() {
        guard newNameStatus != .empty else { return }
        do {
            let player = try PersonalPlayers.add(newPlayerName, in: context)
            selectedIDs.append(player.id)
            newPlayerName = ""
            isNameFieldFocused = true
        } catch PersonalPlayers.Issue.retiredName {
            isNameFieldFocused = false
            restoreScope = .matching(PersonalPlayers.nameKey(newPlayerName))
        } catch {
            playerIssue = (error as? PersonalPlayers.Issue)?.errorDescription ?? "Your change wasn’t saved. Please try again."
        }
    }
}
