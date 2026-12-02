import SwiftUI
import AppKit
import MatchCore

struct ScoutingSwapSheet: View {
    let pick: ScoutingSuggestedMatch
    let plan: ScoutingPlan
    let snapshot: ScoutingDiscoverySnapshot?
    let clips: [Clip]
    let currentPicks: [ScoutingSuggestedMatch]
    let previewPort: Int?
    let onSwap: (_ newMatchID: String) async -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var busy = false

    private var alternatives: [ScoutingDiscoveredMatch] {
        ScoutingRecommender.alternatives(
            for: pick.id,
            plan: plan,
            snapshot: snapshot,
            clips: clips,
            currentPicks: currentPicks
        )
    }

    private var targetOpponents: Set<String> {
        Set(pick.match.opponentTeams.map { $0.uppercased() })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Swap Suggested Match")
                    .font(.title2.weight(.semibold))
                Text("Current: \(Labels.show(pick.match.label)) at \(pick.match.eventName) · Opponents: \(pick.match.opponentTeams.joined(separator: ", "))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if alternatives.isEmpty {
                ContentUnavailableView(
                    "No Other Ready Matches Available",
                    systemImage: "arrow.triangle.2.circlepath",
                    description: Text("No other unpicked ready-to-preview matches cover these opponent teams yet.")
                )
                .frame(minHeight: 200)
            } else {
                List(alternatives) { alt in
                    let overlap = alt.opponentTeams.filter { targetOpponents.contains($0.uppercased()) }
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(Labels.show(alt.label)).fontWeight(.semibold).fixedSize()
                                Text("· \(alt.eventName)").lineLimit(1).truncationMode(.tail)
                            }
                            HStack(spacing: 8) {
                                Text("Covers: \(alt.opponentTeams.joined(separator: ", "))")
                                    .font(.callout)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                if !overlap.isEmpty {
                                    Text("(\(Format.plural(overlap.count, "overlap", "overlaps")))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize()
                                }
                                if let timing = alt.timing, !timing.isEmpty {
                                    Text("· \(timing)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        Spacer(minLength: 8)
                        if previewPort != nil, let url = alt.url {
                            Button("Preview") {
                                togglePreview(alt, url: url)
                            }
                            .controlSize(.small)
                            .fixedSize()
                        }
                        Button("Use This Match") {
                            busy = true
                            Task {
                                defer { busy = false }
                                await onSwap(alt.id)
                                dismiss()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .fixedSize()
                        .disabled(busy)
                    }
                    .padding(.vertical, 4)
                }
                .frame(minHeight: 240, maxHeight: 380)
            }

            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding()
        .frame(width: 640)
    }

    private func togglePreview(_ match: ScoutingDiscoveredMatch, url: String) {
        guard let port = previewPort else { return }
        let item = PreviewItem(
            title: "\(Labels.show(match.label)), \(match.eventName)",
            url: url,
            target: max(0, match.timestamp ?? 0),
            port: port
        )
        if PreviewWindows.shared.open.contains(item.id) {
            dismissWindow(value: item)
        } else {
            openWindow(value: item)
        }
    }
}
