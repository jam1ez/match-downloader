import SwiftUI
import AppKit
import UniformTypeIdentifiers
import MatchCore

struct ScoutingRosterRow: Identifiable {
    let team: ScoutingTeam
    let isStarred: Bool
    let isMyTeam: Bool
    let playedMatchCount: Int?
    let registeredOnly: Bool

    var id: String { team.number }
    var number: String { team.number }
    var name: String? { team.name }
    var organization: String? { team.organization }
    var location: String? { team.location }
    var statusLabel: String {
        if isMyTeam { return "My Team" }
        if isStarred { return "Starred" }
        return "Opponent"
    }
    var statusRank: Int {
        if isMyTeam { return 0 }
        if isStarred { return 1 }
        return 2
    }
    var historyLabel: String {
        if let playedMatchCount, playedMatchCount > 0 {
            return Format.plural(playedMatchCount, "match", "matches")
        }
        if registeredOnly { return "Registered only" }
        if playedMatchCount == 0 { return "No matches found" }
        return "Not checked"
    }
    var historyRank: Int {
        if let playedMatchCount, playedMatchCount > 0 { return playedMatchCount }
        if registeredOnly { return 0 }
        return -1
    }
}

private struct ReviewSheetConfig: Identifiable {
    let id = UUID()
    let existing: ScoutingPlan?
    let initialText: String
    let initialFormat: RosterInputFormat?
    var event: ScoutingEventOption? = nil
    var officialRoster: [ScoutingTeam]? = nil
    var myTeam: String? = nil
}

private struct RecordingSheetConfig: Identifiable {
    let id = UUID()
    let event: ScoutingDiscoveredEvent
    let initialURL: String?
}

private struct TeamLookupTarget: Identifiable {
    let number: String
    var id: String { number }
}

private struct DownloadSheetConfig: Identifiable {
    let id = UUID()
    let matches: [ScoutingDiscoveredMatch]
}

private enum ScoutingTab: String, CaseIterable, Identifiable {
    case suggested = "suggested"
    case byTeam = "byTeam"
    case matches = "matches"
    case competitions = "competitions"
    case roster = "roster"
    var id: String { rawValue }
}

struct ScoutingView: View {
    @Bindable var scouting: ScoutingStore
    @Bindable var library: LibraryStore
    let openEvent: (String) -> Void
    let openDownloads: (String?) -> Void

    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openSettings) private var openSettings
    @AppStorage("settings.selectedTab") private var settingsTab = SettingsTab.general

    @State private var activeTab: ScoutingTab = .suggested
    @State private var selection: Set<String> = []
    @State private var suggestedSelection: Set<String> = []
    @State private var teamCoverageSelection: Set<String> = []
    @State private var matchSelection: Set<String> = []
    @State private var eventSelection: Set<String> = []
    @State private var expandedTeams: Set<String> = []
    @State private var teamToReveal: String?
    @State private var search = ""
    @State private var scope = "all"
    @State private var matchScope = "all"
    @State private var teamScope = "all"
    @AppStorage("scouting.sort") private var savedSort = "[]"
    @State private var sort = [KeyPathComparator(\ScoutingRosterRow.statusRank)]
    @SceneStorage("scouting.columns.v1") private var columns: TableColumnCustomization<ScoutingRosterRow>
    @SceneStorage("scouting.matches.columns.v1") private var matchColumns: TableColumnCustomization<ScoutingDiscoveredMatch>
    @SceneStorage("scouting.suggested.columns.v1") private var suggestedColumns: TableColumnCustomization<ScoutingSuggestedMatch>
    @AppStorage("inspector.visible") private var inspector = true

    @State private var reviewSheet: ReviewSheetConfig?
    @State private var eventReview: ReviewSheetConfig?
    @State private var recordingSheet: RecordingSheetConfig?
    @State private var positionMatch: ScoutingDiscoveredMatch?
    @State private var swapTarget: ScoutingSuggestedMatch?
    @State private var appearancesTeam: TeamLookupTarget?
    @State private var downloadConfig: DownloadSheetConfig?
    @State private var watchQueue: ScoutingWatchQueue?
    @State private var showMissingFootage = false
    @State private var chooseTeamEvent = false
    @State private var pickerInitialMode: EventPickerMode = .myTeam
    @State private var refreshTarget: ScoutingPlan?
    @AppStorage(MyTeamPreference.numberKey) private var myTeamNumber = ""
    @AppStorage(MyTeamPreference.programKey) private var myTeamProgram = VEXProgram.v5rc.rawValue
    @State private var confirmDelete: ScoutingPlan?
    @State private var chooseCSV = false
    @State private var importError: String?

    init(
        scouting: ScoutingStore,
        library: LibraryStore,
        openEvent: @escaping (String) -> Void = { _ in },
        openDownloads: @escaping (String?) -> Void = { _ in }
    ) {
        self.scouting = scouting
        self.library = library
        self.openEvent = openEvent
        self.openDownloads = openDownloads
    }

    private var plan: ScoutingPlan? { scouting.activePlan }
    private var discovery: ScoutingDiscoverySnapshot? { scouting.activeDiscovery }

    private var allRows: [ScoutingRosterRow] {
        guard let plan else { return [] }
        let counts = discovery?.playedCountByTeam ?? [:]
        let regOnly = discovery?.registeredOnlyTeams ?? []
        let scanned = discovery != nil && discovery?.status != "idle"
        return plan.teams.map { team in
            let upper = team.number.uppercased()
            let excludedMine = plan.excludeMyTeamFromCoverage && plan.isMyTeam(team.number)
            let count: Int? = (scanned && !excludedMine) ? (counts[upper] ?? 0) : nil
            return ScoutingRosterRow(
                team: team,
                isStarred: plan.isStarred(team.number),
                isMyTeam: plan.isMyTeam(team.number),
                playedMatchCount: count,
                registeredOnly: scanned && !excludedMine && regOnly.contains(upper)
            )
        }
    }

    private var filteredRows: [ScoutingRosterRow] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return allRows.filter { row in
            let matchesScope: Bool
            switch scope {
            case "opponents": matchesScope = !(plan?.excludeMyTeamFromCoverage == true && row.isMyTeam)
            case "starred": matchesScope = row.isStarred
            default: matchesScope = true
            }
            guard matchesScope else { return false }
            if q.isEmpty { return true }
            let haystack = [row.number, row.name ?? "", row.organization ?? "", row.location ?? ""].joined(separator: " ")
            return haystack.localizedCaseInsensitiveContains(q)
        }.sorted(using: sort)
    }

    private var allPlayedMatches: [ScoutingDiscoveredMatch] {
        discovery?.allPlayedMatches ?? []
    }

    private var filteredMatches: [ScoutingDiscoveredMatch] {
        guard let plan else { return [] }
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let inLibrarySKUs = Set((discovery?.events ?? []).filter(\.inLibrary).map(\.sku))
        return allPlayedMatches.filter { match in
            switch matchScope {
            case "ready":
                guard match.isReady else { return false }
            case "needs_timing":
                guard match.readinessState == .needsTiming else { return false }
            case "not_checked":
                guard match.readinessState == .notChecked else { return false }
            case "missing":
                let state = match.readinessState
                guard state == .noReplay || state == .unavailable || state == .couldNotCheck else { return false }
            case "starred":
                guard match.opponentTeams.contains(where: { plan.isStarred($0) }) else { return false }
            case "outside":
                guard !inLibrarySKUs.contains(match.eventSku) else { return false }
            default: break
            }
            if q.isEmpty { return true }
            let haystack = [match.eventName, match.eventSku, Labels.show(match.label), match.division, match.teams.joined(separator: " ")].joined(separator: " ")
            return haystack.localizedCaseInsensitiveContains(q)
        }
    }

    private var uncoveredOpponents: [ScoutingTeam] {
        guard let plan, let discovery, discovery.status != "idle" else { return [] }
        return discovery.uncoveredOpponents(for: plan).sorted { a, b in
            let aStar = plan.isStarred(a.number)
            let bStar = plan.isStarred(b.number)
            if aStar != bStar { return aStar && !bStar }
            return a.number < b.number
        }
    }

    private var filteredEvents: [ScoutingDiscoveredEvent] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = discovery?.events ?? []
        if q.isEmpty { return list }
        return list.filter { ev in
            let haystack = [ev.name, ev.sku, ev.location ?? "", ev.playedOpponents.joined(separator: " "), ev.registeredOpponents.joined(separator: " ")].joined(separator: " ")
            return haystack.localizedCaseInsensitiveContains(q)
        }
    }

    private var recommendation: ScoutingRecommendationResult? {
        guard let plan else { return nil }
        return scouting.recommendation(for: plan, clips: library.clips, clipsVersion: library.clipsVersion)
    }

    private var filteredSuggestions: [ScoutingSuggestedMatch] {
        guard let picks = recommendation?.picks else { return [] }
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return picks }
        return picks.filter { pick in
            let m = pick.match
            let haystack = [m.eventName, m.eventSku, Labels.show(m.label), m.division, m.opponentTeams.joined(separator: " "), pick.reason].joined(separator: " ")
            return haystack.localizedCaseInsensitiveContains(q)
        }
    }

    private var filteredTeamCoverages: [ScoutingTeamCoverage] {
        guard let list = recommendation?.teamCoverages else { return [] }
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return list.filter { item in
            switch teamScope {
            case "saved": guard item.group == .savedOffline else { return false }
            case "ready": guard item.group == .readyElsewhere else { return false }
            case "gaps": guard item.group == .gap else { return false }
            case "starred": guard item.isStarred else { return false }
            default: break
            }
            if q.isEmpty { return true }
            let haystack = [item.team.number, item.team.name ?? "", item.team.organization ?? "", item.statusSummary].joined(separator: " ")
            return haystack.localizedCaseInsensitiveContains(q)
        }
    }

    private var selectedSuggestedPick: ScoutingSuggestedMatch? {
        guard activeTab == .suggested, let id = suggestedSelection.first, suggestedSelection.count == 1 else { return nil }
        return recommendation?.picks.first { $0.id == id }
    }

    private var selectedTeamCoverage: ScoutingTeamCoverage? {
        guard activeTab == .byTeam, let id = teamCoverageSelection.first, teamCoverageSelection.count == 1 else { return nil }
        return recommendation?.teamCoverages.first { $0.id == id }
    }

    private var selectedTeam: ScoutingTeam? {
        guard activeTab == .roster, let id = selection.first, selection.count == 1 else { return nil }
        return plan?.teams.first { $0.number == id }
    }

    private var selectedMatch: ScoutingDiscoveredMatch? {
        guard activeTab == .matches, let id = matchSelection.first, matchSelection.count == 1 else { return nil }
        return allPlayedMatches.first { $0.id == id }
    }

    private var selectedDiscoveredEvent: ScoutingDiscoveredEvent? {
        guard activeTab == .competitions, let id = eventSelection.first, eventSelection.count == 1 else { return nil }
        return discovery?.events.first { $0.sku == id }
    }

    var body: some View {
        Group {
            if let plan {
                planWorkspace(plan)
            } else if scouting.loading {
                ProgressView("Loading scouting plans…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                emptyState
            }
        }
        .navigationTitle(plan?.name ?? "Scouting")
        .navigationSubtitle(plan.map { "\($0.program) · \($0.season) · \(Format.plural($0.opponentTeams.count, "opponent team", "opponent teams"))" } ?? "Prepare match footage before an event")
        .focusedSceneValue(\.matchActions, MatchActions(
            preview: { if let selectedPreviewMatch { previewMatches([selectedPreviewMatch.id]) } },
            position: { positionMatch = selectedSuggestedPick?.match ?? selectedMatch },
            download: { reviewDownloads() },
            hasVideo: selectedPreviewMatch != nil,
            singleMatch: selectedSuggestedPick != nil || selectedMatch != nil,
            canDownload: !currentDownloadCandidates().isEmpty
        ))
        .toolbar {
            ToolbarItemGroup {
                Menu {
                    if !scouting.plans.isEmpty {
                        ForEach(scouting.plans) { item in
                            Button {
                                Task { await scouting.selectPlan(item.id) }
                            } label: {
                                if item.id == plan?.id {
                                    Label(item.name, systemImage: "checkmark")
                                } else {
                                    Text(item.name)
                                }
                            }
                        }
                        Divider()
                    }
                    Button("New Scouting Plan…", systemImage: "plus") { openNewPlan() }
                    Button("Find Event…", systemImage: "magnifyingglass") { openEventPicker(.findEvent) }
                    Button("Import CSV…", systemImage: "doc.text") { chooseCSV = true }
                    if let plan {
                        Divider()
                        Button("Delete Plan…", systemImage: "trash", role: .destructive) { confirmDelete = plan }
                    }
                } label: {
                    Label("Scouting Plans", systemImage: "list.bullet")
                }

                Button(myTeamNumber.isEmpty ? "My Team…" : "\(myTeamNumber) Events…", systemImage: "calendar") {
                    openEventPicker(.myTeam)
                }
                .help("Find events for My Team")

                Button("Find Event…", systemImage: "magnifyingglass") {
                    openEventPicker(.findEvent)
                }
                .help("Search for any VEX event or paste an event code or link")

                if let plan {
                    if plan.targetEvent != nil {
                        Button("Refresh Roster…", systemImage: "arrow.triangle.2.circlepath") {
                            refreshTarget = plan
                        }
                        .help("Check official event registration for added or removed teams")
                    }
                    Button("Edit Roster…", systemImage: "pencil") {
                        reviewSheet = ReviewSheetConfig(existing: plan, initialText: "", initialFormat: nil)
                    }
                }
            }
            ToolbarSpacer(.fixed)
            if plan != nil {
                ToolbarItem {
                    if !currentDownloadCandidates().isEmpty {
                        Button("Review & Download…", systemImage: "arrow.down.circle") {
                            reviewDownloads()
                        }
                        .help("Review selected matches and add them to Downloads")
                    }
                }
                ToolbarItem {
                    if plan?.program != VEXProgram.viqrc.rawValue {
                        if discovery?.isRunning == true {
                            Button("Stop Scan") { Task { await scouting.cancelDiscovery() } }
                        } else {
                            Menu {
                                Button("Fill Coverage Gaps") {
                                    let saved = recommendation?.savedCoveredTeams.sorted() ?? []
                                    Task { await scouting.startDiscovery(mode: .gaps, savedTeams: saved) }
                                }
                                Button("Starred Teams") {
                                    Task { await scouting.startDiscovery(mode: .starred) }
                                }
                                .disabled(plan?.starredTeams.isEmpty != false)
                                Divider()
                                Button("Refresh New and Recent Events") {
                                    Task { await scouting.startDiscovery(mode: .incremental) }
                                }
                                if discovery?.isPartialOrFailed == true {
                                    Button("Retry Failed") { Task { await scouting.startDiscovery(retryFailedOnly: true) } }
                                }
                                Button("Full Scan") { Task { await scouting.startDiscovery(refresh: true) } }
                            } label: {
                                Label("Find Matches", systemImage: "magnifyingglass")
                            }
                        }
                    }
                }
                ToolbarSpacer(.fixed)
            }
            ToolbarItem {
                Button(inspector ? "Hide Inspector" : "Show Inspector", systemImage: "sidebar.right") {
                    inspector.toggle()
                }
            }
        }
        .sheet(isPresented: $chooseTeamEvent, onDismiss: {
            reviewSheet = eventReview
            eventReview = nil
        }) {
            MyTeamEventsSheet(
                client: scouting.client ?? library.client,
                initialMode: pickerInitialMode,
                defaultSeason: scouting.defaults.season
            ) { event, teams, number in
                eventReview = ReviewSheetConfig(existing: nil, initialText: "", initialFormat: nil,
                                                event: event, officialRoster: teams, myTeam: number)
            }
        }
        .sheet(item: $reviewSheet) { config in
            RosterReviewSheet(
                existingPlan: config.existing,
                defaults: scouting.defaults,
                initialText: config.initialText,
                initialFormat: config.initialFormat,
                event: config.event,
                officialRoster: config.officialRoster,
                defaultMyTeam: config.myTeam ?? myTeamNumber,
                defaultMyTeamProgram: myTeamProgram
            ) { draft in
                guard await scouting.savePlan(draft) != nil else {
                    throw APIError.badResponse(scouting.error ?? "Couldn’t save this scouting plan.")
                }
            }
        }
        .sheet(item: $refreshTarget) { target in
            RosterRefreshSheet(plan: target, scouting: scouting)
        }
        .sheet(item: $recordingSheet) { cfg in
            ScoutingRecordingSheet(
                event: cfg.event,
                initialURL: cfg.initialURL,
                client: scouting.client ?? library.client
            ) { draft in
                try await scouting.saveRecording(sku: cfg.event.sku, draft: draft)
            }
        }
        .sheet(item: $positionMatch) { match in
            let ev = discovery?.events.first(where: { $0.sku == match.eventSku })
            ScoutingPositionSheet(
                match: match,
                event: ev,
                port: (scouting.client ?? library.client)?.baseURL.port
            ) { url, seconds, mapToRecording in
                try await scouting.calibrateMatch(
                    sku: match.eventSku,
                    matchKey: match.matchKey,
                    url: url,
                    timestamp: seconds,
                    mapToRecording: mapToRecording
                )
            }
        }
        .sheet(item: $appearancesTeam) { target in
            TeamAppearancesSheet(
                teamNumber: target.number,
                scouting: scouting,
                openEvent: openEvent
            )
        }
        .sheet(item: $swapTarget) { pick in
            if let plan {
                ScoutingSwapSheet(
                    pick: pick,
                    plan: plan,
                    snapshot: discovery,
                    clips: library.clips,
                    currentPicks: recommendation?.picks ?? [],
                    previewPort: (scouting.client ?? library.client)?.baseURL.port
                ) { newMatchID in
                    await scouting.swapMatch(oldMatchID: pick.id, newMatchID: newMatchID)
                    suggestedSelection = [newMatchID]
                }
            }
        }
        .sheet(item: $watchQueue) { queue in
            ScoutingWatchSheet(queue: queue)
        }
        .sheet(item: $downloadConfig) { cfg in
            if let plan {
                ScoutingDownloadSheet(
                    plan: plan,
                    matches: cfg.matches,
                    snapshot: discovery,
                    scouting: scouting,
                    library: library,
                    openDownloads: openDownloads
                )
            }
        }
        .confirmationDialog(
            "Delete “\(confirmDelete?.name ?? "Scouting Plan")”?",
            isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
            titleVisibility: .visible,
            presenting: confirmDelete
        ) { target in
            Button("Delete Plan", role: .destructive) {
                Task { await scouting.deletePlan(target.id) }
            }
            Button("Cancel", role: .cancel) { confirmDelete = nil }
        } message: { _ in
            Text("This removes the saved scouting plan and roster from this Mac. Downloaded clips in your library stay intact.")
        }
        .fileImporter(isPresented: $chooseCSV, allowedContentTypes: [.commaSeparatedText, .tabSeparatedText, .plainText]) { result in
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let data = try Data(contentsOf: url)
                guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .macOSRoman) else {
                    throw APIError.badResponse("Could not read text from \(url.lastPathComponent).")
                }
                let fmt: RosterInputFormat? = url.pathExtension.lowercased() == "tsv" ? .tsv : url.pathExtension.lowercased() == "csv" ? .csv : nil
                reviewSheet = ReviewSheetConfig(existing: nil, initialText: text, initialFormat: fmt)
            } catch {
                importError = error.localizedDescription
            }
        }
        .safeAreaBar(edge: .bottom) {
            if let message = scouting.error ?? importError {
                HStack {
                    Text(message).textSelection(.enabled)
                    Spacer()
                    Button("Dismiss") { scouting.error = nil; importError = nil }
                }.padding()
            }
        }
        .task {
            if scouting.client == nil { scouting.client = library.client }
            if scouting.plans.isEmpty { await scouting.loadPlans() }
            sort = SortPreference.decode(savedSort, choices: sortChoices, fallback: sort)
        }
        .onChange(of: sort) { _, value in
            Task { @MainActor in
                await Task.yield()
                savedSort = SortPreference.encode(value, choices: sortChoices)
            }
        }
        .onChange(of: scouting.selectedPlanID) {
            selection = []
            suggestedSelection = []
            teamCoverageSelection = []
            matchSelection = []
            eventSelection = []
            expandedTeams = []
            teamToReveal = nil
            search = ""
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("Scouting Plans", systemImage: "binoculars")
        } description: {
            Text("Choose an upcoming or past event, search by name or code, or import a roster.")
        } actions: {
            HStack(spacing: 12) {
                Button(myTeamNumber.isEmpty ? "Set Up My Team…" : "Choose Event for \(myTeamNumber)…") {
                    openEventPicker(.myTeam)
                }
                .buttonStyle(.glassProminent)
                Button("Find Event…") { openEventPicker(.findEvent) }
                Button("Import Roster…") { openNewPlan() }
            }
        }
    }

    @ViewBuilder
    private func planWorkspace(_ plan: ScoutingPlan) -> some View {
        VStack(spacing: 0) {
            planHeader(plan)
            controlStrip(plan)
            missingFootageDisclosure(plan)

            switch activeTab {
            case .suggested:
                suggestedTable(plan)
            case .byTeam:
                byTeamView(plan)
            case .matches:
                matchesTable(plan)
            case .competitions:
                competitionsList(plan)
            case .roster:
                rosterTable(plan)
            }
        }
        .searchable(text: $search, placement: .toolbar, prompt: searchPrompt)
        .inspector(isPresented: $inspector) {
            scoutingInspector(plan)
        }
    }

    private var searchPrompt: String {
        switch activeTab {
        case .suggested: "Filter Suggested Matches"
        case .byTeam: "Filter Teams"
        case .matches: "Filter Matches or Teams"
        case .competitions: "Filter Competitions or Teams"
        case .roster: "Filter Teams"
        }
    }

    @ViewBuilder
    private func planHeader(_ plan: ScoutingPlan) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                Text(plan.name)
                    .font(.title3.weight(.semibold))
                    .lineLimit(2)
                    .truncationMode(.tail)

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text("\(plan.program) · \(plan.season)")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if let sku = plan.targetEvent?.sku {
                                Text(sku)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                            }
                        }
                        Text(summaryText(for: plan))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 12)
                    HStack(spacing: 8) {
                        Stepper(
                            "Budget: \(plan.viewingBudgetMinutes) min",
                            value: Binding(
                                get: { plan.viewingBudgetMinutes },
                                set: { newVal in Task { await scouting.setViewingBudget(newVal) } }
                            ),
                            in: 5...120,
                            step: 5
                        )
                        .fixedSize()
                        if plan.targetEvent != nil {
                            Button("Refresh Roster…") { refreshTarget = plan }
                                .fixedSize()
                        }
                        Button("Edit Roster…") {
                            reviewSheet = ReviewSheetConfig(existing: plan, initialText: "", initialFormat: nil)
                        }
                        .fixedSize()
                    }
                }
            }

            if plan.program == VEXProgram.viqrc.rawValue {
                Text("Past-match discovery covers Override competitions in VEX V5, VEX U, and VEX AI.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if let discovery, discovery.isRunning {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        ProgressView(value: Double(discovery.completedSteps), total: Double(max(1, discovery.totalSteps)))
                        Button("Stop") { Task { await scouting.cancelDiscovery() } }
                            .controlSize(.small)
                    }
                    Text("\(discovery.phase) · \(Format.plural(discovery.playedEvents.count, "competition", "competitions")), \(Format.plural(discovery.allPlayedMatches.count, "played match", "played matches")) so far")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .softCard(radius: 10)
            } else if let discovery, discovery.isStale(for: plan) {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.clockwise.circle").foregroundStyle(.orange)
                    Text("The roster or scouting settings changed since the last match scan.")
                        .font(.callout)
                    Spacer()
                    Button("Refresh Matches") { Task { await scouting.startDiscovery(mode: .incremental) } }
                        .controlSize(.small)
                }
                .padding(10)
                .softCard(radius: 10)
            } else if let discovery, discovery.isPartialOrFailed {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(discovery.phase).font(.callout)
                        if let first = discovery.issues.first {
                            Text(first.message).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if discovery.issues.contains(where: { $0.message.contains("HTTP 429") || $0.message.contains("rejected the API key") }) {
                        Button("Events Settings…") {
                            settingsTab = .events
                            openSettings()
                        }
                        .controlSize(.small)
                    }
                    Button("Retry Failed") { Task { await scouting.startDiscovery(retryFailedOnly: true) } }
                        .controlSize(.small)
                }
                .padding(10)
                .softCard(radius: 10)
            } else if let discovery, discovery.events.contains(where: { $0.replayStatus == "not_checked" }) {
                HStack {
                    Text(discovery.phase).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Check Remaining Replays") { Task { await scouting.startDiscovery(checkRemaining: true) } }
                        .controlSize(.small)
                }
            } else if let discovery, discovery.scanMode == ScoutingScanMode.gaps.rawValue
                        || discovery.scanMode == ScoutingScanMode.starred.rawValue {
                Text(discovery.phase).font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private func controlStrip(_ plan: ScoutingPlan) -> some View {
        HStack(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                tabPicker.pickerStyle(.segmented).fixedSize()
                tabPicker.pickerStyle(.menu).fixedSize()
            }

            if activeTab == .suggested {
                if let recommendation, !recommendation.picks.isEmpty || !recommendation.savedCoveredTeams.isEmpty {
                    Button("Watch Picks", systemImage: "play.rectangle") { openWatchQueue(plan) }
                        .controlSize(.small)
                }
                if !plan.selectedMatchKeys.isEmpty || !plan.excludedMatchKeys.isEmpty {
                    Button("Reset Picks") {
                        Task { await scouting.resetRecommendations() }
                    }
                    .controlSize(.small)
                }
            } else if activeTab == .byTeam {
                let rec = recommendation
                Picker("Team Coverage Scope", selection: $teamScope) {
                    Text("All Teams (\(rec?.teamCoverages.count ?? 0))").tag("all")
                    Text("Saved Offline (\(rec?.savedOfflineTeams.count ?? 0))").tag("saved")
                    Text("Ready Elsewhere (\(rec?.readyElsewhereTeams.count ?? 0))").tag("ready")
                    Text("Missing Footage (\(rec?.gapTeams.count ?? 0))").tag("gaps")
                    Divider()
                    Text("Starred").tag("starred")
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .buttonStyle(.borderless)
                .buttonBorderShape(.capsule)
                .padding(.horizontal, 12).padding(.vertical, 3)
                .softCapsule()
            } else if activeTab == .matches {
                let readyTotal = discovery?.readyMatches.count ?? 0
                let needsTimingTotal = discovery?.needsTimingMatches.count ?? 0
                let uncheckedTotal = allPlayedMatches.count { $0.readinessState == .notChecked }
                let missingTotal = allPlayedMatches.count - readyTotal - needsTimingTotal - uncheckedTotal
                Picker("Match Scope", selection: $matchScope) {
                    Text("All Played (\(allPlayedMatches.count))").tag("all")
                    Text("Ready to Preview (\(readyTotal))").tag("ready")
                    Text("Needs Timing (\(needsTimingTotal))").tag("needs_timing")
                    Text("Replay Not Checked (\(uncheckedTotal))").tag("not_checked")
                    Text("Missing / Unavailable (\(max(0, missingTotal)))").tag("missing")
                    Divider()
                    Text("Starred Opponents").tag("starred")
                    Text("Outside Library").tag("outside")
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .buttonStyle(.borderless)
                .buttonBorderShape(.capsule)
                .padding(.horizontal, 12).padding(.vertical, 3)
                .softCapsule()
            } else if activeTab == .roster {
                Picker("Roster Scope", selection: $scope) {
                    Text("All (\(allRows.count))").tag("all")
                    Text("Opponents (\(plan.opponentTeams.count))").tag("opponents")
                    Text("Starred (\(plan.starredTeams.count))").tag("starred")
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .buttonStyle(.borderless)
                .buttonBorderShape(.capsule)
                .padding(.horizontal, 12).padding(.vertical, 3)
                .softCapsule()
            }

            Spacer(minLength: 8)

            if activeTab == .suggested, let rec = recommendation {
                Text("\(rec.totalCoveredTeams.count) of \(rec.totalOpponentCount) teams · \(Int(rec.estimatedMinutes)) of \(rec.budgetMinutes) min")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                HStack(spacing: 8) {
                    if activeTab != .roster {
                        Text("Override · 2026–2027")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if let discovery, discovery.status != "idle" {
                        let readyCount = discovery.readyMatches.count
                        Text("\(Format.plural(readyCount, "ready", "ready")) · \(Format.plural(discovery.playedEvents.count, "played event", "played events"))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private func missingFootageDisclosure(_ plan: ScoutingPlan) -> some View {
        let uncovered = uncoveredOpponents
        if !uncovered.isEmpty, activeTab != .roster, activeTab != .byTeam {
            DisclosureGroup(isExpanded: $showMissingFootage) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(uncovered.prefix(20)) { team in
                            HStack(spacing: 8) {
                                if plan.isStarred(team.number) {
                                    Image(systemName: "star.fill").foregroundStyle(.yellow).font(.caption)
                                }
                                Text(team.number).fontWeight(.semibold).monospacedDigit()
                                if let name = team.name, !name.isEmpty {
                                    Text(name).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                Button("Filter Matches") {
                                    activeTab = .matches
                                    matchScope = "all"
                                    search = team.number
                                }
                                .controlSize(.small)
                                .fixedSize()
                                Button("Find Another Event") {
                                    appearancesTeam = TeamLookupTarget(number: team.number)
                                }
                                .controlSize(.small)
                                .fixedSize()
                            }
                        }
                        if uncovered.count > 20 {
                            Text("Showing first 20 of \(uncovered.count) teams missing playable replays. Switch to By Team to browse all.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, 6)
                }
                .frame(maxHeight: 180)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "video.slash").foregroundStyle(.orange)
                    Text("Teams still missing footage (\(uncovered.count))")
                        .font(.callout.weight(.medium))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .softCard(radius: 10)
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        }
    }

    private var tabPicker: some View {
        Picker("View", selection: $activeTab) {
            Text("Suggested (\(recommendation?.picks.count ?? 0))").tag(ScoutingTab.suggested)
            Text("By Team (\(plan?.opponentTeams.count ?? 0))").tag(ScoutingTab.byTeam)
            Text("Past Matches (\(allPlayedMatches.count))").tag(ScoutingTab.matches)
            Text("Competitions (\(discovery?.events.count ?? 0))").tag(ScoutingTab.competitions)
            Text("Roster (\(allRows.count))").tag(ScoutingTab.roster)
        }
        .labelsHidden()
    }

    @ViewBuilder
    private func suggestedTable(_ plan: ScoutingPlan) -> some View {
        if discovery == nil || discovery?.status == "idle" {
            ContentUnavailableView {
                Label("Suggested Scouting Matches", systemImage: "sparkles.tv")
            } description: {
                Text("Run Find Past Matches to pick the shortest set of ready replays covering these \(Format.plural(plan.opponentTeams.count, "opponent team", "opponent teams")) within your \(plan.viewingBudgetMinutes)-minute budget.")
            } actions: {
                Button("Find Past Matches") {
                    Task { await scouting.startDiscovery() }
                }
                .disabled(plan.program == VEXProgram.viqrc.rawValue)
                .buttonStyle(.glassProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let rec = recommendation, filteredSuggestions.isEmpty {
            let descriptionText: String = {
                if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return "No suggested matches matched your current filter."
                }
                if !rec.savedCoveredTeams.isEmpty && rec.picks.isEmpty {
                    return "Saved offline clips already cover all found opponents, or no additional ready replays remain."
                }
                if discovery?.isRunning == true {
                    return "Suggestions will appear as match recordings are checked."
                }
                return "No ready-to-preview replays were found. Check Past Matches or By Team to add a recording link or set match timing."
            }()
            ContentUnavailableView {
                Label("No Suggested Matches", systemImage: "film.stack")
            } description: {
                Text(descriptionText)
            } actions: {
                HStack(spacing: 10) {
                    Button("View By Team") { activeTab = .byTeam }
                    Button("View Past Matches") { activeTab = .matches }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let showDivision = (discovery?.playedEvents.contains { ($0.divisions?.count ?? 0) > 1 } ?? false)
            Table(filteredSuggestions, selection: $suggestedSelection, columnCustomization: $suggestedColumns) {
                TableColumn("Event") { pick in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(pick.match.eventName).lineLimit(1)
                        Text(pick.match.eventSku).font(.caption).foregroundStyle(.secondary)
                    }.padding(.vertical, 4)
                }.width(min: 165, ideal: 230).customizationID("event")

                TableColumn("Match") { pick in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(Labels.show(pick.match.label)).fontWeight(.semibold)
                        if showDivision {
                            Text(pick.match.division).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }.width(min: 70, ideal: 95, max: 130).customizationID("match")

                TableColumn("Teams Covered") { pick in
                    teamLinks(pick.match.opponentTeams, plan: plan)
                }.width(min: 130, ideal: 175).customizationID("teams")

                TableColumn("Why Picked") { pick in
                    HStack(spacing: 6) {
                        if pick.isManual {
                            Text("Pinned")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.16), in: Capsule())
                        }
                        Text(pick.reason).lineLimit(2)
                    }
                }.width(min: 180, ideal: 260).customizationID("reason")

                TableColumn("Time") { pick in
                    Text("\(Int(pick.estimatedMinutes)) min")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }.width(min: 55, ideal: 68, max: 90).customizationID("time")

                TableColumn("Status") { pick in
                    HStack(spacing: 6) {
                        ReadinessDot(state: pick.match.readinessState)
                        Text(pick.clipStatusLabel)
                            .font(.callout)
                            .foregroundStyle(pick.savedClip != nil ? .primary : .secondary)
                    }
                }.width(min: 110, ideal: 140).customizationID("status")
            }
            .tableStyle(.inset(alternatesRowBackgrounds: true))
            .mutedSelection()
            .background(TablePersistence(name: "ScoutingSuggestedTable.v1"))
            .contextMenu(forSelectionType: String.self) { ids in
                let selectedList = (recommendation?.picks ?? []).filter { ids.contains($0.id) }
                if !selectedList.isEmpty {
                    Button("Review & Download…") {
                        downloadConfig = DownloadSheetConfig(matches: selectedList.map(\.match))
                    }
                    Divider()
                }
                if let id = ids.first, ids.count == 1, let pick = recommendation?.picks.first(where: { $0.id == id }) {
                    Button("Preview") { previewMatches(ids) }.disabled(!pick.match.isReady)
                    Button("Open in Browser") { openMatchInBrowser(pick.match) }.disabled(pick.match.url == nil)
                    if let existing = existingClip(for: pick.match.id) {
                        Button("Show in Downloads") { openDownloads(existing.id) }
                    }
                    Divider()
                    Button("Swap Match…") { swapTarget = pick }
                    Button("Remove from Picks") { Task { await scouting.removeMatch(pick.id) } }
                    Button("Set Video Position…") { positionMatch = pick.match }
                    Divider()
                    Button("Open Event in Library") { openEvent(pick.match.eventSku) }
                }
            } primaryAction: { ids in
                previewMatches(ids)
            }
            .onKeyPress(.space) {
                guard selectedSuggestedPick?.match.isReady == true else { return .ignored }
                previewMatches(suggestedSelection)
                return .handled
            }
            .onKeyPress(.return) {
                previewMatches(suggestedSelection)
                return .handled
            }
            .onExitCommand { suggestedSelection = [] }
            .onKeyPress(.delete) {
                guard let pick = selectedSuggestedPick else { return .ignored }
                Task { await scouting.removeMatch(pick.id) }
                return .handled
            }
            .onKeyPress("s") {
                guard let pick = selectedSuggestedPick else { return .ignored }
                swapTarget = pick
                return .handled
            }
        }
    }

    @ViewBuilder
    private func byTeamView(_ plan: ScoutingPlan) -> some View {
        let items = filteredTeamCoverages
        if items.isEmpty {
            ContentUnavailableView(
                "No Matching Teams",
                systemImage: "person.2.slash",
                description: Text("Try clearing the search or choosing All Teams in the filter.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let savedGroup = items.filter { $0.group == .savedOffline }
            let readyGroup = items.filter { $0.group == .readyElsewhere }
            let gapGroup = items.filter { $0.group == .gap }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if !savedGroup.isEmpty {
                            teamSectionHeader("Saved Offline (\(savedGroup.count))")
                            ForEach(savedGroup) { teamCoverageRow($0, plan: plan).id($0.id) }
                        }
                        if !readyGroup.isEmpty {
                            teamSectionHeader("Ready Footage Elsewhere (\(readyGroup.count))")
                            ForEach(readyGroup) { teamCoverageRow($0, plan: plan).id($0.id) }
                        }
                        if !gapGroup.isEmpty {
                            teamSectionHeader("Missing Footage (\(gapGroup.count))")
                            ForEach(gapGroup) { teamCoverageRow($0, plan: plan).id($0.id) }
                        }
                    }
                    .padding(.vertical, 6)
                }
                .task(id: teamToReveal) {
                    guard let target = teamToReveal else { return }
                    try? await Task.sleep(for: .milliseconds(30))
                    withAnimation(.easeInOut(duration: 0.15)) {
                        proxy.scrollTo(target, anchor: .top)
                    }
                    teamToReveal = nil
                }
            }
        }
    }

    private func teamSectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 6)
    }

    @ViewBuilder
    private func teamCoverageRow(_ coverage: ScoutingTeamCoverage, plan: ScoutingPlan) -> some View {
        let isExpanded = expandedTeams.contains(coverage.id)
        let isSelected = teamCoverageSelection.contains(coverage.id)

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    if isExpanded { expandedTeams.remove(coverage.id) }
                    else { expandedTeams.insert(coverage.id) }
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? "Collapse \(coverage.team.number)" : "Expand \(coverage.team.number)")

                if coverage.isStarred {
                    Image(systemName: "star.fill").foregroundStyle(.yellow)
                        .accessibilityLabel("Starred")
                }
                Text(coverage.team.number)
                    .fontWeight(.semibold)
                    .monospacedDigit()
                    .fixedSize()
                if let name = coverage.team.name, !name.isEmpty {
                    Text(name)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 10)
                Text(coverage.statusSummary)
                    .font(.callout)
                    .foregroundStyle(coverage.group == .gap ? .orange : .secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isSelected ? Theme.selection.opacity(0.24) : Color.clear)
                    .padding(.horizontal, 8)
            )
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                teamCoverageSelection = [coverage.id]
                if isExpanded { expandedTeams.remove(coverage.id) }
                else { expandedTeams.insert(coverage.id) }
            }
            .onTapGesture {
                teamCoverageSelection = [coverage.id]
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    if !coverage.savedClips.isEmpty {
                        ForEach(coverage.savedClips) { clip in
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                Text(clip.title)
                                    .fontWeight(.medium)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 8)
                                Text("Saved offline · \(Format.clock(clip.end - clip.start))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                            }
                        }
                    }

                    let pickedIDs = recommendation?.pickedMatchIDs ?? []
                    if coverage.allMatches.isEmpty {
                        HStack(spacing: 8) {
                            Text("No played Override matches found yet.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 8)
                            Button("Find Another Event…") {
                                appearancesTeam = TeamLookupTarget(number: coverage.team.number)
                            }
                            .controlSize(.small)
                            .fixedSize()
                        }
                    } else {
                        ForEach(coverage.allMatches) { match in
                            let isPicked = pickedIDs.contains(match.id)
                            HStack(spacing: 8) {
                                ReadinessDot(state: match.readinessState)
                                Text(Labels.show(match.label))
                                    .fontWeight(.semibold)
                                    .fixedSize()
                                Text(match.eventName)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                if isPicked {
                                    Text("Picked")
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(Color.accentColor.opacity(0.16), in: Capsule())
                                        .fixedSize()
                                }
                                Spacer(minLength: 8)
                                if match.isReady {
                                    Button("Preview") { previewMatches([match.id]) }
                                        .controlSize(.small)
                                        .fixedSize()
                                    Button(isPicked ? "Remove" : "Include") {
                                        Task {
                                            if isPicked { await scouting.removeMatch(match.id) }
                                            else { await scouting.includeMatch(match.id) }
                                        }
                                    }
                                    .controlSize(.small)
                                    .fixedSize()
                                } else {
                                    Button("Set Position…") { positionMatch = match }
                                        .controlSize(.small)
                                        .fixedSize()
                                }
                            }
                        }
                        if coverage.group == .gap {
                            HStack {
                                Spacer()
                                Button("Find Another Event…") {
                                    appearancesTeam = TeamLookupTarget(number: coverage.team.number)
                                }
                                .controlSize(.small)
                                .fixedSize()
                            }
                        }
                    }
                }
                .padding(10)
                .softCard(radius: 8)
                .padding(.leading, 36)
                .padding(.trailing, 16)
                .padding(.bottom, 8)
            }

            Divider()
                .padding(.leading, 16)
        }
    }

    @ViewBuilder
    private func matchesTable(_ plan: ScoutingPlan) -> some View {
        if discovery == nil || discovery?.status == "idle" {
            ContentUnavailableView {
                Label("Find Past Same-Season Matches", systemImage: "magnifyingglass")
            } description: {
                Text("Find 2026–2027 Override matches for these \(Format.plural(plan.opponentTeams.count, "opponent team", "opponent teams")), including events outside your library.")
            } actions: {
                Button("Find Past Matches") {
                    Task { await scouting.startDiscovery() }
                }
                .disabled(plan.program == VEXProgram.viqrc.rawValue)
                .buttonStyle(.glassProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let inLibrarySKUs = Set((discovery?.events ?? []).filter(\.inLibrary).map(\.sku))
            Table(filteredMatches, selection: $matchSelection, columnCustomization: $matchColumns) {
                TableColumn("Event") { match in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(match.eventName).lineLimit(1)
                        Text(match.eventSku).font(.caption).foregroundStyle(.secondary)
                    }.padding(.vertical, 4)
                }.width(min: 170, ideal: 250).customizationID("event")

                TableColumn("Match") { match in
                    Text(Labels.show(match.label)).fontWeight(.semibold)
                }.width(min: 60, ideal: 80, max: 110).customizationID("match")

                TableColumn("Division") { match in
                    Text(match.division).foregroundStyle(.secondary)
                }.width(min: 80, ideal: 120).customizationID("division")

                TableColumn("Red Alliance") { match in
                    AllianceCell(alliance: match.red, opponent: match.blue)
                }.width(min: 165, ideal: 220).customizationID("red")

                TableColumn("Blue Alliance") { match in
                    AllianceCell(alliance: match.blue, opponent: match.red)
                }.width(min: 165, ideal: 220).customizationID("blue")

                TableColumn("Opponents") { match in
                    teamLinks(match.opponentTeams, plan: plan)
                }.width(min: 95, ideal: 130).customizationID("opponents")

                TableColumn("Readiness") { match in
                    HStack(spacing: 6) {
                        ReadinessDot(state: match.readinessState)
                        Text(match.readinessState?.shortLabel ?? "Scheduled")
                            .font(.callout)
                            .foregroundStyle(match.isReady ? .primary : .secondary)
                    }
                    .help(match.readinessReason ?? match.timing ?? "")
                }.width(min: 105, ideal: 135).customizationID("readiness")

                TableColumn("Library") { match in
                    let inLib = inLibrarySKUs.contains(match.eventSku)
                    Text(inLib ? "On This Mac" : "Outside library")
                        .font(.callout)
                        .foregroundStyle(inLib ? .primary : .secondary)
                }.width(min: 95, ideal: 120).customizationID("library")
            }
            .overlay {
                if filteredMatches.isEmpty {
                    let message = discovery?.isRunning == true
                        ? "Scanning competitions for played matches…"
                        : "No played matches matched the current search or filter."
                    ContentUnavailableView("No Played Matches", systemImage: "sportscourt", description: Text(message))
                        .allowsHitTesting(false)
                }
            }
            .tableStyle(.inset(alternatesRowBackgrounds: true))
            .mutedSelection()
            .background(TablePersistence(name: "ScoutingMatchesTable.v2"))
            .contextMenu(forSelectionType: String.self) { ids in
                let chosen = allPlayedMatches.filter { ids.contains($0.id) }
                if chosen.contains(where: \.isReady) {
                    Button("Review & Download…") {
                        downloadConfig = DownloadSheetConfig(matches: chosen)
                    }
                    Divider()
                }
                if let id = ids.first, ids.count == 1, let match = allPlayedMatches.first(where: { $0.id == id }) {
                    let parentEvent = discovery?.events.first(where: { $0.sku == match.eventSku })
                    let isPicked = recommendation?.pickedMatchIDs.contains(match.id) ?? false
                    Button("Preview") { previewMatches(ids) }
                        .disabled(!match.isReady)
                    Button("Open in Browser") { openMatchInBrowser(match) }
                        .disabled(match.url == nil)
                    if let existing = existingClip(for: match.id) {
                        Button("Show in Downloads") { openDownloads(existing.id) }
                    }
                    if match.isReady {
                        Button(isPicked ? "Remove from Picks" : "Include in Picks") {
                            Task {
                                if isPicked { await scouting.removeMatch(match.id) }
                                else { await scouting.includeMatch(match.id) }
                            }
                        }
                    }
                    Divider()
                    Button("Set Video Position…") { positionMatch = match }
                    if let parentEvent {
                        Button("Add Recording Link…") {
                            recordingSheet = RecordingSheetConfig(event: parentEvent, initialURL: match.url)
                        }
                    }
                    Button("Try Again") { Task { await scouting.recheckEvent(sku: match.eventSku) } }
                    Divider()
                    Button("View Results") { openVEXResults(sku: match.eventSku) }
                    Button("Open Event in Library") { openEvent(match.eventSku) }
                    Button("Copy Match ID") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(match.id, forType: .string)
                    }
                }
            } primaryAction: { ids in
                previewMatches(ids)
            }
            .onKeyPress(.space) {
                guard selectedMatch?.isReady == true else { return .ignored }
                previewMatches(matchSelection)
                return .handled
            }
            .onKeyPress(.return) {
                previewMatches(matchSelection)
                return .handled
            }
            .onExitCommand { matchSelection = [] }
        }
    }

    @ViewBuilder
    private func competitionsList(_ plan: ScoutingPlan) -> some View {
        let played = filteredEvents.filter { $0.status == "played" }
        let regOnly = filteredEvents.filter { $0.status == "registered_only" }
        let loadingEv = filteredEvents.filter { $0.status == "loading" }
        let failedEv = filteredEvents.filter { $0.status == "failed" }

        if filteredEvents.isEmpty {
            ContentUnavailableView(
                discovery?.status == "idle" || discovery == nil ? "No Competitions Scanned Yet" : "No Matching Competitions",
                systemImage: "calendar",
                description: Text(discovery?.status == "idle" || discovery == nil
                                  ? "Run Find Past Matches to discover Override competitions for \(plan.opponentTeams.count) opponents."
                                  : "Try clearing the search box.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(selection: $eventSelection) {
                if !played.isEmpty {
                    Section("Played Matches Found (\(played.count))") {
                        ForEach(played) { competitionRow($0).tag($0.sku) }
                    }
                }
                if !regOnly.isEmpty {
                    Section("Registered Only — No Played Matches Yet (\(regOnly.count))") {
                        ForEach(regOnly) { competitionRow($0).tag($0.sku) }
                    }
                }
                if !loadingEv.isEmpty {
                    Section("Checking Schedules (\(loadingEv.count))") {
                        ForEach(loadingEv) { competitionRow($0).tag($0.sku) }
                    }
                }
                if !failedEv.isEmpty {
                    Section("Couldn’t Check (\(failedEv.count))") {
                        ForEach(failedEv) { competitionRow($0).tag($0.sku) }
                    }
                }
            }
            .contextMenu(forSelectionType: String.self) { ids in
                if let sku = ids.first, ids.count == 1, let ev = filteredEvents.first(where: { $0.sku == sku }) {
                    Button(ev.replayStatus == "not_checked" ? "Check Replay" : "Try Again") {
                        Task { await scouting.recheckEvent(sku: ev.sku) }
                    }
                    .disabled(ev.status == "loading" || scouting.busyEventSKUs.contains(ev.sku))
                    Button("Add Recording Link…") {
                        recordingSheet = RecordingSheetConfig(event: ev, initialURL: ev.replayCandidates?.first?.url)
                    }
                    Divider()
                    Button("View Results") { openVEXResults(sku: sku) }
                    Button("Open Event in Library") { openEvent(sku) }
                    if failedEv.contains(where: { $0.sku == sku }) {
                        Button("Retry Failed Scan") { Task { await scouting.startDiscovery(retryFailedOnly: true) } }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func competitionRow(_ event: ScoutingDiscoveredEvent) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(event.name)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                if scouting.busyEventSKUs.contains(event.sku) {
                    ProgressView().controlSize(.mini)
                }
                if event.inLibrary {
                    Text("On This Mac")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                } else {
                    Text("Outside library")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
            HStack(spacing: 8) {
                Text(event.sku).font(.caption.monospaced()).foregroundStyle(.secondary).fixedSize()
                if let start = event.start?.prefix(10) {
                    Text(Format.dayName(String(start))).font(.callout).foregroundStyle(.secondary).fixedSize()
                }
                if let loc = event.location, !loc.isEmpty {
                    Text(loc).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if event.status == "played" {
                HStack(spacing: 8) {
                    Text("\(Format.plural(event.playedMatchCount, "played match", "played matches")) · \(replaySummaryText(for: event))")
                        .font(.callout)
                        .fixedSize()
                    if !event.playedOpponents.isEmpty {
                        Text("· \(event.playedOpponents.joined(separator: ", "))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            } else if event.status == "registered_only" {
                let opps = event.registeredOpponents.isEmpty ? "No played matches yet" : "Registered opponents: \(event.registeredOpponents.joined(separator: ", "))"
                Text("Registration known · \(opps)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else if event.status == "loading" {
                Text("Checking event divisions, matches, and replays…").font(.callout).foregroundStyle(.secondary)
            } else if let err = event.error {
                Text(err).font(.callout).foregroundStyle(.orange).lineLimit(2)
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func rosterTable(_ plan: ScoutingPlan) -> some View {
        Table(filteredRows, selection: $selection, sortOrder: $sort, columnCustomization: $columns) {
            TableColumn("Priority", value: \.statusRank) { row in
                HStack(spacing: 6) {
                    if row.isStarred {
                        Image(systemName: "star.fill").foregroundStyle(.yellow)
                            .accessibilityLabel("Starred")
                    }
                    Text(row.statusLabel)
                        .foregroundStyle(row.isMyTeam ? Color.accentColor : .secondary)
                }
            }.width(min: 80, ideal: 105, max: 140).customizationID("priority")

            TableColumn("Team", value: \.number) { row in
                Text(row.number).fontWeight(.semibold).monospacedDigit().padding(.vertical, 6)
            }.width(min: 75, ideal: 95, max: 130).customizationID("team")

            TableColumn("Past Matches", value: \.historyRank) { row in
                Text(row.historyLabel)
                    .foregroundStyle((row.playedMatchCount ?? 0) > 0 ? .primary : .secondary)
            }.width(min: 95, ideal: 125, max: 160).customizationID("history")

            TableColumn("Name", value: \.name, comparator: OptionalLastComparator<String>()) { row in
                Text(row.name ?? "—").foregroundStyle(row.name == nil ? .secondary : .primary)
            }.width(min: 140, ideal: 210).customizationID("name")

            TableColumn("Organization", value: \.organization, comparator: OptionalLastComparator<String>()) { row in
                Text(row.organization ?? "—").foregroundStyle(row.organization == nil ? .secondary : .primary)
            }.width(min: 140, ideal: 210).customizationID("organization")

            TableColumn("Location", value: \.location, comparator: OptionalLastComparator<String>()) { row in
                Text(row.location ?? "—").foregroundStyle(row.location == nil ? .secondary : .primary)
            }.width(min: 120, ideal: 180).customizationID("location")
        }
        .overlay {
            if filteredRows.isEmpty {
                ContentUnavailableView(
                    "No Matching Teams",
                    systemImage: "magnifyingglass",
                    description: Text("Try clearing the search or choosing All in the roster filter.")
                ).allowsHitTesting(false)
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .mutedSelection()
        .background(TablePersistence(name: "ScoutingRosterTable.v1"))
        .contextMenu(forSelectionType: String.self) { ids in
            rowContextMenu(ids, plan: plan)
        }
        .onExitCommand { selection = [] }
    }

    @ViewBuilder
    private func scoutingInspector(_ plan: ScoutingPlan) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let pick = selectedSuggestedPick {
                    let match = pick.match
                    InspectorHeading(title: Labels.show(match.label), subtitle: match.eventName)
                    InspectorFacts([
                        ("Origin", pick.isManual ? "Pinned by you" : (pick.origin == .extraStarred ? "Extra starred match" : "Coverage pick")),
                        ("Why Picked", pick.reason),
                        ("Estimated Time", "\(Int(pick.estimatedMinutes)) minutes"),
                        ("Status", pick.clipStatusLabel),
                        ("Timing", match.timing ?? ""),
                        ("Position", match.isReady ? match.timestamp.map(Format.clock) ?? "" : ""),
                        ("Event SKU", match.eventSku),
                        ("Division", match.division),
                        ("Opponents", match.opponentTeams.joined(separator: ", "))
                    ])
                    InspectorSection("Alliances") {
                        VStack(spacing: 8) {
                            AllianceCell(alliance: match.red, opponent: match.blue)
                            AllianceCell(alliance: match.blue, opponent: match.red)
                        }
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading).softCard()
                    }
                    if !match.opponentTeams.isEmpty {
                        teamLinks(match.opponentTeams, plan: plan)
                    }
                    InspectorSection("Actions") {
                        WrapLayout(spacing: 8, lineSpacing: 8) {
                            if match.isReady {
                                Button("Preview") { previewMatches([match.id]) }.inspectorButton()
                                Button("Download…") {
                                    downloadConfig = DownloadSheetConfig(matches: [match])
                                }.inspectorButton()
                            }
                            if match.url != nil {
                                Button("Open in Browser") { openMatchInBrowser(match) }.inspectorButton()
                            }
                            if let existing = existingClip(for: match.id) {
                                Button("Show in Downloads") { openDownloads(existing.id) }.inspectorButton()
                            }
                            Button("Swap Match…") { swapTarget = pick }.inspectorButton()
                            Button("Remove from Picks") {
                                Task { await scouting.removeMatch(pick.id) }
                            }.inspectorButton()
                            Button("Set Video Position…") { positionMatch = match }.inspectorButton()
                            Button("Open Event in Library") { openEvent(match.eventSku) }.inspectorButton()
                        }
                    }
                } else if let coverage = selectedTeamCoverage {
                    InspectorHeading(title: coverage.team.number, subtitle: coverage.team.name ?? "Roster Opponent")
                    InspectorFacts([
                        ("Coverage", coverage.group.title),
                        ("Summary", coverage.statusSummary),
                        ("Saved Clips", "\(coverage.savedClips.count)"),
                        ("Selected Picks", "\(coverage.selectedMatches.count)"),
                        ("Ready Replays", "\(coverage.readyMatches.count)"),
                        ("All Played", "\(coverage.allMatches.count)")
                    ])
                    if !coverage.readyMatches.isEmpty {
                        let pickedIDs = recommendation?.pickedMatchIDs ?? []
                        InspectorSection("Ready Matches") {
                            ForEach(coverage.readyMatches.prefix(6)) { match in
                                let isPicked = pickedIDs.contains(match.id)
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(spacing: 6) {
                                        Text(Labels.show(match.label))
                                            .fontWeight(.semibold)
                                            .fixedSize()
                                        Text("· \(match.eventName)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Spacer(minLength: 0)
                                    }
                                    WrapLayout(spacing: 6, lineSpacing: 6) {
                                        Button("Preview") { previewMatches([match.id]) }.controlSize(.small)
                                        Button(isPicked ? "Remove" : "Include") {
                                            Task {
                                                if isPicked { await scouting.removeMatch(match.id) }
                                                else { await scouting.includeMatch(match.id) }
                                            }
                                        }.controlSize(.small)
                                    }
                                }
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .softCard(radius: 8)
                            }
                        }
                    }
                    InspectorSection("Actions") {
                        WrapLayout(spacing: 8, lineSpacing: 8) {
                            Button(coverage.isStarred ? "Unstar" : "Star Team") {
                                Task { await scouting.toggleStar(team: coverage.team.number) }
                            }.inspectorButton()
                            if coverage.group == .gap {
                                Button("Find Another Event…") {
                                    appearancesTeam = TeamLookupTarget(number: coverage.team.number)
                                }.inspectorButton()
                            }
                            Button("Show All in Past Matches") {
                                activeTab = .matches
                                matchScope = "all"
                                search = coverage.team.number
                            }.inspectorButton()
                        }
                    }
                } else if let match = selectedMatch {
                    let isPicked = recommendation?.pickedMatchIDs.contains(match.id) ?? false
                    let parentEvent = discovery?.events.first(where: { $0.sku == match.eventSku })
                    InspectorHeading(title: Labels.show(match.label), subtitle: match.eventName)
                    InspectorFacts([
                        ("Readiness", match.readinessState?.label ?? "Scheduled"),
                        ("Timing", match.timing ?? ""),
                        ("Position", match.isReady ? match.timestamp.map(Format.clock) ?? "" : ""),
                        ("Event SKU", match.eventSku),
                        ("Division", match.division),
                        ("Field", match.field ?? "")
                    ])
                    if !match.opponentTeams.isEmpty {
                        teamLinks(match.opponentTeams, plan: plan)
                    }
                    if let reason = match.readinessReason, !reason.isEmpty, !match.isReady {
                        Text(reason)
                            .font(.callout)
                            .foregroundStyle(match.readinessState == .couldNotCheck || match.readinessState == .unavailable ? .orange : .secondary)
                            .textSelection(.enabled)
                    }
                    InspectorSection("Alliances") {
                        VStack(spacing: 8) {
                            AllianceCell(alliance: match.red, opponent: match.blue)
                            AllianceCell(alliance: match.blue, opponent: match.red)
                        }
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading).softCard()
                    }
                    InspectorSection("Playback & Recovery") {
                        WrapLayout(spacing: 8, lineSpacing: 8) {
                            if match.isReady {
                                Button("Preview") { previewMatches([match.id]) }.inspectorButton()
                                Button("Download…") {
                                    downloadConfig = DownloadSheetConfig(matches: [match])
                                }.inspectorButton()
                                Button(isPicked ? "Remove from Picks" : "Include in Picks") {
                                    Task {
                                        if isPicked { await scouting.removeMatch(match.id) }
                                        else { await scouting.includeMatch(match.id) }
                                    }
                                }.inspectorButton()
                            }
                            if match.url != nil {
                                Button("Open in Browser") { openMatchInBrowser(match) }.inspectorButton()
                            }
                            if let existing = existingClip(for: match.id) {
                                Button("Show in Downloads") { openDownloads(existing.id) }.inspectorButton()
                            }
                            Button("Set Video Position…") { positionMatch = match }.inspectorButton()
                            if let parentEvent {
                                Button("Add Recording Link…") {
                                    recordingSheet = RecordingSheetConfig(event: parentEvent, initialURL: match.url)
                                }.inspectorButton()
                            }
                            Button(parentEvent?.replayStatus == "not_checked" ? "Check Replay" : "Try Again") {
                                Task { await scouting.recheckEvent(sku: match.eventSku) }
                            }
                            .inspectorButton()
                            .disabled(scouting.busyEventSKUs.contains(match.eventSku))
                            Button("View Results") { openVEXResults(sku: match.eventSku) }.inspectorButton()
                            Button("Open Event in Library") { openEvent(match.eventSku) }.inspectorButton()
                        }
                    }
                } else if let ev = selectedDiscoveredEvent {
                    InspectorHeading(title: ev.name, subtitle: ev.sku)
                    InspectorFacts([
                        ("Status", ev.status == "played" ? "Played matches found" : ev.status == "registered_only" ? "Registered only" : ev.status.capitalized),
                        ("Replays", replaySummaryText(for: ev)),
                        ("Library", ev.inLibrary ? "On This Mac" : "Outside library"),
                        ("Played Matches", "\(ev.playedMatchCount)"),
                        ("Location", ev.location ?? ""),
                        ("Opponents", (ev.playedOpponents.isEmpty ? ev.registeredOpponents : ev.playedOpponents).joined(separator: ", "))
                    ])
                    if let err = ev.error {
                        Text(err).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                    }
                    if let replayErrors = ev.replayErrors, !replayErrors.isEmpty {
                        ForEach(replayErrors, id: \.self) { msg in
                            Text(msg).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                        }
                    }
                    if let candidates = ev.replayCandidates, !candidates.isEmpty {
                        InspectorSection("Detected Recording Links") {
                            ForEach(candidates) { cand in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(cand.label).font(.callout.weight(.medium)).lineLimit(2)
                                    Text(cand.url).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                    if let err = cand.error {
                                        Text(err).font(.caption).foregroundStyle(.orange)
                                    }
                                    WrapLayout(spacing: 6, lineSpacing: 6) {
                                        Button("Add / Line Up…") {
                                            recordingSheet = RecordingSheetConfig(event: ev, initialURL: cand.url)
                                        }.controlSize(.small)
                                        if let link = URL(string: cand.url) {
                                            Button("Open in Browser") { NSWorkspace.shared.open(link) }.controlSize(.small)
                                        }
                                    }
                                }
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .softCard(radius: 8)
                            }
                        }
                    }
                    InspectorSection("Recovery Actions") {
                        WrapLayout(spacing: 8, lineSpacing: 8) {
                            Button(ev.replayStatus == "not_checked" ? "Check Replay" : "Try Again") {
                                Task { await scouting.recheckEvent(sku: ev.sku) }
                            }
                            .inspectorButton()
                            .disabled(ev.status == "loading" || scouting.busyEventSKUs.contains(ev.sku))
                            Button("Add Recording Link…") {
                                recordingSheet = RecordingSheetConfig(event: ev, initialURL: ev.replayCandidates?.first?.url)
                            }.inspectorButton()
                            Button("View Results") { openVEXResults(sku: ev.sku) }.inspectorButton()
                            Button("Open Event in Library") { openEvent(ev.sku) }.inspectorButton()
                            if ev.status == "failed" {
                                Button("Retry Failed Scan") { Task { await scouting.startDiscovery(retryFailedOnly: true) } }.inspectorButton()
                            }
                        }
                    }
                } else if let team = selectedTeam {
                    let count = discovery?.playedCountByTeam[team.number.uppercased()]
                    let readyCount = discovery?.readyCountByTeam[team.number.uppercased()] ?? 0
                    InspectorHeading(title: team.number, subtitle: team.name ?? "Roster Team")
                    InspectorFacts([
                        ("Status", plan.isMyTeam(team.number) ? "My Team" : (plan.isStarred(team.number) ? "Starred" : "Opponent")),
                        ("Organization", team.organization ?? ""),
                        ("Location", team.location ?? ""),
                        ("Program", plan.program),
                        ("Season", plan.season),
                        ("Played Matches", count.map(String.init) ?? (discovery?.status == "idle" || discovery == nil ? "Not scanned" : "0")),
                        ("Ready to Preview", discovery?.status == "idle" || discovery == nil ? "Not scanned" : "\(readyCount)")
                    ])
                    if discovery != nil, discovery?.status != "idle", readyCount == 0,
                       !(plan.excludeMyTeamFromCoverage && plan.isMyTeam(team.number)) {
                        InspectorSection("Missing Footage Recovery") {
                            Text("No ready-to-preview match was found for \(team.number) in this scan.")
                                .font(.callout).foregroundStyle(.secondary)
                            Button("Find Another Event…") {
                                appearancesTeam = TeamLookupTarget(number: team.number)
                            }.inspectorButton()
                        }
                    }
                    InspectorSection("Priority") {
                        WrapLayout(spacing: 8, lineSpacing: 8) {
                            Button(plan.isStarred(team.number) ? "Unstar" : "Star Team") {
                                Task { await scouting.toggleStar(team: team.number) }
                            }.inspectorButton()

                            Button(plan.isMyTeam(team.number) ? "Clear My Team" : "Set as My Team") {
                                Task { await scouting.setMyTeam(plan.isMyTeam(team.number) ? nil : team.number) }
                            }.inspectorButton()
                        }
                    }
                } else {
                    InspectorHeading(title: plan.name, subtitle: "\(plan.program) · \(plan.season)")
                    InspectorFacts([
                        ("Target Event", plan.targetEvent?.sku ?? "Unlinked"),
                        ("Teams", "\(plan.teams.count)"),
                        ("Opponents", "\(plan.opponentTeams.count)"),
                        ("Starred", "\(plan.starredTeams.count)"),
                        ("My Team", plan.myTeam ?? "Not set"),
                        ("Source", plan.rosterSource.uppercased()),
                        ("Revision", "\(plan.rosterRevision)")
                    ])
                    if let discovery, discovery.status != "idle" {
                        InspectorSection("Match Discovery & Recommendations") {
                            let rec = recommendation
                            InspectorFacts([
                                ("Status", discovery.status.capitalized),
                                ("Competitions", "\(discovery.playedEvents.count) played, \(discovery.registeredOnlyEvents.count) registered only"),
                                ("Played Matches", "\(discovery.allPlayedMatches.count)"),
                                ("Ready to Preview", "\(discovery.readyMatches.count)"),
                                ("Suggested Picks", rec.map { "\($0.picks.count) (\(Int($0.estimatedMinutes)) min)" } ?? "0"),
                                ("Covered Opponents", rec.map { "\($0.totalCoveredTeams.count) of \($0.totalOpponentCount)" } ?? "0"),
                                ("Missing Footage", "\(discovery.uncoveredOpponents(for: plan).count) teams"),
                                ("Resolved Teams", "\(discovery.resolvedTeamCount) of \(discovery.scanTeamCount ?? discovery.opponentCount)")
                            ])
                            if !discovery.unresolvedTeams.isEmpty {
                                Text("Unresolved: \(discovery.unresolvedTeams.joined(separator: ", "))")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    }
                    InspectorSection("Viewing Budget & Priorities") {
                        Stepper(
                            "\(plan.viewingBudgetMinutes) minutes",
                            value: Binding(
                                get: { plan.viewingBudgetMinutes },
                                set: { newVal in Task { await scouting.setViewingBudget(newVal) } }
                            ),
                            in: 5...120,
                            step: 5
                        )
                        Toggle(
                            "Exclude My Team from opponent coverage",
                            isOn: Binding(
                                get: { plan.excludeMyTeamFromCoverage },
                                set: { newVal in Task { await scouting.setExcludeMyTeam(newVal) } }
                            )
                        )
                        .toggleStyle(.switch)
                        .disabled(plan.myTeam == nil)
                    }
                    InspectorSection("Actions") {
                        WrapLayout(spacing: 8, lineSpacing: 8) {
                            if plan.targetEvent != nil {
                                Button("Refresh Roster…") { refreshTarget = plan }.inspectorButton()
                            }
                            Button("Edit Roster…") {
                                reviewSheet = ReviewSheetConfig(existing: plan, initialText: "", initialFormat: nil)
                            }.inspectorButton()
                        }
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .inspectorColumnWidth(min: 280, ideal: 340, max: 460)
    }

    @ViewBuilder
    private func rowContextMenu(_ ids: Set<String>, plan: ScoutingPlan) -> some View {
        if let first = ids.first, ids.count == 1 {
            Button(plan.isStarred(first) ? "Unstar Team" : "Star Team") {
                Task { await scouting.toggleStar(team: first) }
            }
            Button(plan.isMyTeam(first) ? "Clear My Team" : "Set as My Team") {
                Task { await scouting.setMyTeam(plan.isMyTeam(first) ? nil : first) }
            }
            Divider()
        }
        Button("Copy Team Number") {
            let text = ids.sorted().joined(separator: "\n")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }.disabled(ids.isEmpty)
    }

    private var sortChoices: [String: KeyPathComparator<ScoutingRosterRow>] {
        [
            "priority": KeyPathComparator(\.statusRank),
            "team": KeyPathComparator(\.number),
            "history": KeyPathComparator(\.historyRank),
            "name": KeyPathComparator(\.name, comparator: OptionalLastComparator<String>()),
            "organization": KeyPathComparator(\.organization, comparator: OptionalLastComparator<String>()),
            "location": KeyPathComparator(\.location, comparator: OptionalLastComparator<String>())
        ]
    }

    private func summaryText(for plan: ScoutingPlan) -> String {
        var parts = [
            Format.plural(plan.teams.count, "team", "teams"),
            Format.plural(plan.starredTeams.count, "starred", "starred")
        ]
        if let mine = plan.myTeam {
            parts.append("My Team: \(mine)")
        }
        parts.append("Revision \(plan.rosterRevision)")
        return parts.joined(separator: " · ")
    }

    private func openNewPlan() {
        reviewSheet = ReviewSheetConfig(existing: nil, initialText: "", initialFormat: nil)
    }

    private func openEventPicker(_ mode: EventPickerMode) {
        pickerInitialMode = mode
        chooseTeamEvent = true
    }

    private func replaySummaryText(for event: ScoutingDiscoveredEvent) -> String {
        let ready = event.readyMatchCount ?? event.matches.filter(\.isReady).count
        let needs = event.needsTimingCount ?? event.matches.filter { $0.readinessState == .needsTiming }.count
        switch event.replayStatus {
        case "not_checked":
            return ready > 0 ? "\(ready) ready · More replays to check" : "Replay not checked"
        case "ready":
            return "\(ready) of \(event.playedMatchCount) ready"
        case "partial":
            return "\(ready) ready" + (needs > 0 ? ", \(needs) need timing" : "")
        case "needs_timing":
            return "\(needs) need timing"
        case "error":
            return "Couldn’t check replays"
        case "unavailable":
            return "Recording unavailable"
        default:
            return ready > 0 ? "\(ready) ready" : "No replay found"
        }
    }

    private func openWatchQueue(_ plan: ScoutingPlan) {
        guard let client = scouting.client ?? library.client else { return }
        let savedByMatch = Dictionary(library.clips.compactMap { clip -> (String, Clip)? in
            guard clip.status == "ready", clip.bytes > 0,
                  let id = ScoutingRecommender.canonicalClipMatchID(clip) else { return nil }
            return (id.uppercased(), clip)
        }, uniquingKeysWith: { first, _ in first })
        let saved = ScoutingWatchProgress.read(planID: plan.id)
        let played = allPlayedMatches
        let picks = recommendation?.picks.map(\.match) ?? []
        let matches = Dictionary((picks + played).map { ($0.id.uppercased(), $0) },
                                 uniquingKeysWith: { first, _ in first })
        let opponents = Set(plan.opponentTeams.map { $0.number.uppercased() })
        let coveredOffline = played.filter { match in
            savedByMatch[match.id.uppercased()] != nil
                && !opponents.isDisjoint(with: match.opponentTeams.map { $0.uppercased() })
        }
        let excluded = Set(plan.excludedMatchKeys.map { $0.uppercased() })
        var seen = Set<String>()
        let entries: [ScoutingWatchEntry] = (saved.order + (picks + coveredOffline).map(\.id))
            .compactMap { rawID in
                let id = rawID.uppercased()
                guard !excluded.contains(id), seen.insert(id).inserted else { return nil }
                let match = matches[id]
                let clip = savedByMatch[id]
                let playback = clip.map { Playback(id: $0.id, title: $0.title, url: client.videoURL(clipID: $0.id)) }
                let preview: PreviewItem?
                if let match, match.isReady, let url = match.url, let target = match.timestamp,
                   let port = client.baseURL.port {
                    preview = PreviewItem(title: match.eventName, url: url, target: target, port: port)
                } else {
                    preview = nil
                }
                guard playback != nil || preview != nil else { return nil }
                let title = match.map { "\(Labels.show($0.label)) · \($0.eventName)" } ?? clip?.title ?? id
                return ScoutingWatchEntry(id: id, title: title, playback: playback, preview: preview)
            }
        if !entries.isEmpty { watchQueue = ScoutingWatchQueue(id: plan.id, entries: entries) }
        else { scouting.error = "There are no playable picks in this plan yet." }
    }

    private func previewMatches(_ ids: Set<String>) {
        let pool = (recommendation?.picks.map(\.match) ?? []) + allPlayedMatches
        guard let match = pool.first(where: { ids.contains($0.id) && $0.isReady }),
              let url = match.url,
              let port = (scouting.client ?? library.client)?.baseURL.port else { return }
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

    private func openMatchInBrowser(_ match: ScoutingDiscoveredMatch) {
        guard let url = match.url else { return }
        let item = PreviewItem(title: "", url: url, target: max(0, match.timestamp ?? 0), port: 0)
        if let link = item.recordingURL ?? URL(string: url) {
            NSWorkspace.shared.open(link)
        }
    }

    private func openVEXResults(sku: String) {
        if let plan, let link = vexEventResultsURL(sku: sku, program: plan.program) {
            NSWorkspace.shared.open(link)
        }
    }

    private func teamLinks(_ teams: [String], plan: ScoutingPlan) -> some View {
        WrapLayout(spacing: 8, lineSpacing: 4) {
            ForEach(teams, id: \.self) { team in
                Button(plan.isStarred(team) ? "\(team) ★" : team) {
                    search = ""
                    teamScope = "all"
                    expandedTeams.insert(team)
                    teamCoverageSelection = [team]
                    teamToReveal = team
                    activeTab = .byTeam
                }
                .buttonStyle(.link)
                .accessibilityLabel("View team \(team) in By Team")
            }
        }
    }

    private var selectedPreviewMatch: ScoutingDiscoveredMatch? {
        let match = selectedSuggestedPick?.match ?? selectedMatch
        return match?.isReady == true ? match : nil
    }

    private func reviewDownloads() {
        let matches = currentDownloadCandidates()
        if !matches.isEmpty { downloadConfig = DownloadSheetConfig(matches: matches) }
    }

    private func currentDownloadCandidates() -> [ScoutingDiscoveredMatch] {
        if activeTab == .suggested, !suggestedSelection.isEmpty {
            return filteredSuggestions.filter { suggestedSelection.contains($0.id) && $0.match.isReady }.map(\.match)
        }
        if activeTab == .matches, !matchSelection.isEmpty {
            return filteredMatches.filter { matchSelection.contains($0.id) && $0.isReady }
        }
        return recommendation?.picks.map(\.match).filter(\.isReady) ?? []
    }

    private func existingClip(for matchID: String) -> Clip? {
        let canonical = matchID.uppercased()
        return library.clips.first { clip in
            clip.status != "cancelled" &&
            ScoutingRecommender.canonicalClipMatchID(clip)?.uppercased() == canonical
        }
    }
}

private struct ReadinessDot: View {
    let state: MatchReadiness?

    private var color: Color {
        switch state {
        case .ready: .green
        case .needsTiming, .couldNotCheck: .orange
        case .unavailable: .red
        case .noReplay, .notChecked, .none: .secondary
        }
    }

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 9, height: 9)
            .accessibilityLabel(state?.label ?? "Scheduled")
    }
}

private struct WrapLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var usedWidth: CGFloat = 0
        var totalHeight: CGFloat = 0
        var lineWidth: CGFloat = 0
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if lineWidth > 0 && lineWidth + spacing + size.width > maxWidth + 0.5 {
                usedWidth = max(usedWidth, lineWidth)
                totalHeight += lineHeight + lineSpacing
                lineWidth = size.width
                lineHeight = size.height
            } else {
                lineWidth = lineWidth == 0 ? size.width : lineWidth + spacing + size.width
                lineHeight = max(lineHeight, size.height)
            }
        }
        usedWidth = max(usedWidth, lineWidth)
        if !subviews.isEmpty { totalHeight += lineHeight }
        let finalWidth = maxWidth.isFinite ? min(usedWidth, maxWidth) : usedWidth
        return CGSize(width: finalWidth, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX + 0.5 {
                x = bounds.minX
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}
