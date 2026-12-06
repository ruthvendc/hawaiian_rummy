import SwiftUI

struct GameplayScoresheet: View {
    let currentRound: Int
    let currentHand: Int?
    let roundNumbers: [Int]
    let scorecard: (Int) -> GameplayScorecard?
    @State private var selection = ScoresheetRoundSelection()

    private var displayedRound: Int {
        selection.displayedRound(current: currentRound, available: roundNumbers)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    heading.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 8)
                    roundLabel.fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 4) {
                    heading
                    roundLabel
                }
            }
            if let card = scorecard(displayedRound), !card.columns.isEmpty {
                GameplayScoreMatrix(card: card, currentHand: displayedRound == currentRound ? currentHand : nil)
            } else {
                Text("No players to display.").foregroundStyle(.secondary)
            }
        }
    }

    private var heading: some View {
        Text("Round Scoresheet")
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
    }

    private var roundLabel: some View {
        Group {
            if roundNumbers.count > 1 {
                Menu {
                    Picker("Scoresheet round", selection: Binding(
                        get: { displayedRound },
                        set: { selection.select($0, current: currentRound) }
                    )) {
                        ForEach(roundNumbers, id: \.self) { round in
                            Text(roundTitle(round)).tag(round)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(roundTitle(displayedRound))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption.weight(.semibold))
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44)
                }
                .accessibilityLabel("Scoresheet round")
                .accessibilityValue(roundTitle(displayedRound))
                .accessibilityHint("Changes which round is shown in the scoresheet.")
            } else {
                Text("Round \(displayedRound)").font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    private func roundTitle(_ number: Int) -> String {
        number == currentRound ? "Round \(number) · Current" : "Round \(number) · Previous"
    }
}

struct GameplayScoreMatrix: View {
    let card: GameplayScorecard
    var currentHand: Int?
    @ScaledMetric(relativeTo: .subheadline) private var nameWidth = 92.0
    @ScaledMetric(relativeTo: .caption) private var handWidth = 54.0
    @ScaledMetric(relativeTo: .body) private var rowHeight = 36.0
    @ScaledMetric(relativeTo: .body) private var headerHeight = 44.0
    @ScaledMetric(relativeTo: .body) private var currentRowHeight = 42.0

    var body: some View {
        ScrollView(.horizontal) {
            Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    cell(height: headerHeight) { Text("Hand").font(.subheadline.bold()) }
                    ForEach(card.columns) { column in
                        cell(height: headerHeight) {
                            Text(column.name)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                                .frame(width: min(nameWidth, 180))
                                .accessibilityLabel(column.name)
                        }
                    }
                }
                .background(Color.grammyLavender.opacity(0.65))
                .accessibilityAddTraits(.isHeader)

                ForEach(card.hands) { hand in
                    let height = hand.number == currentHand ? currentRowHeight : rowHeight
                    GridRow {
                        cell(height: height) {
                            VStack(spacing: 1) {
                                Text(hand.number, format: .number).font(.subheadline.monospacedDigit().weight(.semibold))
                                if hand.number == currentHand {
                                    Text("Current").font(.caption2.weight(.semibold))
                                }
                            }
                            .frame(minWidth: min(handWidth, 110))
                            .foregroundStyle(hand.number == currentHand ? Color.grammyPurple : Color.primary)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(hand.number == currentHand ? "Hand \(hand.number), current hand" : "Hand \(hand.number)")
                        }
                        ForEach(card.columns) { column in
                            let score = hand.scores[column.id]
                            cell(height: height) {
                                Text(score.map(String.init) ?? "—")
                                    .font(.body.monospacedDigit())
                                    .foregroundStyle(.primary.opacity(score == nil ? 0.62 : 1))
                                    .accessibilityLabel("Hand \(hand.number), \(column.name)")
                                    .accessibilityValue(score.map(String.init) ?? "Unplayed")
                            }
                        }
                    }
                    .background(hand.number == currentHand ? Color.grammyLavender.opacity(0.55) : .clear)
                }

                GridRow {
                    cell(height: rowHeight) { Text("Total").font(.subheadline.bold()) }
                    ForEach(card.columns) { column in
                        cell(height: rowHeight) {
                            HStack(spacing: 4) {
                                if column.isLeader {
                                    crown
                                }
                                Text(column.total).font(.body.monospacedDigit().bold())
                                if column.isLeader {
                                    crown.hidden()
                                }
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(column.name), round total")
                            .accessibilityValue(column.isLeader ? "\(column.total), leader" : column.total)
                        }
                    }
                }
                .background(Color.grammyLavender.opacity(0.65))
            }
            .background(Color.grammySurface)
            .clipShape(.rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary) }
        }
        .scrollIndicators(.visible)
    }

    private var crown: some View {
        Image(systemName: "crown.fill")
            .font(.caption)
            .foregroundStyle(Color.grammyPurple)
            .accessibilityHidden(true)
    }

    private func cell<Content: View>(height: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        content()
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(minHeight: height)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) { Rectangle().fill(.quaternary).frame(height: 0.5) }
            .overlay(alignment: .trailing) { Rectangle().fill(.quaternary).frame(width: 0.5) }
    }
}
