import DoddyCore
import Foundation

/// A deterministic stand-in for Apple's on-device model, for Linux tests and the recall benchmark. It is NOT a meaning
/// model: a text's vector is its folded content words (stopwords out) plus their letter trigrams, hashed into 512
/// signed buckets (FNV-1a) and normalised. So it relates "zapłaciłam" to "zapłacone" by spelling, and it can't relate
/// "live" to "moved" or "Gdzie mieszkam?" to an English note. Numbers measured with it say what the fusion, recency
/// and period steps do, not what the real model would find.
struct HashedWordEmbedder: MemoryEmbedder {
    static let dimension = 512

    var model: EmbeddingModel { EmbeddingModel(id: "test.hashed-words-trigrams", version: 1) }

    /// Chosen for this embedder before the benchmark was run, from its arithmetic, not fitted to the benchmark: a note
    /// that shares one exact content word with a one-word question scores about 0.4, spelling overlap alone stays below
    /// 0.3; two notes are "the same thing" when they share most of their words.
    var thresholds: MeaningThresholds { MeaningThresholds(minimumSimilarity: 0.35, marginOverAverage: 0.1, sameThing: 0.6) }

    func vector(for text: String) async -> [Float]? {
        let words = SearchFolding.queryTerms(text)
        guard !words.isEmpty else { return nil }
        var vector = [Float](repeating: 0, count: Self.dimension)
        func add(_ feature: String, _ weight: Float) {
            let hash = Self.fnv1a(feature)
            let sign: Float = (hash >> 63) == 0 ? 1 : -1
            vector[Int(hash % UInt64(Self.dimension))] += sign * weight
        }
        for word in words {
            add("w:" + word, 1)
            let letters = Array("^" + word + "$")
            if letters.count >= 3 {
                for start in 0...(letters.count - 3) { add("t:" + String(letters[start..<start + 3]), 0.5) }
            }
        }
        let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return norm > 0 ? vector.map { $0 / norm } : nil
    }

    static func fnv1a(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }
}
