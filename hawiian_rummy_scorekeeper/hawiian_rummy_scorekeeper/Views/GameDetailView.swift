import SwiftUI
import SwiftData

struct GameDetailView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.personalDeletionTargets) private var deletionTargets
    @State private var scoreTarget: PersonalScoreTarget?
    @State private var revealOverallStandings = false
    @State private var showEndConfirmation = false
    @State private var showingRename = false
    @State private var renamedTitle = ""
    @State private var showingSaveError = false
    let game: Game

    /// The latest round remains the active dashboard until the family starts another
    /// round or ends the game. A completed round therefore still needs its decision UI.
    private var currentRound: GameRound? { game.sortedRounds.last }

    var body: some View {
        if game.isDeleted || deletionTargets.games.contains(game.id) {
            ContentUnavailableView("Game Deleted", systemImage: "trash")
        } else {
            gameContent
        }
    }

    private var gameContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                KeepScreenOnToggle()
                if game.isComplete {
                    GameFinalView(game: game) { scoreTarget = $0 }
                } else if let round = currentRound {
                    activeContent(round)
                }
            }
            .padding()
        }
        .revealingOverallStandings(afterAdvance: $revealOverallStandings, activeRound: currentRound?.number)
        .background(Color.softPurpleBackground)
        .keepsScreenOnDuringGameplay()
        .toolbarBackground(Color.softPurpleBackground, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .navigationTitle(game.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Rename") {
                    renamedTitle = game.title
                    showingRename = true
                }
            }
        }
        .sheet(item: $scoreTarget) { target in
            ScoreEntryView(target: target)
        }
        .gameRenameAlert(isPresented: $showingRename, title: $renamedTitle) { title in
            game.title = title
            saveChanges()
        }
        .confirmationDialog("End this game?", isPresented: $showEndConfirmation, titleVisibility: .visible) {
            Button("End Game", role: .destructive) {
                game.completedAt = .now
                saveChanges()
            }
        } message: { Text("Saved scores, including any hands entered in the current round, will count in the final standings.") }
        .alert("Couldn't save game", isPresented: $showingSaveError) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Your last change wasn't saved. Please try again.")
        }
    }

    @ViewBuilder private func activeContent(_ round: GameRound) -> some View {
        if round.isComplete {
            RoundCompletionView(game: game, round: round,
                                editHand: { scoreTarget = $0 },
                                onAdvance: { revealOverallStandings = $0.number == 2 },
                                endGame: { showEndConfirmation = true })
        } else {
            let nextLevel = (round.levels?.count ?? 0) + 1
            let definition = LevelDefinition.definition(for: nextLevel)
            LevelMissionCard(roundNumber: round.number, handNumber: nextLevel, definition: definition)
            if nextLevel == LevelDefinition.all.last?.number {
                Text("“This separates the wheat from the chaff”")
                    .font(.headline.italic()).padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.warmGold.opacity(0.2), in: RoundedRectangle(cornerRadius: 14))
            }
            EnterGameplayScoresButton {
                let target = PersonalScoreTarget(round: round, hand: nextLevel, purpose: .enter)
                if target.isAvailable { scoreTarget = target }
            }
            GameplayStandingsCard.currentRound(GameplayStanding.personalRound(round))
            PersonalGameplayScoresheet(round: round, currentHand: nextLevel) { scoreTarget = $0 }
            GameplayStandingsCard.overall(currentRoundNumber: round.number, standings: GameplayStanding.personalOverall(game))
            Button("End Game", role: .destructive) { showEndConfirmation = true }
                .frame(maxWidth: .infinity)
                .buttonStyle(.bordered)
                .padding(.top, 20)
        }
    }

    private func saveChanges() {
        do {
            try context.save()
        } catch {
            context.rollback()
            showingSaveError = true
        }
    }
}

extension View {
    func gameRenameAlert(isPresented: Binding<Bool>, title: Binding<String>, save: @escaping (String) -> Void) -> some View {
        alert("Rename Game", isPresented: isPresented) {
            TextField("Game name", text: title)
            Button("Cancel", role: .cancel) { }
            Button("Save") {
                if let name = Game.normalizedTitle(title.wrappedValue) { save(name) }
            }
            .disabled(Game.normalizedTitle(title.wrappedValue) == nil)
        }
    }
}

struct LevelMissionCard: View {
    let roundNumber: Int
    let handNumber: Int
    let definition: LevelDefinition
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 14) {
            HStack {
                Text("ROUND \(roundNumber) · HAND \(handNumber)")
                    .font(.caption.weight(.bold))
                    .tracking(0.8)
                    .foregroundStyle(Color.grammyPurple)
                Spacer()
                Image(systemName: "suit.spade.fill")
                    .foregroundStyle(Color.grammyPurple.opacity(0.7))
                    .accessibilityHidden(true)
            }
            if !compact {
                Divider().overlay(Color.grammyPurple.opacity(0.25))
                Text("Objective")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary.opacity(0.72))
            }
            Text(definition.goal)
                .font(compact ? .headline : .title.bold())
                .foregroundStyle(.primary)
            Label("\(definition.cards) Cards", systemImage: "rectangle.on.rectangle")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.grammyPurple)
                .padding(.horizontal, compact ? 0 : 12)
                .padding(.vertical, compact ? 0 : 7)
                .background(Color.grammyLavender.opacity(compact ? 0 : 0.65), in: Capsule())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(compact ? 12 : 18)
        .background(Color.grammySurface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.grammyPurple.opacity(0.28), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Round \(roundNumber), hand \(handNumber). Objective: \(definition.goal). \(definition.cards) cards.")
    }
}

private struct RoundCompletionView: View {
    @Environment(\.modelContext) private var context
    @State private var showingSaveError = false
    let game: Game
    let round: GameRound
    let editHand: (PersonalScoreTarget) -> Void
    let onAdvance: (GameRound) -> Void
    let endGame: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Round \(round.number) complete!").font(.title.bold())
            Text("The round is in the books. Would you like to keep playing?").foregroundStyle(.secondary)
            Button {
                let next = GameRules.createRound(in: game)
                do {
                    try context.save()
                    onAdvance(next)
                } catch {
                    context.rollback()
                    showingSaveError = true
                }
            } label: {
                Label("Play Another Round", systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .disabled(round.orderedParticipants.isEmpty)
            GameplayStandingsCard.currentRound(GameplayStanding.personalRound(round))
            PersonalGameplayScoresheet(round: round, currentHand: nil, editHand: editHand)
            GameplayStandingsCard.overall(currentRoundNumber: round.number, standings: GameplayStanding.personalOverall(game))
            Button("End Game", role: .destructive, action: endGame)
                .frame(maxWidth: .infinity).buttonStyle(.bordered)
        }
        .alert("Couldn't start another round", isPresented: $showingSaveError) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("The new round wasn't saved. Please try again.")
        }
    }
}
