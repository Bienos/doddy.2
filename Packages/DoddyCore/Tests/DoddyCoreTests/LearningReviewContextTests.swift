@testable import DoddyCore
import Foundation
import XCTest

/// What reaches `{{learned_context}}` (ADR-440 design §5, §6; DOD-02, DOD-06, DOD-10): never a retired fact, never one
/// past its review date presented as true, and at most one "still true?" line, only when a fact is due. No storage here.
final class LearningReviewContextTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    private let day: TimeInterval = 86_400
    private let utc = TimeZone(identifier: "UTC")!

    private func fact(
        _ value: String, kind: LearnedFactKind = .fact, status: LearningStatus = .confirmed, confirmedDaysAgo: Double = 10,
        now: Date, scope: LearningScope = .general, replacedBy: UUID? = nil
    ) throws -> LearnedFact {
        let confirmedAt = now.addingTimeInterval(-confirmedDaysAgo * day)
        let expiresAt = status == .confirmed ? kind.expiryDays.map { confirmedAt.addingTimeInterval(Double($0) * day) } : nil
        return try LearnedFact(
            id: UUID(), kind: kind, value: value, scope: scope, confidence: 70,
            provenance: try LearningProvenance(proposer: .rule, reason: "test", episodeDates: [confirmedAt]),
            sourceEpisodeIDs: [UUID().uuidString], status: status, createdAt: confirmedAt, updatedAt: confirmedAt,
            expiresAt: expiresAt, confirmedAt: status == .confirmed ? confirmedAt : nil, replacedBy: replacedBy)
    }

    private func render(_ facts: [LearnedFact], now: Date) -> String {
        let context = LearningContextAssembler.assemble(
            facts: facts, procedures: [], connectionsOn: [], connectionsPaused: false, now: now, budget: LearningPrompt.voiceBudget)
        return LearningPrompt.render(context, shared: true, timeZone: utc)
    }

    private func yearMonthDay(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = utc
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private func occurrences(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    // MARK: Retired facts

    func testARetiredFactIsNeverSentEvenWhenItWasReplaced() throws {
        let berlin = try fact("I live in Berlin now", now: t0)
        let warsaw = try fact("I live in Warsaw now", status: .retired, now: t0, replacedBy: berlin.id)
        let wrong = try fact("I like tea", status: .retired, now: t0)
        let context = LearningContextAssembler.assemble(
            facts: [warsaw, berlin, wrong], procedures: [], connectionsOn: [], connectionsPaused: false, now: t0)
        XCTAssertEqual(context.facts.map(\.id), [berlin.id])
        XCTAssertNil(context.reviewDue, "a retired fact is never due for review either")
        let text = render([warsaw, berlin, wrong], now: t0)
        XCTAssertTrue(text.contains("Berlin"))
        XCTAssertFalse(text.contains("Warsaw"))
        XCTAssertFalse(text.contains("tea"))
    }

    func testOnlyARetiredFactMayCarryALinkToItsReplacement() throws {
        XCTAssertThrowsError(try fact("I live in Warsaw now", status: .confirmed, now: t0, replacedBy: UUID())) {
            XCTAssertEqual($0 as? LearningValidationError, .statusMismatch)
        }
        let retired = try fact("I live in Warsaw now", status: .retired, now: t0, replacedBy: UUID())
        XCTAssertThrowsError(try retired.changing(replacedBy: .some(retired.id), at: t0), "never replaced by itself")
    }

    // MARK: Past the review date

    func testAFactPastItsReviewDateIsNotSentAsTrue() throws {
        // A person fact has no expiry; it is reviewed a year after it was confirmed.
        let old = try fact("Marta is my sister", kind: .person, confirmedDaysAgo: 400, now: t0)
        let fresh = try fact("I work at Acme", confirmedDaysAgo: 20, now: t0)
        let context = LearningContextAssembler.assemble(
            facts: [fresh, old], procedures: [], connectionsOn: [], connectionsPaused: false, now: t0)
        XCTAssertEqual(context.facts.map(\.id), [fresh.id], "only the fresh one is used as true")
        XCTAssertEqual(context.reviewDue?.id, old.id)
        let text = render([fresh, old], now: t0)
        let confirmedBlock = text.components(separatedBy: "\n").filter { $0.hasPrefix("- ") }
        XCTAssertEqual(confirmedBlock.count, 1)
        XCTAssertFalse(confirmedBlock.joined().contains("Marta"), "the due fact is not in the list of things the user confirmed")
    }

    func testAnExpiredPreferenceIsDueAndNotSentAsTrue() throws {
        let preference = try fact("I like reminders at 9:00", kind: .preference, confirmedDaysAgo: 366, now: t0)
        XCTAssertTrue(preference.isExpired(at: t0))
        let context = LearningContextAssembler.assemble(
            facts: [preference], procedures: [], connectionsOn: [], connectionsPaused: false, now: t0)
        XCTAssertEqual(context.facts, [])
        XCTAssertEqual(context.reviewDue?.id, preference.id)
    }

    // MARK: The "still true?" line

    func testTheStillTrueLineAppearsOnlyWhenAFactIsDue() throws {
        let fresh = try fact("I work at Acme", confirmedDaysAgo: 20, now: t0)
        let none = render([fresh], now: t0)
        XCTAssertFalse(none.contains("Due for a check"))
        XCTAssertFalse(none.contains("still true"))
        XCTAssertEqual(render([], now: t0), LearningPrompt.empty)
    }

    func testTheStillTrueLineAppearsOnceEvenWithSeveralFactsDue() throws {
        let due = try (1...4).map { try fact("Fact number \($0) about me", confirmedDaysAgo: 366 + Double($0), now: t0) }
        let text = render(due, now: t0)
        XCTAssertEqual(occurrences(of: "Due for a check", in: text), 1)
        XCTAssertEqual(occurrences(of: "whether it is still true", in: text), 1)
        // The one due longest goes; the others wait for another conversation (or for Settings).
        XCTAssertTrue(text.contains("Fact number 4 about me"))
        for n in 1...3 { XCTAssertFalse(text.contains("Fact number \(n) about me")) }
    }

    func testTheStillTrueLineAsksLightlyAndClaimsNoUpdate() throws {
        let due = try fact("Marta is my sister", kind: .person, confirmedDaysAgo: 400, now: t0)
        let text = render([due], now: t0)
        XCTAssertTrue(text.contains("not used as true now"))
        XCTAssertTrue(text.contains("ask once"))
        XCTAssertTrue(text.contains("never press"))
        XCTAssertTrue(text.contains("don't say it was updated"), "the conversation can't record the answer (DOD-02)")
        XCTAssertTrue(text.contains("(person, \(yearMonthDay(t0.addingTimeInterval(-400 * day))))"))
    }

    func testAnOutOfScopeFactIsNeverDue() throws {
        let scoped = try fact("I keep the gym list in Reminders", confirmedDaysAgo: 400, now: t0, scope: .connection(.reminders))
        let off = LearningContextAssembler.assemble(
            facts: [scoped], procedures: [], connectionsOn: [], connectionsPaused: false, now: t0)
        XCTAssertNil(off.reviewDue)
        let on = LearningContextAssembler.assemble(
            facts: [scoped], procedures: [], connectionsOn: [.reminders], connectionsPaused: false, now: t0)
        XCTAssertEqual(on.reviewDue?.id, scoped.id)
        let paused = LearningContextAssembler.assemble(
            facts: [scoped], procedures: [], connectionsOn: [.reminders], connectionsPaused: true, now: t0)
        XCTAssertNil(paused.reviewDue)
    }

    func testNotSharedStillSendsNothing() throws {
        let due = try fact("Marta is my sister", kind: .person, confirmedDaysAgo: 400, now: t0)
        let context = LearningContextAssembler.assemble(
            facts: [due], procedures: [], connectionsOn: [], connectionsPaused: false, now: t0)
        XCTAssertEqual(LearningPrompt.render(context, shared: false), LearningPrompt.notShared)
    }
}
