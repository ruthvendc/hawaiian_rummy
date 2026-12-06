#if DEBUG
import SwiftUI

struct GroupGameReviewView: View {
    @State private var review: GroupGameReviewModel
    @State private var confirmation: Confirmation?
    @State private var isConfirming = false
    @State private var resolutionTask: Task<Void, Never>?
    private let ownsReview: Bool

    private enum Confirmation {
        case recover(GroupGameReviewModel.Confirmation)
        case discard(GroupGameReviewModel.Confirmation)

        var title: String {
            switch self {
            case .recover: "Recover Local Changes?"
            case .discard: "Discard Local Changes?"
            }
        }
    }

    init(scope: GroupGameJournal.Scope, groups: GroupsModel) {
        _review = State(initialValue: GroupGameReviewModel(scope: scope, groups: groups))
        ownsReview = true
    }

    init(review: GroupGameReviewModel) {
        _review = State(initialValue: review)
        ownsReview = false
    }

    var body: some View {
        List {
            switch review.state {
            case .checking:
                ProgressView("Checking access…")
            case .identityUnavailable:
                unavailable("Verify your iCloud account to view local scores.")
            case .connectionRequired:
                GroupGameReviewConnectionRequired()
            case .accessUnverified:
                unavailable("Your local scoring changes are still on this device. Connect to iCloud to verify access.")
            case .accessLost:
                unavailable("Your local scoring changes are still on this device. Group access is required to view them.")
            case .gameUnavailable:
                unavailable("The shared game is unavailable.")
                resolutionControls
            case .journalUnavailable:
                Label("Local score details couldn’t be opened.", systemImage: "exclamationmark.circle")
            case .resolved(let message):
                Label(message, systemImage: "checkmark.circle")
            case let .ready(inspection, shared, condition):
                Section("Needs review") {
                    Text("Sync stopped. Your scoring changes are still on this device.")
                    if let condition { Text(condition).foregroundStyle(.secondary) }
                }
                Section {
                    ForEach(inspection.operations) { operation in
                        DisclosureGroup {
                            if let explanation = operation.explanation {
                                Text(explanation).foregroundStyle(.secondary)
                            }
                            ForEach(operation.scores) { score in
                                LabeledContent {
                                    if let previous = score.previous {
                                        Text("Previous \(previous) · Saved \(score.points)")
                                            .monospacedDigit()
                                    } else {
                                        Text(score.points.formatted()).monospacedDigit()
                                    }
                                } label: {
                                    Text(score.player)
                                }
                            }
                        } label: {
                            operationLabel(operation)
                        }
                    }
                } header: {
                    Text("Retained local changes")
                } footer: {
                    Text("Reviewing these changes does not change the shared game.")
                }
                sharedScores(shared)
                resolutionControls
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.softPurpleBackground)
        .navigationTitle("Review Local Scores")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: review.context) { await review.refreshIfNeeded() }
        .onChange(of: review.journalChangeID) { _, _ in review.journalDidChange() }
        .onChange(of: review.isScopeRunning) { wasRunning, isRunning in
            if wasRunning && !isRunning && review.context?.gameUnavailable == true {
                Task { await review.refresh() }
            }
        }
        .onChange(of: review.context) { _, _ in
            isConfirming = false
            confirmation = nil
        }
        .refreshable { await review.refresh() }
        .onDisappear {
            resolutionTask?.cancel()
            if ownsReview { review.close() } else { review.cancelResolution() }
        }
        .alert(confirmation?.title ?? "", isPresented: $isConfirming, presenting: confirmation) { action in
            switch action {
            case .recover(let reviewed):
                Button("Recover Changes") {
                    confirmation = nil
                    resolutionTask = Task { await review.recover(reviewed) }
                }
            case .discard(let reviewed):
                Button("Discard Changes", role: .destructive) {
                    confirmation = nil
                    resolutionTask = Task { await review.discard(reviewed) }
                }
            }
            Button("Cancel", role: .cancel) { confirmation = nil }
        } message: { action in
            switch action {
            case .recover:
                Text("Queue the reviewed changes to sync with the shared game? Your changes will stay on this device until they sync.")
            case .discard(let reviewed):
                if let count = reviewed.changeCount, count > 1 {
                    Text("Permanently remove all \(count) reviewed changes from this device? Scores already saved to the shared game will stay as they are. You can’t undo this.")
                } else if reviewed.changeCount == 1 {
                    Text("Permanently remove the reviewed change from this device? Scores already saved to the shared game will stay as they are. You can’t undo this.")
                } else {
                    Text("Permanently remove the retained local changes for this game from this device? Scores already saved to the shared game will stay as they are. You can’t undo this.")
                }
            }
        }
    }

    @ViewBuilder private var resolutionControls: some View {
        let offer = review.resolutionOffer
        Section {
            switch offer {
            case .hidden: EmptyView()
            case .busy:
                ProgressView("Synchronization is currently in progress.")
            case .unavailable(let reason):
                Text(reason).foregroundStyle(.secondary)
            case .discard(let reviewed):
                switch review.recoveryOffer {
                case .available(let recover):
                    Button("Recover Local Changes") {
                        confirmation = .recover(recover)
                        isConfirming = true
                    }
                case .unavailable(let reason):
                    if reason != review.resolutionMessage { Text(reason).foregroundStyle(.secondary) }
                case nil:
                    EmptyView()
                }
                Button("Discard Local Changes", role: .destructive) {
                    confirmation = .discard(reviewed)
                    isConfirming = true
                }
            case .checkReceipt:
                Button("Check Save Status") { resolutionTask = Task { await review.reconcile() } }
                Text("Local changes stay on this device while this save is unconfirmed.")
                    .foregroundStyle(.secondary)
            case .refreshSaved:
                Button("Refresh Shared Scores") { resolutionTask = Task { await review.reconcile() } }
            }
            if let message = review.resolutionMessage {
                switch offer {
                case .busy, .hidden: EmptyView()
                default: Text(message)
                }
            }
        }
    }

    private func unavailable(_ message: String) -> some View {
        Label(message, systemImage: "lock")
    }

    private func operationLabel(_ operation: GroupGameReviewInspection.Operation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(operation.title)
            Text(operation.status.rawValue).font(.subheadline).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func sharedScores(_ shared: GroupGameReviewModel.Shared) -> some View {
        let game: GroupGameSnapshot
        let title: String
        let readAt: Date?
        switch shared {
        case .current(let current, let date):
            game = current
            title = "Current shared scores"
            readAt = date
        case .previouslyConfirmed(let confirmed):
            game = confirmed
            title = "Last confirmed shared scores"
            readAt = nil
        }
        return Section(title) {
            Label(game.header.status.title, systemImage: game.header.status.icon)
            if let readAt {
                LabeledContent("Checked", value: readAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            if game.rounds.allSatisfy({ $0.hands.isEmpty }) {
                Text("No shared scores entered.").foregroundStyle(.secondary)
            } else {
                ForEach(game.rounds) { round in
                    DisclosureGroup("Round \(round.id.number)") {
                        if round.hands.isEmpty {
                            Text("No shared scores entered.").foregroundStyle(.secondary)
                        } else {
                            ForEach(round.hands, id: \.number) { hand in
                                GroupGameHandScores(hand: hand, participants: game.header.participants)
                            }
                        }
                    }
                }
            }
        }
    }
}

struct GroupGameReviewConnectionRequired: View {
    var body: some View {
        ContentUnavailableView("Connection required", systemImage: "wifi.slash", description: Text(
            "Your local scoring changes are safely retained on this device. Connect to the internet to verify access to this game and review your scores."
        ))
    }
}
#endif
