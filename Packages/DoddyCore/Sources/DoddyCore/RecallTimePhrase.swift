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
/// - A month with a year ("in July 2025", "w sierpniu zeszłego roku") is a period.
/// - A weekday ("on Monday", "w poniedziałek") or a month alone ("in October", "w październiku") is a period only in a
///   question about the past ("did", "was", a Polish "-łam/-łem" verb), and means the latest one that has begun. In
///   any other question it stays a word to find, so "What's on Thursday?" still finds the note that says Thursday.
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

        var needsPastQuestion: Bool {
            switch self {
            case .weekday: true
            case .monthOfYear(_, year: .latest): true
            default: false
            }
        }
    }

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
    static let polishPrevious: Set<String> = ["zeszlym", "ubieglym", "poprzednim", "zeszly", "ubiegly", "poprzedni",
                                              "zeszlego", "ubieglego", "poprzedniego"]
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
        case "day" where at(1) == "before" && at(2) == "yesterday": return (3, .day(offset: -2))
        default: break
        }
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
        if word == "on", let next = at(1), let day = englishWeekdays.firstIndex(of: next) { return (2, .weekday(day + 1, strict: false)) }
        if let day = englishWeekdays.firstIndex(of: word) { return (1, .weekday(day + 1, strict: false)) }
        if word == "in", let next = at(1), let month = englishMonths.firstIndex(of: next) {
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
        default: break
        }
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
