import SwiftUI
import MatchCore

enum EventPickerMode: String, CaseIterable, Identifiable {
    case myTeam = "My Team"
    case findEvent = "Find Event"
    var id: String { rawValue }
}

enum MyTeamPreference {
    static let numberKey = "scouting.myTeam.number"
    static let programKey = "scouting.myTeam.program"

    static func validNumber(_ number: String, program: String) -> String? {
        guard case .valid(let canonical) = RosterParser.validateTeamNumber(number, program: program) else { return nil }
        return canonical
    }
}

struct MyTeamFields: View {
    @Binding var number: String
    @Binding var program: String

    var body: some View {
        TextField("Team Number", text: $number, prompt: Text("e.g. 96Z"))
        Picker("Program", selection: $program) {
            ForEach(VEXProgram.allCases) { item in
                Text(item.displayName).tag(item.rawValue)
            }
        }
    }
}

struct MyTeamEventsSheet: View {
    let client: APIClient?
    let initialMode: EventPickerMode
    let defaultSeason: String
    let onReview: (ScoutingEventOption, [ScoutingTeam]?, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage(MyTeamPreference.numberKey) private var savedNumber = ""
    @AppStorage(MyTeamPreference.programKey) private var savedProgram = VEXProgram.v5rc.rawValue

    @State private var mode: EventPickerMode = .myTeam
    @State private var number = ""
    @State private var program = VEXProgram.v5rc.rawValue

    @State private var searchQuery = ""
    @State private var searchProgram = VEXProgram.v5rc.rawValue
    @State private var searchSeason = ""
    @State private var searchResults: [ScoutingEventOption]?
    @State private var searchWarning: String?

    @State private var result: ScoutingTeamEventsResponse?
    @State private var selection: String?
    @State private var loading = false
    @State private var work: Task<Void, Never>?
    @State private var error: String?
    @State private var rosterUnavailable = false

    init(
        client: APIClient?,
        initialMode: EventPickerMode = .myTeam,
        defaultSeason: String = ScoutingDefaults.fallback.season,
        onReview: @escaping (ScoutingEventOption, [ScoutingTeam]?, String) -> Void
    ) {
        self.client = client
        self.initialMode = initialMode
        self.defaultSeason = defaultSeason
        self.onReview = onReview
    }

    private var activeEvents: [ScoutingEventOption] {
        switch mode {
        case .myTeam: result?.events ?? []
        case .findEvent: searchResults ?? []
        }
    }

    private var selectedEvent: ScoutingEventOption? {
        activeEvents.first { $0.id == selection }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(mode == .myTeam ? "Choose an Event" : "Find Any Event")
                    .font(.title2.weight(.bold))
                Spacer()
                Picker("Mode", selection: $mode) {
                    ForEach(EventPickerMode.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 210)
                .disabled(loading)
            }

            if mode == .myTeam {
                myTeamBody
            } else {
                findEventBody
            }

            if let error {
                Text(error).foregroundStyle(.secondary).textSelection(.enabled)
            }

            HStack {
                if loading {
                    ProgressView(loadingLabel).controlSize(.small)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                footerPrimaryControls
            }
        }
        .padding(20)
        .frame(width: 630)
        .task {
            mode = initialMode
            number = savedNumber
            program = savedProgram
            searchProgram = savedProgram
            searchSeason = defaultSeason
            if mode == .myTeam && !number.isEmpty {
                findTeamEvents()
            }
        }
        .onDisappear { work?.cancel() }
        .onChange(of: mode) { _, _ in
            error = nil
            rosterUnavailable = false
            selection = nil
        }
        .onChange(of: selection) { _, _ in
            error = nil
            rosterUnavailable = false
        }
    }

    private var loadingLabel: String {
        if mode == .myTeam {
            return result == nil ? "Finding events…" : "Loading roster…"
        }
        return selectedEvent == nil ? "Searching events…" : "Loading roster…"
    }

    @ViewBuilder
    private var myTeamBody: some View {
        if let result {
            HStack {
                Label([result.team.number, result.team.name].compactMap { $0 }.joined(separator: " · "), systemImage: "person.crop.circle")
                Spacer()
                Button("Change Team…") {
                    self.result = nil
                    selection = nil
                    error = nil
                    rosterUnavailable = false
                }.disabled(loading)
            }
            if result.events.isEmpty {
                ContentUnavailableView(
                    "No Events Found",
                    systemImage: "calendar",
                    description: Text("VEX Events has no competitions listed for this team.")
                )
                .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                eventList(result.events)
            }
        } else {
            Text("Find upcoming and past events for your team.").foregroundStyle(.secondary)
            Form {
                MyTeamFields(number: $number, program: $program)
            }
            .formStyle(.grouped)
            .disabled(loading)
        }
    }

    @ViewBuilder
    private var findEventBody: some View {
        Text("Search by event name, or paste an event code (`RE-…` / `VE-…`) or VEX Events page link.")
            .font(.callout)
            .foregroundStyle(.secondary)
        HStack(spacing: 8) {
            TextField("Event name, code, or link", text: $searchQuery)
                .textFieldStyle(.roundedBorder)
                .onSubmit { searchEvents() }
            Picker("Program", selection: $searchProgram) {
                ForEach(VEXProgram.allCases) { item in
                    Text(item.rawValue).tag(item.rawValue)
                }
            }
            .labelsHidden()
            .frame(width: 95)
            TextField("Season", text: $searchSeason, prompt: Text(defaultSeason))
                .textFieldStyle(.roundedBorder)
                .frame(width: 105)
            Button("Search") { searchEvents() }
                .disabled(loading || searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .disabled(loading)

        if let searchWarning, !searchWarning.isEmpty {
            Text(searchWarning).font(.callout).foregroundStyle(.secondary)
        }

        if let searchResults {
            if searchResults.isEmpty {
                ContentUnavailableView(
                    "No Matching Events",
                    systemImage: "magnifyingglass",
                    description: Text("Check the event code or try another name, program, or season.")
                )
                .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                eventList(searchResults)
            }
        } else {
            ContentUnavailableView(
                "Search VEX Events",
                systemImage: "calendar.badge.plus",
                description: Text("Look up any upcoming or past event outside My Team’s registration list.")
            )
            .frame(maxWidth: .infinity, minHeight: 180)
        }
    }

    @ViewBuilder
    private var footerPrimaryControls: some View {
        if mode == .myTeam && (result == nil || result?.events.isEmpty == true) {
            Button(result == nil ? "Find Events" : "Check Again", action: findTeamEvents)
                .keyboardShortcut(.defaultAction)
                .disabled(loading || MyTeamPreference.validNumber(number, program: program) == nil)
        } else if mode == .findEvent && selectedEvent == nil {
            Button("Search", action: searchEvents)
                .keyboardShortcut(.defaultAction)
                .disabled(loading || searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } else {
            if rosterUnavailable, let selectedEvent {
                Button("Import Roster Instead…") { finish(selectedEvent, teams: nil) }
            }
            Button("Review Roster", action: loadRoster)
                .keyboardShortcut(.defaultAction)
                .disabled(loading || selectedEvent == nil)
        }
    }

    private func eventList(_ events: [ScoutingEventOption]) -> some View {
        let upcoming = events.filter { isUpcoming($0) }.reversed()
        let past = events.filter { !isUpcoming($0) }
        return List(selection: $selection) {
            if !upcoming.isEmpty {
                Section("Upcoming") { ForEach(upcoming) { eventRow($0).tag($0.id) } }
            }
            if !past.isEmpty {
                Section("Past") { ForEach(past) { eventRow($0).tag($0.id) } }
            }
        }
        .frame(minHeight: 230, idealHeight: 300, maxHeight: 350)
        .disabled(loading)
        .accessibilityLabel("Team events")
    }

    private func eventRow(_ event: ScoutingEventOption) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(event.name)
            Text([eventDay(event.targetEvent.start), event.location, event.id].compactMap { $0 }.joined(separator: " · "))
                .font(.callout).foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
    }

    private func eventDay(_ value: String?) -> String? {
        guard let value, value.count >= 10 else { return nil }
        let style = Date.ISO8601FormatStyle().year().month().day()
        guard let day = try? style.parse(String(value.prefix(10))) else { return nil }
        return day.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: .gmt))
    }

    private func isUpcoming(_ event: ScoutingEventOption) -> Bool {
        // VEX event dates are calendar dates in the venue's time zone, often sent at midnight.
        guard let endDay = (event.targetEvent.end ?? event.targetEvent.start)?.prefix(10), endDay.count == 10 else { return true }
        let today = Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        return endDay >= today[...]
    }

    private func findTeamEvents() {
        guard let canonical = MyTeamPreference.validNumber(number, program: program) else { return }
        let selectedProgram = program
        run {
            let found = try await $0.scoutingTeamEvents(number: canonical, program: selectedProgram)
            try Task.checkCancellation()
            savedNumber = found.team.number
            savedProgram = selectedProgram
            selection = nil
            result = found
        }
    }

    private func searchEvents() {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        let selectedProgram = searchProgram
        let selectedSeason = searchSeason.trimmingCharacters(in: .whitespacesAndNewlines)
        searchWarning = nil
        run {
            let found = try await $0.scoutingSearchEvents(
                query: q,
                program: selectedProgram,
                season: selectedSeason.isEmpty ? nil : selectedSeason
            )
            try Task.checkCancellation()
            searchResults = found.events
            searchWarning = found.warning
            selection = found.events.count == 1 ? found.events.first?.id : nil
        }
    }

    private func loadRoster() {
        guard let event = selectedEvent else { return }
        rosterUnavailable = false
        run(rosterRequest: true) {
            let roster = try await $0.scoutingEventRoster(
                eventID: event.targetEvent.eventId,
                sku: event.targetEvent.sku
            )
            try Task.checkCancellation()
            guard !roster.teams.isEmpty else {
                rosterUnavailable = true
                error = "This event’s roster isn’t published yet."
                return
            }
            finish(event, teams: roster.teams)
        }
    }

    private func run(rosterRequest: Bool = false, _ operation: @escaping @MainActor (APIClient) async throws -> Void) {
        guard !loading else { return }
        guard let client else { error = "Connect to Match Downloader’s engine to look up events."; return }
        loading = true
        error = nil
        work = Task {
            defer { loading = false; work = nil }
            do { try await operation(client) }
            catch {
                guard !Task.isCancelled else { return }
                rosterUnavailable = rosterRequest
                self.error = error.localizedDescription
            }
        }
    }

    private func finish(_ event: ScoutingEventOption, teams: [ScoutingTeam]?) {
        let myTeam = result?.team.number
            ?? MyTeamPreference.validNumber(savedNumber, program: event.program)
            ?? ""
        onReview(event, teams, myTeam)
        dismiss()
    }
}
