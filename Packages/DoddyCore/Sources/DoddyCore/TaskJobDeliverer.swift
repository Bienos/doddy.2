import Foundation

// Hands a finished task's result to the live conversation exactly once (decision 2026-12-12-one-task-door). One `tick()`
// looks at what is waiting and does at most one thing; the voice controller calls it on a timer while a conversation is
// live and when a push says a task finished. The order is what keeps a result from being spoken twice or lost:
//   1. the task is read again right before speaking, so a result a newer revision just dropped is never said;
//   2. the text goes to the voice; only if that worked is the server told `delivered`;
//   3. if telling the server fails after the voice had it, the task is remembered here and only the telling is retried,
//      never the speaking.
// Nothing here runs a proposal. The caller shows each as the app's usual approval card (ASK-01).

/// What the deliverer needs from the server: `DoddyServerClient` conforms.
public protocol TaskJobSource: Sendable {
    func pendingTasks() async throws -> [TaskJobSnapshot]
    func taskSnapshot(_ id: UUID) async throws -> TaskJobSnapshot
    @discardableResult func markTaskDelivered(_ id: UUID, how: TaskJobDeliveryHow) async throws -> TaskJobDelivery
}

extension DoddyServerClient: TaskJobSource {}

/// The live conversation, from the deliverer's side. `say` throws when the text could not be handed to the voice.
public protocol TaskJobSpeaker: Sendable {
    func say(_ text: String) async throws
}

public actor TaskJobDeliverer {
    public enum Outcome: Equatable, Sendable {
        /// Nothing finished is waiting.
        case nothing
        /// Something is ready but someone is talking (or the voice isn't ready): look again soon.
        case waiting
        /// There is no live conversation: Messages has it, and the server pushes it if nobody says delivered.
        case leftForMessages
        /// The voice was told and the server was told. The caller raises the task's proposals as approval cards.
        case spoke(TaskJobSnapshot)
        /// The voice was told, but the server couldn't be told yet: it will be retried and never spoken again.
        case spokeButNotRecorded(TaskJobSnapshot)
        /// Nothing was spoken: the server couldn't be read, or the voice refused the text. Try again next tick.
        case failed
    }

    private let source: any TaskJobSource
    private let speaker: any TaskJobSpeaker
    private let state: @Sendable () async -> (live: Bool, quiet: Bool)
    /// Spoken, but the server doesn't know yet.
    private var unrecorded: [UUID: TaskJobSnapshot] = [:]

    /// `state` says whether a conversation is live and whether nobody is talking right now.
    public init(source: any TaskJobSource, speaker: any TaskJobSpeaker, state: @escaping @Sendable () async -> (live: Bool, quiet: Bool)) {
        self.source = source
        self.speaker = speaker
        self.state = state
    }

    public func tick() async -> Outcome {
        // A task the voice already had comes first: tell the server, never speak it again.
        if let (id, task) = unrecorded.first {
            do {
                try await source.markTaskDelivered(id, how: .spoken)
                unrecorded[id] = nil
                return .spoke(task)
            } catch let error as TaskJobError where error == .staleResult || error == .notFound {
                // The server no longer wants it recorded (replaced or deleted). It was spoken; nothing more to do.
                unrecorded[id] = nil
            } catch {
                return .spokeButNotRecorded(task)
            }
        }

        let pending: [TaskJobSnapshot]
        do { pending = try await source.pendingTasks() } catch { return .failed }

        let now = await state()
        switch TaskJobHandoff.decide(pending: pending.filter { unrecorded[$0.id] == nil }, conversationLive: now.live, quiet: now.quiet) {
        case .nothing: return .nothing
        case .wait: return .waiting
        case .leaveForMessages: return .leftForMessages
        case .speak(let candidate):
            // Read it once more: a revision may have dropped it since the list was fetched.
            guard let fresh = try? await source.taskSnapshot(candidate.id) else { return .failed }
            guard fresh.isReadyToSpeak, let message = TaskJobVoice.message(for: fresh) else { return .nothing }
            // The conversation may have changed while the server was asked.
            let again = await state()
            guard again.live, again.quiet else { return again.live ? .waiting : .leftForMessages }
            do { try await speaker.say(message) } catch { return .failed }
            do {
                try await source.markTaskDelivered(fresh.id, how: .spoken)
                return .spoke(fresh)
            } catch {
                unrecorded[fresh.id] = fresh
                return .spokeButNotRecorded(fresh)
            }
        }
    }
}
