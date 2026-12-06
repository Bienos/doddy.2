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

    // MARK: More phrases (relative counts, edges of a week or month, earlier this week)

    func testDaysAgoInBothLanguagesWithAndWithoutDiacritics() {
        assertPeriod("Co zapisałam trzy dni temu?", "2026-12-02", "2026-12-03", phrase: "trzy dni temu")
        assertPeriod("co zapisalam trzy dni temu", "2026-12-02", "2026-12-03")
        assertPeriod("Co było pięć dni temu?", "2026-11-30", "2026-12-01", phrase: "pięć dni temu")
        assertPeriod("co bylo piec dni temu", "2026-11-30", "2026-12-01")
        assertPeriod("Co było dwa dni temu?", "2026-12-03", "2026-12-04", phrase: "dwa dni temu")
        assertPeriod("co dodałam dzień temu", "2026-12-04", "2026-12-05")
        assertPeriod("What did I note three days ago?", "2026-12-02", "2026-12-03", phrase: "three days ago")
        assertPeriod("What did I note 3 days ago?", "2026-12-02", "2026-12-03", phrase: "3 days ago")
        assertPeriod("notes from 10 days ago", "2026-11-25", "2026-11-26")
        // "przedwczoraj" and "the day before yesterday", with the article dropped from the remainder too.
        assertPeriod("Co zapisałam przedwczoraj?", "2026-12-03", "2026-12-04", phrase: "przedwczoraj")
        assertPeriod("What did I note the day before yesterday?", "2026-12-03", "2026-12-04", phrase: "the day before yesterday")
        XCTAssertEqual(RecallMatching.terms(read("What did I note the day before yesterday?")!.remainder), [])
    }

    func testAFewDaysAgoIsTwoToSixDaysBack() {
        // 6 days back (Sunday 29 November) to 2 days back (Thursday 3 December), both included.
        for question in ["What did I save a few days ago?", "What did I note a couple of days ago?",
                         "anything several days ago", "few days ago", "Co zapisałam kilka dni temu?",
                         "co zapisalam pare dni temu", "Co zanotowałam parę dni temu?"] {
            assertPeriod(question, "2026-11-29", "2026-12-04")
        }
        XCTAssertEqual(read("What did I save a few days ago?")?.period.phrase, "a few days ago")
        XCTAssertEqual(read("Co zapisałam kilka dni temu?")?.period.phrase, "kilka dni temu")
    }

    func testWeeksMonthsAndYearsAgoAreWholeCalendarUnits() {
        // Weeks start on Monday: two weeks ago is 16–22 November.
        assertPeriod("What did I note two weeks ago?", "2026-11-16", "2026-11-23", phrase: "two weeks ago")
        assertPeriod("Co zapisałam dwa tygodnie temu?", "2026-11-16", "2026-11-23", phrase: "dwa tygodnie temu")
        assertPeriod("co zapisalam dwa tygodnie temu", "2026-11-16", "2026-11-23")
        assertPeriod("trzy tygodnie temu", "2026-11-09", "2026-11-16")
        assertPeriod("pięć tygodni temu", "2026-10-26", "2026-11-02")
        assertPeriod("Co zapisałam tydzień temu?", "2026-11-23", "2026-11-30", phrase: "tydzień temu")
        assertPeriod("What did I note a week ago?", "2026-11-23", "2026-11-30", phrase: "a week ago")
        assertPeriod("a couple of weeks ago", "2026-10-19", "2026-11-23")
        assertPeriod("Co pisałam miesiąc temu?", "2026-11-01", "2026-12-01", phrase: "miesiąc temu")
        assertPeriod("Co pisałam dwa miesiące temu?", "2026-10-01", "2026-11-01")
        assertPeriod("co pisalam piec miesiecy temu", "2026-07-01", "2026-08-01")
        assertPeriod("kilka miesięcy temu", "2026-06-01", "2026-11-01")
        assertPeriod("What did I note two months ago?", "2026-10-01", "2026-11-01")
        assertPeriod("rok temu", "2025-01-01", "2026-01-01")
        assertPeriod("dwa lata temu", "2024-01-01", "2025-01-01")
        assertPeriod("a year ago", "2025-01-01", "2026-01-01")
    }

    func testLastMonthAndLastWeekdayInBothLanguages() {
        assertPeriod("Co zapisałam w zeszłym miesiącu?", "2026-11-01", "2026-12-01", phrase: "w zeszłym miesiącu")
        assertPeriod("co zapisalam w zeszlym miesiacu", "2026-11-01", "2026-12-01")
        assertPeriod("What did I note last month?", "2026-11-01", "2026-12-01")
        // Wednesday 2 December is the latest Wednesday before Saturday 5 December.
        assertPeriod("What did I note last Wednesday?", "2026-12-02", "2026-12-03", phrase: "last Wednesday")
        assertPeriod("Co zapisałam w zeszłą środę?", "2026-12-02", "2026-12-03", phrase: "w zeszłą środę")
        assertPeriod("co zapisalam w zeszla srode", "2026-12-02", "2026-12-03")
        assertPeriod("Co było zeszła środa?", "2026-12-02", "2026-12-03", phrase: "zeszła środa")
        assertPeriod("Co pisałam w ubiegłą środę?", "2026-12-02", "2026-12-03")
        assertPeriod("Co pisałam w zeszłą niedzielę?", "2026-11-29", "2026-11-30")
    }

    func testEarlierThisWeekAndMonth() {
        assertPeriod("What did I note earlier this week?", "2026-11-30", "2026-12-05", phrase: "earlier this week")
        assertPeriod("Co zapisałam wcześniej w tym tygodniu?", "2026-11-30", "2026-12-05", phrase: "wcześniej w tym tygodniu")
        assertPeriod("co zapisalam wczesniej w tym tygodniu", "2026-11-30", "2026-12-05")
        assertPeriod("earlier this month", "2026-12-01", "2026-12-05")
        // On the week's first day there is nothing before today: today alone.
        let monday = ISO8601DateFormatter().date(from: "2026-11-30T09:00:00Z")!
        let reading = RecallTimePhrase.read("What did I note earlier this week?", now: monday, calendar: mondayFirst)
        XCTAssertEqual(reading?.period.start, day("2026-11-30"))
        XCTAssertEqual(reading?.period.end, day("2026-12-01"))
    }

    func testBeginningAndEndOfAWeekOrMonth() {
        // A month's first or last 10 days, a week's first or last 3.
        assertPeriod("Co zapisałam na początku miesiąca?", "2026-12-01", "2026-12-11", phrase: "na początku miesiąca")
        assertPeriod("co zapisalam na poczatku miesiaca", "2026-12-01", "2026-12-11")
        assertPeriod("na początku zeszłego miesiąca", "2026-11-01", "2026-11-11")
        assertPeriod("na początku tego miesiąca", "2026-12-01", "2026-12-11")
        assertPeriod("pod koniec zeszłego miesiąca", "2026-11-21", "2026-12-01")
        // Friday to Sunday of last week.
        assertPeriod("Co zapisałam pod koniec zeszłego tygodnia?", "2026-11-27", "2026-11-30",
                     phrase: "pod koniec zeszłego tygodnia")
        assertPeriod("co zapisalam pod koniec zeszlego tygodnia", "2026-11-27", "2026-11-30")
        assertPeriod("na początku ubiegłego tygodnia", "2026-11-23", "2026-11-26")
        assertPeriod("What did I note at the end of last month?", "2026-11-21", "2026-12-01", phrase: "at the end of last month")
        assertPeriod("notes from the beginning of this month", "2026-12-01", "2026-12-11")
        assertPeriod("start of last week", "2026-11-23", "2026-11-26")
        assertPeriod("What did I note at the end of the week?", "2026-12-04", "2026-12-07")
        assertPeriod("early last week", "2026-11-23", "2026-11-26", phrase: "early last week")
        assertPeriod("late last month", "2026-11-21", "2026-12-01")
    }

    func testDaysFollowTheCalendarsTimeZone() {
        var warsaw = mondayFirst
        warsaw.timeZone = TimeZone(identifier: "Europe/Warsaw")!
        // 2 December in Warsaw starts at 23:00 UTC on 1 December.
        let reading = read("Co zapisałam trzy dni temu?", calendar: warsaw)
        XCTAssertEqual(reading?.period.start, ISO8601DateFormatter().date(from: "2026-12-01T23:00:00Z"))
        XCTAssertEqual(reading?.period.end, ISO8601DateFormatter().date(from: "2026-12-02T23:00:00Z"))
    }

    func testCountsWithoutAgoFutureWordsAndPlansAreNotPeriods() {
        for question in [
            "Zaplanowałam trzy dni urlopu", "trzy dni", "Ile kosztowały dwa tygodnie w Splicie?", "kilka dni urlopu",
            "za trzy dni", "w ciągu dwóch tygodni", "What did I plan for the three days off?", "in two weeks",
            "Co mam w przyszłą środę?", "Co zapisałam o przyszłej środzie?", "co mam w przyszla srode",
            "What did I note about next Wednesday?", "What did I write for the coming Friday?",
            "What did I note about the trip in July next year?",
            // An edge with no "this"/"last" counts only in a question about the past.
            "Co mam zrobić pod koniec tygodnia?", "What should I pay at the end of the month?",
            "na początku miesiąca zapłacić czynsz",
        ] {
            XCTAssertNil(read(question), question)
        }
    }

    func testTheRemainderDropsTheNewPhrasesToo() {
        XCTAssertEqual(RecallMatching.terms(read("Co zapisałam trzy dni temu?")!.remainder), [])
        XCTAssertEqual(RecallMatching.terms(read("What did I note two weeks ago?")!.remainder), [])
        XCTAssertEqual(read("Co pisałam o samochodzie dwa miesiące temu?")?.remainder, "Co o samochodzie ?")
        XCTAssertEqual(read("What did I write about the car a few days ago?")?.remainder, "What did I about the car ?")
    }
}
