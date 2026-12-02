import Foundation
import Testing
@testable import MatchCore

private func textFixture(_ name: String, ext: String) throws -> String {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures"))
    return try String(contentsOf: url, encoding: .utf8)
}

@Test func importsFourColumn94TeamTSVPasteWithExactCountAndStringIDs() throws {
    let raw = try textFixture("scout-roster-94-tsv", ext: "txt")
    let parsed = RosterParser.parse(raw, program: "V5RC")

    #expect(parsed.format == .tsv)
    #expect(parsed.hasHeaderRow)
    #expect(!parsed.needsColumnSelection)
    #expect(parsed.selectedTeamColumn == 0)
    #expect(parsed.validCount == 94)
    #expect(parsed.duplicateCount == 0)
    #expect(parsed.attentionCount == 0)

    let numbers = parsed.rows.compactMap(\.status.canonicalNumber)
    #expect(numbers.count == 94)
    #expect(numbers[0] == "0042B") // preserves leading zeros as string
    #expect(numbers[1] == "50881A") // normalizes lowercase suffix to uppercase string
    #expect(numbers[2] == "10F")
    #expect(parsed.rows[0].teamName == "Bot 1")
    #expect(parsed.rows[2].location == "Surrey, BC, Canada")
}

@Test func parsesCSVWithBOMQuotedCommasBlankLinesDuplicatesAndInvalidRows() throws {
    let raw = try textFixture("scout-roster-csv-edge", ext: "csv")
    let parsed = RosterParser.parse(raw, program: "V5RC")

    #expect(parsed.format == .csv)
    #expect(parsed.hasHeaderRow)
    #expect(parsed.blankLinesSkipped == 1)
    #expect(parsed.validCount == 3) // 10F, 0042B, 50881A
    #expect(parsed.duplicateCount == 2) // 10F and 0042B
    #expect(parsed.attentionCount == 3) // TBD, 2222A / 3333B, empty

    let first = try #require(parsed.rows.first)
    #expect(first.status == .valid(canonical: "10F"))
    #expect(first.teamName == "Alpha, Beta Robotics")
    #expect(first.organization == "North Delta, School District")
    #expect(first.location == "Surrey, BC")

    let ambiguous = try #require(parsed.rows.first { $0.rawTeamValue == "2222A / 3333B" })
    #expect(ambiguous.status.suggestedNumber == "2222A")
    #expect(ambiguous.status.needsAttention)
}

@Test func acceptsTeamNumberOnlyPasteWithNoEventURL() {
    let multiline = """
    50881a
    10f
    0042b
    10F
    """
    let parsed = RosterParser.parse(multiline, program: "V5RC")
    #expect(parsed.format == .plainList)
    #expect(!parsed.hasHeaderRow)
    #expect(parsed.validCount == 3)
    #expect(parsed.duplicateCount == 1)

    let singleLine = RosterParser.parse("50881A, 10F; 0042B", program: "V5RC")
    #expect(singleLine.format == .plainList)
    #expect(singleLine.validCount == 3)
}

@Test func ambiguousMultiColumnHeadersRequestSelectionAndHonorOverride() {
    let ambiguousCSV = """
    ID,Code,Club
    1001,50881A,Robotics A
    1002,10F,Robotics B
    1003,0042B,Robotics C
    """
    let initial = RosterParser.parse(ambiguousCSV, program: "V5RC")
    #expect(initial.needsColumnSelection)

    let overridden = RosterParser.parse(ambiguousCSV, program: "V5RC", teamColumnOverride: 1)
    #expect(!overridden.needsColumnSelection)
    #expect(overridden.selectedTeamColumn == 1)
    #expect(overridden.rows.compactMap(\.status.canonicalNumber) == ["50881A", "10F", "0042B"])
}

@Test func reevaluatingEditedRowsRepairsAndExcludesDeterministically() {
    var edits = [
        RosterEditableRow(lineNumber: 2, rawLine: "TBD", cells: ["TBD"], value: "TBD"),
        RosterEditableRow(lineNumber: 3, rawLine: "not valid", cells: ["not valid"], value: "not valid"),
        RosterEditableRow(lineNumber: 4, rawLine: "50881A", cells: ["50881A"], value: "50881A"),
    ]
    var statuses = RosterParser.reevaluateRows(edits, program: "V5RC")
    #expect(statuses[0].needsAttention)
    #expect(statuses[1].needsAttention)
    #expect(statuses[2] == .valid(canonical: "50881A"))

    // Repair first row to 10F, exclude second row
    edits[0].value = "10f"
    edits[1].excluded = true
    statuses = RosterParser.reevaluateRows(edits, program: "V5RC")
    #expect(statuses[0] == .valid(canonical: "10F"))
    #expect(edits[1].excluded)
    #expect(statuses[2] == .valid(canonical: "50881A"))
}

@Test func scoutingPlanCodableRoundTripPreservesPrioritiesAndBudget() throws {
    let plan = ScoutingPlan(
        id: "abc12345",
        name: "Pacific Northwest Prep",
        program: "V5RC",
        season: "2025-2026",
        rosterSource: "tsv",
        rosterRevision: 2,
        teams: [
            ScoutingTeam(number: "50881A", name: "My Bot"),
            ScoutingTeam(number: "10F", name: "Rival Bot", organization: "School", location: "BC"),
        ],
        myTeam: "50881A",
        excludeMyTeamFromCoverage: true,
        starredTeams: ["10F"],
        viewingBudgetMinutes: 25
    )
    let encoded = try JSONEncoder().encode(plan)
    let decoded = try JSONDecoder().decode(ScoutingPlan.self, from: encoded)
    #expect(decoded == plan)
    #expect(decoded.opponentTeams.map(\.number) == ["10F"])
    #expect(decoded.isStarred("10f"))
    #expect(decoded.isMyTeam("50881a"))
}
