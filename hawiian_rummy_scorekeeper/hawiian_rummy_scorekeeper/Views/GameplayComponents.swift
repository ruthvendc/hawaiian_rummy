import SwiftUI

struct KeepScreenOnToggle: View {
    @EnvironmentObject private var gameNight: GameNightCoordinator

    var body: some View {
        Toggle(isOn: $gameNight.isEnabled) {
            HStack(spacing: 8) {
                Image(systemName: "display")
                    .foregroundStyle(Color.grammyPurple)
                    .accessibilityHidden(true)
                Text("Keep Screen On")
            }
            .font(.headline)
        }
        .accessibilityHint("Prevents your phone from locking while this game screen is open.")
        .padding()
        .background(Color.grammyLavender.opacity(0.45), in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct GameplayScreenAwake: ViewModifier {
    @EnvironmentObject private var gameNight: GameNightCoordinator
    @State private var screenID = UUID()
    @State private var isVisible = false
    let available: Bool

    func body(content: Content) -> some View {
        content
            .onAppear {
                isVisible = true
                gameNight.setGameplayVisible(available, id: screenID)
            }
            .onDisappear {
                isVisible = false
                gameNight.setGameplayVisible(false, id: screenID)
            }
            .onChange(of: available) { _, available in
                gameNight.setGameplayVisible(available && isVisible, id: screenID)
            }
    }
}

extension View {
    func keepsScreenOnDuringGameplay(available: Bool = true) -> some View {
        modifier(GameplayScreenAwake(available: available))
    }
}

struct EnterGameplayScoresButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Enter Scores", systemImage: "square.and.pencil")
                .foregroundStyle(Color.grammyPurple)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .tint(.grammyLavender)
        .controlSize(.large)
    }
}

struct GameplayStandingsCard: View {
    let title: String
    let detail: String
    let standings: [GameplayStanding]
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(detail).font(.caption).foregroundStyle(.primary.opacity(0.72))
            ForEach(standings) { standing in
                standingRow(standing)
            }
        }
        .labelStyle(StandingsLabelStyle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    static func currentRound(_ standings: [GameplayStanding]) -> Self {
        Self(title: "This Round", detail: "Round scores start at zero. Lower is better.", standings: standings)
    }

    @ViewBuilder
    static func overall(currentRoundNumber: Int, standings: @autoclosure () -> [GameplayStanding]) -> some View {
        if currentRoundNumber > 1 {
            Self(title: "Overall Standings", detail: "Lowest total across all rounds wins.", standings: standings())
                .id(OverallStandingsScrollTarget.card)
        }
    }

    private func standingRow(_ standing: GameplayStanding) -> some View {
        let name = Text("\(standing.rank). \(standing.name)")
        let total = Text(standing.total)
            .font(.title3.monospacedDigit().bold())
            .accessibilityLabel("\(standing.total) points")
        return Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    name
                    ViewThatFits(in: .horizontal) {
                        HStack {
                            total
                            if standing.rank == 1 { LeaderBadge() }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 4) {
                            total
                            if standing.rank == 1 { LeaderBadge() }
                        }
                    }
                }
            } else {
                HStack {
                    name
                    Spacer(minLength: 4)
                    if standing.rank == 1 { LeaderBadge() }
                    total
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private enum OverallStandingsScrollTarget: Hashable {
    case card
}

extension View {
    func revealingOverallStandings(afterAdvance request: Binding<Bool>, activeRound: Int?) -> some View {
        let shouldReveal = request.wrappedValue && activeRound == 2
        return ScrollViewReader { proxy in
            self.task(id: shouldReveal) {
                guard shouldReveal else { return }
                proxy.scrollTo(OverallStandingsScrollTarget.card, anchor: .top)
                request.wrappedValue = false
            }
        }
    }
}

private struct StandingsLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.imageScale(.medium)
            configuration.title
        }
    }
}
