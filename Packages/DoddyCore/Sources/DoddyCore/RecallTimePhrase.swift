import Foundation

/// The period a recall question names ("last week", "wczoraj", "in October"), from `start` (inclusive) to `end`
/// (exclusive), read against a clock and calendar the caller passes in.
public struct RecallPeriod: Equatable, Sendable {
    public let start: Date
    public let end: Date
    /// The question's words that named it, as written ("last week", "w poniedziałek").
    public let phrase: String

    public init(start: Date, end: Date, phrase: String) {
        self.start = start
        self.end = end
        self.phrase = phrase
    }

    /// A note without a capture date is never in a period.
    public func contains(_ date: Date?) -> Bool {
        guard let date else { return false }
        return start <= date && date < end
    }
}

/// Time words in a recall question, English and Polish (hybrid recall, off by default). The words that name a period
/// become a filter on the notes' capture dates instead of words to find in their text, so "What did I note last week?"
/// lists last week's notes rather than notes containing "week".
///
/// Kept small and explainable:
/// - Always a period: today, yesterday, the day before yesterday, this/last week, this/last month, this/last year, and
///   their Polish forms (dziś, wczoraj, przedwczoraj, w tym / w zeszłym tygodniu, …).
/// - "N days/weeks/months/years ago" ("three days ago", "dwa tygodnie temu", "miesiąc temu") is always a period: the
///   calendar day, week, month or year N back, so "two weeks ago" is the whole week before last week. Without "ago" or
///   "temu" the words stay words ("trzy dni urlopu"). "A few", "a couple of", "several", "kilka", "parę" mean 2 to 6
///   back, so "a few days ago" is the five days from 6 days back to 2 days back.
/// - "earlier this week/month" ("wcześniej w tym tygodniu") is the days of this week or month before today (today alone
///   on its first day).
/// - The beginning or end of a week or month ("na początku miesiąca", "pod koniec zeszłego tygodnia", "at the end of
///   last month", "early this week"): a week's first or last 3 days, a month's first or last 10 days. With "this",
///   "last", "tego", "zeszłego" it is always a period; with no such word ("na początku miesiąca", "the end of the
///   week" = this one) only in a question about the past, since a plan for the end of the week is not a capture date.
/// - A month with a year ("in July 2025", "w sierpniu zeszłego roku") is a period.
/// - A weekday ("on Monday", "w poniedziałek") or a month alone ("in October", "w październiku") is a period only in a
///   question about the past ("did", "was", a Polish "-łam/-łem" verb), and means the latest one that has begun. In
///   any other question it stays a word to find, so "What's on Thursday?" still finds the note that says Thursday.
///   "last Wednesday", "zeszła środa", "w zeszłą środę" is the latest one before today, also only in such a question.
///   After "next" or "coming" a weekday is never a period, nor is "in July next year"; "w przyszłą środę" is not read.
/// - Weeks follow the calendar passed in (its first weekday); days follow its time zone.
/// When a period is found, the words people use to ask about saving ("note", "write", "zanotowałam") are dropped too;
/// what is left is searched for within the period. With nothing left, every note of the period is the answer.
public enum RecallTimePhrase {
    public struct Reading: Equatable, Sendable {
        public let period: RecallPeriod
        /// The question without the time words and the saving words, as written. May be empty.
        public let remainder: String
    }

    public static func read(_ question: String, now: Date, calendar: Calendar) -> Reading? {
        let tokens = Self.tokens(question)
        let folded = tokens.map(\.folded)
        let past = folded.contains(where: isPastMarker)
        for start in folded.indices {
            guard let (count, kind) = match(folded, at: start) else { continue }
            if kind.needsPastQuestion && !past { continue }
            guard let (from, to) = interval(kind, now: now, calendar: calendar), from < to else { continue }
            let phraseRange = tokens[start].range.lowerBound..<tokens[start + count - 1].range.upperBound
            var removed = Array(start..<(start + count))
            removed += folded.indices.filter { !removed.contains($0) && askingWords.contains(folded[$0]) }
            let remainder = Self.remove(removed.map { tokens[$0].range }, from: question)
            return Reading(period: RecallPeriod(start: from, end: to, phrase: String(question[phraseRange])), remainder: remainder)
        }
        return nil
    }

    // MARK: Matching

    enum Kind: Equatable {
        case day(offset: Int)
        case week(offset: Int)
        case month(offset: Int)
        case year(offset: Int)
        /// `weekday` in `Calendar` numbering (Sunday 1 … Saturday 7). `strict`: before today ("last Monday").
        case weekday(Int, strict: Bool)
        case monthOfYear(Int, year: YearSpec)
        /// From `earliest` to `latest` units back, whole calendar units, both included ("three days ago": -3…-3).
        case unitsAgo(Unit, earliest: Int, latest: Int)
        /// The first or last days of a week or month, `offset` units from this one. `bare`: no "this"/"last" said.
        case edge(Unit, offset: Int, Edge, bare: Bool)
        /// This week or month before today.
        case earlierThis(Unit)

        var needsPastQuestion: Bool {
            switch self {
            case .weekday: true
            case .monthOfYear(_, year: .latest): true
            case .edge(_, _, _, let bare): bare
            default: false
            }
        }
    }

    enum Unit: Equatable {
        case day, week, month, year

        var component: Calendar.Component {
            switch self {
            case .day: .day
            case .week: .weekOfYear
            case .month: .month
            case .year: .year
            }
        }
    }

    enum Edge: Equatable { case beginning, end }

    enum Amount: Equatable {
        case exact(Int)
        /// "a few", "several", "kilka", "parę": `fewRange` back.
        case few
    }

    /// What "a few days ago" means: from 6 days back to 2 days back, both included.
    static let fewRange = 2...6

    enum YearSpec: Equatable {
        /// The latest such month that has begun.
        case latest
        case relative(Int)
        case exact(Int)
    }

    static let englishWeekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
    /// "w poniedziałek", "we wtorek", "w środę", … (accusative, folded), Sunday first like `Calendar`.
    static let polishWeekdays = ["niedziele", "poniedzialek", "wtorek", "srode", "czwartek", "piatek", "sobote"]
    /// "zeszły poniedziałek"-style nominatives where they differ.
    static let polishWeekdayNominatives = ["niedziela", "poniedzialek", "wtorek", "sroda", "czwartek", "piatek", "sobota"]
    static let englishMonths = ["january", "february", "march", "april", "may", "june", "july", "august", "september",
                                "october", "november", "december"]
    /// "w styczniu", "w lutym", … (locative, folded).
    static let polishMonths = ["styczniu", "lutym", "marcu", "kwietniu", "maju", "czerwcu", "lipcu", "sierpniu",
                               "wrzesniu", "pazdzierniku", "listopadzie", "grudniu"]
    static let previous: Set<String> = ["last", "previous", "past"]
    /// Every gender and case that comes up, folded: zeszły tydzień, zeszła środa, w zeszłą środę, zeszłe, w zeszłym,
    /// zeszłego (and ubiegły…, poprzedni…).
    static let polishPrevious: Set<String> = ["zeszlym", "ubieglym", "poprzednim", "zeszly", "ubiegly", "poprzedni",
                                              "zeszlego", "ubieglego", "poprzedniego", "zeszla", "ubiegla", "poprzednia",
                                              "zeszle", "ubiegle", "poprzednie"]
    /// Words that put the weekday after them in the future ("next Wednesday").
    static let futureWords: Set<String> = ["next", "coming", "przyszly", "przyszla", "przyszle", "przyszlym", "przyszlego",
                                           "nastepny", "nastepna", "nastepne", "nastepnym", "nastepnego", "najblizszy",
                                           "najblizsza", "najblizsze", "najblizszym", "najblizszego"]

    static let englishNumbers = ["one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8,
                                 "nine": 9, "ten": 10]
    static let englishUnits: [String: Unit] = ["day": .day, "days": .day, "week": .week, "weeks": .week, "month": .month,
                                               "months": .month, "year": .year, "years": .year]
    /// Folded Polish numerals in the forms that go with "dni/tygodni/miesięcy temu": dwa/dwie/dwóch, pięć/pięciu, …
    static let polishNumbers: [String: Int] = [
        "jeden": 1, "jedna": 1, "jedno": 1, "dwa": 2, "dwie": 2, "dwoch": 2, "dwu": 2, "trzy": 3, "trzech": 3,
        "cztery": 4, "czterech": 4, "piec": 5, "pieciu": 5, "szesc": 6, "szesciu": 6, "siedem": 7, "siedmiu": 7,
        "osiem": 8, "osmiu": 8, "dziewiec": 9, "dziewieciu": 9, "dziesiec": 10, "dziesieciu": 10,
    ]
    static let polishFew: Set<String> = ["kilka", "kilku", "pare", "paru"]
    /// Folded: dzień/dni/dnia, tydzień/tygodnie/tygodni/tygodnia, miesiąc/miesiące/miesięcy/miesiąca, rok/lata/lat.
    static let polishUnits: [String: Unit] = [
        "dzien": .day, "dni": .day, "dnia": .day, "tydzien": .week, "tygodnie": .week, "tygodni": .week,
        "tygodnia": .week, "miesiac": .month, "miesiace": .month, "miesiecy": .month, "miesiaca": .month,
        "rok": .year, "lata": .year, "lat": .year,
    ]
    static let polishThis: Set<String> = ["tym", "ten", "tego"]

    /// Words for asking about saving or happening, dropped once a period is found ("What did I note last week?").
    static let askingWords: Set<String> = [
        "note", "noted", "notes", "write", "wrote", "written", "jot", "jotted", "add", "added", "happen", "happened",
        "zanotowalam", "zanotowalem", "notowalam", "notowalem", "pisalam", "pisalem", "napisalam", "napisalem",
        "zapisalam", "zapisalem", "dodalam", "dodalem", "dzialo", "wydarzylo", "zapisane", "zanotowane",
    ]

    static func isPastMarker(_ word: String) -> Bool {
        if ["did", "was", "were", "had", "been", "byl", "byla", "bylo", "byly", "byli"].contains(word) { return true }
        if word.count >= 5, word.hasSuffix("ed") { return true }
        // Polish past tense, first and second person: zapisałam, pisałem, byłaś, robiliśmy.
        return word.count >= 5 && ["lam", "lem", "las", "les", "lismy", "lysmy", "liscie", "lyscie"].contains { word.hasSuffix($0) }
    }

    static func match(_ w: [String], at i: Int) -> (Int, Kind)? {
        func at(_ k: Int) -> String? { i + k < w.count ? w[i + k] : nil }
        func year(_ k: Int) -> Int? {
            guard let text = at(k), text.count == 4, let value = Int(text), (1900...2999).contains(value) else { return nil }
            return value
        }
        /// A month's optional year after it, at offset `k`: "2025", "last year", "zeszłego roku", "tego roku".
        func monthYear(_ k: Int) -> (Int, YearSpec) {
            if let value = year(k) { return (1, .exact(value)) }
            if let first = at(k), let second = at(k + 1) {
                if second == "year", previous.contains(first) { return (2, .relative(-1)) }
                if second == "year", first == "this" { return (2, .relative(0)) }
                if second == "roku", polishPrevious.contains(first) { return (2, .relative(-1)) }
                if second == "roku", polishThis.contains(first) { return (2, .relative(0)) }
            }
            return (0, .latest)
        }
        guard let word = at(0) else { return nil }

        // English
        switch word {
        case "today", "tonight": return (1, .day(offset: 0))
        case "yesterday": return (1, .day(offset: -1))
        case "the" where at(1) == "day" && at(2) == "before" && at(3) == "yesterday": return (4, .day(offset: -2))
        case "day" where at(1) == "before" && at(2) == "yesterday": return (3, .day(offset: -2))
        case "earlier" where at(1) == "this" && at(2) == "week": return (3, .earlierThis(.week))
        case "earlier" where at(1) == "this" && at(2) == "month": return (3, .earlierThis(.month))
        case "early", "late":
            // "early this week", "late last month"
            if let first = at(1), let unit = at(2), unit == "week" || unit == "month",
               first == "this" || previous.contains(first) {
                return (3, .edge(unit == "week" ? .week : .month, offset: first == "this" ? 0 : -1,
                                 word == "early" ? .beginning : .end, bare: false))
            }
        default: break
        }
        if let found = englishAgo(at) { return found }
        if let found = englishEdge(at) { return found }
        if previous.contains(word) || word == "this", let unit = at(1) {
            let offset = word == "this" ? 0 : -1
            switch unit {
            case "week": return (2, .week(offset: offset))
            case "month": return (2, .month(offset: offset))
            case "year": return (2, .year(offset: offset))
            default:
                if word == "last", let day = englishWeekdays.firstIndex(of: unit) { return (2, .weekday(day + 1, strict: true)) }
            }
        }
        let afterFuture = i > 0 && futureWords.contains(w[i - 1])
        if word == "on", let next = at(1), let day = englishWeekdays.firstIndex(of: next) { return (2, .weekday(day + 1, strict: false)) }
        if !afterFuture, let day = englishWeekdays.firstIndex(of: word) { return (1, .weekday(day + 1, strict: false)) }
        if word == "in", let next = at(1), let month = englishMonths.firstIndex(of: next) {
            // "in July next year" is a plan, not a period of notes.
            if at(2) == "next" && at(3) == "year" { return nil }
            let (extra, spec) = monthYear(2)
            return (2 + extra, .monthOfYear(month + 1, year: spec))
        }
        if let month = englishMonths.firstIndex(of: word) {
            // A bare month counts only with a year after it ("July 2025"): "may" is also a verb.
            let (extra, spec) = monthYear(1)
            if extra > 0 { return (1 + extra, .monthOfYear(month + 1, year: spec)) }
        }

        // Polish
        switch word {
        case "dzis", "dzisiaj": return (1, .day(offset: 0))
        case "wczoraj": return (1, .day(offset: -1))
        case "przedwczoraj": return (1, .day(offset: -2))
        case "wczesniej" where at(1) == "w" && at(2) == "tym" && at(3) == "tygodniu": return (4, .earlierThis(.week))
        case "wczesniej" where at(1) == "w" && at(2) == "tym" && at(3) == "miesiacu": return (4, .earlierThis(.month))
        default: break
        }
        if let found = polishAgo(at) { return found }
        if let found = polishEdge(at) { return found }
        let preposition = word == "w" || word == "we"
        let o = preposition ? 1 : 0
        if let first = at(o), let unit = at(o + 1) {
            let offset: Int? = polishPrevious.contains(first) ? -1 : polishThis.contains(first) ? 0 : nil
            if let offset {
                switch unit {
                case "tygodniu", "tydzien": return (o + 2, .week(offset: offset))
                case "miesiacu", "miesiac": return (o + 2, .month(offset: offset))
                case "roku", "rok": return (o + 2, .year(offset: offset))
                default:
                    if offset == -1, let day = polishWeekdayNominatives.firstIndex(of: unit) ?? polishWeekdays.firstIndex(of: unit) {
                        return (o + 2, .weekday(day + 1, strict: true))
                    }
                }
            }
        }
        if preposition, let next = at(1) {
            if let day = polishWeekdays.firstIndex(of: next) { return (2, .weekday(day + 1, strict: false)) }
            if let month = polishMonths.firstIndex(of: next) {
                let (extra, spec) = monthYear(2)
                return (2 + extra, .monthOfYear(month + 1, year: spec))
            }
        }
        return nil
    }

    /// "three days ago", "a week ago", "a few days ago", "a couple of weeks ago", "10 days ago".
    static func englishAgo(_ at: (Int) -> String?) -> (Int, Kind)? {
        guard let first = at(0) else { return nil }
        var length = 1
        let amount: Amount
        switch first {
        case "a", "an":
            if at(1) == "few" {
                length = 2
                amount = .few
            } else if at(1) == "couple", at(2) == "of" {
                length = 3
                amount = .few
            } else {
                amount = .exact(1)
            }
        case "few", "several": amount = .few
        case "couple" where at(1) == "of":
            length = 2
            amount = .few
        default:
            guard let value = englishNumbers[first] ?? smallNumber(first) else { return nil }
            amount = .exact(value)
        }
        guard let unitWord = at(length), let unit = englishUnits[unitWord], at(length + 1) == "ago" else { return nil }
        return (length + 2, ago(unit, amount))
    }

    /// "trzy dni temu", "dwa tygodnie temu", "pięć miesięcy temu", "kilka dni temu", "tydzień temu", "rok temu".
    static func polishAgo(_ at: (Int) -> String?) -> (Int, Kind)? {
        guard let first = at(0) else { return nil }
        if ["dzien", "tydzien", "miesiac", "rok"].contains(first), let unit = polishUnits[first], at(1) == "temu" {
            return (2, ago(unit, .exact(1)))
        }
        let amount: Amount
        if polishFew.contains(first) {
            amount = .few
        } else if let value = polishNumbers[first] ?? smallNumber(first) {
            amount = .exact(value)
        } else {
            return nil
        }
        guard let unitWord = at(1), let unit = polishUnits[unitWord], at(2) == "temu" else { return nil }
        return (3, ago(unit, amount))
    }

    /// 1 to 99 written in digits ("10 days ago").
    static func smallNumber(_ text: String) -> Int? {
        guard text.count <= 2, let value = Int(text), value >= 1 else { return nil }
        return value
    }

    static func ago(_ unit: Unit, _ amount: Amount) -> Kind {
        switch amount {
        case .exact(let value): .unitsAgo(unit, earliest: -value, latest: -value)
        case .few: .unitsAgo(unit, earliest: -fewRange.upperBound, latest: -fewRange.lowerBound)
        }
    }

    /// "[at|in] [the] beginning/start/end of the/this/last week/month".
    static func englishEdge(_ at: (Int) -> String?) -> (Int, Kind)? {
        var k = 0
        if at(k) == "at" || at(k) == "in" { k += 1 }
        if at(k) == "the" { k += 1 }
        let edge: Edge
        switch at(k) {
        case "beginning", "start": edge = .beginning
        case "end": edge = .end
        default: return nil
        }
        guard at(k + 1) == "of", let first = at(k + 2), let unitWord = at(k + 3),
              unitWord == "week" || unitWord == "month" else { return nil }
        let unit: Unit = unitWord == "week" ? .week : .month
        if first == "the" { return (k + 4, .edge(unit, offset: 0, edge, bare: true)) }
        if first == "this" { return (k + 4, .edge(unit, offset: 0, edge, bare: false)) }
        if previous.contains(first) { return (k + 4, .edge(unit, offset: -1, edge, bare: false)) }
        return nil
    }

    /// "na początku [tego|zeszłego] tygodnia/miesiąca", "pod koniec …", "na koniec …", "na końcu …".
    static func polishEdge(_ at: (Int) -> String?) -> (Int, Kind)? {
        let edge: Edge
        switch (at(0), at(1)) {
        case ("na", "poczatku"): edge = .beginning
        case ("pod", "koniec"), ("na", "koniec"), ("na", "koncu"): edge = .end
        default: return nil
        }
        func unit(_ word: String?) -> Unit? {
            switch word {
            case "tygodnia": .week
            case "miesiaca": .month
            default: nil
            }
        }
        if let unit = unit(at(2)) { return (3, .edge(unit, offset: 0, edge, bare: true)) }
        guard let first = at(2), let unit = unit(at(3)) else { return nil }
        if polishThis.contains(first) { return (4, .edge(unit, offset: 0, edge, bare: false)) }
        if polishPrevious.contains(first) { return (4, .edge(unit, offset: -1, edge, bare: false)) }
        return nil
    }

    // MARK: Dates

    static func interval(_ kind: Kind, now: Date, calendar: Calendar) -> (Date, Date)? {
        func span(_ unit: Calendar.Component, of date: Date) -> (Date, Date)? {
            calendar.dateInterval(of: unit, for: date).map { ($0.start, $0.end) }
        }
        func shifted(_ unit: Calendar.Component, _ offset: Int) -> Date? {
            calendar.date(byAdding: unit, value: offset, to: now)
        }
        switch kind {
        case .day(let offset): return shifted(.day, offset).flatMap { span(.day, of: $0) }
        case .week(let offset): return shifted(.weekOfYear, offset).flatMap { span(.weekOfYear, of: $0) }
        case .month(let offset): return shifted(.month, offset).flatMap { span(.month, of: $0) }
        case .year(let offset): return shifted(.year, offset).flatMap { span(.year, of: $0) }
        case .weekday(let weekday, let strict):
            let today = calendar.component(.weekday, from: now)
            var back = (today - weekday + 7) % 7
            if strict && back == 0 { back = 7 }
            return shifted(.day, -back).flatMap { span(.day, of: $0) }
        case .monthOfYear(let month, let spec):
            let thisYear = calendar.component(.year, from: now)
            let year: Int
            switch spec {
            case .latest: year = month <= calendar.component(.month, from: now) ? thisYear : thisYear - 1
            case .relative(let offset): year = thisYear + offset
            case .exact(let value): year = value
            }
            guard let first = calendar.date(from: DateComponents(year: year, month: month, day: 1)) else { return nil }
            return span(.month, of: first)
        case .unitsAgo(let unit, let earliest, let latest):
            guard let from = shifted(unit.component, earliest).flatMap({ span(unit.component, of: $0) }),
                  let to = shifted(unit.component, latest).flatMap({ span(unit.component, of: $0) }) else { return nil }
            return (from.0, to.1)
        case .edge(let unit, let offset, let edge, _):
            guard let (start, end) = shifted(unit.component, offset).flatMap({ span(unit.component, of: $0) }) else { return nil }
            let days = unit == .week ? 3 : 10
            switch edge {
            case .beginning: return calendar.date(byAdding: .day, value: days, to: start).map { (start, min($0, end)) }
            case .end: return calendar.date(byAdding: .day, value: -days, to: end).map { (max($0, start), end) }
            }
        case .earlierThis(let unit):
            guard let (start, _) = span(unit.component, of: now), let today = span(.day, of: now) else { return nil }
            return start < today.0 ? (start, today.0) : today
        }
    }

    // MARK: Words

    struct Token {
        let folded: String
        let range: Range<String.Index>
    }

    static func tokens(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var start: String.Index?
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character.isLetter || character.isNumber {
                if start == nil { start = index }
            } else if let begin = start {
                tokens.append(Token(folded: SearchFolding.fold(String(text[begin..<index])), range: begin..<index))
                start = nil
            }
            index = text.index(after: index)
        }
        if let begin = start {
            tokens.append(Token(folded: SearchFolding.fold(String(text[begin..<text.endIndex])), range: begin..<text.endIndex))
        }
        return tokens
    }

    static func remove(_ ranges: [Range<String.Index>], from text: String) -> String {
        var kept = ""
        var cursor = text.startIndex
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            kept += text[cursor..<range.lowerBound]
            cursor = range.upperBound
        }
        kept += text[cursor...]
        return kept.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
