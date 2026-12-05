import DoddyCore
import XCTest

/// Morning check-in (ADR-220): when it rings, what it says, and what the agent is given.
final class MorningCheckInTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Warsaw")!
        return calendar
    }

    private func date(_ hour: Int, _ minute: Int = 0, day: Int = 9) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour, minute: minute))!
    }

    /// Owner, 5 Dec 2026: "on by default" (decision 2026-12-05-morning-check-in-on-with-counts).
    func testOnByDefaultAtEightOnWeekdaysAndOffStaysOff() {
        let defaults = UserDefaults(suiteName: "MorningCheckInTests-\(UUID().uuidString)")!
        XCTAssertEqual(MorningCheckInSettings.stored(defaults), MorningCheckInSettings(isOn: true, hour: 8, minute: 0, weekdaysOnly: true))
        XCTAssertEqual(MorningCheckInSettings.default, QuickStart.morning, "the same as Quick start's suggestion")
        MorningCheckInSettings(isOn: false, hour: 7, minute: 15).store(defaults)
        XCTAssertEqual(MorningCheckInSettings.stored(defaults), MorningCheckInSettings(isOn: false, hour: 7, minute: 15, weekdaysOnly: false),
                       "a person who turned it off keeps it off; every stored choice wins")
        MorningCheckInSettings(isOn: true, hour: 25, minute: -3, weekdaysOnly: true).store(defaults)
        XCTAssertEqual(MorningCheckInSettings.stored(defaults), MorningCheckInSettings(isOn: true, hour: 23, minute: 0, weekdaysOnly: true))
        XCTAssertTrue(MorningCheckIn.requests(MorningCheckInSettings(isOn: false), after: date(6), calendar: calendar).isEmpty)
    }

    func testTheNextFiveMorningsEachWithItsOwnDate() {
        // Friday 9 October 2026, 07:00: today's 07:30 is still ahead.
        let daily = MorningCheckIn.requests(MorningCheckInSettings(isOn: true, hour: 7, minute: 30), after: date(7), calendar: calendar)
        XCTAssertEqual(daily.map(\.id), ["09", "10", "11", "12", "13"].map { "doddy.morning-checkin.2026-10-\($0)" })
        XCTAssertEqual(daily[0].fireAt, date(7, 30))
        XCTAssertEqual([daily[0].components.hour, daily[0].components.minute], [7, 30])
        XCTAssertTrue(daily.allSatisfy { MorningCheckIn.isCheckIn(notificationID: $0.id) })
        // At 09:00 today's morning has passed; weekdays only skips Saturday and Sunday.
        let weekdays = MorningCheckIn.requests(MorningCheckInSettings(isOn: true, hour: 8, weekdaysOnly: true), after: date(9), calendar: calendar)
        XCTAssertEqual(weekdays.map(\.id), ["12", "13", "14", "15", "16"].map { "doddy.morning-checkin.2026-10-\($0)" })
        XCTAssertEqual(weekdays.count, MorningCheckIn.daysAhead)
        XCTAssertLessThanOrEqual(MorningCheckIn.daysAhead, 5, "within what NotificationBudget.reserved keeps for the check-in")
        // Quiet hours still move a time inside them (ADR-651).
        let early = MorningCheckIn.requests(MorningCheckInSettings(isOn: true, hour: 5, minute: 0), after: date(4), calendar: calendar)
        XCTAssertEqual(early[0].fireAt, date(7))
    }

    /// Owner, 5 Dec 2026: "yes show counts". Numbers only; nothing waiting, or no counts, is the plain question.
    func testTheNotificationSaysHowManyNeverWhat() {
        XCTAssertEqual(MorningCheckIn.body(.english), "A quick look at your day?")
        XCTAssertEqual(MorningCheckIn.body(.polish), "Szybki rzut oka na Twój dzień?")
        XCTAssertEqual(MorningCheckIn.body(.polish, counts: .init(reminders: 0, lists: 0)), "Szybki rzut oka na Twój dzień?")
        XCTAssertEqual(MorningCheckIn.body(.english, counts: .init(reminders: 3, lists: 2)), "Today: 3 reminders, 2 lists. A quick look?")
        XCTAssertEqual(MorningCheckIn.body(.english, counts: .init(reminders: 1, lists: 0)), "Today: 1 reminder. A quick look?")
        XCTAssertEqual(MorningCheckIn.body(.polish, counts: .init(reminders: 3, lists: 2)), "Na dziś: 3 przypomnienia, 2 listy. Szybki rzut oka?")
        XCTAssertEqual(MorningCheckIn.body(.polish, counts: .init(reminders: 1, lists: 1)), "Na dziś: 1 przypomnienie, 1 lista. Szybki rzut oka?")
        XCTAssertEqual(MorningCheckIn.body(.polish, counts: .init(reminders: 5, lists: 0)), "Na dziś: 5 przypomnień. Szybki rzut oka?")
        XCTAssertEqual(MorningCheckIn.body(.polish, counts: .init(reminders: 0, lists: 12)), "Na dziś: 12 list. Szybki rzut oka?")
        XCTAssertEqual(MorningCheckIn.body(.polish, counts: .init(reminders: 22, lists: 24)), "Na dziś: 22 przypomnienia, 24 listy. Szybki rzut oka?")
        XCTAssertFalse(MorningCheckIn.isCheckIn(notificationID: "doddy.note-reminder.x"))
    }

    func testCountsAreTheDaysRemindersAfterTheCheckInAndOpenListsUncapped() throws {
        let now = date(8)
        let notes = try (0..<8).map { try MemoryRecord(id: UUID(), rawText: "Note \($0)", source: .explicitText, category: .other, capturedAt: now) }
        var reminders = notes.map { MemoryReminder(id: UUID(), memoryID: $0.id, fireAt: date(10), timeZoneID: "Europe/Warsaw", createdAt: now) }
        reminders.append(MemoryReminder(id: UUID(), memoryID: notes[0].id, fireAt: date(7), timeZoneID: "Europe/Warsaw", createdAt: now))
        reminders.append(MemoryReminder(id: UUID(), memoryID: notes[0].id, fireAt: date(9, day: 10), timeZoneID: "Europe/Warsaw", createdAt: now))
        reminders.append(MemoryReminder(id: UUID(), memoryID: UUID(), fireAt: date(11), timeZoneID: "Europe/Warsaw", createdAt: now))
        let record = try MemoryRecord(id: UUID(), rawText: "Shopping", source: .explicitVoice, category: .list, capturedAt: now)
        let open = DoddyList(record: record, items: [ListItem(id: UUID(), listID: record.id, text: "eggs", source: .voice, addedAt: now, doneAt: nil, position: 0)])
        let doneRecord = try MemoryRecord(id: UUID(), rawText: "Packing", source: .explicitVoice, category: .list, capturedAt: now)
        let done = DoddyList(record: doneRecord, items: [ListItem(id: UUID(), listID: doneRecord.id, text: "socks", source: .voice, addedAt: now, doneAt: now, position: 0)])
        let counts = MorningBriefing.counts(at: now, memories: notes, lists: [open, done], reminders: reminders, calendar: calendar)
        XCTAssertEqual(counts, .init(reminders: 8, lists: 1),
                       "all 8 later today (the screen shows 6); not 07:00, not tomorrow, not a reminder whose note is gone; only lists with things left")
    }

    func testTodayEndsAtMidnightOnClockChangeDays() throws {
        let note = try MemoryRecord(id: UUID(), rawText: "Late call", source: .explicitText, category: .other, capturedAt: date(8))
        func briefing(now: Date, fireAt: Date) -> MorningBriefing {
            let reminder = MemoryReminder(id: UUID(), memoryID: note.id, fireAt: fireAt, timeZoneID: "Europe/Warsaw", createdAt: now)
            return MorningBriefing.make(now: now, memories: [note], lists: [], reminders: [reminder], privateNotes: PrivateNotes(), calendar: calendar)
        }
        func at(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
        }
        // 25 October 2026 has 25 hours in Warsaw: 23:30 is still today.
        XCTAssertEqual(briefing(now: at(10, 25, 8), fireAt: at(10, 25, 23, 30)).reminders.count, 1)
        // 29 March 2026 has 23 hours: 00:30 the next day is not today.
        XCTAssertEqual(briefing(now: at(3, 29, 8), fireAt: at(3, 30, 0, 30)).reminders.count, 0)
    }

    func testBriefingHasTodaysRemindersAndOpenListsOnly() throws {
        let now = date(8)
        let dentist = try MemoryRecord(id: UUID(), rawText: "Dentist at Mokotów", source: .explicitText, category: .other, capturedAt: now)
        let bins = try MemoryRecord(id: UUID(), rawText: "Put the bins out", source: .explicitText, category: .other, capturedAt: now)
        let later = try MemoryRecord(id: UUID(), rawText: "Renew passport", source: .explicitText, category: .other, capturedAt: now)
        let reminders = [
            MemoryReminder(id: UUID(), memoryID: bins.id, fireAt: date(19), timeZoneID: "Europe/Warsaw", createdAt: now),
            MemoryReminder(id: UUID(), memoryID: dentist.id, fireAt: date(9, 30), timeZoneID: "Europe/Warsaw", createdAt: now),
            MemoryReminder(id: UUID(), memoryID: later.id, fireAt: date(9, day: 10), timeZoneID: "Europe/Warsaw", createdAt: now),
            MemoryReminder(id: UUID(), memoryID: bins.id, fireAt: date(7), timeZoneID: "Europe/Warsaw", createdAt: now),
        ]
        let shoppingRecord = try MemoryRecord(id: UUID(), rawText: "Shopping", source: .explicitVoice, category: .list, capturedAt: now)
        let doneRecord = try MemoryRecord(id: UUID(), rawText: "Packing", source: .explicitVoice, category: .list, capturedAt: now)
        let shopping = DoddyList(record: shoppingRecord, items: [
            ListItem(id: UUID(), listID: shoppingRecord.id, text: "eggs", source: .voice, addedAt: now, doneAt: nil, position: 0),
            ListItem(id: UUID(), listID: shoppingRecord.id, text: "milk", source: .voice, addedAt: now, doneAt: nil, position: 1),
        ])
        let packing = DoddyList(record: doneRecord, items: [
            ListItem(id: UUID(), listID: doneRecord.id, text: "socks", source: .voice, addedAt: now, doneAt: now, position: 0),
        ])

        let briefing = MorningBriefing.make(
            now: now, memories: [dentist, bins, later], lists: [packing, shopping], reminders: reminders, privateNotes: PrivateNotes(),
            calendar: calendar)
        XCTAssertEqual(briefing.reminders.map(\.text), ["Dentist at Mokotów", "Put the bins out"], "today, ahead, in time order")
        XCTAssertEqual(briefing.lists.map(\.name), ["Shopping"], "only lists with something left")
        XCTAssertEqual(briefing.lists.first?.openCount, 2)

        let text = MorningCheckInPrompt.render(briefing, timeZone: calendar.timeZone)
        XCTAssertTrue(text.contains("Friday 9 October"))
        XCTAssertTrue(text.contains("09:30 Dentist at Mokotów; 19:00 Put the bins out."))
        XCTAssertTrue(text.contains("Shopping (2)"))
        XCTAssertFalse(text.contains("passport"))
        XCTAssertEqual(MorningCheckInPrompt.render(nil), "none")

        let empty = MorningBriefing.make(now: now, memories: [], lists: [], reminders: [], privateNotes: PrivateNotes(), calendar: calendar)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertTrue(MorningCheckInPrompt.render(empty).contains("Doddy reminders today: none."))
    }

    /// ADR-722: the check-in used to be built from every note, so the words of a Private note with a reminder today
    /// went to the voice agent. Now they never enter the briefing, and the prompt leaves the reminder out altogether.
    func testAPrivateNotesWordsNeverReachTheBriefingOrThePrompt() throws {
        let now = date(8)
        // Fixed ids, not `UUID()`: a random id's hex digits can spell "4417", and then the checks below fail for no
        // real reason. These hold only zeros and a counter, so the private words can only come from the note.
        func id(_ n: Int) -> UUID { UUID(uuidString: "00000000-0000-4000-8000-00000000000\(n)")! }
        let secret = try MemoryRecord(id: id(1), rawText: "Bank PIN 4417 for the safe", source: .explicitText, category: .other, capturedAt: now)
        let plain = try MemoryRecord(id: id(2), rawText: "Dentist at Mokotów", source: .explicitText, category: .other, capturedAt: now)
        let reminders = [
            MemoryReminder(id: id(3), memoryID: secret.id, fireAt: date(9), timeZoneID: "Europe/Warsaw", createdAt: now),
            MemoryReminder(id: id(4), memoryID: plain.id, fireAt: date(10), timeZoneID: "Europe/Warsaw", createdAt: now),
        ]
        let briefing = MorningBriefing.make(
            now: now, memories: [secret, plain], lists: [], reminders: reminders,
            privateNotes: PrivateNotes(ids: [secret.id]), calendar: calendar)

        // The screen still lists it, as "Private note": "None set for today" would be untrue.
        XCTAssertEqual(briefing.reminders.map(\.text), [PrivateNotes.hiddenText, "Dentist at Mokotów"])
        XCTAssertEqual(briefing.reminders.map(\.isPrivate), [true, false])
        XCTAssertFalse(String(describing: briefing).contains("4417"), "the words are not in the briefing at all")
        XCTAssertFalse(String(describing: briefing).contains("PIN"))

        let prompt = MorningCheckInPrompt.render(briefing, timeZone: calendar.timeZone)
        XCTAssertFalse(prompt.contains("4417"))
        XCTAssertFalse(prompt.contains("PIN"))
        XCTAssertFalse(prompt.contains(PrivateNotes.hiddenText), "the agent is not even told a private reminder exists")
        XCTAssertTrue(prompt.contains("10:00 Dentist at Mokotów."), "the other reminder is given as before")
        XCTAssertFalse(prompt.contains("09:00"))
    }

    func testOnlyPrivateRemindersTodayReadAsNoneForTheAgentButNotForTheScreen() throws {
        let now = date(8)
        let secret = try MemoryRecord(id: UUID(), rawText: "Call the clinic about the results", source: .explicitText, category: .other, capturedAt: now)
        let reminder = MemoryReminder(id: UUID(), memoryID: secret.id, fireAt: date(15), timeZoneID: "Europe/Warsaw", createdAt: now)
        let briefing = MorningBriefing.make(
            now: now, memories: [secret], lists: [], reminders: [reminder],
            privateNotes: PrivateNotes(ids: [secret.id]), calendar: calendar)
        XCTAssertEqual(briefing.reminders.count, 1)
        XCTAssertFalse(briefing.isEmpty, "the screen has a line to show")
        XCTAssertTrue(MorningCheckInPrompt.render(briefing, timeZone: calendar.timeZone).contains("Doddy reminders today: none."))

        // The same note, not private: its words are in the prompt, so the filter above is what hides it.
        let open = MorningBriefing.make(
            now: now, memories: [secret], lists: [], reminders: [reminder], privateNotes: PrivateNotes(), calendar: calendar)
        XCTAssertTrue(MorningCheckInPrompt.render(open, timeZone: calendar.timeZone).contains("15:00 Call the clinic about the results"))
    }

    func testWhatLeavesThisIPhoneSaysSoOnlyWhenOn() {
        func voiceRow(_ on: Bool) -> String {
            let state = DataFlowState(
                rememberConversations: false, shareProfileWithVoice: false, tokenServerSet: false, connectionsOn: [],
                pauseAll: false, doddyServerSet: false, askDoddyOn: false, askDoddyUsesNotes: false, morningCheckInOn: on)
            return DataFlow.rows(state).first { $0.id == "elevenlabs" }?.what ?? ""
        }
        XCTAssertTrue(voiceRow(true).contains("morning check-in"))
        XCTAssertFalse(voiceRow(false).contains("morning check-in"))
    }
}
