import DoddyCore
import DoddyPersistence
import Foundation
import GRDB
import XCTest

/// Note vectors in the phone's database (`memory_vectors`, migration v25): they follow their notes, and the word
/// search doesn't change because of them.
final class SQLiteMemoryVectorTests: XCTestCase {
    private let model = EmbeddingModel(id: "test.model", version: 1)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func save(_ repo: SQLiteMemoryRepository, _ text: String, category: MemoryCategory = .other, minutesAgo: Double = 0) async throws -> MemoryRecord {
        try await repo.save(NewMemory(text: text, category: category, capturedAt: now.addingTimeInterval(-minutesAgo * 60)))
    }

    func testAVectorIsStoredReadBackAndOnlyForItsModel() async throws {
        let repo = try SQLiteMemoryRepository.inMemory()
        let note = try await save(repo, "Bike lock code is 3812")
        let stored = try await repo.storeVector([0.25, -1.5, 3], for: note.id, embeddedText: MeaningSearch.text(of: note), model: model)
        XCTAssertTrue(stored)
        var notes = try await repo.notesForMeaning(model: model, excluding: [])
        XCTAssertEqual(notes, [NoteVector(record: note, vector: [0.25, -1.5, 3])])
        // Another model, or another version of it, sees no vector: the note is embedded again.
        notes = try await repo.notesForMeaning(model: EmbeddingModel(id: "test.model", version: 2), excluding: [])
        XCTAssertEqual(notes, [NoteVector(record: note, vector: nil)])
        // The new model's vector replaces the old one: one per note.
        _ = try await repo.storeVector([1, 2], for: note.id, embeddedText: MeaningSearch.text(of: note), model: EmbeddingModel(id: "test.model", version: 2))
        let count = try await repo.vectorCount()
        XCTAssertEqual(count, 1)
    }

    func testDeletingANoteDeletesItsVectorAndDeleteAllLeavesNone() async throws {
        let repo = try SQLiteMemoryRepository.inMemory()
        let a = try await save(repo, "Gym membership costs 149 zł"), b = try await save(repo, "Dentist is Dr Lis")
        for note in [a, b] { _ = try await repo.storeVector([1, 0], for: note.id, embeddedText: MeaningSearch.text(of: note), model: model) }
        try await repo.delete(id: a.id)
        var count = try await repo.vectorCount()
        XCTAssertEqual(count, 1)
        try await repo.deleteAll()
        count = try await repo.vectorCount()
        XCTAssertEqual(count, 0)
    }

    func testCorrectingANoteDropsItsVectorAndAVectorOfOldWordsIsRefused() async throws {
        let repo = try SQLiteMemoryRepository.inMemory()
        let note = try await save(repo, "Wifi password: Maple-4410")
        let oldText = MeaningSearch.text(of: note)
        _ = try await repo.storeVector([1, 0], for: note.id, embeddedText: oldText, model: model)
        let corrected = try await repo.update(id: note.id, currentText: "Wifi password: Cedar-7782")
        var count = try await repo.vectorCount()
        XCTAssertEqual(count, 0, "the old words' vector goes with them")
        // An embedding of the old words that finishes after the correction is not kept.
        let late = try await repo.storeVector([1, 0], for: note.id, embeddedText: oldText, model: model)
        XCTAssertFalse(late)
        let fresh = try await repo.storeVector([0, 1], for: note.id, embeddedText: MeaningSearch.text(of: corrected), model: model)
        XCTAssertTrue(fresh)
        // A deleted note gets none.
        try await repo.delete(id: note.id)
        let gone = try await repo.storeVector([0, 1], for: note.id, embeddedText: MeaningSearch.text(of: corrected), model: model)
        XCTAssertFalse(gone)
        count = try await repo.vectorCount()
        XCTAssertEqual(count, 0)
    }

    func testOnlyNotesPersonalRecallMayUseAreOffered() async throws {
        let database = try DoddyDatabase.inMemory()
        let repo = SQLiteMemoryRepository(database: database)
        let kept = try await save(repo, "Boiler serviced", minutesAgo: 2)
        let secret = try await save(repo, "Safe code 4410", minutesAgo: 1)
        _ = try await SQLiteListRepository(database: database).create(name: "Boiler parts", items: ["filter"], source: .typed)
        let notes = try await repo.notesForMeaning(model: model, excluding: [secret.id])
        XCTAssertEqual(notes.map(\.record.id), [kept.id], "no list, no private note")
    }

    func testStoredVectorsDontChangeTheWordSearch() async throws {
        let repo = try SQLiteMemoryRepository.inMemory()
        for (index, text) in ["Home wifi password: Maple-4410", "Changed the home wifi password to Cedar-7782",
                              "Hasło do wifi u rodziców: Klon-3391", "Gym membership at FitPoint costs 120 zł"].enumerated() {
            _ = try await save(repo, text, minutesAgo: Double(10 - index))
        }
        let recall = RepositoryRecallService(repository: repo)
        let before = try await recall.recall("home wifi password", limit: 20)
        let hybrid = HybridRecallService(repository: repo, vectors: repo, embedder: HashedWordEmbedder())
        let indexed = try await hybrid.indexAll()
        XCTAssertEqual(indexed, 4)
        let after = try await recall.recall("home wifi password", limit: 20)
        XCTAssertEqual(before, after)
    }

    func testTheFlagIsOffUnlessTurnedOn() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "SQLiteMemoryVectorTests.\(UUID().uuidString)"))
        XCTAssertFalse(HybridRecallFlag.isOn(defaults))
        defaults.set(true, forKey: HybridRecallFlag.defaultsKey)
        XCTAssertTrue(HybridRecallFlag.isOn(defaults))
    }

    func testHybridRecallOnTheRealStorePutsTheNewerVersionFirst() async throws {
        let repo = try SQLiteMemoryRepository.inMemory()
        let old = try await save(repo, "Home wifi password: Maple-4410", minutesAgo: 60 * 24 * 200)
        let new = try await save(repo, "Changed the home wifi password to Cedar-7782", minutesAgo: 60 * 24 * 15)
        let word = try await RepositoryRecallService(repository: repo).recall("home wifi password", limit: 20)
        guard case .matches(let wordHits) = word else { return XCTFail("expected matches") }
        XCTAssertEqual(wordHits.map(\.memoryID), [old.id, new.id], "bm25 prefers the shorter, older note")
        let hybrid = HybridRecallService(repository: repo, vectors: repo, embedder: HashedWordEmbedder(), now: { [now] in now })
        let result = try await hybrid.search("home wifi password", limit: 20, excluding: [])
        guard case .matches(let found) = result.outcome else { return XCTFail("expected matches") }
        XCTAssertEqual(found.map(\.memoryID), [new.id, old.id], "newest first, the older still listed")
        let stored = try await repo.vectorCount()
        XCTAssertEqual(stored, 2, "embedded on first use")
    }
}
