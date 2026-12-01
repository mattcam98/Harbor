import BackgroundTasks
import Foundation
import HarborCore

/// Work iOS may give Harbor time for while it isn't open (section 5 of
/// docs/ARCHITECTURE.md). iOS decides whether and when; nothing relies on
/// it. The Shortcuts automation stays the reliable path for renewing, and
/// these runs only add chances.
///
/// - `harbor.renew` (processing, needs the network): renews what is due,
///   from two days before the earliest expiry. A run that fails says
///   nothing: LocalDevVPN is often off when iOS chooses to run it, and the
///   automation or the next run catches up.
/// - `harbor.check` (app refresh): looks for app updates, when that is on,
///   and posts a notification for ones not mentioned before. It installs
///   nothing.
///
/// The identifiers are fixed, not derived from the bundle identifier,
/// which Harbor Setup changes when it signs.
@MainActor
enum BackgroundWork {
    nonisolated static let renewIdentifier = "harbor.renew"
    nonisolated static let checkIdentifier = "harbor.check"
    private static let checkInterval: TimeInterval = 6 * 3600

    /// Must run before Harbor finishes launching.
    nonisolated static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: renewIdentifier, using: nil) { task in
            run(task) { model in
                await model.renewInBackground()
                schedule(for: model)
            }
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: checkIdentifier, using: nil) { task in
            run(task) { model in
                await model.checkForUpdatesInBackground()
                schedule(for: model)
            }
        }
    }

    /// Asks for the next runs, replacing any earlier requests.
    static func schedule(for model: AppModel, now: Date = Date()) {
        let scheduler = BGTaskScheduler.shared

        if let due = model.nextRenewalDate {
            let request = BGProcessingTaskRequest(identifier: renewIdentifier)
            request.requiresNetworkConnectivity = true
            request.earliestBeginDate = max(due, now.addingTimeInterval(15 * 60))
            try? scheduler.submit(request)
        } else {
            scheduler.cancel(taskRequestWithIdentifier: renewIdentifier)
        }

        if model.checksForUpdates, !model.sources.isEmpty, !model.guests.isEmpty {
            let request = BGAppRefreshTaskRequest(identifier: checkIdentifier)
            request.earliestBeginDate = now.addingTimeInterval(checkInterval)
            try? scheduler.submit(request)
        } else {
            scheduler.cancel(taskRequestWithIdentifier: checkIdentifier)
        }
    }

    private nonisolated static func run(_ task: BGTask, _ work: @escaping @MainActor (AppModel) async -> Void) {
        nonisolated(unsafe) let task = task
        let running = Task { @MainActor in
            guard case .ready(let model) = Launch.shared.state else {
                task.setTaskCompleted(success: false)
                return
            }
            await model.start()
            await work(model)
            task.setTaskCompleted(success: !Task.isCancelled)
        }
        task.expirationHandler = { running.cancel() }
    }
}
