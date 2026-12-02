import Foundation

public enum RosterInputFormat: String, Codable, Sendable, Hashable {
    case plainList = "paste"
    case tsv = "tsv"
    case csv = "csv"
}

public enum RosterRowStatus: Sendable, Hashable {
    case valid(canonical: String)
    case duplicate(canonical: String, firstLine: Int)
    case ambiguous(reason: String, suggested: String?)
    case invalid(reason: String)

    public var isValid: Bool {
        if case .valid = self { return true }
        return false
    }

    public var isDuplicate: Bool {
        if case .duplicate = self { return true }
        return false
    }

    public var needsAttention: Bool {
        switch self {
        case .ambiguous, .invalid: true
        case .valid, .duplicate: false
        }
    }

    public var canonicalNumber: String? {
        switch self {
        case .valid(let canonical), .duplicate(let canonical, _): canonical
        default: nil
        }
    }

    public var suggestedNumber: String? {
        if case .ambiguous(_, let suggested) = self { return suggested }
        return nil
    }
}

public struct RosterParsedRow: Sendable, Hashable, Identifiable {
    public var id: Int { lineNumber }
    public var lineNumber: Int
    public var rawLine: String
    public var cells: [String]
    public var rawTeamValue: String
    public var teamName: String?
    public var organization: String?
    public var location: String?
    public var status: RosterRowStatus

    public init(
        lineNumber: Int,
        rawLine: String,
        cells: [String],
        rawTeamValue: String,
        teamName: String? = nil,
        organization: String? = nil,
        location: String? = nil,
        status: RosterRowStatus
    ) {
        self.lineNumber = lineNumber
        self.rawLine = rawLine
        self.cells = cells
        self.rawTeamValue = rawTeamValue
        self.teamName = teamName
        self.organization = organization
        self.location = location
        self.status = status
    }
}

public struct RosterColumnInfo: Sendable, Hashable, Identifiable {
    public var id: Int
    public var title: String
    public var sampleValues: [String]

    public init(id: Int, title: String, sampleValues: [String]) {
        self.id = id
        self.title = title
        self.sampleValues = sampleValues
    }
}

public struct RosterParseResult: Sendable, Hashable {
    public var format: RosterInputFormat
    public var hasHeaderRow: Bool
    public var columns: [RosterColumnInfo]
    public var selectedTeamColumn: Int
    public var needsColumnSelection: Bool
    public var rows: [RosterParsedRow]
    public var blankLinesSkipped: Int

    public init(
        format: RosterInputFormat,
        hasHeaderRow: Bool,
        columns: [RosterColumnInfo],
        selectedTeamColumn: Int,
        needsColumnSelection: Bool,
        rows: [RosterParsedRow],
        blankLinesSkipped: Int
    ) {
        self.format = format
        self.hasHeaderRow = hasHeaderRow
        self.columns = columns
        self.selectedTeamColumn = selectedTeamColumn
        self.needsColumnSelection = needsColumnSelection
        self.rows = rows
        self.blankLinesSkipped = blankLinesSkipped
    }

    public var validCount: Int { rows.filter(\.status.isValid).count }
    public var duplicateCount: Int { rows.filter(\.status.isDuplicate).count }
    public var attentionCount: Int { rows.filter(\.status.needsAttention).count }
}

public struct RosterEditableRow: Sendable, Hashable, Identifiable {
    public var id: Int { lineNumber }
    public var lineNumber: Int
    public var rawLine: String
    public var cells: [String]
    public var value: String
    public var name: String?
    public var organization: String?
    public var location: String?
    public var excluded: Bool

    public init(
        lineNumber: Int,
        rawLine: String,
        cells: [String],
        value: String,
        name: String? = nil,
        organization: String? = nil,
        location: String? = nil,
        excluded: Bool = false
    ) {
        self.lineNumber = lineNumber
        self.rawLine = rawLine
        self.cells = cells
        self.value = value
        self.name = name
        self.organization = organization
        self.location = location
        self.excluded = excluded
    }
}

public enum RosterParser {
    private static let placeholderTokens: Set<String> = [
        "TBD", "N/A", "NA", "NONE", "NULL", "UNKNOWN", "EMPTY", "BYE", "-", "--", "---"
    ]

    private static let headerKeywords: Set<String> = [
        "team", "teams", "team#", "team #", "team number", "team no", "team id", "team_id",
        "number", "no", "id", "code", "name", "team name", "organization", "org",
        "school", "affiliation", "location", "city", "state", "province", "region",
        "country", "grade", "program", "division", "rank", "notes"
    ]

    private static let explicitTeamHeaders: Set<String> = [
        "team", "team#", "team #", "team number", "team no", "team id", "team_id", "number", "team_number"
    ]

    private static let genericIDHeaders: Set<String> = [
        "id", "code", "no", "identifier"
    ]

    public static func canonicalTeamNumber(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.map { ch in
            ch.isASCII && ch.isLetter ? Character(ch.uppercased()) : ch
        })
    }

    public static func validateTeamNumber(_ raw: String, program: String = "V5RC") -> RosterRowStatus {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .invalid(reason: "Missing team number")
        }
        let upper = canonicalTeamNumber(trimmed)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.contains("://") {
            return .invalid(reason: "Looks like a URL rather than a team number")
        }
        if placeholderTokens.contains(upper) {
            return .invalid(reason: "Placeholder value (\(trimmed))")
        }
        if isExactTeamNumber(upper, program: program) {
            return .valid(canonical: upper)
        }

        let tokens = extractEmbeddedTokens(from: upper, program: program)
        if tokens.count > 1 {
            return .ambiguous(reason: "Contains multiple team numbers — choose one or split rows", suggested: tokens.first)
        }
        if tokens.count == 1 {
            return .ambiguous(reason: "Extra text around team number", suggested: tokens[0])
        }
        return .invalid(reason: "Not a valid \(program.uppercased()) team number")
    }

    public static func parse(
        _ rawText: String,
        formatHint: RosterInputFormat? = nil,
        program: String = "V5RC",
        hasHeaderOverride: Bool? = nil,
        teamColumnOverride: Int? = nil
    ) -> RosterParseResult {
        var text = rawText
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")

        let format = formatHint ?? detectFormat(text)
        let tokenized = tokenize(text, format: format)

        guard !tokenized.rows.isEmpty else {
            return RosterParseResult(
                format: format,
                hasHeaderRow: false,
                columns: [],
                selectedTeamColumn: 0,
                needsColumnSelection: false,
                rows: [],
                blankLinesSkipped: tokenized.blankLinesSkipped
            )
        }

        let maxCols = tokenized.rows.map { $0.cells.count }.max() ?? 1
        let normalizedRows = tokenized.rows.map { entry -> (lineNumber: Int, rawLine: String, cells: [String]) in
            if entry.cells.count >= maxCols { return entry }
            return (entry.lineNumber, entry.rawLine, entry.cells + Array(repeating: "", count: maxCols - entry.cells.count))
        }

        let hasHeader: Bool
        if let hasHeaderOverride {
            hasHeader = hasHeaderOverride && normalizedRows.count > 1
        } else if normalizedRows.count > 1 {
            hasHeader = looksLikeHeaderRow(normalizedRows[0].cells, program: program)
        } else {
            hasHeader = false
        }

        let headerCells = hasHeader ? normalizedRows[0].cells : nil
        let dataRows = hasHeader ? Array(normalizedRows.dropFirst()) : normalizedRows

        let columns: [RosterColumnInfo] = (0..<maxCols).map { colIdx in
            let title: String
            if let headerCells, !headerCells[colIdx].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                title = headerCells[colIdx].trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                title = "Column \(colIdx + 1)"
            }
            let samples = dataRows.prefix(3).map { $0.cells[colIdx].trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            return RosterColumnInfo(id: colIdx, title: title, sampleValues: samples)
        }

        let selection = selectTeamColumn(
            columnCount: maxCols,
            headerCells: headerCells,
            dataRows: dataRows.map(\.cells),
            program: program,
            override: teamColumnOverride
        )

        let metadataCols = detectMetadataColumns(
            columnCount: maxCols,
            headerCells: headerCells,
            teamColumn: selection.column
        )

        var seen: [String: Int] = [:]
        var parsedRows: [RosterParsedRow] = []
        parsedRows.reserveCapacity(dataRows.count)

        for entry in dataRows {
            let rawValue = selection.column < entry.cells.count ? entry.cells[selection.column].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            var status = validateTeamNumber(rawValue, program: program)
            if case .valid(let canonical) = status {
                if let firstLine = seen[canonical] {
                    status = .duplicate(canonical: canonical, firstLine: firstLine)
                } else {
                    seen[canonical] = entry.lineNumber
                }
            }
            func cell(_ index: Int?) -> String? {
                guard let index, index < entry.cells.count else { return nil }
                let value = entry.cells[index].trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? nil : value
            }
            parsedRows.append(RosterParsedRow(
                lineNumber: entry.lineNumber,
                rawLine: entry.rawLine,
                cells: entry.cells,
                rawTeamValue: rawValue,
                teamName: cell(metadataCols.name),
                organization: cell(metadataCols.organization),
                location: cell(metadataCols.location),
                status: status
            ))
        }

        return RosterParseResult(
            format: format,
            hasHeaderRow: hasHeader,
            columns: columns,
            selectedTeamColumn: selection.column,
            needsColumnSelection: selection.needsSelection,
            rows: parsedRows,
            blankLinesSkipped: tokenized.blankLinesSkipped
        )
    }

    public static func reevaluateRows(_ rows: [RosterEditableRow], program: String = "V5RC") -> [RosterRowStatus] {
        var seen: [String: Int] = [:]
        return rows.map { row in
            if row.excluded {
                return validateTeamNumber(row.value, program: program)
            }
            let status = validateTeamNumber(row.value, program: program)
            if case .valid(let canonical) = status {
                if let firstLine = seen[canonical] {
                    return .duplicate(canonical: canonical, firstLine: firstLine)
                }
                seen[canonical] = row.lineNumber
            }
            return status
        }
    }

    // MARK: - Internal helpers

    private static func isExactTeamNumber(_ upper: String, program: String) -> Bool {
        let scalars = Array(upper)
        guard !scalars.isEmpty else { return false }

        // V5RC / VIQRC: 1-6 digits followed by 0-2 ASCII letters
        if matchesNumericPlusLetters(scalars) {
            return true
        }
        let prog = program.uppercased()
        if prog == "VURC" || prog == "VAIRC" {
            // College / VEX AI teams are often 2-8 alphanumeric identifiers starting with a letter
            if (2...8).contains(scalars.count),
               scalars[0].isASCII && scalars[0].isLetter,
               scalars.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
               !placeholderTokens.contains(upper) {
                return true
            }
        }
        return false
    }

    private static func matchesNumericPlusLetters(_ chars: [Character]) -> Bool {
        var idx = 0
        var digits = 0
        while idx < chars.count, chars[idx].isASCII && chars[idx].isNumber {
            digits += 1
            idx += 1
        }
        guard (1...6).contains(digits) else { return false }
        var letters = 0
        while idx < chars.count, chars[idx].isASCII && chars[idx].isLetter {
            letters += 1
            idx += 1
        }
        return idx == chars.count && letters <= 2
    }

    private static func extractEmbeddedTokens(from upper: String, program: String) -> [String] {
        let separators = CharacterSet.alphanumerics.inverted
        let parts = upper.components(separatedBy: separators).filter { !$0.isEmpty }
        var result: [String] = []
        let prog = program.uppercased()
        for part in parts {
            if isExactTeamNumber(part, program: prog) {
                // For VURC/VAIRC avoid treating noise words like "TEAM" as a valid token when preceded/followed by team IDs
                if (prog == "VURC" || prog == "VAIRC") && ["TEAM", "NUMBER", "VEX", "VEXU", "VAIRC"].contains(part) {
                    continue
                }
                result.append(part)
            }
        }
        return result
    }

    private static func detectFormat(_ text: String) -> RosterInputFormat {
        let nonEmpty = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return .plainList }
        if nonEmpty.contains(where: { $0.contains("\t") }) {
            return .tsv
        }
        // Single-line comma/semicolon list like "1234A, 5678B, 9999X"
        if nonEmpty.count == 1 && !nonEmpty[0].contains("\"") {
            let commaParts = nonEmpty[0].split(whereSeparator: { $0 == "," || $0 == ";" })
            if commaParts.count > 1 {
                let validParts = commaParts.filter { part in
                    validateTeamNumber(String(part), program: "V5RC").isValid
                }
                if validParts.count >= max(2, commaParts.count / 2) {
                    return .plainList
                }
            }
        }
        let sampleRows = parseCSVRecords(text).rows
        if sampleRows.contains(where: { $0.cells.count > 1 }) {
            return .csv
        }
        return .plainList
    }

    private static func tokenize(_ text: String, format: RosterInputFormat) -> (rows: [(lineNumber: Int, rawLine: String, cells: [String])], blankLinesSkipped: Int) {
        switch format {
        case .csv:
            return parseCSVRecords(text)
        case .tsv:
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            var rows: [(Int, String, [String])] = []
            var blanks = 0
            for (index, line) in lines.enumerated() {
                if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    blanks += 1
                    continue
                }
                let cells = line.split(separator: "\t", omittingEmptySubsequences: false).map { rawCell -> String in
                    var s = String(rawCell).trimmingCharacters(in: .whitespaces)
                    if s.count >= 2 && s.hasPrefix("\"") && s.hasSuffix("\"") {
                        s = String(s.dropFirst().dropLast()).replacingOccurrences(of: "\"\"", with: "\"")
                    }
                    return s
                }
                rows.append((index + 1, line, cells))
            }
            return (rows, blanks)
        case .plainList:
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            var rows: [(Int, String, [String])] = []
            var blanks = 0
            for (index, line) in lines.enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    blanks += 1
                    continue
                }
                if trimmed.contains(",") || trimmed.contains(";") {
                    let parts = trimmed.split(whereSeparator: { $0 == "," || $0 == ";" })
                        .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    if parts.count > 1 {
                        for part in parts {
                            rows.append((index + 1, line, [part]))
                        }
                        continue
                    }
                }
                rows.append((index + 1, line, [trimmed]))
            }
            return (rows, blanks)
        }
    }

    private static func parseCSVRecords(_ text: String) -> (rows: [(lineNumber: Int, rawLine: String, cells: [String])], blankLinesSkipped: Int) {
        var rows: [(Int, String, [String])] = []
        var blanks = 0

        var currentCells: [String] = []
        var currentField = ""
        var currentRawLine = ""
        var inQuotes = false
        var recordStartLine = 1
        var lineNumber = 1

        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if inQuotes {
                currentRawLine.append(ch)
                if ch == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        currentField.append("\"")
                        currentRawLine.append("\"")
                        i += 1
                    } else {
                        inQuotes = false
                    }
                } else {
                    if ch == "\n" { lineNumber += 1 }
                    currentField.append(ch)
                }
            } else {
                if ch == "\"" && currentField.trimmingCharacters(in: .whitespaces).isEmpty {
                    inQuotes = true
                    currentField = ""
                    currentRawLine.append(ch)
                } else if ch == "," {
                    currentCells.append(currentField.trimmingCharacters(in: .whitespaces))
                    currentField = ""
                    currentRawLine.append(ch)
                } else if ch == "\n" {
                    currentCells.append(currentField.trimmingCharacters(in: .whitespaces))
                    if currentCells.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                        blanks += 1
                    } else {
                        rows.append((recordStartLine, currentRawLine, currentCells))
                    }
                    currentCells = []
                    currentField = ""
                    currentRawLine = ""
                    lineNumber += 1
                    recordStartLine = lineNumber
                } else {
                    currentField.append(ch)
                    currentRawLine.append(ch)
                }
            }
            i += 1
        }

        if !currentRawLine.isEmpty || !currentField.isEmpty || !currentCells.isEmpty {
            currentCells.append(currentField.trimmingCharacters(in: .whitespaces))
            if currentCells.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                blanks += 1
            } else {
                rows.append((recordStartLine, currentRawLine, currentCells))
            }
        }

        return (rows, blanks)
    }

    private static func looksLikeHeaderRow(_ cells: [String], program: String) -> Bool {
        let normalized = cells.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let keywordMatches = normalized.filter { cell in
            headerKeywords.contains(cell) || headerKeywords.contains(where: { kw in kw.count >= 4 && cell.contains(kw) })
        }.count
        if keywordMatches >= 1 && !normalized.allSatisfy({ validateTeamNumber($0, program: program).isValid }) {
            return true
        }
        return false
    }

    private static func selectTeamColumn(
        columnCount: Int,
        headerCells: [String]?,
        dataRows: [[String]],
        program: String,
        override: Int?
    ) -> (column: Int, needsSelection: Bool) {
        if let override, (0..<columnCount).contains(override) {
            return (override, false)
        }
        guard columnCount > 1 else { return (0, false) }

        var explicitCols: [Int] = []
        var genericCols: [Int] = []
        if let headerCells {
            for (idx, h) in headerCells.enumerated() {
                let norm = h.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if explicitTeamHeaders.contains(norm) {
                    explicitCols.append(idx)
                } else if genericIDHeaders.contains(norm) {
                    genericCols.append(idx)
                }
            }
        }

        let sampleCount = max(1, dataRows.count)
        let hitRates: [Double] = (0..<columnCount).map { col in
            let hits = dataRows.filter { row in
                col < row.count && validateTeamNumber(row[col], program: program).isValid
            }.count
            return Double(hits) / Double(sampleCount)
        }

        if explicitCols.count == 1 && genericCols.isEmpty {
            return (explicitCols[0], false)
        }

        var scores: [(idx: Int, score: Double)] = (0..<columnCount).map { idx in
            var score = hitRates[idx] * 100.0
            if explicitCols.contains(idx) { score += 45.0 }
            if genericCols.contains(idx) { score += 15.0 }
            return (idx, score)
        }
        scores.sort { a, b in a.score != b.score ? a.score > b.score : a.idx < b.idx }

        let best = scores[0]
        let second = scores.count > 1 ? scores[1] : (idx: 0, score: 0.0)
        let multipleHeaderCandidates = (explicitCols.count + genericCols.count) > 1
        let closeTopTwo = (best.score - second.score) < 20.0 && second.score > 20.0
        let lowConfidence = hitRates[best.idx] < 0.6
        let needsSelection = (explicitCols.isEmpty && (closeTopTwo || lowConfidence)) || (multipleHeaderCandidates && closeTopTwo)
        return (best.idx, needsSelection)
    }

    private static func detectMetadataColumns(
        columnCount: Int,
        headerCells: [String]?,
        teamColumn: Int
    ) -> (name: Int?, organization: Int?, location: Int?) {
        var nameCol: Int?
        var orgCol: Int?
        var locCol: Int?

        if let headerCells {
            for (idx, raw) in headerCells.enumerated() where idx != teamColumn {
                let h = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if nameCol == nil && (h.contains("name") || h == "robot") {
                    nameCol = idx
                } else if orgCol == nil && (h.contains("org") || h.contains("school") || h.contains("club") || h.contains("affiliation")) {
                    orgCol = idx
                } else if locCol == nil && (h.contains("loc") || h.contains("city") || h.contains("region") || h.contains("state") || h.contains("country")) {
                    locCol = idx
                }
            }
        }

        // Standard 4-column table fallback (Team, Name, Organization, Location) when headerless
        if headerCells == nil && columnCount == 4 && teamColumn == 0 {
            return (1, 2, 3)
        }
        if nameCol == nil && orgCol == nil && locCol == nil {
            let others = (0..<columnCount).filter { $0 != teamColumn }
            if others.count == 1 {
                nameCol = others[0]
            } else if others.count == 2 {
                nameCol = others[0]; locCol = others[1]
            } else if others.count >= 3 {
                nameCol = others[0]; orgCol = others[1]; locCol = others[2]
            }
        }
        return (nameCol, orgCol, locCol)
    }
}
