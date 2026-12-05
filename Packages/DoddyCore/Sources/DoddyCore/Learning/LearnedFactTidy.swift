import Foundation

/// The background tidy of learned facts (DOD-06, DOD-02, DOD-09; docs/architecture/LEARNING_LOOP.md "Background
/// tidy"). The iPhone runs it while it charges (`LearnedFactTidyTask` in the app); everything it decides is here, on
/// plain rules and no model, so it is tested on Linux.
///
/// What it does, and only this:
/// - **Repeats.** Two facts in use that say the same thing become one: the one confirmed most recently stays, the other
///   is retired through the same path as a fact a newer one changed (`retire(id:replacedBy:)`), so it shows under
///   History with the link and the person can delete it. Nothing is deleted.
/// - **Due for "still true?".** Facts past their review date are only counted and listed. They are already out of use
///   (`LearnedFact.isRetrievable`); the tidy does not change them.
///
/// It never adds a fact, never changes a fact's words, kind, scope or dates other than through the retire path, sends
/// nothing anywhere, and does nothing at all with learning off. Each retirement is its own committed, read-back write,
/// so a run cut short keeps what it did and the next run picks up the rest; a second run over a tidy list changes nothing.
public struct LearnedFactTidy: Sendable {
    /// Most retirements in one run, so a run is short even on a long list; the rest wait for the next charge.
    public static let standardMergeLimit = 20

    /// `retired` now points at `kept` (`LearnedFact.replacedBy`).
    public struct Merge: Hashable, Sendable {
        public let retired: UUID
        public let kept: UUID

        public init(retired: UUID, kept: UUID) {
            self.retired = retired
            self.kept = kept
        }
    }

    public enum Outcome: Equatable, Sendable {
        /// Learning is off: nothing was read or written.
        case learningOff
        /// Every repeat found was merged.
        case finished
        /// iOS ended the time, or the person turned learning off, before every repeat was merged.
        case stoppedEarly
        /// The run reached `mergeLimit`; the rest wait for the next run.
        case limitReached
    }

    public struct Report: Equatable, Sendable {
        public let outcome: Outcome
        /// Retirements read back from the store, in the order they were made.
        public let merged: [Merge]
        /// Facts in no repeat that wait for "still true?", as they were (their words and dates unchanged).
        public let dueForReview: [UUID]

        public init(outcome: Outcome, merged: [Merge], dueForReview: [UUID]) {
            self.outcome = outcome
            self.merged = merged
            self.dueForReview = dueForReview
        }

        public static let learningOff = Report(outcome: .learningOff, merged: [], dueForReview: [])
    }

    public let facts: any LearnedFactRepository
    public let mergeLimit: Int
    private let now: @Sendable () -> Date

    public init(
        facts: any LearnedFactRepository, mergeLimit: Int = Self.standardMergeLimit, now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.facts = facts
        self.mergeLimit = max(0, mergeLimit)
        self.now = now
    }

    /// One run. `shouldContinue` is asked before every write: the app answers no once iOS's time is up (the task's
    /// expiration handler) or learning was turned off meanwhile.
    public func run(learningOn: Bool, shouldContinue: @Sendable () -> Bool = { true }) async throws -> Report {
        guard learningOn, shouldContinue() else { return .learningOff }
        let confirmed = try await facts.list(status: .confirmed)
        var merged: [Merge] = []
        var outcome = Outcome.finished
        for merge in Self.plan(confirmed) {
            guard merged.count < mergeLimit else { outcome = .limitReached; break }
            guard shouldContinue() else { outcome = .stoppedEarly; break }
            let retired: LearnedFact
            do {
                retired = try await facts.retire(id: merge.retired, replacedBy: merge.kept)
            } catch LearningStoreError.wrongStatus, LearningStoreError.notFound {
                // The person changed or deleted one of the two since the list was read: left alone, planned again
                // next run from what is stored then.
                continue
            }
            guard retired.status == .retired, retired.replacedBy == merge.kept else { throw LearningStoreError.verificationFailed }
            merged.append(merge)
        }
        let current = now()
        let retiredIDs = Set(merged.map(\.retired))
        let due = confirmed.filter { !retiredIDs.contains($0.id) && $0.needsReview(at: current) }.map(\.id)
        return Report(outcome: outcome, merged: merged, dueForReview: due)
    }

    // MARK: The rules

    /// Every merge the list calls for, in a fixed order: for each group of repeats, every fact but the one to keep.
    /// Only confirmed facts take part; proposed, retired and rejected rows are never touched.
    public static func plan(_ facts: [LearnedFact]) -> [Merge] {
        var groups: [String: [LearnedFact]] = [:]
        for fact in facts where fact.status == .confirmed {
            guard let key = repeatKey(fact) else { continue }
            groups[key, default: []].append(fact)
        }
        var merges: [Merge] = []
        for key in groups.keys.sorted() {
            let group = groups[key, default: []].sorted(by: isKeptBefore)
            guard group.count > 1, let kept = group.first else { continue }
            merges += group.dropFirst().map { Merge(retired: $0.id, kept: kept.id) }
        }
        return merges
    }

    /// Two facts are repeats when they have the same kind and the same scope (where they may be used) and either
    /// - the same words, ignoring capitals, accents, punctuation and spacing (`DuplicateNote.key`: "I prefer tea."
    ///   and "i prefer tea"), or
    /// - the same thing a person has one of (where they live or work, `NoteUpdateMatch.slots`) said the same way
    ///   around it with the same value: "I live in Berlin" and "I moved to Berlin".
    /// Anything else, even close, is left as it is. `nil`: no letters or numbers to compare.
    static func repeatKey(_ fact: LearnedFact) -> String? {
        let tokens = SearchFolding.tokens(fact.value)
        guard !tokens.isEmpty else { return nil }
        let head = "\(fact.kind.rawValue)\u{1F}\(fact.scope.rawValue)\u{1F}"
        if let slot = slotStatement(tokens) { return head + "slot\u{1F}" + slot }
        return head + "text\u{1F}" + tokens.joined(separator: " ")
    }

    /// The slot, the words before its phrase and every word after it: the whole value, not just its first word, so "I
    /// live in New York" and "I live in New Jersey" stay two facts.
    private static func slotStatement(_ tokens: [String]) -> String? {
        for start in tokens.indices {
            for slot in NoteUpdateMatch.slots {
                for phrase in slot.phrases where start + phrase.count < tokens.count {
                    guard Array(tokens[start..<(start + phrase.count)]) == phrase else { continue }
                    let before = tokens[..<start].joined(separator: " ")
                    let value = tokens[(start + phrase.count)...].joined(separator: " ")
                    return "\(slot.name)\u{1F}\(before)\u{1F}\(value)"
                }
            }
        }
        return nil
    }

    /// The fact kept from a group comes first: the one confirmed most recently, then the newer row, then the id, so the
    /// same list always gives the same answer.
    private static func isKeptBefore(_ a: LearnedFact, _ b: LearnedFact) -> Bool {
        let aConfirmed = a.confirmedAt ?? .distantPast
        let bConfirmed = b.confirmedAt ?? .distantPast
        if aConfirmed != bConfirmed { return aConfirmed > bConfirmed }
        if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
        return a.id.uuidString > b.id.uuidString
    }
}
