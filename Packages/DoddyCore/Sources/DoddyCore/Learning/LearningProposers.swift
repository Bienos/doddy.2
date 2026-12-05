import Foundation

// The proposers (ADR-440, design §4): rules on the iPhone. Each returns typed proposals; the
// policy and the card decide what happens next. No model is involved in Phase C.

/// One learned-fact proposal at most per conversation, from the same sentences the "Worth
/// keeping?" card offers (ADR-247): a preference or a personal fact in the user's own words.
/// The evidence is the sentence itself (folded, hashed), not the conversation, so "Never this"
/// keeps holding when the user says it again another day.
public enum FactProposer {
    public static func sentenceEvidenceID(_ text: String) -> String {
        "fact-" + String(EvidenceDigest.compute([SearchFolding.fold(text)]).prefix(24))
    }

    public static func propose(
        from suggestions: [SaveSuggestion], savedTexts: [String], date: Date
    ) -> LearningProposal? {
        proposeAll(from: suggestions, savedTexts: savedTexts, date: date).first
    }

    /// Every preference, then every personal fact, in the order they were said, as proposals. Quiet memory keeps a
    /// few of them (`keptQuietly`, decision 2026-11-14-quiet-memory); the card shows only the first.
    public static func proposeAll(
        from suggestions: [SaveSuggestion], savedTexts: [String], date: Date, keptQuietly: Bool = false
    ) -> [LearningProposal] {
        let saved = Set(savedTexts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        let candidates = suggestions.filter { !saved.contains($0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let picks = candidates.filter { $0.reason == .preference } + candidates.filter { $0.reason == .personalFact }
        return picks.compactMap { pick in
            let kind: LearnedFactKind = pick.reason == .preference ? .preference : .person
            guard let provenance = try? LearningProvenance(
                    proposer: .rule, reason: pick.reason.rawValue, episodeDates: [date], keptQuietly: keptQuietly),
                  let fact = try? FactProposal(
                    kind: kind, value: pick.text, scope: .general, confidence: kind == .preference ? 70 : 60,
                    provenance: provenance, sourceEpisodeIDs: [sentenceEvidenceID(pick.text)])
            else { return nil }
            return .fact(fact)
        }
    }
}

/// What a procedure step asks for each run, per tool, from `voice-agent/tools.json`. The
/// detector has no parameter values (outcome events carry none), so every parameter is asked.
public enum ProcedureStepTemplates {
    public static func asked(for tool: String) -> [String] {
        switch tool {
        case VoiceToolName.saveMemory: ["text"]
        case VoiceToolName.createCalendarEvent: ["title", "start"]
        case VoiceToolName.createReminder: ["title", "due"]
        case VoiceToolName.setTimer: ["minutes"]
        case VoiceToolName.addToList: ["list", "items"]
        case CloudToolName.draftEmail: ["to", "subject", "body"]
        case CloudToolName.addTodoistTask: ["content"]
        default: []
        }
    }

    /// The step in plain words, in English or Polish, for the suggested name and the screens.
    public static func title(for tool: String, polish: Bool = false) -> String {
        switch tool {
        case VoiceToolName.saveMemory: polish ? "zapisz notatkę" : "save a note"
        case VoiceToolName.createCalendarEvent: polish ? "dodaj wydarzenie" : "add an event"
        case VoiceToolName.createReminder: polish ? "dodaj przypomnienie" : "add a reminder"
        case VoiceToolName.setTimer: polish ? "uruchom minutnik" : "start a timer"
        case VoiceToolName.addToList: polish ? "dodaj do listy" : "add to a list"
        case CloudToolName.draftEmail: polish ? "napisz szkic e-maila" : "draft an email"
        case CloudToolName.addTodoistTask: polish ? "dodaj zadanie w Todoist" : "add a Todoist task"
        default: tool
        }
    }
}

/// Proposes a procedure when the same ordered sequence of allowed tools was completed in one
/// conversation on three or more separate days within 30 days (design §4.2), and the user has
/// not been saying no to its steps (`holdBack`, DOD-09).
public enum ProcedureDetector {
    public static let minDays = 3
    public static let windowDays = 30
    /// An undo of a step's tool holds the sequence back this long, whatever else happened.
    public static let undoCoolOffDays = 14
    /// Each step's tool needs more than this many completions per decline, undo or correction.
    public static let rejectionMargin = 3

    /// Why a repeated sequence is not proposed even though it has the days.
    public enum HoldBack: Equatable, Sendable {
        /// A step's tool was undone within `undoCoolOffDays`.
        case undoCoolOff(tool: String)
        /// A step's tool was declined, undone or corrected after it last completed: the user's
        /// latest word on it was no.
        case latestWasNo(tool: String)
        /// A step's tool has no more than `rejectionMargin` completions per rejection in the window.
        case notEnoughYes(tool: String)
    }

    /// The rules that turn declines, undos and corrections into fewer routine cards (DOD-09,
    /// DOD-10). Each step's tool is checked against its counts over the detector's 30 days
    /// (`ToolOutcomeCounts`); the first rule that holds wins:
    /// 1. Undone in the last `undoCoolOffDays` days: held back until the cool-off has passed.
    /// 2. Its newest outcome is a no (declined, undone, corrected after its last completion):
    ///    held back until the user has said yes to that tool again.
    /// 3. Completions must be more than `rejectionMargin` times its declines, undos and
    ///    corrections: with one decline it takes four completions, with two, seven.
    /// These only ever remove a proposal. A no never adds evidence, never changes which days are
    /// the evidence, and never brings a card forward, so a decline cannot become a nag. A
    /// `cancelled` (unanswered) card is not a no and is not counted.
    public static func holdBack(
        _ tools: [String], tallies: [String: ToolOutcomeTally], now: Date
    ) -> HoldBack? {
        let coolOffStart = now.addingTimeInterval(-Double(undoCoolOffDays) * 86_400)
        for tool in tools {
            guard let tally = tallies[tool], tally.rejections > 0 else { continue }
            if let undone = tally.lastUndoneAt, undone > coolOffStart { return .undoCoolOff(tool: tool) }
            if let no = tally.lastRejectionAt, no > (tally.lastCompletedAt ?? .distantPast) { return .latestWasNo(tool: tool) }
            if tally.completed <= rejectionMargin * tally.rejections { return .notEnoughYes(tool: tool) }
        }
        return nil
    }

    /// One conversation's completed tool sequence on one day: the newest such conversation that day.
    public struct SequenceEpisode: Equatable, Sendable {
        public let day: Date
        public let at: Date
        public let ids: [String]
    }

    /// Every sequence of two to `Procedure.maxSteps` allowed tools completed in one conversation in the last
    /// `windowDays`, with one episode per day, newest day first. The detector and the routine offer
    /// (`RoutineOfferRules`) count days from the same place.
    public static func episodesByDay(
        events: [OutcomeEvent], now: Date, calendar: Calendar = .current
    ) -> [[String]: [SequenceEpisode]] {
        let since = now.addingTimeInterval(-Double(windowDays) * 86_400)
        let usable = events.filter {
            $0.kind == .completed && $0.createdAt >= since && $0.createdAt <= now
                && $0.detail.sessionID != nil && $0.detail.toolName.map(PlanTool.allowed.contains) == true
        }
        // One sequence per conversation, in the order the tools completed.
        var bySession: [String: [OutcomeEvent]] = [:]
        for event in usable { bySession[event.detail.sessionID!, default: []].append(event) }
        var sequences: [[String]: [SequenceEpisode]] = [:]
        for (_, ordered) in bySession {
            let sorted = ordered.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
            let tools = sorted.compactMap(\.detail.toolName)
            guard tools.count >= 2, tools.count <= Procedure.maxSteps else { continue }
            let day = calendar.startOfDay(for: sorted[0].createdAt)
            sequences[tools, default: []].append(SequenceEpisode(day: day, at: sorted[0].createdAt, ids: sorted.map(\.id.uuidString)))
        }
        return sequences.mapValues { episodes in
            // One episode per day, the newest days first.
            var byDay: [Date: SequenceEpisode] = [:]
            for episode in episodes where byDay[episode.day].map({ episode.at > $0.at }) ?? true { byDay[episode.day] = episode }
            return byDay.values.sorted { $0.at > $1.at }
        }
    }

    /// `existingSequences` are the tool sequences of every procedure row, whatever its status:
    /// a sequence the user said no to, or retired, is not proposed again when a later day
    /// would give it new evidence.
    public static func detect(
        events: [OutcomeEvent], knownDigests: Set<String>, existingSequences: Set<[String]> = [], now: Date,
        calendar: Calendar = .current, polish: Bool = false
    ) -> [LearningProposal] {
        let since = now.addingTimeInterval(-Double(windowDays) * 86_400)
        let sequences = episodesByDay(events: events, now: now, calendar: calendar)
        let tallies = ToolOutcomeCounts.tally(events, since: since, now: now)
        var proposals: [LearningProposal] = []
        for (tools, days) in sequences.sorted(by: { $0.key.joined(separator: ">") < $1.key.joined(separator: ">") }) {
            guard holdBack(tools, tallies: tallies, now: now) == nil else { continue }
            guard days.count >= minDays, !existingSequences.contains(tools) else { continue }
            let evidence = Array(days.prefix(minDays))
            let ids = evidence.flatMap(\.ids)
            guard !knownDigests.contains(EvidenceDigest.compute(ids)) else { continue }
            guard let provenance = try? LearningProvenance(proposer: .rule, reason: "repeated_sequence", episodeDates: evidence.map(\.at)),
                  let steps = try? tools.enumerated().map({ index, tool in
                      try ProcedureStep(number: index + 1, toolName: tool, fixed: [:], asked: ProcedureStepTemplates.asked(for: tool))
                  }),
                  let proposal = try? ProcedureProposal(
                    triggerText: trigger(for: tools, polish: polish), steps: steps, scope: .general, provenance: provenance, sourceEpisodeIDs: ids)
            else { continue }
            proposals.append(.procedure(proposal))
        }
        return proposals
    }

    /// "Add a reminder, then start a timer" / "Dodaj przypomnienie, potem uruchom minutnik". The user
    /// can rename it in Settings, What I've learned.
    public static func trigger(for tools: [String], polish: Bool = false) -> String {
        let titles = tools.map { ProcedureStepTemplates.title(for: $0, polish: polish) }
        let joined = titles.joined(separator: polish ? ", potem " : ", then ")
        return joined.prefix(1).uppercased() + joined.dropFirst()
    }
}
