// Apple's on-device model is only on Apple platforms; on Linux this file compiles to nothing.
#if canImport(NaturalLanguage)
import DoddyCore
import Foundation
import NaturalLanguage
import XCTest

/// The recall benchmark with Apple's real embedder (`NLContextualEmbedding`), the one hybrid recall would use in the
/// app. Runs only from `scripts/recall_benchmark_on_device.sh` on a Mac (`DODDY_RECALL_ON_DEVICE_REPORT=<path>`), and
/// writes `docs/quality/RECALL_BENCHMARK_ON_DEVICE.md`. It measures; it has no baseline and changes no threshold.
/// Skipped, with the reason, when not asked for or when the model can't be had; the script fails if no report was written.
final class RecallBenchmarkOnDeviceTests: XCTestCase {
    func testRecallBenchmarkWithApplesModel() async throws {
        guard let path = ProcessInfo.processInfo.environment["DODDY_RECALL_ON_DEVICE_REPORT"], !path.isEmpty else {
            throw XCTSkip("The on-device recall benchmark runs only from scripts/recall_benchmark_on_device.sh (DODDY_RECALL_ON_DEVICE_REPORT unset).")
        }
        // Both test sets are English and Polish: Latin script, one model. Make sure it is here, downloading it once.
        let embedder = AppleContextualEmbedder()
        var about: [String] = []
        for language in [NLLanguage.english, .polish] {
            let (ready, text) = await embedder.prepare(language)
            guard ready else { throw XCTSkip(text) }
            about.append(text)
        }
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        about.insert("Run on \(os) (\(Self.machine)), \(ISO8601DateFormatter().string(from: Date())).", at: 0)

        guard await embedder.vector(for: "Zapiecek, great dumplings") != nil else {
            return XCTFail("Apple's model is installed but returned no vector for a plain sentence; nothing was measured.")
        }
        let report = try await OnDeviceReport.markdown(base: embedder, about: about)
        try report.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private static var machine: String {
        #if arch(arm64)
        "Apple silicon"
        #else
        "Intel"
        #endif
    }
}

/// A copy of the app's `OnDeviceEmbedder` (`DoddyApp/Features/Meaning/OnDeviceEmbedder.swift`): the app target can't
/// be imported into a package test. Same model id and version, same pooling (the mean of the token vectors), same
/// default thresholds (`MeaningThresholds.contextualModel`). Change both together, or the report measures something
/// the app doesn't do.
actor AppleContextualEmbedder: MemoryEmbedder {
    private var models: [String: NLContextualEmbedding] = [:]

    nonisolated var model: EmbeddingModel { EmbeddingModel(id: "apple.nl-contextual-embedding.mean", version: 1) }

    func vector(for text: String) async -> [Float]? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let language = recognizer.dominantLanguage ?? .english
        guard let model = await model(for: language) else { return nil }
        guard let result = try? model.embeddingResult(for: text, language: language) else { return nil }
        var sum = [Double](repeating: 0, count: model.dimension)
        var count = 0
        result.enumerateTokenVectors(in: text.startIndex..<text.endIndex) { vector, _ in
            for index in sum.indices where index < vector.count { sum[index] += vector[index] }
            count += 1
            return true
        }
        guard count > 0 else { return nil }
        return sum.map { Float($0 / Double(count)) }
    }

    /// Whether the model for `language` is on this Mac (downloaded from Apple once if not), with a line for the report,
    /// or the reason it isn't.
    func prepare(_ language: NLLanguage) async -> (ready: Bool, text: String) {
        guard let model = NLContextualEmbedding(language: language) else {
            return (false, "Apple has no contextual embedding model for \(language.rawValue) on this system; nothing was measured.")
        }
        if !model.hasAvailableAssets {
            let outcome = try? await model.requestAssets()
            guard model.hasAvailableAssets else {
                let why = outcome.map { "\($0)" } ?? "the request failed"
                return (false, "Apple's model for \(language.rawValue) (\(model.modelIdentifier)) isn't on this Mac and couldn't be downloaded (\(why)); nothing was measured. Check the network and run it again.")
            }
        }
        return (true, "Language \(language.rawValue): `\(model.modelIdentifier)`, revision \(model.revision), \(model.dimension) dimensions.")
    }

    private func model(for language: NLLanguage) async -> NLContextualEmbedding? {
        guard let model = NLContextualEmbedding(language: language) else { return nil }
        if let loaded = models[model.modelIdentifier] { return loaded }
        if !model.hasAvailableAssets {
            _ = try? await model.requestAssets()
            guard model.hasAvailableAssets else { return nil }
        }
        guard (try? model.load()) != nil else { return nil }
        models[model.modelIdentifier] = model
        return model
    }
}
#endif
