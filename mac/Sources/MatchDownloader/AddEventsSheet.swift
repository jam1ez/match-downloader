import SwiftUI
import MatchCore

private enum AddEventsTab: String, CaseIterable, Identifiable {
    case search = "Search"
    case myTeam = "My Team"
    var id: String { rawValue }
}

private enum AddProgramFilter: String, CaseIterable, Identifiable {
    case all = ""
    case v5rc = "V5RC"
    case viqrc = "VIQRC"
    case vurc = "VURC"
    case vairc = "VAIRC"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .all: "All Programs"
        case .v5rc: "V5RC"
        case .viqrc: "VIQRC"
        case .vurc: "VURC"
        case .vairc: "VAIRC"
        }
    }
}

struct AddEventsSheet: View {
    @Bindable var events: EventStore
    let openEvent: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage(MyTeamPreference.numberKey) private var savedTeamNumber = ""
    @AppStorage(MyTeamPreference.programKey) private var savedTeamProgram = VEXProgram.v5rc.rawValue

    @State private var tab: AddEventsTab = .search
    @State private var query = ""
    @State private var programFilter: AddProgramFilter = .all
    @State private var initializedProgramFilter = false
    @FocusState private var searchFocused: Bool

    @State private var searchResults: [ScoutingEventOption] = []
    @State private var searchWarning: String?
    @State private var searchMode = ""
    @State private var unresolvedSkus: [String] = []
    @State private var searching = false
    @State private var searchTask: Task<Void, Never>?

    @State private var teamNumber = ""
    @State private var teamProgram = VEXProgram.v5rc.rawValue
    @State private var teamResult: ScoutingTeamEventsResponse?
    @State private var teamLoading = false
    @State private var teamTask: Task<Void, Never>?
    @State private var editingTeam = false

    @State private var addingSKUs: Set<String> = []
    @State private var addedSKUs: Set<String> = []
    @State private var addingAll = false
    @State private var statusMessage: String?
    @State private var error: String?

    private var savedSKUs: Set<String> {
        var set = Set(events.catalogue.filter(\.saved).map { $0.sku.uppercased() })
        if let worlds = events.worlds {
            for item in worlds.events where item.saved == true {
                set.insert(item.sku.uppercased())
            }
        }
        set.formUnion(addedSKUs)
        return set
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var directSKUs: [String] {
        EventCodeParser.extractDirectSKUs(from: trimmedQuery)
    }

    private var localMatches: [ScoutingEventOption] {
        let q = trimmedQuery
        let skus = directSKUs
        let tokens = q.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        var bySKU: [String: ScoutingEventOption] = [:]

        func programForSKU(_ sku: String) -> String {
            let parts = sku.uppercased().split(separator: "-")
            guard parts.count > 1 else { return "V5RC" }
            switch parts[1] {
            case "IQ", "VIQC", "VIQRC": return "VIQRC"
            case "U", "VURC": return "VURC"
            case "AI", "VAIC", "VAIRC": return "VAIRC"
            default: return "V5RC"
            }
        }

        func includeIfMatches(sku rawSKU: String, name: String, program: String, start: String?, end: String?) {
            let sku = rawSKU.uppercased()
            guard bySKU[sku] == nil else { return }
            if !skus.isEmpty {
                guard skus.contains(sku) else { return }
            } else {
                if programFilter != .all && program != programFilter.rawValue { return }
                if !q.isEmpty {
                    let haystack = "\(name) \(sku) \(program)".lowercased()
                    guard tokens.allSatisfy({ haystack.contains($0) }) else { return }
                }
            }
            bySKU[sku] = ScoutingEventOption(
                targetEvent: TargetEventRef(sku: sku, name: name, start: start, end: end),
                program: program
            )
        }

        for item in events.catalogue where item.saved {
            includeIfMatches(sku: item.sku, name: item.name, program: programForSKU(item.sku), start: item.start, end: item.end)
        }
        if let worlds = events.worlds {
            for item in worlds.events {
                includeIfMatches(sku: item.sku, name: item.label, program: item.program, start: item.start, end: item.end)
            }
        }
        for item in events.catalogue where !item.saved {
            includeIfMatches(sku: item.sku, name: item.name, program: programForSKU(item.sku), start: nil, end: nil)
        }

        if !skus.isEmpty {
            return skus.compactMap { bySKU[$0] }
        }
        return Array(bySKU.values).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var displayedSearchResults: [ScoutingEventOption] {
        var combined: [ScoutingEventOption] = []
        var seen = Set<String>()
        for item in searchResults {
            let sku = item.id.uppercased()
            if seen.insert(sku).inserted {
                combined.append(item)
            }
        }
        for item in localMatches {
            let sku = item.id.uppercased()
            if seen.insert(sku).inserted {
                combined.append(item)
            }
        }
        return combined
    }

    private var addableBatchSKUs: [String] {
        var candidates = displayedSearchResults.map { $0.id.uppercased() }
        for sku in unresolvedSkus where !candidates.contains(sku.uppercased()) {
            candidates.append(sku.uppercased())
        }
        let saved = savedSKUs
        return candidates.filter { !saved.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Text("Add Events")
                    .font(.title2.weight(.bold))
                Spacer()
                Picker("Source", selection: $tab) {
                    Text(AddEventsTab.search.rawValue).tag(AddEventsTab.search)
                    Text(savedTeamNumber.isEmpty ? "My Team" : "My Team (\(savedTeamNumber))").tag(AddEventsTab.myTeam)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }

            if tab == .search {
                searchBody
            } else {
                myTeamBody
            }

            if let error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            } else if let statusMessage {
                Text(statusMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                if searching {
                    ProgressView(directSKUs.isEmpty ? "Searching across seasons…" : "Looking up event…")
                        .controlSize(.small)
                } else if teamLoading {
                    ProgressView("Loading team events…")
                        .controlSize(.small)
                } else if addingAll {
                    ProgressView("Adding events…")
                        .controlSize(.small)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 680)
        .frame(minHeight: 460, idealHeight: 540, maxHeight: 680)
        .onAppear {
            if !initializedProgramFilter {
                initializedProgramFilter = true
                if !savedTeamNumber.isEmpty, let match = AddProgramFilter(rawValue: savedTeamProgram) {
                    programFilter = match
                }
            }
            teamNumber = savedTeamNumber
            teamProgram = savedTeamProgram
            searchFocused = true
        }
        .onDisappear {
            searchTask?.cancel()
            teamTask?.cancel()
        }
        .onChange(of: tab) { _, newTab in
            error = nil
            statusMessage = nil
            if newTab == .myTeam, !savedTeamNumber.isEmpty, teamResult == nil, !teamLoading {
                loadSavedTeamEvents()
            } else if newTab == .search {
                searchFocused = true
            }
        }
        .onChange(of: programFilter) {
            guard tab == .search, directSKUs.isEmpty else { return }
            clearRemoteResults()
        }
        .onChange(of: query) {
            error = nil
            statusMessage = nil
            clearRemoteResults()
            if !directSKUs.isEmpty, localMatches.count < directSKUs.count {
                scheduleSearch(immediate: false)
            }
        }
    }

    private func clearRemoteResults() {
        searchTask?.cancel()
        searchResults = []
        searchWarning = nil
        searchMode = ""
        unresolvedSkus = []
        searching = false
    }

    @ViewBuilder
    private var searchBody: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Event name, code (RE-… / VE-…), or links", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit { scheduleSearch(immediate: true) }
                    .accessibilityLabel("Search events by name, event code, or link")
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.background, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline, lineWidth: 1))

            Picker("Program", selection: $programFilter) {
                ForEach(AddProgramFilter.allCases) { item in
                    Text(item.label).tag(item)
                }
            }
            .labelsHidden()
            .frame(width: 125)
            .help("Filter name searches by program (event codes and links match any program)")

            Button("Search") {
                scheduleSearch(immediate: true)
            }
            .disabled(trimmedQuery.isEmpty || searching)
        }

        if let searchWarning, !searchWarning.isEmpty {
            Text(searchWarning)
                .font(.callout)
                .foregroundStyle(.secondary)
        }

        let results = displayedSearchResults
        if results.count > 1 && addableBatchSKUs.count > 1 {
            HStack(spacing: 10) {
                Text("\(Format.plural(results.count, "event", "events")) shown · \(Format.plural(addableBatchSKUs.count, "new event", "new events"))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Add All (\(addableBatchSKUs.count))") {
                    addAll(skus: addableBatchSKUs)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(addingAll || !addingSKUs.isEmpty)
            }
            .padding(.horizontal, 4)
        }

        if trimmedQuery.isEmpty {
            if !savedTeamNumber.isEmpty {
                ContentUnavailableView {
                    Label("Search or Browse My Team", systemImage: "magnifyingglass")
                } description: {
                    Text("Search by event name, paste one or more codes or links, or view \(savedTeamNumber)’s competitions.")
                } actions: {
                    Button("View \(savedTeamNumber) Events") {
                        tab = .myTeam
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "Search VEX Events",
                    systemImage: "calendar.badge.plus",
                    description: Text("Type an event name (like Mecha Mayhem), or paste one or more event codes or links.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if results.isEmpty && unresolvedSkus.isEmpty {
            if searching {
                Spacer()
                HStack {
                    Spacer()
                    ProgressView(directSKUs.isEmpty ? "Searching across seasons…" : "Looking up event…")
                    Spacer()
                }
                Spacer()
            } else if searchMode.isEmpty && directSKUs.isEmpty {
                ContentUnavailableView(
                    "Search VEX Events",
                    systemImage: "magnifyingglass",
                    description: Text("Press Return or click Search to look across seasons.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "No Matching Events",
                    systemImage: "magnifyingglass",
                    description: Text("Try another name, program filter, or paste the event code (`RE-…` or `VE-…`).")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            List {
                if !results.isEmpty {
                    ForEach(results) { option in
                        eventRow(option)
                    }
                }
                if !unresolvedSkus.isEmpty {
                    Section("Not Found in VEX Events (Can Still Try Adding by Code)") {
                        ForEach(unresolvedSkus, id: \.self) { sku in
                            unresolvedRow(sku)
                        }
                    }
                }
            }
            .listStyle(.inset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var myTeamBody: some View {
        if let result = teamResult, !editingTeam {
            HStack(spacing: 10) {
                Label([result.team.number, result.team.name].compactMap { $0 }.joined(separator: " · "), systemImage: "person.crop.circle")
                    .lineLimit(1)
                Spacer()
                Button("Refresh") {
                    loadTeamEvents(number: result.team.number, program: savedTeamProgram)
                }
                .controlSize(.small)
                .disabled(teamLoading)
                Button("Change Team…") {
                    teamNumber = result.team.number
                    teamProgram = savedTeamProgram
                    editingTeam = true
                }
                .controlSize(.small)
                .disabled(teamLoading)
            }

            if result.events.isEmpty {
                ContentUnavailableView(
                    "No Events Found",
                    systemImage: "calendar",
                    description: Text("VEX Events has no competitions listed for \(result.team.number).")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let upcoming = result.events.filter { Format.isUpcomingEvent(start: $0.targetEvent.start, end: $0.targetEvent.end) }.reversed()
                let past = result.events.filter { !Format.isUpcomingEvent(start: $0.targetEvent.start, end: $0.targetEvent.end) }
                List {
                    if !upcoming.isEmpty {
                        Section("Upcoming") {
                            ForEach(Array(upcoming)) { option in
                                eventRow(option)
                            }
                        }
                    }
                    if !past.isEmpty {
                        Section("Past") {
                            ForEach(past) { option in
                                eventRow(option)
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text("Save your team number once to see all upcoming and past competitions here and in Scouting.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Form {
                    MyTeamFields(number: $teamNumber, program: $teamProgram)
                }
                .formStyle(.grouped)
                HStack {
                    if editingTeam && teamResult != nil {
                        Button("Back") { editingTeam = false }
                    }
                    Spacer()
                    Button("Find Events") {
                        findAndSaveTeam()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(teamLoading || MyTeamPreference.validNumber(teamNumber, program: teamProgram) == nil)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    @ViewBuilder
    private func eventRow(_ option: ScoutingEventOption) -> some View {
        let sku = option.id.uppercased()
        let isSaved = savedSKUs.contains(sku)
        let isAdding = addingSKUs.contains(sku)

        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(option.name)
                    .fontWeight(.medium)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    if let dateText = Format.eventDateRange(start: option.targetEvent.start, end: option.targetEvent.end) {
                        Text(dateText)
                            .fixedSize()
                        Text("·")
                    }
                    if let loc = option.location, !loc.isEmpty {
                        Text(loc)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text("·")
                    }
                    Text(option.program)
                        .fixedSize()
                    Text("·")
                    Text(sku)
                        .font(.caption.monospaced())
                        .fixedSize()
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            if isAdding {
                ProgressView()
                    .controlSize(.small)
                Text("Adding…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            } else if isSaved {
                Button("Open") {
                    openExisting(sku)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
            } else {
                Button("Add") {
                    addSingle(sku: sku)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
                .disabled(addingAll)
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func unresolvedRow(_ sku: String) -> some View {
        let upper = sku.uppercased()
        let isSaved = savedSKUs.contains(upper)
        let isAdding = addingSKUs.contains(upper)

        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(upper).font(.body.monospaced()).fontWeight(.medium)
                Text("Not listed in search; you can still try loading this code.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if isAdding {
                ProgressView().controlSize(.small)
            } else if isSaved {
                Button("Open") { openExisting(upper) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
            } else {
                Button("Add") { addSingle(sku: upper) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(addingAll)
            }
        }
        .padding(.vertical, 2)
    }

    private func scheduleSearch(immediate: Bool) {
        let targetQuery = trimmedQuery
        guard !targetQuery.isEmpty else { return }
        searchTask?.cancel()
        searchTask = Task {
            if !immediate {
                let delay: Duration = .milliseconds(200)
                do { try await Task.sleep(for: delay) } catch { return }
            }
            await performSearch(query: targetQuery, program: programFilter.rawValue)
        }
    }

    private func performSearch(query targetQuery: String, program: String) async {
        guard let client = events.client else {
            error = "Connect to Match Downloader’s engine to search events."
            return
        }
        searching = true
        error = nil
        searchWarning = nil
        defer { if !Task.isCancelled { searching = false } }
        do {
            let response = try await client.searchEvents(query: targetQuery, program: program, allSeasons: true)
            guard !Task.isCancelled else { return }
            searchResults = response.events
            searchWarning = response.warning
            searchMode = response.mode
            unresolvedSkus = response.unresolvedSkus ?? []
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    private func loadSavedTeamEvents() {
        loadTeamEvents(number: savedTeamNumber, program: savedTeamProgram)
    }

    private func findAndSaveTeam() {
        guard let canonical = MyTeamPreference.validNumber(teamNumber, program: teamProgram) else { return }
        loadTeamEvents(number: canonical, program: teamProgram, persistPreference: true)
    }

    private func loadTeamEvents(number: String, program: String, persistPreference: Bool = false) {
        guard let client = events.client else {
            error = "Connect to Match Downloader’s engine to look up team events."
            return
        }
        teamTask?.cancel()
        teamLoading = true
        error = nil
        teamTask = Task {
            defer { teamLoading = false }
            do {
                let response = try await client.scoutingTeamEvents(number: number, program: program)
                guard !Task.isCancelled else { return }
                if persistPreference {
                    savedTeamNumber = response.team.number
                    savedTeamProgram = program
                }
                teamResult = response
                editingTeam = false
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }

    private func openExisting(_ sku: String) {
        openEvent(sku)
        dismiss()
    }

    private func addSingle(sku: String) {
        guard let client = events.client else {
            error = "Connect to Match Downloader’s engine to add events."
            return
        }
        addingSKUs.insert(sku)
        error = nil
        statusMessage = nil
        Task {
            defer { addingSKUs.remove(sku) }
            do {
                let detail = try await client.loadEvent(sku: sku, scheduleOnly: true)
                addedSKUs.insert(detail.sku.uppercased())
                events.openLoaded(detail)
                openEvent(detail.sku)
                dismiss()
            } catch {
                self.error = "\(sku): \(error.localizedDescription)"
            }
        }
    }

    private func addAll(skus: [String]) {
        guard let client = events.client, !skus.isEmpty else { return }
        addingAll = true
        error = nil
        statusMessage = nil
        Task {
            defer { addingAll = false }
            var addedCount = 0
            var failures: [String] = []
            for sku in skus {
                addingSKUs.insert(sku)
                do {
                    let detail = try await client.loadEvent(sku: sku, scheduleOnly: true)
                    addedSKUs.insert(detail.sku.uppercased())
                    addedCount += 1
                } catch {
                    failures.append("\(sku): \(error.localizedDescription)")
                }
                addingSKUs.remove(sku)
            }
            await events.catalogue()
            if !failures.isEmpty {
                error = failures.joined(separator: "\n")
            }
            if addedCount > 0 {
                statusMessage = "Added \(Format.plural(addedCount, "event", "events")) to On This Mac."
            }
        }
    }
}
