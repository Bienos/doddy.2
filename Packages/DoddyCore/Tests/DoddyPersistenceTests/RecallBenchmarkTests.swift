import DoddyCore
import DoddyPersistence
import Foundation
import XCTest

/// Recall benchmark (OP-016 / OP-008, ADR-249). Saves the notes of a test set into the real
/// SQLite store, asks every question through `RepositoryRecallService` with the app's limit, and
/// scores the answers against the labels. Nothing is mocked: the numbers are what the shipping
/// word rules do. Two test sets, each with its own baseline:
/// - v1, `docs/quality/evals/recall_golden_v1.json`: finding a note (words, endings, typos, languages).
/// - v2, `docs/quality/evals/recall_golden_v2.json`: the LongMemEval categories v1 lacks: knowledge
///   updates (the newest version first), time questions (capture dates, a fixed "now"),
///   answers spread over two notes, and questions with no answer.
///
/// - Normal run (CI): fails if a question found (or put first, or with every needed note shown,
///   or with the newest version above older ones) in the committed baseline no longer is.
///   Questions that newly pass are listed, so the baseline can be raised on purpose.
/// - `DODDY_RECALL_REPORT=<path>` / `DODDY_RECALL_REPORT_V2=<path>` also write the Markdown reports.
/// - `DODDY_RECALL_UPDATE_BASELINE=1` rewrites the baselines from this run instead of checking them.
/// `scripts/recall_benchmark.sh` does both.
///
/// Each set also runs through hybrid recall (`HybridRecallService`, off in the app by default) with the test embedder
/// (`HashedWordEmbedder`: words and spelling, not meaning), against its own baselines
/// (`recall_baseline_v1_hybrid.json`, `recall_baseline_v2_hybrid.json`). Apple's on-device model can't run on Linux,
/// so the real meaning search is not measured here: `RecallBenchmarkOnDeviceTests` (macOS,
/// `scripts/recall_benchmark_on_device.sh`) runs both sets with it.
final class RecallBenchmarkTests: XCTestCase {
    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static let corpusURL = repoRoot.appendingPathComponent("docs/quality/evals/recall_golden_v1.json")
    static let baselineURL = repoRoot.appendingPathComponent("docs/quality/evals/recall_baseline_v1.json")
    static let corpusV2URL = repoRoot.appendingPathComponent("docs/quality/evals/recall_golden_v2.json")
    static let baselineV2URL = repoRoot.appendingPathComponent("docs/quality/evals/recall_baseline_v2.json")
    static let hybridBaselineURL = repoRoot.appendingPathComponent("docs/quality/evals/recall_baseline_v1_hybrid.json")
    static let hybridBaselineV2URL = repoRoot.appendingPathComponent("docs/quality/evals/recall_baseline_v2_hybrid.json")
    /// The app asks for 20 (`MemoryStore.recall`, `AssistantService`), and Find shows all of them.
    static let appLimit = 20

    func testCorpusIsWellFormed() throws {
        let corpus = try Corpus.load(Self.corpusURL)
        Self.checkWellFormed(corpus)
        XCTAssertNil(corpus.now, "v1 has no capture dates; its notes are saved a minute apart")
    }

    func testCorpusV2IsWellFormed() throws {
        let corpus = try Corpus.load(Self.corpusV2URL)
        Self.checkWellFormed(corpus)
        XCTAssertGreaterThanOrEqual(corpus.queries.count, 60)
        XCTAssertEqual(corpus.categories ?? [], ["knowledge_update", "temporal", "multi_session", "should_miss"])
        for category in corpus.categories ?? [] {
            let group = corpus.queries.filter { $0.tags.contains(category) }
            XCTAssertTrue(group.contains { $0.lang == "en" } && group.contains { $0.lang == "pl" }, "\(category) needs both languages")
        }
    }

    static func checkWellFormed(_ corpus: Corpus) {
        let noteIDs = corpus.notes.map(\.id)
        XCTAssertEqual(Set(noteIDs).count, noteIDs.count, "duplicate note id")
        let queryIDs = corpus.queries.map(\.id)
        XCTAssertEqual(Set(queryIDs).count, queryIDs.count, "duplicate question id")
        XCTAssertTrue(Set(noteIDs).isDisjoint(with: queryIDs))
        for note in corpus.notes {
            XCTAssertTrue(["en", "pl"].contains(note.lang), note.id)
            XCTAssertFalse(note.text.isEmpty, note.id)
            if let text = note.capturedAt { XCTAssertNotNil(Corpus.date(text), "\(note.id): unreadable captured_at") }
        }
        for query in corpus.queries {
            XCTAssertTrue(["en", "pl"].contains(query.lang), query.id)
            XCTAssertFalse(query.tags.isEmpty, query.id)
            XCTAssertTrue(Set(query.tags).isSubset(of: corpus.tags.keys), "\(query.id): unknown tag")
            XCTAssertTrue(Set(query.relevant).isSubset(of: noteIDs), "\(query.id): label names a missing note")
            // A question with no answer is labelled should_miss, and only then.
            XCTAssertEqual(query.relevant.isEmpty, query.tags.contains("should_miss"), query.id)
        }
        XCTAssertTrue(corpus.queries.contains { $0.lang == "pl" } && corpus.queries.contains { $0.lang == "en" })
        checkDatesAndTimeLabels(corpus)
    }

    /// The v2 fields: capture dates, "now", categories, older versions, needed notes and time windows.
    /// Time labels are checked against the dates, so "last week" means the same to the labels and the notes.
    static func checkDatesAndTimeLabels(_ corpus: Corpus) {
        let noteIDs = Set(corpus.notes.map(\.id))
        var captured: [String: Date] = [:]
        for note in corpus.notes { captured[note.id] = note.capturedAt.flatMap(Corpus.date) }
        if let nowText = corpus.now {
            guard let now = Corpus.date(nowText) else { return XCTFail("unreadable now") }
            for note in corpus.notes {
                guard let date = captured[note.id] else { XCTFail("\(note.id): every note needs captured_at when the set has a now"); continue }
                XCTAssertLessThan(date, now, "\(note.id) is captured after now")
            }
            // Distinct dates keep the save order, and so the newest-first scan, fixed.
            XCTAssertEqual(Set(captured.values).count, corpus.notes.count, "two notes share a capture time")
        }
        let categories = corpus.categories ?? []
        XCTAssertTrue(Set(categories).isSubset(of: corpus.tags.keys), "unknown category")
        func day(_ date: Date) -> Int { Int(date.timeIntervalSince1970 / 86_400) }
        for query in corpus.queries {
            if !categories.isEmpty {
                XCTAssertEqual(query.tags.filter(categories.contains).count, 1, "\(query.id): needs exactly one category")
            }
            let relevantDates = query.relevant.compactMap { captured[$0] }
            if let older = query.older {
                XCTAssertFalse(older.isEmpty, query.id)
                XCTAssertTrue(Set(older).isSubset(of: noteIDs), "\(query.id): older names a missing note")
                XCTAssertTrue(Set(older).isDisjoint(with: query.relevant), "\(query.id): a note can't be both the answer and older")
                for id in older {
                    guard let date = captured[id] else { XCTFail("\(query.id): \(id) has no date"); continue }
                    XCTAssertTrue(relevantDates.allSatisfy { date < $0 }, "\(query.id): \(id) is not older than the answer")
                }
            }
            if query.tags.contains("knowledge_update") { XCTAssertFalse((query.older ?? []).isEmpty, "\(query.id): an update names the older version") }
            if query.needAll == true { XCTAssertGreaterThanOrEqual(query.relevant.count, 2, "\(query.id): need_all with one note") }
            if query.tags.contains("multi_session") {
                XCTAssertEqual(query.needAll, true, query.id)
                XCTAssertGreaterThanOrEqual(Set(relevantDates.map(day)).count, 2, "\(query.id): the notes must be from different days")
            }
            if let window = query.window {
                guard let from = Corpus.date(window.from), let to = Corpus.date(window.to) else { XCTFail("\(query.id): unreadable window"); continue }
                XCTAssertLessThan(from, to, query.id)
                if let now = corpus.now.flatMap(Corpus.date) { XCTAssertLessThanOrEqual(to, now, "\(query.id): window ends after now") }
                let inWindow = Set(corpus.notes.filter { captured[$0.id].map { from <= $0 && $0 < to } ?? false }.map(\.id))
                XCTAssertTrue(Set(query.relevant).isSubset(of: inWindow), "\(query.id): an answer is outside the window")
                if query.tags.contains("time_window") {
                    XCTAssertEqual(Set(query.relevant), inWindow, "\(query.id): relevant must be every note in the window")
                }
            }
        }
    }

    /// The scoring itself, on answers written by hand, so the numbers mean what the report says.
    func testScoringCountsFoundFirstWrongAndHonestMisses() {
        let find = Query(id: "a", lang: "en", query: "x", relevant: ["n1", "n2"], tags: ["exact"])
        let miss = Query(id: "b", lang: "pl", query: "y", relevant: [], tags: ["should_miss"])
        let results = [
            QueryResult(query: find, returned: ["n9", "n2", "n8"], partial: true),  // found, second, two wrong, flagged
            QueryResult(query: find, returned: ["n1"], partial: false),             // found, first
            QueryResult(query: find, returned: [], partial: false),                 // not found
            QueryResult(query: miss, returned: [], partial: false),                 // honest no match
            QueryResult(query: miss, returned: ["n3"], partial: false),             // shown as an answer
            QueryResult(query: miss, returned: ["n4"], partial: true),              // shown, flagged partial
        ]
        XCTAssertEqual(results.map(\.passed), [true, true, false, true, false, true])
        XCTAssertEqual(results.map(\.first), [false, true, false, true, false, true])
        XCTAssertEqual(results[0].rank, 2)
        XCTAssertEqual(results[0].wrong, 2)

        let score = Score(results)
        XCTAssertEqual(score.findCount, 3)
        XCTAssertEqual(score.found, 2)
        XCTAssertEqual(score.top1, 1)
        XCTAssertEqual(score.top3, 2)
        XCTAssertEqual(score.reciprocalRankSum, 1.5, accuracy: 1e-9)
        XCTAssertEqual(score.wrongShown, 2)
        XCTAssertEqual(score.flaggedPartial, 1)
        XCTAssertEqual(score.missCount, 3)
        XCTAssertEqual(score.saidNoMatch, 1)
        XCTAssertEqual(score.honestAnswers, 2)
    }

    /// The v2 measures: every needed note shown, and the newest version above older ones.
    func testScoringCountsNeededNotesAndNewestFirst() {
        let both = Query(id: "m", lang: "en", query: "x", relevant: ["a", "b"], tags: ["multi_session"], needAll: true)
        let update = Query(id: "u", lang: "pl", query: "y", relevant: ["new"], tags: ["knowledge_update"], older: ["old1", "old2"])
        let results = [
            QueryResult(query: both, returned: ["b", "z", "a"], partial: false),      // both shown, one first
            QueryResult(query: both, returned: ["a"], partial: false),                // one of two
            QueryResult(query: update, returned: ["new", "old1"], partial: false),     // newest first
            QueryResult(query: update, returned: ["z", "new", "old2"], partial: false), // above the older one, not first
            QueryResult(query: update, returned: ["old2", "new"], partial: false),     // older version above it
            QueryResult(query: update, returned: ["old1"], partial: false),            // only the older version
            QueryResult(query: update, returned: [], partial: false),                  // nothing
        ]
        XCTAssertEqual(results.map(\.allFound), [true, false, true, true, true, false, false])
        // Without older versions, "newest first" is just "found"; only questions with older versions count it.
        XCTAssertEqual(results.map(\.newestFirst), [true, true, true, true, false, false, false])
        XCTAssertEqual(results.map(\.olderAbove), [false, false, false, false, true, true, false])
        XCTAssertEqual(results.map(\.first), [true, true, true, false, false, false, false])

        let score = Score(results)
        XCTAssertEqual(score.needAllCount, 2)
        XCTAssertEqual(score.allFound, 1)
        XCTAssertEqual(score.olderCount, 5)
        XCTAssertEqual(score.newestFirst, 2)
        XCTAssertEqual(score.olderAbove, 2)
        XCTAssertEqual(score.wrongShown, 1 + 0 + 1 + 2 + 1 + 1 + 0, "older versions count as wrong notes")

        let baseline = Baseline(corpusVersion: 2, results: [results[1], results[2]])
        XCTAssertEqual(baseline.queries["m"]?.allFound, false)
        XCTAssertEqual(baseline.queries["u"]?.newestFirst, true)
        XCTAssertNil(baseline.queries["u"]?.allFound, "only need_all questions record it")
        XCTAssertNil(baseline.queries["m"]?.newestFirst, "only questions with older versions record it")
    }

    func testRecallBenchmarkHasNoRegressions() async throws {
        try await Self.check(Self.corpusURL, baseline: Self.baselineURL, hybridBaseline: Self.hybridBaselineURL, reportVariable: "DODDY_RECALL_REPORT")
    }

    func testRecallBenchmarkV2HasNoRegressions() async throws {
        try await Self.check(Self.corpusV2URL, baseline: Self.baselineV2URL, hybridBaseline: Self.hybridBaselineV2URL, reportVariable: "DODDY_RECALL_REPORT_V2")
    }

    /// The word search and hybrid recall, each against its own baseline; one report with both.
    static func check(_ corpusURL: URL, baseline baselineURL: URL, hybridBaseline hybridURL: URL, reportVariable: String) async throws {
        let corpus = try Corpus.load(corpusURL)
        let results = try await run(corpus)
        let hybrid = try await run(corpus, hybrid: true)
        let env = ProcessInfo.processInfo.environment

        if let path = env[reportVariable], !path.isEmpty {
            try Report.markdown(corpus, results, hybrid: hybrid, source: corpusURL.lastPathComponent)
                .write(toFile: path, atomically: true, encoding: .utf8)
        }
        if env["DODDY_RECALL_UPDATE_BASELINE"] == "1" {
            try Baseline(corpusVersion: corpus.version, results: results).write(baselineURL)
            try Baseline(corpusVersion: corpus.version, results: hybrid).write(hybridURL)
            return
        }
        try compare(corpus, results, baseline: baselineURL, label: "")
        try compare(corpus, hybrid, baseline: hybridURL, label: " (hybrid)")
    }

    static func compare(_ corpus: Corpus, _ results: [QueryResult], baseline baselineURL: URL, label: String) throws {
        let baseline = try Baseline.load(baselineURL)
        XCTAssertEqual(baseline.corpusVersion, corpus.version, "baseline is for another corpus version")
        var improved: [String] = []
        for result in results {
            guard let before = baseline.queries[result.query.id] else {
                XCTFail("\(result.query.id)\(label) has no baseline; run scripts/recall_benchmark.sh --update-baseline")
                continue
            }
            if !result.shouldMiss, before.partial == false, result.partial {
                XCTFail("\(result.query.id)\(label) \"\(result.query.query)\" is now flagged as a partial match: \(Report.describe(result))")
            }
            if before.passed && !result.passed {
                XCTFail("\(result.query.id)\(label) \"\(result.query.query)\" regressed: \(Report.describe(result))")
            } else if before.first && !result.first {
                XCTFail("\(result.query.id)\(label) \"\(result.query.query)\" no longer puts a right note first: \(Report.describe(result))")
            }
            if before.allFound == true && !result.allFound {
                XCTFail("\(result.query.id)\(label) \"\(result.query.query)\" no longer shows every note the answer needs: \(Report.describe(result))")
            }
            if before.newestFirst == true && !result.newestFirst {
                XCTFail("\(result.query.id)\(label) \"\(result.query.query)\" no longer puts the newest version above older ones: \(Report.describe(result))")
            }
            if (!before.passed && result.passed) || (!before.first && result.first)
                || (!result.shouldMiss && before.partial == true && !result.partial)
                || (before.allFound == false && result.allFound) || (before.newestFirst == false && result.newestFirst) {
                improved.append(result.query.id)
            }
        }
        if !improved.isEmpty {
            print("Recall benchmark v\(corpus.version)\(label): improved \(improved.joined(separator: ", ")); raise the baseline with scripts/recall_benchmark.sh --update-baseline")
        }
    }

    // MARK: Running

    /// `embedder` is used only when `hybrid` is set: the Linux test embedder by default; the on-device benchmark
    /// (`RecallBenchmarkOnDeviceTests`, macOS) passes Apple's model.
    static func run(_ corpus: Corpus, hybrid: Bool = false, embedder: any MemoryEmbedder = HashedWordEmbedder()) async throws -> [QueryResult] {
        let repo = try SQLiteMemoryRepository.inMemory()
        var noteIDByRecord: [UUID: String] = [:]
        // A note without captured_at (all of v1) is one minute after the one before it, oldest
        // first. Notes are saved oldest first, as a phone saves them, so the newest-first scan
        // order follows the capture dates and is fixed.
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        let dated = corpus.notes.enumerated().map { index, note in
            (note, note.capturedAt.flatMap(Corpus.date) ?? t0.addingTimeInterval(Double(index) * 60))
        }
        for (note, capturedAt) in dated.sorted(by: { $0.1 < $1.1 }) {
            let saved = try await repo.save(NewMemory(text: note.text, capturedAt: capturedAt))
            noteIDByRecord[saved.id] = note.id
        }
        if hybrid { return try await runHybrid(corpus, repo, noteIDByRecord, lastNote: dated.map(\.1).max() ?? t0, embedder: embedder) }
        let recall = RepositoryRecallService(repository: repo)
        var results: [QueryResult] = []
        for query in corpus.queries {
            switch try await recall.recall(query.query, limit: appLimit) {
            case .noMatch:
                results.append(QueryResult(query: query, returned: [], partial: false))
            case .matches(let candidates):
                // Same check the Find screen and the voice reply make (ADR-251).
                let partial = RecallCoverage(question: query.query, candidates: candidates).isPartial
                results.append(QueryResult(query: query, returned: candidates.map { noteIDByRecord[$0.memoryID] ?? "?" }, partial: partial))
            }
        }
        return results
    }

    /// Hybrid recall over the same store: every note embedded first (as the app does after each save), questions asked
    /// at the set's "now" (v1 has none: a day after its last note) in UTC with weeks from Monday, as v2's labels read them.
    static func runHybrid(
        _ corpus: Corpus, _ repo: SQLiteMemoryRepository, _ noteIDByRecord: [UUID: String], lastNote: Date, embedder: any MemoryEmbedder
    ) async throws -> [QueryResult] {
        let now = corpus.now.flatMap(Corpus.date) ?? lastNote.addingTimeInterval(86_400)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.firstWeekday = 2
        let service = HybridRecallService(repository: repo, vectors: repo, embedder: embedder, now: { now }, calendar: calendar)
        _ = try await service.indexAll()
        var results: [QueryResult] = []
        for query in corpus.queries {
            let result = try await service.search(query.query, limit: appLimit, excluding: [])
            switch result.outcome {
            case .noMatch:
                results.append(QueryResult(query: query, returned: [], partial: false))
            case .matches(let candidates):
                // Judged on the words searched for, without the time words, as the hybrid screen and voice reply do.
                let partial = result.coverage?.isPartial ?? false
                results.append(QueryResult(query: query, returned: candidates.map { noteIDByRecord[$0.memoryID] ?? "?" }, partial: partial,
                                           closeInMeaning: candidates.filter { $0.match == .closeInMeaning }.count))
            }
        }
        return results
    }
}

// MARK: Corpus

struct Corpus: Decodable {
    let version: Int
    let labelledBy: String
    let tags: [String: String]
    let notes: [Note]
    let queries: [Query]
    /// v2: the moment the questions are asked (ISO 8601, UTC). Recall takes no clock, so it only
    /// fixes what "last week" means for the labels.
    var now: String? = nil
    /// v2: how the time words of the questions were read against `now`.
    var timeRules: String? = nil
    /// v2: the tags that split the questions into categories, in report order.
    var categories: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case version, tags, notes, queries, now, categories
        case labelledBy = "labelled_by"
        case timeRules = "time_rules"
    }

    static func load(_ url: URL) throws -> Corpus {
        try JSONDecoder().decode(Corpus.self, from: Data(contentsOf: url))
    }

    static func date(_ text: String) -> Date? {
        ISO8601DateFormatter().date(from: text)
    }
}

struct Note: Decodable {
    let id: String
    let lang: String
    let text: String
    /// When the note was saved (ISO 8601, UTC); v2 only.
    var capturedAt: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, lang, text
        case capturedAt = "captured_at"
    }
}

struct Query: Decodable {
    struct Window: Decodable {
        let from: String
        let to: String
    }

    let id: String
    let lang: String
    let query: String
    let relevant: [String]
    let tags: [String]
    /// Every relevant note is part of the answer (an answer spread over notes, a time window).
    var needAll: Bool? = nil
    /// Earlier notes on the same thing that are no longer the answer: a changed fact, or an
    /// earlier time it happened. They are wrong notes, and the answer must come before them.
    var older: [String]? = nil
    /// The period a time question means, from (inclusive) to (exclusive).
    var window: Window? = nil

    enum CodingKeys: String, CodingKey {
        case id, lang, query, relevant, tags, older, window
        case needAll = "need_all"
    }
}

// MARK: Scoring

struct QueryResult {
    let query: Query
    /// Corpus note ids, in the order recall returned them; empty means no match.
    let returned: [String]
    /// The answer says no note covers the whole question (`RecallCoverage`, ADR-251).
    let partial: Bool
    /// How many listed notes were found by meaning only (hybrid recall); 0 for the word search.
    var closeInMeaning = 0

    var shouldMiss: Bool { query.relevant.isEmpty }
    /// 1-based position of the first right note, if any.
    var rank: Int? { returned.firstIndex(where: query.relevant.contains).map { $0 + 1 } }
    /// A right note was among the results. For a question with no answer: an honest answer,
    /// which is "no match" or notes clearly flagged as only a partial match.
    var passed: Bool { shouldMiss ? returned.isEmpty || partial : rank != nil }
    var first: Bool { shouldMiss ? passed : rank == 1 }
    /// Notes shown that are not an answer (older versions included).
    var wrong: Int { returned.filter { !query.relevant.contains($0) }.count }
    /// Every right note was among the results.
    var allFound: Bool { Set(query.relevant).isSubset(of: returned) }
    var olderVersions: [String] { query.older ?? [] }
    /// The answer was listed, above every older version that was listed.
    var newestFirst: Bool {
        guard let rank else { return false }
        return !returned.prefix(rank - 1).contains(where: olderVersions.contains)
    }
    /// An older version was listed above the answer, or without it: the outdated fact comes first.
    var olderAbove: Bool { !newestFirst && returned.contains(where: olderVersions.contains) }
}

struct Score {
    var findCount = 0, found = 0, top1 = 0, top3 = 0, wrongShown = 0
    var reciprocalRankSum = 0.0
    /// Answerable questions whose answer was flagged as partial.
    var flaggedPartial = 0
    var missCount = 0, saidNoMatch = 0, honestAnswers = 0
    /// Questions whose answer needs every relevant note, and those that listed them all.
    var needAllCount = 0, allFound = 0
    /// Questions with older versions; the answer above them; an older version first.
    var olderCount = 0, newestFirst = 0, olderAbove = 0

    init(_ results: [QueryResult]) {
        for result in results {
            if result.shouldMiss {
                missCount += 1
                if result.returned.isEmpty { saidNoMatch += 1 }
                if result.passed { honestAnswers += 1 }
                continue
            }
            findCount += 1
            wrongShown += result.wrong
            if result.partial { flaggedPartial += 1 }
            if result.query.needAll == true {
                needAllCount += 1
                if result.allFound { allFound += 1 }
            }
            if !result.olderVersions.isEmpty {
                olderCount += 1
                if result.newestFirst { newestFirst += 1 }
                if result.olderAbove { olderAbove += 1 }
            }
            guard let rank = result.rank else { continue }
            found += 1
            if rank == 1 { top1 += 1 }
            if rank <= 3 { top3 += 1 }
            reciprocalRankSum += 1 / Double(rank)
        }
    }
}

// MARK: Baseline

struct Baseline: Codable {
    struct Entry: Codable {
        let passed: Bool
        let first: Bool
        /// Flagged as a partial match (ADR-251); absent in baselines from before that.
        let partial: Bool?
        /// Every needed note listed; only for need_all questions (v2).
        var allFound: Bool? = nil
        /// The answer above every older version; only for questions with older versions (v2).
        var newestFirst: Bool? = nil

        enum CodingKeys: String, CodingKey {
            case passed, first, partial
            case allFound = "all_found"
            case newestFirst = "newest_first"
        }
    }

    let corpusVersion: Int
    let queries: [String: Entry]

    enum CodingKeys: String, CodingKey {
        case queries
        case corpusVersion = "corpus_version"
    }

    init(corpusVersion: Int, results: [QueryResult]) {
        self.corpusVersion = corpusVersion
        self.queries = Dictionary(uniqueKeysWithValues: results.map {
            ($0.query.id, Entry(
                passed: $0.passed, first: $0.first, partial: $0.partial,
                allFound: $0.query.needAll == true ? $0.allFound : nil,
                newestFirst: $0.olderVersions.isEmpty ? nil : $0.newestFirst))
        })
    }

    static func load(_ url: URL) throws -> Baseline {
        try JSONDecoder().decode(Baseline.self, from: Data(contentsOf: url))
    }

    func write(_ url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(self)
        data.append(0x0A)
        try data.write(to: url, options: .atomic)
    }
}

// MARK: Report

enum Report {
    static func describe(_ result: QueryResult) -> String {
        let got = result.returned.isEmpty ? "no match" : result.returned.prefix(5).joined(separator: ", ")
            + (result.returned.count > 5 ? " (+\(result.returned.count - 5))" : "")
        var wanted = result.shouldMiss ? "no match" : result.query.relevant.joined(separator: result.query.needAll == true ? " and " : " or ")
        if !result.olderVersions.isEmpty { wanted += " above older \(result.olderVersions.joined(separator: ", "))" }
        return "wanted \(wanted), got \(got)"
    }

    static func pct(_ part: Int, _ whole: Int) -> String {
        whole == 0 ? "–" : "\(part)/\(whole) (\(Int((Double(part) / Double(whole) * 100).rounded()))%)"
    }

    /// One row of the score table; `extended` (a set with categories, v2) adds the needed-notes and newest-version columns.
    static func row(_ label: String, _ group: [QueryResult], extended: Bool) -> String {
        let s = Score(group)
        let mrr = s.findCount == 0 ? "–" : String(format: "%.2f", s.reciprocalRankSum / Double(s.findCount))
        let wrong = s.findCount == 0 ? "–" : String(format: "%.1f", Double(s.wrongShown) / Double(s.findCount))
        let added = extended
            ? " \(pct(s.allFound, s.needAllCount)) | \(pct(s.newestFirst, s.olderCount)) | \(pct(s.olderAbove, s.olderCount)) |" : ""
        return "| \(label) | \(pct(s.found, s.findCount)) | \(pct(s.top1, s.findCount)) | \(pct(s.top3, s.findCount)) | \(mrr) | \(wrong) | \(pct(s.flaggedPartial, s.findCount)) |\(added) \(pct(s.saidNoMatch, s.missCount)) | \(pct(s.honestAnswers, s.missCount)) |"
    }

    static func header(extended: Bool) -> String {
        let addedHeader = extended ? " Every needed note shown | Newest version above older ones | Older version shown first |" : ""
        return "| | Found (any right note in the list) | Right note first | Right note in top 3 | MRR | Wrong notes shown per question | Answer flagged partial |\(addedHeader) Said \"no match\" | Honest answer (no match, or flagged partial) |"
    }

    static func divider(extended: Bool) -> String {
        extended ? "|---|---|---|---|---|---|---|---|---|---|---|---|" : "|---|---|---|---|---|---|---|---|---|"
    }

    /// The word search next to hybrid recall: the score rows (by language, by category for v2), how many notes were
    /// shown as "close in meaning", and what hybrid recall changed question by question. Used by both reports.
    static func hybridComparison(_ corpus: Corpus, _ results: [QueryResult], _ hybrid: [QueryResult]) -> [String] {
        let extended = corpus.categories != nil
        var out: [String] = []
        func line(_ text: String = "") { out.append(text) }
        func row(_ label: String, _ group: [QueryResult]) -> String { Report.row(label, group, extended: extended) }
        let header = Report.header(extended: extended)
        let divider = Report.divider(extended: extended)
        line(header)
        line(divider)
        line(row("Word search (shipping)", results))
        line(row("Hybrid", hybrid))
        line(row("Hybrid, English questions", hybrid.filter { $0.query.lang == "en" }))
        line(row("Hybrid, Polish questions", hybrid.filter { $0.query.lang == "pl" }))
        if extended {
            for category in corpus.categories ?? [] {
                line(row("`\(category)`, word search", results.filter { $0.query.tags.contains(category) }))
                line(row("`\(category)`, hybrid", hybrid.filter { $0.query.tags.contains(category) }))
            }
        }
        let answerable = hybrid.filter { !$0.shouldMiss }
        let closeShown = answerable.map(\.closeInMeaning).reduce(0, +)
        let closeOnMisses = hybrid.filter(\.shouldMiss).map(\.closeInMeaning).reduce(0, +)
        line()
        line("Notes shown as \"close in meaning\" (never as a word match): \(closeShown) on questions that have an answer, \(closeOnMisses) on questions that have none.")
        line()
        line("### What hybrid recall changed")
        line()
        var changes: [String] = []
        for (word, mixed) in zip(results, hybrid) {
            var what: [String] = []
            if word.passed != mixed.passed { what.append(mixed.passed ? "now found" : "no longer found") }
            if word.first != mixed.first { what.append(mixed.first ? "now first" : "no longer first") }
            if word.newestFirst != mixed.newestFirst, !word.olderVersions.isEmpty { what.append(mixed.newestFirst ? "newest version now above older" : "older version now above newest") }
            if word.query.needAll == true, word.allFound != mixed.allFound { what.append(mixed.allFound ? "every needed note now shown" : "a needed note no longer shown") }
            if word.partial != mixed.partial, !word.shouldMiss { what.append(mixed.partial ? "now flagged partial" : "no longer flagged partial") }
            guard !what.isEmpty else { continue }
            changes.append("- **\(word.query.id)** \"\(word.query.query)\" — \(what.joined(separator: ", ")); hybrid: \(describe(mixed))")
        }
        if changes.isEmpty { line("Nothing.") }
        changes.forEach { line($0) }
        return out
    }

    /// `source` is the test set's file name. A set with categories (v2) also gets the category
    /// table, the needed-notes and newest-version columns, and capture dates; v1's report is unchanged.
    static func markdown(_ corpus: Corpus, _ results: [QueryResult], hybrid: [QueryResult]? = nil, source: String) -> String {
        let extended = corpus.categories != nil
        var out: [String] = []
        func line(_ text: String = "") { out.append(text) }
        func row(_ label: String, _ group: [QueryResult]) -> String { Report.row(label, group, extended: extended) }
        let header = Report.header(extended: extended)
        let divider = Report.divider(extended: extended)
        let all = Score(results)

        line(extended ? "# Recall benchmark v\(corpus.version) — generated report" : "# Recall benchmark — generated report")
        line()
        line("Generated by `scripts/recall_benchmark.sh` from `docs/quality/evals/\(source)` (corpus v\(corpus.version)); do not edit by hand. Decision: `DECISIONS.md` ADR-249.")
        line()
        line("**What this measures:** the shipping word rules (`RecallMatching`, FTS5 in `SQLiteMemoryRepository`) through `RepositoryRecallService`, on the real SQLite store, with the app's limit of \(RecallBenchmarkTests.appLimit) results. \(corpus.notes.count) invented notes, \(results.count) questions.")
        line()
        line("**What it does not measure:** real users, real notes or real wording. Labels: \(corpus.labelledBy)")
        if extended {
            line()
            line("**Categories** (after LongMemEval): knowledge updates (a fact changed; the newest note must come before the older ones), temporal (when something happened, the last time it did, or what was noted in a period), multi-session (the answer needs two notes saved on different days), and abstention (`should_miss`: nothing saved answers it).")
            line()
            line("**Time:** notes are saved with their capture dates, oldest first. \(corpus.timeRules ?? "Now: \(corpus.now ?? "–").")")
            line()
            line("Recall itself takes no clock and reads no dates: it has no time filter, and it orders notes by how many question words they match, then by the FTS5 bm25 score. The capture date is not a sort key; only the fallback scan reads the newest notes first. Low scores on updates and time questions are expected. They are the starting point later recall changes are measured against, not a target.")
        }
        line()
        line("## Summary")
        line()
        line(header)
        line(divider)
        line(row("All", results))
        line(row("English questions", results.filter { $0.query.lang == "en" }))
        line(row("Polish questions", results.filter { $0.query.lang == "pl" }))
        line()
        line("Found, first, top 3, MRR, wrong notes and \"flagged partial\" count only questions that have an answer; for those, a partial flag is a false alarm, since the note does answer. \"No match\" and \"honest answer\" count only the \(all.missCount) questions that have none. A flagged partial answer still lists the notes, but says which words no note has (ADR-251).")
        if extended {
            line()
            line("\"Every needed note shown\" counts the \(all.needAllCount) questions whose answer needs all of its notes (two sessions, or every note of a period). \"Newest version above older ones\" counts the \(all.olderCount) questions with an older version (a changed fact, or an earlier time it happened): the answer is listed and no older version is above it. \"Older version shown first\" is the reverse: an older version is listed above the answer, or without it. Older versions count as wrong notes.")
            line()
            line("## By category")
            line()
            line(header)
            line(divider)
            for category in corpus.categories ?? [] {
                let group = results.filter { $0.query.tags.contains(category) }
                line(row("`\(category)` (\(group.count))", group))
                line(row("`\(category)`, English", group.filter { $0.query.lang == "en" }))
                line(row("`\(category)`, Polish", group.filter { $0.query.lang == "pl" }))
            }
        }
        if let hybrid {
            line()
            line("## Hybrid recall (off in the app), with the test embedder")
            line()
            line("The same questions through `HybridRecallService`: the word search above fused with a vector search (reciprocal rank fusion, k = 60), notes found by meaning only labelled \"close in meaning\" (at most 3), notes about the same thing newest first, and time words (\"last week\", \"wczoraj\") read as a capture-date period at the set's \"now\" (v1 has none: a day after its last note), UTC, weeks from Monday. It is off by default in the app (`HybridRecallFlag`).")
            line()
            line("**The embedder here is not a meaning model.** `HashedWordEmbedder` (tests only) hashes a note's words and their letter trigrams: it relates spellings (\"zapłaciłam\" / \"zapłacone\"), never meanings (\"live\" / \"moved\") or languages. These rows measure the fusion, recency and period steps. Apple's on-device model (`OnDeviceEmbedder`, used in the app) can't run on Linux; it is measured on a Mac by `scripts/recall_benchmark_on_device.sh` (`docs/quality/RECALL_BENCHMARK_ON_DEVICE.md`), and turning hybrid recall on waits for that run.")
            line()
            hybridComparison(corpus, results, hybrid).forEach { line($0) }
        }
        line()
        line("## By kind of question")
        line()
        line(header)
        line(divider)
        for tag in corpus.tags.keys.sorted() {
            let group = results.filter { $0.query.tags.contains(tag) }
            if !group.isEmpty { line(row("`\(tag)` (\(group.count))", group)) }
        }
        line()
        line("## Questions that failed")
        line()
        let failed = results.filter { !$0.passed }
        if failed.isEmpty { line("None.") }
        for result in failed {
            line("- **\(result.query.id)** (\(result.query.lang), \(result.query.tags.joined(separator: ", "))) \"\(result.query.query)\" — \(describe(result))")
        }
        line()
        line("## Found, but a wrong note came first")
        line()
        let late = results.filter { $0.passed && !$0.first }
        if late.isEmpty { line("None.") }
        for result in late {
            line("- **\(result.query.id)** \"\(result.query.query)\" — right note at \(result.rank.map(String.init) ?? "?"); \(describe(result))")
        }
        if extended {
            line()
            line("## Older version shown first")
            line()
            let outdated = results.filter(\.olderAbove)
            if outdated.isEmpty { line("None.") }
            for result in outdated {
                line("- **\(result.query.id)** \"\(result.query.query)\" — \(describe(result))")
            }
            line()
            line("## Not every needed note shown")
            line()
            let short = results.filter { $0.query.needAll == true && !$0.allFound }
            if short.isEmpty { line("None.") }
            for result in short {
                let missing = result.query.relevant.filter { !result.returned.contains($0) }
                line("- **\(result.query.id)** \"\(result.query.query)\" — missing \(missing.joined(separator: ", ")); \(describe(result))")
            }
        }
        line()
        line("## Answerable, but flagged as partial")
        line()
        line("The right notes are listed, but the answer says a word of the question is in no note. Usually a word the note doesn't use (\"say\", \"leave\").")
        line()
        let flagged = results.filter { !$0.shouldMiss && $0.partial }
        if flagged.isEmpty { line("None.") }
        for result in flagged {
            line("- **\(result.query.id)** \"\(result.query.query)\" — \(describe(result))")
        }
        line()
        line("## Every question")
        line()
        line("| ID | Lang | Question | Wanted | Got (first 5) | Result |")
        line("|---|---|---|---|---|---|")
        // "partial" marks an answer flagged as covering only part of the question.
        for result in results {
            var wanted = result.shouldMiss ? "no match" : result.query.relevant.joined(separator: ", ")
            if result.query.needAll == true { wanted += " (all)" }
            if !result.olderVersions.isEmpty { wanted += "; older: \(result.olderVersions.joined(separator: ", "))" }
            let got = result.returned.isEmpty ? "no match" : result.returned.prefix(5).joined(separator: ", ")
                + (result.returned.count > 5 ? " (+\(result.returned.count - 5))" : "")
            var verdict = !result.passed ? "FAIL" : result.first ? "pass" : "pass (not first)"
            if result.partial { verdict += ", partial" }
            if result.query.needAll == true, result.passed, !result.allFound { verdict += ", not all shown" }
            if result.olderAbove { verdict += ", older first" }
            line("| \(result.query.id) | \(result.query.lang) | \(result.query.query.replacingOccurrences(of: "|", with: "\\|")) | \(wanted) | \(got) | \(verdict) |")
        }
        line()
        line("## Notes")
        line()
        line(extended ? "| ID | Lang | Captured (UTC) | Text |" : "| ID | Lang | Text |")
        line(extended ? "|---|---|---|---|" : "|---|---|---|")
        for note in corpus.notes {
            let captured = extended ? " \(note.capturedAt ?? "–") |" : ""
            line("| \(note.id) | \(note.lang) |\(captured) \(note.text.replacingOccurrences(of: "|", with: "\\|")) |")
        }
        return out.joined(separator: "\n") + "\n"
    }
}
