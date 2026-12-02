import Foundation

public enum SuggestionOrigin: String, Codable, Sendable, Hashable {
    case manual
    case suggested
    case extraStarred
}

public enum TeamCoverageGroup: String, Codable, Sendable, Hashable, CaseIterable {
    case savedOffline
    case readyElsewhere
    case gap

    public var title: String {
        switch self {
        case .savedOffline: "Saved Offline"
        case .readyElsewhere: "Ready Footage Elsewhere"
        case .gap: "Missing Footage"
        }
    }
}

public struct ScoutingSuggestedMatch: Sendable, Hashable, Identifiable {
    public var match: ScoutingDiscoveredMatch
    public var origin: SuggestionOrigin
    public var newlyCoveredTeams: [String]
    public var coveredStarredTeams: [String]
    public var estimatedMinutes: Double
    public var reason: String
    public var savedClip: Clip?
    public var needsReviewClip: Clip?
    public var activeClip: Clip?
    public var failedClip: Clip?

    public var id: String { match.id }

    public var isManual: Bool { origin == .manual }

    public var clipStatusLabel: String {
        if savedClip != nil { return "Saved offline" }
        if needsReviewClip != nil { return "Needs review" }
        if activeClip != nil { return "Downloading" }
        if failedClip != nil { return "Download failed" }
        return match.readinessState?.label ?? "Ready to preview"
    }
}

public struct ScoutingTeamCoverage: Sendable, Hashable, Identifiable {
    public var team: ScoutingTeam
    public var isStarred: Bool
    public var group: TeamCoverageGroup
    public var savedClips: [Clip]
    public var needsReviewClips: [Clip]
    public var activeClips: [Clip]
    public var failedClips: [Clip]
    public var selectedMatches: [ScoutingDiscoveredMatch]
    public var readyMatches: [ScoutingDiscoveredMatch]
    public var allMatches: [ScoutingDiscoveredMatch]
    public var registeredOnly: Bool
    public var statusSummary: String

    public var id: String { team.number }
}

public struct ScoutingRecommendationResult: Sendable, Hashable {
    public var picks: [ScoutingSuggestedMatch]
    public var teamCoverages: [ScoutingTeamCoverage]
    public var savedCoveredTeams: Set<String>
    public var selectedCoveredTeams: Set<String>
    public var totalCoveredTeams: Set<String>
    public var totalOpponentCount: Int
    public var estimatedMinutes: Double
    public var budgetMinutes: Int
    public var unlinkedClipCount: Int

    public var savedOfflineTeams: [ScoutingTeamCoverage] { teamCoverages.filter { $0.group == .savedOffline } }
    public var readyElsewhereTeams: [ScoutingTeamCoverage] { teamCoverages.filter { $0.group == .readyElsewhere } }
    public var gapTeams: [ScoutingTeamCoverage] { teamCoverages.filter { $0.group == .gap } }
    public var pickedMatchIDs: Set<String> { Set(picks.map(\.id)) }
}

public enum ScoutingRecommender {
    public static let defaultClipMinutes: Double = 3.0

    public static func recommend(
        plan: ScoutingPlan,
        snapshot: ScoutingDiscoverySnapshot?,
        clips: [Clip],
        clipMinutes: Double = defaultClipMinutes
    ) -> ScoutingRecommendationResult {
        let clipLen = max(0.5, clipMinutes)
        let budget = Double(max(1, plan.viewingBudgetMinutes))
        let opponents = plan.opponentTeams
        let opponentSet = Set(opponents.map { $0.number.uppercased() })
        let starredSet = Set(plan.starredTeams.map { $0.uppercased() })

        let indexedMatches = deduplicatedMatches(from: snapshot)
        let matchByID = Dictionary(uniqueKeysWithValues: indexedMatches.map { ($0.match.id, $0) })

        // Join clips on structured eventRef + matchRef (normalize SKU uppercased + # + matchKey)
        var clipsByMatchID: [String: [Clip]] = [:]
        var unlinkedClipCount = 0
        for clip in clips {
            if let key = canonicalClipMatchID(clip) {
                clipsByMatchID[key, default: []].append(clip)
            } else {
                unlinkedClipCount += 1
            }
        }

        // Only verified ready local files count toward saved offline coverage
        var savedClipsByTeam: [String: [Clip]] = [:]
        var needsReviewByTeam: [String: [Clip]] = [:]
        var activeClipsByTeam: [String: [Clip]] = [:]
        var failedClipsByTeam: [String: [Clip]] = [:]
        var savedCoveredTeams = Set<String>()

        for (matchID, matchClips) in clipsByMatchID {
            let matchTeams = (matchByID[matchID]?.match.opponentTeams ?? []).map { $0.uppercased() }.filter { opponentSet.contains($0) }
            guard !matchTeams.isEmpty else { continue }
            for clip in matchClips {
                switch clip.status {
                case "ready":
                    for t in matchTeams {
                        savedClipsByTeam[t, default: []].append(clip)
                        savedCoveredTeams.insert(t)
                    }
                case "needs_review":
                    for t in matchTeams { needsReviewByTeam[t, default: []].append(clip) }
                case "queued", "downloading", "analyzing", "processing":
                    for t in matchTeams { activeClipsByTeam[t, default: []].append(clip) }
                case "failed":
                    for t in matchTeams { failedClipsByTeam[t, default: []].append(clip) }
                default:
                    break
                }
            }
        }

        // Track already-covered teams and used matchup signatures across manual + auto picks
        var coveredTeams = savedCoveredTeams
        var pickedIDs = Set<String>()
        var pickedSignatures = Set<String>()
        var teamClipCounts: [String: Int] = [:]
        for t in savedCoveredTeams {
            teamClipCounts[t] = savedClipsByTeam[t]?.count ?? 1
        }

        var picks: [ScoutingSuggestedMatch] = []
        var usedMinutes: Double = 0

        func clipBreakdown(for matchID: String) -> (Clip?, Clip?, Clip?, Clip?) {
            let related = clipsByMatchID[matchID] ?? []
            return (
                related.first { $0.status == "ready" },
                related.first { $0.status == "needs_review" },
                related.first { $0.isActive },
                related.first { $0.status == "failed" }
            )
        }

        // 1. Keep manual selections in exact user order, regardless of budget
        for key in plan.selectedMatchKeys {
            guard !pickedIDs.contains(key), let item = matchByID[key] else { continue }
            let match = item.match
            let opps = match.opponentTeams.map { $0.uppercased() }.filter { opponentSet.contains($0) }
            let newly = opps.filter { !coveredTeams.contains($0) }
            let stars = opps.filter { starredSet.contains($0) }
            for t in opps {
                coveredTeams.insert(t)
                teamClipCounts[t, default: 0] += 1
            }
            pickedIDs.insert(key)
            pickedSignatures.insert(item.signature)
            let (saved, needsReview, active, failed) = clipBreakdown(for: key)
            usedMinutes += clipLen
            picks.append(ScoutingSuggestedMatch(
                match: match,
                origin: .manual,
                newlyCoveredTeams: newly,
                coveredStarredTeams: stars,
                estimatedMinutes: clipLen,
                reason: manualReason(newly: newly, allOpponents: opps, starred: stars),
                savedClip: saved,
                needsReviewClip: needsReview,
                activeClip: active,
                failedClip: failed
            ))
        }

        let excludedSet = Set(plan.excludedMatchKeys)
        let pool = indexedMatches.filter { item in
            let m = item.match
            guard !pickedIDs.contains(m.id), !excludedSet.contains(m.id) else { return false }
            guard m.isReady, let u = m.url, !u.isEmpty, m.timestamp != nil else { return false }
            // Skip matches already backed by a ready saved offline clip unless manually pinned
            let hasSavedReady = (clipsByMatchID[m.id] ?? []).contains { $0.status == "ready" }
            return !hasSavedReady
        }

        // 2. Greedy Pass 1: maximize new unique opponent coverage per minute within budget
        while usedMinutes + clipLen <= budget + 1e-6 {
            let candidates = pool.filter { !pickedIDs.contains($0.match.id) }
            let withNewCoverage = candidates.filter { item in
                item.opponentTeams(in: opponentSet).contains { !coveredTeams.contains($0) }
            }
            guard !withNewCoverage.isEmpty else { break }

            let freshSignature = withNewCoverage.filter { !pickedSignatures.contains($0.signature) }
            let searchSpace = freshSignature.isEmpty ? withNewCoverage : freshSignature

            guard let best = searchSpace.max(by: { lhs, rhs in
                isWorseFirstCoverage(lhs, than: rhs, covered: coveredTeams, starred: starredSet, opponentSet: opponentSet)
            }) else { break }

            let m = best.match
            let opps = best.opponentTeams(in: opponentSet)
            let newly = opps.filter { !coveredTeams.contains($0) }
            let stars = opps.filter { starredSet.contains($0) }
            for t in opps {
                coveredTeams.insert(t)
                teamClipCounts[t, default: 0] += 1
            }
            pickedIDs.insert(m.id)
            pickedSignatures.insert(best.signature)
            usedMinutes += clipLen
            let (saved, needsReview, active, failed) = clipBreakdown(for: m.id)
            picks.append(ScoutingSuggestedMatch(
                match: m,
                origin: .suggested,
                newlyCoveredTeams: newly,
                coveredStarredTeams: stars,
                estimatedMinutes: clipLen,
                reason: firstCoverageReason(newly: newly, starredSet: starredSet),
                savedClip: saved,
                needsReviewClip: needsReview,
                activeClip: active,
                failedClip: failed
            ))
        }

        // 3. Greedy Pass 2: use leftover budget for extra starred-team coverage
        while usedMinutes + clipLen <= budget + 1e-6 {
            let starPool = pool.filter { item in
                !pickedIDs.contains(item.match.id) &&
                item.opponentTeams(in: opponentSet).contains { starredSet.contains($0) }
            }
            guard !starPool.isEmpty else { break }

            let freshSignature = starPool.filter { !pickedSignatures.contains($0.signature) }
            let searchSpace = freshSignature.isEmpty ? starPool : freshSignature

            guard let best = searchSpace.max(by: { lhs, rhs in
                isWorseExtraStarred(lhs, than: rhs, starred: starredSet, opponentSet: opponentSet, counts: teamClipCounts)
            }) else { break }

            let m = best.match
            let opps = best.opponentTeams(in: opponentSet)
            let stars = opps.filter { starredSet.contains($0) }
            for t in opps {
                coveredTeams.insert(t)
                teamClipCounts[t, default: 0] += 1
            }
            pickedIDs.insert(m.id)
            pickedSignatures.insert(best.signature)
            usedMinutes += clipLen
            let (saved, needsReview, active, failed) = clipBreakdown(for: m.id)
            picks.append(ScoutingSuggestedMatch(
                match: m,
                origin: .extraStarred,
                newlyCoveredTeams: [],
                coveredStarredTeams: stars,
                estimatedMinutes: clipLen,
                reason: "Extra match for starred \(stars.map { "\($0) ★" }.joined(separator: ", "))",
                savedClip: saved,
                needsReviewClip: needsReview,
                activeClip: active,
                failedClip: failed
            ))
        }

        // 4. Build grouped team coverage breakdown
        var matchesByTeam: [String: [ScoutingDiscoveredMatch]] = [:]
        for item in indexedMatches {
            let m = item.match
            for t in item.opponentTeams(in: opponentSet) {
                matchesByTeam[t, default: []].append(m)
            }
        }
        let regOnlySet = snapshot?.registeredOnlyTeams ?? []
        let pickMatchesByID = Dictionary(uniqueKeysWithValues: picks.map { ($0.id, $0.match) })

        let coverages: [ScoutingTeamCoverage] = opponents.map { team in
            let upper = team.number.uppercased()
            let saved = savedClipsByTeam[upper] ?? []
            let needsReview = needsReviewByTeam[upper] ?? []
            let active = activeClipsByTeam[upper] ?? []
            let failed = failedClipsByTeam[upper] ?? []
            let allForTeam = matchesByTeam[upper] ?? []
            let readyForTeam = allForTeam.filter(\.isReady)
            let selectedForTeam = allForTeam.filter { pickMatchesByID[$0.id] != nil }

            let group: TeamCoverageGroup
            if !saved.isEmpty {
                group = .savedOffline
            } else if !readyForTeam.isEmpty {
                group = .readyElsewhere
            } else {
                group = .gap
            }

            let summary: String
            switch group {
            case .savedOffline:
                summary = Format.plural(saved.count, "saved clip", "saved clips")
            case .readyElsewhere:
                if !selectedForTeam.isEmpty {
                    summary = "\(Format.plural(selectedForTeam.count, "picked", "picked")) · \(Format.plural(readyForTeam.count, "ready", "ready"))"
                } else {
                    summary = Format.plural(readyForTeam.count, "ready replay", "ready replays")
                }
            case .gap:
                if !needsReview.isEmpty {
                    summary = "Clip needs review"
                } else if !active.isEmpty {
                    summary = "Downloading clip"
                } else if !failed.isEmpty {
                    summary = "Download failed"
                } else if !allForTeam.isEmpty {
                    summary = "\(Format.plural(allForTeam.count, "played match", "played matches")) · no ready replay"
                } else if regOnlySet.contains(upper) {
                    summary = "Registered only"
                } else if snapshot == nil || snapshot?.status == "idle" {
                    summary = "Not checked yet"
                } else {
                    summary = "No past Override matches found"
                }
            }

            return ScoutingTeamCoverage(
                team: team,
                isStarred: starredSet.contains(upper),
                group: group,
                savedClips: saved,
                needsReviewClips: needsReview,
                activeClips: active,
                failedClips: failed,
                selectedMatches: selectedForTeam,
                readyMatches: readyForTeam,
                allMatches: allForTeam,
                registeredOnly: regOnlySet.contains(upper),
                statusSummary: summary
            )
        }.sorted { lhs, rhs in
            let rank: (TeamCoverageGroup) -> Int = {
                switch $0 {
                case .savedOffline: 0
                case .readyElsewhere: 1
                case .gap: 2
                }
            }
            if rank(lhs.group) != rank(rhs.group) { return rank(lhs.group) < rank(rhs.group) }
            if lhs.isStarred != rhs.isStarred { return lhs.isStarred && !rhs.isStarred }
            return lhs.team.number < rhs.team.number
        }

        let selectedCoveredTeams = Set(picks.flatMap { pick in
            pick.match.opponentTeams.map { $0.uppercased() }.filter { opponentSet.contains($0) }
        })

        return ScoutingRecommendationResult(
            picks: picks,
            teamCoverages: coverages,
            savedCoveredTeams: savedCoveredTeams,
            selectedCoveredTeams: selectedCoveredTeams,
            totalCoveredTeams: savedCoveredTeams.union(selectedCoveredTeams),
            totalOpponentCount: opponents.count,
            estimatedMinutes: usedMinutes,
            budgetMinutes: plan.viewingBudgetMinutes,
            unlinkedClipCount: unlinkedClipCount
        )
    }

    public static func alternatives(
        for matchID: String,
        plan: ScoutingPlan,
        snapshot: ScoutingDiscoverySnapshot?,
        clips: [Clip],
        currentPicks: [ScoutingSuggestedMatch]
    ) -> [ScoutingDiscoveredMatch] {
        let indexed = deduplicatedMatches(from: snapshot)
        guard let target = indexed.first(where: { $0.match.id == matchID }) else { return [] }
        let opponentSet = Set(plan.opponentTeams.map { $0.number.uppercased() })
        let targetOpps = Set(target.opponentTeams(in: opponentSet))
        let starredSet = Set(plan.starredTeams.map { $0.uppercased() })
        let pickedIDs = Set(currentPicks.map(\.id))
        let readySavedIDs = Set(clips.filter { $0.status == "ready" }.compactMap(canonicalClipMatchID))

        return indexed.filter { item in
            let m = item.match
            guard m.id != matchID, !pickedIDs.contains(m.id), !readySavedIDs.contains(m.id) else { return false }
            guard m.isReady, let u = m.url, !u.isEmpty, m.timestamp != nil else { return false }
            return !Set(item.opponentTeams(in: opponentSet)).isDisjoint(with: targetOpps)
        }.sorted { lhs, rhs in
            let lOverlap = Set(lhs.opponentTeams(in: opponentSet)).intersection(targetOpps).count
            let rOverlap = Set(rhs.opponentTeams(in: opponentSet)).intersection(targetOpps).count
            if lOverlap != rOverlap { return lOverlap > rOverlap }
            let lStar = lhs.opponentTeams(in: opponentSet).filter { starredSet.contains($0) }.count
            let rStar = rhs.opponentTeams(in: opponentSet).filter { starredSet.contains($0) }.count
            if lStar != rStar { return lStar > rStar }
            if lhs.recency != rhs.recency { return lhs.recency > rhs.recency }
            if lhs.timingConfidence != rhs.timingConfidence { return lhs.timingConfidence > rhs.timingConfidence }
            return lhs.match.id < rhs.match.id
        }.map(\.match)
    }

    // MARK: - Helpers

    private struct IndexedMatch {
        let match: ScoutingDiscoveredMatch
        let recency: TimeInterval
        let timingConfidence: Int
        let signature: String

        func opponentTeams(in set: Set<String>) -> [String] {
            match.opponentTeams.map { $0.uppercased() }.filter { set.contains($0) }
        }
    }

    private static func deduplicatedMatches(from snapshot: ScoutingDiscoverySnapshot?) -> [IndexedMatch] {
        guard let snapshot else { return [] }
        var seen = Set<String>()
        var result: [IndexedMatch] = []
        for event in snapshot.events {
            for match in event.matches where match.played {
                let canonicalID = "\(match.eventSku.uppercased())#\(match.matchKey)"
                guard seen.insert(canonicalID).inserted else { continue }
                let normalizedMatch = ScoutingDiscoveredMatch(
                    id: canonicalID,
                    eventSku: match.eventSku.uppercased(),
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
                let signature = normalizedMatch.teams.map { $0.uppercased() }.sorted().joined(separator: ",")
                result.append(IndexedMatch(
                    match: normalizedMatch,
                    recency: parseTimestamp(match.started ?? match.scheduled ?? event.start),
                    timingConfidence: timingRank(match.timing),
                    signature: signature
                ))
            }
        }
        return result
    }

    public static func canonicalClipMatchID(_ clip: Clip) -> String? {
        guard let ev = clip.eventRef?.trimmingCharacters(in: .whitespacesAndNewlines), !ev.isEmpty,
              let key = clip.matchRef?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            return nil
        }
        return "\(ev.uppercased())#\(key)"
    }

    private static func timingRank(_ timing: String?) -> Int {
        switch (timing ?? "").lowercased() {
        case let t where t.contains("manual calibration") || t.contains("recording calibration"): return 4
        case let t where t.contains("broadcast") || t.contains("auto"): return 3
        case let t where t.contains("boxcast") || t.contains("same recording") || t.contains("estimate"): return 2
        default: return 1
        }
    }

    private static func parseTimestamp(_ iso: String?) -> TimeInterval {
        guard let iso, !iso.isEmpty else { return 0 }
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(iso) {
            return date.timeIntervalSince1970
        }
        if let date = try? Date.ISO8601FormatStyle().parse(iso) { return date.timeIntervalSince1970 }
        return 0
    }

    private static func isWorseFirstCoverage(
        _ lhs: IndexedMatch,
        than rhs: IndexedMatch,
        covered: Set<String>,
        starred: Set<String>,
        opponentSet: Set<String>
    ) -> Bool {
        let lNew = lhs.opponentTeams(in: opponentSet).filter { !covered.contains($0) }
        let rNew = rhs.opponentTeams(in: opponentSet).filter { !covered.contains($0) }
        if lNew.count != rNew.count { return lNew.count < rNew.count }

        let lStar = lNew.filter { starred.contains($0) }.count
        let rStar = rNew.filter { starred.contains($0) }.count
        if lStar != rStar { return lStar < rStar }

        let lTotalStar = lhs.opponentTeams(in: opponentSet).filter { starred.contains($0) }.count
        let rTotalStar = rhs.opponentTeams(in: opponentSet).filter { starred.contains($0) }.count
        if lTotalStar != rTotalStar { return lTotalStar < rTotalStar }

        if lhs.recency != rhs.recency { return lhs.recency < rhs.recency }
        if lhs.timingConfidence != rhs.timingConfidence { return lhs.timingConfidence < rhs.timingConfidence }
        return lhs.match.id > rhs.match.id
    }

    private static func isWorseExtraStarred(
        _ lhs: IndexedMatch,
        than rhs: IndexedMatch,
        starred: Set<String>,
        opponentSet: Set<String>,
        counts: [String: Int]
    ) -> Bool {
        let lStars = lhs.opponentTeams(in: opponentSet).filter { starred.contains($0) }
        let rStars = rhs.opponentTeams(in: opponentSet).filter { starred.contains($0) }
        let lMinCount = lStars.map { counts[$0, default: 0] }.min() ?? Int.max
        let rMinCount = rStars.map { counts[$0, default: 0] }.min() ?? Int.max
        // Prefer starred teams that currently have FEWER clips
        if lMinCount != rMinCount { return lMinCount > rMinCount }
        if lStars.count != rStars.count { return lStars.count < rStars.count }
        if lhs.recency != rhs.recency { return lhs.recency < rhs.recency }
        if lhs.timingConfidence != rhs.timingConfidence { return lhs.timingConfidence < rhs.timingConfidence }
        return lhs.match.id > rhs.match.id
    }

    private static func firstCoverageReason(newly: [String], starredSet: Set<String>) -> String {
        let formatted = newly.map { starredSet.contains($0) ? "\($0) ★" : $0 }.joined(separator: ", ")
        return "Covers \(Format.plural(newly.count, "opponent", "opponents")) (\(formatted))"
    }

    private static func manualReason(newly: [String], allOpponents: [String], starred: [String]) -> String {
        if !newly.isEmpty {
            let formatted = newly.map { starred.contains($0) ? "\($0) ★" : $0 }.joined(separator: ", ")
            return "Pinned by you · covers \(formatted)"
        }
        return "Pinned by you · \(allOpponents.joined(separator: ", "))"
    }
}
