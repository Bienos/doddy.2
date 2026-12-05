@testable import DoddyCore
import Foundation
import XCTest

/// Routines become offers (DOD-07, DOD-08, DOD-09, DOD-10; LEARNING_LOOP.md §14): when a saved routine may be offered
/// on a schedule, what its scope allows, and that an expired, revoked or declined one never reminds or counts.
final class RoutineOfferTests: XCTestCase {
    /// Thursday 9 Oct 2025, 08:53:20 UTC.
    private let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    private let day: TimeInterval = 86_400
    private let tools = [VoiceToolName.addToList, VoiceToolName.createReminder]
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func procedure(
        _ tools: [String]? = nil, status: LearningStatus = .confirmed, version: Int = 1, fixed: [String: String] = [:], id: UUID = UUID()
    ) throws -> Procedure {
        let tools = tools ?? self.tools
        let steps = try tools.enumerated().map { index, tool in
            let asked = ProcedureStepTemplates.asked(for: tool).filter { fixed[$0] == nil }
            return try ProcedureStep(number: index + 1, toolName: tool, fixed: index == 0 ? fixed : [:], asked: asked)
        }
        let start = t0.addingTimeInterval(-40 * day)
        return try Procedure(
            id: id, triggerText: "Thursday shopping", steps: steps, version: version, scope: .general, status: status,
            provenance: try LearningProvenance(proposer: .rule, reason: "repeated_sequence", episodeDates: [start]),
            sourceEpisodeIDs: ["a", "b", "c"], createdAt: start, updatedAt: start,
            confirmedAt: status == .confirmed ? start : nil, lastUsedAt: nil, useCount: 0)
    }

    /// One conversation that completed `tools` in order, `daysAgo` days before t0, starting at `hour`:30 UTC.
    private func episode(daysAgo: Int, hour: Int = 17, tools: [String]? = nil, before reference: Date? = nil) throws -> [OutcomeEvent] {
        let tools = tools ?? self.tools
        let midnight = calendar.startOfDay(for: (reference ?? t0).addingTimeInterval(-Double(daysAgo) * day))
        let base = midnight.addingTimeInterval(Double(hour) * 3_600 + 1_800)
        return try tools.enumerated().map { index, tool in
            try OutcomeEvent(
                requestID: UUID().uuidString, kind: .completed,
                detail: try OutcomeDetail(toolName: tool, sessionID: "s\(daysAgo)-\(hour)"), createdAt: base.addingTimeInterval(Double(index) * 60))
        }
    }

    private func episodes(_ days: [Int], hour: Int = 17) throws -> [OutcomeEvent] {
        try days.flatMap { try episode(daysAgo: $0, hour: hour) }
    }

    private func accepted(_ procedure: Procedure, days: Int = 30, at: Date? = nil) throws -> RoutineArrangement {
        let at = at ?? t0
        let offer = try RoutineArrangement(
            scope: try RoutineScope(procedure: procedure), schedule: try RoutineSchedule(weekdays: [5], hour: 17, minute: 30),
            status: .offered, createdAt: at)
        return try offer.accepting(days: days, at: at)
    }

    // MARK: Threshold: 3 separate days in 30

    func testThreeSeparateDaysInThirtyMakeAnOfferTwoDoNot() throws {
        let routine = try procedure()
        XCTAssertEqual(
            RoutineOfferRules.evaluate(procedure: routine, events: try episodes([7, 14]), existing: [], now: t0, calendar: calendar),
            .none(.notEnoughDays(2)))
        // Two conversations on one day are one day.
        let sameDay = try episodes([7, 14]) + episode(daysAgo: 7, hour: 9)
        XCTAssertEqual(
            RoutineOfferRules.evaluate(procedure: routine, events: sameDay, existing: [], now: t0, calendar: calendar),
            .none(.notEnoughDays(2)))
        // A day 31 days back is outside the window.
        XCTAssertEqual(
            RoutineOfferRules.evaluate(procedure: routine, events: try episodes([7, 14, 31]), existing: [], now: t0, calendar: calendar),
            .none(.notEnoughDays(2)))
        // Three Thursdays at 17:30: offered on Thursdays at 17:30.
        let decision = RoutineOfferRules.evaluate(procedure: routine, events: try episodes([7, 14, 21]), existing: [], now: t0, calendar: calendar)
        XCTAssertEqual(decision, .offer(try RoutineSchedule(weekdays: [5], hour: 17, minute: 30)))
    }

    func testOnlyTheExactSequenceCountsAndOnlyASavedRoutine() throws {
        let reversed = try [7, 14, 21].flatMap { try episode(daysAgo: $0, tools: Array(tools.reversed())) }
        XCTAssertEqual(
            RoutineOfferRules.evaluate(procedure: try procedure(), events: reversed, existing: [], now: t0, calendar: calendar),
            .none(.notEnoughDays(0)))
        XCTAssertEqual(
            RoutineOfferRules.evaluate(
                procedure: try procedure(status: .proposed), events: try episodes([7, 14, 21]), existing: [], now: t0, calendar: calendar),
            .none(.notConfirmed))
    }

    func testADeclinedStepHoldsTheOfferBackLikeTheDetector() throws {
        let no = try OutcomeEvent(
            requestID: "n", kind: .declined, detail: try OutcomeDetail(toolName: VoiceToolName.createReminder, sessionID: "n"),
            createdAt: t0.addingTimeInterval(-1 * day))
        let decision = RoutineOfferRules.evaluate(
            procedure: try procedure(), events: try episodes([7, 14, 21]) + [no], existing: [], now: t0, calendar: calendar)
        XCTAssertEqual(decision, .none(.heldBack(.latestWasNo(tool: VoiceToolName.createReminder))))
    }

    func testSuggestedTimeStaysOutsideQuietHours() throws {
        let late = try [7, 14, 21].map { try episode(daysAgo: $0, hour: 23)[0].createdAt }
        XCTAssertEqual(RoutineSchedule.suggested(from: late, calendar: calendar), try RoutineSchedule(weekdays: [5], hour: 20, minute: 45))
        let early = try [7, 14, 22].map { try episode(daysAgo: $0, hour: 5)[0].createdAt }
        XCTAssertEqual(RoutineSchedule.suggested(from: early, calendar: calendar), try RoutineSchedule(weekdays: [4, 5], hour: 8, minute: 0))
        XCTAssertThrowsError(try RoutineSchedule(weekdays: [5], hour: 22, minute: 0))
        XCTAssertThrowsError(try RoutineSchedule(weekdays: [], hour: 12, minute: 0))
        XCTAssertThrowsError(try RoutineSchedule(weekdays: [8], hour: 12, minute: 0))
    }

    // MARK: Never nag: one offer at a time, a cool-off after a no

    func testOneOfferPerRoutineAndALongCoolOffAfterANo() throws {
        let routine = try procedure()
        let offer = try RoutineArrangement(
            scope: try RoutineScope(procedure: routine), schedule: try RoutineSchedule(weekdays: [5], hour: 17, minute: 30),
            status: .offered, createdAt: t0)
        // The routine done three times in the 30 days before `now`, whenever `now` is.
        func decide(_ existing: [RoutineArrangement], at now: Date) throws -> RoutineOfferRules.Decision {
            let events = try [7, 14, 21].flatMap { try episode(daysAgo: $0, before: now) }
            return RoutineOfferRules.evaluate(procedure: routine, events: events, existing: existing, now: now, calendar: calendar)
        }
        XCTAssertEqual(try decide([offer], at: t0), .none(.alreadyOffered), "an offer waiting is the only one")
        XCTAssertEqual(try decide([try offer.accepting(days: 30, at: t0)], at: t0.addingTimeInterval(10 * day)), .none(.alreadyOffered))

        let declined = try offer.declining(at: t0)
        XCTAssertEqual(try decide([declined], at: t0.addingTimeInterval(100 * day)), .none(.coolingOff))
        XCTAssertEqual(try decide([declined], at: t0.addingTimeInterval(179 * day)), .none(.coolingOff))
        guard case .offer = try decide([declined], at: t0.addingTimeInterval(181 * day)) else {
            return XCTFail("after the cool-off, with the routine still done on three days, it may be offered again")
        }

        let revoked = try offer.accepting(days: 30, at: t0).revoking(at: t0.addingTimeInterval(day))
        XCTAssertEqual(try decide([revoked], at: t0.addingTimeInterval(90 * day)), .none(.coolingOff), "a revoke is a no too")

        // An arrangement that simply ran out is not offered again within 30 days of its offer.
        let expired = try offer.accepting(days: 7, at: t0)
        XCTAssertEqual(try decide([expired], at: t0.addingTimeInterval(20 * day)), .none(.tooSoon))
        // Another routine's rows don't count.
        let other = try procedure(id: UUID())
        let otherOffer = try RoutineArrangement(
            scope: try RoutineScope(procedure: other), schedule: try RoutineSchedule(weekdays: [5], hour: 17, minute: 30),
            status: .offered, createdAt: t0)
        guard case .offer = try decide([otherOffer], at: t0) else { return XCTFail("one offer per routine, not per iPhone") }
    }

    // MARK: Scope: a changed payload is voided

    func testScopeMatchesOnlyTheRoutinesStepsAndFixedValues() throws {
        let routine = try procedure(fixed: ["list": "Shopping"])
        let arrangement = try accepted(routine)
        let now = t0.addingTimeInterval(day)
        let good = [
            RoutineRunStep(tool: VoiceToolName.addToList, arguments: ["list": "Shopping", "items": "milk"]),
            RoutineRunStep(tool: VoiceToolName.createReminder, arguments: ["title": "Pick up", "due": "18:00"]),
        ]
        XCTAssertEqual(arrangement.check(good, at: now), .inScope, "asked values may be anything; fixed ones match")
        XCTAssertEqual(
            arrangement.check([good[0], RoutineRunStep(tool: VoiceToolName.setTimer, arguments: ["minutes": "5"])], at: now),
            .voided(.stepsDiffer))
        XCTAssertEqual(arrangement.check(Array(good.reversed()), at: now), .voided(.stepsDiffer))
        XCTAssertEqual(arrangement.check([good[0]], at: now), .voided(.stepsDiffer))
        XCTAssertEqual(
            arrangement.check([RoutineRunStep(tool: VoiceToolName.addToList, arguments: ["list": "Work", "items": "milk"]), good[1]], at: now),
            .voided(.fixedValueChanged(step: 1, parameter: "list")))
        XCTAssertEqual(
            arrangement.check([RoutineRunStep(tool: VoiceToolName.addToList, arguments: ["items": "milk"]), good[1]], at: now),
            .voided(.fixedValueChanged(step: 1, parameter: "list")), "a missing fixed value is a changed one")
        XCTAssertEqual(
            arrangement.check([good[0], RoutineRunStep(tool: VoiceToolName.createReminder, arguments: ["title": "x", "notes": "y"])], at: now),
            .voided(.parameterOutsideScope(step: 2, parameter: "notes")))
    }

    func testAnEditedOrRetiredRoutineEndsTheArrangement() throws {
        let routine = try procedure()
        let arrangement = try accepted(routine)
        let now = t0.addingTimeInterval(day)
        XCTAssertTrue(arrangement.isActive(at: now, procedure: routine))
        XCTAssertFalse(arrangement.isActive(at: now, procedure: try procedure(version: 2, id: routine.id)), "a new version is not what was offered")
        XCTAssertFalse(arrangement.isActive(at: now, procedure: try procedure(status: .retired, id: routine.id)))
        XCTAssertFalse(arrangement.isActive(at: now, procedure: nil), "a deleted routine")
    }

    // MARK: Expiry and revoke

    func testExpiryDefaultsToThirtyDaysAndNeverPassesNinety() throws {
        let routine = try procedure()
        let offer = try RoutineArrangement(
            scope: try RoutineScope(procedure: routine), schedule: try RoutineSchedule(weekdays: [5], hour: 17, minute: 30),
            status: .offered, createdAt: t0)
        XCTAssertEqual(RoutineArrangement.defaultDays, 30)
        let month = try offer.accepting(days: RoutineArrangement.defaultDays, at: t0)
        XCTAssertEqual(month.expiresAt, t0.addingTimeInterval(30 * day))
        XCTAssertNoThrow(try offer.accepting(days: 90, at: t0))
        XCTAssertThrowsError(try offer.accepting(days: 91, at: t0)) { XCTAssertEqual($0 as? RoutineArrangementError, .invalidDays(91)) }
        XCTAssertThrowsError(try offer.accepting(days: 0, at: t0))
        XCTAssertThrowsError(try month.accepting(days: 30, at: t0), "only an offer can be accepted")
        XCTAssertThrowsError(
            try RoutineArrangement(
                scope: offer.scope, schedule: offer.schedule, status: .accepted, createdAt: t0, answeredAt: t0,
                expiresAt: t0.addingTimeInterval(91 * day)),
            "a row can't carry more than 90 days")
    }

    func testExpiredAndRevokedArrangementsNeverRemindAndNeverCount() throws {
        let routine = try procedure()
        let arrangement = try accepted(routine, days: 30)
        let steps = tools.map { RoutineRunStep(tool: $0) }

        // Active: Thursdays at 17:30, all before the expiry, at most seven ahead.
        let reminders = arrangement.upcomingReminders(after: t0, calendar: calendar)
        XCTAssertEqual(reminders.count, 5, "Thursdays in the 30 days: 9, 16, 23, 30 Oct and 6 Nov")
        XCTAssertEqual(reminders.first, calendar.date(bySettingHour: 17, minute: 30, second: 0, of: t0))
        XCTAssertTrue(reminders.allSatisfy { $0 < arrangement.expiresAt! && calendar.component(.weekday, from: $0) == 5 })
        XCTAssertEqual(try accepted(routine, days: 90).upcomingReminders(after: t0, calendar: calendar).count, RoutineArrangement.remindersAhead)

        // Expired.
        let later = t0.addingTimeInterval(30 * day)
        XCTAssertFalse(arrangement.isActive(at: later))
        XCTAssertEqual(arrangement.upcomingReminders(after: later, calendar: calendar), [])
        XCTAssertEqual(arrangement.check(steps, at: later), .voided(.expired))
        XCTAssertThrowsError(try arrangement.markingRun(at: later))

        // Revoked: at once, whatever the expiry.
        let revoked = try arrangement.revoking(at: t0.addingTimeInterval(day))
        XCTAssertEqual(revoked.status, .revoked)
        XCTAssertFalse(revoked.isActive(at: t0.addingTimeInterval(2 * day)))
        XCTAssertEqual(revoked.upcomingReminders(after: t0.addingTimeInterval(day), calendar: calendar), [])
        XCTAssertEqual(revoked.check(steps, at: t0.addingTimeInterval(2 * day)), .voided(.revoked))
        XCTAssertThrowsError(try revoked.revoking(at: t0), "revoked never comes back")
        XCTAssertThrowsError(try revoked.markingRun(at: t0.addingTimeInterval(2 * day)))

        // A declined offer and one still waiting never remind.
        let offer = try RoutineArrangement(scope: arrangement.scope, schedule: arrangement.schedule, status: .offered, createdAt: t0)
        XCTAssertEqual(offer.upcomingReminders(after: t0, calendar: calendar), [])
        XCTAssertEqual(offer.check(steps, at: t0), .voided(.notAccepted))
        XCTAssertEqual(try offer.declining(at: t0).upcomingReminders(after: t0, calendar: calendar), [])
    }

    func testReminderPlanOnlyForActiveArrangementsWithLearningOn() throws {
        let routine = try procedure()
        let active = try accepted(routine)
        let revoked = try accepted(routine).revoking(at: t0)
        let reminders = RoutineReminderPlan.reminders(
            arrangements: [active, revoked], procedures: [routine], learningOn: true, connectionsPaused: false, now: t0,
            language: .polish, calendar: calendar)
        XCTAssertEqual(Set(reminders.map(\.arrangementID)), [active.id])
        XCTAssertTrue(reminders.allSatisfy { RoutineReminder.isReminder(notificationID: $0.identifier) && $0.title == "Thursday shopping" })
        XCTAssertEqual(Set(reminders.map(\.identifier)).count, reminders.count, "one identifier per reminder")
        XCTAssertTrue(reminders[0].body.contains("„tak”"), "Polish words for a Polish iPhone")
        XCTAssertEqual(RoutineReminderPlan.reminders(
            arrangements: [active], procedures: [routine], learningOn: false, connectionsPaused: false, now: t0, language: .english,
            calendar: calendar), [], "learning off: no reminders")
        XCTAssertEqual(RoutineReminderPlan.reminders(
            arrangements: [active], procedures: [routine], learningOn: true, connectionsPaused: true, now: t0, language: .english,
            calendar: calendar), [], "connections paused: no reminders")
        XCTAssertEqual(RoutineReminderPlan.reminders(
            arrangements: [active], procedures: [], learningOn: true, connectionsPaused: false, now: t0, language: .english,
            calendar: calendar), [], "routine deleted: no reminders")
        XCTAssertFalse(RoutineReminderPlan.body(.english).isEmpty)
    }

    func testScopeAndScheduleRoundTripThroughJSONWithValidation() throws {
        let scope = try RoutineScope(procedure: try procedure(fixed: ["list": "Shopping"]))
        let schedule = try RoutineSchedule(weekdays: [2, 5], hour: 9, minute: 15)
        XCTAssertEqual(try LearningJSON.decoder().decode(RoutineScope.self, from: LearningJSON.encoder().encode(scope)), scope)
        XCTAssertEqual(try LearningJSON.decoder().decode(RoutineSchedule.self, from: LearningJSON.encoder().encode(schedule)), schedule)
        let widened = Data(#"{"weekdays":[5],"hour":23,"minute":0}"#.utf8)
        XCTAssertThrowsError(try LearningJSON.decoder().decode(RoutineSchedule.self, from: widened), "a hand-edited time in quiet hours")
        let foreignTool = Data(#"{"number":1,"tool":"pay_for_page","fixed":{},"asked":[]}"#.utf8)
        XCTAssertThrowsError(try LearningJSON.decoder().decode(RoutineScopeStep.self, from: foreignTool), "a tool outside the plan allowlist")
    }
}
