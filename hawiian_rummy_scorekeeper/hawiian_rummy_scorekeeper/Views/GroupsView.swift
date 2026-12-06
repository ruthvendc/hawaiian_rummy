import CloudKit
import SwiftUI
#if DEBUG
import UIKit
import UniformTypeIdentifiers
#endif

struct GroupsView: View {
    let model: GroupsModel
    @State private var path: [UUID] = []
    @State private var sheet: GroupSheet?
    @State private var createDismissalIssue: String?

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    SectionIntroCard(title: "Your Groups", subtitle: "Play with family and friends", icon: "person.3.fill")
                        .listRowBackground(Color.clear)
                    Button("Create Group", systemImage: "plus.circle") {
                        createDismissalIssue = nil
                        sheet = .create(model.groupCreationContext)
                    }
                    if let createDismissalIssue {
                        Text(createDismissalIssue).font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("Join Group", systemImage: "link") { sheet = .join }
                        .disabled(model.account == nil || model.isStale)
                }
                NavigationLink("Resume Group Game") { ResumableGroupGamesView(model: model) }
                #if DEBUG
                NavigationLink("Account Diagnostic") {
                    GroupAccountDiagnosticView(model: model)
                }
                #endif
                if let issue = model.refreshIssue {
                    Section {
                        Text(model.isStale ? "Couldn’t refresh iCloud. Showing saved groups." : issue)
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("Refresh Groups") { Task { await model.refresh(trigger: .refreshButton) } }
                    }
                }
                if model.isStale && model.refreshIssue == nil {
                    Text("Showing saved groups. Pull down to refresh.").foregroundStyle(.secondary)
                }
                if let issue = model.cacheIssue { Text(issue).foregroundStyle(.secondary) }
                if let issue = model.authorizationIssue { Text(issue).foregroundStyle(.secondary) }
                if let issue = model.invitationIssue {
                    Text(issue).foregroundStyle(.secondary)
                } else if model.nativeInvitation != nil {
                    ProgressView("Finishing your invitation…")
                }
                PendingInvitationsSection(model: model)
                if model.isRefreshing && model.groups.isEmpty { ProgressView("Finding groups…") }
                if !model.groups.isEmpty {
                    Section("Groups") {
                        ForEach(model.groups) { group in
                            NavigationLink(value: group.id) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(group.name)
                                    Text(group.isOwner ? "Owner" : "Member")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 6, for: .scrollContent)
            .background(Color.softPurpleBackground)
            .navigationTitle("Groups")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await model.refresh(trigger: .pullToRefresh) }
            .navigationDestination(for: UUID.self) { id in
                if let group = model.groups.first(where: { $0.id == id }) {
                    GroupDetailView(group: group, model: model)
                } else {
                    ContentUnavailableView("Group Unavailable", systemImage: "person.3")
                }
            }
        }
        .task { await model.refresh(trigger: .groupsScreen) }
        .onChange(of: model.account) { oldAccount, _ in
            if oldAccount != nil {
                if case .create = sheet {
                    createDismissalIssue = GroupsModel.GroupCreationIssue.contextChanged.errorDescription
                }
                path = []
                sheet = nil
            }
        }
        .sheet(item: $sheet, onDismiss: { model.actionIssue = nil }) { route in
            switch route {
            case .create(let context): CreateGroupView(model: model, context: context)
            case .join: JoinGroupView(model: model)
            }
        }
    }
}

private struct ResumableGroupGamesView: View {
    private struct LoadKey: Equatable {
        let account: String?
        let session: UUID
        let scopes: Set<GroupSummary.Scope>
        let journal: UUID
    }

    let model: GroupsModel
    @State private var games = GroupsModel.SavedGames()
    @State private var loadedAccount: String?
    @State private var loadedSession: UUID?
    @State private var loadedJournal: UUID?
    @State private var loadFailed = false

    var body: some View {
        let visible = games.resumable.filter { model.containsGroup($0.route.group) }
        List {
            if model.scoringAccount == nil {
                Text("Verify your iCloud account to resume saved group scoring.")
            } else if loadedAccount != model.scoringAccount || loadedSession != model.accountGeneration ||
                        loadedJournal != model.gameSync.changeID {
                ProgressView("Loading saved games…")
            } else if loadFailed {
                Text("Couldn’t open saved scoring on this device.")
            } else {
                if visible.isEmpty && games.review.isEmpty && !games.hasUnreadableData {
                    Text("No group games saved for offline scoring.")
                }
                if !visible.isEmpty {
                    Section("Resume scoring") {
                        ForEach(visible) { item in
                            NavigationLink {
                                GroupGameDetailView(route: item.route, model: model)
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(item.route.group.name).font(.headline)
                                    GroupGameSummary(header: item.header, scorekeeper: nil, showsScorekeeper: false)
                                    Text(item.syncStatus).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                if !games.review.isEmpty {
                    Section("Needs review") {
                        ForEach(games.review) { item in
                            NavigationLink {
                                GroupGameReviewView(scope: item.scope, groups: model)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Review Local Scores")
                                    if let group = model.cachedGroupForGameReview(item) {
                                        Text(group.name).font(.subheadline).foregroundStyle(.secondary)
                                        if let date = item.gameDate {
                                            Text(date.formatted(date: .abbreviated, time: .shortened))
                                                .font(.subheadline).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                }
                if games.hasUnreadableData {
                    Label("Some saved game data couldn’t be opened.", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Resume Group Game")
        .task(id: LoadKey(account: model.scoringAccount, session: model.accountGeneration, scopes: Set(model.groups.map(\.scope)),
                          journal: model.gameSync.changeID)) { load() }
        .refreshable { load() }
        #if DEBUG
        .onChange(of: visibilityTrace(visible), initial: true) { _, message in
            if let message { GroupAccountLaunchDiagnostic.activeTrace?.record(message, scoringAccount: model.scoringAccount) }
        }
        #endif
    }

    #if DEBUG
    private func visibilityTrace(_ visible: [GroupGameJournal.ResumeItem]) -> String? {
        guard let trace = GroupAccountLaunchDiagnostic.activeTrace else { return nil }
        guard model.scoringAccount != nil else { return "Resume screen · scoring identity unresolved" }
        guard loadedAccount == model.scoringAccount, loadedSession == model.accountGeneration else {
            return "Resume screen · waiting for the current account’s journals"
        }
        guard !loadFailed else { return "Resume screen · local store read failed" }
        let testInResults = games.resumable.contains { trace.isTarget($0.route.group.id) }
        let testForReview = games.review.contains { trace.isTarget($0.scope.groupID) }
        let testVisible = visible.contains { trace.isTarget($0.route.group.id) }
        let outcome = if testForReview { "available for review" } else if testVisible { "visible" } else if testInResults { "excluded by screen · group scope no longer matches memory" } else { "absent from the last journal scan" }
        return "Resume screen · \(visible.count) resumable · \(games.review.count) for review · test group \(outcome) · memory \(GroupAccountLaunchDiagnostic.groupSummary(model.groups))"
    }
    #endif

    private func load() {
        do {
            games = try model.savedGames()
            loadFailed = false
        } catch {
            games = GroupsModel.SavedGames()
            loadFailed = true
        }
        loadedAccount = model.scoringAccount
        loadedSession = model.accountGeneration
        loadedJournal = model.gameSync.changeID
    }
}

#if DEBUG
private struct GroupAccountDiagnosticView: View {
    let model: GroupsModel
    @AppStorage(GroupAccountLaunchDiagnostic.nextLaunchModeKey)
    private var nextLaunchMode: GroupAccountLaunchDiagnostic.Mode = .off
    private let diagnostic = GroupAccountLaunchDiagnostic.shared
    @State private var diskCacheSummary = "Checking…"
    @State private var copiedRefreshTrace = false

    private var visibleTraceEvents: [GroupAccountLaunchDiagnostic.TraceEvent] {
        diagnostic.traceEvents.filter { event in
            if let scope = event.journalScope { return model.canShowJournalMetadata(scope) }
            if let account = event.scoringAccount { return model.scoringAccount == account }
            return true
        }
    }

    var body: some View {
        List {
            Section("This Launch") {
                LabeledContent("Diagnostic Mode", value: diagnostic.mode.title)
                lookup(.accountStatus, title: "CloudKit Account Status")
                lookup(.userRecordID, title: "User Record ID Lookup")
                LabeledContent("Online Baseline", value: diagnostic.baselineStatus)
                LabeledContent("Account Comparison", value: diagnostic.comparison)
                LabeledContent("Groups Cache", value: diagnostic.cacheResult?.title ?? "Not checked yet")
                Toggle("Pause Automatic Group Score Replay", isOn: Binding(
                    get: { model.gameSync.automaticReplayPaused },
                    set: { paused in
                        model.gameSync.setAutomaticReplayPaused(paused)
                        if !paused { model.requestGameSync() }
                    }
                ))
            }
            if diagnostic.mode != .off {
                Section("Refresh Diagnostics") {
                    Text(diagnostic.refreshTimeline.summary ?? "Waiting for a refresh attempt.")
                        .font(.footnote)
                    Button(copiedRefreshTrace ? "Copy Refresh Trace Again" : "Copy Refresh Trace",
                           systemImage: "doc.on.doc") {
                        UIPasteboard.general.setItems(
                            [[UTType.utf8PlainText.identifier: diagnostic.refreshTimeline.export]],
                            options: [.localOnly: true]
                        )
                        copiedRefreshTrace = true
                    }
                    .disabled(diagnostic.refreshTimeline.entries.isEmpty)
                }
                Section("Current Groups State") {
                    LabeledContent("In Memory", value: GroupAccountLaunchDiagnostic.groupSummary(model.groups))
                    LabeledContent("Disk Cache on Read", value: diskCacheSummary)
                }
                Section {
                    ForEach(visibleTraceEvents) { event in
                        Text("\(event.id). \(event.text)").font(.footnote).textSelection(.enabled)
                    }
                } header: {
                    Text("Groups and Journal Trace")
                } footer: {
                    Text("Open Resume Group Game to capture the journal scan. The trace follows Game-Verification-3B1 and resets on relaunch.")
                }
            }
            Section {
                Picker("Mode", selection: $nextLaunchMode) {
                    ForEach(GroupAccountLaunchDiagnostic.Mode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
            } header: {
                Text("Next Launch")
            } footer: {
                Text(diagnostic.usesLaunchEnvironment
                     ? "Xcode set the mode for this launch. To use the selected mode, fully close the app and reopen it from the Home Screen."
                     : "Fully close the app and reopen it to use the selected mode.")
            }
        }
        .navigationTitle("Account Diagnostic")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: model.scoringAccount) {
            if diagnostic.mode != .off { diskCacheSummary = model.diagnosticDiskCacheSummary() }
        }
        .onChange(of: model.groups) { _, _ in
            if diagnostic.mode != .off { diskCacheSummary = model.diagnosticDiskCacheSummary() }
        }
    }

    @ViewBuilder private func lookup(_ stage: GroupAccountLaunchDiagnostic.Lookup, title: String) -> some View {
        let result = diagnostic.lookups[stage]
        LabeledContent(title, value: result?.summary ?? "Not started")
        if let elapsed = result?.elapsedMs {
            LabeledContent("\(title) Duration", value: "\(elapsed) ms")
        }
        if let error = result?.error {
            LabeledContent("\(title) Error", value: error)
        }
    }
}
#endif

private enum GroupSheet: Identifiable {
    case create(GroupsModel.GroupCreationContext?)
    case join

    var id: String {
        switch self {
        case .create: "create"
        case .join: "join"
        }
    }
}

private struct CreateGroupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var displayName = ""
    @State private var groupID = UUID()
    @State private var attempted = false
    @State private var isSubmitting = false
    @State private var submissionIssue: String?
    let model: GroupsModel
    let context: GroupsModel.GroupCreationContext?
    private var eligibilityIssue: GroupsModel.GroupCreationIssue? { model.groupCreationIssue(for: context) }
    private var trimmedDisplayName: String { GroupMemberDisplayName.trimmed(displayName) }
    private var isDisplayNameValid: Bool {
        trimmedDisplayName.isEmpty || GroupMemberDisplayName.visibleName(trimmedDisplayName) != nil
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Group name", text: $name)
                    .textInputAutocapitalization(.words)
                    .disabled(attempted || isSubmitting)
                TextField("Your display name (optional)", text: $displayName)
                    .textContentType(.nickname)
                    .textInputAutocapitalization(.words)
                    .disabled(attempted || isSubmitting)
                if !isDisplayNameValid {
                    Text("Use one line of up to \(GroupMemberDisplayName.maximumLength) characters.")
                        .foregroundStyle(.secondary)
                }
                Text("New members can request to join. You approve each request.")
                    .foregroundStyle(.secondary)
                if isSubmitting {
                    ProgressView("Creating group…")
                } else if let issue = eligibilityIssue?.errorDescription ?? submissionIssue {
                    Text(issue).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Create Group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isSubmitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(attempted ? "Retry" : "Create") {
                        guard !isSubmitting else { return }
                        isSubmitting = true
                        attempted = true
                        submissionIssue = nil
                        Task {
                            defer { isSubmitting = false }
                            do {
                                try await model.create(name, displayName: displayName, id: groupID, context: context)
                                dismiss()
                            } catch {
                                submissionIssue = GroupsModel.message(for: error)
                            }
                        }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              !isDisplayNameValid || isSubmitting || eligibilityIssue != nil)
                }
            }
            .interactiveDismissDisabled(isSubmitting)
        }
    }
}

private struct JoinGroupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var submittedURL: URL?
    let model: GroupsModel

    private var didJoin: Bool {
        guard let submittedURL else { return false }
        return model.invitationState(for: submittedURL) == .joined
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Invitation") {
                    TextField("Paste invitation link", text: $link)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if let url = GroupsModel.invitationURL(from: link) {
                        if !model.isPending(url) {
                            Button("Request to Join") {
                                model.actionIssue = nil
                                Task {
                                    if await model.requestAccess(to: url) {
                                        submittedURL = url
                                        link = ""
                                    }
                                }
                            }
                        }
                    } else if !link.isEmpty {
                        Text("Paste an iCloud invitation link.").foregroundStyle(.secondary)
                    }
                }
                PendingInvitationsSection(model: model, canForget: true)
                GroupActionStatus(model: model)
                if let issue = model.cacheIssue {
                    Text(issue).foregroundStyle(.secondary)
                }
                Text("If you used Apple’s Ask for Access screen, reopen the original invitation after the owner approves.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .disabled(model.isWorking || model.isRefreshing)
            .navigationTitle("Join Group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            .interactiveDismissDisabled(model.isWorking)
        }
        .onChange(of: didJoin) { _, joined in
            if joined { dismiss() }
        }
    }
}

private struct PendingInvitationsSection: View {
    @Environment(\.openURL) private var openURL
    let model: GroupsModel
    var canForget = false

    var body: some View {
        if !model.snapshot.pendingLinks.isEmpty {
            Section("Pending Invitations") {
                ForEach(Array(model.snapshot.pendingLinks.enumerated()), id: \.element) { index, url in
                    let state = model.invitationState(for: url)
                    VStack(alignment: .leading, spacing: 8) {
                        if model.snapshot.pendingLinks.count > 1 {
                            Text("Invitation \(index + 1)").font(.headline)
                        }
                        Text(message(for: state)).foregroundStyle(.secondary)
                        if state == .needsVerification {
                            Button("Verify with Apple") {
                                model.willVerifyInvitation(url)
                                openURL(url)
                            }
                        }
                    }
                    .swipeActions {
                        if canForget {
                            Button("Forget", role: .destructive) { model.forgetLink(url) }
                        }
                    }
                }
            }
        }
    }

    private func message(for state: PendingInvitationState) -> LocalizedStringKey {
        switch state {
        case .waiting: "Waiting for approval. Your group will appear automatically once the owner approves your request."
        case .joining: "Approved. Your group will appear shortly."
        case .joined: "You joined the group."
        case .needsVerification: "Apple needs to verify your account before you can join."
        case .unavailable: "This invitation can’t be used. Ask the owner for a new link."
        case .retrying: "Couldn’t check this invitation. The app will try again."
        }
    }
}

struct GroupActionStatus: View {
    let model: GroupsModel

    var body: some View {
        if model.isWorking { ProgressView() }
        if let issue = model.actionIssue { Text(issue).foregroundStyle(.secondary) }
    }
}
