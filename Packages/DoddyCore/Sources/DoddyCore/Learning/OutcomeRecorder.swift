import Foundation

/// Turns what "What Doddy did" recorded into outcome events (ADR-440, design §4.3). The log
/// entry is the source of truth about what happened; this only reads its outcome, never the
/// detail text, and writes identifiers.
public enum OutcomeRecorder {
    /// Asked again within this long after a change counts as "redone".
    public static let redoWindow: TimeInterval = 10 * 60

    /// Events for an entry that was just added (`previous == nil`) or replaced. `recent` are the
    /// other entries, newest first, for spotting a redo. `sessionID` is the conversation's id.
    public static func events(
        for entry: ActivityEntry, previous: ActivityEntry?, recent: [ActivityEntry], sessionID: String?, now: Date
    ) -> [OutcomeEvent] {
        var events: [OutcomeEvent] = []
        let tool = toolName(entry)
        func detail(_ correction: CorrectionKind? = nil) -> OutcomeDetail? {
            try? OutcomeDetail(toolName: tool, correction: correction, sessionID: sessionID)
        }
        func event(_ kind: OutcomeKind, _ detail: OutcomeDetail?) -> OutcomeEvent? {
            guard let detail else { return nil }
            return try? OutcomeEvent(requestID: entry.id.uuidString, kind: kind, detail: detail, createdAt: now)
        }

        // Undo is a correction of a change that was done, once.
        if case .undone = entry.undoState, !isUndone(previous) {
            if let undo = event(.corrected, detail(.undo)) { events.append(undo) }
            return events
        }
        guard entry.outcome != previous?.outcome else { return events }
        switch entry.outcome {
        case .done, .alreadyThere, .lookedUp:
            if let done = event(.completed, detail()) { events.append(done) }
            if !entry.outcome.isLookup, isRedo(entry, among: recent, now: now), let redo = event(.redone, detail()) {
                events.append(redo)
            }
        case .declined:
            if let declined = event(.declined, detail()) { events.append(declined) }
        case .notDone where entry.note == ActivityLog.unansweredNote:
            if let cancelled = event(.cancelled, detail()) { events.append(cancelled) }
        case .inProgress, .notSure, .notDone, .opened, .shown:
            break
        }
        return events
    }

    /// The tool as an identifier: the entry's own tool name, or, for entries from before
    /// ADR-440, the fixed title turned into one ("Add reminder" → "add_reminder").
    public static func toolName(_ entry: ActivityEntry) -> String {
        if let tool = entry.tool { return tool }
        let folded = entry.title.lowercased().unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) && scalar.isASCII ? Character(scalar) : "_"
        }
        let collapsed = String(folded).split(separator: "_", omittingEmptySubsequences: true).joined(separator: "_")
        return collapsed.isEmpty ? "unknown" : collapsed
    }

    private static func isUndone(_ entry: ActivityEntry?) -> Bool {
        if case .undone = entry?.undoState { return true }
        return false
    }

    /// The same tool, done or declined within the window, with a different request.
    private static func isRedo(_ entry: ActivityEntry, among recent: [ActivityEntry], now: Date) -> Bool {
        let tool = toolName(entry)
        return recent.contains { earlier in
            earlier.id != entry.id && toolName(earlier) == tool
                && (earlier.outcome == .done || earlier.outcome == .declined)
                && earlier.at <= entry.at && entry.at.timeIntervalSince(earlier.at) <= redoWindow
                && (earlier.detail ?? "") != (entry.detail ?? "")
        }
    }
}

extension ActivityOutcome {
    var isLookup: Bool { self == .lookedUp }
}

/// How one tool's cards went over a span of days, counted on the iPhone from the outcome events
/// (DOD-09). Tool names and counts only: no request, no text, nothing that leaves the phone.
public struct ToolOutcomeTally: Equatable, Sendable {
    public let toolName: String
    /// The card was approved and the change was done (or a look-up was answered): `completed`.
    public var completed: Int
    /// "No" on the card: `declined`.
    public var declined: Int
    /// Undo on a "What Doddy did" entry: `corrected` with `undo`.
    public var undone: Int
    /// A step changed on the card before it ran, or the same tool asked again within the redo
    /// window: `corrected` with `changed_step`, and `redone`.
    public var corrected: Int
    public var lastCompletedAt: Date?
    /// The newest decline, undo or correction.
    public var lastRejectionAt: Date?
    public var lastUndoneAt: Date?

    public init(
        toolName: String, completed: Int = 0, declined: Int = 0, undone: Int = 0, corrected: Int = 0,
        lastCompletedAt: Date? = nil, lastRejectionAt: Date? = nil, lastUndoneAt: Date? = nil
    ) {
        self.toolName = toolName
        self.completed = completed
        self.declined = declined
        self.undone = undone
        self.corrected = corrected
        self.lastCompletedAt = lastCompletedAt
        self.lastRejectionAt = lastRejectionAt
        self.lastUndoneAt = lastUndoneAt
    }

    /// Every way the user said no to this tool: declined, undone or corrected.
    public var rejections: Int { declined + undone + corrected }
}

/// Counts per tool name from the outcome events. A `cancelled` card (unanswered, timed out) is
/// not counted: nobody said no. Events without a tool name (capability gaps, "that's wrong" on
/// a learned item) are not counted either.
public enum ToolOutcomeCounts {
    /// Events from `since` up to `now`, keyed by tool name.
    public static func tally(_ events: [OutcomeEvent], since: Date, now: Date) -> [String: ToolOutcomeTally] {
        var tallies: [String: ToolOutcomeTally] = [:]
        for event in events where event.createdAt >= since && event.createdAt <= now {
            guard let tool = event.detail.toolName else { continue }
            var tally = tallies[tool] ?? ToolOutcomeTally(toolName: tool)
            let at = event.createdAt
            switch event.kind {
            case .completed:
                tally.completed += 1
                tally.lastCompletedAt = max(tally.lastCompletedAt ?? at, at)
            case .declined:
                tally.declined += 1
            case .corrected where event.detail.correction == .undo:
                tally.undone += 1
                tally.lastUndoneAt = max(tally.lastUndoneAt ?? at, at)
            case .corrected, .redone:
                tally.corrected += 1
            case .cancelled, .capabilityGap:
                continue
            }
            if event.kind != .completed { tally.lastRejectionAt = max(tally.lastRejectionAt ?? at, at) }
            tallies[tool] = tally
        }
        return tallies
    }
}
