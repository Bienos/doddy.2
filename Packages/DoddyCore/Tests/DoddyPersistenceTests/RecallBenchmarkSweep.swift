import DoddyCore
import Foundation
import XCTest

// The pieces of the on-device recall benchmark (`RecallBenchmarkOnDeviceTests`, macOS only) that don't need Apple's
// model, so they compile and are tested on Linux too: a vector cache that lets one embedder be tried at many
// thresholds, the threshold sweep, the decision rule for turning hybrid recall on, and the similarity summary.

/// Remembers every vector an embedder made, by text, so a sweep embeds each note and question once.
actor VectorCache {
    private let base: any MemoryEmbedder
    private var vectors: [String: [Float]?] = [:]

    init(_ base: any MemoryEmbedder) { self.base = base }

    func vector(for text: String) async -> [Float]? {
        if let known = vectors[text] { return known }
        let made = await base.vector(for: text)
        vectors[text] = made
        return made
    }

    /// Texts the model couldn't read (it returned nil).
    var unreadable: [String] { vectors.filter { $0.value == nil }.map(\.key).sorted() }
}

/// The cached embedder at other thresholds. Same model id, so hybrid recall treats its vectors as the base model's.
struct SweepEmbedder: MemoryEmbedder {
    let cache: VectorCache
    let model: EmbeddingModel
    let thresholds: MeaningThresholds

    func vector(for text: String) async -> [Float]? { await cache.vector(for: text) }
}

/// One point of the sweep: both test sets through hybrid recall at one similarity floor and margin.
struct SweepPoint {
    let floor: Float
    let margin: Float
    let v1: [QueryResult]
    let v2: [QueryResult]
}

enum RecallSweep {
    /// The floors and margins the report tries. The shipping values (0.5, 0.08) are among them.
    static let floors: [Float] = [0.3, 0.35, 0.4, 0.45, 0.5, 0.55, 0.6, 0.65, 0.7]
    static let margins: [Float] = [0, 0.04, 0.08, 0.12, 0.16]

    static func run(
        v1: Corpus, v2: Corpus, cache: VectorCache, model: EmbeddingModel, sameThing: Float,
        floors: [Float] = floors, margins: [Float] = margins
    ) async throws -> [SweepPoint] {
        var points: [SweepPoint] = []
        for floor in floors {
            for margin in margins {
                let embedder = SweepEmbedder(
                    cache: cache, model: model,
                    thresholds: MeaningThresholds(minimumSimilarity: floor, marginOverAverage: margin, sameThing: sameThing))
                points.append(SweepPoint(
                    floor: floor, margin: margin,
                    v1: try await RecallBenchmarkTests.run(v1, hybrid: true, embedder: embedder),
                    v2: try await RecallBenchmarkTests.run(v2, hybrid: true, embedder: embedder)))
            }
        }
        return points
    }

    /// Questions answered with a right note first; a question with no answer counts when the answer is honest.
    static func firstCount(_ results: [QueryResult]) -> Int { results.filter(\.first).count }

    /// The owner's rule for turning hybrid recall on (`docs/implementation/MEANING_SEARCH_STATUS.md`): on test set v1
    /// no fewer questions put a right note first than with the word search, and on v2 more do.
    static func meetsRule(wordV1: [QueryResult], wordV2: [QueryResult], hybridV1: [QueryResult], hybridV2: [QueryResult]) -> Bool {
        firstCount(hybridV1) >= firstCount(wordV1) && firstCount(hybridV2) > firstCount(wordV2)
    }

    /// The sweep as a Markdown table, one row per floor and margin; `shipping` marks the app's values.
    static func table(_ points: [SweepPoint], wordV1: [QueryResult], wordV2: [QueryResult], shipping: MeaningThresholds) -> [String] {
        func pct(_ part: Int, _ whole: Int) -> String { Report.pct(part, whole) }
        func fmt(_ value: Float) -> String { String(format: "%.2f", value) }
        var out = [
            "| Floor | Margin | v1 right note first | v1 found | v2 right note first | v2 found | v2 newest version above older | v2 every needed note shown | v2 honest on no-answer questions | \"Close in meaning\" on no-answer questions (v1 + v2) | Meets the rule |",
            "|---|---|---|---|---|---|---|---|---|---|---|",
        ]
        func line(_ label: (String, String), v1: [QueryResult], v2: [QueryResult], rule: String) -> String {
            let s1 = Score(v1), s2 = Score(v2)
            let close = (v1 + v2).filter(\.shouldMiss).map(\.closeInMeaning).reduce(0, +)
            return "| \(label.0) | \(label.1) | \(pct(firstCount(v1), v1.count)) | \(pct(s1.found, s1.findCount)) | \(pct(firstCount(v2), v2.count)) | \(pct(s2.found, s2.findCount)) | \(pct(s2.newestFirst, s2.olderCount)) | \(pct(s2.allFound, s2.needAllCount)) | \(pct(s2.honestAnswers, s2.missCount)) | \(close) | \(rule) |"
        }
        out.append(line(("word search", "(shipping)"), v1: wordV1, v2: wordV2, rule: "–"))
        for point in points {
            let isShipping = point.floor == shipping.minimumSimilarity && point.margin == shipping.marginOverAverage
            let rule = meetsRule(wordV1: wordV1, wordV2: wordV2, hybridV1: point.v1, hybridV2: point.v2) ? "yes" : "no"
            let floor = isShipping ? "**\(fmt(point.floor))**" : fmt(point.floor)
            let margin = isShipping ? "**\(fmt(point.margin))** (app)" : fmt(point.margin)
            out.append(line((floor, margin), v1: point.v1, v2: point.v2, rule: rule))
        }
        return out
    }

    /// How similar the question is to its right notes and to every other note, as p10 / median / p90. The floor should
    /// sit above most "other" values and below most "right" ones; if the two overlap, no floor separates them.
    static func similarities(_ corpus: Corpus, cache: VectorCache) async -> (right: [Float], other: [Float]) {
        var noteVectors: [String: [Float]] = [:]
        for note in corpus.notes {
            if let vector = await cache.vector(for: String(note.text.prefix(MeaningSearch.maxCharacters))) { noteVectors[note.id] = vector }
        }
        var right: [Float] = [], other: [Float] = []
        for query in corpus.queries {
            guard let q = await cache.vector(for: query.query.trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
            for note in corpus.notes {
                guard let vector = noteVectors[note.id] else { continue }
                let similarity = MeaningSearch.cosine(q, vector)
                if query.relevant.contains(note.id) { right.append(similarity) } else { other.append(similarity) }
            }
        }
        return (right, other)
    }

    static func percentiles(_ values: [Float]) -> String {
        guard !values.isEmpty else { return "–" }
        let sorted = values.sorted()
        func at(_ p: Double) -> String { String(format: "%.2f", sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))]) }
        return "\(at(0.1)) / \(at(0.5)) / \(at(0.9)) (n = \(values.count))"
    }
}

/// `docs/quality/RECALL_BENCHMARK_ON_DEVICE.md`: both test sets through hybrid recall with one embedder at the app's
/// thresholds, next to the word search, then the threshold sweep and the similarity summary. Written by
/// `scripts/recall_benchmark_on_device.sh` with Apple's model; the Linux test builds it with the test embedder only to
/// check the machinery.
enum OnDeviceReport {
    static func markdown(
        base: any MemoryEmbedder, about: [String], floors: [Float] = RecallSweep.floors, margins: [Float] = RecallSweep.margins
    ) async throws -> String {
        let v1 = try Corpus.load(RecallBenchmarkTests.corpusURL)
        let v2 = try Corpus.load(RecallBenchmarkTests.corpusV2URL)
        let cache = VectorCache(base)
        let shipping = base.thresholds
        let atShipping = SweepEmbedder(cache: cache, model: base.model, thresholds: shipping)
        let wordV1 = try await RecallBenchmarkTests.run(v1)
        let wordV2 = try await RecallBenchmarkTests.run(v2)
        let hybridV1 = try await RecallBenchmarkTests.run(v1, hybrid: true, embedder: atShipping)
        let hybridV2 = try await RecallBenchmarkTests.run(v2, hybrid: true, embedder: atShipping)
        let points = try await RecallSweep.run(
            v1: v1, v2: v2, cache: cache, model: base.model, sameThing: shipping.sameThing, floors: floors, margins: margins)
        let simV1 = await RecallSweep.similarities(v1, cache: cache)
        let simV2 = await RecallSweep.similarities(v2, cache: cache)
        let unreadable = await cache.unreadable
        let meets = RecallSweep.meetsRule(wordV1: wordV1, wordV2: wordV2, hybridV1: hybridV1, hybridV2: hybridV2)
        func fmt(_ value: Float) -> String { String(format: "%.2f", value) }

        var out: [String] = []
        func line(_ text: String = "") { out.append(text) }
        line("# Recall benchmark with Apple's on-device model — generated report")
        line()
        line("Generated by `scripts/recall_benchmark_on_device.sh` (macOS) from `docs/quality/evals/recall_golden_v1.json` and `recall_golden_v2.json`; do not edit by hand. How to read it and what decides turning hybrid recall on: `docs/implementation/MEANING_SEARCH_STATUS.md`.")
        line()
        line("**What this measures:** the same questions as `RECALL_BENCHMARK.md` (v1) and `RECALL_BENCHMARK_V2.md` (v2), through `HybridRecallService` (off in the app, `HybridRecallFlag`) with the embedder below instead of the Linux test embedder, on the real SQLite store, limit \(RecallBenchmarkTests.appLimit). Invented notes and questions, not real users. A Mac runs Apple's model with the same API as the iPhone, but this is not a run on a phone.")
        line()
        about.forEach { line("- \($0)") }
        line("- Model id stored with the vectors: `\(base.model.id)` v\(base.model.version).")
        line("- App thresholds: similarity floor \(fmt(shipping.minimumSimilarity)), margin over the average \(fmt(shipping.marginOverAverage)), \"same thing\" \(fmt(shipping.sameThing)).")
        let listed = unreadable.prefix(10).map { "\"\($0)\"" }.joined(separator: ", ") + (unreadable.count > 10 ? ", …" : "")
        line("- Texts the model returned no vector for: \(unreadable.count)\(unreadable.isEmpty ? "" : " (\(listed))").")
        line()
        line("## Decision")
        line()
        line("The rule: turn hybrid recall on only if, on v1, no fewer questions put a right note first than with the word search, and on v2 more do. A question with no answer counts as \"first\" when the answer is honest (no match, or flagged partial).")
        line()
        line("| | Word search | Hybrid, app thresholds |")
        line("|---|---|---|")
        line("| v1 right note first | \(Report.pct(RecallSweep.firstCount(wordV1), wordV1.count)) | \(Report.pct(RecallSweep.firstCount(hybridV1), hybridV1.count)) |")
        line("| v2 right note first | \(Report.pct(RecallSweep.firstCount(wordV2), wordV2.count)) | \(Report.pct(RecallSweep.firstCount(hybridV2), hybridV2.count)) |")
        line()
        line("**At the app's thresholds the rule is \(meets ? "met" : "not met").** The sweep below shows which other floors and margins meet it; changing a threshold is a code change, made on purpose.")
        let sets: [(String, Corpus, [QueryResult], [QueryResult])] = [
            ("v1 (finding a note)", v1, wordV1, hybridV1),
            ("v2 (updates, time, two notes, no answer)", v2, wordV2, hybridV2),
        ]
        for (name, corpus, word, hybrid) in sets {
            line()
            line("## Test set \(name), app thresholds")
            line()
            Report.hybridComparison(corpus, word, hybrid).forEach { line($0) }
        }
        line()
        line("## Threshold sweep")
        line()
        line("Hybrid recall at each similarity floor and margin over the average (\"same thing\" stays \(fmt(shipping.sameThing))); the bold row is the app's. A lower floor finds more notes by meaning and shows more of them on questions that have no answer.")
        line()
        RecallSweep.table(points, wordV1: wordV1, wordV2: wordV2, shipping: shipping).forEach { line($0) }
        line()
        line("## How similar questions are to notes")
        line()
        line("Cosine similarity between each question (the whole question, time words included) and its right notes, and every other note: p10 / median / p90. A good floor sits above most \"other\" values and below most \"right\" ones.")
        line()
        line("| Test set | Right notes | Other notes |")
        line("|---|---|---|")
        line("| v1 | \(RecallSweep.percentiles(simV1.right)) | \(RecallSweep.percentiles(simV1.other)) |")
        line("| v2 | \(RecallSweep.percentiles(simV2.right)) | \(RecallSweep.percentiles(simV2.other)) |")
        return out.joined(separator: "\n") + "\n"
    }
}

/// The on-device report's machinery, checked on Linux with the test embedder (Apple's model can't run here).
final class RecallBenchmarkSweepTests: XCTestCase {
    /// The cache and the swept thresholds change nothing: at the embedder's own thresholds the sweep gives exactly the
    /// hybrid run the normal benchmark makes.
    func testSweepAtTheEmbeddersThresholdsMatchesTheHybridRun() async throws {
        let base = HashedWordEmbedder()
        let v1 = try Corpus.load(RecallBenchmarkTests.corpusURL)
        let v2 = try Corpus.load(RecallBenchmarkTests.corpusV2URL)
        let points = try await RecallSweep.run(
            v1: v1, v2: v2, cache: VectorCache(base), model: base.model, sameThing: base.thresholds.sameThing,
            floors: [base.thresholds.minimumSimilarity], margins: [base.thresholds.marginOverAverage])
        XCTAssertEqual(points.count, 1)
        let plainV1 = try await RecallBenchmarkTests.run(v1, hybrid: true)
        let plainV2 = try await RecallBenchmarkTests.run(v2, hybrid: true)
        XCTAssertEqual(points[0].v1.map(\.returned), plainV1.map(\.returned))
        XCTAssertEqual(points[0].v2.map(\.returned), plainV2.map(\.returned))
        XCTAssertEqual(points[0].v1.map(\.closeInMeaning), plainV1.map(\.closeInMeaning))
    }

    func testDecisionRuleNeedsNoV1LossAndAV2Gain() {
        let q = Query(id: "q", lang: "en", query: "x", relevant: ["a"], tags: ["exact"])
        let right = QueryResult(query: q, returned: ["a"], partial: false)
        let wrongFirst = QueryResult(query: q, returned: ["b", "a"], partial: false)
        let word = [right, wrongFirst]
        XCTAssertEqual(RecallSweep.firstCount(word), 1)
        XCTAssertTrue(RecallSweep.meetsRule(wordV1: word, wordV2: word, hybridV1: word, hybridV2: [right, right]))
        XCTAssertFalse(RecallSweep.meetsRule(wordV1: word, wordV2: word, hybridV1: word, hybridV2: word), "v2 must improve")
        XCTAssertFalse(
            RecallSweep.meetsRule(wordV1: word, wordV2: word, hybridV1: [wrongFirst, wrongFirst], hybridV2: [right, right]),
            "v1 may not lose a right-note-first")
    }

    func testReportHasEverySection() async throws {
        let base = HashedWordEmbedder()
        let report = try await OnDeviceReport.markdown(
            base: base, about: ["Test embedder."],
            floors: [base.thresholds.minimumSimilarity], margins: [base.thresholds.marginOverAverage])
        for heading in ["## Decision", "## Test set v1", "## Test set v2", "## Threshold sweep", "## How similar questions are to notes"] {
            XCTAssertTrue(report.contains(heading), heading)
        }
        XCTAssertTrue(report.contains("(app) |"), "the app's thresholds are marked in the sweep")
        XCTAssertTrue(report.contains("- Test embedder."))
        XCTAssertTrue(report.hasSuffix("|\n"))
    }
}
