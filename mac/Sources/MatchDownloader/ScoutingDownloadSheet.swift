import SwiftUI
import MatchCore

struct ScoutingDownloadSheet: View {
    let plan: ScoutingPlan
    let matches: [ScoutingDiscoveredMatch]
    let snapshot: ScoutingDiscoverySnapshot?
    @Bindable var scouting: ScoutingStore
    @Bindable var library: LibraryStore
    let openDownloads: (String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage("download.mode") private var mode = "fixed"
    @AppStorage("download.duration") private var duration = DownloadDefaults.duration
    @AppStorage("download.before") private var before = DownloadDefaults.before
    @AppStorage("download.tail") private var tail = DownloadDefaults.tail
    @AppStorage("download.window") private var window = DownloadDefaults.window
    @AppStorage("download.offset") private var offset = 0.0
    @AppStorage("download.startAdjust") private var startAdjust = 0.0
    @AppStorage("download.endAdjust") private var endAdjust = 0.0

    @State private var submitting = false
    @State private var error: String?
    @State private var batchResult: ScoutingQueueBatchResult?

    private var preflight: ScoutingQueuePreflight {
        ScoutingQueueCoordinator.preflight(matches: matches, clips: library.clips, plan: plan)
    }

    private var inLibrarySKUs: Set<String> {
        Set((snapshot?.events ?? []).filter(\.inLibrary).map { $0.sku.uppercased() })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(batchResult == nil ? "Review & Download Matches" : "Download Queue Result")
                    .font(.title2.weight(.semibold))
                let p = preflight
                if let result = batchResult {
                    Text(resultSummary(result))
                        .font(.callout)
                        .foregroundStyle(result.hasFailures ? .orange : .secondary)
                } else {
                    Text("\(Format.plural(p.eligibleMatches.count, "ready clip", "ready clips")) across \(Format.plural(p.eligibleGroups.count, "event", "events")) · \(Format.plural(p.uniqueOpponents.count, "opponent", "opponents")) covered · ~\(Int(p.estimatedMinutes)) min viewing")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if let result = batchResult {
                resultView(result)
            } else {
                preflightView(preflight)
            }

            if let error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            footerButtons
        }
        .padding()
        .frame(width: 580)
        .frame(minHeight: 420, maxHeight: 680)
    }

    @ViewBuilder
    private func preflightView(_ p: ScoutingQueuePreflight) -> some View {
        Form {
            if !p.eligibleGroups.isEmpty {
                Section("Ready to Queue (\(p.eligibleMatches.count))") {
                    ForEach(p.eligibleGroups) { group in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(group.eventName).fontWeight(.semibold).lineLimit(1).truncationMode(.tail)
                                Spacer(minLength: 8)
                                Text(inLibrarySKUs.contains(group.sku) ? "On This Mac" : "Outside library")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                            }
                            Text("\(group.sku) · \(group.matches.map { Labels.show($0.label) }.joined(separator: ", "))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            if !p.alreadyInDownloads.isEmpty {
                Section("Already in Downloads (\(p.alreadyInDownloads.count))") {
                    ForEach(p.alreadyInDownloads) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(Labels.show(item.match.label)) · \(item.match.eventName)")
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Text("Status: \(Labels.status(item.clip.status))\(item.clip.status == "failed" ? " — retry from Downloads" : "")")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Button("Show in Downloads") {
                                dismiss()
                                openDownloads(item.clip.id)
                            }
                            .controlSize(.small)
                            .fixedSize()
                        }
                    }
                }
            }

            if !p.ineligible.isEmpty {
                Section("Skipped — Not Ready (\(p.ineligible.count))") {
                    ForEach(p.ineligible) { m in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(Labels.show(m.label)) · \(m.eventName)")
                            Text(m.readinessReason ?? m.readinessState?.label ?? "No usable video position")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if mode == "dynamic", !p.eligibleMatches.isEmpty, p.eligibleMatches.allSatisfy({ match in
                let timing = match.timing?.lowercased() ?? ""
                return timing.contains("calibration") || timing.contains("broadcast start")
            }) {
                Text("These matches have calibrated or broadcast-start timing. Quick Download can save them without analyzing a wider video window.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("Use Quick Download") { mode = "fixed" }
            }
            DownloadOptions()
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func resultView(_ result: ScoutingQueueBatchResult) -> some View {
        Form {
            if !result.acceptedMatchIDs.isEmpty {
                Section("Queued for Download (\(result.addedClipIDs.count))") {
                    Text("\(Format.plural(result.addedClipIDs.count, "clip", "clips")) queued with current download settings.")
                        .font(.callout)
                }
            }

            if !result.skippedMatchIDs.isEmpty {
                Section("Already in Downloads (\(result.skippedMatchIDs.count))") {
                    Text("\(Format.plural(result.skippedMatchIDs.count, "duplicate match", "duplicate matches")) were already active or saved in Downloads and left untouched.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if !result.rejected.isEmpty {
                Section("Needs Attention (\(result.rejected.count))") {
                    ForEach(result.rejected) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(Labels.show(item.label)) (\(item.id))")
                                .fontWeight(.medium)
                            Text(item.reason)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var footerButtons: some View {
        HStack {
            if submitting { ProgressView().controlSize(.small) }
            Spacer()
            if let result = batchResult {
                if !result.retryableMatchIDs.isEmpty {
                    Button("Retry Failed") {
                        let retryList = matches.filter { result.retryableMatchIDs.contains($0.id) }
                        submitMatches(retryList)
                    }
                    .disabled(submitting)
                }
                if !result.addedClipIDs.isEmpty || !preflight.alreadyInDownloads.isEmpty {
                    Button("Show in Downloads") {
                        let targetID = result.firstAddedClipID ?? preflight.alreadyInDownloads.first?.clip.id
                        dismiss()
                        openDownloads(targetID)
                    }
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Queue \(Format.plural(preflight.eligibleMatches.count, "Clip", "Clips"))") {
                    submitMatches(matches)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(submitting || preflight.eligibleGroups.isEmpty)
            }
        }
    }

    private func resultSummary(_ result: ScoutingQueueBatchResult) -> String {
        var parts = ["\(Format.plural(result.addedClipIDs.count, "clip", "clips")) added"]
        if !result.skippedMatchIDs.isEmpty {
            parts.append("\(result.skippedMatchIDs.count) already in Downloads")
        }
        if !result.rejected.isEmpty {
            parts.append("\(result.rejected.count) could not be queued")
        }
        return parts.joined(separator: " · ")
    }

    private func submitMatches(_ targetMatches: [ScoutingDiscoveredMatch]) {
        guard !submitting else { return }
        guard let client = scouting.client ?? library.client else {
            error = "Connect to Match Downloader’s engine before queueing matches."
            return
        }
        let prep = ScoutingQueueCoordinator.preflight(matches: targetMatches, clips: library.clips, plan: plan)
        guard !prep.eligibleGroups.isEmpty else {
            error = "No ready matches remain to queue."
            return
        }
        submitting = true
        error = nil
        let options = ScoutingQueueOptions(
            mode: mode,
            duration: duration,
            before: before,
            tail: tail,
            window: window,
            offset: offset,
            startAdjust: startAdjust,
            endAdjust: endAdjust
        )
        Task {
            defer { submitting = false }
            let result = await ScoutingQueueCoordinator.submit(
                planID: plan.id,
                groups: prep.eligibleGroups,
                options: options
            ) { req in
                try await client.scoutingQueue(req)
            }
            let queued = Set(result.acceptedMatchIDs.union(result.skippedMatchIDs).map { $0.uppercased() })
            ScoutingWatchProgress.append(targetMatches.map(\.id).filter { queued.contains($0.uppercased()) }, planID: plan.id)
            try? await library.refresh()
            if !result.addedClipIDs.isEmpty {
                await DownloadNotifications.askIfNeeded()
            }
            if result.hasFailures {
                batchResult = result
            } else {
                library.message = "\(result.addedClipIDs.count) added to Downloads; \(result.skippedMatchIDs.count) already there."
                batchResult = result
            }
        }
    }
}
