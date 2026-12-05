import DoddyCore
import Foundation
import GRDB

/// Note vectors for hybrid recall (off by default), in the same file as the notes (`memory_vectors`). A vector is
/// derived from a note's current words: deleting the note deletes it (foreign key, ON DELETE CASCADE), changing the
/// words deletes it (trigger), and it is never exported, backed up or sent anywhere (DOD-11).
extension SQLiteMemoryRepository: MemoryVectorStore {
    /// The table and its trigger, made by migration "v25_memory_vectors" in `DoddyDatabase.migrator`. Shipped
    /// migrations are frozen: never edit this SQL once merged; change the table with a new migration.
    static func createMemoryVectors(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE memory_vectors (
                memory_id TEXT PRIMARY KEY NOT NULL REFERENCES memories(id) ON DELETE CASCADE,
                model_id TEXT NOT NULL CHECK (length(model_id) > 0),
                model_version INTEGER NOT NULL,
                dimension INTEGER NOT NULL CHECK (dimension > 0),
                vector BLOB NOT NULL CHECK (length(vector) = dimension * 4),
                created_at_ms INTEGER NOT NULL
            ) WITHOUT ROWID;
            CREATE TRIGGER memory_vectors_follow_words AFTER UPDATE OF current_text ON memories
            WHEN old.current_text IS NOT new.current_text
            BEGIN
                DELETE FROM memory_vectors WHERE memory_id = new.id;
            END;
            """)
    }

    public func notesForMeaning(model: EmbeddingModel, excluding excluded: Set<UUID>) async throws -> [NoteVector] {
        let ids = String(decoding: try JSONEncoder().encode(excluded.map(\.uuidString)), as: UTF8.self)
        return try await dbQueue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT m.*, v.dimension AS vector_dimension, v.vector AS vector_blob FROM memories m
                LEFT JOIN memory_vectors v ON v.memory_id = m.id AND v.model_id = ? AND v.model_version = ?
                WHERE m.category != ? AND m.source != ? AND m.id NOT IN (SELECT value FROM json_each(?))
                ORDER BY m.captured_at_ms DESC, m.rowid DESC
                """, arguments: [model.id, model.version, MemoryCategory.list.rawValue, MemorySource.sampleFixture.rawValue, ids]
            ).compactMap { row -> NoteVector? in
                let record = try Self.record(from: row)
                guard record.source.isEligibleForPersonalRecall, !record.currentText.allSatisfy(\.isWhitespace) else { return nil }
                let vector = (row["vector_blob"] as Data?).flatMap { data in
                    (row["vector_dimension"] as Int?).flatMap { VectorCoding.vector(data, dimension: $0) }
                }
                return NoteVector(record: record, vector: vector)
            }
        }
    }

    public func storeVector(_ vector: [Float], for id: UUID, embeddedText: String, model: EmbeddingModel) async throws -> Bool {
        guard !vector.isEmpty, vector.allSatisfy(\.isFinite) else { return false }
        let data = VectorCoding.data(vector)
        let created = EpochMilliseconds.truncated(Date())
        return try await dbQueue.write { db in
            // Only for the words that were embedded: a note corrected or deleted meanwhile gets nothing.
            guard let record = try Row.fetchOne(db, sql: "SELECT * FROM memories WHERE id = ?", arguments: [id.uuidString])
                .map(Self.record(from:)), MeaningSearch.text(of: record) == embeddedText
            else { return false }
            try db.execute(sql: """
                INSERT INTO memory_vectors (memory_id, model_id, model_version, dimension, vector, created_at_ms)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(memory_id) DO UPDATE SET model_id = excluded.model_id, model_version = excluded.model_version,
                    dimension = excluded.dimension, vector = excluded.vector, created_at_ms = excluded.created_at_ms
                """, arguments: [id.uuidString, model.id, model.version, vector.count, data, created])
            // Read back before it counts as stored.
            guard let stored = try Row.fetchOne(db, sql: "SELECT * FROM memory_vectors WHERE memory_id = ?", arguments: [id.uuidString]),
                  stored["model_id"] as String == model.id, stored["model_version"] as Int == model.version,
                  stored["vector"] as Data == data
            else { throw MemoryStoreError.verificationFailed }
            return true
        }
    }

    public func vectorCount() async throws -> Int {
        try await dbQueue.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM memory_vectors") ?? 0 }
    }
}
