import SwiftUI

struct SkeetPollView: View {
    let skeet: Skeet

    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var live: LiveDataController

    @State private var isVoting = false

    private var current: Skeet {
        store.skeet(withID: skeet.id) ?? skeet
    }

    private var poll: SkeetPollInfo? {
        current.poll
    }

    var body: some View {
        if let poll {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(poll.choices) { choice in
                    choiceButton(choice, poll: poll)
                }

                HStack(spacing: 6) {
                    Text("\(formatCount(poll.totalVotes)) votes")
                    Text("·")
                    Text(poll.hasEnded ? "Final results" : closesText(poll))
                }
                .font(Theme.inter(12))
                .foregroundColor(Theme.textSecondary)
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Theme.textPrimary.opacity(0.025))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Theme.chromeSeparator, lineWidth: 1)
            )
            .frame(maxWidth: .infinity)
        }
    }

    private func choiceButton(
        _ choice: SkeetPollChoice,
        poll: SkeetPollInfo
    ) -> some View {
        let percentage = poll.percentage(for: choice)
        let isSelected = poll.isSelected(choice)
        let isDisabled = poll.hasEnded || poll.selectedChoice != nil || isVoting

        return Button {
            guard !isDisabled else { return }
            isVoting = true
            Task { @MainActor in
                _ = await live.votePoll(skeet: current, choice: choice)
                isVoting = false
            }
        } label: {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Theme.textPrimary.opacity(0.055))

                GeometryReader { geometry in
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            isSelected
                                ? Theme.accent.opacity(0.22)
                                : Theme.accent.opacity(0.12)
                        )
                        .frame(width: geometry.size.width * percentage)
                }

                HStack(spacing: 6) {
                    Text(choice.label)
                        .font(Theme.inter(13, weight: isSelected ? .semibold : .regular))
                        .foregroundColor(Theme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    Spacer(minLength: 8)

                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(Theme.accent)
                    }

                    Text("\(Int((percentage * 100).rounded()))%")
                        .font(Theme.inter(12, weight: .semibold))
                        .foregroundColor(Theme.textSecondary)
                        .monospacedDigit()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .frame(minHeight: 38)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled && !isSelected ? 0.86 : 1)
        .help(
            poll.selectedChoice == nil && !poll.hasEnded
                ? "Vote for \(choice.label)"
                : "\(Int((percentage * 100).rounded())) percent"
        )
        .accessibilityLabel(
            "\(choice.label), \(Int((percentage * 100).rounded())) percent"
        )
    }

    private func closesText(_ poll: SkeetPollInfo) -> String {
        guard let endDate = poll.endDate else { return "Voting open" }
        let seconds = endDate.timeIntervalSinceNow
        guard seconds > 0 else { return "Voting closed" }

        if seconds < 3_600 {
            let minutes = max(1, Int(seconds / 60))
            return "\(minutes) min left"
        }
        if seconds < 86_400 {
            let hours = max(1, Int(seconds / 3_600))
            return "\(hours) hr left"
        }
        let days = max(1, Int(seconds / 86_400))
        return "\(days) day\(days == 1 ? "" : "s") left"
    }
}
