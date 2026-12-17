import Foundation

public enum VEXProgram: String, Codable, Sendable, Hashable, CaseIterable, Identifiable {
    case v5rc = "V5RC"
    case viqrc = "VIQRC"
    case vurc = "VURC"
    case vairc = "VAIRC"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .v5rc: "V5RC"
        case .viqrc: "VIQRC"
        case .vurc: "VEX U (VURC)"
        case .vairc: "VEX AI (VAIRC)"
        }
    }
}

public struct ScoutingDefaults: Codable, Sendable, Hashable {
    public var program: String
    public var season: String
    public var budgetMinutes: Int

    public init(program: String = "V5RC", season: String = "2025-2026", budgetMinutes: Int = 20) {
        self.program = program
        self.season = season
        self.budgetMinutes = budgetMinutes
    }

    public static let fallback = ScoutingDefaults()
}

public struct TargetEventRef: Codable, Sendable, Hashable {
    public var sku: String
    public var name: String?
    public var eventId: Int?
    public var start: String?
    public var end: String?
    public var sourceUrl: String?

    public init(sku: String, name: String? = nil, eventId: Int? = nil, start: String? = nil, end: String? = nil, sourceUrl: String? = nil) {
        self.sku = sku
        self.name = name
        self.eventId = eventId
        self.start = start
        self.end = end
        self.sourceUrl = sourceUrl
    }
}

public struct ScoutingTeam: Codable, Sendable, Hashable, Identifiable {
    public var number: String
    public var rawNumber: String?
    public var name: String?
    public var organization: String?
    public var location: String?
    public var providerId: Int?

    public var id: String { number }

    public init(number: String, rawNumber: String? = nil, name: String? = nil, organization: String? = nil, location: String? = nil, providerId: Int? = nil) {
        self.number = number
        self.rawNumber = rawNumber
        self.name = name
        self.organization = organization
        self.location = location
        self.providerId = providerId
    }
}

public struct ScoutingPlan: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var program: String
    public var season: String
    public var seasonId: Int?
    public var targetEvent: TargetEventRef?
    public var rosterSource: String
    public var rosterRevision: Int
    public var teams: [ScoutingTeam]
    public var myTeam: String?
    public var excludeMyTeamFromCoverage: Bool
    public var starredTeams: [String]
    public var viewingBudgetMinutes: Int
    public var selectedMatchKeys: [String]
    public var excludedMatchKeys: [String]
    public var created: Double?
    public var updated: Double?

    public init(
        id: String = "",
        name: String,
        program: String = "V5RC",
        season: String = "2025-2026",
        seasonId: Int? = nil,
        targetEvent: TargetEventRef? = nil,
        rosterSource: String = "paste",
        rosterRevision: Int = 1,
        teams: [ScoutingTeam],
        myTeam: String? = nil,
        excludeMyTeamFromCoverage: Bool = true,
        starredTeams: [String] = [],
        viewingBudgetMinutes: Int = 20,
        selectedMatchKeys: [String] = [],
        excludedMatchKeys: [String] = [],
        created: Double? = nil,
        updated: Double? = nil
    ) {
        self.id = id
        self.name = name
        self.program = program
        self.season = season
        self.seasonId = seasonId
        self.targetEvent = targetEvent
        self.rosterSource = rosterSource
        self.rosterRevision = rosterRevision
        self.teams = teams
        self.myTeam = myTeam
        self.excludeMyTeamFromCoverage = excludeMyTeamFromCoverage
        self.starredTeams = starredTeams
        self.viewingBudgetMinutes = viewingBudgetMinutes
        self.selectedMatchKeys = selectedMatchKeys
        self.excludedMatchKeys = excludedMatchKeys
        self.created = created
        self.updated = updated
    }

    public var opponentTeams: [ScoutingTeam] {
        guard excludeMyTeamFromCoverage, let mine = myTeam, !mine.isEmpty else { return teams }
        return teams.filter { $0.number.uppercased() != mine.uppercased() }
    }

    public func isStarred(_ number: String) -> Bool {
        let target = number.uppercased()
        return starredTeams.contains { $0.uppercased() == target }
    }

    public func isMyTeam(_ number: String) -> Bool {
        guard let mine = myTeam, !mine.isEmpty else { return false }
        return mine.uppercased() == number.uppercased()
    }
}

public struct ScoutingPlansResponse: Codable, Sendable, Hashable {
    public var plans: [ScoutingPlan]
    public var defaults: ScoutingDefaults

    public init(plans: [ScoutingPlan], defaults: ScoutingDefaults) {
        self.plans = plans
        self.defaults = defaults
    }
}

public struct ScoutingEventOption: Codable, Sendable, Hashable, Identifiable {
    public var targetEvent: TargetEventRef
    public var program: String
    public var season: String
    public var seasonId: Int?
    public var location: String?

    public var id: String { targetEvent.sku }
    public var name: String { targetEvent.name ?? id }

    public init(
        targetEvent: TargetEventRef,
        program: String,
        season: String = "",
        seasonId: Int? = nil,
        location: String? = nil
    ) {
        self.targetEvent = targetEvent
        self.program = program
        self.season = season
        self.seasonId = seasonId
        self.location = location
    }
}

public struct ScoutingTeamEventsResponse: Codable, Sendable, Hashable {
    public var team: ScoutingTeam
    public var events: [ScoutingEventOption]
}

public struct ScoutingEventRosterResponse: Codable, Sendable, Hashable {
    public var teams: [ScoutingTeam]

    public init(teams: [ScoutingTeam]) {
        self.teams = teams
    }
}

public struct ScoutingEventSearchResponse: Codable, Sendable, Hashable {
    public var events: [ScoutingEventOption]
    public var mode: String
    public var season: String?
    public var seasonId: Int?
    public var cached: Bool?
    public var warning: String?
    public var unresolvedSkus: [String]?

    public init(
        events: [ScoutingEventOption],
        mode: String = "search",
        season: String? = nil,
        seasonId: Int? = nil,
        cached: Bool? = nil,
        warning: String? = nil,
        unresolvedSkus: [String]? = nil
    ) {
        self.events = events
        self.mode = mode
        self.season = season
        self.seasonId = seasonId
        self.cached = cached
        self.warning = warning
        self.unresolvedSkus = unresolvedSkus
    }
}

public struct RosterRefreshDiff: Sendable, Hashable {
    public var added: [ScoutingTeam]
    public var removed: [ScoutingTeam]
    public var unchanged: [ScoutingTeam]
    public var officialTeams: [ScoutingTeam]
    public var preservedStars: [String]
    public var droppedStars: [String]

    public var hasChanges: Bool { !added.isEmpty || !removed.isEmpty }

    public init(
        added: [ScoutingTeam],
        removed: [ScoutingTeam],
        unchanged: [ScoutingTeam],
        officialTeams: [ScoutingTeam],
        preservedStars: [String],
        droppedStars: [String]
    ) {
        self.added = added
        self.removed = removed
        self.unchanged = unchanged
        self.officialTeams = officialTeams
        self.preservedStars = preservedStars
        self.droppedStars = droppedStars
    }

    public static func compute(current: ScoutingPlan, official: [ScoutingTeam]) -> RosterRefreshDiff {
        var dedupedOfficial: [ScoutingTeam] = []
        var seenOfficial = Set<String>()
        for team in official {
            let key = RosterParser.canonicalTeamNumber(team.number)
            guard !key.isEmpty, !seenOfficial.contains(key) else { continue }
            seenOfficial.insert(key)
            var normalized = team
            normalized.number = key
            dedupedOfficial.append(normalized)
        }

        let currentByNum = Dictionary(current.teams.map { ($0.number.uppercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let officialNums = Set(dedupedOfficial.map { $0.number.uppercased() })
        let currentNums = Set(currentByNum.keys)

        let added = dedupedOfficial.filter { !currentNums.contains($0.number.uppercased()) }
        let unchanged = dedupedOfficial.filter { currentNums.contains($0.number.uppercased()) }
        let removed = current.teams.filter { !officialNums.contains($0.number.uppercased()) }

        var preservedStars: [String] = []
        var droppedStars: [String] = []
        for star in current.starredTeams {
            let upper = star.uppercased()
            if officialNums.contains(upper) {
                if !preservedStars.contains(upper) { preservedStars.append(upper) }
            } else {
                if !droppedStars.contains(upper) { droppedStars.append(upper) }
            }
        }

        return RosterRefreshDiff(
            added: added,
            removed: removed,
            unchanged: unchanged,
            officialTeams: dedupedOfficial,
            preservedStars: preservedStars,
            droppedStars: droppedStars
        )
    }

    public func applying(to plan: ScoutingPlan) -> ScoutingPlan {
        var updated = plan
        updated.teams = officialTeams
        updated.rosterSource = "event"
        updated.starredTeams = preservedStars
        return updated
    }
}

public func vexEventResultsURL(sku: String, program: String) -> URL? {
    let category: String
    switch VEXProgram(rawValue: program) {
    case .viqrc: category = "vex-iq-competition"
    case .vurc: category = "college-competition"
    case .vairc: category = "vex-ai-competition"
    default: category = "vex-robotics-competition"
    }
    return URL(string: "https://events.vex.com/robot-competitions")?
        .appendingPathComponent(category)
        .appendingPathComponent(sku + ".html")
}

public enum MatchReadiness: String, Codable, Sendable, Hashable, CaseIterable {
    case ready
    case needsTiming = "needs_timing"
    case noReplay = "no_replay"
    case unavailable
    case couldNotCheck = "could_not_check"
    case notChecked = "not_checked"

    public var label: String {
        switch self {
        case .ready: "Ready to preview"
        case .needsTiming: "Needs timing"
        case .noReplay: "No replay found"
        case .unavailable: "Unavailable"
        case .couldNotCheck: "Couldn't check"
        case .notChecked: "Replay not checked"
        }
    }

    public var shortLabel: String {
        switch self {
        case .ready: "Ready"
        case .needsTiming: "Needs timing"
        case .noReplay: "No replay"
        case .unavailable: "Unavailable"
        case .couldNotCheck: "Couldn't check"
        case .notChecked: "Not checked"
        }
    }

    public var needsRecovery: Bool {
        self != .ready
    }
}

public struct ScoutingReplayCandidate: Codable, Sendable, Hashable, Identifiable {
    public var url: String
    public var label: String
    public var source: String
    public var platform: String
    public var divisionId: String?
    public var duration: Double?
    public var startEstimate: String?
    public var error: String?
    public var permanentError: Bool?

    public var id: String { url }

    public init(
        url: String,
        label: String = "Recording",
        source: String = "Webcast",
        platform: String = "External",
        divisionId: String? = "*",
        duration: Double? = nil,
        startEstimate: String? = nil,
        error: String? = nil,
        permanentError: Bool? = nil
    ) {
        self.url = url
        self.label = label
        self.source = source
        self.platform = platform
        self.divisionId = divisionId
        self.duration = duration
        self.startEstimate = startEstimate
        self.error = error
        self.permanentError = permanentError
    }
}

public struct ScoutingEventAppearance: Codable, Sendable, Hashable, Identifiable {
    public var sku: String
    public var eventId: Int?
    public var name: String
    public var start: String?
    public var end: String?
    public var location: String?
    public var season: String
    public var seasonId: Int?
    public var inLibrary: Bool
    public var alreadyInPlan: Bool
    public var status: String?
    public var replayStatus: String?
    public var playedMatchCount: Int
    public var readyMatchCount: Int

    public var id: String { sku }

    public init(
        sku: String,
        eventId: Int? = nil,
        name: String,
        start: String? = nil,
        end: String? = nil,
        location: String? = nil,
        season: String = "",
        seasonId: Int? = nil,
        inLibrary: Bool = false,
        alreadyInPlan: Bool = false,
        status: String? = nil,
        replayStatus: String? = nil,
        playedMatchCount: Int = 0,
        readyMatchCount: Int = 0
    ) {
        self.sku = sku
        self.eventId = eventId
        self.name = name
        self.start = start
        self.end = end
        self.location = location
        self.season = season
        self.seasonId = seasonId
        self.inLibrary = inLibrary
        self.alreadyInPlan = alreadyInPlan
        self.status = status
        self.replayStatus = replayStatus
        self.playedMatchCount = playedMatchCount
        self.readyMatchCount = readyMatchCount
    }
}

public struct ScoutingTeamAppearanceResponse: Codable, Sendable, Hashable {
    public var team: String
    public var program: String
    public var season: String
    public var seasonId: Int?
    public var events: [ScoutingEventAppearance]

    public init(team: String, program: String, season: String, seasonId: Int? = nil, events: [ScoutingEventAppearance] = []) {
        self.team = team
        self.program = program
        self.season = season
        self.seasonId = seasonId
        self.events = events
    }
}

public struct ScoutingDiscoveredMatch: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var eventSku: String
    public var eventName: String
    public var matchKey: String
    public var label: String
    public var name: String
    public var divisionId: String
    public var division: String
    public var field: String?
    public var scheduled: String?
    public var started: String?
    public var alliances: [Alliance]
    public var teams: [String]
    public var opponentTeams: [String]
    public var played: Bool
    public var readiness: MatchReadiness?
    public var eligible: Bool?
    public var readinessReason: String?
    public var url: String?
    public var timestamp: Double?
    public var timing: String?

    public init(
        id: String? = nil,
        eventSku: String,
        eventName: String,
        matchKey: String,
        label: String,
        name: String = "",
        divisionId: String = "1",
        division: String = "Division 1",
        field: String? = nil,
        scheduled: String? = nil,
        started: String? = nil,
        alliances: [Alliance] = [],
        teams: [String] = [],
        opponentTeams: [String] = [],
        played: Bool = true,
        readiness: MatchReadiness? = nil,
        eligible: Bool? = nil,
        readinessReason: String? = nil,
        url: String? = nil,
        timestamp: Double? = nil,
        timing: String? = nil
    ) {
        self.id = id ?? "\(eventSku)#\(matchKey)"
        self.eventSku = eventSku
        self.eventName = eventName
        self.matchKey = matchKey
        self.label = label
        self.name = name.isEmpty ? label : name
        self.divisionId = divisionId
        self.division = division
        self.field = field
        self.scheduled = scheduled
        self.started = started
        self.alliances = alliances
        self.teams = teams
        self.opponentTeams = opponentTeams
        self.played = played
        self.readiness = readiness
        self.eligible = eligible
        self.readinessReason = readinessReason
        self.url = url
        self.timestamp = timestamp
        self.timing = timing
    }

    public func alliance(_ color: String) -> Alliance? { alliances.first { $0.color == color } }
    public var red: Alliance? { alliance("red") }
    public var blue: Alliance? { alliance("blue") }
    public var isReady: Bool { played && (readiness == .ready || eligible == true) }
    public var readinessState: MatchReadiness? {
        guard played else { return nil }
        return readiness ?? (eligible == true ? .ready : .noReplay)
    }
}

public struct ScoutingDiscoveredEvent: Codable, Sendable, Hashable, Identifiable {
    public var sku: String
    public var eventId: Int?
    public var name: String
    public var start: String?
    public var end: String?
    public var location: String?
    public var season: String?
    public var seasonId: Int?
    public var source: String
    public var inLibrary: Bool
    public var status: String
    public var registeredOpponents: [String]
    public var playedOpponents: [String]
    public var playedMatchCount: Int
    public var scheduledMatchCount: Int
    public var matches: [ScoutingDiscoveredMatch]
    public var error: String?
    public var checked: Double?
    public var replayStatus: String?
    public var replayChecked: Double?
    public var replayErrors: [String]?
    public var readyMatchCount: Int?
    public var needsTimingCount: Int?
    public var replayCandidates: [ScoutingReplayCandidate]?
    public var recordings: [Recording]?
    public var days: [String]?
    public var divisions: [Division]?

    public var id: String { sku }

    public init(
        sku: String,
        eventId: Int? = nil,
        name: String,
        start: String? = nil,
        end: String? = nil,
        location: String? = nil,
        season: String? = nil,
        seasonId: Int? = nil,
        source: String = "remote",
        inLibrary: Bool = false,
        status: String = "played",
        registeredOpponents: [String] = [],
        playedOpponents: [String] = [],
        playedMatchCount: Int = 0,
        scheduledMatchCount: Int = 0,
        matches: [ScoutingDiscoveredMatch] = [],
        error: String? = nil,
        checked: Double? = nil,
        replayStatus: String? = nil,
        replayChecked: Double? = nil,
        replayErrors: [String]? = nil,
        readyMatchCount: Int? = nil,
        needsTimingCount: Int? = nil,
        replayCandidates: [ScoutingReplayCandidate]? = nil,
        recordings: [Recording]? = nil,
        days: [String]? = nil,
        divisions: [Division]? = nil
    ) {
        self.sku = sku
        self.eventId = eventId
        self.name = name
        self.start = start
        self.end = end
        self.location = location
        self.season = season
        self.seasonId = seasonId
        self.source = source
        self.inLibrary = inLibrary
        self.status = status
        self.registeredOpponents = registeredOpponents
        self.playedOpponents = playedOpponents
        self.playedMatchCount = playedMatchCount
        self.scheduledMatchCount = scheduledMatchCount
        self.matches = matches
        self.error = error
        self.checked = checked
        self.replayStatus = replayStatus
        self.replayChecked = replayChecked
        self.replayErrors = replayErrors
        self.readyMatchCount = readyMatchCount
        self.needsTimingCount = needsTimingCount
        self.replayCandidates = replayCandidates
        self.recordings = recordings
        self.days = days
        self.divisions = divisions
    }
}

public struct ScoutingDiscoveryIssue: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var scope: String
    public var target: String
    public var message: String
    public var retryable: Bool

    public init(id: String, scope: String, target: String, message: String, retryable: Bool) {
        self.id = id
        self.scope = scope
        self.target = target
        self.message = message
        self.retryable = retryable
    }
}

public enum ScoutingScanMode: String, Sendable {
    case full, incremental, starred, gaps
}

public struct ScoutingDiscoverySnapshot: Codable, Sendable, Hashable {
    public var planId: String
    public var rosterRevision: Int
    public var program: String
    public var season: String
    public var seasonId: Int?
    public var status: String
    public var phase: String
    public var completedSteps: Int
    public var totalSteps: Int
    public var opponentCount: Int
    public var resolvedTeamCount: Int
    public var unresolvedTeams: [String]
    public var events: [ScoutingDiscoveredEvent]
    public var issues: [ScoutingDiscoveryIssue]
    public var startedAt: Double?
    public var updatedAt: Double?
    public var resultsUpdatedAt: Double?
    public var scanMode: String?
    public var scanTeamCount: Int?
    public var completedAt: Double?

    public init(
        planId: String,
        rosterRevision: Int = 1,
        program: String = "V5RC",
        season: String = "",
        seasonId: Int? = nil,
        status: String = "idle",
        phase: String = "",
        completedSteps: Int = 0,
        totalSteps: Int = 0,
        opponentCount: Int = 0,
        resolvedTeamCount: Int = 0,
        unresolvedTeams: [String] = [],
        events: [ScoutingDiscoveredEvent] = [],
        issues: [ScoutingDiscoveryIssue] = [],
        startedAt: Double? = nil,
        updatedAt: Double? = nil,
        completedAt: Double? = nil
    ) {
        self.planId = planId
        self.rosterRevision = rosterRevision
        self.program = program
        self.season = season
        self.seasonId = seasonId
        self.status = status
        self.phase = phase
        self.completedSteps = completedSteps
        self.totalSteps = totalSteps
        self.opponentCount = opponentCount
        self.resolvedTeamCount = resolvedTeamCount
        self.unresolvedTeams = unresolvedTeams
        self.events = events
        self.issues = issues
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.completedAt = completedAt
    }

    public var isRunning: Bool { status == "running" }
    public var isPartialOrFailed: Bool { status == "partial" || status == "failed" }
    public var playedEvents: [ScoutingDiscoveredEvent] { events.filter { $0.status == "played" } }
    public var registeredOnlyEvents: [ScoutingDiscoveredEvent] { events.filter { $0.status == "registered_only" } }
    public var failedEvents: [ScoutingDiscoveredEvent] { events.filter { $0.status == "failed" } }

    public var allPlayedMatches: [ScoutingDiscoveredMatch] {
        var seen = Set<String>()
        var result: [ScoutingDiscoveredMatch] = []
        for event in events {
            for match in event.matches where match.played {
                if seen.insert(match.id).inserted {
                    result.append(match)
                }
            }
        }
        return result
    }

    public var playedCountByTeam: [String: Int] {
        var counts: [String: Int] = [:]
        for match in allPlayedMatches {
            for team in match.opponentTeams {
                counts[team.uppercased(), default: 0] += 1
            }
        }
        return counts
    }

    public var registeredOnlyTeams: Set<String> {
        let played = Set(playedCountByTeam.keys)
        var registered = Set<String>()
        for event in events where event.status == "registered_only" || event.status == "played" {
            for team in event.registeredOpponents {
                let upper = team.uppercased()
                if !played.contains(upper) {
                    registered.insert(upper)
                }
            }
        }
        return registered
    }

    public var readyMatches: [ScoutingDiscoveredMatch] {
        allPlayedMatches.filter(\.isReady)
    }

    public var readyCountByTeam: [String: Int] {
        var counts: [String: Int] = [:]
        for match in readyMatches {
            for team in match.opponentTeams {
                counts[team.uppercased(), default: 0] += 1
            }
        }
        return counts
    }

    public var needsTimingMatches: [ScoutingDiscoveredMatch] {
        allPlayedMatches.filter { $0.readinessState == .needsTiming }
    }

    public func uncoveredOpponents(for plan: ScoutingPlan) -> [ScoutingTeam] {
        let ready = readyCountByTeam
        return plan.opponentTeams.filter { ready[$0.number.uppercased(), default: 0] == 0 }
    }

    public func isStale(for plan: ScoutingPlan) -> Bool {
        status != "idle" && rosterRevision != plan.rosterRevision
    }
}

public struct ScoutingQueueRequest: Encodable, Sendable, Hashable {
    public var planId: String
    public var sku: String
    public var keys: [String]
    public var mode: String
    public var duration: Double
    public var before: Double
    public var tail: Double
    public var window: Double
    public var offset: Double
    public var startAdjust: Double
    public var endAdjust: Double

    public init(
        planId: String,
        sku: String,
        keys: [String],
        mode: String = "dynamic",
        duration: Double = 180,
        before: Double = 5,
        tail: Double = 5,
        window: Double = 480,
        offset: Double = 0,
        startAdjust: Double = 0,
        endAdjust: Double = 0
    ) {
        self.planId = planId
        self.sku = sku
        self.keys = keys
        self.mode = mode
        self.duration = duration
        self.before = before
        self.tail = tail
        self.window = window
        self.offset = offset
        self.startAdjust = startAdjust
        self.endAdjust = endAdjust
    }
}

public struct ScoutingQueueRejected: Codable, Sendable, Hashable, Identifiable {
    public var key: String
    public var id: String
    public var label: String
    public var reason: String

    public init(key: String, id: String, label: String, reason: String) {
        self.key = key
        self.id = id
        self.label = label
        self.reason = reason
    }
}

public struct ScoutingExistingClipRef: Codable, Sendable, Hashable {
    public var id: String
    public var status: String

    public init(id: String, status: String) {
        self.id = id
        self.status = status
    }
}

public struct ScoutingQueueResponse: Codable, Sendable, Hashable {
    public var sku: String
    public var added: [String]
    public var acceptedKeys: [String]
    public var skipped: [String]
    public var existing: [String: ScoutingExistingClipRef]
    public var rejected: [ScoutingQueueRejected]

    public init(
        sku: String,
        added: [String] = [],
        acceptedKeys: [String] = [],
        skipped: [String] = [],
        existing: [String: ScoutingExistingClipRef] = [:],
        rejected: [ScoutingQueueRejected] = []
    ) {
        self.sku = sku
        self.added = added
        self.acceptedKeys = acceptedKeys
        self.skipped = skipped
        self.existing = existing
        self.rejected = rejected
    }
}
