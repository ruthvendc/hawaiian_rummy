import CloudKit
import Network
import SwiftData
import SwiftUI

struct GroupPlayersView: View {
    let group: GroupSummary
    let model: GroupsModel
    @State private var viewingAccount: String?
    @Environment(\.scenePhase) private var scenePhase
    @State private var hasConnection: Bool?
    @State private var loaded: GroupRosterContents?
    @State private var loadedSession: UUID?
    @State private var refreshID: UUID?
    @State private var isSaving = false
    @State private var loadIssue: String?
    @State private var actionIssue: String?
    @State private var addName = ""
    @State private var addID = UUID()
    @State private var renaming: GroupPlayerIdentity?
    @State private var renameName = ""
    @State private var retiring: GroupPlayerIdentity?
    @State private var showingRetired = false
    @State private var personalCopyTarget: GroupPersonalPlayerCopyTarget?

    private var saved: CachedGroupRoster? { model.cachedRoster(for: group) }
    private var canConnect: Bool { canView && scenePhase == .active && hasConnection == true }
    private var live: GroupRosterContents? {
        guard canConnect, loadedSession == model.accountGeneration, saved != nil else { return nil }
        return loaded
    }
    private var canAdd: Bool { live?.access.canAdd == true && !isSaving }
    private var addConflict: String? { nameConflict(addName, excluding: addID) }
    private var refreshContext: RefreshContext {
        RefreshContext(canConnect: canConnect, session: model.accountGeneration)
    }

    init(group: GroupSummary, model: GroupsModel) {
        self.group = group
        self.model = model
        _viewingAccount = State(initialValue: model.account)
    }

    private var canView: Bool {
        viewingAccount != nil && viewingAccount == model.account && model.containsGroup(group)
    }

    var body: some View {
        List {
            if canView {
                Section {
                    SectionIntroCard(title: group.name, subtitle: "Group players", icon: "person.2.fill")
                        .listRowBackground(Color.clear)
                }
                if live?.access.canAdd == true || !addName.isEmpty { addSection }
                statusSection
                if let saved {
                    Section("Active Players") {
                        let active = saved.players.filter { !$0.isRetired }
                        if active.isEmpty { Text("No active players").foregroundStyle(.secondary) }
                        ForEach(active) { playerRow($0) }
                    }
                    let retired = saved.players.filter(\.isRetired)
                    if !retired.isEmpty {
                        Section {
                            DisclosureGroup("Retired Players", isExpanded: $showingRetired) {
                                ForEach(retired) { playerRow($0) }
                            }
                        }
                    }
                }
            } else {
                ContentUnavailableView("Group Unavailable", systemImage: "person.3")
            }
        }
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .contentMargins(.top, 6, for: .scrollContent)
        .listSectionSpacing(10)
        .background(Color.softPurpleBackground)
        .navigationTitle("Players")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { if !isSaving { await reload() } }
        .task {
            let monitor = NWPathMonitor()
            for await path in monitor {
                hasConnection = path.status == .satisfied
            }
        }
        .task(id: refreshContext) {
            await reload()
        }
        .onChange(of: canView) { _, allowed in
            if !allowed {
                loaded = nil
                renaming = nil
                retiring = nil
                personalCopyTarget = nil
            }
        }
        .sheet(item: $renaming) { original in
            if canView { renameForm(original) }
        }
        .sheet(item: $personalCopyTarget) { target in
            let hasAccess = canView && target.session == model.accountGeneration
            GroupPersonalPlayerCopyView(
                hasAccess: hasAccess,
                canCopy: hasAccess && canAdd,
                roster: hasAccess ? saved?.players ?? [] : [],
                copy: { draft in
                    guard canView, target.session == model.accountGeneration else { throw GroupRosterError.accessLost }
                    guard canConnect else { throw CKError(.networkUnavailable) }
                    try await model.changeRoster(.add(draft), in: target.group, session: target.session)
                },
                refresh: { if target.session == model.accountGeneration { await reload() } },
                withCopySession: { copy in
                    try await model.withPersonalPlayerCopy(in: target.group, session: target.session, copy: copy)
                }
            )
        }
        .alert("Retire player?", isPresented: Binding(
            get: { canView && retiring != nil },
            set: { if !$0 { retiring = nil } }
        ), presenting: retiring) { player in
            Button("Retire", role: .destructive) {
                Task { await perform(.setRetired(player, true)) }
            }
            .disabled(live?.access.role != .owner || isSaving)
            Button("Cancel", role: .cancel) {}
        } message: { player in
            if canView { Text("\(player.displayName) will move to Retired Players. Their name stays reserved.") }
        }
    }

    private var addSection: some View {
        Section("Add Player") {
            VStack(alignment: .leading, spacing: 20) {
                TextField("Enter New Player Name", text: $addName)
                    .textInputAutocapitalization(.words)
                    .accessibilityLabel("New group player name")
                    .padding(14)
                    .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                    .onSubmit(addPlayer)
                Button(action: addPlayer) {
                    Text("Add Player").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(PlayerName.trimmed(addName).isEmpty || addConflict != nil)
            }
            .disabled(!canAdd)
            .listRowInsets(EdgeInsets(top: 14, leading: 16, bottom: 18, trailing: 16))
            if let addConflict { statusText(addConflict) }
            Button("Copy Personal Players", systemImage: "person.crop.circle.badge.plus") {
                actionIssue = nil
                personalCopyTarget = GroupPersonalPlayerCopyTarget(group: group, session: model.accountGeneration)
            }
            .disabled(!canAdd)
        }
    }

    @ViewBuilder
    private var statusSection: some View {
        if isSaving || refreshID != nil || hasConnection != true || loadIssue != nil ||
            model.cacheIssue != nil || (actionIssue != nil && renaming == nil) {
            Section {
                if isSaving { ProgressView("Saving player…") }
                else if refreshID != nil || hasConnection == nil { ProgressView("Loading players…") }
                if hasConnection == false || loadIssue != nil {
                    if saved != nil {
                        statusText("Showing saved players. Connect to iCloud and refresh to edit.")
                    } else if hasConnection == false {
                        statusText("Connect to iCloud and refresh to load players.")
                    }
                    if hasConnection != false, let loadIssue { statusText(loadIssue) }
                    Button("Refresh Players") { Task { await reload() } }
                        .disabled(!canConnect || isSaving || refreshID != nil)
                }
                if let actionIssue, renaming == nil { statusText(actionIssue) }
                if let cacheIssue = model.cacheIssue { statusText(cacheIssue) }
            }
        }
    }

    private func playerRow(_ row: CachedGroupRoster.Player) -> some View {
        let player = live?.players.first { $0.id == row.id }
        let canRename = player.map { live?.access.canRename($0) == true } ?? false
        let isOwner = live?.access.role == .owner
        return HStack(spacing: 8) {
            Text(row.displayName)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let player, canRename || isOwner {
                Menu {
                    if canRename {
                        Button("Rename", systemImage: "pencil") {
                            actionIssue = nil
                            renameName = player.displayName
                            renaming = player
                        }
                    }
                    if isOwner {
                        if row.isRetired {
                            Button("Restore", systemImage: "arrow.uturn.backward") {
                                Task { await perform(.setRetired(player, false)) }
                            }
                        } else {
                            Button("Retire", systemImage: "archivebox", role: .destructive) {
                                retiring = player
                            }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.title3.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Manage \(row.displayName)")
                .disabled(isSaving)
            }
        }
    }

    private func renameForm(_ original: GroupPlayerIdentity) -> some View {
        let current = live?.players.first { $0.id == original.id }
        let canRename = current.map { live?.access.canRename($0) == true } ?? false
        let conflict = nameConflict(renameName, excluding: original.id)
        return NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $renameName)
                        .textInputAutocapitalization(.words)
                        .disabled(isSaving)
                } footer: {
                    if let current, current.displayName != original.displayName {
                        Text("Current name: \(current.displayName)")
                    }
                }
                if let conflict { statusText(conflict) }
                if let actionIssue { statusText(actionIssue) }
                if isSaving { ProgressView("Saving player…") }
                else if live == nil { statusText("Connect to iCloud and refresh to save your change.") }
                else if current == nil { statusText("This group player is no longer available.") }
                else if !canRename { statusText("You don’t have permission to rename this player.") }
                if live == nil && canConnect && !isSaving && refreshID == nil {
                    Button("Refresh Players") { Task { await reload() } }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.softPurpleBackground)
            .navigationTitle("Rename Player")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        renaming = nil
                        actionIssue = nil
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let current else { return }
                        Task {
                            await perform(.rename(current, renameName)) { renaming = nil }
                        }
                    }
                    .disabled(!canRename || isSaving || conflict != nil ||
                              PlayerName.trimmed(renameName).isEmpty ||
                              PlayerName.trimmed(renameName) == current?.displayName)
                }
            }
        }
        .interactiveDismissDisabled(isSaving || renameName != original.displayName)
    }

    private func statusText(_ message: String) -> some View {
        Text(message).font(.footnote).foregroundStyle(.secondary)
    }

    private func nameConflict(_ name: String, excluding id: UUID) -> String? {
        GroupPersonalPlayerCopy.nameConflict(name, excluding: id, roster: saved?.players ?? [])
    }

    private func addPlayer() {
        guard canAdd, addConflict == nil, !PlayerName.trimmed(addName).isEmpty else { return }
        let draft = GroupPlayerDraft(id: addID, displayName: addName)
        Task {
            await perform(.add(draft)) {
                addName = ""
                addID = UUID()
            }
        }
    }

    private func reload() async {
        guard !Task.isCancelled else { return }
        loaded = nil
        let request = UUID()
        refreshID = nil
        guard canConnect else { return }
        let session = model.accountGeneration
        refreshID = request
        loadIssue = nil
        defer { if refreshID == request { refreshID = nil } }
        do {
            let contents = try await model.loadRoster(for: group)
            guard refreshID == request, canConnect, session == model.accountGeneration, !Task.isCancelled else { return }
            loaded = contents
            loadedSession = session
            // A refresh can confirm an add whose response was lost.
            if let savedDraft = contents.players.first(where: { $0.id == addID }) {
                if PlayerName.trimmed(addName) == savedDraft.displayName {
                    addName = ""
                    actionIssue = nil
                } else {
                    actionIssue = "Your earlier player was saved as \(savedDraft.displayName)."
                }
                addID = UUID()
            }
        } catch is CancellationError {
            return
        } catch {
            guard refreshID == request, session == model.accountGeneration, !Task.isCancelled else { return }
            loadIssue = GroupsModel.message(for: error)
        }
    }

    private func perform(_ change: GroupRosterChange, onSave: () -> Void = {}) async {
        guard live != nil, !isSaving else { return }
        let session = model.accountGeneration
        isSaving = true
        actionIssue = nil
        defer { isSaving = false }
        do {
            try await model.changeRoster(change, in: group, session: session)
            guard session == model.accountGeneration else { return }
            onSave()
        } catch {
            guard session == model.accountGeneration else { return }
            actionIssue = GroupsModel.message(for: error)
        }
        await reload()
    }

    private struct RefreshContext: Equatable {
        let canConnect: Bool
        let session: UUID
    }
}

struct GroupPersonalPlayerCopyTarget: Identifiable {
    let group: GroupSummary
    let session: UUID
    var id: GroupSummary.Scope { group.scope }
}

struct GroupPersonalPlayerCopyView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.personalDeletionTargets) private var deletionTargets
    @Query(sort: \PlayerProfile.name) private var storedPlayers: [PlayerProfile]
    @State private var batch = GroupPersonalPlayerCopy()
    @State private var submissionIssue: String?

    let hasAccess: Bool
    let canCopy: Bool
    let roster: [CachedGroupRoster.Player]
    let copy: (GroupPlayerDraft) async throws -> Void
    let refresh: () async -> Void
    let withCopySession: (() async -> Void) async throws -> Void

    private var players: [PlayerProfile] { storedPlayers.filter { !deletionTargets.players.contains($0.id) } }
    private var active: [GroupPersonalPlayerCopy.Candidate] {
        PlayerProfile.orderedActivePlayers(players).map { .init(id: $0.id, name: $0.name) }
    }
    private var retired: [GroupPersonalPlayerCopy.Candidate] {
        players.filter(\.isRetired).map { .init(id: $0.id, name: $0.name) }
    }

    var body: some View {
        let candidates = active + retired
        let selection = batch.selectedPlayers(from: candidates, roster: roster)
        let selectedNames = Set(selection.map { PlayerName.comparisonKey(batch.name(for: $0)) })

        NavigationStack {
            List {
                if !hasAccess {
                    Text("Group access is no longer available.").foregroundStyle(.secondary)
                } else if candidates.isEmpty {
                    Text("No personal players").foregroundStyle(.secondary)
                } else {
                    Section {
                        Button("Select All") { batch.selectAll(candidates, roster: roster) }
                            .disabled(candidates.allSatisfy { batch.unavailableReason(for: $0, roster: roster) != nil })
                        Button("Deselect All") { batch.deselectAll() }
                            .disabled(batch.selected.isEmpty)
                        Text("\(selection.count) selected").foregroundStyle(.secondary)
                    }
                    .disabled(batch.isCopying)
                    copyStatus
                    Section {
                        ForEach(active) { player in
                            playerRow(player, among: candidates, selectedNames: selectedNames)
                        }
                    } footer: {
                        Text("Copies names to this group. Personal players and their scores stay in your personal history.")
                    }
                    if !retired.isEmpty {
                        Section("Retired Personal Players") {
                            ForEach(retired) { player in
                                playerRow(player, among: candidates, selectedNames: selectedNames)
                            }
                        }
                    }
                }
                if hasAccess && !canCopy && !batch.isCopying {
                    Text("An iCloud connection and permission to add group players are required.")
                        .foregroundStyle(.secondary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.softPurpleBackground)
            .navigationTitle("Copy Personal Players")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(batch.outcomes.isEmpty ? "Cancel" : "Done") { dismiss() }
                        .disabled(batch.isCopying)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Copy \(selection.count)") {
                        Task { await submit(candidates) }
                    }
                    .disabled(!canCopy || batch.isCopying || selection.isEmpty)
                }
            }
        }
        .interactiveDismissDisabled(batch.isCopying)
    }

    private func submit(_ candidates: [GroupPersonalPlayerCopy.Candidate]) async {
        guard !batch.isCopying else { return }
        submissionIssue = nil
        do {
            try await withCopySession {
                await batch.submit(candidates, roster: roster, save: copy, refresh: refresh)
            }
        } catch {
            submissionIssue = GroupsModel.message(for: error)
        }
    }

    @ViewBuilder
    private var copyStatus: some View {
        let copied = batch.outcomes.filter { $0.issue == nil }
        let failed = batch.outcomes.filter { $0.issue != nil }
        if batch.isCopying { ProgressView("Copying players…") }
        if let submissionIssue { Text(submissionIssue).foregroundStyle(.secondary) }
        if !failed.isEmpty {
            Section("Couldn’t Copy") {
                ForEach(failed) { outcome in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(outcome.name)
                        if let issue = outcome.issue { Text(issue).font(.footnote).foregroundStyle(.secondary) }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        if !copied.isEmpty {
            Section("Copied") { ForEach(copied) { Text($0.name) } }
        }
    }

    @ViewBuilder
    private func playerRow(
        _ player: GroupPersonalPlayerCopy.Candidate,
        among candidates: [GroupPersonalPlayerCopy.Candidate], selectedNames: Set<String>
    ) -> some View {
        let name = batch.name(for: player)
        let selected = batch.selected.contains(player.id)
        let duplicateSelection = !selected && selectedNames.contains(PlayerName.comparisonKey(name))
        let reason = batch.unavailableReason(for: player, roster: roster) ??
            (duplicateSelection ? "Another selected personal player has this name." : nil)
        if let reason {
            VStack(alignment: .leading, spacing: 4) {
                Text(name)
                Text(reason).font(.footnote).foregroundStyle(.secondary)
            }
            .frame(minHeight: 44, alignment: .leading)
            .accessibilityElement(children: .combine)
        } else {
            Button {
                batch.toggle(player, among: candidates, roster: roster)
            } label: {
                HStack {
                    Text(name).foregroundStyle(.primary)
                    Spacer()
                    if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
            .disabled(batch.isCopying)
        }
    }
}
