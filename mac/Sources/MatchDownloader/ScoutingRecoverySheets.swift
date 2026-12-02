import SwiftUI
import AppKit
import MatchCore

struct ScoutingRecordingSheet: View {
    let event: ScoutingDiscoveredEvent
    let initialURL: String?
    let client: APIClient?
    let onSave: (StreamDraft) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft = StreamDraft()
    @State private var channels: [ChannelRecording] = []
    @State private var selectedChannel = ""
    @State private var durationText = ""
    @State private var positionText = ""
    @State private var playerItem: PreviewItem?
    @State private var bridge = PreviewBridge()
    @State private var busy = false
    @State private var error: String?

    private var availableDays: [String] {
        if let days = event.days, !days.isEmpty { return days }
        var derived = Set(event.matches.compactMap { m -> String? in
            let raw = m.started ?? m.scheduled ?? ""
            return raw.count >= 10 ? String(raw.prefix(10)) : nil
        })
        if let start = event.start, start.count >= 10 { derived.insert(String(start.prefix(10))) }
        if let end = event.end, end.count >= 10 { derived.insert(String(end.prefix(10))) }
        return derived.sorted()
    }

    private var availableDivisions: [(id: String, name: String)] {
        if let divs = event.divisions, !divs.isEmpty {
            return divs.map { ($0.id, $0.name) }
        }
        var seen: [String: String] = [:]
        for match in event.matches where seen[match.divisionId] == nil {
            seen[match.divisionId] = match.division
        }
        return seen.map { ($0.key, $0.value) }.sorted { $0.id < $1.id }
    }

    private var availableFields: [String] {
        Array(Set(event.matches.compactMap(\.field).filter { !$0.isEmpty })).sorted()
    }

    private var scopedMatches: [ScoutingDiscoveredMatch] {
        event.matches.filter { m in
            (draft.divisionId == "*" || m.divisionId == draft.divisionId) &&
            (draft.field.isEmpty || m.field == draft.field) &&
            (draft.date.isEmpty || (m.started ?? m.scheduled ?? "").hasPrefix(draft.date))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Add Recording Link").font(.title2.weight(.semibold))
                Text("\(event.name) (\(event.sku))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Form {
                if let candidates = event.replayCandidates, !candidates.isEmpty {
                    Section("Detected Links") {
                        ForEach(candidates) { candidate in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(candidate.label).fontWeight(.medium)
                                    Text("\(candidate.source) · \(candidate.url)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    if let err = candidate.error {
                                        Text(err)
                                            .font(.caption)
                                            .foregroundStyle(.orange)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer()
                                Button("Use") {
                                    draft.url = candidate.url
                                    if draft.label.isEmpty { draft.label = candidate.label }
                                    if let did = candidate.divisionId, !did.isEmpty { draft.divisionId = did }
                                    probe()
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }

                Section("Recording") {
                    TextField("Recording Link", text: $draft.url, prompt: Text("https://www.youtube.com/watch?v=..."))
                    HStack {
                        Button("Read Recording Info") { probe() }
                            .disabled(busy || draft.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || client == nil)
                        if let title = draft.metadata["title"]?.string {
                            Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    if !channels.isEmpty {
                        Picker("Recording from Channel", selection: $selectedChannel) {
                            Text("Choose…").tag("")
                            ForEach(channels) { item in
                                Text(item.title ?? item.url).tag(item.url)
                            }
                        }
                        Button("Use Selected Video") {
                            draft.url = selectedChannel
                            channels = []
                            probe()
                        }
                        .disabled(selectedChannel.isEmpty)
                    }
                    TextField("Label", text: $draft.label, prompt: Text("Livestream"))
                    HStack {
                        TextField("Day (YYYY-MM-DD)", text: $draft.date)
                        if !availableDays.isEmpty {
                            Menu("Pick Day") {
                                ForEach(availableDays, id: \.self) { day in
                                    Button(day) { draft.date = day }
                                }
                            }
                        }
                    }
                    Picker("Division", selection: $draft.divisionId) {
                        Text("All Divisions").tag("*")
                        ForEach(availableDivisions, id: \.id) { div in
                            Text(div.name).tag(div.id)
                        }
                    }
                    if !availableFields.isEmpty {
                        Picker("Field", selection: $draft.field) {
                            Text("All Fields").tag("")
                            ForEach(availableFields, id: \.self) { field in
                                Text(field).tag(field)
                            }
                        }
                    }
                }

                Section("Line Up Recording") {
                    Picker("Sync Method", selection: $draft.syncMode) {
                        Text("Broadcast Start").tag("auto")
                        Text("A Match").tag("anchor")
                        Text("Start Time").tag("wallclock")
                        Text("Nothing Yet").tag("none")
                    }
                    if draft.syncMode == "anchor" {
                        Picker("Sync Match", selection: $draft.anchorKey) {
                            Text("Choose a Match").tag("")
                            ForEach(scopedMatches) { m in
                                Text("\(Labels.show(m.label)), \(m.division)").tag(m.matchKey)
                            }
                        }
                        TextField("Position (HH:MM:SS)", text: $positionText, prompt: Text("01:12:30"))
                    }
                    if draft.syncMode == "wallclock" {
                        TextField("Recording Began", text: $draft.wallStart, prompt: Text("2026-11-18T09:00:00-08:00"))
                        if let estimate = draft.metadata["startEstimate"]?.string {
                            Button("Use Broadcast Start") { draft.wallStart = estimate }
                        }
                    }
                    Button(playerItem == nil ? "Show Player" : "Hide Player") {
                        if playerItem != nil {
                            playerItem = nil
                        } else if let port = client?.baseURL.port {
                            playerItem = PreviewItem(
                                title: draft.label.isEmpty ? event.name : draft.label,
                                url: draft.url,
                                target: Format.parseClock(positionText) ?? 0,
                                port: port
                            )
                        }
                    }
                    .disabled(draft.url.isEmpty || client?.baseURL.port == nil)

                    if let item = playerItem {
                        EmbeddedPreview(item: item, bridge: bridge).frame(height: 240)
                        Text(bridge.message).font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button("Back 10 Seconds", systemImage: "gobackward.10") { step(-10) }
                            Button("Use Video Position") {
                                Task {
                                    do {
                                        let pos = try await bridge.currentTime()
                                        positionText = Format.clock(pos)
                                        draft.syncMode = "anchor"
                                    } catch {
                                        self.error = error.localizedDescription
                                    }
                                }
                            }
                            Button("Forward 10 Seconds", systemImage: "goforward.10") { step(10) }
                        }
                        .disabled(!bridge.ready)
                    }

                    TextField("Length (seconds, optional)", text: $durationText)
                }
            }
            .formStyle(.grouped)

            if let error {
                Text(error)
                    .foregroundStyle(.red)
                    .font(.callout)
                    .textSelection(.enabled)
            }

            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save Recording") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || draft.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.date.isEmpty)
            }
        }
        .padding()
        .frame(width: 620)
        .frame(minHeight: 460, idealHeight: 650, maxHeight: 740)
        .onAppear {
            if let initialURL, !initialURL.isEmpty {
                draft.url = initialURL
            } else if let first = event.replayCandidates?.first?.url {
                draft.url = first
            }
            if draft.date.isEmpty, let firstDay = availableDays.first {
                draft.date = firstDay
            }
            if draft.label.isEmpty {
                draft.label = "Livestream"
            }
        }
    }

    private func step(_ seconds: Double) {
        Task {
            do {
                bridge.seek(try await bridge.currentTime() + seconds)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func probe() {
        guard let client else { return }
        let targetURL = draft.url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetURL.isEmpty else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                let info = try await client.probeStream(url: targetURL).metadata
                guard draft.url.trimmingCharacters(in: .whitespacesAndNewlines) == targetURL else { return }
                draft.metadata = info.raw
                if draft.label.isEmpty || draft.label == "Livestream" {
                    draft.label = info.title ?? draft.label
                }
                if let dur = info.duration {
                    durationText = String(Int(dur))
                }
                channels = info.recordings
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func save() {
        let parsedDuration: Double?
        if durationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parsedDuration = nil
        } else if let d = Format.parseClock(durationText) {
            parsedDuration = d
        } else {
            error = "Enter seconds or HH:MM:SS for the recording length."
            return
        }
        if draft.syncMode == "anchor" && Format.parseClock(positionText) == nil {
            error = "Enter a valid match position (seconds or HH:MM:SS)."
            return
        }
        draft.url = draft.url.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.duration = parsedDuration
        draft.anchorPosition = Format.parseClock(positionText) ?? 0
        busy = true
        error = nil
        let payload = draft
        Task {
            defer { busy = false }
            do {
                try await onSave(payload)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct ScoutingPositionSheet: View {
    let match: ScoutingDiscoveredMatch
    let event: ScoutingDiscoveredEvent?
    let port: Int?
    let onSave: (_ url: String, _ seconds: Double, _ mapToRecording: Bool) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var url = ""
    @State private var timeText = ""
    @State private var mapToRecording = true
    @State private var showPlayer = false
    @State private var bridge = PreviewBridge()
    @State private var busy = false
    @State private var error: String?

    private var suggestedURLs: [String] {
        var links: [String] = []
        if let u = match.url, !u.isEmpty { links.append(u) }
        for rec in event?.recordings ?? [] where !links.contains(rec.url) {
            links.append(rec.url)
        }
        for cand in event?.replayCandidates ?? [] where !links.contains(cand.url) {
            links.append(cand.url)
        }
        return links
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Set Video Position for \(Labels.show(match.label))").font(.title2.weight(.semibold))
                Text("\(match.eventName) · \(match.division)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Form {
                TextField("Recording Link", text: $url, prompt: Text("https://www.youtube.com/watch?v=..."))
                if suggestedURLs.count > 1 {
                    Picker("Detected Links", selection: $url) {
                        ForEach(suggestedURLs, id: \.self) { link in
                            Text(link).tag(link)
                        }
                    }
                }
                TextField("Position (HH:MM:SS or seconds)", text: $timeText, prompt: Text("01:15:30"))
                Toggle("Apply timing to matching division and day matches in this recording", isOn: $mapToRecording)

                if let port, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button(showPlayer ? "Hide Player" : "Show Player") { showPlayer.toggle() }
                    if showPlayer {
                        let item = PreviewItem(
                            title: Labels.show(match.label),
                            url: url.trimmingCharacters(in: .whitespacesAndNewlines),
                            target: Format.parseClock(timeText) ?? 0,
                            port: port
                        )
                        EmbeddedPreview(item: item, bridge: bridge).frame(height: 240)
                        Text(bridge.message).font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button("Back 10 Seconds", systemImage: "gobackward.10") { step(-10) }
                            Button("Use Video Position") {
                                Task {
                                    do {
                                        timeText = Format.clock(try await bridge.currentTime())
                                    } catch {
                                        self.error = error.localizedDescription
                                    }
                                }
                            }
                            Button("Forward 10 Seconds", systemImage: "goforward.10") { step(10) }
                        }
                        .disabled(!bridge.ready)
                    }
                }
            }
            .formStyle(.grouped)

            if let error {
                Text(error)
                    .foregroundStyle(.red)
                    .font(.callout)
                    .textSelection(.enabled)
            }

            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save Position") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || Format.parseClock(timeText) == nil || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding()
        .frame(width: 560)
        .frame(minHeight: showPlayer ? 560 : 320)
        .onAppear {
            url = match.url ?? suggestedURLs.first ?? ""
            timeText = match.timestamp.map(Format.clock) ?? ""
            mapToRecording = (match.started != nil || match.scheduled != nil)
        }
    }

    private func step(_ seconds: Double) {
        Task {
            do {
                bridge.seek(try await bridge.currentTime() + seconds)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func save() {
        guard let seconds = Format.parseClock(timeText) else {
            error = "Enter seconds or HH:MM:SS."
            return
        }
        let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanURL.isEmpty else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                try await onSave(cleanURL, seconds, mapToRecording)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct TeamAppearancesSheet: View {
    let teamNumber: String
    let scouting: ScoutingStore
    let openEvent: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var loading = true
    @State private var response: ScoutingTeamAppearanceResponse?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Override Competitions for \(teamNumber)")
                    .font(.title2.weight(.semibold))
                Text("Look up other same-season appearances without resetting your scouting plan.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if loading {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Checking Override events for \(teamNumber)…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 160)
            } else if let error {
                VStack(alignment: .leading, spacing: 10) {
                    Text(error).foregroundStyle(.orange).textSelection(.enabled)
                    Button("Try Again") { Task { await load() } }
                }
                .frame(maxWidth: .infinity, minHeight: 160, alignment: .leading)
            } else if let events = response?.events, !events.isEmpty {
                List(events) { ev in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(ev.name).fontWeight(.semibold).lineLimit(1).truncationMode(.tail)
                                if ev.alreadyInPlan {
                                    Text("In plan")
                                        .font(.caption)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.quaternary, in: Capsule())
                                        .fixedSize()
                                }
                            }
                            HStack(spacing: 8) {
                                Text(ev.sku).font(.caption.monospaced()).foregroundStyle(.secondary).fixedSize()
                                if let start = ev.start?.prefix(10) {
                                    Text(Format.dayName(String(start))).font(.caption).foregroundStyle(.secondary).fixedSize()
                                }
                                if let loc = ev.location, !loc.isEmpty {
                                    Text(loc).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                        Spacer(minLength: 8)
                        Button("View Results") {
                            if let link = vexEventResultsURL(sku: ev.sku, program: response?.program ?? VEXProgram.v5rc.rawValue) {
                                NSWorkspace.shared.open(link)
                            }
                        }
                        .fixedSize()
                        Button(ev.inLibrary ? "Open in Library" : "Open Event") {
                            dismiss()
                            openEvent(ev.sku)
                        }
                        .fixedSize()
                    }
                    .padding(.vertical, 4)
                }
                .frame(minHeight: 220, maxHeight: 340)
            } else {
                ContentUnavailableView(
                    "No Other Override Events Found",
                    systemImage: "calendar.badge.exclamationmark",
                    description: Text("\(teamNumber) has no other recorded 2026–2027 Override competitions outside the target event.")
                )
                .frame(minHeight: 180)
            }

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding()
        .frame(width: 620)
        .task { await load() }
    }

    private func load() async {
        loading = true
        error = nil
        do {
            response = try await scouting.findTeamAppearances(teamNumber: teamNumber)
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }
}
