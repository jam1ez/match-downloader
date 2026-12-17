import SwiftUI
import AppKit
import UniformTypeIdentifiers
import MatchCore

struct RosterReviewSheet: View {
    let existingPlan: ScoutingPlan?
    let defaults: ScoutingDefaults
    let initialText: String
    let initialFormat: RosterInputFormat?
    let event: ScoutingEventOption?
    let officialRoster: [ScoutingTeam]?
    let defaultMyTeam: String
    let defaultMyTeamProgram: String
    let onSave: @MainActor (ScoutingPlan) async throws -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var planName = ""
    @State private var program = "V5RC"
    @State private var season = ""
    @State private var rawText = ""
    @State private var formatHint: RosterInputFormat?
    @State private var hasHeaderOverride: Bool?
    @State private var teamColumnOverride: Int?
    @State private var parseResult = RosterParser.parse("")
    @State private var rows: [RosterEditableRow] = []
    @State private var statuses: [RosterRowStatus] = []
    @State private var starredTeams: Set<String> = []
    @State private var myTeam = ""
    @State private var filter = "all"
    @State private var chooseCSV = false
    @State private var saving = false
    @State private var error: String?

    init(
        existingPlan: ScoutingPlan? = nil,
        defaults: ScoutingDefaults = .fallback,
        initialText: String = "",
        initialFormat: RosterInputFormat? = nil,
        event: ScoutingEventOption? = nil,
        officialRoster: [ScoutingTeam]? = nil,
        defaultMyTeam: String = "",
        defaultMyTeamProgram: String = "V5RC",
        onSave: @escaping @MainActor (ScoutingPlan) async throws -> Void
    ) {
        self.existingPlan = existingPlan
        self.defaults = defaults
        self.initialText = initialText
        self.initialFormat = initialFormat
        self.event = event
        self.officialRoster = officialRoster
        self.defaultMyTeam = defaultMyTeam
        self.defaultMyTeamProgram = defaultMyTeamProgram
        self.onSave = onSave
    }

    private var targetEvent: TargetEventRef? { event?.targetEvent ?? existingPlan?.targetEvent }
    private var usesOfficialRoster: Bool { officialRoster != nil || existingPlan?.rosterSource == "event" }

    private var validTeams: [ScoutingTeam] {
        let providerIDs = Dictionary((officialRoster ?? existingPlan?.teams ?? []).compactMap { team in
            team.providerId.map { (team.number, $0) }
        }, uniquingKeysWith: { first, _ in first })
        var teams: [ScoutingTeam] = []
        for (row, status) in zip(rows, statuses) where !row.excluded {
            if case .valid(let canonical) = status {
                teams.append(ScoutingTeam(
                    number: canonical,
                    rawNumber: row.value.trimmingCharacters(in: .whitespacesAndNewlines),
                    name: row.name,
                    organization: row.organization,
                    location: row.location,
                    providerId: providerIDs[canonical]
                ))
            }
        }
        return teams
    }

    private var validCount: Int { validTeams.count }
    private var duplicateCount: Int {
        zip(rows, statuses).filter { !$0.0.excluded && $0.1.isDuplicate }.count
    }
    private var attentionCount: Int {
        zip(rows, statuses).filter { !$0.0.excluded && $0.1.needsAttention }.count
    }

    private var visibleIndices: [Int] {
        rows.indices.filter { idx in
            let row = rows[idx]
            let status = idx < statuses.count ? statuses[idx] : .invalid(reason: "Pending")
            switch filter {
            case "attention": return !row.excluded && status.needsAttention
            case "duplicates": return !row.excluded && status.isDuplicate
            case "valid": return !row.excluded && status.isValid
            default: return true
            }
        }
    }

    private var saveBlockReason: String? {
        if planName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter a plan name."
        }
        if season.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter a season (for example \(defaults.season))."
        }
        if attentionCount > 0 {
            return "Repair or exclude \(Format.plural(attentionCount, "row")) needing attention before saving."
        }
        if validCount == 0 {
            return "Import or enter at least one valid team."
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(existingPlan == nil ? "New Scouting Plan" : "Edit Roster").font(.title2.weight(.bold))
                if let targetEvent {
                    Label(targetEvent.name ?? targetEvent.sku, systemImage: "calendar")
                        .font(.callout).foregroundStyle(.secondary)
                    Text("\(program) · \(season)")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("Paste a team list, a copied team table, or import a CSV.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 12) {
                TextField("Plan Name", text: $planName)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Plan Name")
                if targetEvent == nil {
                    Picker("Program", selection: $program) {
                        ForEach(VEXProgram.allCases) { p in
                            Text(p.displayName).tag(p.rawValue)
                        }
                    }
                    .frame(width: 170)
                    TextField("Season", text: $season, prompt: Text(defaults.season))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 130)
                        .accessibilityLabel("Season")
                }
            }

            if !usesOfficialRoster {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button("Paste from Clipboard", systemImage: "doc.on.clipboard") {
                        if let clip = NSPasteboard.general.string(forType: .string) {
                            formatHint = nil
                            hasHeaderOverride = nil
                            teamColumnOverride = nil
                            rawText = clip
                            if planName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                planName = "Imported Roster"
                            }
                            reparse()
                        }
                    }
                    Button("Choose CSV…", systemImage: "doc.text") { chooseCSV = true }
                    Spacer()
                    if !rawText.isEmpty {
                        Button("Clear") {
                            rawText = ""
                            formatHint = nil
                            hasHeaderOverride = nil
                            teamColumnOverride = nil
                            reparse()
                        }.buttonStyle(.borderless)
                    }
                }

                TextEditor(text: $rawText)
                    .font(.system(.body, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(height: 110)
                    .softCard(radius: 10)
                    .accessibilityLabel("Roster input text")
                    .onChange(of: rawText) { _, _ in reparse() }
            }
            }

            if parseResult.columns.count > 1 {
                HStack(spacing: 12) {
                    Picker("Team Column", selection: Binding(
                        get: { teamColumnOverride ?? parseResult.selectedTeamColumn },
                        set: { teamColumnOverride = $0; reparse() }
                    )) {
                        ForEach(parseResult.columns) { col in
                            let sample = col.sampleValues.first.map { " (\($0))" } ?? ""
                            Text("\(col.title)\(sample)").tag(col.id)
                        }
                    }
                    .frame(maxWidth: 320)

                    Toggle("First Row Is Header", isOn: Binding(
                        get: { hasHeaderOverride ?? parseResult.hasHeaderRow },
                        set: { hasHeaderOverride = $0; reparse() }
                    ))
                    .toggleStyle(.checkbox)

                    Spacer()

                    if parseResult.needsColumnSelection && teamColumnOverride == nil {
                        Label("Confirm team column", systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                }
            }

            HStack(spacing: 10) {
                HStack(spacing: 12) {
                    Label(Format.plural(validCount, "valid team", "valid teams"), systemImage: "checkmark.circle.fill")
                        .foregroundStyle(validCount > 0 ? .green : .secondary)
                    if duplicateCount > 0 {
                        Label(Format.plural(duplicateCount, "duplicate"), systemImage: "doc.on.doc")
                            .foregroundStyle(.secondary)
                    }
                    if attentionCount > 0 {
                        Label("\(attentionCount) need attention", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
                .font(.callout)
                .padding(.horizontal, 12).padding(.vertical, 5)
                .softCapsule()

                Spacer()

                Picker("Show", selection: $filter) {
                    Text("All (\(rows.count))").tag("all")
                    Text("Needs Attention (\(attentionCount))").tag("attention")
                    Text("Duplicates (\(duplicateCount))").tag("duplicates")
                    Text("Valid (\(validCount))").tag("valid")
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }

            if rows.isEmpty {
                ContentUnavailableView(
                    "Paste a Roster or Choose a CSV",
                    systemImage: "person.3",
                    description: Text("Paste team numbers, a spreadsheet table, or choose a CSV file to review teams before saving.")
                )
                .frame(maxWidth: .infinity, minHeight: 190)
                .softCard(radius: 10)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(visibleIndices, id: \.self) { idx in
                            reviewRow(index: idx)
                        }
                    }
                    .padding(8)
                }
                .frame(minHeight: 190, maxHeight: 260)
                .softCard(radius: 10)
            }

            HStack(spacing: 12) {
                TextField("My Team (optional, e.g. 50881A)", text: $myTeam)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
                    .accessibilityLabel("My Team")
                Text("Retained in the roster and excluded from opponent coverage by default.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            if let error {
                Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled)
            } else if let saveBlockReason, !rows.isEmpty {
                Text(saveBlockReason).foregroundStyle(.secondary).font(.callout)
            }

            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(existingPlan == nil ? "Save Plan" : "Update Roster") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || saveBlockReason != nil)
            }
        }
        .padding(20)
        .frame(width: 740)
        .frame(minHeight: usesOfficialRoster ? 390 : 560, idealHeight: usesOfficialRoster ? 475 : 700, maxHeight: 780)
        .onAppear { loadInitialState() }
        .onChange(of: program) { _, _ in if !usesOfficialRoster { reparse() } }
        .fileImporter(isPresented: $chooseCSV, allowedContentTypes: [.commaSeparatedText, .tabSeparatedText, .plainText]) { result in
            importFile(result)
        }
    }

    @ViewBuilder
    private func reviewRow(index: Int) -> some View {
        let row = rows[index]
        let status = index < statuses.count ? statuses[index] : .invalid(reason: "Pending")
        HStack(spacing: 10) {
            Text("#\(row.lineNumber)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)

            if row.excluded {
                Text(row.value.isEmpty ? row.rawLine : row.value)
                    .strikethrough()
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Excluded").font(.callout).foregroundStyle(.secondary)
                Button("Restore") {
                    rows[index].excluded = false
                    reevaluate()
                }.buttonStyle(.borderless)
            } else {
                switch status {
                case .valid(let canonical):
                    Button {
                        if starredTeams.contains(canonical) { starredTeams.remove(canonical) }
                        else { starredTeams.insert(canonical) }
                    } label: {
                        Image(systemName: starredTeams.contains(canonical) ? "star.fill" : "star")
                            .foregroundStyle(starredTeams.contains(canonical) ? .yellow : .secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(starredTeams.contains(canonical) ? "Unstar \(canonical)" : "Star \(canonical)")

                    Text(canonical).font(.body.weight(.semibold)).monospacedDigit().frame(width: 82, alignment: .leading)
                    Text([row.name, row.organization, row.location].compactMap { $0 }.joined(separator: " · "))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    let isMine = RosterParser.canonicalTeamNumber(myTeam) == canonical
                    Button(isMine ? "My Team" : "Set Mine") {
                        myTeam = isMine ? "" : canonical
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(isMine ? Color.accentColor : Color.secondary)

                case .duplicate(let canonical, let firstLine):
                    Text(canonical).font(.body).foregroundStyle(.secondary).frame(width: 82, alignment: .leading)
                    Text("Duplicate of row #\(firstLine) (skipped)").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    TextField("Edit", text: Binding(
                        get: { rows[index].value },
                        set: { rows[index].value = $0; reevaluate() }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
                    Button("Exclude") {
                        rows[index].excluded = true
                        reevaluate()
                    }.buttonStyle(.borderless)

                case .ambiguous(let reason, let suggested):
                    TextField("Team #", text: Binding(
                        get: { rows[index].value },
                        set: { rows[index].value = $0; reevaluate() }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
                    Text(reason).font(.callout).foregroundStyle(.orange).lineLimit(1)
                    Spacer()
                    if let suggested {
                        Button("Use \(suggested)") {
                            rows[index].value = suggested
                            reevaluate()
                        }.buttonStyle(.bordered).controlSize(.small)
                    }
                    Button("Exclude") {
                        rows[index].excluded = true
                        reevaluate()
                    }.buttonStyle(.borderless)

                case .invalid(let reason):
                    TextField("Team #", text: Binding(
                        get: { rows[index].value },
                        set: { rows[index].value = $0; reevaluate() }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
                    Text(reason).font(.callout).foregroundStyle(.red).lineLimit(1)
                    Spacer()
                    Button("Exclude") {
                        rows[index].excluded = true
                        reevaluate()
                    }.buttonStyle(.borderless)
                }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(Color.primary.opacity(0.03), in: .rect(cornerRadius: 6))
    }

    private func loadInitialState() {
        if let existing = existingPlan {
            planName = existing.name
            program = existing.program
            season = existing.season
            myTeam = existing.myTeam ?? ""
            starredTeams = Set(existing.starredTeams.map { RosterParser.canonicalTeamNumber($0) })
            if usesOfficialRoster {
                loadOfficialTeams(existing.teams)
                return
            }
            formatHint = RosterInputFormat(rawValue: existing.rosterSource)
            if initialText.isEmpty {
                rawText = existing.teams.map { team in
                    [team.number, team.name ?? "", team.organization ?? "", team.location ?? ""]
                        .joined(separator: "\t")
                }.joined(separator: "\n")
                formatHint = .tsv
                hasHeaderOverride = false
                teamColumnOverride = 0
            } else {
                rawText = initialText
                formatHint = initialFormat
            }
        } else {
            program = event?.program ?? defaults.program
            season = event?.season ?? defaults.season
            if defaultMyTeamProgram == program || event != nil { myTeam = defaultMyTeam }
            if let event { planName = event.name }
            if let officialRoster {
                loadOfficialTeams(officialRoster)
                return
            }
            rawText = initialText
            formatHint = initialFormat
            if !initialText.isEmpty {
                planName = "Imported Roster"
            }
        }
        reparse()
    }

    private func loadOfficialTeams(_ teams: [ScoutingTeam]) {
        rows = teams.enumerated().map { index, team in
            RosterEditableRow(lineNumber: index + 1, rawLine: team.number, cells: [team.number],
                              value: team.number, name: team.name, organization: team.organization,
                              location: team.location)
        }
        reevaluate()
    }

    private func reparse() {
        let parsed = RosterParser.parse(
            rawText,
            formatHint: formatHint,
            program: program,
            hasHeaderOverride: hasHeaderOverride,
            teamColumnOverride: teamColumnOverride
        )
        parseResult = parsed
        rows = parsed.rows.map { r in
            RosterEditableRow(
                lineNumber: r.lineNumber,
                rawLine: r.rawLine,
                cells: r.cells,
                value: r.rawTeamValue,
                name: r.teamName,
                organization: r.organization,
                location: r.location,
                excluded: false
            )
        }
        reevaluate()
    }

    private func reevaluate() {
        statuses = RosterParser.reevaluateRows(rows, program: program)
    }

    private func importFile(_ result: Result<URL, any Error>) {
        do {
            let url = try result.get()
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let data = try Data(contentsOf: url)
            guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .macOSRoman) else {
                throw APIError.badResponse("Could not read text from \(url.lastPathComponent).")
            }
            if planName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                planName = url.deletingPathExtension().lastPathComponent
            }
            formatHint = url.pathExtension.lowercased() == "tsv" ? .tsv : url.pathExtension.lowercased() == "csv" ? .csv : nil
            hasHeaderOverride = nil
            teamColumnOverride = nil
            rawText = text
            reparse()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func save() {
        let teams = validTeams
        guard !teams.isEmpty else { return }
        saving = true
        error = nil

        let teamSet = Set(teams.map(\.number))
        let cleanedStars = starredTeams.filter { teamSet.contains($0) }.sorted()
        let cleanedMine = RosterParser.canonicalTeamNumber(myTeam)
        let finalMine = cleanedMine.isEmpty ? nil : cleanedMine

        let draft = ScoutingPlan(
            id: existingPlan?.id ?? "",
            name: planName.trimmingCharacters(in: .whitespacesAndNewlines),
            program: program,
            season: season.trimmingCharacters(in: .whitespacesAndNewlines),
            seasonId: event?.seasonId ?? existingPlan?.seasonId,
            targetEvent: targetEvent,
            rosterSource: usesOfficialRoster ? "event" : parseResult.format.rawValue,
            rosterRevision: existingPlan?.rosterRevision ?? 1,
            teams: teams,
            myTeam: finalMine,
            excludeMyTeamFromCoverage: existingPlan?.excludeMyTeamFromCoverage ?? true,
            starredTeams: cleanedStars,
            viewingBudgetMinutes: existingPlan?.viewingBudgetMinutes ?? defaults.budgetMinutes,
            selectedMatchKeys: existingPlan?.selectedMatchKeys ?? [],
            excludedMatchKeys: existingPlan?.excludedMatchKeys ?? []
        )

        Task {
            defer { saving = false }
            do {
                try await onSave(draft)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
