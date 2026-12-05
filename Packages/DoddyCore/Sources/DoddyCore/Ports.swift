import Foundation

// Stable domain ports (docs/architecture/IOS_ARCHITECTURE.md). M0 ships protocols and
// explicit `Unavailable*` adapters only; no production behaviour is simulated.

/// Verified result of a recall match: always refers to a real stored record.
public struct MemoryCandidate: Equatable, Sendable {
    /// How a note was found. The word search finds only `.words`; the others come from hybrid recall (off by
    /// default) and are never presented as a word match (DOD-02).
    public enum Match: String, Equatable, Sendable {
        /// The note has words of the question (`matchedTerms`).
        case words
        /// Found by meaning only: no question word is in it. Shown as "close in meaning, check it's the one".
        case closeInMeaning
        /// The question named only a period ("What did I note yesterday?") and the note was saved in it.
        case savedInPeriod
    }

    public let record: MemoryRecord
    public let matchedTerms: [String]
    public let match: Match

    public init(record: MemoryRecord, matchedTerms: [String], match: Match = .words) {
        self.record = record
        self.matchedTerms = matchedTerms
        self.match = match
    }

    public var memoryID: UUID { record.id }
}

/// Durable local storage. A returned record means the write is committed and read back.
public protocol MemoryRepository: Sendable {
    func save(_ draft: NewMemory) async throws -> MemoryRecord
    /// Newest first. `nil` limit returns everything.
    func list(limit: Int?) async throws -> [MemoryRecord]
    /// Small, coherent startup context; private notes are excluded before the limits.
    func voiceStartupSnapshot(excluding privateIDs: Set<UUID>) async throws -> VoiceStartupSnapshot
    func query(_ query: String, limit: Int) async throws -> [MemoryCandidate]
    /// Personal recall: exclude lists, fixtures and private IDs before matching and limits.
    func queryNotes(_ query: String, limit: Int, excluding privateIDs: Set<UUID>) async throws -> [MemoryCandidate]
    func update(id: UUID, currentText: String) async throws -> MemoryRecord
    /// Changes only the note's type. Read back before success; the words, dates and "edited"
    /// state stay as they are.
    func setCategory(id: UUID, to category: MemoryCategory) async throws -> MemoryRecord
    func delete(id: UUID) async throws
    func deleteAll() async throws
    func export() async throws -> Data
    /// Adds exported records exactly as they were (id, both texts, source, category, dates).
    /// A record whose id is already stored is left untouched. One transaction: every added
    /// record is read back before success, otherwise nothing is added. Returns what was added.
    func restore(_ records: [MemoryRecord]) async throws -> [MemoryRecord]
    /// The same, also adding each added note's corrections when they are its whole history
    /// (ADR-252). Notes already here keep their own.
    func restore(_ records: [MemoryRecord], corrections: [MemoryCorrection]) async throws -> [MemoryRecord]
    /// The same, plus the file's list items (ADR-216), in that one transaction: an item goes back
    /// only into a list this restore adds, so a list already here keeps exactly its own items.
    /// If anything fails, nothing is added.
    func restore(
        _ records: [MemoryRecord], corrections: [MemoryCorrection], listItems: [ListItem]
    ) async throws -> (records: [MemoryRecord], listItems: [ListItem])
    /// Every correction of one note, oldest first (ADR-252). The original is the note's `rawText`.
    func corrections(of id: UUID) async throws -> [MemoryCorrection]
    /// Every stored correction, for exports.
    func allCorrections() async throws -> [MemoryCorrection]
}

extension MemoryRepository {
    /// Compatibility for adapters without scoped queries. Production SQLite overrides this to
    /// filter before ranking/limits; this fallback is private-safe but may return fewer results.
    public func queryNotes(_ query: String, limit: Int, excluding privateIDs: Set<UUID>) async throws -> [MemoryCandidate] {
        guard limit > 0 else { return [] }
        return try await self.query(query, limit: limit).filter {
            $0.record.category != .list && $0.record.source.isEligibleForPersonalRecall
                && !privateIDs.contains($0.memoryID)
        }
    }

    public func voiceStartupSnapshot(excluding privateIDs: Set<UUID>) async throws -> VoiceStartupSnapshot {
        throw DoddyError.capabilityUnavailable(.memoryStorage)
    }

    public func restore(_ records: [MemoryRecord], corrections: [MemoryCorrection]) async throws -> [MemoryRecord] {
        throw DoddyError.capabilityUnavailable(.memoryStorage)
    }

    /// Stores without lists can restore notes only.
    public func restore(
        _ records: [MemoryRecord], corrections: [MemoryCorrection], listItems: [ListItem]
    ) async throws -> (records: [MemoryRecord], listItems: [ListItem]) {
        guard listItems.isEmpty else { throw DoddyError.capabilityUnavailable(.memoryStorage) }
        return (try await restore(records, corrections: corrections), [])
    }

    public func corrections(of id: UUID) async throws -> [MemoryCorrection] {
        throw DoddyError.capabilityUnavailable(.memoryStorage)
    }

    public func allCorrections() async throws -> [MemoryCorrection] {
        throw DoddyError.capabilityUnavailable(.memoryStorage)
    }

    public func restore(_ records: [MemoryRecord]) async throws -> [MemoryRecord] {
        throw DoddyError.capabilityUnavailable(.memoryStorage)
    }

    public func setCategory(id: UUID, to category: MemoryCategory) async throws -> MemoryRecord {
        throw DoddyError.capabilityUnavailable(.memoryStorage)
    }
}

public enum MemoryStoreError: Error, Equatable, Sendable {
    case notFound(UUID)
    /// The write reported success but reading it back did not match. Treated as a failed save.
    case verificationFailed
    /// A stored row no longer satisfies the domain rules.
    case corruptRecord(String)
}

public enum RecallOutcome: Equatable, Sendable {
    case matches([MemoryCandidate])
    /// Say so plainly; never generate an answer instead.
    case noMatch
}

public enum RecallCopy {
    public static let noMatch = "I couldn't find that in your saved memories."
}

/// Deterministic, source-grounded lookup over stored memories.
public protocol RecallService: Sendable {
    func recall(_ question: String, limit: Int) async throws -> RecallOutcome
    func recall(_ question: String, limit: Int, excluding privateIDs: Set<UUID>) async throws -> RecallOutcome
}

extension RecallService {
    /// Existing adapters remain private-safe. RepositoryRecallService pushes this scope into SQL.
    public func recall(_ question: String, limit: Int, excluding privateIDs: Set<UUID>) async throws -> RecallOutcome {
        guard limit > 0 else { return .noMatch }
        return PrivateNotes(ids: privateIDs).shareable(try await recall(question, limit: limit))
    }
}

/// One earlier turn of the current chat. Chats live in memory only and are never saved as notes.
public struct ConversationTurn: Equatable, Sendable {
    public enum Role: String, Sendable { case user, assistant }
    public let role: Role
    public let text: String

    public init(role: Role, text: String) {
        self.role = role
        self.text = text
    }
}

public struct AssistantRequest: Equatable, Sendable {
    public let requestID: UUID
    public let sessionID: UUID
    public let userText: String
    /// The only stored memories the assistant may cite.
    public let groundingMemories: [MemoryCandidate]
    public let recentTurns: [ConversationTurn]
    /// BCP 47 language code of the app, e.g. "en" or "pl".
    public let locale: String
    /// A photo sent with this question only (Messages). Never sent again with a later question.
    public let image: AssistantImage?
    /// A file sent with this question only (Messages, 7 Nov 2026). Never with a photo, never sent again.
    public let file: AssistantFile?
    public let localActions: LocalMessageActionContext?

    public init(
        sessionID: UUID,
        userText: String,
        groundingMemories: [MemoryCandidate] = [],
        recentTurns: [ConversationTurn] = [],
        locale: String = "en",
        image: AssistantImage? = nil,
        file: AssistantFile? = nil,
        requestID: UUID = UUID(),
        localActions: LocalMessageActionContext? = nil
    ) {
        self.requestID = requestID
        self.sessionID = sessionID
        self.userText = userText
        self.groundingMemories = groundingMemories
        self.recentTurns = recentTurns
        self.locale = locale
        self.image = image
        self.file = file
        self.localActions = localActions
    }
}

/// A photo the person attached to a message, already made smaller on the iPhone. JPEG only, within the size the
/// server accepts; anything else is refused here so it never leaves the iPhone.
public struct AssistantImage: Equatable, Sendable {
    /// Bytes of the JPEG; the server's limit is 1.5 MB of base64, so this stays under it.
    public static let maxBytes = 1_000_000
    public static let mediaType = "image/jpeg"

    public let jpeg: Data

    /// Nil when the data is empty, too large, or not a JPEG.
    public init?(jpeg: Data) {
        guard !jpeg.isEmpty, jpeg.count <= Self.maxBytes, jpeg.starts(with: [0xFF, 0xD8, 0xFF]) else { return nil }
        self.jpeg = jpeg
    }
}

/// A file the person attached to a message (Messages, 7 Nov 2026): a PDF, or a text file in UTF-8, within the size the
/// server accepts. Anything else is refused here so it never leaves the iPhone. Like a photo it goes with that one
/// question to Doddy's server and on to Anthropic, and is kept on neither; the thread keeps only its name.
public struct AssistantFile: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case pdf, text
    }

    /// The server's limit is 4,000,000 characters of base64, so the bytes stay under 3 MB.
    public static let maxBytes = 3_000_000
    /// A text file's words, in Unicode scalars; the server counts the same way.
    public static let maxTextScalars = 60_000
    public static let maxNameScalars = 120

    public let name: String
    public let kind: Kind
    public let data: Data

    public var mediaType: String {
        switch kind {
        case .pdf: "application/pdf"
        case .text: "text/plain"
        }
    }

    /// Nil when the data is empty, too large, not what `kind` says (a PDF starts with "%PDF-"; text is UTF-8, not
    /// blank, within `maxTextScalars`), or the name is empty once cleaned.
    public init?(name: String, kind: Kind, data: Data) {
        guard !data.isEmpty, data.count <= Self.maxBytes else { return nil }
        switch kind {
        case .pdf:
            guard data.starts(with: Array("%PDF-".utf8)) else { return nil }
        case .text:
            guard let words = String(data: data, encoding: .utf8), !words.allSatisfy(\.isWhitespace),
                  words.unicodeScalars.count <= Self.maxTextScalars
            else { return nil }
        }
        let cleaned = Self.safeName(name)
        guard !cleaned.isEmpty else { return nil }
        self.name = cleaned
        self.kind = kind
        self.data = data
    }

    /// The name without control characters, trimmed, at most `maxNameScalars`: the model sees it, as data.
    static func safeName(_ raw: String) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        let trimmed = String(view).trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.unicodeScalars.count > maxNameScalars else { return trimmed }
        var cut = String.UnicodeScalarView()
        cut.append(contentsOf: trimmed.unicodeScalars.prefix(maxNameScalars))
        return String(cut).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct AssistantReply: Equatable, Sendable {
    public let text: String
    /// Must be a subset of the request's grounding memory IDs. `CitationVerifier` enforces this.
    public let citedMemoryIDs: [UUID]
    /// A file the person asked for (ADR-606), already checked against the limits; nil when none was asked for.
    public let proposal: AssistantProposal?
    /// A training plan the person asked for (ADR-626): a goal and maybe days and minutes, checked here. The plan screen
    /// opens only on a tap, and asks the safety questions itself. nil when none was asked for.
    public let planAsk: PlanAsk?
    public let localAction: LocalMessageAction?

    public init(text: String, citedMemoryIDs: [UUID] = [], proposal: AssistantProposal? = nil, planAsk: PlanAsk? = nil,
                localAction: LocalMessageAction? = nil) {
        self.text = text
        self.citedMemoryIDs = citedMemoryIDs
        self.proposal = proposal
        self.planAsk = planAsk
        self.localAction = localAction
    }
}

/// Provider-neutral AI boundary. The only real implementation is `GatewayAssistantClient` (M2).
public protocol AssistantClient: Sendable {
    func respond(_ request: AssistantRequest) async throws -> AssistantReply
}

public enum ToolKind: String, Codable, Sendable {
    case createReminder = "create_reminder"
}

/// A model- or app-suggested action. A proposal alone authorises nothing.
public struct ToolProposal: Equatable, Sendable {
    public let operationID: UUID
    public let kind: ToolKind
    public let summary: String

    public init(operationID: UUID, kind: ToolKind, summary: String) {
        self.operationID = operationID
        self.kind = kind
        self.summary = summary
    }
}

/// Evidence that the user reviewed and approved one specific proposal.
public struct ToolConfirmation: Equatable, Sendable {
    public let proposal: ToolProposal
    public let confirmedAt: Date

    public init(proposal: ToolProposal, confirmedAt: Date) {
        self.proposal = proposal
        self.confirmedAt = confirmedAt
    }
}

public enum ActionOutcome: String, Codable, Sendable {
    case verified
    /// The outcome could not be confirmed; reconcile before retrying.
    case unknown
    case failed
}

public struct ActionReceipt: Equatable, Sendable {
    public let operationID: UUID
    public let outcome: ActionOutcome
    public let externalID: String?

    public init(operationID: UUID, outcome: ActionOutcome, externalID: String? = nil) {
        self.operationID = operationID
        self.outcome = outcome
        self.externalID = externalID
    }
}

/// Executes only confirmed proposals and returns an independently verified receipt (M4).
public protocol ToolExecutor: Sendable {
    func execute(_ confirmation: ToolConfirmation) async throws -> ActionReceipt
}
