import Foundation

// The voice agent's one `do_task` tool, answered by the app (decision 2026-12-12-one-task-door). The agent passes the
// person's words and a speed; the app checks them, starts (or revises) the task on the server and answers with one short
// line of what to say next. Pure logic, so it is tested on Linux; the voice controller only has to pass the call's
// parameters in and the reply text back out. Replies start with `started:`, `unknown:` or `failed:` like every other tool,
// so the activity log reads them the way it reads the others. Nothing here sends, books, pays or opens anything: a task
// only reads the web, and what it proposes comes back as cards (ASK-01).

/// What the agent passed, checked. Lengths count UTF-16 units like the server's schema.
public struct TaskJobToolCall: Equatable, Sendable {
    public static let maxWords = 1_000
    public static let maxBrief = 1_000
    public static let defaultLanguage = "pl"

    public enum Issue: Equatable, Sendable {
        case missingWords, wordsTooLong, briefTooLong, containsLink, languageNotACode
    }

    /// Why a call was refused, all the reasons in a fixed order.
    public struct Refusal: Error, Equatable, Sendable {
        public let issues: [Issue]
    }

    public let words: String
    public let speed: TaskJobSpeed
    /// Doddy's own note: what it assumed or what the conversation already said. Never the person's words.
    public let brief: String?
    public let language: String
    /// The person changed their mind about the task started a moment ago: replace it instead of starting a second one.
    public let replacesPrevious: Bool

    private struct Parameters: Decodable {
        let words: String?
        let speed: String?
        let brief: String?
        let language: String?
        let replacesPrevious: Bool?
        private enum CodingKeys: String, CodingKey { case words, speed, brief, language, replacesPrevious = "replaces_previous" }
    }

    /// Reads the tool call's parameters. A missing or unknown speed is `deep`, the slower, safer one.
    public static func parse(parametersJSON: Data) -> Result<TaskJobToolCall, Refusal> {
        guard let raw = try? JSONDecoder().decode(Parameters.self, from: parametersJSON) else { return .failure(Refusal(issues: [.missingWords])) }
        let words = (raw.words ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let brief = (raw.brief ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let language = (raw.language ?? defaultLanguage).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var issues: [Issue] = []
        if words.isEmpty { issues.append(.missingWords) } else if words.utf16.count > maxWords { issues.append(.wordsTooLong) }
        if brief.utf16.count > maxBrief { issues.append(.briefTooLong) }
        if !ErrandDraft.isLanguageCode(language) { issues.append(.languageNotACode) }
        // The server's researcher opens any link in a task's text, so none goes to it (ADR-716).
        if LinkShape.isIn(words) || LinkShape.isIn(brief) { issues.append(.containsLink) }
        guard issues.isEmpty else { return .failure(Refusal(issues: issues)) }
        return .success(TaskJobToolCall(words: words, speed: raw.speed.flatMap(TaskJobSpeed.init(rawValue:)) ?? .deep,
                                        brief: brief.isEmpty ? nil : brief, language: language, replacesPrevious: raw.replacesPrevious ?? false))
    }
}

/// What the tool needs from the server: `DoddyServerClient` conforms.
public protocol TaskJobStarter: Sendable {
    func startTask(_ request: TaskJobRequest) async throws -> TaskJobStarted
    func reviseTask(_ id: UUID, words: String, brief: String?, title: String?, context: TaskJobContext?,
                    language: String?, speed: TaskJobSpeed?) async throws -> TaskJobStarted
}

extension DoddyServerClient: TaskJobStarter {}

/// Answers `do_task`. Remembers the newest task so a changed mind replaces it.
public actor TaskJobTool {
    private let starter: any TaskJobStarter
    private var newest: UUID?

    public init(starter: any TaskJobStarter) { self.starter = starter }

    /// The reply the agent gets. Never throws: every failure is a sentence that says what happened and what to tell the person.
    public func run(parametersJSON: Data) async -> String {
        let call: TaskJobToolCall
        switch TaskJobToolCall.parse(parametersJSON: parametersJSON) {
        case .failure(let refusal): return TaskJobToolReply.notUnderstood(refusal.issues)
        case .success(let parsed): call = parsed
        }
        do {
            let started: TaskJobStarted
            if call.replacesPrevious, let previous = newest {
                started = try await starter.reviseTask(previous, words: call.words, brief: call.brief, title: nil, context: nil,
                                                       language: call.language, speed: call.speed)
            } else {
                started = try await starter.startTask(TaskJobRequest(words: call.words, language: call.language, speed: call.speed, brief: call.brief))
            }
            newest = started.id
            return TaskJobToolReply.started(started, revised: call.replacesPrevious && started.revision > 1)
        } catch let error as TaskJobError {
            // The previous task is gone on the server (deleted, or the account is new): start this one fresh.
            if call.replacesPrevious, error == .notFound, newest != nil {
                newest = nil
                return await run(parametersJSON: withoutReplace(parametersJSON))
            }
            return TaskJobToolReply.notStarted(error)
        } catch {
            return TaskJobToolReply.notStarted(.unknown)
        }
    }

    private func withoutReplace(_ json: Data) -> Data {
        guard var object = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else { return json }
        object["replaces_previous"] = false
        return (try? JSONSerialization.data(withJSONObject: object)) ?? json
    }
}

public enum TaskJobToolReply {
    public static func started(_ started: TaskJobStarted, revised: Bool) -> String {
        if started.duplicate {
            return "started: this same task is already being worked on, so Doddy did not start a second one. Tell the person in one short line that it's still on it."
        }
        let replaced = revised ? " The earlier task was replaced by this one, and its answer will not be told." : ""
        switch started.speed {
        case .quick:
            return "started: Doddy's server is looking this up now and should have the answer in about a minute.\(replaced) Say one short line that you're checking "
                + "(e.g. 'Sprawdzam, daj mi chwilę.') and carry on talking. Don't guess the answer and don't look it up yourself. When it is ready the app sends it to you "
                + "as a message that starts with (app): tell it then. If the conversation ends first, it waits in Messages."
        case .deep:
            return "started: Doddy's server works on this in the background.\(replaced) The answer arrives as Doddy's message in Messages in the app, "
                + "with a notification if the person allowed Doddy's notifications. Say in one short line that you're on it and the answer comes to Messages; they can close the app."
        }
    }

    /// The call was started, or may have been, and failed or was refused. `unknown` is never reported as success.
    public static func notStarted(_ error: TaskJobError) -> String {
        switch error {
        case .unknown:
            return "unknown: the app couldn't confirm the task started; it may be running. If the person asks again, call do_task again with the same words: "
                + "Doddy's server won't start a second copy of a task that is already open."
        case .server(.offline):
            return "failed: Doddy's server couldn't be reached, so nothing was started. Tell the person, and offer to try again when they're online."
        case .disabled:
            return "failed: Doddy can't work on tasks yet: it's switched off or not set up on Doddy's server. Nothing was started. Answer what you can yourself, and say plainly what you could not check."
        case .tooManyOpen:
            return "failed: the person already has as many open tasks as Doddy's server allows. Nothing was started. Offer to wait until one finishes, or to cancel one in the app."
        case .dailyLimit(let forEveryone):
            return (forEveryone ? "failed: Doddy's server has taken as many tasks today as it allows for everyone."
                                : "failed: the person has handed over as many tasks today as Doddy's server allows for one person.")
                + " Nothing was started. It can be asked again tomorrow. Answer what you can yourself, and say plainly what you could not check."
        case .invalid(let fields):
            let named = fields.isEmpty ? "the request" : fields.joined(separator: ", ")
            return "failed: Doddy's server didn't accept \(named). Nothing was started. Ask again with plain words and no links."
        case .notFound, .staleResult, .conflict, .server:
            return "failed: Doddy's server gave an answer the app didn't expect. Nothing was started. Tell the person, and offer to try again."
        }
    }

    public static func notUnderstood(_ issues: [TaskJobToolCall.Issue]) -> String {
        let reasons = issues.map { issue -> String in
            switch issue {
            case .missingWords: "words is empty: pass what the person asked for, in their own words"
            case .wordsTooLong: "words is longer than \(TaskJobToolCall.maxWords) characters: shorten it without changing what was asked"
            case .briefTooLong: "brief is longer than \(TaskJobToolCall.maxBrief) characters"
            case .containsLink: "words or brief contains a link: say the site's name instead, never a link"
            case .languageNotACode: "language must be a two-letter code such as 'pl' or 'en'"
            }
        }
        return "failed: nothing was started, because " + reasons.joined(separator: "; ") + ". Fix it and call do_task again, without asking the person anything."
    }
}
