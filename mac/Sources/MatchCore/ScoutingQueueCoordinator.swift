import Foundation

public struct ScoutingQueueOptions: Sendable, Hashable {
    public var mode: String
    public var duration: Double
    public var before: Double
    public var tail: Double
    public var window: Double
    public var offset: Double
    public var startAdjust: Double
    public var endAdjust: Double

    public init(
        mode: String = "dynamic",
        duration: Double = 180,
        before: Double = 5,
        tail: Double = 5,
        window: Double = 480,
        offset: Double = 0,
        startAdjust: Double = 0,
        endAdjust: Double = 0
    ) {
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

public struct ScoutingEventQueueGroup: Sendable, Hashable, Identifiable {
    public var sku: String
    public var eventName: String
    public var matches: [ScoutingDiscoveredMatch]

    public var id: String { sku }
    public var keys: [String] { matches.map(\.matchKey) }
}

public struct ScoutingExistingDownload: Sendable, Hashable, Identifiable {
    public var match: ScoutingDiscoveredMatch
    public var clip: Clip
    public var id: String { match.id }
}

public struct ScoutingQueuePreflight: Sendable, Hashable {
    public var eligibleGroups: [ScoutingEventQueueGroup]
    public var alreadyInDownloads: [ScoutingExistingDownload]
    public var ineligible: [ScoutingDiscoveredMatch]
    public var uniqueOpponents: Set<String>
    public var estimatedMinutes: Double

    public var eligibleMatches: [ScoutingDiscoveredMatch] {
        eligibleGroups.flatMap(\.matches)
    }
}

public struct ScoutingQueueBatchResult: Sendable, Hashable {
    public var addedClipIDs: [String]
    public var acceptedMatchIDs: Set<String>
    public var skippedMatchIDs: Set<String>
    public var rejected: [ScoutingQueueRejected]
    public var eventErrors: [String: String]
    public var retryableMatchIDs: Set<String>

    public var hasFailures: Bool { !rejected.isEmpty || !eventErrors.isEmpty }
    public var firstAddedClipID: String? { addedClipIDs.first }
}

public enum ScoutingQueueCoordinator {
    public static func preflight(
        matches: [ScoutingDiscoveredMatch],
        clips: [Clip],
        plan: ScoutingPlan,
        clipMinutes: Double = ScoutingRecommender.defaultClipMinutes
    ) -> ScoutingQueuePreflight {
        let opponentSet = Set(plan.opponentTeams.map { $0.number.uppercased() })
        var activeClipByMatchID: [String: Clip] = [:]
        for clip in clips where clip.status != "cancelled" {
            if let key = ScoutingRecommender.canonicalClipMatchID(clip), activeClipByMatchID[key] == nil {
                activeClipByMatchID[key] = clip
            }
        }

        var seenIDs = Set<String>()
        var grouped: [String: [ScoutingDiscoveredMatch]] = [:]
        var eventNames: [String: String] = [:]
        var alreadyInDownloads: [ScoutingExistingDownload] = []
        var ineligible: [ScoutingDiscoveredMatch] = []
        var uniqueOpps = Set<String>()
        var eligibleCount = 0

        for match in matches {
            let canonicalSKU = match.eventSku.uppercased()
            let canonicalID = "\(canonicalSKU)#\(match.matchKey)"
            guard seenIDs.insert(canonicalID).inserted else { continue }

            let normalized = ScoutingDiscoveredMatch(
                id: canonicalID,
                eventSku: canonicalSKU,
                eventName: match.eventName,
                matchKey: match.matchKey,
                label: match.label,
                name: match.name,
                divisionId: match.divisionId,
                division: match.division,
                field: match.field,
                scheduled: match.scheduled,
                started: match.started,
                alliances: match.alliances,
                teams: match.teams,
                opponentTeams: match.opponentTeams,
                played: match.played,
                readiness: match.readiness,
                eligible: match.eligible,
                readinessReason: match.readinessReason,
                url: match.url,
                timestamp: match.timestamp,
                timing: match.timing
            )

            if let existingClip = activeClipByMatchID[canonicalID] {
                alreadyInDownloads.append(ScoutingExistingDownload(match: normalized, clip: existingClip))
                for t in normalized.opponentTeams where opponentSet.contains(t.uppercased()) {
                    uniqueOpps.insert(t.uppercased())
                }
                continue
            }

            guard normalized.isReady, let url = normalized.url, !url.isEmpty, normalized.timestamp != nil else {
                ineligible.append(normalized)
                continue
            }

            grouped[canonicalSKU, default: []].append(normalized)
            eventNames[canonicalSKU] = normalized.eventName
            eligibleCount += 1
            for t in normalized.opponentTeams where opponentSet.contains(t.uppercased()) {
                uniqueOpps.insert(t.uppercased())
            }
        }

        let groups = grouped.keys.sorted().map { sku in
            ScoutingEventQueueGroup(sku: sku, eventName: eventNames[sku] ?? sku, matches: grouped[sku] ?? [])
        }
        return ScoutingQueuePreflight(
            eligibleGroups: groups,
            alreadyInDownloads: alreadyInDownloads,
            ineligible: ineligible,
            uniqueOpponents: uniqueOpps,
            estimatedMinutes: Double(eligibleCount) * max(0.5, clipMinutes)
        )
    }

    public static func submit(
        planID: String,
        groups: [ScoutingEventQueueGroup],
        options: ScoutingQueueOptions,
        enqueue: @Sendable (ScoutingQueueRequest) async throws -> ScoutingQueueResponse
    ) async -> ScoutingQueueBatchResult {
        var addedClipIDs: [String] = []
        var acceptedMatchIDs = Set<String>()
        var skippedMatchIDs = Set<String>()
        var rejected: [ScoutingQueueRejected] = []
        var eventErrors: [String: String] = [:]
        var retryableMatchIDs = Set<String>()

        for group in groups where !group.matches.isEmpty {
            let req = ScoutingQueueRequest(
                planId: planID,
                sku: group.sku,
                keys: group.keys,
                mode: options.mode,
                duration: options.duration,
                before: options.before,
                tail: options.tail,
                window: options.window,
                offset: options.offset,
                startAdjust: options.startAdjust,
                endAdjust: options.endAdjust
            )
            do {
                let res = try await enqueue(req)
                let resolvedSKU = res.sku.uppercased()
                addedClipIDs.append(contentsOf: res.added)
                for key in res.acceptedKeys {
                    acceptedMatchIDs.insert("\(resolvedSKU)#\(key)")
                }
                for key in res.skipped {
                    skippedMatchIDs.insert("\(resolvedSKU)#\(key)")
                }
                rejected.append(contentsOf: res.rejected)
            } catch {
                let message = error.localizedDescription
                eventErrors[group.sku] = message
                for match in group.matches {
                    retryableMatchIDs.insert(match.id)
                    rejected.append(ScoutingQueueRejected(
                        key: match.matchKey,
                        id: match.id,
                        label: match.label,
                        reason: message
                    ))
                }
            }
        }

        return ScoutingQueueBatchResult(
            addedClipIDs: addedClipIDs,
            acceptedMatchIDs: acceptedMatchIDs,
            skippedMatchIDs: skippedMatchIDs,
            rejected: rejected,
            eventErrors: eventErrors,
            retryableMatchIDs: retryableMatchIDs
        )
    }
}
