import DoddyCore
import Foundation
import Observation

// Fare watches (owner, 1 Dec 2026). The app's side of the Fare watches screen: it holds DoddyCore's
// `FareWatchesScreenState` and applies each server answer to it. The rules and every sentence are in DoddyCore
// (FareWatchesScreen.swift), where Linux tests hold them; nothing here says a watch is listed or stopped unless the
// server's answer said so. Nothing is stored on this iPhone.

@MainActor
@Observable
final class FareWatchesModel {
    /// One model for the Trips row and the screen, so they never disagree. The server is looked up each time, so a server
    /// address set after launch is used.
    static let shared = FareWatchesModel(backend: { ServerConfig.client() })

    private let backendProvider: @MainActor () -> (any FareWatchScreenBackend)?
    private let isPaused: @MainActor () -> Bool
    private var language: NotificationLanguage { NotificationLanguage.current }

    private(set) var state = FareWatchesScreenState()
    private(set) var isRefreshing = false

    init(backend: @escaping @MainActor () -> (any FareWatchScreenBackend)?,
         isPaused: @escaping @MainActor () -> Bool = { UserDefaults.standard.bool(forKey: ConnectionPause.preferenceKey) }) {
        self.backendProvider = backend
        self.isPaused = isPaused
    }

    /// Reads the list from the server. Opening the screen never makes a server account.
    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let load = await FareWatchesScreen.load(backend: backendProvider(), isPaused: isPaused())
        state.apply(load, language)
    }

    /// Stops a watch after the person confirmed. The row goes only after the server's answer; a refusal is said in words
    /// and the list is read again, so it shows what the server holds.
    func stop(_ watch: FareWatch) async {
        guard state.beginStop(watch.id) else { return }
        let outcome = await FareWatchesScreen.stop(watch, backend: backendProvider())
        state.apply(outcome, id: watch.id, language)
        if case .failed = outcome { await refresh() }
    }
}
