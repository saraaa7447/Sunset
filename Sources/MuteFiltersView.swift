import SwiftUI

/// Dedicated window for the local mute list. The mode selector lives in Settings.
struct MuteFiltersView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var muteFilters = MuteFilterStore.shared

    @State private var muteKind: MuteFilterKind = .keyword
    @State private var muteValue = ""
    @State private var muteDuration: MuteDuration = .forever

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                addFilterSection

                if muteFilters.filters.isEmpty {
                    emptyState
                } else {
                    filtersList
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.contentBackground)
    }

    private var addFilterSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Picker("Type", selection: $muteKind) {
                    ForEach(MuteFilterKind.allCases) { kind in
                        Label(kind.title, systemImage: kind.symbolName)
                            .tag(kind)
                    }
                }
                .pickerStyle(.menu)
                .font(Theme.inter(13))

                Picker("Duration", selection: $muteDuration) {
                    ForEach(MuteDuration.allCases) { duration in
                        Text(duration.title).tag(duration)
                    }
                }
                .pickerStyle(.menu)
                .font(Theme.inter(13))

                Spacer(minLength: 0)
            }

            HStack(spacing: 10) {
                TextField(muteKind.placeholder, text: $muteValue)
                    .textFieldStyle(.roundedBorder)
                    .font(Theme.inter(12))
                    .onSubmit(addMute)

                Button {
                    addMute()
                } label: {
                    Label("Add", systemImage: "plus")
                        .font(Theme.inter(12, weight: .semibold))
                        .foregroundColor(Theme.accentForeground)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            Capsule(style: .continuous)
                                .fill(canAddMute ? Theme.accent : Theme.accent.opacity(0.35))
                        )
                }
                .buttonStyle(.plain)
                .disabled(!canAddMute)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Theme.textPrimary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Theme.chromeSeparator.opacity(0.8), lineWidth: 1)
        )
    }

    private var emptyState: some View {
        FeedEmptyState(
            symbol: "line.3.horizontal.decrease.circle",
            title: "No mute filters yet",
            message: "Add words, hashtags, accounts, domains or threads to keep them out of your timelines.",
            symbolSize: 28,
            symbolWeight: .light,
            symbolOpacity: 0.7,
            titleFont: Theme.inter(13, weight: .semibold),
            messageFont: Theme.inter(12),
            spacing: 10,
            horizontalPadding: 0,
            topPadding: 0,
            verticalPadding: 28
        )
    }

    private var filtersList: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Text("\(muteFilters.filters.count) filter\(muteFilters.filters.count == 1 ? "" : "s")")
                    .font(Theme.inter(11, weight: .semibold))
                    .foregroundColor(Theme.textSecondary)

                Spacer(minLength: 0)

                if muteFilters.filters.contains(where: { $0.isExpired }) {
                    Button("Remove Expired") {
                        muteFilters.removeExpired()
                        model.showToast("Expired mutes removed")
                    }
                    .buttonStyle(.plain)
                    .font(Theme.inter(11, weight: .semibold))
                    .foregroundColor(Theme.accent)
                }

                if muteFilters.hasActiveFilters {
                    Button("Clear All", role: .destructive) {
                        muteFilters.clear()
                        model.showToast("Mute filters cleared")
                    }
                    .buttonStyle(.plain)
                    .font(Theme.inter(11, weight: .semibold))
                    .foregroundColor(.red)
                }
            }

            VStack(spacing: 0) {
                ForEach(Array(muteFilters.filters.enumerated()), id: \.element.id) { index, filter in
                    muteFilterRow(filter)
                    if index < muteFilters.filters.count - 1 {
                        Divider()
                            .padding(.leading, 44)
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Theme.textPrimary.opacity(0.02))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Theme.chromeSeparator.opacity(0.8), lineWidth: 1)
            )
        }
    }

    private var canAddMute: Bool {
        !muteValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func addMute() {
        let value = muteValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        let added = muteFilters.add(
            kind: muteKind,
            value: value,
            expiresAt: muteDuration.expiration()
        )
        if added {
            muteValue = ""
            model.showToast("Mute added")
        }
    }

    private func muteFilterRow(_ filter: MuteFilter) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Theme.textPrimary.opacity(0.05))
                Image(systemName: filter.kind.symbolName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(Theme.textSecondary)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 2) {
                Text(filter.displayValue)
                    .font(Theme.inter(13, weight: .medium))
                    .foregroundColor(filter.isExpired ? Theme.textSecondary : Theme.textPrimary)
                    .lineLimit(1)

                Text(filter.kind.title)
                    .font(Theme.inter(11))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            Text(filter.expirationLabel)
                .font(Theme.inter(10, weight: .medium))
                .foregroundColor(filter.isExpired ? .orange : Theme.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(filter.isExpired ? Color.orange.opacity(0.12) : Theme.textPrimary.opacity(0.05))
                )
                .lineLimit(1)

            Button {
                muteFilters.remove(filter)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 15, weight: .regular))
                    .foregroundColor(Theme.textSecondary.opacity(0.7))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Remove mute")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}
