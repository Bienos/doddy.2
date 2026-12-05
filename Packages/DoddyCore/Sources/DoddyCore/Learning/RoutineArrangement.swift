import Foundation

// Routines become offers (DOD-07, DOD-08, DOD-09, DOD-10; docs/architecture/LEARNING_LOOP.md §14).
//
// A saved routine done on three separate days in 30 may be offered on a schedule. Accepting it is a standing
// arrangement with a scope (which routine, its version, its tools, its fixed and asked parameters), a schedule, an
// expiry (30 days unless the person picks another, never more than 90) and one-tap revoke. What it allows is a
// reminder at the chosen times, nothing more: it is NOT an approval. The rules (`doddy_rules.yaml`, DOD-07) give a
// standing approval only where the owner decided one (morning calls); every step of a routine is a change that needs
// its card with the exact payload and the person's own yes, so at the scheduled time Doddy only reminds, and runs no
// step on its own. A routine's steps hold no look-ups (`LEARNING_LOOP.md` §4.2), so nothing could run unattended anyway.

public enum RoutineArrangementError: Error, Equatable, Sendable {
    case invalidSchedule
    case invalidScope
    case invalidDays(Int)
    /// The row's timestamps don't fit its status.
    case statusMismatch
    /// Only an offer can be accepted or declined.
    case notOffered(UUID)
    /// Only an accepted, unexpired arrangement can be revoked or run.
    case notActive(UUID)
    /// The routine was changed, taken off or deleted since the offer: the offer is not accepted.
    case routineChanged(UUID)
}

/// When the reminders come: some days of the week at one time, in the iPhone's own zone. The time stays outside the
/// default quiet hours (21:00–08:00, `doddy_rules.yaml` `quiet_hours_default`).
public struct RoutineSchedule: Codable, Equatable, Sendable {
    /// Minutes after midnight.
    public static let earliestMinute = 8 * 60
    public static let latestMinute = 20 * 60 + 45

    /// `Calendar` weekdays, 1 = Sunday … 7 = Saturday, sorted, each once.
    public let weekdays: [Int]
    public let hour: Int
    public let minute: Int

    public init(weekdays: [Int], hour: Int, minute: Int) throws(RoutineArrangementError) {
        let days = Array(Set(weekdays)).sorted()
        guard !days.isEmpty, days.allSatisfy((1...7).contains), (0...23).contains(hour), (0...59).contains(minute) else {
            throw .invalidSchedule
        }
        let at = hour * 60 + minute
        guard at >= Self.earliestMinute, at <= Self.latestMinute else { throw .invalidSchedule }
        self.weekdays = days
        self.hour = hour
        self.minute = minute
    }

    private enum CodingKeys: String, CodingKey { case weekdays, hour, minute }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            weekdays: try container.decode([Int].self, forKey: .weekdays), hour: try container.decode(Int.self, forKey: .hour),
            minute: try container.decode(Int.self, forKey: .minute))
    }

    /// The times after `after` and before `before`, oldest first, at most `limit`. Looks at most 92 days ahead.
    public func fires(after: Date, before: Date, limit: Int, calendar: Calendar = .current) -> [Date] {
        guard limit > 0, before > after else { return [] }
        var result: [Date] = []
        let start = calendar.startOfDay(for: after)
        for offset in 0...92 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: start) else { continue }
            guard weekdays.contains(calendar.component(.weekday, from: day)),
                  let fire = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)
            else { continue }
            if fire >= before { break }
            if fire > after { result.append(fire) }
            if result.count == limit { break }
        }
        return result
    }

    /// Made from the evidence: the weekdays it was done on, at the middle time it started, rounded down to the quarter
    /// hour and kept between 08:00 and 20:45.
    public static func suggested(from times: [Date], calendar: Calendar = .current) -> RoutineSchedule? {
        guard !times.isEmpty else { return nil }
        let weekdays = times.map { calendar.component(.weekday, from: $0) }
        let minutes = times.map { calendar.component(.hour, from: $0) * 60 + calendar.component(.minute, from: $0) }.sorted()
        let middle = minutes[minutes.count / 2] / 15 * 15
        let clamped = min(max(middle, earliestMinute), latestMinute)
        return try? RoutineSchedule(weekdays: weekdays, hour: clamped / 60, minute: clamped % 60)
    }
}

/// One step of the scope: the tool, the parameters that must be exactly these values, and the ones asked each run.
public struct RoutineScopeStep: Codable, Equatable, Sendable {
    public let number: Int
    public let tool: String
    public let fixed: [String: String]
    public let asked: [String]

    public init(number: Int, tool: String, fixed: [String: String], asked: [String]) throws(RoutineArrangementError) {
        guard number >= 1, PlanTool.allowed.contains(tool), Set(fixed.keys).isDisjoint(with: asked) else { throw .invalidScope }
        self.number = number
        self.tool = tool
        self.fixed = fixed
        self.asked = asked
    }

    private enum CodingKeys: String, CodingKey { case number, tool, fixed, asked }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            number: try container.decode(Int.self, forKey: .number), tool: try container.decode(String.self, forKey: .tool),
            fixed: try container.decode([String: String].self, forKey: .fixed), asked: try container.decode([String].self, forKey: .asked))
    }
}

/// What the arrangement covers: one routine at one version, its steps in order.
public struct RoutineScope: Codable, Equatable, Sendable {
    public let procedureID: UUID
    public let procedureVersion: Int
    public let steps: [RoutineScopeStep]

    public init(procedureID: UUID, procedureVersion: Int, steps: [RoutineScopeStep]) throws(RoutineArrangementError) {
        guard procedureVersion >= 1, !steps.isEmpty, steps.count <= Procedure.maxSteps,
              steps.map(\.number) == Array(1...steps.count)
        else { throw .invalidScope }
        self.procedureID = procedureID
        self.procedureVersion = procedureVersion
        self.steps = steps
    }

    public init(procedure: Procedure) throws(RoutineArrangementError) {
        var steps: [RoutineScopeStep] = []
        for step in procedure.steps {
            steps.append(try RoutineScopeStep(number: step.number, tool: step.toolName, fixed: step.fixed, asked: step.asked))
        }
        try self.init(procedureID: procedure.id, procedureVersion: procedure.version, steps: steps)
    }

    private enum CodingKeys: String, CodingKey { case procedureID, procedureVersion, steps }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            procedureID: try container.decode(UUID.self, forKey: .procedureID),
            procedureVersion: try container.decode(Int.self, forKey: .procedureVersion),
            steps: try container.decode([RoutineScopeStep].self, forKey: .steps))
    }

    public var tools: [String] { steps.map(\.tool) }

    /// The routine as it is now is still the one offered: confirmed, same version, same steps.
    public func matches(_ procedure: Procedure) -> Bool {
        procedure.id == procedureID && procedure.status == .confirmed && procedure.version == procedureVersion
            && (try? RoutineScope(procedure: procedure)) == self
    }
}

public enum RoutineArrangementStatus: String, CaseIterable, Codable, Sendable {
    /// Shown on a card, not answered yet.
    case offered
    /// The person said yes: reminders until `expiresAt`, unless revoked.
    case accepted
    /// "No thanks", or not answered within `RoutineOfferRules.unansweredOfferDays`.
    case declined
    /// Stopped by the person. Never comes back; a new offer is a new row, after the cool-off.
    case revoked
}

/// One step of a plan about to run, as the arrangement's scope sees it.
public struct RoutineRunStep: Equatable, Sendable {
    public let tool: String
    public let arguments: [String: String]

    public init(tool: String, arguments: [String: String] = [:]) {
        self.tool = tool
        self.arguments = arguments
    }
}

public enum RoutineScopeCheck: Equatable, Sendable {
    case inScope
    case voided(Reason)

    public enum Reason: Equatable, Sendable {
        case notAccepted
        case expired
        case revoked
        case stepsDiffer
        case fixedValueChanged(step: Int, parameter: String)
        case parameterOutsideScope(step: Int, parameter: String)
    }
}

/// A routine offered on a schedule, and the person's answer (see the top of this file).
public struct RoutineArrangement: Identifiable, Equatable, Sendable {
    public static let defaultDays = 30
    public static let maxDays = 90
    /// How many reminders are put on the iPhone ahead of time. Each is dated, so with Doddy never opened again the
    /// reminders stop after these, and never pass the expiry.
    public static let remindersAhead = 7

    public let id: UUID
    public let scope: RoutineScope
    public let schedule: RoutineSchedule
    public let status: RoutineArrangementStatus
    public let createdAt: Date
    public let answeredAt: Date?
    public let expiresAt: Date?
    public let revokedAt: Date?
    /// The last time a plan in scope ran while it was active.
    public let lastRunAt: Date?

    public init(
        id: UUID = UUID(), scope: RoutineScope, schedule: RoutineSchedule, status: RoutineArrangementStatus, createdAt: Date,
        answeredAt: Date? = nil, expiresAt: Date? = nil, revokedAt: Date? = nil, lastRunAt: Date? = nil
    ) throws(RoutineArrangementError) {
        let created = LearningJSON.truncatedToMilliseconds(createdAt)
        let answered = answeredAt.map(LearningJSON.truncatedToMilliseconds)
        let expires = expiresAt.map(LearningJSON.truncatedToMilliseconds)
        let revoked = revokedAt.map(LearningJSON.truncatedToMilliseconds)
        switch status {
        case .offered:
            guard answered == nil, expires == nil, revoked == nil, lastRunAt == nil else { throw .statusMismatch }
        case .declined:
            guard answered != nil, expires == nil, revoked == nil, lastRunAt == nil else { throw .statusMismatch }
        case .accepted:
            guard answered != nil, expires != nil, revoked == nil else { throw .statusMismatch }
        case .revoked:
            guard answered != nil, expires != nil, revoked != nil else { throw .statusMismatch }
        }
        if let answered, answered < created { throw .statusMismatch }
        if let answered, let expires {
            guard expires > answered, expires <= answered.addingTimeInterval(Double(Self.maxDays) * 86_400) else { throw .statusMismatch }
        }
        self.id = id
        self.scope = scope
        self.schedule = schedule
        self.status = status
        self.createdAt = created
        self.answeredAt = answered
        self.expiresAt = expires
        self.revokedAt = revoked
        self.lastRunAt = lastRunAt.map(LearningJSON.truncatedToMilliseconds)
    }

    public var procedureID: UUID { scope.procedureID }

    /// Accepted, not revoked, and before its expiry.
    public func isActive(at now: Date) -> Bool {
        status == .accepted && (expiresAt.map { now < $0 } ?? false)
    }

    /// Active, and the routine is still the one it covers. An edited, retired or deleted routine ends it.
    public func isActive(at now: Date, procedure: Procedure?) -> Bool {
        guard let procedure else { return false }
        return isActive(at: now) && scope.matches(procedure)
    }

    /// The reminder times still to come: none unless active, never at or after the expiry.
    public func upcomingReminders(after now: Date, limit: Int = remindersAhead, calendar: Calendar = .current) -> [Date] {
        guard isActive(at: now), let expiresAt else { return [] }
        return schedule.fires(after: now, before: expiresAt, limit: limit, calendar: calendar)
    }

    /// Whether a plan is this arrangement's routine. Anything else voids it: a different tool or order, a fixed value
    /// that changed, a parameter the routine doesn't have, or an arrangement that isn't active. In scope means only
    /// that: each step still needs its own card and yes (DOD-07).
    public func check(_ steps: [RoutineRunStep], at now: Date) -> RoutineScopeCheck {
        switch status {
        case .revoked: return .voided(.revoked)
        case .offered, .declined: return .voided(.notAccepted)
        case .accepted: break
        }
        guard isActive(at: now) else { return .voided(.expired) }
        guard steps.map(\.tool) == scope.tools else { return .voided(.stepsDiffer) }
        for (step, run) in zip(scope.steps, steps) {
            for (name, value) in step.fixed.sorted(by: { $0.key < $1.key }) where run.arguments[name] != value {
                return .voided(.fixedValueChanged(step: step.number, parameter: name))
            }
            let known = Set(step.fixed.keys).union(step.asked)
            if let extra = run.arguments.keys.sorted().first(where: { !known.contains($0) }) {
                return .voided(.parameterOutsideScope(step: step.number, parameter: extra))
            }
        }
        return .inScope
    }

    // MARK: Answers

    public func accepting(days: Int, at now: Date) throws(RoutineArrangementError) -> RoutineArrangement {
        guard status == .offered else { throw .notOffered(id) }
        guard (1...Self.maxDays).contains(days) else { throw .invalidDays(days) }
        let at = LearningJSON.truncatedToMilliseconds(now)
        return try RoutineArrangement(
            id: id, scope: scope, schedule: schedule, status: .accepted, createdAt: createdAt, answeredAt: at,
            expiresAt: at.addingTimeInterval(Double(days) * 86_400))
    }

    public func declining(at now: Date) throws(RoutineArrangementError) -> RoutineArrangement {
        guard status == .offered else { throw .notOffered(id) }
        return try RoutineArrangement(id: id, scope: scope, schedule: schedule, status: .declined, createdAt: createdAt, answeredAt: now)
    }

    /// One tap: stops it now, even if it already expired (so it shows as stopped).
    public func revoking(at now: Date) throws(RoutineArrangementError) -> RoutineArrangement {
        guard status == .accepted else { throw .notActive(id) }
        return try RoutineArrangement(
            id: id, scope: scope, schedule: schedule, status: .revoked, createdAt: createdAt, answeredAt: answeredAt,
            expiresAt: expiresAt, revokedAt: max(now, answeredAt ?? now), lastRunAt: lastRunAt)
    }

    public func markingRun(at now: Date) throws(RoutineArrangementError) -> RoutineArrangement {
        guard isActive(at: now) else { throw .notActive(id) }
        return try RoutineArrangement(
            id: id, scope: scope, schedule: schedule, status: .accepted, createdAt: createdAt, answeredAt: answeredAt,
            expiresAt: expiresAt, lastRunAt: now)
    }
}

/// When a saved routine may be offered on a schedule. These only ever hold an offer back; nothing here approves a step.
public enum RoutineOfferRules {
    /// The same as the detector: three separate days within 30.
    public static let minDays = ProcedureDetector.minDays
    public static let windowDays = ProcedureDetector.windowDays
    /// After "No thanks" or a revoke, the routine is not offered again for this long.
    public static let coolOffDays = 180
    /// At most one offer per routine in this many days, whatever happened to the last one.
    public static let daysBetweenOffers = 30
    /// An offer left unanswered this long counts as "No thanks" (so it cools off rather than coming back).
    public static let unansweredOfferDays = 7

    public enum NoOffer: Equatable, Sendable {
        case notConfirmed
        /// An offer is waiting, or an arrangement for it is active.
        case alreadyOffered
        case coolingOff
        case tooSoon
        case heldBack(ProcedureDetector.HoldBack)
        case notEnoughDays(Int)
    }

    public enum Decision: Equatable, Sendable {
        case offer(RoutineSchedule)
        case none(NoOffer)
    }

    /// `existing` is every arrangement row (any routine). Checked in order: the routine is saved; no offer waiting
    /// and none active; no "no" in `coolOffDays`; no offer in `daysBetweenOffers`; the detector's declines-and-undos
    /// rules (`ProcedureDetector.holdBack`); and the exact sequence completed on `minDays` separate days in `windowDays`.
    public static func evaluate(
        procedure: Procedure, events: [OutcomeEvent], existing: [RoutineArrangement], now: Date, calendar: Calendar = .current
    ) -> Decision {
        guard procedure.status == .confirmed else { return .none(.notConfirmed) }
        let mine = existing.filter { $0.procedureID == procedure.id }
        if mine.contains(where: { $0.status == .offered || $0.isActive(at: now) }) { return .none(.alreadyOffered) }
        let coolOffStart = now.addingTimeInterval(-Double(coolOffDays) * 86_400)
        let saidNo = mine.contains { row in
            switch row.status {
            case .declined: (row.answeredAt ?? row.createdAt) > coolOffStart
            case .revoked: (row.revokedAt ?? row.createdAt) > coolOffStart
            case .offered, .accepted: false
            }
        }
        if saidNo { return .none(.coolingOff) }
        let lastOfferStart = now.addingTimeInterval(-Double(daysBetweenOffers) * 86_400)
        if mine.contains(where: { $0.createdAt > lastOfferStart }) { return .none(.tooSoon) }
        let tools = procedure.steps.map(\.toolName)
        let since = now.addingTimeInterval(-Double(windowDays) * 86_400)
        if let held = ProcedureDetector.holdBack(tools, tallies: ToolOutcomeCounts.tally(events, since: since, now: now), now: now) {
            return .none(.heldBack(held))
        }
        let days = ProcedureDetector.episodesByDay(events: events, now: now, calendar: calendar)[tools] ?? []
        guard days.count >= minDays, let schedule = RoutineSchedule.suggested(from: days.map(\.at), calendar: calendar) else {
            return .none(.notEnoughDays(days.count))
        }
        return .offer(schedule)
    }
}

/// One reminder for the iPhone to put on its notification schedule. Made here so the rules are tested on Linux; the
/// app only hands them to iOS (a dated `UNCalendarNotificationTrigger`, not repeating).
public struct RoutineReminder: Equatable, Sendable {
    public static let identifierPrefix = "doddy.routine."

    public let identifier: String
    public let arrangementID: UUID
    public let fireAt: Date
    public let title: String
    public let body: String

    public static func isReminder(notificationID: String) -> Bool { notificationID.hasPrefix(identifierPrefix) }
}

public enum RoutineReminderPlan {
    /// Every reminder that should be waiting now. None with learning off or connections paused; none for an
    /// arrangement that isn't active or whose routine changed. Title: the routine's own name. Nothing in it is a
    /// payload: the details are asked in the conversation, where each step shows its card.
    public static func reminders(
        arrangements: [RoutineArrangement], procedures: [Procedure], learningOn: Bool, connectionsPaused: Bool, now: Date,
        language: NotificationLanguage, calendar: Calendar = .current
    ) -> [RoutineReminder] {
        guard learningOn, !connectionsPaused else { return [] }
        let byID = Dictionary(procedures.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return arrangements.flatMap { arrangement -> [RoutineReminder] in
            guard let procedure = byID[arrangement.procedureID], arrangement.isActive(at: now, procedure: procedure) else { return [] }
            return arrangement.upcomingReminders(after: now, calendar: calendar).map { fire in
                RoutineReminder(
                    identifier: RoutineReminder.identifierPrefix + arrangement.id.uuidString + "."
                        + String(Int64((fire.timeIntervalSince1970).rounded(.down))),
                    arrangementID: arrangement.id, fireAt: fire, title: procedure.triggerText, body: body(language))
            }
        }
    }

    public static func body(_ language: NotificationLanguage) -> String {
        switch language {
        case .polish:
            "Pora na tę rutynę. Poproś o nią Doddy'ego: każdy krok najpierw pokaże ci kartę i nic się nie stanie bez twojego „tak”."
        case .english:
            "Time for this routine. Ask Doddy for it: each step shows you its card first, and nothing happens without your yes."
        }
    }
}
