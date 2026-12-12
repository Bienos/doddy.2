import Foundation

// The app's calls to the task routes (server/messaging `src/routes/tasks.ts`). Like the errands client: nothing is reported
// as started, revised or delivered unless the server said so. A start whose answer never came back is `unknown`, and the
// same request may then be sent again: the server returns the task that is already open instead of starting a second one.

/// Why a task call failed, with what the app can tell the user.
public enum TaskJobError: Error, Equatable, Sendable {
    case server(ServerError)
    /// The request may have reached the server but no answer came back. Sending the same request again is safe.
    case unknown
    /// Tasks are off or not set up on the server (503 `errands_disabled`).
    case disabled
    /// The account has as many open tasks as the server allows (409 `too_many_open_tasks`).
    case tooManyOpen
    /// The day's tasks are used up (429 `task_daily_limit`): the account's own, or the server's for everyone.
    case dailyLimit(forEveryone: Bool)
    /// A field the server refused (400); a field holding a link is named here, never its text.
    case invalid(fields: [String])
    case notFound
    /// A newer revision replaced this result, so it must not be spoken (409 `stale_result`).
    case staleResult
    /// Another 409, with the server's code (`no_result` while it still runs).
    case conflict(String)
}

/// How the person had a result.
public enum TaskJobDeliveryHow: String, Encodable, Sendable { case spoken, seen }

extension DoddyServerClient {
    /// Creates and queues a task in one call. A repeat of an open task returns that task (`duplicate`).
    public func startTask(_ request: TaskJobRequest) async throws -> TaskJobStarted {
        try await startedTask("/v1/tasks", body: try Self.json(CreateTaskBody(request)))
    }

    /// The person changed their mind: the old task stops and a result nobody had is dropped; this is a new revision.
    public func reviseTask(_ id: UUID, words: String, brief: String? = nil, title: String? = nil, context: TaskJobContext? = nil,
                           language: String? = nil, speed: TaskJobSpeed? = nil) async throws -> TaskJobStarted {
        let body = ReviseTaskBody(words: words, brief: brief, title: title, context: context, language: language, speed: speed)
        return try await startedTask("/v1/tasks/\(Self.id(id))/revise", body: try Self.json(body))
    }

    /// Finished tasks nobody has had yet, each with its result: what the app speaks or shows next.
    public func pendingTasks() async throws -> [TaskJobSnapshot] {
        let list: TaskJobList = try await taskJSON("/v1/tasks?delivery=pending")
        return list.tasks
    }

    /// Newest first, short rows.
    public func tasks() async throws -> [TaskJobSnapshot] {
        let list: TaskJobList = try await taskJSON("/v1/tasks")
        return list.tasks
    }

    public func taskSnapshot(_ id: UUID) async throws -> TaskJobSnapshot {
        try await taskJSON("/v1/tasks/\(Self.id(id))")
    }

    public func cancelTask(_ id: UUID) async throws {
        let response = try await taskRequest(.post, "/v1/tasks/\(Self.id(id))/cancel", body: nil)
        guard response.status == 204 else { throw Self.taskError(from: response) }
    }

    /// Says the person has had the result. Call it only after the result was handed to the voice or shown on screen. The
    /// first answer stays: asking again returns what the server already has.
    @discardableResult
    public func markTaskDelivered(_ id: UUID, how: TaskJobDeliveryHow) async throws -> TaskJobDelivery {
        let response = try await taskRequest(.post, "/v1/tasks/\(Self.id(id))/delivered", body: try Self.json(DeliveredBody(how: how)))
        guard response.status == 200, let reply = try? JSONDecoder().decode(DeliveredReply.self, from: response.body)
        else { throw Self.taskError(from: response) }
        return reply.delivery
    }

    // MARK: Plumbing

    private func startedTask(_ path: String, body: Data) async throws -> TaskJobStarted {
        let response: ServerResponse
        do {
            response = try await taskRequest(.post, path, body: body, startsSomething: true)
        } catch is OutcomeUnknown {
            throw TaskJobError.unknown
        }
        // 201 for a new task, 200 for the one already open.
        guard response.status == 201 || response.status == 200,
              let started = try? JSONDecoder().decode(TaskJobStarted.self, from: response.body)
        else {
            if [500, 502, 504].contains(response.status) { throw TaskJobError.unknown }
            throw Self.taskError(from: response)
        }
        return started
    }

    private func taskRequest(_ method: HTTPMethod, _ path: String, body: Data?, startsSomething: Bool = false) async throws -> ServerResponse {
        do {
            return try await authorized(method, path, body: body, startsSomething: startsSomething)
        } catch let error as ServerError {
            throw TaskJobError.server(error)
        }
    }

    private func taskJSON<T: Decodable>(_ path: String) async throws -> T {
        let response = try await taskRequest(.get, path, body: nil)
        guard response.status == 200, let value = try? JSONDecoder().decode(T.self, from: response.body)
        else { throw Self.taskError(from: response) }
        return value
    }

    static func taskError(from response: ServerResponse) -> TaskJobError {
        let body = try? JSONDecoder().decode(TaskJobRefusal.self, from: response.body)
        switch (response.status, body?.error ?? "") {
        case (409, "too_many_open_tasks"): return .tooManyOpen
        case (409, "stale_result"): return .staleResult
        case (409, let code): return .conflict(code)
        case (503, "errands_disabled"): return .disabled
        case (429, "task_daily_limit"): return .dailyLimit(forEveryone: body?.scope == "server")
        case (400, _): return .invalid(fields: body?.fields ?? [])
        case (404, _): return .notFound
        default: return .server(error(from: response))
        }
    }
}

/// Exactly the fields the server's schema takes; nil fields aren't sent.
private struct CreateTaskBody: Encodable {
    let words: String
    let language: String
    let speed: TaskJobSpeed
    let brief: String?
    let title: String?
    let context: TaskJobContext?

    init(_ request: TaskJobRequest) {
        words = request.words
        language = request.language
        speed = request.speed
        brief = request.brief
        title = request.title
        context = request.context
    }
}

private struct ReviseTaskBody: Encodable {
    let words: String
    let brief: String?
    let title: String?
    let context: TaskJobContext?
    let language: String?
    let speed: TaskJobSpeed?
}

private struct DeliveredBody: Encodable { let how: TaskJobDeliveryHow }
private struct DeliveredReply: Decodable { let delivery: TaskJobDelivery }
private struct TaskJobList: Decodable { let tasks: [TaskJobSnapshot] }
private struct TaskJobRefusal: Decodable { let error: String?; let fields: [String]?; let scope: String? }
