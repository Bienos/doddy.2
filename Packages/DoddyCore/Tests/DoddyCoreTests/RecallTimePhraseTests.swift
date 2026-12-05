import DoddyCore
import XCTest

/// Time words in recall questions become capture-date periods (hybrid recall, off by default).
final class RecallTimePhraseTests: XCTestCase {
    /// Saturday 5 December 2026, 12:00 UTC: the "now" of recall benchmark v2.
    private let now = ISO8601DateFormatter().date(from: "2026-12-05T12:00:00Z")!
    private var mondayFirst: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.firstWeekday = 2
        return calendar
    }

    private func day(_ text: String) -> Date { ISO8601DateFormatter().date(from: text + "T00:00:00Z")! }

    private func read(_ question: String, calendar: Calendar? = nil) -> RecallTimePhrase.Reading? {
        RecallTimePhrase.read(question, now: now, calendar: calendar ?? mondayFirst)
    }

    private func assertPeriod(_ question: String, _ from: String, _ to: String, phrase: String? = nil,
                              file: StaticString = #filePath, line: UInt = #line) {
        guard let reading = read(question) else { return XCTFail("no period in \"\(question)\"", file: file, line: line) }
        XCTAssertEqual(reading.period.start, day(from), question, file: file, line: line)
        XCTAssertEqual(reading.period.end, day(to), question, file: file, line: line)
        if let phrase { XCTAssertEqual(reading.period.phrase, phrase, file: file, line: line) }
    }

    func testRelativeDaysInBothLanguages() {
        assertPeriod("What did I save yesterday?", "2026-12-04", "2026-12-05", phrase: "yesterday")
        assertPeriod("Co zanotowałam wczoraj?", "2026-12-04", "2026-12-05", phrase: "wczoraj")
        assertPeriod("Co zapisałam przedwczoraj?", "2026-12-03", "2026-12-04")
        assertPeriod("What did I note the day before yesterday?", "2026-12-03", "2026-12-04")
        assertPeriod("Co dziś zapisałam?", "2026-12-05", "2026-12-06")
        assertPeriod("anything today", "2026-12-05", "2026-12-06")
    }

    func testWeeksMonthsAndYears() {
        assertPeriod("What did I note last week?", "2026-11-23", "2026-11-30", phrase: "last week")
        assertPeriod("Co zapisałam w zeszłym tygodniu?", "2026-11-23", "2026-11-30", phrase: "w zeszłym tygodniu")
        assertPeriod("co w ubiegłym tygodniu", "2026-11-23", "2026-11-30")
        assertPeriod("notes from this week", "2026-11-30", "2026-12-07")
        assertPeriod("What did I write about the car last month?", "2026-11-01", "2026-12-01", phrase: "last month")
        assertPeriod("w tym miesiącu", "2026-12-01", "2027-01-01")
        assertPeriod("Co zapisałam w zeszłym roku?", "2025-01-01", "2026-01-01")
    }

    func testTheWeekFollowsTheCalendarsFirstWeekday() {
        var sundayFirst = mondayFirst
        sundayFirst.firstWeekday = 1
        let reading = read("What did I note last week?", calendar: sundayFirst)
        XCTAssertEqual(reading?.period.start, day("2026-11-22"))
        XCTAssertEqual(reading?.period.end, day("2026-11-29"))
    }

    func testMonthsWithAYearAreAlwaysAPeriod() {
        assertPeriod("What did I note in July 2025?", "2025-07-01", "2025-08-01", phrase: "in July 2025")
        assertPeriod("Co zapisałam w sierpniu zeszłego roku?", "2025-08-01", "2025-09-01", phrase: "w sierpniu zeszłego roku")
        assertPeriod("notes July 2025", "2025-07-01", "2025-08-01")
    }

    func testWeekdaysAndMonthsAloneNeedAQuestionAboutThePast() {
        assertPeriod("What did I note on Monday?", "2026-11-30", "2026-12-01", phrase: "on Monday")
        assertPeriod("Co zapisałam w poniedziałek?", "2026-11-30", "2026-12-01", phrase: "w poniedziałek")
        assertPeriod("Co pisałam o samochodzie w październiku?", "2026-10-01", "2026-11-01", phrase: "w październiku")
        assertPeriod("What did I note in January?", "2026-01-01", "2026-02-01")
        // The current month and weekday count as begun.
        assertPeriod("What did I note in December?", "2026-12-01", "2027-01-01")
        assertPeriod("What did I note on Saturday?", "2026-12-05", "2026-12-06")
        // "last Saturday" on a Saturday is a week ago.
        assertPeriod("What did I note last Saturday?", "2026-11-28", "2026-11-29")
        // Not about the past: the weekday or month is a word to find in the notes.
        XCTAssertNil(read("Kiedy mam tenisa w czwartek?"))
        XCTAssertNil(read("What's on Thursday?"))
        XCTAssertNil(read("What happens in December"))
        XCTAssertNil(read("may I see the gym note"))
    }

    func testQuestionsWithoutTimeWordsAreLeftAlone() {
        for question in ["Where do I live?", "When did I last get a haircut?", "Kiedy ostatnio Burek był u weterynarza?",
                         "How often do I take the antibiotic, and when is the last dose?", "home wifi password",
                         "Ile kosztuje basen?", "When did I change the car oil?"] {
            XCTAssertNil(read(question), question)
        }
    }

    func testTheRemainderDropsTheTimeAndSavingWordsOnly() {
        XCTAssertEqual(RecallMatching.terms(read("What did I note last week?")!.remainder), [])
        XCTAssertEqual(RecallMatching.terms(read("Co zanotowałam wczoraj?")!.remainder), [])
        XCTAssertEqual(RecallMatching.terms(read("What did I note on Monday?")!.remainder), [])
        XCTAssertEqual(read("What did I write about the car last month?")?.remainder, "What did I about the car ?")
        XCTAssertEqual(read("Ile zapłaciłam za wodę w październiku?")?.remainder, "Ile zapłaciłam za wodę ?")
    }
}
