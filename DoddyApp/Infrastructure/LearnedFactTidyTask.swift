import BackgroundTasks
import DoddyCore
import Foundation
import OSLog
import UIKit

/// The background tidy of learned facts (docs/architecture/LEARNING_LOOP.md "Background tidy"): one iOS background
/// processing task that runs only while the iPhone charges, needs no network and sends nothing anywhere. The rules
/// (which facts are repeats, which is kept, the cap per run) are `LearnedFactTidy` in DoddyCore, tested on Linux; this
/// only registers the task, asks iOS for it when Doddy goes to the background, and stops the work when iOS's time is up.
/// With learning off nothing is asked for, and a task already asked for does nothing.
enum LearnedFactTidyTask {
    /// Also in `BGTaskSchedulerPermittedIdentifiers` (Config/Doddy-Info.plist), as `$(PRODUCT_BUNDLE_IDENTIFIER).learning-tidy`.
    static var identifier: String { (Bundle.main.bundleIdentifier ?? "com.bienos.doddy2") + ".learning-tidy" }
    /// At most one run a day is asked for; iOS picks the moment (charging, usually overnight).
    static let interval: TimeInterval = 24 * 3_600

    private static let log = Logger(subsystem: "com.bienos.doddy2.dev", category: "learning-tidy")

    private static var learningOn: Bool { UserDefaults.standard.bool(forKey: PreferenceKey.learningOn) }

    /// Once, in `DoddyApp.init()`: iOS needs the handler before the app finishes launching.
    @MainActor
    static func register() {
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            guard let task = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            run(task)
        }
        guard registered else {
            log.error("background tidy not registered")
            return
        }
        BackgroundObserver.shared.install()
    }

    /// Asks iOS for the next run, or withdraws the request with learning off.
    static func schedule() {
        guard learningOn else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            return
        }
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: interval)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // The simulator and a phone with Background App Refresh off refuse; the tidy just doesn't run.
            log.error("background tidy not scheduled: \(String(describing: error), privacy: .public)")
        }
    }

    private static func run(_ task: BGProcessingTask) {
        schedule()
        let stop = StopFlag()
        let completion = Completion(task)
        task.expirationHandler = { stop.set() }
        guard let service = AppEnvironment.shared.learningService else {
            completion.finish(success: true)
            return
        }
        let tidy = LearnedFactTidy(facts: service.facts)
        Task.detached(priority: .background) {
            do {
                let report = try await tidy.run(learningOn: learningOn, shouldContinue: { !stop.isSet && learningOn })
                // Counts only: never a fact's words.
                log.info("background tidy \(String(describing: report.outcome), privacy: .public): merged \(report.merged.count), due for review \(report.dueForReview.count)")
                completion.finish(success: report.outcome != .stoppedEarly)
            } catch {
                log.error("background tidy failed: \(String(describing: error), privacy: .public)")
                completion.finish(success: false)
            }
        }
    }

    /// Set by the expiration handler (any thread), read before every write.
    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        var isSet: Bool { lock.withLock { stopped } }
        func set() { lock.withLock { stopped = true } }
    }

    /// `setTaskCompleted` exactly once. `@unchecked Sendable`: the task is only touched under the lock.
    private final class Completion: @unchecked Sendable {
        private let lock = NSLock()
        private var task: BGProcessingTask?
        init(_ task: BGProcessingTask) { self.task = task }
        func finish(success: Bool) {
            let pending = lock.withLock { () -> BGProcessingTask? in
                defer { task = nil }
                return task
            }
            pending?.setTaskCompleted(success: success)
        }
    }

    /// Asks for the next run each time Doddy goes to the background.
    @MainActor
    private final class BackgroundObserver {
        static let shared = BackgroundObserver()
        private var observer: NSObjectProtocol?

        func install() {
            guard observer == nil else { return }
            observer = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { _ in
                LearnedFactTidyTask.schedule()
            }
        }
    }
}
