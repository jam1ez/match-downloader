import Foundation
import Testing
@testable import MatchCore

@Test func rosterRefreshDiffComputesChangesAndPreservesUnchangedStars() {
    let plan = ScoutingPlan(
        id: "plan1234",
        name: "Mecha Mayhem",
        program: "V5RC",
        season: "2026-2027",
        targetEvent: TargetEventRef(sku: "RE-V5RC-26-4355", name: "Mecha Mayhem", eventId: 64355),
        rosterSource: "event",
        rosterRevision: 1,
        teams: [
            ScoutingTeam(number: "96Z", name: "Ctrl Z"),
            ScoutingTeam(number: "10F", name: "Starred Stays"),
            ScoutingTeam(number: "777A", name: "Drops Out"),
        ],
        myTeam: "96Z",
        excludeMyTeamFromCoverage: true,
        starredTeams: ["10F", "777A"],
        viewingBudgetMinutes: 25,
        selectedMatchKeys: ["RE-V5RC-26-7001#1:11"]
    )

    let official = [
        ScoutingTeam(number: "96z", name: "Ctrl Z Updated", providerId: 189332),
        ScoutingTeam(number: "10F", name: "Starred Stays", providerId: 3511),
        ScoutingTeam(number: "2222B", name: "Newcomer", providerId: 9001),
    ]

    let diff = RosterRefreshDiff.compute(current: plan, official: official)
    #expect(diff.hasChanges)
    #expect(diff.added.map(\.number) == ["2222B"])
    #expect(diff.removed.map(\.number) == ["777A"])
    #expect(diff.unchanged.map(\.number) == ["96Z", "10F"])
    #expect(diff.preservedStars == ["10F"])
    #expect(diff.droppedStars == ["777A"])

    let updated = diff.applying(to: plan)
    #expect(updated.teams.map(\.number) == ["96Z", "10F", "2222B"])
    #expect(updated.starredTeams == ["10F"])
    #expect(updated.myTeam == "96Z")
    #expect(updated.viewingBudgetMinutes == 25)
    #expect(updated.selectedMatchKeys == ["RE-V5RC-26-7001#1:11"])
}

@Test func discoverySnapshotSeparatesPlayedRegisteredAndDeduplicatesRepeatedLabels() throws {
    let json = """
    {
      "planId": "plan1234",
      "rosterRevision": 2,
      "program": "V5RC",
      "season": "2026-2027",
      "seasonId": 204,
      "status": "partial",
      "phase": "Found 1 competition",
      "completedSteps": 2,
      "totalSteps": 3,
      "opponentCount": 3,
      "resolvedTeamCount": 3,
      "unresolvedTeams": [],
      "events": [
        {
          "sku": "RE-V5RC-26-7001",
          "eventId": 701,
          "name": "Qualifier A",
          "source": "remote",
          "inLibrary": false,
          "status": "played",
          "registeredOpponents": ["10F", "20A"],
          "playedOpponents": ["10F", "20A"],
          "playedMatchCount": 2,
          "scheduledMatchCount": 0,
          "matches": [
            {
              "id": "RE-V5RC-26-7001#1:12",
              "eventSku": "RE-V5RC-26-7001",
              "eventName": "Qualifier A",
              "matchKey": "1:12",
              "label": "Q12",
              "name": "Qualifier #12",
              "divisionId": "1",
              "division": "Science",
              "alliances": [],
              "teams": ["10F"],
              "opponentTeams": ["10F"],
              "played": true
            },
            {
              "id": "RE-V5RC-26-7001#2:12",
              "eventSku": "RE-V5RC-26-7001",
              "eventName": "Qualifier A",
              "matchKey": "2:12",
              "label": "Q12",
              "name": "Qualifier #12",
              "divisionId": "2",
              "division": "Math",
              "alliances": [],
              "teams": ["20A"],
              "opponentTeams": ["20A"],
              "played": true
            }
          ]
        },
        {
          "sku": "RE-V5RC-26-7002",
          "eventId": 702,
          "name": "Upcoming Event B",
          "source": "remote",
          "inLibrary": false,
          "status": "registered_only",
          "registeredOpponents": ["30C"],
          "playedOpponents": [],
          "playedMatchCount": 0,
          "scheduledMatchCount": 0,
          "matches": []
        },
        {
          "sku": "RE-V5RC-26-7003",
          "eventId": 703,
          "name": "Timeout Event",
          "source": "remote",
          "inLibrary": false,
          "status": "failed",
          "registeredOpponents": [],
          "playedOpponents": [],
          "playedMatchCount": 0,
          "scheduledMatchCount": 0,
          "matches": [],
          "error": "Timed out"
        }
      ],
      "issues": [
        {"id": "event-703", "scope": "event_matches", "target": "Timeout Event", "message": "Timed out", "retryable": true}
      ]
    }
    """
    let snap = try JSONDecoder().decode(ScoutingDiscoverySnapshot.self, from: Data(json.utf8))
    #expect(snap.isPartialOrFailed)
    #expect(snap.playedEvents.map(\.sku) == ["RE-V5RC-26-7001"])
    #expect(snap.registeredOnlyEvents.map(\.sku) == ["RE-V5RC-26-7002"])
    #expect(snap.failedEvents.map(\.sku) == ["RE-V5RC-26-7003"])
    #expect(snap.allPlayedMatches.map(\.id) == ["RE-V5RC-26-7001#1:12", "RE-V5RC-26-7001#2:12"])
    #expect(snap.playedCountByTeam == ["10F": 1, "20A": 1])
    #expect(snap.registeredOnlyTeams == ["30C"])

    let stalePlan = ScoutingPlan(name: "Test", rosterRevision: 3, teams: [ScoutingTeam(number: "10F")])
    #expect(snap.isStale(for: stalePlan))
}
