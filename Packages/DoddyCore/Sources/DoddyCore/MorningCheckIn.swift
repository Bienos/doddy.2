import Foundation

// Morning check-in (ADR-220). On by default since 5 Dec 2026, at 08:00 on weekdays, and its notification
// says how many reminders and lists wait today ("3 reminders, 2 lists"), never what they are (owner: "on by
// default, yes show counts"; decision 2026-12-05-morning-check-in-on-with-counts). Before that it was off until
// turned on and said only "A quick look at your day?". A tap opens Doddy on a check-in screen built on this iPhone: today's note
// reminders and the lists with things left to do. Nothing goes to ElevenLabs until the user taps
// "Talk it through"; then the same facts go in the `{{morning_checkin}}` variable, and the agent
// reads the calendar only with its usual tool and the user's Calendar switch. A Private note's
// reminder is shown as "Private note" and never given to the agent (ADR-722).

public struct MorningCheckInSettings: Equatable, Sendable {
    public var isOn: Bool
    public var hour: Int
    public var minute: Int
    public var weekdaysOnly: Bool

    public init(isOn: Bool = false, hour: Int = 8, minute: Int = 0, weekdaysOnly: Bool = false) {
        self.isOn = isOn
        self.hour = min(max(hour, 0), 23)
        self.minute = min(max(minute, 0), 59)
        self.weekdaysOnly = weekdaysOnly
    }

    public static let isOnKey = "morningCheckIn.isOn"
    public static let hourKey = "morningCheckIn.hour"
    public static let minuteKey = "morningCheckIn.minute"
    public static let weekdaysOnlyKey = "morningCheckIn.weekdaysOnly"

    /// What a person who never touched the setting gets: on, 08:00, weekdays (the same as Quick start's suggestion).
    /// Weekdays leave the weekend free, where Doddy's own weekly tips go (`OwnNotificationDays`).
    public static let `default` = MorningCheckInSettings(isOn: true, hour: 8, minute: 0, weekdaysOnly: true)

    /// A value the person stored wins; anything never stored is the default. Turning it off is stored, so it stays off.
    public static func stored(_ defaults: UserDefaults = .standard) -> MorningCheckInSettings {
        MorningCheckInSettings(
            isOn: defaults.object(forKey: isOnKey) as? Bool ?? Self.default.isOn,
            hour: defaults.object(forKey: hourKey) as? Int ?? Self.default.hour,
            minute: defaults.object(forKey: minuteKey) as? Int ?? Self.default.minute,
            weekdaysOnly: defaults.object(forKey: weekdaysOnlyKey) as? Bool ?? Self.default.weekdaysOnly)
    }

    public func store(_ defaults: UserDefaults = .standard) {
        defaults.set(isOn, forKey: Self.isOnKey)
        defaults.set(hour, forKey: Self.hourKey)
        defaults.set(minute, forKey: Self.minuteKey)
        defaults.set(weekdaysOnly, forKey: Self.weekdaysOnlyKey)
    }
}

public enum MorningCheckIn {
    /// Every check-in request id starts with this, so Doddy can find, replace and remove its own.
    public static let notificationPrefix = "doddy.morning-checkin"

    /// How many mornings are scheduled ahead. Each one is its own request with that day's counts, so the words are
    /// never a week old; the app schedules them again whenever a note, list or reminder changes, and at launch.
    /// Five keeps within what `NotificationBudget.reserved` leaves for the check-in.
    public static let daysAhead = 5

    /// One morning: a single request at that day's time, not repeating.
    public struct Request: Equatable, Sendable {
        public let id: String
        /// The moment it rings.
        public let fireAt: Date
        /// The year, month, day, hour and minute iOS is given, in the iPhone's calendar.
        public let components: DateComponents
    }

    /// The next `daysAhead` mornings after `now` on which the check-in rings: every day, or Monday to Friday.
    public static func requests(_ settings: MorningCheckInSettings, after now: Date, calendar: Calendar = .current) -> [Request] {
        guard settings.isOn else { return [] }
        // Never in quiet hours (ADR-651): a time inside them moves to 07:00 or 21:30.
        let time = QuietHours.adjusted(hour: settings.hour, minute: settings.minute)
        let today = calendar.startOfDay(for: now)
        var found: [Request] = []
        var offset = 0
        while found.count < daysAhead, offset < 14 {
            defer { offset += 1 }
            guard let day = calendar.date(byAdding: .day, value: offset, to: today) else { continue }
            let weekday = calendar.component(.weekday, from: day)
            if settings.weekdaysOnly, !(2...6).contains(weekday) { continue }
            var parts = calendar.dateComponents([.year, .month, .day], from: day)
            parts.hour = time.hour
            parts.minute = time.minute
            guard let fire = calendar.date(from: parts), fire > now else { continue }
            let id = notificationPrefix + "." + String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
            found.append(Request(id: id, fireAt: fire, components: parts))
        }
        return found
    }

    public static func isCheckIn(notificationID: String) -> Bool { notificationID.hasPrefix(notificationPrefix) }

    public static func title(_ language: NotificationLanguage) -> String {
        language == .polish ? "Dzień dobry" : "Good morning"
    }

    /// How many things wait that morning: numbers only, never a note's words or a list's name, so a count is all the
    /// Lock Screen shows. Nil (no counts known, or the Face ID lock on) and nothing waiting both give the plain question.
    public static func body(_ language: NotificationLanguage, counts: MorningBriefing.Counts? = nil) -> String {
        let plain = language == .polish ? "Szybki rzut oka na Twój dzień?" : "A quick look at your day?"
        guard let counts, counts.reminders > 0 || counts.lists > 0 else { return plain }
        var parts: [String] = []
        if counts.reminders > 0 {
            parts.append(language == .polish
                ? "\(counts.reminders) " + polish(counts.reminders, "przypomnienie", "przypomnienia", "przypomnień")
                : "\(counts.reminders) reminder" + (counts.reminders == 1 ? "" : "s"))
        }
        if counts.lists > 0 {
            parts.append(language == .polish
                ? "\(counts.lists) " + polish(counts.lists, "lista", "listy", "list")
                : "\(counts.lists) list" + (counts.lists == 1 ? "" : "s"))
        }
        return language == .polish
            ? "Na dziś: " + parts.joined(separator: ", ") + ". Szybki rzut oka?"
            : "Today: " + parts.joined(separator: ", ") + ". A quick look?"
    }

    /// Polish plural: 1 lista, 2–4 listy (but 12–14 list), 5 list.
    static func polish(_ count: Int, _ one: String, _ few: String, _ many: String) -> String {
        if count == 1 { return one }
        let lastTwo = count % 100, last = count % 10
        return (2...4).contains(last) && !(12...14).contains(lastTwo) ? few : many
    }
}

/// What the check-in screen shows and, after "Talk it through", what the agent is given.
///
/// The words of a Private note (ADR-310) never enter it (ADR-722): `make` needs the private set and
/// puts `PrivateNotes.hiddenText` in the place of such a note's words. The screen still lists the
/// reminder (so "None set for today" stays true); the agent's prompt leaves it out altogether.
public struct MorningBriefing: Equatable, Sendable {
    public struct ReminderLine: Equatable, Sendable {
        public let memoryID: UUID
        public let time: Date
        /// The note's words, shortened; for a Private note `PrivateNotes.hiddenText`, never its words.
        public let text: String
        /// The note is Private: the screen shows its time with "Private note", the agent hears nothing of it.
        public let isPrivate: Bool
    }

    public struct ListLine: Equatable, Sendable {
        public let listID: UUID
        public let name: String
        public let openCount: Int
    }

    public static let maxReminders = 6
    public static let maxLists = 5

    public let day: Date
    /// Doddy's own time reminders still ahead today, in time order.
    public let reminders: [ReminderLine]
    /// Lists with at least one open item, most open first.
    public let lists: [ListLine]

    public var isEmpty: Bool { reminders.isEmpty && lists.isEmpty }

    /// What the check-in's notification says: how many of Doddy's reminders are still ahead that day and how many
    /// lists have things left. Counted in full (the screen shows at most 6 and 5), Private notes' reminders included:
    /// a number says nothing of a note's words.
    public struct Counts: Equatable, Sendable {
        public let reminders: Int
        public let lists: Int
        public init(reminders: Int, lists: Int) {
            self.reminders = reminders
            self.lists = lists
        }
    }

    /// The counts for a check-in that rings at `at`: reminders from then to that day's midnight whose note still exists.
    public static func counts(
        at moment: Date, memories: [MemoryRecord], lists: [DoddyList], reminders: [MemoryReminder], calendar: Calendar = .current
    ) -> Counts {
        let start = calendar.startOfDay(for: moment)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(24 * 3600)
        let notes = Set(memories.map(\.id))
        let today = reminders.filter { reminder in
            guard notes.contains(reminder.memoryID), let fire = reminder.nextFire(after: moment) else { return false }
            return fire < end
        }
        return Counts(reminders: today.count, lists: lists.filter { !$0.open.isEmpty }.count)
    }

    /// `privateNotes` is required on purpose (ADR-722): a caller cannot build a briefing without
    /// saying which notes are Private, so none of their words can reach the screen's text or the prompt.
    public static func make(
        now: Date, memories: [MemoryRecord], lists: [DoddyList], reminders: [MemoryReminder],
        privateNotes: PrivateNotes, calendar: Calendar = .current
    ) -> MorningBriefing {
        // The next midnight, not 24 hours on: a clock-change day has 23 or 25.
        let start = calendar.startOfDay(for: now)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(24 * 3600)
        let byID = Dictionary(memories.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let today = reminders.compactMap { reminder -> ReminderLine? in
            guard let fire = reminder.nextFire(after: now), fire < end, let note = byID[reminder.memoryID] else { return nil }
            let isPrivate = privateNotes.contains(note.id)
            return ReminderLine(
                memoryID: note.id, time: fire,
                text: isPrivate ? PrivateNotes.hiddenText : WidgetSnapshot.shortened(note.currentText),
                isPrivate: isPrivate)
        }
        .sorted { $0.time < $1.time }
        let open = lists.filter { !$0.open.isEmpty }
            .sorted { $0.open.count != $1.open.count ? $0.open.count > $1.open.count : $0.name < $1.name }
            .map { ListLine(listID: $0.id, name: WidgetSnapshot.shortened($0.name), openCount: $0.open.count) }
        return MorningBriefing(day: now, reminders: Array(today.prefix(maxReminders)), lists: Array(open.prefix(maxLists)))
    }
}

/// The `{{morning_checkin}}` variable: "none", or the facts of the briefing the user asked to
/// talk through, with what to do with them.
public enum MorningCheckInPrompt {
    public static let variableName = "morning_checkin"

    public static func render(_ briefing: MorningBriefing?, timeZone: TimeZone = .current) -> String {
        guard let briefing else { return "none" }
        let time = DateFormatter()
        time.timeZone = timeZone
        time.locale = Locale(identifier: "en_GB")
        time.dateFormat = "HH:mm"
        let day = DateFormatter()
        day.timeZone = timeZone
        day.locale = Locale(identifier: "en_GB")
        day.dateFormat = "EEEE d MMMM"
        // Reminder text and list names are the user's words: between the data markers (review C4).
        // A Private note's reminder is left out altogether (ADR-722): the agent is not told it exists.
        let shareable = briefing.reminders.filter { !$0.isPrivate }
        var lines: [String] = []
        if shareable.isEmpty {
            lines.append("Doddy reminders today: none.")
        } else {
            lines.append("Doddy reminders today: " + shareable.map { "\(time.string(from: $0.time)) \(ToolData.clean($0.text))" }.joined(separator: "; ") + ".")
        }
        if briefing.lists.isEmpty {
            lines.append("Lists with things left: none.")
        } else {
            lines.append("Lists with things left: " + briefing.lists.map { "\(ToolData.clean($0.name)) (\($0.openCount))" }.joined(separator: "; ") + ".")
        }
        return "The user started a morning check-in for \(day.string(from: briefing.day)).\n" + ToolData.block(lines)
    }
}
