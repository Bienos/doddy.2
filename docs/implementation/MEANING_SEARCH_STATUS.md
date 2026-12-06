# Find by meaning status (ADR-227)
Date: 2026-10-10. Owner: "do all of them" (item 4).

## What ships
- **Memories › Find gains a "Close in meaning" section** under the word results. It shows up to 5 saved notes the word search didn't find, whose meaning is close to what was typed. For example, "the place with good pierogi" can find "Zapiecek, great dumplings". The section says "Not the same words. Check it's the one you meant."
- **On this iPhone only.** Vectors come from Apple's contextual embedding model (`NLContextualEmbedding`): one model per writing system, averaged over the words.
  - The model may be downloaded from Apple once. No note or question text is sent anywhere.
  - Vectors are kept in memory only, never on disk, and recomputed when a note's words change.
- **Never an answer.** Only saved notes are ranked: no lists, no sample notes. A note must be at least 0.5 similar and stand 0.08 above the average of all notes, because these vectors sit close together even for unrelated text.
- Voice search (`search_memories`) is unchanged and still word-based.

## Hybrid recall (5 Dec 2026), off by default
Behind `HybridRecallFlag` (`doddy.recall.hybrid`, off; no switch in Settings). Off, Find and voice `search_memories` run exactly as above, and no vector is written. On:
- **Fused, not side by side.** The word search and a vector search over every eligible note are fused with reciprocal rank fusion (k = 60) inside each "number of question words matched" tier, so a note with more of the question's words stays above one with fewer (DoddyCore `HybridRecall.swift`).
- **"Close in meaning" is a label, never a match.** A note only the meaning search found is `MemoryCandidate.Match.closeInMeaning` (at most 3, after every word match, only above the model's similarity floor). Find shows the CLOSE IN MEANING line on its card; the voice reply marks it `[close in meaning]` and tells the agent never to present it as an exact match.
- **Newest first.** Notes about the same thing (the same question words matched, or vectors at least 0.85 alike) go newest first at the place of the best-ranked one; the older stay listed below.
- **Time words are dates.** "last week", "yesterday", "w zeszłym tygodniu", "wczoraj", "three days ago", "dwa tygodnie temu", "a few days ago" (2 to 6 days back), "earlier this week", "pod koniec zeszłego tygodnia", "in October" in a question about the past, … become a capture-date period (`RecallTimePhrase.swift`, PL and EN, the iPhone's calendar). Only notes saved in it are searched; with no other words, every note of the period is listed. Find and the voice reply name the period.
- **Vectors are stored on this iPhone only**, in the notes database (`memory_vectors`, migration `v25_memory_vectors`): one per note, with the model id and version. Deleting a note deletes its vector (foreign key), changing its words deletes it (trigger), Delete all reads back none. Never exported, backed up or sent. Made right after a save, and otherwise 16 at a time when a search finds notes without one; a model change makes them again the same way.
- **Measured on Linux with a test embedder only** (`HashedWordEmbedder`: words and spelling, not meaning). `docs/quality/RECALL_BENCHMARK.md` and `RECALL_BENCHMARK_V2.md` have the hybrid rows next to the word search. Apple's model has **not been measured yet**; turning the flag on waits for the on-device run below, and the 0.85 "same thing" value is a guess like the others.

## Measuring with Apple's model (6 Dec 2026)
One command on a Mac (macOS 14 or later, Swift 6 / Xcode 16 or later): `scripts/recall_benchmark_on_device.sh`, or `make recall-on-device`. It writes `docs/quality/RECALL_BENCHMARK_ON_DEVICE.md` (generated; not in the repository until someone runs it).
- **What runs:** `RecallBenchmarkOnDeviceTests` (DoddyCore package tests, `DoddyPersistenceTests`, only under `#if canImport(NaturalLanguage)`). It asks test sets v1 and v2 through `HybridRecallService` with Apple's `NLContextualEmbedding`, reusing the Linux benchmark's loader, scoring and tables (`RecallBenchmarkTests`). The embedder is `AppleContextualEmbedder`, a test-only copy of the app's `OnDeviceEmbedder` (same model id, pooling and thresholds), because a package test can't import the app; change both together. DoddyCore's sources stay free of NaturalLanguage.
- **The model:** if it isn't on the Mac, the test asks Apple for it once (`requestAssets`); no note or question text is sent. If it can't be had, the test is skipped with the reason and the script fails with "No report written": it never passes without measuring.
- **The report:** the word search and hybrid recall at the app's thresholds for both sets (the same rows as the Linux reports, and what hybrid changed question by question); a sweep over the similarity floor (0.30 to 0.70) and the margin over the average (0 to 0.16), with "close in meaning" notes shown on questions that have no answer; and how similar questions are to their right notes and to every other note.
- **It measures only.** No baseline, no threshold or flag changes. Everywhere else the test skips itself: on Linux it compiles to nothing, and on a Mac it runs only when the script sets `DODDY_RECALL_ON_DEVICE_REPORT`. CI's `ios-build` doesn't build the package tests, so this file is compiled only on a Mac that runs it.
- **What decides turning `HybridRecallFlag` on:** at the app's thresholds, on v1 no fewer questions put a right note first than with the word search, and on v2 more do (a question with no answer counts when the answer is honest). The report says whether the rule is met. If it is met only at other thresholds, changing `MeaningThresholds.contextualModel` comes first, as its own change. A Mac is not an iPhone: the flag also waits for a look on a phone.

## Files
- **Core:** `MeaningSearch.swift`, containing `MeaningEmbedder`, `MeaningSearch` (cosine, eligibility and ranking) and the `MeaningIndex` actor.
- **App:**
  - `Features/Meaning/OnDeviceEmbedder.swift`: the embedder and `MeaningService.index`;
  - `FindMemoriesView`: the `MeaningHitsView` section.
- **Guard:** `import NaturalLanguage` and the embedding classes are allowed only in `Features/Meaning`.
- **Tests:** `MeaningSearchTests` (5), using a fake embedder.

## Verified (Linux)
- `MeaningSearchTests` pass. They cover:
  - cosine, including vectors of different sizes;
  - the close note found and unrelated ones left out;
  - lists, samples and word-search hits excluded;
  - short or unreadable questions;
  - at most 5 hits.
- `swiftc -parse` on the embedder and Find. The capability guard passes.

## NOT RUN / UNVERIFIED
- No Xcode build. The `NLContextualEmbedding` API use (`requestAssets`, `embeddingResult`, `enumerateTokenVectors`) has not been compiled.
- **The thresholds are guesses.** Real similarity values from the model have never been seen. Tune `minimumSimilarity` and `marginOverAverage` on a device with real notes.
- Unchecked: speed with hundreds of notes (the first search embeds every note), and matching across Polish and English.

## Constitution evidence log
| Rule | Enforcing code | Tests | Gaps |
|---|---|---|---|
| DOD-06 user_controlled_relevant_memory / DOD-02 honesty | Only saved notes; labelled as a suggestion, never an answer | `testListsSamplesAndWordHitsAreLeftOut`, `testCloseInMeaningIsFoundAndUnrelatedIsNot` | Thresholds untuned |
| DOD-11 observable_privacy | On-device model; vectors in memory only; guard keeps NaturalLanguage in one folder | guard PASS | One-time model download from Apple |
