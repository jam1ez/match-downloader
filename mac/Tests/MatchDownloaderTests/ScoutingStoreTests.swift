import Foundation
import Testing
import MatchCore
@testable import MatchDownloader

private final class ScoutingStubBackend: @unchecked Sendable {
    let lock = NSLock()
    private var savedPlans: [String: ScoutingPlan] = [:]
    var failRoster = false
    var officialRoster: [ScoutingTeam] = []
    var pollSnapshots: [ScoutingDiscoverySnapshot] = []
    var pollIndex = 0
    var recoverySnapshot: ScoutingDiscoverySnapshot?
    var appearanceResponse: ScoutingTeamAppearanceResponse?
    var lastRecordedPath: String?

    func reset() {
        lock.lock(); defer { lock.unlock() }
        savedPlans = [:]
        failRoster = false
        officialRoster = []
        pollSnapshots = []
        pollIndex = 0
        recoverySnapshot = nil
        appearanceResponse = nil
        lastRecordedPath = nil
    }

    func configureRoster(fail: Bool, teams: [ScoutingTeam] = []) {
        lock.lock(); defer { lock.unlock() }
        failRoster = fail
        officialRoster = teams
    }

    func setPollSnapshots(_ snapshots: [ScoutingDiscoverySnapshot]) {
        lock.lock(); defer { lock.unlock() }
        pollSnapshots = snapshots
        pollIndex = 0
    }

    func handle(_ request: ScoutingStubProtocol) {
        let path = request.request.url!.path
        var data = request.request.httpBody ?? Data()
        if data.isEmpty, let stream = request.request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }

        if path == "/api/scouting/plans" {
            lock.lock()
            let list = savedPlans.values.sorted { ($0.updated ?? 0) > ($1.updated ?? 0) }
            lock.unlock()
            let response = ScoutingPlansResponse(
                plans: list,
                defaults: ScoutingDefaults(program: "V5RC", season: "2025-2026", budgetMinutes: 20)
            )
            let body = try! JSONEncoder().encode(response)
            request.reply(200, body)
            return
        }

        if path == "/api/scouting/plans/save" {
            var incoming = try! JSONDecoder().decode(ScoutingPlan.self, from: data)
            lock.lock()
            let now = Date().timeIntervalSince1970
            if incoming.id.isEmpty {
                incoming.id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                incoming.rosterRevision = 1
                incoming.created = now
            } else if let existing = savedPlans[incoming.id] {
                let oldNums = existing.teams.map(\.number)
                let newNums = incoming.teams.map(\.number)
                incoming.rosterRevision = oldNums == newNums ? existing.rosterRevision : existing.rosterRevision + 1
                incoming.created = existing.created ?? now
            }
            incoming.updated = now
            savedPlans[incoming.id] = incoming
            lock.unlock()
            request.reply(200, try! JSONEncoder().encode(incoming))
            return
        }

        if path == "/api/scouting/plans/delete" {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: String]
            let id = obj?["id"] ?? ""
            lock.lock()
            savedPlans.removeValue(forKey: id)
            lock.unlock()
            request.reply(200, Data(#"{"ok":true}"#.utf8))
            return
        }

        if path == "/api/scouting/event-roster" {
            lock.lock(); let fail = failRoster; let roster = officialRoster; lock.unlock()
            if fail {
                request.reply(400, Data(#"{"error":"Event service unavailable"}"#.utf8))
            } else {
                request.reply(200, try! JSONEncoder().encode(ScoutingEventRosterResponse(teams: roster)))
            }
            return
        }

        if path == "/api/scouting/discovery/start" {
            lock.lock()
            let snap = pollSnapshots.first ?? ScoutingDiscoverySnapshot(planId: "p", status: "complete")
            pollIndex = min(1, pollSnapshots.count)
            lock.unlock()
            request.reply(200, try! JSONEncoder().encode(snap))
            return
        }

        if path == "/api/scouting/discovery/status" {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let sinceUpdatedAt = obj?["sinceUpdatedAt"] as? Double
            lock.lock()
            let idx = min(pollIndex, max(0, pollSnapshots.count - 1))
            let snap = pollSnapshots.isEmpty ? ScoutingDiscoverySnapshot(planId: "p", status: "idle") : pollSnapshots[idx]
            if pollIndex < pollSnapshots.count { pollIndex += 1 }
            lock.unlock()
            if let sinceUpdatedAt, sinceUpdatedAt == snap.updatedAt {
                request.reply(200, Data(#"{"unchanged":true}"#.utf8))
            } else if let sinceUpdatedAt, obj?["delta"] as? Bool == true {
                var updated = snap
                updated.events = Array(snap.events.prefix(1))
                let encoded = try! JSONEncoder().encode(updated)
                let delta: [String: Any] = [
                    "baseUpdatedAt": sinceUpdatedAt,
                    "snapshot": try! JSONSerialization.jsonObject(with: encoded)
                ]
                request.reply(200, try! JSONSerialization.data(withJSONObject: ["delta": delta]))
            } else {
                request.reply(200, try! JSONEncoder().encode(snap))
            }
            return
        }

        if path == "/api/scouting/discovery/recheck-event" ||
            path == "/api/scouting/discovery/save-recording" ||
            path == "/api/scouting/discovery/calibrate-match" {
            lock.lock()
            lastRecordedPath = path
            let snap = recoverySnapshot ?? ScoutingDiscoverySnapshot(planId: "p", status: "complete")
            lock.unlock()
            request.reply(200, try! JSONEncoder().encode(snap))
            return
        }

        if path == "/api/scouting/discovery/find-team-events" {
            lock.lock()
            lastRecordedPath = path
            let resp = appearanceResponse ?? ScoutingTeamAppearanceResponse(team: "777A", program: "V5RC", season: "2026-2027: Override")
            lock.unlock()
            request.reply(200, try! JSONEncoder().encode(resp))
            return
        }

        if path == "/api/scouting/queue" {
            lock.lock()
            lastRecordedPath = path
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let sku = (obj?["sku"] as? String) ?? "RE-V5RC-26-7001"
            let keys = (obj?["keys"] as? [String]) ?? []
            lock.unlock()
            let resp = ScoutingQueueResponse(
                sku: sku,
                added: keys.map { "clip-\($0)" },
                acceptedKeys: keys
            )
            request.reply(201, try! JSONEncoder().encode(resp))
            return
        }

        request.reply(404, Data(#"{"error":"Not found"}"#.utf8))
    }
}

private final class ScoutingStubProtocol: URLProtocol, @unchecked Sendable {
    static let backend = ScoutingStubBackend()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.backend.handle(self) }
    override func stopLoading() {}
    func reply(_ status: Int, _ body: Data) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) @MainActor
struct ScoutingStoreTests {
    @Test func watchProgressRetainsOrderFlagsAndResumeForEachPlan() throws {
        let suite = "ScoutingWatchTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var state = ScoutingWatchProgress()
        state.include(["event#2", "event#1", "EVENT#2"])
        state.watched = ["EVENT#2"]
        state.flagged = ["EVENT#1"]
        state.currentID = "EVENT#1"
        state.save(planID: "one", defaults: defaults)
        let restored = ScoutingWatchProgress.read(planID: "one", defaults: defaults)
        #expect(restored.order == ["EVENT#2", "EVENT#1"])
        #expect(restored.watched == ["EVENT#2"])
        #expect(restored.flagged == ["EVENT#1"])
        #expect(restored.currentID == "EVENT#1")
        #expect(ScoutingWatchProgress.read(planID: "two", defaults: defaults).order.isEmpty)
    }

    private func makeClient() -> (APIClient, URLSession, UserDefaults, String) {
        ScoutingStubProtocol.backend.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScoutingStubProtocol.self]
        let session = URLSession(configuration: config)
        let suiteName = "ScoutingStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let client = APIClient(port: 8799, token: "fixture", session: session)
        return (client, session, defaults, suiteName)
    }

    @Test func planAndPriorityStateSurviveRelaunchAndRosterEdit() async throws {
        let (client, session, defaults, suiteName) = makeClient()
        defer {
            session.invalidateAndCancel()
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let store1 = ScoutingStore(defaultsStore: defaults)
        store1.client = client
        await store1.loadPlans()
        #expect(store1.plans.isEmpty)

        let draft = ScoutingPlan(
            name: "Imported Offline Roster",
            program: "V5RC",
            season: "2025-2026",
            rosterSource: "paste",
            teams: [
                ScoutingTeam(number: "50881A", name: "My Bot"),
                ScoutingTeam(number: "10F", name: "Star Rival"),
                ScoutingTeam(number: "0042B", name: "Zero Bot"),
            ],
            myTeam: "50881A",
            excludeMyTeamFromCoverage: true,
            starredTeams: ["10F"],
            viewingBudgetMinutes: 20
        )

        let saved = try #require(await store1.savePlan(draft))
        await store1.setViewingBudget(30)
        #expect(store1.activePlan?.viewingBudgetMinutes == 30)
        #expect(store1.activePlan?.starredTeams == ["10F"])
        #expect(store1.activePlan?.myTeam == "50881A")

        // Simulate app relaunch with a fresh ScoutingStore sharing the same client & UserDefaults
        let store2 = ScoutingStore(defaultsStore: defaults)
        store2.client = client
        await store2.loadPlans()

        let reopened = try #require(store2.activePlan)
        #expect(reopened.id == saved.id)
        #expect(reopened.name == "Imported Offline Roster")
        #expect(reopened.viewingBudgetMinutes == 30)
        #expect(reopened.starredTeams == ["10F"])
        #expect(reopened.myTeam == "50881A")
        #expect(reopened.opponentTeams.map(\.number) == ["10F", "0042B"])

        // Roster edit preserves stars/myTeam and bumps revision
        var edited = reopened
        edited.teams.append(ScoutingTeam(number: "9999X"))
        let updated = try #require(await store2.savePlan(edited))
        #expect(updated.rosterRevision == 2)
        #expect(updated.starredTeams == ["10F"])
        #expect(updated.myTeam == "50881A")
    }

    @Test func builtInRoutesIncludeScoutingAndPreserveEventSKUs() {
        #expect(WorkspaceView.isBuiltInRoute("downloads"))
        #expect(WorkspaceView.isBuiltInRoute("scouting"))
        #expect(WorkspaceView.isBuiltInRoute("clip"))
        #expect(!WorkspaceView.isBuiltInRoute("RE-V5RC-25-9904"))
        #expect(!WorkspaceView.isBuiltInRoute("VE-V5-26-65786"))
    }

    @Test func rosterRefreshPreservesPlanOnErrorAndUpdatesDiffOnApply() async throws {
        let (client, session, defaults, suiteName) = makeClient()
        defer {
            session.invalidateAndCancel()
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        let store = ScoutingStore(defaultsStore: defaults, pollInterval: .milliseconds(20))
        store.client = client

        let saved = try #require(await store.savePlan(ScoutingPlan(
            name: "Linked Event",
            program: "V5RC",
            season: "2026-2027",
            targetEvent: TargetEventRef(sku: "RE-V5RC-26-5084", name: "Seaquam", eventId: 65084),
            rosterSource: "event",
            teams: [ScoutingTeam(number: "96Z"), ScoutingTeam(number: "10F"), ScoutingTeam(number: "777A")],
            myTeam: "96Z",
            starredTeams: ["10F", "777A"]
        )))

        ScoutingStubProtocol.backend.configureRoster(fail: true)

        do {
            _ = try await store.previewRosterRefresh(for: saved)
            Issue.record("Expected roster refresh failure")
        } catch {
            #expect(store.activePlan?.teams.map(\.number) == ["96Z", "10F", "777A"])
        }

        ScoutingStubProtocol.backend.configureRoster(fail: false, teams: [
            ScoutingTeam(number: "96Z", providerId: 189332),
            ScoutingTeam(number: "10F", providerId: 3511),
            ScoutingTeam(number: "2222B", providerId: 9001),
        ])

        let diff = try await store.previewRosterRefresh(for: saved)
        #expect(diff.added.map(\.number) == ["2222B"])
        #expect(diff.removed.map(\.number) == ["777A"])

        let applied = try #require(await store.applyRosterRefresh(diff, to: saved))
        #expect(applied.teams.map(\.number) == ["96Z", "10F", "2222B"])
        #expect(applied.starredTeams == ["10F"])
        #expect(applied.rosterRevision == 2)
    }

    @Test func discoveryPollingStreamsPartialUpdatesToCompletion() async throws {
        let (client, session, defaults, suiteName) = makeClient()
        defer {
            session.invalidateAndCancel()
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        let store = ScoutingStore(defaultsStore: defaults, pollInterval: .milliseconds(25))
        store.client = client

        let saved = try #require(await store.savePlan(ScoutingPlan(
            name: "Discovery Poll Test",
            program: "V5RC",
            season: "2026-2027",
            teams: [ScoutingTeam(number: "10F")]
        )))

        let running = ScoutingDiscoverySnapshot(
            planId: saved.id, rosterRevision: 1, status: "running", phase: "Checking 1/2", completedSteps: 1, totalSteps: 2,
            events: [
                ScoutingDiscoveredEvent(sku: "RE-V5RC-26-7001", name: "Ev 1", status: "played", playedMatchCount: 1),
                ScoutingDiscoveredEvent(sku: "RE-V5RC-26-7002", name: "Ev 2", status: "registered_only")
            ],
            updatedAt: 1
        )
        let complete = ScoutingDiscoverySnapshot(
            planId: saved.id, rosterRevision: 1, status: "complete", phase: "Done", completedSteps: 2, totalSteps: 2,
            events: [
                ScoutingDiscoveredEvent(sku: "RE-V5RC-26-7001", name: "Ev 1", status: "played", playedMatchCount: 2),
                ScoutingDiscoveredEvent(sku: "RE-V5RC-26-7002", name: "Ev 2", status: "registered_only")
            ],
            updatedAt: 2
        )

        ScoutingStubProtocol.backend.setPollSnapshots([running, running, complete])

        await store.startDiscovery()
        #expect(store.activeDiscovery?.status == "running")

        for _ in 0..<40 {
            if store.activeDiscovery?.status == "complete" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(store.activeDiscovery?.status == "complete")
        #expect(store.activeDiscovery?.events.first?.playedMatchCount == 2)
        #expect(store.activeDiscovery?.events.last?.sku == "RE-V5RC-26-7002")
    }

    @Test func phase3RecoveryActionsUpdateDiscoverySnapshotWithoutResettingPlan() async throws {
        let (client, session, defaults, suiteName) = makeClient()
        defer {
            session.invalidateAndCancel()
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        let store = ScoutingStore(defaultsStore: defaults, pollInterval: .milliseconds(25))
        store.client = client

        let saved = try #require(await store.savePlan(ScoutingPlan(
            name: "Recovery Actions Plan",
            program: "V5RC",
            season: "2026-2027",
            teams: [ScoutingTeam(number: "10F"), ScoutingTeam(number: "777A")]
        )))

        let readyMatch = ScoutingDiscoveredMatch(
            eventSku: "RE-V5RC-26-7001",
            eventName: "Ev 1",
            matchKey: "1:1",
            label: "Q1",
            opponentTeams: ["10F"],
            played: true,
            readiness: .ready,
            eligible: true,
            url: "https://www.youtube.com/watch?v=Demo1234567",
            timestamp: 600,
            timing: "Manual calibration"
        )
        let updated = ScoutingDiscoverySnapshot(
            planId: saved.id,
            rosterRevision: 1,
            status: "complete",
            phase: "Updated",
            events: [
                ScoutingDiscoveredEvent(
                    sku: "RE-V5RC-26-7001",
                    name: "Ev 1",
                    status: "played",
                    playedMatchCount: 1,
                    matches: [readyMatch],
                    replayStatus: "ready",
                    readyMatchCount: 1,
                    needsTimingCount: 0
                )
            ]
        )

        ScoutingStubProtocol.backend.recoverySnapshot = updated
        ScoutingStubProtocol.backend.appearanceResponse = ScoutingTeamAppearanceResponse(
            team: "777A",
            program: "V5RC",
            season: "2026-2027: Override",
            seasonId: 204,
            events: [
                ScoutingEventAppearance(sku: "RE-V5RC-26-9200", name: "Earlier Qualifier", season: "2026-2027: Override", seasonId: 204)
            ]
        )

        await store.recheckEvent(sku: "RE-V5RC-26-7001")
        #expect(store.activeDiscovery?.readyMatches.count == 1)
        #expect(ScoutingStubProtocol.backend.lastRecordedPath == "/api/scouting/discovery/recheck-event")

        try await store.saveRecording(sku: "RE-V5RC-26-7001", draft: StreamDraft(url: "https://www.youtube.com/watch?v=Demo1234567", date: "2026-10-10"))
        #expect(ScoutingStubProtocol.backend.lastRecordedPath == "/api/scouting/discovery/save-recording")

        try await store.calibrateMatch(sku: "RE-V5RC-26-7001", matchKey: "1:1", url: "https://www.youtube.com/watch?v=Demo1234567", timestamp: 600, mapToRecording: true)
        #expect(ScoutingStubProtocol.backend.lastRecordedPath == "/api/scouting/discovery/calibrate-match")

        let apps = try await store.findTeamAppearances(teamNumber: "777A")
        #expect(apps.events.map(\.sku) == ["RE-V5RC-26-9200"])
        #expect(store.activePlan?.id == saved.id)
        #expect(store.activeDiscovery?.readyMatches.count == 1)
    }

    @Test func phase4SelectionActionsPreserveRevisionAndDiscoverySnapshot() async throws {
        let (client, session, defaults, suiteName) = makeClient()
        defer {
            session.invalidateAndCancel()
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        let store = ScoutingStore(defaultsStore: defaults, pollInterval: .milliseconds(25))
        store.client = client

        let saved = try #require(await store.savePlan(ScoutingPlan(
            name: "Recommendations Plan",
            program: "V5RC",
            season: "2026-2027",
            teams: [ScoutingTeam(number: "10F"), ScoutingTeam(number: "20G")]
        )))

        await store.includeMatch("RE-V5RC-26-7001#1:1")
        #expect(store.activePlan?.selectedMatchKeys == ["RE-V5RC-26-7001#1:1"])
        #expect(store.activePlan?.rosterRevision == saved.rosterRevision)

        await store.swapMatch(oldMatchID: "RE-V5RC-26-7001#1:1", newMatchID: "RE-V5RC-26-7001#1:2")
        #expect(store.activePlan?.selectedMatchKeys == ["RE-V5RC-26-7001#1:2"])
        #expect(store.activePlan?.excludedMatchKeys == ["RE-V5RC-26-7001#1:1"])

        await store.removeMatch("RE-V5RC-26-7001#1:2")
        #expect(store.activePlan?.selectedMatchKeys.isEmpty == true)
        #expect(Set(store.activePlan?.excludedMatchKeys ?? []) == Set(["RE-V5RC-26-7001#1:1", "RE-V5RC-26-7001#1:2"]))

        await store.resetRecommendations()
        #expect(store.activePlan?.selectedMatchKeys.isEmpty == true)
        #expect(store.activePlan?.excludedMatchKeys.isEmpty == true)
        #expect(store.activePlan?.rosterRevision == saved.rosterRevision)

        let queueRes = try await client.scoutingQueue(
            ScoutingQueueRequest(planId: saved.id, sku: "RE-V5RC-26-7001", keys: ["1:1", "1:2"])
        )
        #expect(queueRes.acceptedKeys == ["1:1", "1:2"])
        #expect(ScoutingStubProtocol.backend.lastRecordedPath == "/api/scouting/queue")
    }
}
