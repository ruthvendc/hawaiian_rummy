import SwiftUI

struct GroupGameSetupLifecycle: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    let setup: GroupGameSetup?
    let showsGroups: Bool

    private var rosterLoadKey: GroupGameSetup.LoadKey? { showsGroups ? setup?.loadKey : nil }

    @ViewBuilder func body(content: Content) -> some View {
        if let setup {
            content
                .interactiveDismissDisabled(setup.isSaving)
                .onAppear { setup.setPickerActive(showsGroups) }
                .onDisappear { setup.setPickerActive(false) }
                .onChange(of: showsGroups) { _, showsGroups in setup.setPickerActive(showsGroups) }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    setup.setSceneActive(phase == .active, isBackground: phase == .background)
                }
                .onChange(of: setup.choicesContext) { _, _ in setup.updateChoices() }
                .task(id: rosterLoadKey) {
                    if showsGroups { await setup.loadRoster() }
                }
                .onChange(of: setup.groups.account) { previous, _ in
                    if previous != nil { setup.accountChanged() }
                }
        } else {
            content
        }
    }
}

struct GroupGameSetupFields: View {
    let setup: GroupGameSetup
    let copyPlayers: (GroupSummary) -> Void
    @ScaledMetric(relativeTo: .body) private var selectionBadgeSize: CGFloat = 34

    var body: some View {
        Section("Group") {
            if setup.choices.isEmpty {
                if setup.isCheckingChoices || setup.groups.isRefreshing {
                    ProgressView("Checking groups…")
                } else if setup.online && setup.choicesIssue == nil {
                    Text(emptyChoicesMessage).foregroundStyle(.secondary)
                }
            } else {
                Picker("Group", selection: Binding(get: { setup.group?.scope }, set: { setup.selectedScope = $0 })) {
                    Text("Choose a group").tag(nil as GroupSummary.Scope?)
                    ForEach(setup.choices) { group in
                        Text(group.name).tag(Optional(group.scope))
                    }
                }
                .disabled(!setup.canEditSelection)
            }
            if let issue = setup.choicesIssue { Text(issue).foregroundStyle(.secondary) }
            if setup.online && (setup.choices.isEmpty || setup.choicesIssue != nil) {
                Button("Refresh Groups") { Task { await setup.refreshChoices() } }
                    .disabled(setup.groups.isRefreshing || setup.isCheckingChoices)
            }
        }
        GameNameSection(title: Binding(get: { setup.customTitle ?? setup.suggestedTitle },
                                       set: { setup.customTitle = $0 }))
            .disabled(!setup.canEditSelection)
        Section {
            Group {
                if !setup.online {
                    Text("Connect to iCloud to start a group game.").foregroundStyle(.secondary)
                } else if setup.isLoading {
                    ProgressView("Loading players…")
                } else if let issue = setup.loadIssue {
                    Text(issue).foregroundStyle(.secondary)
                    Button("Refresh Players") { Task { await setup.loadRoster() } }
                } else if setup.hasLoadedRoster {
                    if setup.activePlayers.isEmpty {
                        Text("Add or restore players in the group's Players screen.").foregroundStyle(.secondary)
                    }
                    ForEach(setup.activePlayers) { player in
                        playerRow(player)
                    }
                    if let group = setup.group, setup.canCopyPlayers {
                        Button("Copy Personal Players", systemImage: "person.crop.circle.badge.plus") {
                            copyPlayers(group)
                        }
                    }
                }
                if let issue = setup.titleIssue {
                    Text(issue).foregroundStyle(.secondary)
                    Button("Refresh Game Name") { Task { await setup.loadRoster() } }
                        .disabled(setup.isSaving)
                }
                if setup.isSaving { ProgressView("Starting game…") }
                if let issue = setup.saveIssue { Text(issue).foregroundStyle(.secondary) }
            }
        } header: {
            Text("Select Players")
        } footer: {
            Text("Choose at least two players in scoring order.")
        }
    }

    private var emptyChoicesMessage: String {
        if setup.groups.groups.isEmpty {
            return setup.groups.refreshIssue ?? "Join or create a group in the Groups tab."
        }
        if setup.groups.gameCreationSession == nil {
            return setup.groups.refreshIssue ?? "Verify your iCloud account to choose a group."
        }
        return "None of your groups currently allow you to start a game."
    }

    private func playerRow(_ player: GroupPlayerIdentity) -> some View {
        let position = setup.selection.playerIDs.firstIndex(of: player.id)
        return HStack {
            ZStack {
                if let position {
                    Circle().fill(Color.grammyLavender)
                    Text("\(position + 1)")
                        .font(.subheadline.weight(.bold))
                        .monospacedDigit()
                        .foregroundStyle(Color.grammyPurple)
                        .accessibilityLabel("Score entry position \(position + 1)")
                }
            }
            .frame(width: selectionBadgeSize, height: selectionBadgeSize)
            Text(player.displayName)
            Spacer()
            Toggle("Select \(player.displayName)", isOn: Binding(
                get: { setup.selection.playerIDs.contains(player.id) },
                set: { setup.select(player.id, isSelected: $0) }
            ))
            .labelsHidden()
        }
        .disabled(!setup.canEditSelection)
    }
}
