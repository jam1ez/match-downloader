import Foundation
import Testing
@testable import MatchCore

struct ScoutingRecommenderTests {
    private func readyMatch(
        sku: String,
        eventName: String = "Test Event",
        key: String,
        label: String,
        teams: [String],
        opponents: [String]? = nil,
        started: String = "2026-11-10T10:00:00Z",
        timing: String = "Broadcast start",
        url: String = "https://www.youtube.com/watch?v=Demo1234567",
        timestamp: Double = 600
    ) -> ScoutingDiscoveredMatch {
        ScoutingDiscoveredMatch(
            eventSku: sku,
            eventName: eventName,
            matchKey: key,
            label: label,
            started: started,
            teams: teams,
            opponentTeams: opponents ?? teams,
            played: true,
            readiness: .ready,
            eligible: true,
            url: url,
            timestamp: timestamp,
            timing: timing
        )
    }

    @Test func smallReliableEventOutranksLargeUnreadyEventAndRespectsBudget() {
        let plan = ScoutingPlan(
            name: "Override Prep",
            program: "V5RC",
            season: "2026-2027",
            teams: [
                ScoutingTeam(number: "96Z"),
                ScoutingTeam(number: "10F"),
                ScoutingTeam(number: "20G"),
                ScoutingTeam(number: "30H"),
                ScoutingTeam(number: "40J")
            ],
            myTeam: "96Z",
            starredTeams: ["30H"],
            viewingBudgetMinutes: 6
        )

        let unreadyLarge = ScoutingDiscoveredEvent(
            sku: "RE-V5RC-26-1000",
            name: "Huge Event Without Video",
            status: "played",
            playedMatchCount: 3,
            matches: [
                ScoutingDiscoveredMatch(
                    eventSku: "RE-V5RC-26-1000", eventName: "Huge Event Without Video", matchKey: "1:1", label: "Q1",
                    teams: ["10F", "20G", "30H", "40J"], opponentTeams: ["10F", "20G", "30H", "40J"],
                    played: true, readiness: .noReplay, eligible: false
                ),
                ScoutingDiscoveredMatch(
                    eventSku: "RE-V5RC-26-1000", eventName: "Huge Event Without Video", matchKey: "1:2", label: "Q2",
                    teams: ["10F", "40J"], opponentTeams: ["10F", "40J"],
                    played: true, readiness: .needsTiming, eligible: false
                ),
                ScoutingDiscoveredMatch(
                    eventSku: "RE-V5RC-26-1000", eventName: "Huge Event Without Video", matchKey: "1:3", label: "Q3",
                    teams: ["20G"], opponentTeams: ["20G"],
                    played: true, readiness: .unavailable, eligible: false
                )
            ]
        )

        let smallReliable = ScoutingDiscoveredEvent(
            sku: "RE-V5RC-26-2000",
            name: "Small Reliable Local",
            status: "played",
            playedMatchCount: 3,
            matches: [
                readyMatch(sku: "RE-V5RC-26-2000", eventName: "Small Reliable Local", key: "1:1", label: "Q1", teams: ["10F", "20G"]),
                readyMatch(sku: "RE-V5RC-26-2000", eventName: "Small Reliable Local", key: "1:2", label: "Q2", teams: ["30H"]),
                readyMatch(sku: "RE-V5RC-26-2000", eventName: "Small Reliable Local", key: "1:3", label: "Q3", teams: ["40J"])
            ]
        )

        let snapshot = ScoutingDiscoverySnapshot(planId: plan.id, status: "complete", events: [unreadyLarge, smallReliable])
        let result = ScoutingRecommender.recommend(plan: plan, snapshot: snapshot, clips: [])

        // Budget is 6 min -> 2 picks (3 min each); first picks 10F+20G (2 teams), second picks starred 30H over non-starred 40J
        #expect(result.picks.map(\.id) == ["RE-V5RC-26-2000#1:1", "RE-V5RC-26-2000#1:2"])
        #expect(result.totalCoveredTeams == Set(["10F", "20G", "30H"]))
        #expect(!result.totalCoveredTeams.contains("96Z"))
        #expect(result.estimatedMinutes == 6)
        #expect(result.picks[1].coveredStarredTeams == ["30H"])
    }

    @Test func deduplicatesSameMatchAcrossSourcesAndCountsSavedClipsFirst() {
        let plan = ScoutingPlan(
            name: "Dedup & Saved",
            program: "V5RC",
            season: "2026-2027",
            teams: [
                ScoutingTeam(number: "10F"),
                ScoutingTeam(number: "20G"),
                ScoutingTeam(number: "30H"),
                ScoutingTeam(number: "40J")
            ],
            starredTeams: [],
            viewingBudgetMinutes: 6
        )

        let m1 = readyMatch(sku: "RE-V5RC-26-3001", key: "1:1", label: "Q1", teams: ["10F", "20G"])
        let m1Dup = readyMatch(sku: "re-v5rc-26-3001", key: "1:1", label: "Q1", teams: ["10F", "20G"])
        let m2 = readyMatch(sku: "RE-V5RC-26-3001", key: "1:2", label: "Q2", teams: ["30H"])
        let m3 = readyMatch(sku: "RE-V5RC-26-3002", key: "1:5", label: "Q5", teams: ["40J"])

        let snapshot = ScoutingDiscoverySnapshot(
            planId: plan.id,
            status: "complete",
            events: [
                ScoutingDiscoveredEvent(sku: "RE-V5RC-26-3001", name: "Ev A", status: "played", matches: [m1, m2]),
                ScoutingDiscoveredEvent(sku: "RE-V5RC-26-3002", name: "Ev B", status: "played", matches: [m1Dup, m3])
            ]
        )

        // Structured ready saved clip covers 10F & 20G; needs_review / unlinked do NOT count as saved offline coverage
        let savedClip = Clip(id: "c1", title: "Saved Q1", status: "ready", eventRef: "RE-V5RC-26-3001", matchRef: "1:1")
        let needsReview = Clip(id: "c2", title: "Review Q2", status: "needs_review", eventRef: "RE-V5RC-26-3001", matchRef: "1:2")
        let unlinked = Clip(id: "c3", title: "Manual Highlight", status: "ready", eventRef: nil, matchRef: nil)

        let result = ScoutingRecommender.recommend(plan: plan, snapshot: snapshot, clips: [savedClip, needsReview, unlinked])

        #expect(result.savedCoveredTeams == Set(["10F", "20G"]))
        #expect(result.unlinkedClipCount == 1)
        // Auto recommender skips m1 (already saved ready) and picks m2 (30H) + m3 (40J), keeping needs_review clip visible
        #expect(Set(result.picks.map(\.id)) == Set(["RE-V5RC-26-3001#1:2", "RE-V5RC-26-3002#1:5"]))
        let m2Pick = result.picks.first { $0.id == "RE-V5RC-26-3001#1:2" }
        #expect(m2Pick?.needsReviewClip?.id == "c2")
        #expect(m2Pick?.clipStatusLabel == "Needs review")
    }

    @Test func manualIncludeRemoveSwapAndExtraStarredClipsWorkDeterministically() {
        var plan = ScoutingPlan(
            name: "Manual Controls",
            program: "V5RC",
            season: "2026-2027",
            teams: [
                ScoutingTeam(number: "10F"),
                ScoutingTeam(number: "20G"),
                ScoutingTeam(number: "30H")
            ],
            starredTeams: ["10F"],
            viewingBudgetMinutes: 9,
            selectedMatchKeys: ["RE-V5RC-26-4001#1:9"],
            excludedMatchKeys: ["RE-V5RC-26-4001#1:1"]
        )

        let m1Excluded = readyMatch(sku: "RE-V5RC-26-4001", key: "1:1", label: "Q1", teams: ["10F", "20G"])
        let m2Alt = readyMatch(sku: "RE-V5RC-26-4001", key: "1:2", label: "Q2", teams: ["10F", "20G"], timing: "Manual calibration")
        let m3StarExtra = readyMatch(sku: "RE-V5RC-26-4001", key: "1:3", label: "Q3", teams: ["10F"], started: "2026-11-12T10:00:00Z")
        let mManual = readyMatch(sku: "RE-V5RC-26-4001", key: "1:9", label: "Q9", teams: ["30H"])

        let snapshot = ScoutingDiscoverySnapshot(
            planId: plan.id,
            status: "complete",
            events: [ScoutingDiscoveredEvent(sku: "RE-V5RC-26-4001", name: "Ev", status: "played", matches: [m1Excluded, m2Alt, m3StarExtra, mManual])]
        )

        let result = ScoutingRecommender.recommend(plan: plan, snapshot: snapshot, clips: [])

        // mManual pinned first; m1Excluded is skipped; m2Alt covers 10F+20G; leftover 3 min picks m3StarExtra for starred 10F
        #expect(result.picks.map(\.id) == [
            "RE-V5RC-26-4001#1:9",
            "RE-V5RC-26-4001#1:2",
            "RE-V5RC-26-4001#1:3"
        ])
        #expect(result.picks[0].origin == .manual)
        #expect(result.picks[1].origin == .suggested)
        #expect(result.picks[2].origin == .extraStarred)

        // Alternatives for m2Alt when m3StarExtra and mManual are picked excludes currently picked and lists m1Excluded
        let alts = ScoutingRecommender.alternatives(
            for: "RE-V5RC-26-4001#1:2",
            plan: plan,
            snapshot: snapshot,
            clips: [],
            currentPicks: result.picks
        )
        #expect(alts.map(\.id) == ["RE-V5RC-26-4001#1:1"])

        // Team coverage groups
        plan.viewingBudgetMinutes = 3
        let smallResult = ScoutingRecommender.recommend(plan: plan, snapshot: snapshot, clips: [])
        #expect(smallResult.teamCoverages.first { $0.id == "30H" }?.group == .readyElsewhere)
    }

    @Test func teamCoverageGroupsSeparateSavedReadyAndGaps() {
        let plan = ScoutingPlan(
            name: "By Team Groups",
            program: "V5RC",
            season: "2026-2027",
            teams: [
                ScoutingTeam(number: "96Z"),
                ScoutingTeam(number: "10F"),
                ScoutingTeam(number: "20G"),
                ScoutingTeam(number: "30H")
            ],
            myTeam: "96Z",
            excludeMyTeamFromCoverage: true
        )

        let savedMatch = readyMatch(sku: "RE-V5RC-26-5001", key: "1:1", label: "Q1", teams: ["10F"])
        let readyMatchOnly = readyMatch(sku: "RE-V5RC-26-5001", key: "1:2", label: "Q2", teams: ["20G"])
        let noReplayMatch = ScoutingDiscoveredMatch(
            eventSku: "RE-V5RC-26-5001", eventName: "Ev", matchKey: "1:3", label: "Q3",
            teams: ["30H"], opponentTeams: ["30H"], played: true, readiness: .noReplay, eligible: false
        )

        let snapshot = ScoutingDiscoverySnapshot(
            planId: plan.id,
            status: "complete",
            events: [ScoutingDiscoveredEvent(sku: "RE-V5RC-26-5001", name: "Ev", status: "played", matches: [savedMatch, readyMatchOnly, noReplayMatch])]
        )
        let savedClip = Clip(id: "c10", title: "10F Q1", status: "ready", eventRef: "RE-V5RC-26-5001", matchRef: "1:1")

        let result = ScoutingRecommender.recommend(plan: plan, snapshot: snapshot, clips: [savedClip])
        #expect(result.savedOfflineTeams.map(\.id) == ["10F"])
        #expect(result.readyElsewhereTeams.map(\.id) == ["20G"])
        #expect(result.gapTeams.map(\.id) == ["30H"])
    }
}
