import SwiftUI
import MatchCore

@MainActor @Observable
final class ScoutingStore {
    static let selectedPlanKey = "scouting.selectedPlanID"

    var client: APIClient?
    var plans: [ScoutingPlan] = []
    var selectedPlanID: String? {
        didSet {
            if let selectedPlanID, !selectedPlanID.isEmpty {
                defaultsStore.set(selectedPlanID, forKey: Self.selectedPlanKey)
            } else {
                defaultsStore.removeObject(forKey: Self.selectedPlanKey)
            }
        }
    }
    var defaults = ScoutingDefaults.fallback
    var discoveries: [String: ScoutingDiscoverySnapshot] = [:]
    var busyEventSKUs: Set<String> = []
    var loading = false
    var saving = false
    var error: String?

    private let defaultsStore: UserDefaults
    private let pollInterval: Duration
    private var discoveryPollTask: Task<Void, Never>?
    @ObservationIgnored private var recommendationCache: RecommendationCache?

    private struct RecommendationCache {
        let planID: String
        let planUpdatedAt: Double?
        let discoveryUpdatedAt: Double?
        let clipsVersion: Int
        let result: ScoutingRecommendationResult
    }

    func recommendation(for plan: ScoutingPlan, clips: [Clip], clipsVersion: Int) -> ScoutingRecommendationResult {
        let snapshot = discoveries[plan.id]
        if let cached = recommendationCache, cached.planID == plan.id, cached.planUpdatedAt == plan.updated,
           cached.discoveryUpdatedAt == (snapshot?.resultsUpdatedAt ?? snapshot?.updatedAt), cached.clipsVersion == clipsVersion {
            return cached.result
        }
        let result = ScoutingRecommender.recommend(plan: plan, snapshot: snapshot, clips: clips)
        recommendationCache = RecommendationCache(planID: plan.id, planUpdatedAt: plan.updated,
                                                  discoveryUpdatedAt: snapshot?.resultsUpdatedAt ?? snapshot?.updatedAt, clipsVersion: clipsVersion, result: result)
        return result
    }

    init(defaultsStore: UserDefaults = .standard, pollInterval: Duration = .milliseconds(600)) {
        self.defaultsStore = defaultsStore
        self.pollInterval = pollInterval
        self.selectedPlanID = defaultsStore.string(forKey: Self.selectedPlanKey)
    }

    var activePlan: ScoutingPlan? {
        if let selectedPlanID, let match = plans.first(where: { $0.id == selectedPlanID }) {
            return match
        }
        return plans.first
    }

    var activeDiscovery: ScoutingDiscoverySnapshot? {
        guard let plan = activePlan else { return nil }
        return discoveries[plan.id]
    }

    func selectPlan(_ id: String?) async {
        guard selectedPlanID != id else { return }
        discoveryPollTask?.cancel()
        discoveryPollTask = nil
        selectedPlanID = id
        if let id {
            await loadDiscovery(for: id)
        }
    }

    func loadPlans() async {
        guard let client else { return }
        loading = true
        defer { loading = false }
        do {
            let response = try await client.scoutingPlans()
            plans = response.plans
            defaults = response.defaults
            if let current = selectedPlanID, plans.contains(where: { $0.id == current }) {
                selectedPlanID = current
            } else {
                selectedPlanID = plans.first?.id
            }
            error = nil
            if let activeID = activePlan?.id {
                await loadDiscovery(for: activeID)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    @discardableResult
    func savePlan(_ draft: ScoutingPlan) async -> ScoutingPlan? {
        guard let client else { return nil }
        saving = true
        error = nil
        defer { saving = false }
        do {
            let saved = try await client.saveScoutingPlan(draft)
            plans.removeAll { $0.id == saved.id }
            plans.insert(saved, at: 0)
            plans.sort { ($0.updated ?? 0) > ($1.updated ?? 0) }
            await selectPlan(saved.id)
            return saved
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    func deletePlan(_ id: String) async {
        guard let client else { return }
        saving = true
        error = nil
        defer { saving = false }
        do {
            discoveryPollTask?.cancel()
            discoveryPollTask = nil
            try await client.deleteScoutingPlan(id: id)
            plans.removeAll { $0.id == id }
            discoveries.removeValue(forKey: id)
            if selectedPlanID == id {
                selectedPlanID = plans.first?.id
            }
            if let nextID = activePlan?.id {
                await loadDiscovery(for: nextID)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func toggleStar(team number: String) async {
        guard var plan = activePlan else { return }
        let upper = number.uppercased()
        if let index = plan.starredTeams.firstIndex(where: { $0.uppercased() == upper }) {
            plan.starredTeams.remove(at: index)
        } else {
            plan.starredTeams.append(upper)
        }
        await savePlan(plan)
    }

    func setMyTeam(_ number: String?) async {
        guard var plan = activePlan else { return }
        let cleaned = number.map { RosterParser.canonicalTeamNumber($0) }
        plan.myTeam = (cleaned?.isEmpty == false) ? cleaned : nil
        await savePlan(plan)
    }

    func setExcludeMyTeam(_ exclude: Bool) async {
        guard var plan = activePlan else { return }
        plan.excludeMyTeamFromCoverage = exclude
        await savePlan(plan)
    }

    func setViewingBudget(_ minutes: Int) async {
        guard var plan = activePlan else { return }
        plan.viewingBudgetMinutes = max(1, min(480, minutes))
        await savePlan(plan)
    }

    func includeMatch(_ matchID: String) async {
        guard var plan = activePlan else { return }
        plan.excludedMatchKeys.removeAll { $0 == matchID }
        if !plan.selectedMatchKeys.contains(matchID) {
            plan.selectedMatchKeys.append(matchID)
        }
        await savePlan(plan)
    }

    func removeMatch(_ matchID: String) async {
        guard var plan = activePlan else { return }
        plan.selectedMatchKeys.removeAll { $0 == matchID }
        if !plan.excludedMatchKeys.contains(matchID) {
            plan.excludedMatchKeys.append(matchID)
        }
        await savePlan(plan)
    }

    func swapMatch(oldMatchID: String, newMatchID: String) async {
        guard var plan = activePlan else { return }
        let idx = plan.selectedMatchKeys.firstIndex(of: oldMatchID)
        plan.selectedMatchKeys.removeAll { $0 == oldMatchID }
        if !plan.excludedMatchKeys.contains(oldMatchID) {
            plan.excludedMatchKeys.append(oldMatchID)
        }
        plan.excludedMatchKeys.removeAll { $0 == newMatchID }
        if !plan.selectedMatchKeys.contains(newMatchID) {
            if let idx {
                plan.selectedMatchKeys.insert(newMatchID, at: min(idx, plan.selectedMatchKeys.count))
            } else {
                plan.selectedMatchKeys.append(newMatchID)
            }
        }
        await savePlan(plan)
    }

    func resetRecommendations() async {
        guard var plan = activePlan else { return }
        guard !plan.selectedMatchKeys.isEmpty || !plan.excludedMatchKeys.isEmpty else { return }
        plan.selectedMatchKeys = []
        plan.excludedMatchKeys = []
        await savePlan(plan)
    }

    // MARK: - Roster Refresh & Match Discovery

    func previewRosterRefresh(for plan: ScoutingPlan) async throws -> RosterRefreshDiff {
        guard let client else {
            throw APIError.badResponse("Connect to Match Downloader’s engine to refresh the roster.")
        }
        guard plan.targetEvent != nil else {
            throw APIError.badResponse("This plan isn’t linked to an event.")
        }
        let response = try await client.scoutingEventRoster(
            eventID: plan.targetEvent?.eventId,
            sku: plan.targetEvent?.sku
        )
        guard !response.teams.isEmpty else {
            throw APIError.badResponse("The official roster isn’t available right now. Your current roster has not been changed.")
        }
        return RosterRefreshDiff.compute(current: plan, official: response.teams)
    }

    @discardableResult
    func applyRosterRefresh(_ diff: RosterRefreshDiff, to plan: ScoutingPlan) async -> ScoutingPlan? {
        await savePlan(diff.applying(to: plan))
    }

    func loadDiscovery(for planID: String) async {
        guard let client else { return }
        do {
            let snapshot = try await client.scoutingDiscoveryStatus(planID: planID)
            applyDiscovery(snapshot, planID: planID)
            if snapshot.isRunning && activePlan?.id == planID {
                beginPolling(planID: planID, revision: snapshot.rosterRevision)
            }
        } catch {
            // Keep existing cached snapshot on transient status failure
        }
    }

    func startDiscovery(refresh: Bool = false, retryFailedOnly: Bool = false, checkRemaining: Bool = false,
                        mode: ScoutingScanMode = .full, savedTeams: [String] = []) async {
        guard let client, let plan = activePlan else { return }
        error = nil
        do {
            let snapshot = try await client.scoutingStartDiscovery(
                planID: plan.id,
                refresh: refresh,
                retryFailedOnly: retryFailedOnly,
                checkRemaining: checkRemaining,
                mode: mode,
                savedTeams: savedTeams
            )
            applyDiscovery(snapshot, planID: plan.id)
            if snapshot.isRunning && activePlan?.id == plan.id {
                beginPolling(planID: plan.id, revision: plan.rosterRevision)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func cancelDiscovery() async {
        guard let client, let plan = activePlan else { return }
        do {
            let snapshot = try await client.scoutingCancelDiscovery(planID: plan.id)
            applyDiscovery(snapshot, planID: plan.id)
            if activePlan?.id == plan.id && activeDiscovery?.isRunning != true {
                discoveryPollTask?.cancel()
                discoveryPollTask = nil
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func recheckEvent(sku: String) async {
        guard let client, let plan = activePlan else { return }
        busyEventSKUs.insert(sku)
        defer { busyEventSKUs.remove(sku) }
        error = nil
        do {
            let snapshot = try await client.scoutingRecheckEvent(planID: plan.id, sku: sku)
            applyDiscovery(snapshot, planID: plan.id)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func saveRecording(sku: String, draft: StreamDraft) async throws {
        guard let client, let plan = activePlan else {
            throw APIError.badResponse("Connect to Match Downloader’s engine to save recordings.")
        }
        busyEventSKUs.insert(sku)
        defer { busyEventSKUs.remove(sku) }
        let snapshot = try await client.scoutingSaveRecording(planID: plan.id, sku: sku, stream: draft)
        applyDiscovery(snapshot, planID: plan.id)
    }

    func calibrateMatch(
        sku: String,
        matchKey: String,
        url: String,
        timestamp: Double,
        mapToRecording: Bool
    ) async throws {
        guard let client, let plan = activePlan else {
            throw APIError.badResponse("Connect to Match Downloader’s engine to save video positions.")
        }
        busyEventSKUs.insert(sku)
        defer { busyEventSKUs.remove(sku) }
        let snapshot = try await client.scoutingCalibrateMatch(
            planID: plan.id,
            sku: sku,
            matchKey: matchKey,
            url: url,
            timestamp: timestamp,
            mapToRecording: mapToRecording
        )
        applyDiscovery(snapshot, planID: plan.id)
    }

    func findTeamAppearances(teamNumber: String) async throws -> ScoutingTeamAppearanceResponse {
        guard let client, let plan = activePlan else {
            throw APIError.badResponse("Connect to Match Downloader’s engine to search Override events.")
        }
        return try await client.scoutingFindTeamAppearances(planID: plan.id, teamNumber: teamNumber)
    }

    private func applyDiscovery(_ snapshot: ScoutingDiscoverySnapshot, planID: String) {
        guard plans.contains(where: { $0.id == planID }) else { return }
        if let existing = discoveries[planID], (existing.updatedAt ?? 0) > (snapshot.updatedAt ?? 0) {
            return
        }
        discoveries[planID] = snapshot
    }

    private func beginPolling(planID: String, revision: Int) {
        discoveryPollTask?.cancel()
        let interval = pollInterval
        discoveryPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self, let client = self.client else { return }
                guard let currentPlan = self.activePlan, currentPlan.id == planID else { return }
                do {
                    let snapshot: ScoutingDiscoverySnapshot?
                    if let previous = self.discoveries[planID], previous.updatedAt != nil {
                        snapshot = try await client.scoutingDiscoveryUpdate(from: previous)
                    } else {
                        snapshot = try await client.scoutingDiscoveryStatus(planID: planID)
                    }
                    guard !Task.isCancelled else { return }
                    guard self.activePlan?.id == planID else { return }
                    if let snapshot { self.applyDiscovery(snapshot, planID: planID) }
                    if self.activeDiscovery?.isRunning != true || (self.activeDiscovery?.rosterRevision ?? 0) < revision {
                        return
                    }
                } catch is CancellationError {
                    return
                } catch {
                    // Transient poll failure: keep partial snapshot visible and retry next tick
                }
            }
        }
    }
}
