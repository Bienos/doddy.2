import DoddyCore
import Foundation
import Observation

/// One card on the voice screen after a conversation: the stored row (still `proposed`) and
/// what happened to it. "Saved" appears only after the repository read the row back.
struct LearningCard: Identifiable, Equatable {
    enum State: Equatable {
        case offered, saving, saved
        case failed(String)
        case dismissed
    }

    let item: LearningCardItem
    var state: State = .offered
    var id: UUID { item.id }
}

/// Main-actor view state over `LearningService` (ADR-440). Everything shown is what the
/// repositories returned; the proposers and the policy live in DoddyCore and are tested there.
/// Learning is off until the user turns it on (Settings → What Doddy knows → What I've learned);
/// counting corrections is not a profile of the user (kinds and tool names only, 90 days, never
/// sent anywhere), so it runs either way and gives the baseline the metric needs.
@MainActor
@Observable
final class LearningStore {
    private let service: LearningService?
    private(set) var facts: [LearnedFact] = []
    private(set) var procedures: [Procedure] = []
    /// Routines offered on a schedule, every status, newest first (LEARNING_LOOP.md §14).
    private(set) var arrangements: [RoutineArrangement] = []
    private(set) var metrics: LearningMetrics = .empty
    private(set) var cards: [LearningCard] = []
    private(set) var exportText: String?
    private(set) var problem: String?
    private(set) var hasLoaded = false
    @ObservationIgnored private var inFlight: [Task<Void, Never>] = []

    init(service: LearningService?) {
        self.service = service
    }

    var isAvailable: Bool { service != nil }

    // MARK: Settings the service is told about

    static var learningOn: Bool { UserDefaults.standard.bool(forKey: PreferenceKey.learningOn) }
    /// "Remember what I tell you about myself" (decision 2026-11-14-quiet-memory): off until the person turns it on, and
    /// used only with learning on (the service checks both).
    static var keepsQuietly: Bool { UserDefaults.standard.bool(forKey: PreferenceKey.learningKeepsQuietly) }
    static var sharedWithVoice: Bool { UserDefaults.standard.bool(forKey: PreferenceKey.shareLearnedWithVoice) }
    static var connectionsPaused: Bool { UserDefaults.standard.bool(forKey: ConnectionPause.preferenceKey) }
    static func connectionsOn() -> Set<VoiceConnection> {
        Set(VoiceConnection.allCases.filter { UserDefaults.standard.bool(forKey: $0.preferenceKey) })
    }

    // MARK: Views of the lists

    var confirmedFacts: [LearnedFact] { facts.filter { $0.status == .confirmed && !$0.needsReview(at: Date()) } }
    var factsToReview: [LearnedFact] { facts.filter { $0.needsReview(at: Date()) } }
    /// History: facts taken out of use (replaced by a newer one, "That's wrong" or "Not any more"), newest change first.
    var retiredFacts: [LearnedFact] { facts.filter { $0.status == .retired }.sorted { $0.updatedAt > $1.updatedAt } }
    /// The fact that replaced `fact`, while it is still kept.
    func replacement(for fact: LearnedFact) -> LearnedFact? {
        fact.replacedBy.flatMap { id in facts.first { $0.id == id } }
    }
    var pendingFacts: [LearnedFact] { facts.filter { $0.status == .proposed } }
    var confirmedProcedures: [Procedure] { procedures.filter { $0.status == .confirmed } }
    var retiredProcedures: [Procedure] { procedures.filter { $0.status == .retired } }
    var pendingProcedures: [Procedure] { procedures.filter { $0.status == .proposed } }
    var hasAnything: Bool { !facts.isEmpty || !procedures.isEmpty || !arrangements.isEmpty }

    /// Accepted, unexpired, not stopped, and the routine is still the one offered: these remind.
    var activeArrangements: [RoutineArrangement] {
        let now = Date()
        return arrangements.filter { arrangement in
            arrangement.isActive(at: now, procedure: procedures.first { $0.id == arrangement.procedureID })
        }
    }
    /// Offers not answered yet (a card's "Not now"); after seven days they count as "No thanks".
    var pendingOffers: [RoutineOffer] {
        arrangements.filter { $0.status == .offered }.compactMap { arrangement in
            procedures.first { $0.id == arrangement.procedureID }.map { RoutineOffer(arrangement: arrangement, procedure: $0) }
        }
    }
    func routine(for arrangement: RoutineArrangement) -> Procedure? {
        procedures.first { $0.id == arrangement.procedureID }
    }

    // MARK: Recording from "What Doddy did"

    /// The activity log tells this store about every entry it adds or replaces.
    func attach(to activity: ActivityLogStore) {
        activity.onChange = { [weak self] entry, previous, recent, sessionID in
            self?.recordActivity(entry, previous: previous, recent: recent, sessionID: sessionID)
        }
    }

    private func recordActivity(_ entry: ActivityEntry, previous: ActivityEntry?, recent: [ActivityEntry], sessionID: String?) {
        guard let service else { return }
        let task = Task { [weak self] in
            let failures = await service.recordActivity(entry, previous: previous, recent: recent, sessionID: sessionID)
            if !failures.isEmpty { self?.problem = "Couldn't keep a count of what you corrected." }
        }
        inFlight.append(task)
    }

    /// Waits for the counts written so far, so proposals read the whole conversation.
    private func drain() async {
        let tasks = inFlight
        inFlight = []
        for task in tasks { await task.value }
    }

    /// True only when the row was written, so Doddy says "written down" only then (ADR-672).
    @discardableResult
    func recordGap(_ category: CapabilityGapCategory, requestID: String, sessionID: String?) async -> Bool {
        guard let service else { return false }
        do {
            try await service.recordGap(category, requestID: requestID, sessionID: sessionID)
            return true
        } catch {
            problem = "Couldn't write down what Doddy can't do yet."
            return false
        }
    }

    func recordChangedStep(tool: String, requestID: String, sessionID: String?) {
        guard let service else { return }
        let task = Task { [weak self] in
            do { try await service.recordChangedStep(tool: tool, requestID: requestID, sessionID: sessionID) }
            catch { self?.problem = "Couldn't keep a count of what you corrected." }
        }
        inFlight.append(task)
    }

    // MARK: Loading

    /// At launch and whenever the screen opens: drops stale proposals, retires procedures unused
    /// for 90 days, trims old counts, then reads everything back.
    func reload() async {
        guard let service else { hasLoaded = true; return }
        await drain()
        do {
            try await service.housekeeping()
            facts = try await service.facts.list(status: nil)
            procedures = try await service.procedures.list(status: nil)
            arrangements = try await service.routineArrangements()
            metrics = try await service.metrics()
            await syncRoutineReminders(service)
            exportText = try await buildExport(service)
            problem = nil
        } catch {
            problem = UserFacingError.message(for: error)
        }
        hasLoaded = true
    }

    private func buildExport(_ service: LearningService) async throws -> String {
        func object(_ data: Data) throws -> Any { try JSONSerialization.jsonObject(with: data) }
        let wrapper: [String: Any] = [
            "schemaVersion": 1,
            "facts": try object(try await service.facts.export()),
            "procedures": try object(try await service.procedures.export()),
            "outcomeEvents": try object(try await service.outcomes.export()),
            "routineArrangements": try object(try await service.arrangements?.export() ?? Data("[]".utf8)),
        ]
        let data = try JSONSerialization.data(withJSONObject: wrapper, options: [.sortedKeys, .prettyPrinted])
        return String(decoding: data, as: UTF8.self)
    }

    /// The iPhone's routine reminders follow the store: only active arrangements, only with learning on and connections
    /// not paused, each a dated notification before the expiry. Revoked, expired, declined and changed ones are taken
    /// off. `askPermission` only right after the person said yes to an offer.
    private func syncRoutineReminders(_ service: LearningService, askPermission: Bool = false) async {
        guard let reminders = try? await service.routineReminders(
            learningOn: Self.learningOn, connectionsPaused: Self.connectionsPaused, language: NotificationLanguage.current)
        else { return }
        await RoutineReminderScheduler.sync(reminders, askPermission: askPermission)
    }

    // MARK: After a conversation

    /// When a conversation ends, only with learning on (the service checks): with quiet memory on, what the person said
    /// about themselves is kept without a card and without Doddy saying so (it shows under What I've learned, read back
    /// from the store); otherwise at most one fact card. Routine cards either way. Never both paths for a fact.
    func afterConversation(leftover: [SaveSuggestion], isPrivate: Bool) async {
        guard let service else { return }
        await drain()
        let moment = LearningMoment(
            learningOn: Self.learningOn, connectionsPaused: Self.connectionsPaused, connectionsOn: Self.connectionsOn(),
            isPrivate: isPrivate, polish: NotificationLanguage.current == .polish, keepsQuietly: Self.keepsQuietly)
        do {
            let result = try await service.afterConversation(suggestions: leftover, moment: moment)
            cards = result.cards.map { LearningCard(item: $0) }
            if !result.cards.isEmpty || !result.kept.isEmpty { await reload() }
        } catch {
            problem = UserFacingError.message(for: error)
        }
    }

    func saveCard(_ id: UUID) async {
        guard let service, let index = cards.firstIndex(where: { $0.id == id }) else { return }
        switch cards[index].state {
        case .offered, .failed: break
        case .saving, .saved, .dismissed: return
        }
        cards[index].state = .saving
        do {
            _ = try await service.confirm(cards[index].item)
            if let again = cards.firstIndex(where: { $0.id == id }) { cards[again].state = .saved }
            await reload()
            if case .routineOffer = cards.first(where: { $0.id == id })?.item { await syncRoutineReminders(service, askPermission: true) }
        } catch {
            if let again = cards.firstIndex(where: { $0.id == id }) { cards[again].state = .failed(UserFacingError.message(for: error)) }
        }
    }

    /// "Not now": the card goes; the proposal stays under Pending in Settings for seven days.
    func dismissCard(_ id: UUID) {
        guard let index = cards.firstIndex(where: { $0.id == id }), cards[index].state != .saving else { return }
        cards[index].state = .dismissed
    }

    /// "Never this": kept as a refused row, so the same evidence is never proposed again.
    func neverCard(_ id: UUID) async {
        guard let service, let index = cards.firstIndex(where: { $0.id == id }) else { return }
        switch cards[index].state {
        case .offered, .failed: break
        case .saving, .saved, .dismissed: return
        }
        do {
            try await service.reject(cards[index].item)
            if let again = cards.firstIndex(where: { $0.id == id }) { cards[again].state = .dismissed }
            await reload()
        } catch {
            if let again = cards.firstIndex(where: { $0.id == id }) { cards[again].state = .failed(UserFacingError.message(for: error)) }
        }
    }

    /// A new conversation starts with no cards from the last one. An unanswered proposal stays
    /// under Pending in Settings until it expires; a save in flight is left to finish.
    func clearAnsweredCards() {
        cards.removeAll { $0.state != .saving }
    }

    // MARK: Settings → What I've learned

    func confirmPending(fact: LearnedFact) async { await run { _ = try await $0.confirm(.fact(fact)) } }
    func confirmPending(procedure: Procedure) async { await run { _ = try await $0.confirm(.procedure(procedure)) } }
    func rejectPending(fact: LearnedFact) async { await run { try await $0.reject(.fact(fact)) } }
    func rejectPending(procedure: Procedure) async { await run { try await $0.reject(.procedure(procedure)) } }
    func thatsWrong(fact: LearnedFact) async { await run { try await $0.thatsWrong(fact: fact) } }
    func thatsWrong(procedure: Procedure) async { await run { try await $0.thatsWrong(procedure: procedure) } }
    /// "Still true?" answered: yes uses it again from today; no moves it to History (not a correction).
    func stillTrue(fact: LearnedFact) async { await run { _ = try await $0.answerReview(fact: fact, stillTrue: true) } }
    func notAnyMore(fact: LearnedFact) async { await run { _ = try await $0.answerReview(fact: fact, stillTrue: false) } }
    func revise(fact: LearnedFact, to text: String) async { await run { _ = try await $0.facts.revise(id: fact.id, value: text) } }
    func rename(procedure: Procedure, to text: String) async {
        await run { _ = try await $0.procedures.update(id: procedure.id, triggerText: text, steps: procedure.steps) }
    }
    func delete(fact: LearnedFact) async { await run { try await $0.facts.delete(id: fact.id) } }
    func delete(procedure: Procedure) async { await run { try await $0.procedures.delete(id: procedure.id) } }
    func bringBack(procedure: Procedure) async { await run { _ = try await $0.procedures.revive(id: procedure.id) } }
    /// An offer answered in Settings: yes for 30 days, or "No thanks" (a long cool-off).
    func accept(offer: RoutineOffer) async {
        await run { _ = try await $0.confirm(.routineOffer(offer)) }
        if let service { await syncRoutineReminders(service, askPermission: true) }
    }
    func decline(offer: RoutineOffer) async { await run { try await $0.reject(.routineOffer(offer)) } }
    /// One tap: stopped now and read back; `reload` then takes its reminders off the iPhone.
    func stop(arrangement: RoutineArrangement) async { await run { _ = try await $0.revokeRoutine(id: arrangement.id) } }

    private func run(_ change: (LearningService) async throws -> Void) async {
        guard let service else { return }
        do {
            try await change(service)
            problem = nil
        } catch {
            problem = UserFacingError.message(for: error)
        }
        await reload()
    }

    /// "Delete everything learned": facts, procedures and counts, each read back as empty.
    func deleteAll() async throws {
        guard let service else { return }
        try await service.deleteAll()
        cards = []
        await reload()
    }

    // MARK: For the voice agent

    /// Startup uses only a completed local load; housekeeping/exports never delay the microphone.
    func cachedVoiceContext(now: Date = Date()) -> String {
        guard Self.sharedWithVoice else { return LearningPrompt.notShared }
        guard hasLoaded, problem == nil else {
            return "(Confirmed learned context is not ready for this conversation. Do not infer personal facts.)"
        }
        let context = LearningContextAssembler.assemble(
            facts: facts, procedures: procedures, connectionsOn: Self.connectionsOn(),
            connectionsPaused: Self.connectionsPaused, now: now, budget: LearningPrompt.voiceBudget)
        return LearningPrompt.render(context, shared: true)
    }

    /// The text for `{{learned_context}}`. Without the user's switch, nothing is read.
    func voiceContext() async -> String {
        guard let service else { return LearningPrompt.notShared }
        do {
            return try await service.voiceContext(
                shared: Self.sharedWithVoice, connectionsOn: Self.connectionsOn(), connectionsPaused: Self.connectionsPaused)
        } catch {
            return LearningPrompt.notShared
        }
    }

    /// A plan card ran with these tools in this order: a saved procedure with that sequence
    /// counts as used.
    func planRan(tools: [String]) async {
        guard let service else { return }
        _ = try? await service.planRan(tools: tools)
    }
}

extension PreferenceKey {
    /// Quiet memory's switch, "Remember what I tell you about myself" (Settings, What I've learned; decision
    /// 2026-11-14-quiet-memory). Kept next to its only readers rather than in RootView.swift with the other keys.
    static let learningKeepsQuietly = "learning.keepsQuietly"
}
