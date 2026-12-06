import SwiftUI

struct GameplayScoresheet: View {
    let currentRound: Int
    let currentHand: Int?
    let roundNumbers: [Int]
    @Binding var selection: ScoresheetRoundSelection
    var editHand: ((ScoresheetHandTarget) -> Void)?
    let scorecard: (Int) -> GameplayScorecard?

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
                let round = displayedRound
                if editHand != nil && card.hands.contains(where: \.isRecorded) {
                    Text("Tap a recorded hand to edit its scores.")
                        .font(.caption)
                        .foregroundStyle(.primary.opacity(0.72))
                        .fixedSize(horizontal: false, vertical: true)
                }
                GameplayScoreMatrix(card: card, currentHand: round == currentRound ? currentHand : nil,
                                    roundNumber: round, editHand: editHand)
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
    var roundNumber: Int?
    var fillsAvailableWidth = false
    var editHand: ((ScoresheetHandTarget) -> Void)?
    @ScaledMetric(relativeTo: .subheadline) private var nameWidth = 92.0
    @ScaledMetric(relativeTo: .caption) private var handWidth = 76.0
    @ScaledMetric(relativeTo: .body) private var rowHeight = 36.0
    @ScaledMetric(relativeTo: .subheadline) private var headerHeight = 46.0
    @ScaledMetric(relativeTo: .body) private var currentRowHeight = 42.0
    @ScaledMetric(relativeTo: .caption) private var pencilSize = 18.0

    private var handColumnWidth: CGFloat { min(handWidth, 160) }
    private var nameColumnWidth: CGFloat { min(nameWidth, 180) }
    private var totalHeight: CGFloat { max(36, rowHeight) }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if fillsAvailableWidth && card.columns.count == 2 {
                HStack(spacing: 0) {
                    handColumn
                    playerColumns(expanded: true)
                }
                .frame(minWidth: handColumnWidth + 2 * (nameColumnWidth + 16))
            }
            HStack(spacing: 0) {
                handColumn
                playerColumns()
            }
            .fixedSize(horizontal: true, vertical: false)
            HStack(spacing: 0) {
                handColumn
                ScrollView(.horizontal) {
                    playerColumns()
                }
                .scrollIndicators(.visible)
            }
        }
        .background(Color.grammySurface)
        .clipShape(.rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary).allowsHitTesting(false) }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var handColumn: some View {
        VStack(spacing: 0) {
            handCell(height: headerHeight) { Text("Hand").font(.subheadline.bold()) }
                .background(bandColor)
                .accessibilityAddTraits(.isHeader)
            ForEach(card.hands) { hand in
                handNumberCell(hand)
                    .background(hand.number == currentHand ? currentColor : .clear)
            }
            handCell(height: totalHeight) { Text("Total").font(.subheadline.bold()) }
                .background(bandColor)
        }
    }

    private func handNumberCell(_ hand: GameplayScorecard.Hand) -> some View {
        let label = handCell(height: height(for: hand)) {
            VStack(spacing: 1) {
                Text(hand.number, format: .number).font(.subheadline.monospacedDigit().weight(.semibold))
                if hand.number == currentHand {
                    Text("Current").font(.caption2.weight(.semibold))
                }
            }
            .foregroundStyle(hand.number == currentHand ? Color.grammyPurple : Color.primary)
        }
        return Group {
            if let target = target(for: hand), let editHand {
                Button { editHand(target) } label: {
                    label
                        .overlay(alignment: .trailing) {
                            Image(systemName: "pencil")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.grammyPurple)
                                .frame(width: pencilSize, height: pencilSize)
                                .background(Color.grammyLavender, in: Circle())
                                .padding(.trailing, 4)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit scores for round \(target.round), hand \(target.hand)")
            } else {
                label
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(hand.number == currentHand ? "Hand \(hand.number), current hand" : "Hand \(hand.number)")
            }
        }
    }

    private func playerColumns(expanded: Bool = false) -> some View {
        Grid(horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(card.columns) { column in
                    cell(height: headerHeight) {
                        Text(column.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .frame(minWidth: nameColumnWidth, maxWidth: expanded ? .infinity : nameColumnWidth)
                            .accessibilityLabel(column.name)
                    }
                }
            }
            .background(bandColor)
            .accessibilityAddTraits(.isHeader)

            ForEach(card.hands) { hand in
                let target = target(for: hand)
                GridRow {
                    ForEach(card.columns) { column in
                        let score = hand.scores[column.id]
                        cell(height: height(for: hand)) {
                            Text(score.map(String.init) ?? "—")
                                .font(.body.monospacedDigit())
                                .foregroundStyle(.primary.opacity(score == nil ? 0.62 : 1))
                                .accessibilityLabel(scoreLabel(name: column.name, hand: hand.number))
                                .accessibilityValue(score.map(String.init) ?? "Unplayed")
                        }
                        .contentShape(Rectangle())
                        .gesture(TapGesture().onEnded {
                            if let target { editHand?(target) }
                        }, isEnabled: target != nil)
                    }
                }
                .background(hand.number == currentHand ? currentColor : .clear)
            }

            GridRow {
                ForEach(card.columns) { column in
                    cell(height: totalHeight) {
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
            .background(bandColor)
        }
    }

    private var bandColor: Color { Color.grammyLavender.opacity(0.65) }
    private var currentColor: Color { Color.grammyLavender.opacity(0.55) }

    private func height(for hand: GameplayScorecard.Hand) -> CGFloat {
        let height = hand.number == currentHand ? currentRowHeight : rowHeight
        return hand.isRecorded && editHand != nil ? max(44, height) : height
    }

    private func target(for hand: GameplayScorecard.Hand) -> ScoresheetHandTarget? {
        guard editHand != nil, hand.isRecorded, let roundNumber else { return nil }
        return ScoresheetHandTarget(round: roundNumber, hand: hand.number)
    }

    private func scoreLabel(name: String, hand: Int) -> String {
        if let roundNumber { return "Round \(roundNumber), hand \(hand), \(name)" }
        return "Hand \(hand), \(name)"
    }

    private var crown: some View {
        Image(systemName: "crown.fill")
            .font(.caption)
            .foregroundStyle(Color.grammyPurple)
            .accessibilityHidden(true)
    }

    private func handCell<Content: View>(height: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        content()
            .fixedSize()
            .frame(width: handColumnWidth, height: height)
            .modifier(ScoreGridDividers())
    }

    private func cell<Content: View>(height: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        content()
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .modifier(ScoreGridDividers())
    }
}

private struct ScoreGridDividers: ViewModifier {
    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) { Rectangle().fill(.quaternary).frame(height: 0.5) }
            .overlay(alignment: .trailing) { Rectangle().fill(.quaternary).frame(width: 0.5) }
    }
}
