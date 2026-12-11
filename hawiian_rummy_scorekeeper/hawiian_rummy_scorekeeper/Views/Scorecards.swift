import SwiftUI

private struct RoundResultsView: View {
    let round: GameRound
    let editHand: (PersonalScoreTarget) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Round \(round.number) Winner").font(.headline)
            ForEach(GameRules.standings(for: round)) { standing in
                HStack {
                    Text("\(standing.rank). \(standing.participant.displayName)")
                    Spacer()
                    if standing.isLeader { LeaderBadge() }
                    Text(String(standing.total)).monospacedDigit().bold()
                }
            }
        }
        .padding().background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
        VStack(alignment: .leading, spacing: 10) {
            Text("Hand-by-Hand Scores")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            GameplayScoreMatrix(card: GameplayScorecard(personal: round), roundNumber: round.number,
                                fillsAvailableWidth: true) { hand in
                let target = PersonalScoreTarget(round: round, hand: hand.hand, purpose: .completedCorrection)
                if target.isAvailable { editHand(target) }
            }
        }
        .padding().background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}

struct OverallStandingsView: View {
    let game: Game
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            Text("All rounds played so far · lowest total leads")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(GameRules.gameStandings(for: game), id: \.0.id) { player, total, rank in
                HStack {
                    Text("\(rank). \(player.name)")
                    Spacer()
                    if rank == 1 { LeaderBadge() }
                    Text(String(total)).monospacedDigit().bold()
                }
            }
        }
        .padding().background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}

struct GameFinalView: View {
    let game: Game
    let editHand: (PersonalScoreTarget) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Game Complete").font(.largeTitle.bold())
            let standings = GameRules.gameStandings(for: game)
            if !standings.isEmpty {
                Text(standings.filter { $0.2 == 1 }.map { $0.0.name }.joined(separator: " & ") + " won!")
                    .font(.title2.bold()).foregroundStyle(Color.grammyPurple)
                Text("Lowest total score across \(game.rounds?.count ?? 0) rounds").foregroundStyle(.secondary)
            }
            OverallStandingsView(game: game, title: "Final Standings")
            Rectangle()
                .fill(Color.grammyPurple.opacity(0.35))
                .frame(height: 1)
                .padding(.vertical, 8)
            Text("Round-by-Round Results")
                .font(.title3.bold())
            ForEach(game.sortedRounds) { round in
                RoundResultsView(round: round, editHand: editHand)
            }
        }
    }
}
