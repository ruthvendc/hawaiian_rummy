import Network
import SwiftUI

struct GroupGameDetailView: View {
    let route: GroupGameRoute
    private let model: GroupsModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var hasPath: Bool?
    @State private var scoring: GroupGameScoring
    @State private var reviewing: ReviewPresentation?
    @State private var showingScoreEntry = false
    @State private var reassigning: GroupGameHeader?
    @State private var confirmation: Confirmation?
    @State private var confirming = false

    private struct ReviewPresentation: Identifiable {
        let review: GroupGameReviewModel
        var id: GroupGameJournal.Scope { review.scope }
    }

    init(route: GroupGameRoute, model: GroupsModel) {
        self.route = route
        self.model = model
        _scoring = State(initialValue: GroupGameScoring(route: route, groups: model))
    }

    var body: some View {
        List {
            if scoring.canView && scoring.hasWorkToReview {
                conflictContent
            } else if scoring.canPresentOrdinaryGame {
                ordinaryContent
            } else if scoring.canView {
                if let issue = scoring.loadIssue { Text(issue) } else { ProgressView("Loading scores…") }
            } else {
                ContentUnavailableView("Group Unavailable", systemImage: "person.3",
                                       description: Text("Verify your iCloud account and group access to see saved scores."))
            }
        }
        .background(Color.softPurpleBackground)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, ordinaryActiveGame == nil ? nil : 8, for: .scrollContent)
        .toolbarBackground(Color.softPurpleBackground, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .keepsScreenOnDuringGameplay(available: ordinaryActiveGame != nil)
        .navigationTitle("Group Game")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await scoring.refresh(forceConflictRead: true) }
        .toolbar {
            if scoring.canView {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await scoring.refresh(forceConflictRead: true) } }
                        .disabled(!scoring.online || scoring.isBusy)
                }
            }
        }
        .task {
            let monitor = NWPathMonitor()
            for await path in monitor { hasPath = path.status == .satisfied }
        }
        .onChange(of: hasPath == true && scenePhase == .active, initial: true) { _, online in
            scoring.online = online
            if scenePhase == .active { Task { await scoring.refresh() } }
        }
        .task(id: scoring.canView) {
            if scoring.canView { await scoring.refresh() } else { scoring.discardInaccessibleGame() }
        }
        .task(id: scoring.conflictReview?.context) {
            await scoring.conflictReview?.refreshIfNeeded()
        }
        .onChange(of: model.gameSync.changeID) { _, _ in scoring.journalDidChange() }
        .onChange(of: scoring.canView && !scoring.hasWorkToReview && scoring.canShowGame && scoring.draft != nil) { _, canShowDraft in
            showingScoreEntry = canShowDraft
        }
        .sheet(isPresented: $showingScoreEntry, onDismiss: {
            if let draft = scoring.draft, draft.values == draft.originalValues { scoring.closeDraft() }
        }) {
            GroupGameScoreEntryView(scoring: scoring)
        }
        .sheet(item: $reviewing) { presentation in
            NavigationStack {
                GroupGameReviewView(review: presentation.review)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { reviewing = nil } }
                }
            }
        }
        .sheet(item: $reassigning) { header in
            if scoring.canPresentOrdinaryGame && scoring.canShowGame {
                GroupGameScorekeeperPicker(scoring: scoring, header: header)
            }
        }
        .confirmationDialog(confirmation?.title ?? "", isPresented: $confirming,
                            titleVisibility: .visible, presenting: confirmation) { confirmation in
            Button(confirmation.button, role: .destructive) {
                Task {
                    switch confirmation {
                    case .end(let version): await scoring.complete(from: version)
                    case .cancel(let version): await scoring.cancel(from: version)
                    case .delete(let version): await scoring.delete(from: version)
                    }
                }
            }
        } message: { confirmation in
            Text(confirmation.message)
        }
    }

    private var ordinaryActiveGame: GroupGameScoring.Detail? {
        guard scoring.canPresentOrdinaryGame, scoring.canShowGame,
              let detail = scoring.detail, detail.game.header.status == .inProgress,
              !detail.game.rounds.isEmpty else { return nil }
        return detail
    }

    @ViewBuilder private var ordinaryContent: some View {
        if let detail = ordinaryActiveGame, let round = detail.game.rounds.last {
            activeGameRow(detail.game, round: round, scorekeeper: detail.scorekeeperName,
                          readOnly: !detail.canScore || scoring.showsPreviouslyConfirmedScores,
                          previouslyConfirmed: scoring.showsPreviouslyConfirmedScores)
        } else {
            Section {
                SectionIntroCard(title: route.group.name, subtitle: "Shared scores", icon: "rectangle.stack")
                    .listRowBackground(Color.clear)
            }
            GroupGameConnectionStatus(scoring: scoring, checkingConnection: hasPath == nil)
            if scoring.canShowGame && scoring.draft != nil {
                Button("Resume Score Entry") { showingScoreEntry = true }
            }
            if scoring.isDeleted {
                ContentUnavailableView("Game Permanently Deleted", systemImage: "trash")
            } else if !scoring.canShowGame {
                ContentUnavailableView("Game Unavailable", systemImage: "rectangle.stack")
            } else if let detail = scoring.detail {
                gameContent(detail.game, scorekeeper: detail.scorekeeperName, readOnly: !detail.canScore)
            }
        }
    }

    private func manageGame(_ header: GroupGameHeader) -> some View {
        Menu {
            if header.status == .inProgress {
                Button("Reassign Scorekeeper", systemImage: "person.2") { reassigning = header }
                Button("Cancel Game", systemImage: "xmark.circle", role: .destructive) {
                    confirmation = .cancel(header.version)
                    confirming = true
                }
            }
            Button("Permanently Delete", systemImage: "trash", role: .destructive) {
                confirmation = .delete(header.version)
                confirming = true
            }
        } label: {
            Label("Manage Game", systemImage: "ellipsis.circle")
                .labelStyle(.titleAndIcon)
                .frame(minHeight: 44, alignment: .leading)
        }
        .disabled(!scoring.canManage)
    }

    private enum Confirmation {
        case end(GroupGameScoring.EditVersion)
        case cancel(GroupGameVersion)
        case delete(GroupGameVersion)

        var title: String {
            switch self {
            case .end: "End this game?"
            case .cancel: "Cancel this game?"
            case .delete: "Permanently delete this game?"
            }
        }

        var button: String {
            switch self {
            case .end: "End Game"
            case .cancel: "Cancel Game"
            case .delete: "Permanently Delete"
            }
        }

        var message: String {
            switch self {
            case .end: "All saved scores, including any hands entered in the current round, will count in the final standings."
            case .cancel: "Saved scores will stay in group history. This game can’t be resumed or completed."
            case .delete: "This removes the game and all its scores for everyone in the group. This action can’t be undone."
            }
        }
    }

    @ViewBuilder private var conflictContent: some View {
        Section("Needs review") {
            if let review = scoring.conflictReview, model.gameReviewContext(for: review.scope) != nil {
                Button("Review Local Scores", systemImage: "list.bullet.clipboard") {
                    reviewing = ReviewPresentation(review: review)
                }
            }
        }
        switch scoring.conflictReview?.state {
        case .ready(_, .current(let game, _), _):
            gameContent(game, readOnly: true)
        case .ready(_, .previouslyConfirmed(let game), _):
            gameContent(game, readOnly: true, previouslyConfirmed: true)
        case .connectionRequired:
            GroupGameReviewConnectionRequired()
        case .gameUnavailable:
            Text("The shared game is unavailable. Your local scoring changes are still on this device.")
        case .accessLost, .accessUnverified:
            Text("Group access is required to view these scores. Your local scoring changes are still on this device.")
        case .identityUnavailable:
            Text("Verify your iCloud account to view local scores.")
        case .journalUnavailable:
            Text("Local score details couldn’t be opened.")
        case .resolved(let message):
            Label(message, systemImage: "checkmark.circle")
        case .checking, nil:
            ProgressView("Checking access…")
        }
    }

    @ViewBuilder private func gameContent(
        _ game: GroupGameSnapshot, scorekeeper: String? = nil, readOnly: Bool, previouslyConfirmed: Bool = false
    ) -> some View {
        if game.header.status == .inProgress, let round = game.rounds.last {
            activeGameRow(game, round: round, scorekeeper: scorekeeper, readOnly: readOnly,
                          previouslyConfirmed: previouslyConfirmed)
        } else {
            Section {
                if previouslyConfirmed {
                    Label("Last confirmed shared scores", systemImage: "clock")
                }
                GroupGameSummary(header: game.header, scorekeeper: scorekeeper,
                                 showsScorekeeper: !previouslyConfirmed && !scoring.hasWorkToReview)
                if let header = scoring.managementHeader {
                    manageGame(header)
                }
            }
            Section {
                GroupGameStandings(rows: game.standings())
            } header: {
                switch game.header.status {
                case .inProgress: Text("Overall Standings")
                case .completed: Text("Final Standings")
                case .cancelled: Text("Standings at Cancellation")
                }
            } footer: {
                if game.header.status != .cancelled { Text("Lowest total across all rounds wins.") }
            }
            ForEach(game.rounds) { round in
                Section("Round \(round.id.number) Scores") {
                    if round.hands.isEmpty {
                        Text("No scores entered").foregroundStyle(.secondary)
                    } else {
                        GroupGameStandings(rows: game.standings(round: round))
                        ForEach(round.hands, id: \.number) { hand in
                            GroupGameHandScores(hand: hand, participants: game.header.participants)
                        }
                    }
                }
            }
        }
    }

    private func activeGameRow(
        _ game: GroupGameSnapshot, round: GroupGameRound, scorekeeper: String?, readOnly: Bool, previouslyConfirmed: Bool
    ) -> some View {
        let next = LevelDefinition.all.dropFirst(round.hands.count).first
        let canEdit = !readOnly && scoring.canStartChange
        return VStack(alignment: .leading, spacing: 18) {
            activeGameSummary(game.header, scorekeeper: scorekeeper, readOnly: readOnly,
                              previouslyConfirmed: previouslyConfirmed)
            if !scoring.hasWorkToReview {
                KeepScreenOnToggle()
            }
            if let next {
                LevelMissionCard(roundNumber: round.id.number, handNumber: next.number, definition: next)
            } else {
                Text("Round \(round.id.number) complete!").font(.title.bold())
            }
            if scoring.canPresentOrdinaryGame && scoring.canShowGame && scoring.draft != nil {
                Button("Resume Score Entry") { showingScoreEntry = true }
                    .buttonStyle(.bordered)
            } else if canEdit {
                if let next {
                    EnterGameplayScoresButton {
                        scoring.beginScores(round: round.id.number, hand: next.number)
                    }
                } else if let version = scoring.editVersion {
                    Button {
                        Task { await scoring.advance(from: version) }
                    } label: {
                        Label("Play Another Round", systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                }
            }
            GameplayStandingsCard.currentRound(GameplayStanding.group(game, round: round))
            GroupGameplayScoresheet(game: game)
            if canEdit {
                correctionActions(game, currentRound: round)
            }
            GameplayStandingsCard(title: "Overall Standings", detail: "Lowest total across all rounds wins.",
                                  standings: GameplayStanding.group(game))
            if canEdit, let version = scoring.editVersion {
                Button("End Game", role: .destructive) {
                    confirmation = .end(version)
                    confirming = true
                }
                .frame(maxWidth: .infinity)
                .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 8)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
    }

    private func activeGameSummary(
        _ header: GroupGameHeader, scorekeeper: String?, readOnly: Bool, previouslyConfirmed: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            activeGameIdentity(header)
            if previouslyConfirmed {
                Label("Last confirmed shared scores", systemImage: "clock")
            } else if !scoring.hasWorkToReview {
                Text("Scorekeeper: \(scorekeeper ?? "Name unavailable")")
            }
            if readOnly {
                Label(previouslyConfirmed || scoring.hasWorkToReview
                      ? "Read only" : "Read only · Assigned scorekeeper can edit", systemImage: "lock")
            }
            if !scoring.hasWorkToReview {
                GroupGameConnectionStatus(scoring: scoring, checkingConnection: hasPath == nil)
            }
        }
        .font(.subheadline)
    }

    private func activeGameIdentity(_ header: GroupGameHeader) -> some View {
        let identity = VStack(alignment: .leading, spacing: 4) {
            Text(route.group.name).font(.headline)
            if let date = header.createdAt {
                Text(date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.primary.opacity(0.78))
            }
        }
        return Group {
            if let eligibleHeader = scoring.managementHeader {
                let management = manageGame(eligibleHeader)
                    .buttonStyle(.borderless)
                ViewThatFits(in: .horizontal) {
                    HStack {
                        identity.fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 8)
                        management.fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        identity
                        management
                    }
                }
            } else {
                identity
            }
        }
    }

    @ViewBuilder private func correctionActions(_ game: GroupGameSnapshot, currentRound: GroupGameRound) -> some View {
        let previous = currentRound.hands.last?.number
        if let previous {
            Button("Edit Previous Hand") {
                scoring.beginScores(round: currentRound.id.number, hand: previous)
            }
            .frame(maxWidth: .infinity)
            .buttonStyle(.bordered)
        }
        let earlierHands = game.rounds.compactMap { round -> (number: Int, hands: [GroupGameHand])? in
            let hands = round.hands.filter { round.id != currentRound.id || $0.number != previous }
            return hands.isEmpty ? nil : (round.id.number, hands)
        }
        if !earlierHands.isEmpty {
            Menu("Edit Other Hands") {
                ForEach(earlierHands, id: \.number) { round in
                    Menu("Round \(round.number)") {
                        ForEach(round.hands, id: \.number) { hand in
                            Button("Hand \(hand.number)") {
                                scoring.beginScores(round: round.number, hand: hand.number)
                            }
                        }
                    }
                }
            }
            .buttonStyle(.bordered)
        }
    }
}

private struct GroupGameScorekeeperPicker: View {
    let scoring: GroupGameScoring
    let header: GroupGameHeader
    @Environment(\.dismiss) private var dismiss
    @State private var candidates: [GroupGameScorekeeperCandidate] = []
    @State private var selectedKey: String?
    @State private var issue: String?
    @State private var isLoading = true

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Current Scorekeeper", value: scoring.detail?.scorekeeperName ?? "Name unavailable")
                }
                Section("Assign To") {
                    if isLoading {
                        ProgressView("Loading members…")
                    } else if let issue {
                        Text(issue).foregroundStyle(.secondary)
                        Button("Refresh Members") { Task { await load() } }
                    } else if candidates.isEmpty {
                        Text("No other eligible members.").foregroundStyle(.secondary)
                    } else {
                        ForEach(candidates) { candidate in
                            Button {
                                selectedKey = candidate.id
                            } label: {
                                HStack {
                                    Text(candidate.name)
                                    Spacer()
                                    if selectedKey == candidate.id {
                                        Image(systemName: "checkmark").accessibilityHidden(true)
                                    }
                                }
                            }
                            .accessibilityAddTraits(selectedKey == candidate.id ? .isSelected : [])
                        }
                    }
                }
            }
            .navigationTitle("Reassign Scorekeeper")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Reassign") {
                        guard let selectedKey else { return }
                        dismiss()
                        Task { await scoring.reassignScorekeeper(selectedKey, from: header.version) }
                    }
                    .disabled(!scoring.canManage || isLoading || selectedKey == nil)
                }
            }
        }
        .task { await load() }
        .onChange(of: scoring.canView) { _, canView in if !canView { dismiss() } }
    }

    private func load() async {
        isLoading = true
        issue = nil
        selectedKey = nil
        defer { isLoading = false }
        do {
            candidates = try await scoring.scorekeeperCandidates().filter { $0.id != header.scorekeeperKey }
        } catch is CancellationError {
            return
        } catch {
            issue = GroupsModel.message(for: error)
        }
    }
}

private struct GroupGameStandings: View {
    let rows: [(player: GroupGameParticipant, total: Int128, rank: Int)]

    var body: some View {
        ForEach(rows, id: \.player.playerID) { player, total, rank in
            LabeledContent {
                Text(String(total)).monospacedDigit().bold()
            } label: {
                Text("\(rank). \(player.displayName)")
            }
            .accessibilityElement(children: .combine)
        }
    }
}

private struct GroupGameConnectionStatus: View {
    let scoring: GroupGameScoring
    let checkingConnection: Bool

    var isRoutine: Bool {
        scoring.online && !checkingConnection && !scoring.isBusy && scoring.loadIssue == nil &&
        scoring.changeIssue == nil && !scoring.awaitingOwnerReadback && !scoring.hasRetryRequest &&
        scoring.syncStatus == "Synced"
    }

    var body: some View {
        if scoring.isSubmitting {
            ProgressView("Saving change…")
        } else if scoring.isRefreshing || checkingConnection {
            ProgressView(scoring.detail == nil ? "Loading scores…" : "Refreshing scores…")
        } else {
            if let issue = scoring.loadIssue {
                Label(issue, systemImage: "exclamationmark.circle")
            }
            if !scoring.online && (scoring.loadIssue == nil || scoring.canScore) {
                Label(offlineMessage, systemImage: "wifi.slash")
            }
        }
        if let status = scoring.syncStatus {
            if status == "Synced" {
                if isRoutine {
                    Label("Synced", systemImage: "checkmark.circle")
                        .font(.caption).foregroundStyle(.primary.opacity(0.72))
                }
            } else {
                Label(status, systemImage: "clock.arrow.circlepath")
            }
        }
        if !scoring.isBusy && scoring.awaitingOwnerReadback {
            Label("Change saved. Refresh to see the latest scores.", systemImage: "clock")
        }
        if let issue = scoring.changeIssue {
            Label(issue, systemImage: "exclamationmark.circle")
        }
        if scoring.hasRetryRequest && !scoring.isSubmitting {
            Button("Retry Change") { Task { await scoring.retry() } }
                .buttonStyle(.borderless)
                .disabled(!scoring.canRetry)
        }
    }

    private var offlineMessage: String {
        if scoring.canScore { return "Offline · Scores save on this device" }
        if scoring.detail == nil { return "Connect to iCloud to load scores." }
        return "Offline"
    }
}

private struct GroupGameplayScoresheet: View {
    let game: GroupGameSnapshot

    var body: some View {
        if let round = game.rounds.last {
            let currentHand = LevelDefinition.all.dropFirst(round.hands.count).first?.number
            GameplayScoresheet(currentRound: round.id.number, currentHand: currentHand,
                               roundNumbers: game.rounds.map(\.id.number)) { number in
                game.rounds.first { $0.id.number == number }.map { GameplayScorecard(group: $0, in: game) }
            }
        }
    }
}

private struct GroupGameScoreEntryView: View {
    let scoring: GroupGameScoring
    @State private var confirmingDiscard = false

    var body: some View {
        NavigationStack {
            if scoring.canPresentOrdinaryGame, scoring.canShowGame, let draft = scoring.draft {
                let status = GroupGameConnectionStatus(scoring: scoring, checkingConnection: false)
                let showRefresh = scoring.online && !scoring.hasLiveSnapshot && !scoring.isBusy
                let showNotice = !status.isRoutine || showRefresh || scoring.detail?.canScore == false
                GameplayScoreForm(round: draft.round, hand: draft.hand, isCorrection: draft.isCorrection,
                                  canSave: scoring.canSaveDraft, canCancel: !scoring.isSubmitting,
                                  cancel: { cancel(draft) }, save: { Task { await scoring.saveDraft() } }) {
                    if showNotice {
                        Section {
                            status
                            if showRefresh {
                                Button("Refresh Scores") { Task { await scoring.refresh() } }
                            }
                            if scoring.detail?.canScore == false {
                                Label("This game is now read only.", systemImage: "lock")
                            }
                        }
                    }
                    if scoring.draftNeedsReview { reviewSection(draft) }
                    Section {
                        ForEach(draft.participants, id: \.playerID) { player in
                            PlayerScoreField(name: player.displayName, score: Binding(
                                get: { scoring.draft?.values[player.playerID] ?? "" },
                                set: { scoring.updateScore(for: player.playerID, value: $0) }
                            ))
                        }
                        .disabled(scoring.isSubmitting || scoring.detail?.canScore != true)
                    } header: {
                        Text("Scores")
                    } footer: {
                        if !showNotice && draft.isCorrection { status }
                    }
                    if !draft.isCorrection, let game = scoring.detail?.game {
                        Section {
                            GroupGameplayScoresheet(game: game)
                        } footer: {
                            if !showNotice { status }
                        }
                    }
                }
                .confirmationDialog("Discard your score entries?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
                    Button("Discard", role: .destructive) { scoring.closeDraft() }
                }
                .interactiveDismissDisabled(draft.values != draft.originalValues)
            }
        }
    }

    private func cancel(_ draft: GroupGameScoring.Draft) {
        if draft.values == draft.originalValues {
            scoring.closeDraft()
        } else {
            confirmingDiscard = true
        }
    }

    private func reviewSection(_ draft: GroupGameScoring.Draft) -> some View {
        Section("Latest Saved Scores") {
            if let saved = scoring.savedDraftHand {
                ForEach(draft.participants, id: \.playerID) { player in
                    if let score = saved.scores.first(where: { $0.playerID == player.playerID }) {
                        LabeledContent(player.displayName, value: String(score.points))
                    }
                }
            } else {
                Text("No saved scores for this hand.").foregroundStyle(.secondary)
            }
            if scoring.canReviewDraft {
                Button("Keep My Entries") { scoring.reviewDraft() }
            }
        }
    }
}
