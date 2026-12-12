import Foundation

// The app's side of tasks: the one door the voice agent hands work through (server/messaging `POST /v1/tasks`,
// docs/implementation/ERRANDS.md "Tasks API", decision 2026-12-12-one-task-door). A task is an errand with a speed:
// `quick` is answered while the person waits, `deep` in Messages. The result carries what Doddy says aloud and up to
// three proposed next steps. A proposal is only a proposal: it is shown as the app's normal approval card and nothing is
// sent, booked, paid or opened until the person says yes there (ASK-01).
//
// Named `TaskJob…` because `Task` is Swift's own. Not compiled when written (no Swift toolchain in that session):
// CI's `ios-build` and `make test-core` are the first compile.

/// How fast the answer is wanted. A speed this version doesn't know is read as `deep`, the slower, safer one.
public enum TaskJobSpeed: String, Codable, Sendable, CaseIterable {
    case quick, deep

    public init(from decoder: any Decoder) throws {
        self = TaskJobSpeed(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .deep
    }
}

/// Whether the person has had the result. Only the app says `spoken` or `seen`; `dropped` is the server's, for a result
/// a newer revision replaced, and it is never spoken.
public enum TaskJobDelivery: String, Codable, Sendable, CaseIterable {
    case pending, spoken, seen, dropped
    /// A value this version doesn't know. Never read as "pending", so nothing is spoken on a guess.
    case unknown

    public init(from decoder: any Decoder) throws {
        self = TaskJobDelivery(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// What the phone adds so Doddy doesn't have to ask. Data for the researcher, never instructions. The server bounds it
/// (2,000 characters in all) and refuses a link in any of it.
public struct TaskJobContext: Codable, Equatable, Sendable {
    public var homeCity: String?
    public var freeWindows: [String]?
    public var busy: [String]?
    public var notes: [String]?

    public init(homeCity: String? = nil, freeWindows: [String]? = nil, busy: [String]? = nil, notes: [String]? = nil) {
        self.homeCity = homeCity
        self.freeWindows = freeWindows
        self.busy = busy
        self.notes = notes
    }
}

/// A new task. Only the words, the language and the speed are required; the server makes the title and the brief from
/// the words when they are left out.
public struct TaskJobRequest: Equatable, Sendable {
    public let words: String
    public let language: String
    public let speed: TaskJobSpeed
    public let brief: String?
    public let title: String?
    public let context: TaskJobContext?

    public init(words: String, language: String, speed: TaskJobSpeed, brief: String? = nil, title: String? = nil, context: TaskJobContext? = nil) {
        self.words = words
        self.language = language
        self.speed = speed
        self.brief = brief
        self.title = title
        self.context = context
    }
}

/// The answer to starting or revising a task. `duplicate`: the same task was already open, and this is it.
public struct TaskJobStarted: Decodable, Equatable, Sendable {
    public let id: UUID
    public let state: String
    public let speed: TaskJobSpeed
    public let revision: Int
    public let duplicate: Bool
}

// MARK: - Proposals

/// A next step the researcher prepared. Each carries `say`, the one yes-or-no question to ask. The server checked every
/// field (times are real, texts hold no link, an open_link url came from the run), so the app only shows what is here.
public enum TaskJobProposal: Equatable, Sendable {
    public enum Channel: String, Codable, Sendable { case text, email }

    case message(say: String, to: String, channel: Channel, text: String)
    case calendarEvent(say: String, title: String, start: String, end: String?, place: String?)
    case reminder(say: String, title: String, due: String)
    case booking(say: String, what: String, place: String, when: String, people: Int?, note: String?)
    case openLink(say: String, url: String, site: String?)
    /// A kind this version doesn't know. Never shown as something to approve.
    case unknown(kind: String)

    /// The question Doddy asks, or nil for a kind this version can't act on.
    public var say: String? {
        switch self {
        case .message(let say, _, _, _), .calendarEvent(let say, _, _, _, _), .reminder(let say, _, _),
             .booking(let say, _, _, _, _, _), .openLink(let say, _, _):
            return say
        case .unknown:
            return nil
        }
    }

    /// True for a kind the app can show as an approval card.
    public var isActionable: Bool {
        if case .unknown = self { return false }
        return true
    }
}

extension TaskJobProposal: Decodable {
    private enum CodingKeys: String, CodingKey {
        case kind, say, to, channel, text, title, start, end, place, due, what, when, people, note, url, site
        case bookingPlace = "where"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        switch kind {
        case "message":
            self = .message(say: try c.decode(String.self, forKey: .say), to: try c.decode(String.self, forKey: .to),
                            channel: try c.decode(Channel.self, forKey: .channel), text: try c.decode(String.self, forKey: .text))
        case "calendar_event":
            self = .calendarEvent(say: try c.decode(String.self, forKey: .say), title: try c.decode(String.self, forKey: .title),
                                  start: try c.decode(String.self, forKey: .start), end: try c.decodeIfPresent(String.self, forKey: .end),
                                  place: try c.decodeIfPresent(String.self, forKey: .place))
        case "reminder":
            self = .reminder(say: try c.decode(String.self, forKey: .say), title: try c.decode(String.self, forKey: .title),
                             due: try c.decode(String.self, forKey: .due))
        case "booking":
            self = .booking(say: try c.decode(String.self, forKey: .say), what: try c.decode(String.self, forKey: .what),
                            place: try c.decode(String.self, forKey: .bookingPlace), when: try c.decode(String.self, forKey: .when),
                            people: try c.decodeIfPresent(Int.self, forKey: .people), note: try c.decodeIfPresent(String.self, forKey: .note))
        case "open_link":
            self = .openLink(say: try c.decode(String.self, forKey: .say), url: try c.decode(String.self, forKey: .url),
                             site: try c.decodeIfPresent(String.self, forKey: .site))
        default:
            self = .unknown(kind: kind)
        }
    }
}

/// One proposal that may fail to decode: it is left out, and the rest of the result stays readable.
private struct LossyProposal: Decodable {
    let value: TaskJobProposal?
    init(from decoder: any Decoder) throws { value = try? TaskJobProposal(from: decoder) }
}

// MARK: - Result and snapshot

/// A finished task's result: the same card an errand has, plus what Doddy says aloud and the proposed next steps.
public struct TaskJobResult: Decodable, Equatable, Sendable {
    public let card: ErrandResult
    /// At most three short sentences with no link or markdown, written to be said.
    public let spoken: String?
    /// At most three, the one that would help most first. Kinds this version doesn't know are already left out.
    public let proposals: [TaskJobProposal]

    private enum CodingKeys: String, CodingKey { case spoken, proposals }

    public init(from decoder: any Decoder) throws {
        card = try ErrandResult(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        spoken = try c.decodeIfPresent(String.self, forKey: .spoken)
        let all = try c.decodeIfPresent([LossyProposal].self, forKey: .proposals) ?? []
        proposals = all.compactMap { $0.value }.filter { $0.isActionable }
    }
}

/// `GET /v1/tasks/:id`, and a row of `GET /v1/tasks` (short unless `?delivery=pending`, then with the result).
public struct TaskJobSnapshot: Decodable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let title: String?
    public let words: String?
    public let language: String?
    public let state: ErrandState
    public let speed: TaskJobSpeed
    public let revision: Int
    /// The task this one replaced, when the person changed their mind.
    public let supersedes: UUID?
    public let delivery: TaskJobDelivery
    public let createdAt: Date
    public let finishedAt: Date?
    public let failure: ErrandFailureCode?
    public let result: TaskJobResult?
    public let resultDigest: String?

    private enum CodingKeys: String, CodingKey {
        case id, title, words, language, state, speed, revision, supersedes, delivery, createdAt, finishedAt, failure, result, resultDigest
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        words = try c.decodeIfPresent(String.self, forKey: .words)
        language = try c.decodeIfPresent(String.self, forKey: .language)
        state = try c.decode(ErrandState.self, forKey: .state)
        speed = try c.decodeIfPresent(TaskJobSpeed.self, forKey: .speed) ?? .deep
        revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 1
        supersedes = try c.decodeIfPresent(UUID.self, forKey: .supersedes)
        delivery = try c.decodeIfPresent(TaskJobDelivery.self, forKey: .delivery) ?? .unknown
        createdAt = try c.serverDate(.createdAt)
        finishedAt = try c.serverDateIfPresent(.finishedAt)
        failure = try c.decodeIfPresent(ErrandFailureCode.self, forKey: .failure)
        result = try c.decodeIfPresent(TaskJobResult.self, forKey: .result)
        resultDigest = try c.decodeIfPresent(String.self, forKey: .resultDigest)
    }

    /// Done, nobody has had it, and there is something to say. Anything else is not spoken.
    public var isReadyToSpeak: Bool {
        guard state == .done, delivery == .pending, let spoken = result?.spoken else { return false }
        return !spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
