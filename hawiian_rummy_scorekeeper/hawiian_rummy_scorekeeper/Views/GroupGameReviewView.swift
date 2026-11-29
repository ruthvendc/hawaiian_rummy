#if DEBUG
import SwiftUI

struct GroupGameReviewView: View {
    @State private var review: GroupGameReviewModel
    private let ownsReview: Bool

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
                unavailable("The shared game is unavailable. Your local scoring changes are still on this device.")
            case .journalUnavailable:
                Label("Local score details couldn’t be opened.", systemImage: "exclamationmark.circle")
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
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.softPurpleBackground)
        .navigationTitle("Review Local Scores")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: review.context) { await review.refreshIfNeeded() }
        .onChange(of: review.journalChangeID) { _, _ in review.journalDidChange() }
        .refreshable { await review.refresh() }
        .onDisappear { if ownsReview { review.close() } }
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
