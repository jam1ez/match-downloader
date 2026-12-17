import SwiftUI
import MatchCore

enum ReplayCheckStatus: Equatable {
    case idle
    case checkingLinks
    case findingPositions
    case ready(withVideo: Int, total: Int)
    case noneFound(total: Int)
    case failed(String)
}

@MainActor @Observable
final class EventStore {
    private enum WorkingKind { case autoCheck, userEdit }

    var client: APIClient?
    var event: EventDetail? { didSet { eventVersion &+= 1 } }
    /// Bumped on every change to `event`, so views can rebuild derived rows without comparing whole events.
    private(set) var eventVersion = 0
    var catalogue: [CatalogueEvent] = []
    var worlds: WorldsSeason?
    var loading = false
    var replayStatus: ReplayCheckStatus = .idle
    var checkingRecordings: Bool { replayStatus == .checkingLinks || replayStatus == .findingPositions }
    private var workingID: UUID?
    private var workingKind: WorkingKind?
    var working: Bool { workingID != nil }
    var error: String?
    var message = ""
    private var loadID = UUID()
    private var revision = 0
    private var replayTask: Task<Void, Never>?

    func apply(_ value: EventDetail) {
        revision += 1
        event = value
        if !checkingRecordings {
            syncFinalReplayStatus(for: value)
        }
    }

    private func syncFinalReplayStatus(for detail: EventDetail) {
        let total = detail.matches.count
        guard total > 0 else { replayStatus = .idle; return }
        let withVideo = detail.matchesWithVideo
        replayStatus = withVideo > 0 ? .ready(withVideo: withVideo, total: total) : .noneFound(total: total)
    }

    func catalogue(refresh: Bool = false) async {
        guard let client else { return }
        do { let result = try await client.catalogue(refresh: refresh); catalogue = result.events; worlds = result.worlds }
        catch { self.error = error.localizedDescription }
    }
    /// A background refresh: no error banner if the network is down. Returns true when a fresh list arrived.
    func refreshCatalogueQuietly() async -> Bool {
        guard let client, let result = try? await client.catalogue(refresh: true) else { return false }
        catalogue = result.events; worlds = result.worlds
        return result.offline != true
    }
    func archive(_ sku: String, _ archived: Bool) async {
        guard let client else { return }
        do { try await client.archiveEvent(sku: sku, archived: archived); await catalogue() }
        catch { self.error = error.localizedDescription }
    }
    /// Returns true when the event was removed from this Mac.
    func remove(_ sku: String) async -> Bool {
        guard let client else { return false }
        do {
            try await client.removeEvent(sku: sku)
            if event?.sku == sku { event = nil; replayStatus = .idle }
            await catalogue()
            return true
        } catch { self.error = error.localizedDescription; return false }
    }
    func load(_ sku: String, refresh: Bool = false) async {
        guard let client else { return }
        let id = UUID()
        loadID = id
        workingID = nil
        workingKind = nil
        replayTask?.cancel()
        replayTask = nil
        replayStatus = .idle
        loading = true
        error = nil
        do {
            let result = try await client.loadEvent(sku: sku, refresh: refresh, scheduleOnly: true)
            guard loadID == id else { return }
            apply(result)
            loading = false
            let shouldRefreshCatalogue = refresh || !catalogue.contains(where: { $0.sku == result.sku && $0.saved })
            if shouldRefreshCatalogue {
                Task { @MainActor [weak self] in
                    await self?.catalogue()
                }
            }
            startBackgroundReplayCheck(for: result, id: id, client: client)
        } catch {
            if loadID == id {
                loading = false
                event = nil
                replayStatus = .idle
                self.error = error.localizedDescription
            }
        }
    }

    func openLoaded(_ result: EventDetail) {
        guard let client else {
            apply(result)
            loading = false
            error = nil
            return
        }
        let id = UUID()
        loadID = id
        workingID = nil
        workingKind = nil
        replayTask?.cancel()
        replayTask = nil
        replayStatus = .idle
        loading = false
        error = nil
        apply(result)
        Task { @MainActor [weak self] in
            await self?.catalogue()
        }
        startBackgroundReplayCheck(for: result, id: id, client: client)
    }

    func retryReplayCheck() {
        guard let client, let current = event else { return }
        let id = loadID
        replayTask = Task { @MainActor [weak self] in
            guard let self, self.loadID == id else { return }
            var checkError: String?
            self.replayStatus = .checkingLinks
            let revBeforeDiscover = self.revision
            do {
                let discovered = try await client.discoverStreams(sku: current.sku, refresh: true)
                guard self.loadID == id else { return }
                if self.revision == revBeforeDiscover { self.event = discovered }
                else { self.event?.discovery = discovered.discovery }
            } catch {
                guard self.loadID == id else { return }
                checkError = error.localizedDescription
            }
            guard self.loadID == id, let latest = self.event else { return }
            if latest.matches.contains(where: { !$0.available }) {
                let rev = self.revision
                self.workingID = id
                self.workingKind = .autoCheck
                self.replayStatus = .findingPositions
                do {
                    let timed = try await client.autoTime(sku: latest.sku)
                    guard self.loadID == id else {
                        if self.workingID == id { self.workingID = nil; self.workingKind = nil }
                        return
                    }
                    if self.revision == rev {
                        self.revision += 1
                        self.event = timed
                    }
                    if let finalEvent = self.event {
                        self.syncFinalReplayStatus(for: finalEvent)
                    }
                    if self.workingID == id { self.workingID = nil; self.workingKind = nil }
                    return
                } catch {
                    guard self.loadID == id else {
                        if self.workingID == id { self.workingID = nil; self.workingKind = nil }
                        return
                    }
                    if checkError == nil { checkError = error.localizedDescription }
                    if let finalEvent = self.event, finalEvent.matchesWithVideo == 0, let checkError {
                        self.replayStatus = .failed(checkError)
                    } else if let finalEvent = self.event {
                        self.syncFinalReplayStatus(for: finalEvent)
                    }
                    if self.workingID == id { self.workingID = nil; self.workingKind = nil }
                    return
                }
            }
            guard self.loadID == id, let finalEvent = self.event else { return }
            if let checkError, finalEvent.matchesWithVideo == 0 {
                self.replayStatus = .failed(checkError)
            } else {
                self.syncFinalReplayStatus(for: finalEvent)
            }
        }
    }

    private func startBackgroundReplayCheck(for result: EventDetail, id: UUID, client: APIClient) {
        replayTask = Task { @MainActor [weak self] in
            guard let self, self.loadID == id else { return }
            var checkError: String?

            if result.discovery == nil || result.recordingFeedPending == true {
                self.replayStatus = .checkingLinks
                let rev = self.revision
                do {
                    let discovered = try await client.discoverStreams(sku: result.sku)
                    guard self.loadID == id else { return }
                    if self.revision == rev { self.event = discovered }
                    else { self.event?.discovery = discovered.discovery }
                } catch {
                    guard self.loadID == id else { return }
                    checkError = error.localizedDescription
                }
            }

            guard self.loadID == id, let current = self.event else { return }
            let needsAutoTiming = current.matches.contains(where: { !$0.available })
                && (current.autoTiming == nil || (current.cached != true && (current.autoTiming?.checked ?? 0) < (current.fetched ?? 0)))

            if needsAutoTiming {
                let rev = self.revision
                self.workingID = id
                self.workingKind = .autoCheck
                self.replayStatus = .findingPositions
                do {
                    let timed = try await client.autoTime(sku: result.sku)
                    guard self.loadID == id else {
                        if self.workingID == id { self.workingID = nil; self.workingKind = nil }
                        return
                    }
                    if self.revision == rev {
                        self.revision += 1
                        self.event = timed
                    }
                    if let finalEvent = self.event {
                        self.syncFinalReplayStatus(for: finalEvent)
                    }
                    if self.workingID == id { self.workingID = nil; self.workingKind = nil }
                    return
                } catch {
                    guard self.loadID == id else {
                        if self.workingID == id { self.workingID = nil; self.workingKind = nil }
                        return
                    }
                    checkError = error.localizedDescription
                    if let finalEvent = self.event, finalEvent.matchesWithVideo == 0 {
                        self.replayStatus = .failed(checkError!)
                    } else if let finalEvent = self.event {
                        self.syncFinalReplayStatus(for: finalEvent)
                    }
                    if self.workingID == id { self.workingID = nil; self.workingKind = nil }
                    return
                }
            }

            guard self.loadID == id, let finalEvent = self.event else { return }
            if let checkError, finalEvent.matchesWithVideo == 0 {
                self.replayStatus = .failed(checkError)
            } else {
                self.syncFinalReplayStatus(for: finalEvent)
            }
        }
    }

    func update(_ operation: @escaping @MainActor (APIClient, String) async throws -> EventDetail) {
        guard let client, let sku = event?.sku, workingKind != .userEdit else { return }
        let id = UUID()
        workingID = id
        workingKind = .userEdit
        error = nil
        revision += 1
        let rev = revision
        Task {
            defer { if workingID == id { workingID = nil; workingKind = nil } }
            do {
                let result = try await operation(client, sku)
                if event?.sku == sku && revision == rev { apply(result) }
            } catch { if workingID == id { self.error = error.localizedDescription } }
        }
    }
}
