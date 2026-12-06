import SwiftUI
import SwiftData

struct ScoreEntryView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    let round: GameRound
    let levelNumber: Int
    @State private var values: [UUID: String] = [:]
    @State private var showingSaveError = false

    private var isEditingExistingLevel: Bool { (round.levels ?? []).contains { $0.levelNumber == levelNumber } }
    private var parsedScores: [UUID: Int]? {
        GameRules.parsedScores(for: round.orderedParticipants.map(\.id), values: values)
    }

    var body: some View {
        NavigationStack {
            GameplayScoreForm(round: round.number, hand: levelNumber, isCorrection: isEditingExistingLevel,
                              canSave: parsedScores != nil, cancel: { dismiss() }, save: saveScores) {
                Section("Scores") {
                    ForEach(round.orderedParticipants) { participant in
                        PlayerScoreField(name: participant.displayName, score: scoreBinding(for: participant))
                    }
                }
                if !isEditingExistingLevel {
                    Section {
                        PersonalGameplayScoresheet(round: round, currentHand: levelNumber)
                    }
                }
            }
            .onAppear(perform: populateExistingScores)
            .alert("Couldn't save scores", isPresented: $showingSaveError) {
                Button("OK", role: .cancel) { }
            } message: {
                Text("Your entries are still here. Please try saving again.")
            }
        }
    }

    private func scoreBinding(for participant: RoundParticipant) -> Binding<String> {
        Binding(get: { values[participant.id, default: ""] }, set: { values[participant.id] = $0 })
    }

    private func populateExistingScores() {
        guard let level = round.levels?.first(where: { $0.levelNumber == levelNumber }) else { return }
        for entry in level.entries ?? [] {
            if let participant = entry.participant {
                values[participant.id] = String(entry.score)
            }
        }
    }

    private func saveScores() {
        guard let parsedScores else { return }
        do {
            try GameRules.save(scores: parsedScores, for: levelNumber, in: round, context: context)
            dismiss()
        } catch {
            context.rollback()
            showingSaveError = true
        }
    }
}

struct GameplayScoreForm<Content: View>: View {
    let round: Int
    let hand: Int
    let isCorrection: Bool
    let canSave: Bool
    var canCancel = true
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

    var body: some View {
        let rounds = round.game?.sortedRounds ?? [round]
        GameplayScoresheet(currentRound: round.number, currentHand: currentHand, roundNumbers: rounds.map(\.number)) { number in
            rounds.first { $0.number == number }.map { GameplayScorecard(personal: $0) }
        }
    }
}
