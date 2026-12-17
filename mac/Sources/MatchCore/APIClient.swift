import Foundation

public enum APIError: Error, LocalizedError, Sendable, Equatable {
    /// The engine answered with an error message meant for people.
    case server(String, status: Int)
    /// The engine could not be reached at all.
    case unreachable(String)
    /// The engine answered with something that isn't the expected JSON.
    case badResponse(String)

    public var errorDescription: String? {
        switch self {
        case .server(let m, _): m
        case .unreachable(let m): m
        case .badResponse(let m): m
        }
    }
}

/// Reads the per-run token the engine writes to `<library>/.session-token`.
public enum SessionToken {
    public static func fileURL(dataDirectory: URL) -> URL {
        dataDirectory.appendingPathComponent(".session-token")
    }

    /// `MATCH_DOWNLOADER_TOKEN` wins, as it does for the engine.
    public static func read(dataDirectory: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let t = environment["MATCH_DOWNLOADER_TOKEN"], !t.isEmpty { return t }
        guard let text = try? String(contentsOf: fileURL(dataDirectory: dataDirectory), encoding: .utf8) else { return nil }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

/// One async function per engine endpoint (the routes in server.py).
public struct APIClient: Sendable {
    public typealias TokenProvider = @Sendable (_ refresh: Bool) async throws -> String

    public let baseURL: URL
    private let session: URLSession
    private let tokenProvider: TokenProvider

    public init(baseURL: URL, session: URLSession = .shared, tokenProvider: @escaping TokenProvider) {
        self.baseURL = baseURL; self.session = session; self.tokenProvider = tokenProvider
    }

    public init(port: Int, token: String, session: URLSession = .shared) {
        self.init(baseURL: URL(string: "http://127.0.0.1:\(port)")!, session: session, tokenProvider: { _ in token })
    }

    // MARK: Reads

    public func health() async throws -> Health { try await get("api/health", timeout: 2) }
    public func library() async throws -> LibraryState { try await get("api/library") }

    /// URL for a saved clip (or its review window) that AVPlayer can stream.
    public func videoURL(clipID: String, review: Bool = false) -> URL {
        baseURL.appendingPathComponent(review ? "review" : "video").appendingPathComponent(clipID)
    }

    // MARK: Quitting

    public struct QuitState: Decodable, Sendable, Equatable { public var scheduled: Bool; public var active: Int }
    /// Asks an engine the Mac app started to exit once its downloads finish (or to stay, with `false`).
    /// An engine started some other way answers `scheduled: false` and keeps running.
    public func quitWhenIdle(_ enabled: Bool) async throws -> QuitState {
        try await post("api/quit-when-idle", ["enabled": enabled], timeout: 3)
    }

    // MARK: Events

    public func catalogue(refresh: Bool = false) async throws -> Catalogue {
        try await post("api/events/catalogue", ["refresh": refresh])
    }
    public func loadEvent(sku: String, refresh: Bool = false, scheduleOnly: Bool = false) async throws -> EventDetail {
        try await post("api/events/load", Body(["sku": .string(sku), "refresh": .bool(refresh), "scheduleOnly": .bool(scheduleOnly)]))
    }
    public func searchEvents(query: String, program: String = "", allSeasons: Bool = true) async throws -> ScoutingEventSearchResponse {
        try await post("api/events/search", Body([
            "query": .string(query),
            "program": .string(program),
            "allSeasons": .bool(allSeasons)
        ]))
    }
    /// Hides a saved event from the main list (or brings it back). Its schedule stays on this Mac.
    public func archiveEvent(sku: String, archived: Bool) async throws {
        let _: OK = try await post("api/events/archive", Body(["sku": .string(sku), "archived": .bool(archived)]))
    }
    /// Deletes the event's saved schedule and recordings. Downloaded matches are kept.
    public func removeEvent(sku: String) async throws {
        let _: OK = try await post("api/events/remove", ["sku": sku])
    }
    @discardableResult
    public func queue(_ request: QueueRequest) async throws -> QueueResult { try await post("api/events/queue", request) }

    public func calibrate(sku: String, key: String, url: String, timestamp: String) async throws -> EventDetail {
        try await post("api/events/calibrate", ["sku": sku, "key": key, "url": url, "timestamp": timestamp])
    }
    public func saveStream(sku: String, stream: StreamDraft) async throws -> EventDetail {
        try await post("api/events/streams/save", SaveStream(sku: sku, stream: stream))
    }
    public func deleteStream(sku: String, id: String) async throws -> EventDetail {
        try await post("api/events/streams/delete", ["sku": sku, "id": id])
    }
    /// Shifts every found video position in the event by `offset` seconds (negative is earlier).
    public func setTimingOffset(sku: String, offset: Double) async throws -> EventDetail {
        try await post("api/events/timing-offset", Body(["sku": .string(sku), "offset": .number(offset)]))
    }
    public func chooseStream(sku: String, key: String, id: String) async throws -> EventDetail {
        try await post("api/events/streams/choose", ["sku": sku, "key": key, "id": id])
    }
    public func discoverStreams(sku: String, refresh: Bool = false) async throws -> EventDetail {
        try await post("api/events/streams/discover", Body(["sku": .string(sku), "refresh": .bool(refresh)]))
    }
    public func probeStream(url: String) async throws -> StreamProbe { try await post("api/events/streams/probe", ["url": url]) }
    public func autoTime(sku: String, search: Bool = true) async throws -> EventDetail {
        try await post("api/events/auto-time", Body(["sku": .string(sku), "search": .bool(search)]))
    }

    // MARK: Preview

    public func previewSource(url: String) async throws -> PreviewSource { try await post("api/preview/source", ["url": url]) }

    // MARK: Scouting

    public func scoutingPlans() async throws -> ScoutingPlansResponse { try await post("api/scouting/plans", [String: String]()) }
    public func saveScoutingPlan(_ plan: ScoutingPlan) async throws -> ScoutingPlan { try await post("api/scouting/plans/save", plan) }
    public func deleteScoutingPlan(id: String) async throws { let _: OK = try await post("api/scouting/plans/delete", ["id": id]) }
    public func scoutingTeamEvents(number: String, program: String) async throws -> ScoutingTeamEventsResponse {
        try await post("api/scouting/team-events", ["number": number, "program": program])
    }
    public func scoutingEventRoster(eventID: Int? = nil, sku: String? = nil) async throws -> ScoutingEventRosterResponse {
        var payload: [String: JSONValue] = [:]
        if let eventID { payload["eventId"] = .number(Double(eventID)) }
        if let sku, !sku.isEmpty { payload["sku"] = .string(sku) }
        return try await post("api/scouting/event-roster", Body(payload))
    }
    public func scoutingSearchEvents(query: String, program: String, season: String? = nil, seasonId: Int? = nil) async throws -> ScoutingEventSearchResponse {
        var payload: [String: JSONValue] = ["query": .string(query), "program": .string(program)]
        if let season, !season.isEmpty { payload["season"] = .string(season) }
        if let seasonId { payload["seasonId"] = .number(Double(seasonId)) }
        return try await post("api/scouting/events/search", Body(payload))
    }
    public func setVEXEventsAPIKey(_ key: String) async throws {
        let _: OK = try await post("api/events/api-key", ["key": key])
    }
    public func scoutingStartDiscovery(planID: String, refresh: Bool = false, retryFailedOnly: Bool = false,
                                       checkRemaining: Bool = false, mode: ScoutingScanMode = .full,
                                       savedTeams: [String] = []) async throws -> ScoutingDiscoverySnapshot {
        try await post("api/scouting/discovery/start", Body([
            "planId": .string(planID),
            "refresh": .bool(refresh),
            "retryFailedOnly": .bool(retryFailedOnly),
            "checkRemaining": .bool(checkRemaining),
            "mode": .string(mode.rawValue),
            "savedTeams": .array(savedTeams.map(JSONValue.string))
        ]))
    }
    public func scoutingDiscoveryStatus(planID: String) async throws -> ScoutingDiscoverySnapshot {
        try await post("api/scouting/discovery/status", ["planId": planID])
    }
    private struct DiscoveryPollResponse: Decodable {
        let snapshot: ScoutingDiscoverySnapshot?
        let delta: Delta?

        init(from decoder: Decoder) throws {
            let body = try decoder.container(keyedBy: CodingKeys.self)
            delta = try body.decodeIfPresent(Delta.self, forKey: .delta)
            let unchanged = try body.decodeIfPresent(Bool.self, forKey: .unchanged) == true
            if delta != nil || unchanged {
                snapshot = nil
            } else {
                snapshot = try ScoutingDiscoverySnapshot(from: decoder)
            }
        }

        struct Delta: Decodable {
            let baseUpdatedAt: Double
            var snapshot: ScoutingDiscoverySnapshot
            let eventOrder: [String]?
        }
        private enum CodingKeys: String, CodingKey { case unchanged, delta }
    }
    public func scoutingDiscoveryUpdate(from previous: ScoutingDiscoverySnapshot) async throws -> ScoutingDiscoverySnapshot? {
        guard let stamp = previous.updatedAt else { return try await scoutingDiscoveryStatus(planID: previous.planId) }
        let reply: DiscoveryPollResponse = try await post("api/scouting/discovery/status", Body([
            "planId": .string(previous.planId), "sinceUpdatedAt": .number(stamp), "delta": .bool(true)
        ]))
        guard var delta = reply.delta else { return reply.snapshot }
        guard delta.baseUpdatedAt == stamp else { return try await scoutingDiscoveryStatus(planID: previous.planId) }
        var rows = Dictionary(previous.events.map { ($0.sku, $0) }, uniquingKeysWith: { _, latest in latest })
        for entry in delta.snapshot.events { rows[entry.sku] = entry }
        let keys = delta.eventOrder ?? previous.events.map(\.sku)
        delta.snapshot.events = keys.compactMap { rows[$0] }
        return delta.snapshot
    }
    public func scoutingDiscoveryUpdate(planID: String, sinceUpdatedAt: Double) async throws -> ScoutingDiscoverySnapshot? {
        let result: DiscoveryPollResponse = try await post("api/scouting/discovery/status", Body([
            "planId": .string(planID),
            "sinceUpdatedAt": .number(sinceUpdatedAt)
        ]))
        return result.snapshot
    }
    public func scoutingCancelDiscovery(planID: String) async throws -> ScoutingDiscoverySnapshot {
        try await post("api/scouting/discovery/cancel", ["planId": planID])
    }
    public func scoutingRecheckEvent(planID: String, sku: String) async throws -> ScoutingDiscoverySnapshot {
        try await post("api/scouting/discovery/recheck-event", ["planId": planID, "sku": sku])
    }
    public func scoutingSaveRecording(planID: String, sku: String, stream: StreamDraft) async throws -> ScoutingDiscoverySnapshot {
        let streamPayload = JSONValue.object([
            "id": stream.id.map(JSONValue.string) ?? .null,
            "label": .string(stream.label),
            "url": .string(stream.url),
            "divisionId": .string(stream.divisionId),
            "date": .string(stream.date),
            "field": .string(stream.field),
            "syncMode": .string(stream.syncMode),
            "basis": .string(stream.basis),
            "offset": .number(stream.offset),
            "duration": stream.duration.map(JSONValue.number) ?? .null,
            "enabled": .bool(stream.enabled),
            "firstMatch": .string(stream.firstMatch),
            "lastMatch": .string(stream.lastMatch),
            "anchorKey": .string(stream.anchorKey),
            "anchorPosition": .number(stream.anchorPosition),
            "wallStart": .string(stream.wallStart),
            "fillOnly": .bool(stream.fillOnly),
            "metadata": stream.metadata
        ])
        return try await post("api/scouting/discovery/save-recording", Body([
            "planId": .string(planID),
            "sku": .string(sku),
            "stream": streamPayload
        ]))
    }
    public func scoutingCalibrateMatch(planID: String, sku: String, matchKey: String, url: String, timestamp: Double, mapToRecording: Bool = false) async throws -> ScoutingDiscoverySnapshot {
        try await post("api/scouting/discovery/calibrate-match", Body([
            "planId": .string(planID),
            "sku": .string(sku),
            "key": .string(matchKey),
            "url": .string(url),
            "timestamp": .number(timestamp),
            "mapToRecording": .bool(mapToRecording)
        ]))
    }
    public func scoutingFindTeamAppearances(planID: String, teamNumber: String) async throws -> ScoutingTeamAppearanceResponse {
        try await post("api/scouting/discovery/find-team-events", ["planId": planID, "teamNumber": teamNumber])
    }
    public func scoutingQueue(_ request: ScoutingQueueRequest) async throws -> ScoutingQueueResponse {
        try await post("api/scouting/queue", request)
    }

    // MARK: Clips

    /// Returns the new clip's id.
    @discardableResult
    public func addClip(_ clip: NewClip) async throws -> String {
        struct Created: Decodable { var id: String }
        let created: Created = try await post("api/clips", clip)
        return created.id
    }
    public func retry(clipID: String) async throws { try await clipAction(clipID, "retry") }
    public func cancel(clipID: String) async throws { try await clipAction(clipID, "cancel") }
    public func delete(clipID: String) async throws { try await clipAction(clipID, "delete") }
    public func setNotes(clipID: String, notes: String) async throws { try await clipAction(clipID, "notes", ["notes": notes]) }
    /// Saves the start and end chosen in the review window (seconds into the review recording).
    public func setBounds(clipID: String, start: String, end: String) async throws {
        try await clipAction(clipID, "bounds", ["start": start, "end": end])
    }

    /// Trims or extends a saved clip to a new range of its recording (seconds). Extending downloads the footage again.
    public func adjustClip(clipID: String, start: Double, end: Double) async throws {
        try await clipAction(clipID, "adjust", ["start": String(start), "end": String(end)])
    }

    // MARK: Plumbing

    private struct Body: Encodable {
        var values: [String: JSONValue]
        init(_ values: [String: JSONValue]) { self.values = values }
        func encode(to encoder: Encoder) throws { try values.encode(to: encoder) }
    }
    private struct SaveStream: Encodable { var sku: String; var stream: StreamDraft }
    private struct OK: Decodable { var ok: Bool? }

    private func clipAction(_ id: String, _ action: String, _ body: [String: String] = [:]) async throws {
        let _: OK = try await post("api/clips/\(id)/\(action)", body)
    }

    private func get<T: Decodable>(_ path: String, timeout: TimeInterval = 15) async throws -> T {
        var request = URLRequest(url: baseURL.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = timeout
        return try await send(request)
    }

    private func post<T: Decodable, B: Encodable>(_ path: String, _ body: B, timeout: TimeInterval = 120) async throws -> T {
        let data = try JSONEncoder().encode(body)
        var forceRefresh = false
        while true {
            var request = URLRequest(url: baseURL.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData)
            request.httpMethod = "POST"
            request.httpBody = data
            request.timeoutInterval = timeout
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(try await tokenProvider(forceRefresh), forHTTPHeaderField: "X-Scout-Token")
            do { return try await send(request) }
            catch APIError.server(_, 403) where !forceRefresh {
                // The engine may have restarted with a new token: read it again once.
                forceRefresh = true
            }
        }
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch is CancellationError { throw CancellationError() }
        catch let e as URLError where e.code == .cancelled { throw CancellationError() }
        catch let e as URLError where e.code == .timedOut {
            // A slow lookup (event load, automatic timing) can outlast the timeout while the engine is fine.
            throw APIError.unreachable("This is taking longer than expected. The engine may still finish it; check again in a moment.")
        }
        catch {
            throw APIError.unreachable("Match Downloader’s engine isn’t responding. Reopen the app to restart it.")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let sent = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
            // A bare "Not found" is an unknown route (an older engine); anything else explains itself,
            // such as a download that was deleted in another window.
            let message = status == 404 && (sent == nil || sent == "Not found")
                ? "The engine doesn’t support this yet. It may be an older copy still running in the background. Quit it and reopen Match Downloader."
                : sent
            throw APIError.server(message ?? "The request failed.", status: status)
        }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw APIError.badResponse("The engine sent something this version of the app can’t read.") }
    }
}
