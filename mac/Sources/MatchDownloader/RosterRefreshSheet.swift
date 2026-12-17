import SwiftUI
import MatchCore

struct RosterRefreshSheet: View {
    let plan: ScoutingPlan
    @Bindable var scouting: ScoutingStore

    @Environment(\.dismiss) private var dismiss
    @State private var loading = true
    @State private var applying = false
    @State private var diff: RosterRefreshDiff?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Refresh Roster").font(.title2.weight(.bold))
                Text(plan.targetEvent?.name ?? plan.name)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if loading {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Checking the official roster for \(plan.targetEvent?.sku ?? plan.name)…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 160, alignment: .center)
            } else if let error {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Couldn’t Refresh Roster", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline)
                        .foregroundStyle(.orange)
                    Text(error).textSelection(.enabled)
                    Text("Your current roster (\(Format.plural(plan.teams.count, "team", "teams"))) and stars have not been changed.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .softCard(radius: 10)
            } else if let diff {
                HStack(spacing: 12) {
                    Label("+\(diff.added.count) added", systemImage: "plus.circle.fill")
                        .foregroundStyle(diff.added.isEmpty ? Color.secondary : Color.green)
                    Label("-\(diff.removed.count) removed", systemImage: "minus.circle.fill")
                        .foregroundStyle(diff.removed.isEmpty ? Color.secondary : Color.orange)
                    Label("\(diff.unchanged.count) unchanged", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .softCapsule()

                if !diff.hasChanges {
                    ContentUnavailableView(
                        "Roster Up to Date",
                        systemImage: "checkmark.circle",
                        description: Text("All \(Format.plural(diff.unchanged.count, "team", "teams")) match the official event registration.")
                    )
                    .frame(maxWidth: .infinity, minHeight: 150)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            if !diff.added.isEmpty {
                                section("Added Teams (\(diff.added.count))", teams: diff.added, badge: "New")
                            }
                            if !diff.removed.isEmpty {
                                section("Removed Teams (\(diff.removed.count))", teams: diff.removed, badge: "Removed")
                            }
                        }
                        .padding(10)
                    }
                    .frame(minHeight: 160, maxHeight: 280)
                    .softCard(radius: 10)
                }

                Text("Stars for unchanged teams, My Team, viewing budget, and match selections stay intact.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack {
                if applying { ProgressView().controlSize(.small) }
                Spacer()
                if error != nil {
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Try Again") { Task { await loadDiff() } }
                        .keyboardShortcut(.defaultAction)
                } else if let diff, diff.hasChanges {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Apply Update") { apply(diff) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(applying)
                } else {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 560)
        .task { await loadDiff() }
    }

    @ViewBuilder
    private func section(_ title: String, teams: [ScoutingTeam], badge: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            ForEach(teams) { team in
                HStack(spacing: 8) {
                    Text(team.number).fontWeight(.semibold).monospacedDigit().frame(width: 82, alignment: .leading)
                    Text([team.name, team.organization].compactMap { $0 }.joined(separator: " · "))
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    if badge == "Removed" && plan.isStarred(team.number) {
                        Label("Starred", systemImage: "star.fill")
                            .font(.caption)
                            .foregroundStyle(.yellow)
                    }
                    Text(badge)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func loadDiff() async {
        loading = true
        error = nil
        do {
            diff = try await scouting.previewRosterRefresh(for: plan)
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    private func apply(_ diff: RosterRefreshDiff) {
        applying = true
        Task {
            defer { applying = false }
            if await scouting.applyRosterRefresh(diff, to: plan) != nil {
                dismiss()
            } else {
                error = scouting.error ?? "Couldn’t update this scouting plan."
            }
        }
    }
}
