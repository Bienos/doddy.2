@testable import DoddyCore
import Foundation
import XCTest

/// DOD-09/DOD-10: declines, undos and corrections of a tool's cards are counted per tool on the
/// iPhone, and they hold a routine back instead of nagging (`ProcedureDetector.holdBack`).
final class ProcedureDeclinesTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    private let day: TimeInterval = 86_400
    private let tools = [VoiceToolName.createReminder, VoiceToolName.setTimer]

    private func event(
        _ kind: OutcomeKind, _ tool: String?, daysAgo: Double, correction: CorrectionKind? = nil,
        gap: CapabilityGapCategory? = nil, session: String? = nil
    ) throws -> OutcomeEvent {
        try OutcomeEvent(
            requestID: UUID().uuidString, kind: kind,
            detail: try OutcomeDetail(toolName: tool, gapCategory: gap, correction: correction, sessionID: session),
            createdAt: t0.addingTimeInterval(-daysAgo * day))
    }

    /// One conversation that completed `tools` in order, `daysAgo` days back (an hour before t0's time of day).
    private func episode(_ tools: [String], session: String, daysAgo: Int) throws -> [OutcomeEvent] {
        let base = t0.addingTimeInterval(-Double(daysAgo) * day - 3_600)
        return try tools.enumerated().map { index, tool in
            try OutcomeEvent(
                requestID: UUID().uuidString, kind: .completed, detail: try OutcomeDetail(toolName: tool, sessionID: session),
                createdAt: base.addingTimeInterval(Double(index) * 60))
        }
    }

    private func episodes(_ days: [Int], _ tools: [String]? = nil) throws -> [OutcomeEvent] {
        let tools = tools ?? self.tools
        return try days.flatMap { try episode(tools, session: "\(tools.joined(separator: "-"))-\($0)", daysAgo: $0) }
    }

    private func detect(_ events: [OutcomeEvent], now: Date? = nil) -> [LearningProposal] {
        ProcedureDetector.detect(events: events, knownDigests: [], now: now ?? t0)
    }

    private func holdBack(_ events: [OutcomeEvent], now: Date? = nil) -> ProcedureDetector.HoldBack? {
        let now = now ?? t0
        let since = now.addingTimeInterval(-Double(ProcedureDetector.windowDays) * day)
        return ProcedureDetector.holdBack(tools, tallies: ToolOutcomeCounts.tally(events, since: since, now: now), now: now)
    }

    // MARK: Counts per tool

    func testCountsPerToolFromOutcomeEvents() throws {
        let reminder = VoiceToolName.createReminder
        let events = [
            try event(.completed, reminder, daysAgo: 6),
            try event(.completed, reminder, daysAgo: 1),
            try event(.declined, reminder, daysAgo: 5),
            try event(.corrected, reminder, daysAgo: 4, correction: .undo),
            try event(.corrected, reminder, daysAgo: 3, correction: .changedStep),
            try event(.redone, reminder, daysAgo: 2),
            try event(.cancelled, reminder, daysAgo: 2),
            try event(.declined, reminder, daysAgo: 40),
            try event(.completed, VoiceToolName.setTimer, daysAgo: 1),
            try event(.capabilityGap, nil, daysAgo: 1, gap: .music),
            try event(.corrected, nil, daysAgo: 1, correction: .thatsWrong),
        ]
        let tallies = ToolOutcomeCounts.tally(events, since: t0.addingTimeInterval(-30 * day), now: t0)
        XCTAssertEqual(Set(tallies.keys), [reminder, VoiceToolName.setTimer], "only tool names; gaps and learned items are not tools")
        XCTAssertEqual(tallies[reminder], ToolOutcomeTally(
            toolName: reminder, completed: 2, declined: 1, undone: 1, corrected: 2,
            lastCompletedAt: t0.addingTimeInterval(-1 * day), lastRejectionAt: t0.addingTimeInterval(-2 * day),
            lastUndoneAt: t0.addingTimeInterval(-4 * day)))
        XCTAssertEqual(tallies[reminder]?.rejections, 4, "an unanswered (cancelled) card is not a no; the decline 40 days ago is outside")
        XCTAssertEqual(tallies[VoiceToolName.setTimer]?.completed, 1)
        XCTAssertEqual(tallies[VoiceToolName.setTimer]?.rejections, 0)
        XCTAssertEqual(ToolOutcomeCounts.tally(events, since: t0, now: t0), [:])
    }

    // MARK: The detector

    func testDeclinedStepIsNotProposed() throws {
        let repeated = try episodes([2, 4, 6])
        XCTAssertEqual(detect(repeated).count, 1, "without a no, the routine is proposed")

        // The user said no to the timer card after the last time it ran.
        let declinedLast = try repeated + [event(.declined, VoiceToolName.setTimer, daysAgo: 1)]
        XCTAssertEqual(detect(declinedLast), [])
        XCTAssertEqual(holdBack(declinedLast), .latestWasNo(tool: VoiceToolName.setTimer))

        // Two noes before the three days: three completions are not more than three times two.
        let declinedEarlier = try repeated + [event(.declined, VoiceToolName.setTimer, daysAgo: 10), event(.declined, VoiceToolName.setTimer, daysAgo: 9)]
        XCTAssertEqual(detect(declinedEarlier), [])
        XCTAssertEqual(holdBack(declinedEarlier), .notEnoughYes(tool: VoiceToolName.setTimer))

        // A step changed on the card counts the same way.
        let changed = try repeated + [event(.corrected, VoiceToolName.createReminder, daysAgo: 1, correction: .changedStep)]
        XCTAssertEqual(holdBack(changed), .latestWasNo(tool: VoiceToolName.createReminder))
    }

    func testUndoneStepCoolsOff() throws {
        // Undone five days ago; four days of the routine since then.
        let events = try episodes([0, 1, 2, 3]) + [event(.corrected, VoiceToolName.createReminder, daysAgo: 5, correction: .undo)]
        XCTAssertEqual(detect(events), [])
        XCTAssertEqual(holdBack(events), .undoCoolOff(tool: VoiceToolName.createReminder))
        let stillCooling = t0.addingTimeInterval(8 * day) // the undo is 13 days old
        XCTAssertEqual(holdBack(events, now: stillCooling), .undoCoolOff(tool: VoiceToolName.createReminder))
        let cooled = t0.addingTimeInterval(10 * day) // 15 days old; four completions against one undo
        XCTAssertNil(holdBack(events, now: cooled))
        XCTAssertEqual(detect(events, now: cooled).count, 1)
    }

    func testCompletionsAfterDeclinesEventuallyAllowItAgain() throws {
        let noes = [try event(.declined, VoiceToolName.setTimer, daysAgo: 12), try event(.declined, VoiceToolName.setTimer, daysAgo: 11)]
        XCTAssertEqual(detect(try episodes([0, 2, 5]) + noes), [], "3 completions against 2 noes")
        XCTAssertEqual(detect(try episodes([0, 1, 2, 3, 4, 5]) + noes), [], "6 is not more than 3 × 2")
        let seven = try episodes([0, 1, 2, 3, 4, 5, 6])
        let allowed = detect(seven + noes)
        XCTAssertEqual(allowed.count, 1, "7 completions against 2 noes")

        // The noes changed nothing about the proposal itself: the same newest three days are the evidence.
        XCTAssertEqual(allowed, detect(seven))
    }

    func testDeclinesNeverBringACardForward() throws {
        // Two days of the routine is not enough, with or without noes of any kind.
        let two = try episodes([1, 3])
        let noes = try [
            event(.declined, VoiceToolName.setTimer, daysAgo: 0),
            event(.corrected, VoiceToolName.createReminder, daysAgo: 0, correction: .undo),
            event(.redone, VoiceToolName.createReminder, daysAgo: 0),
            event(.cancelled, VoiceToolName.setTimer, daysAgo: 0),
        ]
        XCTAssertEqual(detect(two), [])
        XCTAssertEqual(detect(two + noes), [])
    }

    func testUnrelatedToolsAndUnansweredCardsAreUnaffected() throws {
        let other = VoiceToolName.addToList
        let otherNoes = try (0..<5).map { try event(.declined, other, daysAgo: Double($0)) }
            + [event(.corrected, other, daysAgo: 1, correction: .undo)]
        let repeated = try episodes([2, 4, 6])
        let found = detect(repeated + otherNoes)
        XCTAssertEqual(found.count, 1, "noes for another tool do not touch this routine")
        XCTAssertEqual(found, detect(repeated))

        // A routine that does include the declined tool is held back, the other one is not.
        let withList = try episodes([2, 4, 6], [VoiceToolName.saveMemory, other])
        let both = detect(repeated + withList + otherNoes)
        guard both.count == 1, case .procedure(let kept) = both[0] else { return XCTFail("expected one routine, got \(both)") }
        XCTAssertEqual(kept.steps.map(\.toolName), tools)

        // Unanswered cards (cancelled) are not a no.
        let unanswered = try (0..<5).map { try event(.cancelled, VoiceToolName.setTimer, daysAgo: Double($0)) }
        XCTAssertEqual(detect(repeated + unanswered).count, 1)
    }
}
