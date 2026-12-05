import Foundation

// Meaning in recall (decision in the PR "Meaning in voice recall", 5 Dec 2026). Every saved note can keep one
// vector made on this iPhone by a `MemoryEmbedder`. The vectors live only in the phone's database (`memory_vectors`),
// next to the note they belong to: deleting the note deletes its vector, changing its words drops it, and nothing
// sends them anywhere (DOD-11). They are derived data, so backups and exports leave them out; a restored or
// re-worded note is embedded again the next time recall needs it.

/// Which model made a vector. A vector is only compared with vectors of the same id and version; after a model
/// change the old ones are ignored and replaced one by one as notes are embedded again.
public struct EmbeddingModel: Hashable, Sendable {
    public let id: String
    public let version: Int

    public init(id: String, version: Int) {
        self.id = id
        self.version = version
    }
}

/// How similar is "close" depends on the model: a contextual model puts unrelated sentences fairly close together,
/// a bag of words doesn't. So the thresholds belong to the embedder, never to the search.
public struct MeaningThresholds: Equatable, Sendable {
    /// A note found by meaning only is shown when its similarity to the question is at least this…
    public let minimumSimilarity: Float
    /// …and stands out from the notes searched by this much.
    public let marginOverAverage: Float
    /// Two found notes this similar to each other are "about the same thing", so the newer one goes first.
    public let sameThing: Float

    public init(minimumSimilarity: Float, marginOverAverage: Float, sameThing: Float) {
        self.minimumSimilarity = minimumSimilarity
        self.marginOverAverage = marginOverAverage
        self.sameThing = sameThing
    }

    /// The values Find by meaning has used since ADR-227 for Apple's contextual model, plus a strict "same thing".
    /// Not yet tuned on a device.
    public static let contextualModel = MeaningThresholds(
        minimumSimilarity: MeaningSearch.minimumSimilarity, marginOverAverage: MeaningSearch.marginOverAverage, sameThing: 0.85)
}

/// Turns a note or a question into a vector on this iPhone. The app's embedder wraps Apple's on-device model;
/// tests use a deterministic one. `vector(for:)` returns nil when the model can't read the text.
public protocol MemoryEmbedder: MeaningEmbedder {
    var model: EmbeddingModel { get }
    var thresholds: MeaningThresholds { get }
}

extension MemoryEmbedder {
    public var thresholds: MeaningThresholds { .contextualModel }
}

/// A personal-recall note and its vector for one model; nil when it has none yet (new, re-worded, or made by
/// another model).
public struct NoteVector: Equatable, Sendable {
    public let record: MemoryRecord
    public let vector: [Float]?

    public init(record: MemoryRecord, vector: [Float]?) {
        self.record = record
        self.vector = vector
    }
}

/// Where note vectors are kept. Only the phone's SQLite file implements it.
public protocol MemoryVectorStore: Sendable {
    /// Every note personal recall may use (no lists, no samples, none of `excluded`), newest first, each with its
    /// vector for `model` if one is stored.
    func notesForMeaning(model: EmbeddingModel, excluding excluded: Set<UUID>) async throws -> [NoteVector]
    /// Keeps `vector` as the note's vector, replacing any older one. Stored only if the note still has exactly the
    /// words that were embedded (`embeddedText` is `MeaningSearch.text(of:)` of them), so a note corrected meanwhile
    /// never gets the old words' vector. Returns whether it was stored.
    @discardableResult
    func storeVector(_ vector: [Float], for id: UUID, embeddedText: String, model: EmbeddingModel) async throws -> Bool
    /// How many vectors are stored (any model). For tests and the delete-all check.
    func vectorCount() async throws -> Int
}

/// Vectors as bytes: 32-bit floats, little-endian, one after the other.
public enum VectorCoding {
    public static func data(_ vector: [Float]) -> Data {
        var data = Data(capacity: vector.count * 4)
        for value in vector {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// nil when the byte count doesn't match `dimension`.
    public static func vector(_ data: Data, dimension: Int) -> [Float]? {
        guard dimension > 0, data.count == dimension * 4 else { return nil }
        let bytes = [UInt8](data)
        return (0..<dimension).map { index in
            var bits: UInt32 = 0
            for byte in 0..<4 { bits |= UInt32(bytes[index * 4 + byte]) << (8 * UInt32(byte)) }
            return Float(bitPattern: bits)
        }
    }
}

/// Recall with meaning, recency and time words is OFF until the owner turns it on after an on-device run with the
/// real embedder. Off, voice `search_memories` and Find use the word search exactly as before, and no note is embedded.
public enum HybridRecallFlag {
    public static let defaultsKey = "doddy.recall.hybrid"

    public static func isOn(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: defaultsKey)
    }
}
