import Foundation
import Testing
@testable import MatchCore

struct ScoutingPhase3Tests {
    @Test func matchReadinessLabelsAndRecoveryFlags() {
        #expect(MatchReadiness.ready.label == "Ready to preview")
        #expect(MatchReadiness.ready.shortLabel == "Ready")
        #expect(!MatchReadiness.ready.needsRecovery)

        #expect(MatchReadiness.needsTiming.needsRecovery)
        #expect(MatchReadiness.noReplay.needsRecovery)
        #expect(MatchReadiness.unavailable.needsRecovery)
        #expect(MatchReadiness.couldNotCheck.needsRecovery)
    }

    @Test func decodesLegacyPhase2SnapshotAlongsidePhase3Fields() throws {
        let json = """
        {
          "planId": "abc12345",
          "rosterRevision": 2,
          "program": "V5RC",
          "season": "2026-2027: Override",
          "seasonId": 204,
          "status": "complete",
          "phase": "Done",
          "completedSteps": 2,
          "totalSteps": 2,
          "opponentCount": 3,
          "resolvedTeamCount": 3,
          "unresolvedTeams": [],
          "events": [
            {
              "sku": "RE-V5RC-26-1001",
              "name": "Legacy Phase 2 Event",
              "source": "remote",
              "inLibrary": false,
              "status": "played",
              "registeredOpponents": ["10F"],
              "playedOpponents": ["10F"],
              "playedMatchCount": 1,
              "scheduledMatchCount": 0,
              "matches": [
                {
                  "id": "RE-V5RC-26-1001#1:1",
                  "eventSku": "RE-V5RC-26-1001",
                  "eventName": "Legacy Phase 2 Event",
                  "matchKey": "1:1",
                  "label": "Q1",
                  "name": "Qualifier #1",
                  "divisionId": "1",
                  "division": "Main",
                  "alliances": [],
                  "teams": ["10F"],
                  "opponentTeams": ["10F"],
                  "played": true
                }
              ]
            },
            {
              "sku": "RE-V5RC-26-1002",
              "name": "Phase 3 Event",
              "source": "remote",
              "inLibrary": false,
              "status": "played",
              "registeredOpponents": ["20G", "30H"],
              "playedOpponents": ["20G", "30H"],
              "playedMatchCount": 2,
              "scheduledMatchCount": 0,
              "replayStatus": "partial",
              "readyMatchCount": 1,
              "needsTimingCount": 1,
              "replayCandidates": [
                {
                  "url": "https://www.youtube.com/watch?v=Demo1234567",
                  "label": "Day 1 Stream",
                  "source": "VEX Events webcast",
                  "platform": "YouTube"
                }
              ],
              "days": ["2026-10-10", "2026-10-11"],
              "divisions": [{"id": "1", "name": "Main"}],
              "matches": [
                {
                  "id": "RE-V5RC-26-1002#1:1",
                  "eventSku": "RE-V5RC-26-1002",
                  "eventName": "Phase 3 Event",
                  "matchKey": "1:1",
                  "label": "Q1",
                  "name": "Qualifier #1",
                  "divisionId": "1",
                  "division": "Main",
                  "alliances": [],
                  "teams": ["20G"],
                  "opponentTeams": ["20G"],
                  "played": true,
                  "readiness": "ready",
                  "eligible": true,
                  "url": "https://www.youtube.com/watch?v=Demo1234567",
                  "timestamp": 1800,
                  "timing": "Broadcast start"
                },
                {
                  "id": "RE-V5RC-26-1002#1:2",
                  "eventSku": "RE-V5RC-26-1002",
                  "eventName": "Phase 3 Event",
                  "matchKey": "1:2",
                  "label": "Q2",
                  "name": "Qualifier #2",
                  "divisionId": "1",
                  "division": "Main",
                  "alliances": [],
                  "teams": ["30H"],
                  "opponentTeams": ["30H"],
                  "played": true,
                  "readiness": "needs_timing",
                  "eligible": false,
                  "readinessReason": "Wrong day"
                }
              ]
            }
          ],
          "issues": []
        }
        """

        let snapshot = try JSONDecoder().decode(ScoutingDiscoverySnapshot.self, from: Data(json.utf8))
        #expect(snapshot.events.count == 2)
        #expect(snapshot.readyMatches.map(\.id) == ["RE-V5RC-26-1002#1:1"])
        #expect(snapshot.needsTimingMatches.map(\.id) == ["RE-V5RC-26-1002#1:2"])
        #expect(snapshot.readyCountByTeam == ["20G": 1])
        #expect(snapshot.events[0].matches[0].readinessState == .noReplay)
        #expect(snapshot.events[1].replayCandidates?.count == 1)

        let plan = ScoutingPlan(
            name: "Override Prep",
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
        let uncovered = snapshot.uncoveredOpponents(for: plan)
        #expect(uncovered.map(\.number) == ["10F", "30H"])
    }

    @Test func decodesTeamAppearanceResponse() throws {
        let json = """
        {
          "team": "777A",
          "program": "V5RC",
          "season": "2026-2027: Override",
          "seasonId": 204,
          "events": [
            {
              "sku": "RE-V5RC-26-9200",
              "eventId": 9200,
              "name": "Earlier Qualifier",
              "start": "2026-10-18T00:00:00Z",
              "season": "2026-2027: Override",
              "seasonId": 204,
              "inLibrary": false,
              "alreadyInPlan": false,
              "playedMatchCount": 0,
              "readyMatchCount": 0
            }
          ]
        }
        """
        let res = try JSONDecoder().decode(ScoutingTeamAppearanceResponse.self, from: Data(json.utf8))
        #expect(res.team == "777A")
        #expect(res.events.map(\.sku) == ["RE-V5RC-26-9200"])
        #expect(res.events.first?.alreadyInPlan == false)
    }
}
