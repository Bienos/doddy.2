import Foundation

// Hybrid recall (off by default, `HybridRecallFlag`): the word search and a meaning search over the same notes, fused,
// with the newer of two notes about the same thing first and time words read as dates. Each step is plain enough to
// say in one sentence to the person (DOD-02):
// 1. Words: the shipping word search (`queryNotes`, FTS5 bm25 + `RecallMatching`), unchanged.
// 2. Meaning: every eligible note's stored vector against the question's vector; only notes at or above the model's
//    similarity floor (and standing out from the rest) take part, so an unrelated question still gets "no match".
// 3. Fusion: reciprocal rank fusion. Each note scores 1/(k + rank) in each list it is in, summed. k = 60, the value
//    Cormack, Clarke and Büttcher (SIGIR 2009) found close to best across very different runs: it uses ranks only, so
//    a bm25 score and a cosine never have to be put on one scale, and a note that both lists rank well beats one only
//    a single list ranks first. No weights were fitted to the benchmark. The fused score orders notes that match the
//    same number of question words; a note with more of them stays first, as in the word search (exact before
//    suggested, DOD-02). Pure fusion across that line put an English note matching two of three words above the
//    Polish note matching all three in recall benchmark v1, because the test embedder can't cross languages.
// 4. A note only the meaning search found is labelled `closeInMeaning` and never counts as a word match: the screen
//    and the voice reply say "close in meaning, check it's the one", not "found". At most `maxCloseInMeaning` of them,
//    after every word match.
// 5. Recency: notes about the same thing (they match exactly the same question words, or their vectors are at least
//    the model's `sameThing` similarity) are kept together at the place of the best-ranked one, newest first, so a
//    changed fact shows its newest version with the older ones still visible below it.
// 6. Time words ("last week", "wczoraj") become a filter on capture dates (`RecallTimePhrase`).

/// A recall answer with what it was searched for, so the screen and the voice reply can say it honestly.
public struct HybridRecallResult: Equatable, Sendable {
    public let outcome: RecallOutcome
    /// The question without its time words; whether the answer covers it (`RecallCoverage`) is judged on these.
    public let searchedWords: String
    /// The period the question named, if any; only notes saved in it were searched.
    public let period: RecallPeriod?

    public init(outcome: RecallOutcome, searchedWords: String, period: RecallPeriod?) {
        self.outcome = outcome
        self.searchedWords = searchedWords
        self.period = period
    }

    /// Notes covering the whole question (`RecallCoverage`) over the searched words. Close-in-meaning notes cover none.
    public var coverage: RecallCoverage? {
        guard case .matches(let candidates) = outcome else { return nil }
        return RecallCoverage(question: searchedWords, candidates: candidates)
    }
}

public struct HybridRecallOptions: Equatable, Sendable {
    /// The reciprocal-rank-fusion constant (see above).
    public var rrfK: Double = 60
    /// Notes found by meaning only, at most.
    public var maxCloseInMeaning = 3
    /// Notes without a vector embedded per search, so a large backlog never holds up an answer.
    public var backfillBatch = 16
    /// How many word hits are read before a period filter, so the filter can't leave too few.
    public var periodCandidates = 500

    public init() {}
}

public enum HybridRecall {
    /// Reciprocal rank fusion of 1-based ranks.
    public static func rrf(_ ranks: [Int?], k: Double) -> Double {
        ranks.compactMap { $0 }.reduce(0) { $0 + 1 / (k + Double($1)) }
    }

    /// The meaning list: notes at or above the floor that stand out from the average, most similar first (ties: newer
    /// first). `scored` holds every note searched, so the average is over all of them.
    public static func meaningList(_ scored: [(record: MemoryRecord, similarity: Float)], thresholds: MeaningThresholds) -> [(record: MemoryRecord, similarity: Float)] {
        guard !scored.isEmpty else { return [] }
        let average = scored.map(\.similarity).reduce(0, +) / Float(scored.count)
        return scored
            .filter { $0.similarity >= thresholds.minimumSimilarity && $0.similarity - average >= thresholds.marginOverAverage }
            .sorted { ($0.similarity, $0.record.capturedAt ?? .distantPast) > ($1.similarity, $1.record.capturedAt ?? .distantPast) }
    }

    /// Fuses the word hits (in their order) with the meaning list, labels meaning-only notes, applies recency, and
    /// cuts to `limit`. `vectors` holds the notes' vectors for the same-thing check.
    public static func fuse(
        words: [MemoryCandidate], meaning: [(record: MemoryRecord, similarity: Float)], vectors: [UUID: [Float]],
        thresholds: MeaningThresholds, options: HybridRecallOptions = .init(), limit: Int
    ) -> [MemoryCandidate] {
        guard limit > 0 else { return [] }
        var wordRank: [UUID: Int] = [:]
        for (index, candidate) in words.enumerated() where wordRank[candidate.memoryID] == nil { wordRank[candidate.memoryID] = index + 1 }
        var meaningRank: [UUID: Int] = [:]
        for (index, hit) in meaning.enumerated() where meaningRank[hit.record.id] == nil { meaningRank[hit.record.id] = index + 1 }

        var pool = words.filter { wordRank[$0.memoryID] != nil }
        var seen = Set(pool.map(\.memoryID))
        let meaningOnly = meaning.filter { !seen.contains($0.record.id) }.prefix(max(0, options.maxCloseInMeaning))
        for hit in meaningOnly where seen.insert(hit.record.id).inserted {
            pool.append(MemoryCandidate(record: hit.record, matchedTerms: [], match: .closeInMeaning))
        }
        let ordered = pool.enumerated().sorted { lhs, rhs in
            // A note with more of the question's words stays above one with fewer, as in the word search: meaning
            // reorders notes that match as many words, and close-in-meaning notes (no word) come after every word match.
            if lhs.element.matchedTerms.count != rhs.element.matchedTerms.count {
                return lhs.element.matchedTerms.count > rhs.element.matchedTerms.count
            }
            let a = rrf([wordRank[lhs.element.memoryID], meaningRank[lhs.element.memoryID]], k: options.rrfK)
            let b = rrf([wordRank[rhs.element.memoryID], meaningRank[rhs.element.memoryID]], k: options.rrfK)
            if a != b { return a > b }
            // A tie (one list each, same rank): the word match first, then the original order.
            let aWords = lhs.element.match == .words, bWords = rhs.element.match == .words
            if aWords != bWords { return aWords }
            return lhs.offset < rhs.offset
        }.map(\.element)
        return Array(newestFirstAboutTheSameThing(ordered, vectors: vectors, sameThing: thresholds.sameThing).prefix(limit))
    }

    /// Recency (step 5). Each note joins the group of the first earlier note it is about the same thing as; groups stay
    /// where their best-ranked note was, and inside a group the newest capture date comes first.
    public static func newestFirstAboutTheSameThing(
        _ ordered: [MemoryCandidate], vectors: [UUID: [Float]], sameThing: Float
    ) -> [MemoryCandidate] {
        var groups: [[MemoryCandidate]] = []
        for candidate in ordered {
            if let index = groups.firstIndex(where: { aboutTheSameThing($0[0], candidate, vectors: vectors, sameThing: sameThing) }) {
                groups[index].append(candidate)
            } else {
                groups.append([candidate])
            }
        }
        return groups.flatMap { group in
            group.enumerated().sorted { lhs, rhs in
                let a = lhs.element.record.capturedAt ?? .distantPast, b = rhs.element.record.capturedAt ?? .distantPast
                return a != b ? a > b : lhs.offset < rhs.offset
            }.map(\.element)
        }
    }

    /// Same question words matched (and at least one), or vectors at least `sameThing` alike.
    public static func aboutTheSameThing(
        _ a: MemoryCandidate, _ b: MemoryCandidate, vectors: [UUID: [Float]], sameThing: Float
    ) -> Bool {
        if !a.matchedTerms.isEmpty, Set(a.matchedTerms) == Set(b.matchedTerms) { return true }
        guard let va = vectors[a.memoryID], let vb = vectors[b.memoryID] else { return false }
        return MeaningSearch.cosine(va, vb) >= sameThing
    }
}

/// Recall through `HybridRecall`. Vectors are read from (and missing ones written to) the phone's database; the
/// question is embedded on the phone. Nothing here sends anything anywhere (DOD-11).
public struct HybridRecallService: RecallService {
    private let repository: any MemoryRepository
    private let vectors: any MemoryVectorStore
    private let embedder: any MemoryEmbedder
    private let now: @Sendable () -> Date
    private let calendar: Calendar
    private let options: HybridRecallOptions

    public init(
        repository: any MemoryRepository, vectors: any MemoryVectorStore, embedder: any MemoryEmbedder,
        now: @escaping @Sendable () -> Date = Date.init, calendar: Calendar = .current, options: HybridRecallOptions = .init()
    ) {
        self.repository = repository
        self.vectors = vectors
        self.embedder = embedder
        self.now = now
        self.calendar = calendar
        self.options = options
    }

    public func recall(_ question: String, limit: Int) async throws -> RecallOutcome {
        try await search(question, limit: limit, excluding: []).outcome
    }

    public func recall(_ question: String, limit: Int, excluding privateIDs: Set<UUID>) async throws -> RecallOutcome {
        try await search(question, limit: limit, excluding: privateIDs).outcome
    }

    public func search(_ question: String, limit: Int, excluding privateIDs: Set<UUID>) async throws -> HybridRecallResult {
        let reading = RecallTimePhrase.read(question, now: now(), calendar: calendar)
        let period = reading?.period
        let words = reading?.remainder ?? question
        guard limit > 0 else { return HybridRecallResult(outcome: .noMatch, searchedWords: words, period: period) }
        func result(_ candidates: [MemoryCandidate]) -> HybridRecallResult {
            let kept = candidates.filter { !privateIDs.contains($0.memoryID) }
            return HybridRecallResult(outcome: kept.isEmpty ? .noMatch : .matches(kept), searchedWords: words, period: period)
        }

        let hasWords = !RecallMatching.terms(words).isEmpty
        var wordHits: [MemoryCandidate] = []
        if hasWords {
            wordHits = try await repository.queryNotes(words, limit: period == nil ? limit : max(limit, options.periodCandidates), excluding: privateIDs)
                .filter { !$0.matchedTerms.isEmpty && $0.record.category != .list && $0.record.source.isEligibleForPersonalRecall }
            if let period { wordHits = wordHits.filter { period.contains($0.record.capturedAt) } }
        }
        try Task.checkCancellation()

        var notes = try await vectors.notesForMeaning(model: embedder.model, excluding: privateIDs)
        if let period { notes = notes.filter { period.contains($0.record.capturedAt) } }
        // Only a period was asked ("What did I note yesterday?"): every note of it, newest first.
        if !hasWords, period != nil {
            let inPeriod = notes.map(\.record).sorted { ($0.capturedAt ?? .distantPast) > ($1.capturedAt ?? .distantPast) }
            return result(inPeriod.prefix(limit).map { MemoryCandidate(record: $0, matchedTerms: [], match: .savedInPeriod) })
        }

        notes = try await backfill(notes)
        let trimmed = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3, let query = await embedder.vector(for: trimmed) else {
            // The model can't read the question: the word hits alone, with recency.
            return result(HybridRecall.fuse(words: wordHits, meaning: [], vectors: Self.byID(notes), thresholds: embedder.thresholds, options: options, limit: limit))
        }
        try Task.checkCancellation()
        let scored = notes.compactMap { note in note.vector.map { (record: note.record, similarity: MeaningSearch.cosine(query, $0)) } }
        let meaning = HybridRecall.meaningList(scored, thresholds: embedder.thresholds)
        return result(HybridRecall.fuse(
            words: wordHits, meaning: Array(meaning.prefix(limit)), vectors: Self.byID(notes),
            thresholds: embedder.thresholds, options: options, limit: limit))
    }

    /// Embeds up to `backfillBatch` notes that have no vector for this model yet and stores them; returns the notes
    /// with the new vectors filled in. A note the model can't read stays without one.
    private func backfill(_ notes: [NoteVector]) async throws -> [NoteVector] {
        var budget = options.backfillBatch
        var filled = notes
        for index in filled.indices where filled[index].vector == nil && budget > 0 {
            budget -= 1
            try Task.checkCancellation()
            let record = filled[index].record
            let text = MeaningSearch.text(of: record)
            guard let vector = await embedder.vector(for: text) else { continue }
            if try await vectors.storeVector(vector, for: record.id, embeddedText: text, model: embedder.model) {
                filled[index] = NoteVector(record: record, vector: vector)
            }
        }
        return filled
    }

    /// Embeds one note right after it was saved, so the search doesn't have to. Errors are the caller's to ignore:
    /// a note without a vector is embedded later, and the word search finds it either way.
    @discardableResult
    public func index(_ record: MemoryRecord) async throws -> Bool {
        guard record.category != .list, record.source.isEligibleForPersonalRecall else { return false }
        let text = MeaningSearch.text(of: record)
        guard !text.allSatisfy(\.isWhitespace), let vector = await embedder.vector(for: text) else { return false }
        return try await vectors.storeVector(vector, for: record.id, embeddedText: text, model: embedder.model)
    }

    /// Embeds every note still without a vector (tests, and a quiet moment in the app). Returns how many were stored.
    @discardableResult
    public func indexAll(excluding privateIDs: Set<UUID> = []) async throws -> Int {
        var count = 0
        for note in try await vectors.notesForMeaning(model: embedder.model, excluding: privateIDs) where note.vector == nil {
            try Task.checkCancellation()
            if try await index(note.record) { count += 1 }
        }
        return count
    }

    private static func byID(_ notes: [NoteVector]) -> [UUID: [Float]] {
        var map: [UUID: [Float]] = [:]
        for note in notes { if let vector = note.vector { map[note.record.id] = vector } }
        return map
    }
}
