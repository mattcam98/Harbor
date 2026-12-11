import Foundation
import HarborCore
import HarborSigning
import SideSign
import UIKit

extension AppModel {
    // MARK: Renewing Harbor

    /// What a renewal did.
    struct RenewalSummary {
        /// The names of what was renewed; empty when nothing was due.
        var renewed: [String]
        var harborExpiry: Date?

        var message: String {
            let until = harborExpiry.map { " Harbor runs until \($0.dayAndTime(midSentence: true))." } ?? ""
            if renewed.isEmpty {
                return "Nothing needed renewing." + until
            }
            return "Renewed \(ListFormatter.localizedString(byJoining: renewed))." + until
        }
    }

    /// Renews this copy of Harbor from the phone: new profiles from Apple,
    /// installed over the loopback VPN. Nothing is reinstalled.
    func renewHarbor() async {
        await perform("Renewing Harbor") {
            let summary = try await self.withRetries {
                try await self.connectIfNeeded()
                let before = self.harborExpiry
                try await self.withAccount { try await self.renewHost(account: $0, previous: before) }
                return RenewalSummary(renewed: ["Harbor"], harborExpiry: self.harborExpiry)
            }
            self.renewalNote = summary.message
        }
    }

    /// How an automatic renewal ended.
    enum AutomaticOutcome {
        case renewed(RenewalSummary)
        case cancelled
        /// `message` is what Shortcuts shows: the problem's title and detail.
        case failed(Problem, message: String)
    }

    /// What the Renew Harbor action does when a shortcut or automation runs
    /// it, usually with Harbor in the background. Loads Harbor first if the
    /// shortcut is what started it.
    func renewFromShortcut(now: Date = Date()) async -> AutomaticOutcome {
        await start()
        // Asks iOS for time to finish if Harbor goes to the background
        // mid-renewal, as it does when a shortcut opened it.
        let background = BackgroundTime()
        background.begin("Renew Harbor")
        defer { background.end() }
        return await renewAutomatically(recorded: true, now: now)
    }

    /// What `harbor://renew` does, for shortcuts made before Harbor had its
    /// own action: renews Harbor, and the apps it installed, when they
    /// expire within two days (`RefreshPolicy.standard`), Harbor first.
    ///
    /// With a `callback` the result goes back to Shortcuts, which shows a
    /// failure itself. Without one, an automatic run reports by notification.
    func renewWhatIsDue(callback: XCallback? = nil, automatic: Bool = false, now: Date = Date()) async {
        // Only a shortcut asks for a reply, so only those runs say whether
        // the automation works. A plain link could come from anywhere.
        let outcome = await renewAutomatically(recorded: callback != nil, now: now)
        switch outcome {
        case .renewed(let summary):
            if let callback {
                var values = ["status": summary.renewed.isEmpty ? "current" : "renewed", "message": summary.message]
                // In the iPhone's time zone, with its offset, so a shortcut
                // that shows it shows local time.
                values["expires"] = summary.harborExpiry.map {
                    $0.formatted(Date.ISO8601FormatStyle(timeZoneSeparator: .colon, timeZone: .current))
                }
                await UIApplication.shared.open(callback.succeeded(values))
            }
        case .cancelled:
            // Shortcuts waits for an answer; don't leave it waiting.
            if let callback {
                await UIApplication.shared.open(callback.cancel ?? callback.failed("Renewal was cancelled."))
            }
        case .failed(let shown, let message):
            if let callback {
                await UIApplication.shared.open(callback.failed(message))
            } else if shown != .busy {
                problem = shown
                if automatic {
                    Notices.post(title: "Harbor Couldn't Renew", body: message)
                }
            }
        }
    }

    /// Renews what is due, waiting for whatever Harbor was doing first and
    /// retrying problems that pass by themselves. A `recorded` run counts
    /// toward the automation's status.
    private func renewAutomatically(recorded: Bool, now: Date) async -> AutomaticOutcome {
        if recorded {
            lastAutomaticRenewal = now
            UserDefaults.standard.set(now, forKey: Key.lastAutomaticRenewal)
            clock = now
        }
        // Harbor may be finishing something it started as it opened, such
        // as connecting. Wait for that rather than fail the shortcut.
        for _ in 0..<60 where activity != nil {
            try? await Task.sleep(for: .seconds(1))
        }
        guard activity == nil else {
            let message = "\(Problem.busy.title). \(Problem.busy.detail)"
            if recorded { recordAutomatic(failure: message) }
            return .failed(.busy, message: message)
        }
        activity = "Renewing"
        let outcome: Result<RenewalSummary, any Error>
        do {
            outcome = .success(try await withRetries { try await self.renewDue(now: now) })
        } catch {
            outcome = .failure(error)
        }
        activity = nil

        switch outcome {
        case .success(let summary):
            renewalNote = summary.message
            BackgroundWork.schedule(for: self)
            if recorded { recordAutomatic(failure: nil) }
            if notifiesAfterRenewal, !summary.renewed.isEmpty {
                Notices.post(title: "Harbor Renewed", body: summary.message)
            }
            return .renewed(summary)
        case .failure(let error) where error is CancellationError:
            return .cancelled
        case .failure(let error):
            let shown = Problem(error)
            let message = "\(shown.title). \(shown.detail)"
            if recorded { recordAutomatic(failure: message) }
            return .failed(shown, message: message)
        }
    }

    private func recordAutomatic(failure: String?) {
        lastAutomaticFailure = failure
        UserDefaults.standard.set(failure, forKey: Key.lastAutomaticFailure)
    }

    private func renewDue(now: Date) async throws -> RenewalSummary {
        let installed = try await services.library.all()
        var signed = installed.map(\.signedApp)
        if let expiry = Self.currentHarborExpiry() {
            signed.append(SignedApp(bundleIdentifier: Self.hostKey, name: "Harbor", expiry: expiry, isHost: true))
        }
        let plan = RefreshPlanner().plan(apps: signed, now: now)
        guard !plan.due.isEmpty else {
            return RenewalSummary(renewed: [], harborExpiry: Self.currentHarborExpiry())
        }

        try await connectIfNeeded()
        var renewed: [String] = []
        var failure: (any Error)?
        for item in plan.due {
            do {
                try await withAccount { account in
                    if item.isHost {
                        try await self.renewHost(account: account, previous: item.expiry)
                    } else if let app = installed.first(where: { $0.id == item.bundleIdentifier }) {
                        try await self.renewInstalled(app, account: account)
                    }
                }
                renewed.append(item.name)
            } catch where Self.isPassing(error) || error is CancellationError {
                // The next item would meet it too: retried as a whole, and
                // what was renewed is no longer due.
                throw error
            } catch {
                // One app's problem doesn't keep the others, due sooner
                // perhaps, from being renewed.
                failure = failure ?? error
            }
        }
        apps = try await services.library.all()
        if let failure { throw failure }
        return RenewalSummary(renewed: renewed, harborExpiry: harborExpiry)
    }

    private func renewHost(account: SignedInAccount, previous: Date?) async throws {
        guard let profile = Self.installedProfile() else { throw RenewalError.notSigned }
        let host = try HostRenewal.record(
            ofAppAt: Bundle.main.bundleURL,
            team: account.team,
            expiry: Self.currentHarborExpiry() ?? profile.expirationDate
        )
        let renewed: InstalledApp
        do {
            renewed = try await services.pipeline.refresh(host, account: account, deviceType: services.deviceType)
        } catch InstallError.reinstallRequired {
            throw RenewalError.certificateGone
        }
        // Apple can hand back the profile it already issued; that is not a
        // renewal, and saying it was would hide the expiry coming.
        if let previous, renewed.expiry <= previous {
            throw RenewalError.notExtended("Harbor")
        }
        // The profile inside the app does not change, so the new end date is
        // kept beside it, for this install only.
        UserDefaults.standard.set(renewed.expiry, forKey: Key.renewedUntil)
        UserDefaults.standard.set(profile.uuid.uuidString, forKey: Key.renewedProfile)
        harborExpiry = renewed.expiry
        if expiryReminders {
            _ = try? await ExpiryReminder.schedule(for: renewed.expiry)
        }
    }

    /// Stands for Harbor among the installed apps when planning a renewal.
    private static let hostKey = "harbor.host"

    /// When this copy of Harbor stops opening: the profile it was installed
    /// with, unless this same install has been renewed since.
    static func currentHarborExpiry() -> Date? {
        guard let profile = installedProfile() else { return nil }
        let defaults = UserDefaults.standard
        if defaults.string(forKey: Key.renewedProfile) == profile.uuid.uuidString,
           let renewed = defaults.object(forKey: Key.renewedUntil) as? Date,
           renewed > profile.expirationDate {
            return renewed
        }
        return profile.expirationDate
    }

    /// Turns the warnings ahead of Harbor's expiry on or off.
    func setExpiryReminders(_ wanted: Bool) async {
        guard let harborExpiry else { return }
        if wanted {
            do {
                guard try await ExpiryReminder.schedule(for: harborExpiry) else {
                    problem = Problem(
                        title: "Notifications are off",
                        detail: "Turn on notifications for Harbor in Settings, then try again.")
                    return
                }
            } catch {
                problem = Problem(error)
                return
            }
        } else {
            ExpiryReminder.cancel()
        }
        expiryReminders = wanted
        UserDefaults.standard.set(wanted, forKey: Key.expiryReminders)
    }

    /// When the next renewal is due: two days before the earliest expiry
    /// of Harbor or an app it installed. `nil` when nothing is signed.
    var nextRenewalDate: Date? {
        let expiries = apps.map(\.expiry) + [harborExpiry].compactMap { $0 }
        return expiries.min().map { $0.addingTimeInterval(-RefreshPolicy.standard.leadTime) }
    }

    /// A renewal iOS gave Harbor time for in the background. Quiet when it
    /// fails, and not counted as the automation's run.
    func renewInBackground(now: Date = Date()) async {
        guard let due = nextRenewalDate, due <= now else { return }
        _ = await renewAutomatically(recorded: false, now: now)
    }
}
