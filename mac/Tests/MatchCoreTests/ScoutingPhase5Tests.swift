import Foundation
import Testing
@testable import MatchCore

struct ScoutingPhase5Tests {
    private func match(
        sku: String,
        eventName: String = "Test Event",
        key: String,
        label: String,
        teams: [String],
        readiness: MatchReadiness = .ready,
        url: String? = "https://www.youtube.com/watch?v=Demo1234567",
        timestamp: Double? = 600
    ) -> ScoutingDiscoveredMatch {
        ScoutingDiscoveredMatch(
            eventSku: sku,
            eventName: eventName,
            matchKey: key,
            label: label,
            teams: teams,
            opponentTeams: teams,
            played: true,
            readiness: readiness,
            eligible: readiness == .ready,
            url: url,
            timestamp: timestamp,
            timing: readiness == .ready ? "Broadcast start" : nil
        )
    }

    @Test func preflightGroupsAcrossEventsDeduplicatesSeparatesExistingAndIneligible() {
        let plan = ScoutingPlan(
            name: "Queue Preflight",
            program: "V5RC",
            season: "2026-2027",
            teams: [ScoutingTeam(number: "10F"), ScoutingTeam(number: "20G"), ScoutingTeam(number: "30H")]
        )

        let m1 = match(sku: "RE-V5RC-26-7001", eventName: "Event One", key: "1:1", label: "Q1", teams: ["10F"])
        let m1Dup = match(sku: "re-v5rc-26-7001", eventName: "Event One", key: "1:1", label: "Q1", teams: ["10F"])
        let m2Existing = match(sku: "RE-V5RC-26-7002", eventName: "Event Two", key: "1:2", label: "Q2", teams: ["20G"])
        let m3Stale = match(sku: "RE-V5RC-26-7002", eventName: "Event Two", key: "1:3", label: "Q3", teams: ["30H"], readiness: .needsTiming, url: nil, timestamp: nil)

        let existingClip = Clip(id: "clip2", title: "Event Two · Q2", status: "queued", eventRef: "RE-V5RC-26-7002", matchRef: "1:2")
        let preflight = ScoutingQueueCoordinator.preflight(matches: [m1, m1Dup, m2Existing, m3Stale], clips: [existingClip], plan: plan)

        #expect(preflight.eligibleGroups.map(\.sku) == ["RE-V5RC-26-7001"])
        #expect(preflight.eligibleMatches.map(\.id) == ["RE-V5RC-26-7001#1:1"])
        #expect(preflight.alreadyInDownloads.map(\.id) == ["RE-V5RC-26-7002#1:2"])
        #expect(preflight.ineligible.map(\.id) == ["RE-V5RC-26-7002#1:3"])
        #expect(preflight.uniqueOpponents == Set(["10F", "20G"]))
        #expect(preflight.estimatedMinutes == 3)
    }

    @Test func submitReconcilesPartialEventFailureAndRetainsRetryableIDs() async {
        let m1 = match(sku: "RE-V5RC-26-8001", key: "1:1", label: "Q1", teams: ["10F"])
        let m2 = match(sku: "RE-V5RC-26-8001", key: "1:2", label: "Q2", teams: ["20G"])
        let m3 = match(sku: "RE-V5RC-26-8002", key: "1:5", label: "Q5", teams: ["30H"])
        let groups = [
            ScoutingEventQueueGroup(sku: "RE-V5RC-26-8001", eventName: "Ev A", matches: [m1, m2]),
            ScoutingEventQueueGroup(sku: "RE-V5RC-26-8002", eventName: "Ev B", matches: [m3])
        ]

        let result = await ScoutingQueueCoordinator.submit(
            planID: "plan1234",
            groups: groups,
            options: ScoutingQueueOptions(mode: "fixed")
        ) { req in
            if req.sku == "RE-V5RC-26-8001" {
                return ScoutingQueueResponse(
                    sku: req.sku,
                    added: ["clip-a1"],
                    acceptedKeys: ["1:1"],
                    rejected: [ScoutingQueueRejected(key: "1:2", id: "RE-V5RC-26-8001#1:2", label: "Q2", reason: "Timing removed")]
                )
            }
            throw APIError.server("Connection lost", status: 500)
        }

        #expect(result.addedClipIDs == ["clip-a1"])
        #expect(result.acceptedMatchIDs == Set(["RE-V5RC-26-8001#1:1"]))
        #expect(result.rejected.map(\.id) == ["RE-V5RC-26-8001#1:2", "RE-V5RC-26-8002#1:5"])
        #expect(result.retryableMatchIDs == Set(["RE-V5RC-26-8002#1:5"]))
        #expect(result.eventErrors["RE-V5RC-26-8002"] == "Connection lost")
        #expect(result.hasFailures)
    }

    @Test func offlineCoverageUpdatesOnlyWhenClipBecomesReady() {
        let plan = ScoutingPlan(
            name: "Offline Transitions",
            program: "V5RC",
            season: "2026-2027",
            teams: [ScoutingTeam(number: "10F")]
        )
        let m = match(sku: "RE-V5RC-26-9001", key: "1:1", label: "Q1", teams: ["10F"])
        let snap = ScoutingDiscoverySnapshot(
            planId: plan.id,
            status: "complete",
            events: [ScoutingDiscoveredEvent(sku: "RE-V5RC-26-9001", name: "Ev", status: "played", matches: [m])]
        )

        let needsReviewClip = Clip(id: "c1", title: "Q1", status: "needs_review", eventRef: "RE-V5RC-26-9001", matchRef: "1:1")
        let pendingResult = ScoutingRecommender.recommend(plan: plan, snapshot: snap, clips: [needsReviewClip])
        #expect(pendingResult.savedOfflineTeams.isEmpty)
        #expect(pendingResult.savedCoveredTeams.isEmpty)
        #expect(pendingResult.teamCoverages.first?.needsReviewClips.count == 1)

        let readyClip = Clip(id: "c1", title: "Q1", status: "ready", eventRef: "RE-V5RC-26-9001", matchRef: "1:1")
        let savedResult = ScoutingRecommender.recommend(plan: plan, snapshot: snap, clips: [readyClip])
        #expect(savedResult.savedOfflineTeams.map(\.id) == ["10F"])
        #expect(savedResult.savedCoveredTeams == Set(["10F"]))
    }
}
