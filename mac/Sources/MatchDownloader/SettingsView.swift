import SwiftUI
import MatchCore
import UserNotifications
import Security

/// Defaults for the Download sheet. The sheet shows only the per-download choices;
/// these set-once values live in Settings → Downloads.
enum DownloadDefaults {
    static let duration = 180.0
    static let before = 5.0
    static let tail = 5.0
    static let window = 480.0
    static let windows: [Double] = [180, 300, 480, 600, 1200]
    /// Keys Reset to Defaults clears, so the @AppStorage defaults apply again.
    static let keys = ["download.mode", "download.duration", "download.before", "download.tail", "download.window", "download.offset", "download.startAdjust", "download.endAdjust"]
}

/// How many downloads the engine runs at once. Passed to the engine as MATCH_DOWNLOADER_PARALLEL when the app starts it.
enum EngineSettings {
    static let parallelKey = "engine.parallel"
    static let parallelRange = 1...4
    static func parallel(_ defaults: UserDefaults = .standard) -> Int? {
        let value = defaults.integer(forKey: parallelKey)
        return parallelRange.contains(value) ? value : nil
    }
}

/// The event catalogue refreshes by itself once a day; Settings → Events can refresh it now.
enum CatalogueRefresh {
    static let key = "catalogue.updated"
    static let interval: TimeInterval = 24 * 60 * 60
    static let updated = Notification.Name("MatchDownloader.catalogueUpdated")
    static func isStale(_ updated: Double, now: Date = .now) -> Bool { now.timeIntervalSince1970 - updated > interval }
}

enum DownloadNotifications {
    /// The app's own on/off switch (Settings → General), on top of the permission macOS keeps.
    static let enabledKey = "notifications.enabled"
    static func enabled(_ defaults: UserDefaults = .standard) -> Bool { defaults.object(forKey: enabledKey) as? Bool ?? true }
    static func allowed(_ status: UNAuthorizationStatus?) -> Bool { [.authorized, .provisional].contains(status) }
    /// Ask once, the first time something is added to Downloads, rather than making people find the setting.
    static func askIfNeeded() async {
        guard enabled() else { return }
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
    }
}

enum SettingsTab: String {
    case general, downloads, events, scouting, advanced
}

enum VEXEventsCredential {
    private static let query: [String: String] = [
        kSecClass as String: kSecClassGenericPassword as String,
        kSecAttrService as String: "org.matchdownloader.app.vex-events",
        kSecAttrAccount as String: "api-key"
    ]

    static func read() throws -> String? {
        var request: [String: Any] = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        return (result as? Data).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func save(_ key: String) throws {
        if key.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
            return
        }
        let item = [kSecValueData as String: Data(key.utf8)]
        let status = SecItemUpdate(query as CFDictionary, item as CFDictionary)
        if status == errSecItemNotFound {
            var request: [String: Any] = query
            request[kSecValueData as String] = item[kSecValueData as String]
            try check(SecItemAdd(request as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "Keychain error \(status)."
            throw APIError.badResponse(message)
        }
    }
}

struct AppSettings: View {
    @Bindable var library: LibraryStore
    @AppStorage("settings.selectedTab") private var selectedTab = SettingsTab.general
    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("General", systemImage: "gearshape", value: .general) { GeneralSettings(library: library) }
            Tab("Downloads", systemImage: "arrow.down.circle", value: .downloads) { DownloadSettings() }
            Tab("Events", systemImage: "calendar", value: .events) { EventSettings(library: library) }
            Tab("Scouting", systemImage: "binoculars", value: .scouting) { ScoutingSettings() }
            Tab("Advanced", systemImage: "wrench.and.screwdriver", value: .advanced) { AdvancedSettings(library: library) }
        }
        .scenePadding()
        .frame(width: 520)
    }
}

private struct ScoutingSettings: View {
    @AppStorage(MyTeamPreference.numberKey) private var savedNumber = ""
    @AppStorage(MyTeamPreference.programKey) private var savedProgram = VEXProgram.v5rc.rawValue
    @State private var number = ""
    @State private var program = VEXProgram.v5rc.rawValue

    private var canonical: String? { MyTeamPreference.validNumber(number, program: program) }

    var body: some View {
        Form {
            Section {
                MyTeamFields(number: $number, program: $program)
                HStack {
                    if !savedNumber.isEmpty {
                        Button("Clear My Team") {
                            savedNumber = ""
                            number = ""
                        }
                    }
                    Spacer()
                    Button("Save My Team") {
                        guard let canonical else { return }
                        savedProgram = program
                        savedNumber = canonical
                        number = canonical
                    }
                    .disabled(canonical == nil || (canonical == savedNumber && program == savedProgram))
                }
            } header: {
                Text("My Team")
            } footer: {
                Text("Use this team to find events and fill in My Team for new scouting plans.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { number = savedNumber; program = savedProgram }
        .onChange(of: savedNumber) { _, value in number = value }
        .onChange(of: savedProgram) { _, value in program = value }
    }
}

private struct GeneralSettings: View {
    @Bindable var library: LibraryStore
    @AppStorage(EngineSettings.parallelKey) private var parallel = 2
    @State private var notifications: UNAuthorizationStatus?
    @AppStorage(DownloadNotifications.enabledKey) private var notificationsEnabled = true
    var body: some View {
        Form {
            Section("Library") {
                LabeledContent("Location") { Text(library.storage).textSelection(.enabled).truncationMode(.middle).lineLimit(1) }
                Button("Show in Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: library.storage) }.disabled(library.storage.isEmpty)
            }
            Section {
                Stepper("Downloads at Once: \(parallel)", value: $parallel, in: EngineSettings.parallelRange)
            } footer: {
                Text(ProcessInfo.processInfo.environment["MATCH_DOWNLOADER_PARALLEL"] != nil
                     ? "MATCH_DOWNLOADER_PARALLEL is set, so it is used instead."
                     : "Takes effect the next time Match Downloader starts its engine. If downloads were still running when you quit, that happens after they finish.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Download Notifications", isOn: notificationSwitch).toggleStyle(.switch)
            } header: {
                Text("Notifications")
            } footer: {
                if notifications == .denied {
                    HStack(spacing: 4) {
                        Text("Notifications are turned off for Match Downloader in System Settings.")
                        Button("Open System Settings…") { openSystemNotifications() }.buttonStyle(.link)
                    }.font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("Tells you when a download finishes, fails or needs review.").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .task { await refreshNotifications() }
        // Coming back from System Settings: show what was chosen there.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await refreshNotifications() } }
    }
    /// On only when the app's own preference is on and macOS allows it. macOS doesn't let an app revoke
    /// its permission, so turning the switch off just stops the app from sending them.
    private var notificationSwitch: Binding<Bool> {
        Binding(get: { notificationsEnabled && DownloadNotifications.allowed(notifications) }, set: { on in
            notificationsEnabled = on
            guard on else { return }
            Task {
                switch notifications {
                case .notDetermined?: _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
                case .denied?: openSystemNotifications()
                default: break
                }
                await refreshNotifications()
            }
        })
    }
    private func openSystemNotifications() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") { NSWorkspace.shared.open(url) }
    }
    private func refreshNotifications() async { notifications = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus }
}

private struct DownloadSettings: View {
    @AppStorage("download.mode") private var mode = "fixed"
    @AppStorage("download.duration") private var duration = DownloadDefaults.duration
    @AppStorage("download.before") private var before = DownloadDefaults.before
    @AppStorage("download.tail") private var tail = DownloadDefaults.tail
    @AppStorage("download.window") private var window = DownloadDefaults.window
    private var quick: Binding<Bool> { Binding(get: { mode == "fixed" }, set: { mode = $0 ? "fixed" : "dynamic" }) }
    var body: some View {
        Form {
            Section {
                Toggle("Use Quick Download", isOn: quick)
            } footer: {
                Text("You can still switch for each download.").font(.callout).foregroundStyle(.secondary)
            }
            Section("Quick Download") {
                TextField("Clip Length (seconds)", value: $duration, format: .number)
                TextField("Start Before Match (seconds)", value: $before, format: .number)
            }
            Section("Find Start and End") {
                Picker("Search Window", selection: $window) { ForEach(DownloadDefaults.windows, id: \.self) { Text("\(Int($0 / 60)) minutes").tag($0) } }
                TextField("Keep After Match (seconds)", value: $tail, format: .number)
            }
            Section {
                Button("Reset to Defaults") { DownloadDefaults.keys.forEach(UserDefaults.standard.removeObject(forKey:)) }
            }
        }
        .formStyle(.grouped)
    }
}

private struct EventSettings: View {
    @Bindable var library: LibraryStore
    @AppStorage(CatalogueRefresh.key) private var updated = 0.0
    @State private var busy = false
    @State private var error: String?
    @State private var draftKey = ""
    @State private var hasSavedKey = false
    @State private var savingKey = false
    @State private var keyError: String?
    var body: some View {
        Form {
            Section {
                LabeledContent("Last Updated") {
                    Text(updated > 0 ? Date(timeIntervalSince1970: updated).formatted(.relative(presentation: .named)) : "Never")
                }
                HStack {
                    Button("Update Now") { update() }.disabled(busy || library.client == nil)
                    if busy { ProgressView().controlSize(.small) }
                }
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            } header: {
                Text("Event Catalogue")
            } footer: {
                Text("The list of events in the sidebar. It updates by itself once a day.").font(.callout).foregroundStyle(.secondary)
            }
            Section {
                SecureField(hasSavedKey ? "Replacement API key" : "VEX Events API key", text: $draftKey)
                HStack {
                    if hasSavedKey {
                        Button("Remove Key") { updateKey("") }.disabled(savingKey)
                    }
                    Spacer()
                    Button("Save Key") { updateKey(draftKey.trimmingCharacters(in: .whitespacesAndNewlines)) }
                        .disabled(savingKey || draftKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if savingKey { ProgressView().controlSize(.small) }
                }
                if hasSavedKey { Text("A key is saved in your Mac’s Keychain.").foregroundStyle(.secondary) }
                if let keyError { Text(keyError).foregroundStyle(.red) }
            } header: {
                Text("VEX Events API")
            } footer: {
                Text("A key sends new event lookups directly to VEX Events. Without a key, lookups use the shared OpenScout connection.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            do { hasSavedKey = try VEXEventsCredential.read() != nil }
            catch { keyError = error.localizedDescription }
        }
    }
    private func updateKey(_ key: String) {
        guard key.utf8.count <= 4096, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            keyError = "Paste the API key without spaces."
            return
        }
        savingKey = true
        keyError = nil
        Task {
            defer { savingKey = false }
            do {
                try VEXEventsCredential.save(key)
                hasSavedKey = !key.isEmpty
                draftKey = ""
            } catch {
                keyError = error.localizedDescription
                return
            }
            guard let client = library.client else {
                keyError = "The change will take effect when Match Downloader reconnects."
                return
            }
            do { try await client.setVEXEventsAPIKey(key) }
            catch { keyError = "Reopen Match Downloader to apply the change. \(error.localizedDescription)" }
        }
    }
    private func update() {
        guard let client = library.client else { return }
        busy = true; error = nil
        Task {
            defer { busy = false }
            do {
                let result = try await client.catalogue(refresh: true)
                if result.offline == true { error = "Couldn’t reach the event list. Showing the copy saved on this Mac." }
                else { updated = Date().timeIntervalSince1970 }
                NotificationCenter.default.post(name: CatalogueRefresh.updated, object: nil)
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct AdvancedSettings: View {
    @Bindable var library: LibraryStore
    @AppStorage("download.offset") private var offset = 0.0
    var body: some View {
        Form {
            Section {
                TextField("Shift Every Download (seconds)", value: $offset, format: .number)
            } header: {
                Text("Video Positions")
            } footer: {
                Text("Moves every match in every event. To fix one event, use Shift All Matches in its event panel instead.").font(.callout).foregroundStyle(.secondary)
            }
            Section("Troubleshooting") {
                Button("Open Log") {
                    let log = URL(fileURLWithPath: library.storage).appendingPathComponent("desktop.log")
                    NSWorkspace.shared.open(log)
                }.disabled(library.storage.isEmpty)
                Button("Open Web Version in Browser") { if let url = library.client?.baseURL { NSWorkspace.shared.open(url) } }.disabled(library.client == nil)
            }
        }
        .formStyle(.grouped)
    }
}
