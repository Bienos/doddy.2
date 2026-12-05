import DoddyCore
import XCTest

/// Hybrid recall (off by default): fusion, the close-in-meaning label, the similarity floor, recency and periods.
final class HybridRecallTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func note(_ text: String, daysAgo: Double = 0) throws -> MemoryRecord {
        try MemoryRecord(id: UUID(), rawText: text, source: .explicitText, capturedAt: t0.addingTimeInterval(-daysAgo * 86_400))
    }

    private func words(_ record: MemoryRecord, _ terms: [String]) -> MemoryCandidate {
        MemoryCandidate(record: record, matchedTerms: terms)
    }

    private let loose = MeaningThresholds(minimumSimilarity: 0.5, marginOverAverage: 0, sameThing: 0.95)

    // MARK: Fusion

    func testReciprocalRankFusionMath() {
        XCTAssertEqual(HybridRecall.rrf([1, 1], k: 60), 2.0 / 61, accuracy: 1e-12)
        XCTAssertEqual(HybridRecall.rrf([nil, 3], k: 60), 1.0 / 63, accuracy: 1e-12)
        XCTAssertEqual(HybridRecall.rrf([nil, nil], k: 60), 0)
        // Third in both lists beats first in only one: the lists agree on it.
        XCTAssertGreaterThan(HybridRecall.rrf([3, 3], k: 60), HybridRecall.rrf([1, nil], k: 60))
    }

    func testFusionPutsANoteBothListsRankAboveOneOnlyTheWordsRank() throws {
        let a = try note("Gym costs 120 a month", daysAgo: 5), b = try note("Gym bag is in the car", daysAgo: 1)
        let fused = HybridRecall.fuse(
            words: [words(b, ["gym", "bag"]), words(a, ["gym", "costs"])],
            meaning: [(a, 0.9)], vectors: [:], thresholds: loose, limit: 10)
        XCTAssertEqual(fused.map(\.record.id), [a.id, b.id])
        XCTAssertTrue(fused.allSatisfy { $0.match == .words })
    }

    func testANoteWithMoreOfTheQuestionsWordsStaysAboveOneWithFewer() throws {
        let all = try note("Numer polisy ubezpieczenia samochodu: PZU 902-118-44"), some = try note("Travel insurance policy number TRV-558")
        let fused = HybridRecall.fuse(
            words: [words(all, ["car", "insurance", "policy"]), words(some, ["insurance", "policy"])],
            meaning: [(some, 0.95)], vectors: [:], thresholds: loose, limit: 10)
        XCTAssertEqual(fused.map(\.record.id), [all.id, some.id], "meaning reorders only notes with as many words")
    }

    func testAMeaningOnlyNoteIsLabelledCloseInMeaningAndMatchesNoWord() throws {
        let found = try note("Haircut at Salon Nożyczki"), close = try note("Barber appointment next week")
        let fused = HybridRecall.fuse(words: [words(found, ["haircut"])], meaning: [(close, 0.8)], vectors: [:], thresholds: loose, limit: 10)
        XCTAssertEqual(fused.map(\.record.id), [found.id, close.id], "a tie goes to the word match")
        XCTAssertEqual(fused[1].match, .closeInMeaning)
        XCTAssertEqual(fused[1].matchedTerms, [])
        // Alone, a close-in-meaning note never makes a complete answer.
        XCTAssertTrue(RecallCoverage(question: "haircut", candidates: [fused[1]]).isPartial)
    }

    func testAtMostThreeNotesFoundByMeaningOnly() throws {
        let close = try (0..<6).map { try note("note \($0)", daysAgo: Double($0)) }
        let fused = HybridRecall.fuse(words: [], meaning: close.map { ($0, Float(0.9)) }, vectors: [:], thresholds: loose, limit: 20)
        XCTAssertEqual(fused.count, HybridRecallOptions().maxCloseInMeaning)
        XCTAssertEqual(HybridRecallOptions().maxCloseInMeaning, 3)
    }

    // MARK: Floor

    func testTheFloorAndTheMarginDecideWhichMeaningHitsTakePart() throws {
        let a = try note("a"), b = try note("b"), c = try note("c")
        let strict = MeaningThresholds(minimumSimilarity: 0.6, marginOverAverage: 0.1, sameThing: 0.95)
        // Below the floor: out.
        XCTAssertTrue(HybridRecall.meaningList([(a, 0.59), (b, 0.2), (c, 0.1)], thresholds: strict).isEmpty)
        // Above the floor but not standing out from the rest: out.
        XCTAssertTrue(HybridRecall.meaningList([(a, 0.7), (b, 0.68), (c, 0.66)], thresholds: strict).isEmpty)
        XCTAssertEqual(HybridRecall.meaningList([(a, 0.7), (b, 0.9), (c, 0.1)], thresholds: strict).map(\.record.id), [b.id, a.id])
    }

    func testAnUnrelatedQuestionStillGetsNoMatch() async throws {
        let store = FakeNotes()
        try await store.add(note("Bike lock code is 3812"))
        try await store.add(note("Dentist is Dr Lis on Wilcza street"))
        let service = HybridRecallService(repository: store, vectors: store, embedder: AxisEmbedder(), now: { [t0] in t0 })
        // No word matches and no vector reaches the floor.
        let result = try await service.search("weather forecast tomorrow", limit: 20, excluding: [])
        XCTAssertEqual(result.outcome, .noMatch)
    }

    // MARK: Recency

    func testNotesWithTheSameWordsGoNewestFirstAndTheOlderStaysBelow() throws {
        let old = try note("Home wifi password: Maple-4410", daysAgo: 200), new = try note("Changed the home wifi password to Cedar-7782", daysAgo: 15)
        let other = try note("Wifi at the parents' house: Klon-3391", daysAgo: 100)
        let ordered = [words(old, ["home", "wifi", "password"]), words(other, ["wifi"]), words(new, ["wifi", "password", "home"])]
        let result = HybridRecall.newestFirstAboutTheSameThing(ordered, vectors: [:], sameThing: 0.9)
        XCTAssertEqual(result.map(\.record.id), [new.id, old.id, other.id])
    }

    func testVectorsThatAreAlikeCountAsTheSameThing() throws {
        let old = try note("I live in Kraków", daysAgo: 270), new = try note("I moved to Gdańsk", daysAgo: 80)
        let ordered = [words(old, ["live"]), MemoryCandidate(record: new, matchedTerms: [], match: .closeInMeaning)]
        let alike: [UUID: [Float]] = [old.id: [1, 0.1], new.id: [1, 0.12]]
        XCTAssertEqual(HybridRecall.newestFirstAboutTheSameThing(ordered, vectors: alike, sameThing: 0.95).map(\.record.id), [new.id, old.id])
        let apart: [UUID: [Float]] = [old.id: [1, 0], new.id: [0, 1]]
        XCTAssertEqual(HybridRecall.newestFirstAboutTheSameThing(ordered, vectors: apart, sameThing: 0.95).map(\.record.id), [old.id, new.id])
    }

    func testRecencyNeverGroupsNotesWithoutACommonReason() throws {
        let a = try note("x", daysAgo: 9), b = try note("y", daysAgo: 1)
        let ordered = [words(a, ["car"]), words(b, ["car", "keys"])]
        XCTAssertEqual(HybridRecall.newestFirstAboutTheSameThing(ordered, vectors: [:], sameThing: 0.9).map(\.record.id), [a.id, b.id])
    }

    // MARK: Service

    func testOnlyAPeriodListsEveryNoteOfItNewestFirst() async throws {
        let store = FakeNotes()
        let inside1 = try note("Paid the gas bill", daysAgo: 1.5), inside2 = try note("Bought a charger", daysAgo: 1.2)
        let outside = try note("Paid the water bill", daysAgo: 9)
        for record in [outside, inside1, inside2] { await store.add(record) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let service = HybridRecallService(repository: store, vectors: store, embedder: AxisEmbedder(), now: { [t0] in t0 }, calendar: calendar)
        // t0 is 2027-01-15 08:00 UTC; "yesterday" is 14 January.
        let yesterday = calendar.dateInterval(of: .day, for: t0.addingTimeInterval(-86_400))!
        let expected = [inside2, inside1].filter { yesterday.contains($0.capturedAt!) }
        let result = try await service.search("What did I note yesterday?", limit: 20, excluding: [])
        XCTAssertEqual(result.period?.start, yesterday.start)
        guard case .matches(let found) = result.outcome else { return XCTFail("expected matches") }
        XCTAssertEqual(found.map(\.record.id), expected.map(\.id))
        XCTAssertTrue(found.allSatisfy { $0.match == .savedInPeriod })
        XCTAssertEqual(result.coverage?.isPartial, false, "the time words aren't missing words")
        // Words and a period: only word hits saved in it.
        let paid = try await service.search("What did I pay last week", limit: 20, excluding: [])
        XCTAssertNotNil(paid.period)
    }

    func testPrivateNotesNeverComeBackAndGetNoVector() async throws {
        let store = FakeNotes()
        let secret = try note("Passport number in the drawer"), open = try note("Passport photo booth on Marszałkowska")
        await store.add(secret)
        await store.add(open)
        let service = HybridRecallService(repository: store, vectors: store, embedder: AxisEmbedder(), now: { [t0] in t0 })
        let result = try await service.search("passport", limit: 20, excluding: [secret.id])
        guard case .matches(let found) = result.outcome else { return XCTFail("expected matches") }
        XCTAssertEqual(found.map(\.record.id), [open.id])
        let stored = await store.storedIDs()
        XCTAssertFalse(stored.contains(secret.id))
    }

    func testMissingVectorsAreFilledInSmallBatchesAndAModelChangeEmbedsAgain() async throws {
        let store = FakeNotes()
        for index in 0..<20 { try await store.add(note("passport note \(index)", daysAgo: Double(index))) }
        var options = HybridRecallOptions()
        options.backfillBatch = 5
        let v1 = HybridRecallService(repository: store, vectors: store, embedder: AxisEmbedder(), now: { [t0] in t0 }, options: options)
        _ = try await v1.search("passport", limit: 20, excluding: [])
        var count = await store.storedIDs().count
        XCTAssertEqual(count, 5)
        _ = try await v1.search("passport", limit: 20, excluding: [])
        count = await store.storedIDs().count
        XCTAssertEqual(count, 10)
        let indexed = try await v1.indexAll()
        XCTAssertEqual(indexed, 10)
        // Version 2 ignores version 1's vectors and replaces them as it goes.
        let v2 = HybridRecallService(repository: store, vectors: store, embedder: AxisEmbedder(version: 2), now: { [t0] in t0 }, options: options)
        _ = try await v2.search("passport", limit: 20, excluding: [])
        let models = await store.models()
        XCTAssertEqual(models.filter { $0.version == 2 }.count, 5)
        XCTAssertEqual(models.count, 20, "one vector per note")
    }

    // MARK: Voice reply

    func testTheVoiceReplySaysCloseInMeaningAndNeverCallsItAnExactMatch() throws {
        let close = MemoryCandidate(record: try note("I moved to Gdańsk"), matchedTerms: [], match: .closeInMeaning)
        let reply = VoiceToolReply.search(.matches([close]), question: "Where do I live?")
        XCTAssertTrue(reply.contains("[close in meaning]"))
        XCTAssertTrue(reply.contains("Never present one as an exact match."))
        let plain = VoiceToolReply.search(.matches([words(try note("I live in Kraków"), ["live"])]), question: "Where do I live?")
        XCTAssertFalse(plain.contains("close in meaning"), "the word search's reply is unchanged")
    }

    func testTheVoiceReplyNamesThePeriodAndListsItsNotes() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let start = ISO8601DateFormatter().date(from: "2026-11-23T00:00:00Z")!
        let period = RecallPeriod(start: start, end: start.addingTimeInterval(7 * 86_400), phrase: "last week")
        let saved = MemoryCandidate(record: try note("Paid the gas bill"), matchedTerms: [], match: .savedInPeriod)
        let reply = VoiceToolReply.search(HybridRecallResult(outcome: .matches([saved]), searchedWords: "What did I ?", period: period),
                                          newest: .none, calendar: calendar)
        XCTAssertTrue(reply.contains("from 2026-11-23 to 2026-11-29"), reply)
        XCTAssertTrue(reply.contains("Every note saved in that period"))
        XCTAssertTrue(reply.contains("Paid the gas bill"))
        let none = VoiceToolReply.search(HybridRecallResult(outcome: .noMatch, searchedWords: "", period: period), newest: .none, calendar: calendar)
        XCTAssertTrue(none.contains("No saved note from that period matched"))
    }
}

/// Words map to fixed directions; a text's vector is the sum of the known words in it, nil when none is known.
private struct AxisEmbedder: MemoryEmbedder {
    var version = 1
    var model: EmbeddingModel { EmbeddingModel(id: "test.axes", version: version) }
    var thresholds: MeaningThresholds { MeaningThresholds(minimumSimilarity: 0.6, marginOverAverage: 0.05, sameThing: 0.95) }
    static let axes: [String: [Float]] = [
        "passport": [1, 0, 0, 0], "bike": [0, 1, 0, 0], "lock": [0, 1, 0, 0], "dentist": [0, 0, 1, 0],
        "weather": [0, 0, 0, 1], "paid": [0.5, 0.5, 0.5, 0.5], "bill": [0.5, 0.5, 0.5, 0.5], "charger": [0, 0, 0.3, 0.7],
        "note": [0.1, 0.1, 0.1, 0.1],
    ]

    func vector(for text: String) async -> [Float]? {
        var sum: [Float] = [0, 0, 0, 0], any = false
        for word in SearchFolding.tokens(text) {
            guard let axis = Self.axes[word] else { continue }
            any = true
            for index in sum.indices { sum[index] += axis[index] }
        }
        return any ? sum : nil
    }
}

/// Notes in memory, with the word rules for search and a vector table keyed by note.
private actor FakeNotes: MemoryRepository, MemoryVectorStore {
    private var records: [MemoryRecord] = []
    private var vectors: [UUID: (model: EmbeddingModel, vector: [Float])] = [:]

    func add(_ record: MemoryRecord) { records.append(record) }
    func storedIDs() -> Set<UUID> { Set(vectors.keys) }
    func models() -> [EmbeddingModel] { vectors.values.map(\.model) }

    func notesForMeaning(model: EmbeddingModel, excluding excluded: Set<UUID>) async throws -> [NoteVector] {
        records.filter { !excluded.contains($0.id) }
            .sorted { ($0.capturedAt ?? .distantPast) > ($1.capturedAt ?? .distantPast) }
            .map { NoteVector(record: $0, vector: vectors[$0.id].flatMap { $0.model == model ? $0.vector : nil }) }
    }

    func storeVector(_ vector: [Float], for id: UUID, embeddedText: String, model: EmbeddingModel) async throws -> Bool {
        guard let record = records.first(where: { $0.id == id }), MeaningSearch.text(of: record) == embeddedText else { return false }
        vectors[id] = (model, vector)
        return true
    }

    func vectorCount() async throws -> Int { vectors.count }

    func queryNotes(_ query: String, limit: Int, excluding privateIDs: Set<UUID>) async throws -> [MemoryCandidate] {
        let terms = RecallMatching.terms(query)
        return records.filter { !privateIDs.contains($0.id) }
            .map { MemoryCandidate(record: $0, matchedTerms: RecallMatching.matchedWords(terms, in: $0.currentText)) }
            .filter { !$0.matchedTerms.isEmpty }
            .prefix(limit).map { $0 }
    }

    func query(_ query: String, limit: Int) async throws -> [MemoryCandidate] {
        try await queryNotes(query, limit: limit, excluding: [])
    }

    func save(_ draft: NewMemory) async throws -> MemoryRecord { throw DoddyError.capabilityUnavailable(.memoryStorage) }
    func list(limit: Int?) async throws -> [MemoryRecord] { records }
    func update(id: UUID, currentText: String) async throws -> MemoryRecord { throw DoddyError.capabilityUnavailable(.memoryStorage) }
    func delete(id: UUID) async throws { records.removeAll { $0.id == id } }
    func deleteAll() async throws { records = [] }
    func export() async throws -> Data { Data() }
}
