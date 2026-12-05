import DoddyCore
import Foundation
import Observation

/// Main-actor view state over the repository. The list is only ever what the repository
/// returned; it is reloaded after every successful write.
@MainActor
@Observable
final class MemoryStore {
    let environment: AppEnvironment
    private let meaningIndex: MeaningIndex?
    /// Notes only. Lists (ADR-216) are `memories` rows too, but live in `lists` with their items.
    private(set) var memories: [MemoryRecord] = []
    /// Every stored correction (ADR-252), reloaded with the memories, for history and exports.
    private(set) var corrections: [MemoryCorrection] = []
    private(set) var lists: [DoddyList] = []
    /// Items of the list deleted a moment ago, put back together with it on Undo.
    private var recentlyDeletedItems: [ListItem] = []
    /// Photo notes (ADR-218): which note carries which photo file.
    private(set) var photos: [UUID: MemoryPhoto] = [:]
    /// The photo of the note deleted a moment ago: its file is kept until Undo is no longer offered.
    private var recentlyDeletedPhoto: MemoryPhoto?
    private var cleanedPhotoFiles = false
    /// Voice memos (ADR-230): which note carries which recording, kept like photos.
    private(set) var recordings: [UUID: MemoryAudio] = [:]
    private var recentlyDeletedAudio: MemoryAudio?
    private var cleanedAudioFiles = false
    /// The last list change made on screen or by voice, for its Undo (memory only).
    var listUndo: ListUndo?
    /// True once a reload read notes, corrections and lists. A failed first read leaves it false,
    /// so nothing takes the store for an empty one (review G1).
    private(set) var hasLoaded = false
    private(set) var loadError: String?
    /// Bumped by a successful reload that read something new (or the first good read), so searches
    /// re-run after edits and deletes. An unchanged read doesn't bump it (ADR-633). A failed read
    /// keeps the last good copy and doesn't bump it: the memory copy on the server and the widgets
    /// follow this (review G1).
    private(set) var revision = 0
    /// The note deleted a moment ago, for the Undo bar (ADR-183). Memory only, never stored.
    private(set) var recentlyDeleted: DeletedNote?
    /// Reloaded with the memories: a deleted memory takes its note reminder with it.
    var noteReminders: NoteReminderStore?
    /// What Doddy learned about the user (ADR-440). The voice session and Settings reach it here.
    var learning: LearningStore?
    /// "What Doddy did": a deleted note takes the text its rows kept for Undo with it (review C2).
    var activity: ActivityLogStore?

    /// Hybrid recall (off by default, `HybridRecallFlag`): the word search fused with meaning, the newer of two notes
    /// about the same thing first, and time words read as dates. Vectors are made on this iPhone and kept in its
    /// database only. nil when the repository isn't the phone's SQLite file or there is no meaning index (previews,
    /// unavailable storage).
    let hybridRecall: HybridRecallService?

    init(environment: AppEnvironment, meaningIndex: MeaningIndex? = nil) {
        self.environment = environment
        self.meaningIndex = meaningIndex
        // The embedder is the meaning index's (the app passes `MeaningService.index`, Apple's on-device model).
        if let vectors = environment.memoryRepository as? any MemoryVectorStore,
           let embedder = meaningIndex?.embedder as? any MemoryEmbedder {
            hybridRecall = HybridRecallService(repository: environment.memoryRepository, vectors: vectors, embedder: embedder)
        } else {
            hybridRecall = nil
        }
    }

    /// Hybrid recall when its flag is on, else nil and callers use the word search exactly as before.
    var hybridRecallIfOn: HybridRecallService? {
        HybridRecallFlag.isOn() ? hybridRecall : nil
    }

    var isStorageAvailable: Bool { environment.capabilities.isAvailable(.memoryStorage) }

    func record(id: UUID) -> MemoryRecord? { memories.first { $0.id == id } ?? list(id: id)?.record }

    func list(id: UUID) -> DoddyList? { lists.first { $0.id == id } }

    /// Every wording the note has had, from what is stored (ADR-252).
    func history(of record: MemoryRecord) -> MemoryHistory {
        MemoryHistory(record: record, corrections: corrections.filter { $0.memoryID == record.id })
    }

    func reload() async {
        do {
            // Read everything first, so a failed read changes nothing (review G1, G4).
            let notes = try await environment.memoryRepository.list(limit: nil).filter { $0.category != .list }
            let storedCorrections = try await environment.memoryRepository.allCorrections()
            let storedLists = try await environment.listRepository.lists()
            // Many callers reload only to read (each voice conversation, list tools, shared-list sync on
            // every foreground). An unchanged read keeps the arrays and the revision, so it doesn't redraw
            // the screens, refresh widgets and Spotlight, re-run Find, or send the whole note list to the
            // server copies again (ADR-633). The first good read, or one after a failed read, always counts.
            var changed = !hasLoaded || loadError != nil
            if notes != memories { memories = notes; changed = true }
            if storedCorrections != corrections { corrections = storedCorrections; changed = true }
            if storedLists != lists { lists = storedLists; changed = true }
            if let linked = try? await environment.photoRepository.allPhotos() {
                let linkedPhotos = Dictionary(linked.map { ($0.memoryID, $0) }, uniquingKeysWith: { first, _ in first })
                if linkedPhotos != photos { photos = linkedPhotos; changed = true }
                // Once per launch, and only after the links were read: files left behind by a
                // crash or by an Undo window that passed while the app was closed.
                if !cleanedPhotoFiles {
                    cleanedPhotoFiles = true
                    environment.photoFiles.deleteOrphans(keeping: Set(linked.map(\.fileName)))
                }
            }
            if let linked = try? await environment.audioRepository.allAudio() {
                let linkedAudio = Dictionary(linked.map { ($0.memoryID, $0) }, uniquingKeysWith: { first, _ in first })
                if linkedAudio != recordings { recordings = linkedAudio; changed = true }
                if !cleanedAudioFiles {
                    cleanedAudioFiles = true
                    environment.audioFiles.deleteOrphans(keeping: Set(linked.map(\.fileName)))
                }
            }
            if loadError != nil { loadError = nil }
            if !hasLoaded { hasLoaded = true }
            if changed { revision += 1 }
        } catch {
            loadError = UserFacingError.message(for: error)
        }
        await noteReminders?.reload()
    }

    /// Returns only after the repository confirmed a committed, read-back write.
    /// `capturedAt` is when it was said: now, or the time of the phone call a note came from.
    func save(
        text: String, category: MemoryCategory, source: MemorySource = .explicitText, capturedAt: Date = Date()
    ) async throws -> MemoryRecord {
        let draft = try NewMemory(text: text, category: category, source: source, capturedAt: capturedAt)
        let record = try await environment.memoryRepository.save(draft)
        await reload()
        // With hybrid recall on, the new note's vector is made now, on this iPhone, so a search doesn't have to. A
        // failure only means it is made at the next search; the save itself is already confirmed.
        if let hybrid = hybridRecallIfOn {
            Task.detached(priority: .utility) { _ = try? await hybrid.index(record) }
        }
        return record
    }

    func correct(id: UUID, text: String) async throws -> MemoryRecord {
        let record = try await environment.memoryRepository.update(id: id, currentText: text)
        await meaningIndex?.invalidate(id)
        await environment.noteReminders?.refreshContent(forMemory: id)
        await reload()
        return record
    }

    /// Files a note under another type; the words and dates don't change (ADR-192).
    func setCategory(id: UUID, to category: MemoryCategory) async throws {
        _ = try await environment.memoryRepository.setCategory(id: id, to: category)
        await reload()
    }

    /// The memory's note reminder row is deleted with it (same database); its notification after.
    func delete(id: UUID) async throws {
        let copy = self.record(id: id)
        let history = corrections.filter { $0.memoryID == id }
        recentlyDeletedItems = list(id: id)?.items ?? []
        let photo = photos[id]
        let audio = recordings[id]
        let reminderID = try? await environment.noteReminders?.reminder(forMemory: id)?.id
        try await environment.memoryRepository.delete(id: id)
        await meaningIndex?.invalidate(id)
        activity?.forget(memoryID: id)
        // Only one deleted note can be undone, so the photo of the one before it goes for good.
        if let old = recentlyDeletedPhoto { environment.photoFiles.delete(old.fileName) }
        recentlyDeletedPhoto = photo
        if let old = recentlyDeletedAudio { environment.audioFiles.delete(old.fileName) }
        recentlyDeletedAudio = audio
        if let reminderID { await environment.noteReminders?.memoryDeleted(reminderID: reminderID) }
        noteReminders?.clearReceipt(memoryID: id)
        recentlyDeleted = copy.map { DeletedNote(record: $0, corrections: history, deletedAt: .now) }
        await reload()
    }

    /// Adds the just-deleted note back exactly as it was (ADR-183). Does nothing once the
    /// undo window has passed. On failure the copy stays until the bar times out.
    func undoDelete(now: Date = .now) async throws {
        guard let deleted = recentlyDeleted, deleted.canUndo(at: now) else {
            recentlyDeleted = nil
            return
        }
        _ = try await environment.memoryRepository.restore([deleted.record], corrections: deleted.corrections)
        if !recentlyDeletedItems.isEmpty {
            _ = try await environment.listRepository.restore(recentlyDeletedItems)
            recentlyDeletedItems = []
        }
        if let photo = recentlyDeletedPhoto {
            _ = try? await environment.photoRepository.attach(photo)
            recentlyDeletedPhoto = nil
        }
        if let audio = recentlyDeletedAudio {
            _ = try? await environment.audioRepository.attach(audio)
            recentlyDeletedAudio = nil
        }
        if recentlyDeleted == deleted { recentlyDeleted = nil }
        await reload()
    }

    /// The Undo bar timed out: forget the copy.
    func forgetDeleted(_ deleted: DeletedNote) {
        if recentlyDeleted == deleted {
            recentlyDeleted = nil
            if let photo = recentlyDeletedPhoto {
                environment.photoFiles.delete(photo.fileName)
                recentlyDeletedPhoto = nil
            }
            if let audio = recentlyDeletedAudio {
                environment.audioFiles.delete(audio.fileName)
                recentlyDeletedAudio = nil
            }
        }
    }

    /// Adds notes from an export; returns only what was committed and read back (ADR-178).
    /// Notes, corrections and list items are one transaction: on failure nothing was added.
    ///
    /// `privateIDs` are the added notes that were private when the file was made (ADR-310). They are marked
    /// Private, and the mark read back, **before** the notes are added, so no screen, widget or server copy sees one
    /// as an ordinary note; if the mark can't be kept nothing is added, and a failed restore puts the marks back as
    /// they were. A mark for a note that turned out not to be added is taken back.
    func restore(
        _ records: [MemoryRecord], corrections: [MemoryCorrection] = [], listItems: [ListItem] = [],
        privateIDs: Set<UUID> = []
    ) async throws -> [MemoryRecord] {
        let defaults = UserDefaults.standard
        let before = defaults.string(forKey: PrivateNotes.storageKey)
        let marking = PrivateNotes.markingBeforeRestore(stored: before, incoming: privateIDs)
        func putMarksBack() {
            if let before { defaults.set(before, forKey: PrivateNotes.storageKey) } else { defaults.removeObject(forKey: PrivateNotes.storageKey) }
        }
        if !marking.newlyMarked.isEmpty {
            defaults.set(marking.stored, forKey: PrivateNotes.storageKey)
            guard privateIDs.isSubset(of: PrivateNotes(stored: defaults.string(forKey: PrivateNotes.storageKey)).ids) else {
                putMarksBack()
                throw MemoryStoreError.verificationFailed
            }
        }
        let added: [MemoryRecord]
        do {
            // Items go back only into lists this restore adds; a list already here keeps its own items.
            added = try await environment.memoryRepository.restore(records, corrections: corrections, listItems: listItems).records
        } catch {
            putMarksBack()
            throw error
        }
        if !marking.newlyMarked.isEmpty {
            let settled = PrivateNotes.settlingAfterRestore(
                stored: defaults.string(forKey: PrivateNotes.storageKey), newlyMarked: marking.newlyMarked, added: Set(added.map(\.id)))
            defaults.set(settled, forKey: PrivateNotes.storageKey)
        }
        await meaningIndex?.clear()
        await reload()
        return added
    }

    /// No undo: deleting everything is final.
    func deleteAll() async throws {
        recentlyDeleted = nil
        try await environment.memoryRepository.deleteAll()
        await meaningIndex?.clear()
        activity?.forgetNotes()
        environment.photoFiles.deleteOrphans(keeping: [])
        recentlyDeletedPhoto = nil
        environment.audioFiles.deleteOrphans(keeping: [])
        recentlyDeletedAudio = nil
        await environment.noteReminders?.allMemoriesDeleted()
        // Unfinished notes go too (ADR-362).
        UnfinishedNoteStore.shared.removeAll()
        await reload()
    }

    func recall(_ question: String) async throws -> RecallOutcome {
        try await environment.recallService.recall(question, limit: 20)
    }

    /// Find with hybrid recall on: the answer with the words searched and the period read from the question.
    func hybridSearch(_ hybrid: HybridRecallService, _ question: String) async throws -> HybridRecallResult {
        try await hybrid.search(question, limit: 20, excluding: [])
    }

    /// The newest notes voice may see when a search found nothing, read fresh from storage so a
    /// note saved during the call counts. Private notes are left out before the limit. A failed
    /// read gives none, and the reply stays a plain "not found".
    func newestNotesForVoice(excluding privateIDs: Set<UUID>) async -> NewestNotes {
        guard let snapshot = try? await environment.memoryRepository.voiceStartupSnapshot(excluding: privateIDs) else { return .none }
        let photoIDs = Set(((try? await environment.photoRepository.allPhotos()) ?? []).map(\.memoryID))
        return NewestNotes.pick(snapshot.notes, excluding: privateIDs, withPhoto: photoIDs)
    }
}

enum UserFacingError {
    static func message(for error: any Error) -> String {
        if let error = error as? MemoryValidationError {
            switch error {
            case .empty:
                return NSLocalizedString("Write something first. Empty notes aren't saved.", comment: "")
            case .tooLong(let length, let maximum):
                return "That's \(length) characters; the limit is \(maximum). Nothing was cut and nothing was saved."
            default:
                return NSLocalizedString("This note can't be saved as it is. Change the text, then try again.", comment: "")
            }
        }
        if let error = error as? MemoryStoreError {
            switch error {
            case .notFound:
                return NSLocalizedString("That memory no longer exists.", comment: "")
            case .verificationFailed:
                return NSLocalizedString("The save couldn't be confirmed, so it wasn't counted as saved. Your text is still here.", comment: "")
            case .corruptRecord:
                return NSLocalizedString("A stored memory couldn't be read. Nothing was deleted. If it keeps happening, make a backup file in Settings › Doddy's memory.", comment: "")
            }
        }
        if error is DoddyError {
            return NSLocalizedString("The memory store isn't available on this iPhone right now. Close Doddy and open it again.", comment: "")
        }
        return "Something went wrong and nothing was changed. (\(error.localizedDescription))"
    }
}

enum DateText {
    static func full(_ date: Date?) -> String {
        date?.formatted(date: .abbreviated, time: .shortened) ?? "Date unavailable"
    }
}
