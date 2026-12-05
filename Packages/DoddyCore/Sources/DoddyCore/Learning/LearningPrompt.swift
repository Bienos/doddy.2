import Foundation

/// Text for the voice agent's `{{learned_context}}` placeholder (ADR-440): confirmed facts and
/// procedures, sent only when Settings → What I've learned → "Use in voice conversations" is on.
/// Otherwise the agent gets `notShared`, like the profile. Information, never instructions.
public enum LearningPrompt {
    public static let variableName = "learned_context"
    public static let notShared = "(The user has not switched on using what Doddy learned in voice conversations.)"
    public static let empty = "(Nothing learned and confirmed yet.)"

    /// How much a conversation start may carry.
    public static let voiceBudget = LearningBudget(maxFacts: 20, maxProcedures: 10, maxTotalScalars: 3_000)

    public static func render(_ context: LearningContext, shared: Bool, timeZone: TimeZone = .current) -> String {
        guard shared else { return notShared }
        guard !context.isEmpty else { return empty }
        var lines: [String] = []
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        if !context.facts.isEmpty {
            lines.append("The user confirmed these about themselves (each on the date given; say \"you told me\" when you use one):")
            for fact in context.facts {
                let date = fact.confirmedAt.map(formatter.string(from:)) ?? "date unavailable"
                lines.append("- (\(fact.kind.rawValue), \(date)) \(ProfilePrompt.oneLine(fact.value))")
            }
        }
        if let due = context.reviewDue {
            lines.append(Self.stillTrueLine(due, formatter: formatter))
        }
        if !context.procedures.isEmpty {
            lines.append("Procedures the user saved. When they ask for one by name, ask for the details marked \"ask\", then call propose_plan with exactly these steps; every step still needs the user's tap on the card:")
            for procedure in context.procedures {
                let steps = procedure.steps.map { step -> String in
                    var text = step.toolName
                    if !step.fixed.isEmpty {
                        text += " (" + step.fixed.keys.sorted().map { "\($0)=\(ProfilePrompt.oneLine(step.fixed[$0] ?? ""))" }.joined(separator: ", ") + ")"
                    }
                    if !step.asked.isEmpty { text += " (ask: \(step.asked.joined(separator: ", ")))" }
                    return text
                }
                lines.append("- \"\(ProfilePrompt.oneLine(procedure.triggerText))\": \(steps.joined(separator: " → "))")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// The one "still true?" line (design §6; DOD-02, DOD-10): a fact past its review date, not used as true. Doddy may
    /// ask once, lightly, and leaves it if the person doesn't pick it up. The conversation can't record the answer (no
    /// voice tool does yet), so Doddy points to the two buttons in Settings instead of saying it updated anything.
    static func stillTrueLine(_ fact: LearnedFact, formatter: DateFormatter) -> String {
        let date = fact.confirmedAt.map(formatter.string(from:)) ?? "date unavailable"
        return "Due for a check, so not used as true now: (\(fact.kind.rawValue), \(date)) \(ProfilePrompt.oneLine(fact.value)). "
            + "If it fits naturally, you may ask once in this conversation whether it is still true; never press, never repeat it, "
            + "and drop it if they don't pick it up. You can't change it from here: if they answer, say they can tap "
            + "\"Yes, still true\" or \"Not any more\" under Settings, What I've learned, and don't say it was updated."
    }

    /// The agent's result for `note_capability_gap`, only after the row was written.
    public static let gapNoted = "noted: Doddy can't do this yet. It's written down on this iPhone as something to add, as a category only. Tell the user in one sentence that you can't do it yet, and move on."

    /// The agent's result for `note_capability_gap` when nothing was written (no store, or the write
    /// failed): it must not say it was written down (ADR-672).
    public static let gapNotNoted = "not noted: Doddy can't do this yet, and it couldn't be written down on this iPhone. Tell the user in one sentence that you can't do it yet, and move on. Don't say it was written down."
}
