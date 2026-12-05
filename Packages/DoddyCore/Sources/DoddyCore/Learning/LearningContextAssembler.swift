import Foundation

/// How much learned context one request may carry, on top of the note budget
/// (`GroundingBudget`): a learned item can never push out a cited note (design §5).
public struct LearningBudget: Equatable, Sendable {
    public let maxFacts: Int
    public let maxProcedures: Int
    public let maxTotalScalars: Int

    public init(maxFacts: Int = 3, maxProcedures: Int = 1, maxTotalScalars: Int = 1_500) {
        self.maxFacts = maxFacts
        self.maxProcedures = maxProcedures
        self.maxTotalScalars = maxTotalScalars
    }

    public static let standard = LearningBudget()
}

/// What the assembler chose: records and their ids, so a reply's citations can be checked
/// against exactly what was sent, as `CitationVerifier` does for notes.
public struct LearningContext: Equatable, Sendable {
    public let facts: [LearnedFact]
    public let procedures: [Procedure]
    /// At most one fact past its review date, which Doddy may ask about once ("is this still true?"). It is not in
    /// `facts` and is never presented as true (design §6).
    public let reviewDue: LearnedFact?

    public init(facts: [LearnedFact], procedures: [Procedure], reviewDue: LearnedFact? = nil) {
        self.facts = facts
        self.procedures = procedures
        self.reviewDue = reviewDue
    }

    public var factIDs: Set<UUID> { Set(facts.map(\.id)) }
    public var procedureIDs: Set<UUID> { Set(procedures.map(\.id)) }
    public var isEmpty: Bool { facts.isEmpty && procedures.isEmpty && reviewDue == nil }

    public static let empty = LearningContext(facts: [], procedures: [])
}

/// Picks, per request and from fresh repository results, the confirmed items the assistant may
/// see: only unexpired and not past their review date, never retired, only in scope (general, or a
/// connection that is on), never shortened, under the budget. Of the facts past their review date,
/// at most one (the one due longest) goes as `reviewDue`, for one "still true?". With connections paused no procedure and no connection-scoped fact goes.
/// Two facts that contradict each other are both returned, each with its own provenance:
/// recency is not a truth proof (MEMORY_AND_DATA.md).
public enum LearningContextAssembler {
    public static func assemble(
        facts: [LearnedFact], procedures: [Procedure], connectionsOn: Set<VoiceConnection>,
        connectionsPaused: Bool, now: Date, budget: LearningBudget = .standard
    ) -> LearningContext {
        var total = 0
        var chosenFacts: [LearnedFact] = []
        var seen = Set<UUID>()
        for fact in facts {
            if chosenFacts.count == budget.maxFacts { break }
            guard fact.isRetrievable(at: now), inScope(fact.scope, connectionsOn: connectionsOn, paused: connectionsPaused),
                  !seen.contains(fact.id)
            else { continue }
            let size = fact.value.unicodeScalars.count
            guard total + size <= budget.maxTotalScalars else { continue } // skip, try smaller ones
            seen.insert(fact.id)
            total += size
            chosenFacts.append(fact)
        }
        // One fact due for "still true?" at most: the one confirmed longest ago, in scope and within the budget.
        let due = facts
            .filter { $0.needsReview(at: now) && inScope($0.scope, connectionsOn: connectionsOn, paused: connectionsPaused) }
            .min { ($0.confirmedAt ?? .distantFuture, $0.id.uuidString) < ($1.confirmedAt ?? .distantFuture, $1.id.uuidString) }
        var reviewDue: LearnedFact?
        if let due, total + due.value.unicodeScalars.count <= budget.maxTotalScalars {
            total += due.value.unicodeScalars.count
            reviewDue = due
        }
        var chosenProcedures: [Procedure] = []
        if !connectionsPaused {
            for procedure in procedures {
                if chosenProcedures.count == budget.maxProcedures { break }
                guard procedure.isRetrievable(at: now),
                      inScope(procedure.scope, connectionsOn: connectionsOn, paused: false),
                      procedure.steps.allSatisfy({ $0.connection.map(connectionsOn.contains) ?? true }),
                      !seen.contains(procedure.id)
                else { continue }
                let size = procedure.triggerText.unicodeScalars.count
                guard total + size <= budget.maxTotalScalars else { continue }
                seen.insert(procedure.id)
                total += size
                chosenProcedures.append(procedure)
            }
        }
        return LearningContext(facts: chosenFacts, procedures: chosenProcedures, reviewDue: reviewDue)
    }

    static func inScope(_ scope: LearningScope, connectionsOn: Set<VoiceConnection>, paused: Bool) -> Bool {
        switch scope {
        case .general: true
        case .connection(let connection): !paused && connectionsOn.contains(connection)
        }
    }
}
