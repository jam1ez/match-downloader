import SwiftUI
import MatchCore

struct WorkspaceView: View {
    static func isBuiltInRoute(_ route: String) -> Bool {
        ["downloads", "scouting", "clip"].contains(route)
    }

    @Bindable var library: LibraryStore
    @State private var events = EventStore()
    @State private var scouting = ScoutingStore()
    @SceneStorage("workspace.route") private var selectedRoute = ""
    @AppStorage("workspace.lastRoute") private var lastRoute = "downloads"
    @State private var initialRoute = UserDefaults.standard.string(forKey: "workspace.lastRoute") ?? "downloads"
    private var route: String { selectedRoute.isEmpty ? initialRoute : selectedRoute }
    @State private var sidebarSearch = ""
    @State private var addEvents = false
    @State private var removing: CatalogueEvent?
    @AppStorage("sidebar.archivedExpanded.v2") private var archivedExpanded = false
    @AppStorage("sidebar.catalogueExpanded") private var catalogueExpanded = true
    @AppStorage("sidebar.worldsExpanded.v2") private var worldsExpanded = false
    @AppStorage(CatalogueRefresh.key) private var catalogueUpdated = 0.0
    @State private var visibility = NavigationSplitViewVisibility.automatic
    var body: some View {
        NavigationSplitView(columnVisibility: $visibility) {
            List(selection: Binding<String?>(get: { route }, set: { selection in
                let destination = selection ?? "downloads"
                guard route != destination else { return }
                // SwiftUI can publish selection from inside NSTableView's delegate.
                // Apply the navigation after the delegate has finished updating the table.
                Task { @MainActor in
                    await Task.yield()
                    selectedRoute = destination
                }
            })) {
                Section("Library") {
                    Label("Downloads", systemImage: "arrow.down.circle").badge(library.activeCount).tag("downloads")
                    Label("Scouting", systemImage: "binoculars").tag("scouting")
                    Label("Clip from Link", systemImage: "scissors").tag("clip")
                }
                Section("On This Mac") { ForEach(filtered.filter { $0.saved && !$0.isArchived }) { item in savedRow(item) } }
                if let worlds = events.worlds, !worldsRows(worlds).isEmpty {
                    Section(worlds.title, isExpanded: expansion($worldsExpanded)) { ForEach(worldsRows(worlds)) { item in worldsRow(item) } }
                }
                if filtered.contains(where: \.isArchived) {
                    Section("Archived", isExpanded: expansion($archivedExpanded)) { ForEach(filtered.filter(\.isArchived)) { item in savedRow(item) } }
                }
                Section("Event Catalogue", isExpanded: expansion($catalogueExpanded)) {
                    ForEach(filtered.filter { !$0.saved }) { item in
                        Label(item.name, systemImage: "calendar").help(item.name).tag(item.sku)
                    }
                }
            }
            // Mount the first catalogue as a fresh outline so AppKit does not
            // estimate the heights of inserted rows while laying out the sidebar.
            .id(events.catalogue.isEmpty)
            .lineLimit(1)
            .searchable(text: $sidebarSearch, placement: .sidebar, prompt: "Filter Events")
            .navigationSplitViewColumnWidth(min: 200, ideal: 250, max: 360)
            .toolbar {
                Button("Add Events…", systemImage: "plus") { addEvents = true }
                SettingsLink { Label("Settings", systemImage: "gearshape") }.help("Settings")
            }
        } detail: {
            if route == "downloads" { DownloadsView(store: library) }
            else if route == "scouting" {
                ScoutingView(
                    scouting: scouting,
                    library: library,
                    openEvent: { sku in selectedRoute = sku },
                    openDownloads: { id in
                        if let id { UserDefaults.standard.set(id, forKey: "downloads.reveal") }
                        selectedRoute = "downloads"
                    }
                )
            }
            else if route == "clip" { ClipLinkView(library: library) }
            else if events.loading && events.event?.sku != route { ProgressView("Opening event…").frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if events.event != nil { EventView(events: events, library: library) { id in if let id { UserDefaults.standard.set(id, forKey: "downloads.reveal") }; selectedRoute = "downloads" } }
            else { ContentUnavailableView(events.error == nil ? "Choose an Event" : "Can’t Open Event", systemImage: "calendar", description: Text(events.error ?? "Choose an event in the sidebar, or add an event code.")) }
        }
        // HIG sidebars.md > Desktop: collapse at narrow window widths, retain the
        // standard sidebar toggle so people can reveal navigation again.
        .onGeometryChange(for: Bool.self) { $0.size.width < 1000 } action: { narrow in Task { @MainActor in await Task.yield(); visibility = narrow ? .detailOnly : .automatic } }
        .focusedSceneValue(\.workspaceActions, WorkspaceActions(addEvents: { addEvents = true }, clipFromLink: { selectedRoute = "clip" }, openScouting: { selectedRoute = "scouting" }))
        .confirmationDialog("Remove \(removing?.name ?? "this event") from this Mac?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { item in
            Button("Remove Event", role: .destructive) {
                Task { if await events.remove(item.sku), route == item.sku { selectedRoute = "downloads" } }
            }
        } message: { _ in
            Text("Its schedule and recordings are deleted from this Mac. Matches you already downloaded stay in your library, and you can add the event again later.")
        }
        .sheet(isPresented: $addEvents) { AddEventsSheet(events: events) { selectedRoute = $0 } }
        .task {
            await Task.yield()
            events.client = library.client
            scouting.client = library.client
            async let loadScouting: Void = scouting.loadPlans()
            async let loadCatalogue: Void = loadSidebarCatalogue()
            if !Self.isBuiltInRoute(route), !events.loading, events.event?.sku != route {
                await events.load(route)
            }
            _ = await (loadScouting, loadCatalogue)
        }
        .onReceive(NotificationCenter.default.publisher(for: CatalogueRefresh.updated)) { _ in Task { await events.catalogue() } }
        .onChange(of: selectedRoute) { _, sku in
            guard !sku.isEmpty else { return }
            Task { @MainActor in
                await Task.yield()
                lastRoute = sku
                if !Self.isBuiltInRoute(sku), route == sku, sku != events.event?.sku {
                    await events.load(sku)
                }
            }
        }
        .safeAreaBar(edge: .bottom) {
            if let error = events.error { HStack { Text(error).textSelection(.enabled); Spacer(); Button("Dismiss") { events.error = nil } }.padding() }
        }
    }
    private func loadSidebarCatalogue() async {
        await events.catalogue()
        if CatalogueRefresh.isStale(catalogueUpdated), await events.refreshCatalogueQuietly() {
            catalogueUpdated = Date().timeIntervalSince1970
        }
    }
    /// Collapsible sections stay open while searching so matches are never hidden.
    private func expansion(_ stored: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { stored.wrappedValue || !sidebarSearch.isEmpty }, set: { stored.wrappedValue = $0 })
    }
    private func worldsRows(_ worlds: WorldsSeason) -> [WorldsEvent] {
        worlds.events.filter { sidebarSearch.isEmpty || ($0.label + " " + worlds.title + " " + $0.sku).localizedCaseInsensitiveContains(sidebarSearch) }
    }
    /// A Worlds program: opens like any event; the context menu jumps to its channel on vexworlds.tv.
    private func worldsRow(_ item: WorldsEvent) -> some View {
        Label(item.label, systemImage: "globe.americas").help(item.label).tag(item.sku)
            .contextMenu {
                if let url = item.channelURL { Button("Open on vexworlds.tv", systemImage: "play.tv") { NSWorkspace.shared.open(url) } }
                if item.saved == true {
                    Divider()
                    Button("Remove from This Mac…", systemImage: "trash", role: .destructive) { removing = CatalogueEvent(sku: item.sku, name: item.label, saved: true) }
                }
            }
    }
    /// A saved event: archive or remove it from this Mac with a swipe or right-click.
    private func savedRow(_ item: CatalogueEvent) -> some View {
        Label(item.name, systemImage: item.isArchived ? "archivebox" : "calendar").help(item.name).tag(item.sku)
            .contextMenu {
                if item.isArchived { Button("Unarchive", systemImage: "tray.and.arrow.up") { Task { await events.archive(item.sku, false) } } }
                else { Button("Archive", systemImage: "archivebox") { Task { await events.archive(item.sku, true) } } }
                Divider()
                Button("Remove from This Mac…", systemImage: "trash", role: .destructive) { removing = item }
            }
            .swipeActions(edge: .trailing) {
                Button("Remove", systemImage: "trash", role: .destructive) { removing = item }
                if item.isArchived { Button("Unarchive", systemImage: "tray.and.arrow.up") { Task { await events.archive(item.sku, false) } }.tint(.gray) }
                else { Button("Archive", systemImage: "archivebox") { Task { await events.archive(item.sku, true) } }.tint(.gray) }
            }
    }
    private var filtered: [CatalogueEvent] { events.catalogue.filter { sidebarSearch.isEmpty || ($0.name + " " + $0.sku).localizedCaseInsensitiveContains(sidebarSearch) } }
}
