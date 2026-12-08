import SwiftUI
import SwiftData

struct ScoreEntryView: View {
    let target: PersonalScoreTarget
    @State private var correction: PersonalScoreTarget?

    var body: some View {
        NavigationStack {
            PersonalScoreEditor(target: target, editHand: { correction = $0 })
                .navigationDestination(item: $correction) { selected in
                    PersonalScoreEditor(target: selected, returnTo: ScoresheetHandTarget(round: target.round.number, hand: target.hand))
                        .navigationBarBackButtonHidden()
                }
        }
        .interactiveDismissDisabled(correction != nil)
    }
}

private struct PersonalScoreEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(\.personalDeletionTargets) private var deletionTargets
    let target: PersonalScoreTarget
    var returnTo: ScoresheetHandTarget?
    let editHand: ((PersonalScoreTarget) -> Void)?
    @State private var values: [UUID: String]
    @State private var showingSaveError = false
    @FocusState private var focusedPlayer: UUID?

    init(target: PersonalScoreTarget, returnTo: ScoresheetHandTarget? = nil, editHand: ((PersonalScoreTarget) -> Void)? = nil) {
        self.target = target
        self.returnTo = returnTo
        self.editHand = editHand
        _values = State(initialValue: target.originalValues)
    }

    private var round: GameRound { target.round }
    private var canEdit: Bool {
        target.isAvailable && round.game.map { !deletionTargets.games.contains($0.id) } == true
    }

    private var parsedScores: [UUID: Int]? {
        GameRules.parsedScores(for: round.orderedParticipants.map(\.id), values: values)
    }

    var body: some View {
        let beginCorrection: ((PersonalScoreTarget) -> Void)? = editHand.map { edit in
            { selected in
                focusedPlayer = nil
                edit(selected)
            }
        }
        GameplayScoreForm(round: round.number, hand: target.hand, isCorrection: target.isCorrection,
                          canSave: canEdit && parsedScores != nil, returnTo: returnTo,
                          cancel: closeEditor, save: saveScores) {
            if !canEdit {
                Section {
                    Label("This hand changed or is no longer available. Close this form to see the latest scores.",
                          systemImage: "exclamationmark.circle")
                }
            } else {
                Section("Scores") {
                    ForEach(round.orderedParticipants) { participant in
                        PlayerScoreField(name: participant.displayName, score: scoreBinding(for: participant),
                                         playerID: participant.id, focusedPlayer: $focusedPlayer)
                    }
                }
                if !target.isCorrection {
                    Section {
                        PersonalGameplayScoresheet(round: round, currentHand: target.hand, editHand: beginCorrection)
                    }
                }
            }
        }
        .alert("Couldn't save scores", isPresented: $showingSaveError) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Your entries are still here. Please try saving again.")
        }
    }

    private func scoreBinding(for participant: RoundParticipant) -> Binding<String> {
        Binding(get: { values[participant.id, default: ""] }, set: { values[participant.id] = $0 })
    }

    private func saveScores() {
        guard canEdit, let parsedScores else { return }
        do {
            try GameRules.save(scores: parsedScores, for: target.hand, in: round, context: context)
            closeEditor()
        } catch {
            context.rollback()
            showingSaveError = true
        }
    }

    private func closeEditor() {
        focusedPlayer = nil
        dismiss()
    }
}

struct GameplayScoreForm<Content: View>: View {
    let round: Int
    let hand: Int
    let isCorrection: Bool
    let canSave: Bool
    var canCancel = true
    var returnTo: ScoresheetHandTarget?
    let cancel: () -> Void
    let save: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        Form {
            Section {
                LevelMissionCard(roundNumber: round, handNumber: hand,
                                 definition: LevelDefinition.definition(for: hand), compact: true)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
            if let returnTo {
                Section {
                    Text("Your entries for Round \(returnTo.round), Hand \(returnTo.hand) will be there when you return.")
                        .font(.subheadline)
                }
            }
            content
        }
        .scrollContentBackground(.hidden)
        .background(Color.softPurpleBackground)
        .navigationTitle(isCorrection ? "Edit Scores" : "Enter Scores")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel).disabled(!canCancel) }
            ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).disabled(!canSave) }
        }
    }
}

struct PlayerScoreField: View {
    let name: String
    @Binding var score: String
    let playerID: UUID
    let focusedPlayer: FocusState<UUID?>.Binding
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout())
        layout {
            Text(name)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            TextField("Score", text: $score)
                .focused(focusedPlayer, equals: playerID)
                .keyboardType(.numberPad)
                .font(.body.monospacedDigit())
                .frame(minWidth: 70, idealWidth: 84)
                .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
                .accessibilityLabel("Score for \(name)")
        }
    }
}

struct PersonalGameplayScoresheet: View {
    let round: GameRound
    let currentHand: Int?
    var editHand: ((PersonalScoreTarget) -> Void)?
    @State private var selection = ScoresheetRoundSelection()

    var body: some View {
        let rounds = round.game?.sortedRounds ?? [round]
        let action: ((ScoresheetHandTarget) -> Void)? = editHand.map { editHand in
            { target in
                guard let selectedRound = rounds.first(where: { $0.number == target.round }) else { return }
                let selected = PersonalScoreTarget(round: selectedRound, hand: target.hand, purpose: .activeCorrection)
                if selected.isAvailable { editHand(selected) }
            }
        }
        GameplayScoresheet(currentRound: round.number, currentHand: currentHand, roundNumbers: rounds.map(\.number),
                            selection: $selection, editHand: action) { number in
            rounds.first { $0.number == number }.map { GameplayScorecard(personal: $0) }
        }
    }
}
