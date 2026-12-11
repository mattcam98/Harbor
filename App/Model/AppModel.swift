import Foundation
import HarborCore
import HarborPlatform
import HarborSigning
import Observation
import SideSign
import UIKit

/// Everything the interface shows and can do.
///
/// One model, split by concern: this file holds the state, launching,
/// pairing, the account and the helpers every task uses; the rest is in
/// `AppModel+Guests` (apps inside Harbor), `AppModel+Sources` (sources,
/// downloads and updates), `AppModel+Installed` (apps on the Home Screen),
/// `AppModel+Renewal` and `AppModel+Storage`. Views read the state and
/// ask for changes through the model's methods; they never set it.
@MainActor
@Observable
final class AppModel {
    // MARK: Types

    enum PairingState: Equatable {
        case missing
        case stored
        /// Connected, with the device's identifier as proof.
        case connected(deviceIdentifier: String)
    }

    /// A pending two-factor question. Answer it with `answerCode`.
    struct CodeRequest: Identifiable, Equatable {
        let id = UUID()
        var prompt: VerificationPrompt
    }

    /// A pending question about existing certificates. Answer it with
    /// `answerRevocation`.
    struct RevocationRequest: Identifiable {
        let id = UUID()
        var certificates: [X509Certificate]
    }

    /// A configuration profile, at the address Safari is sent to.
    struct ShortcutOffer: Identifiable {
        let id = UUID()
        var name: String
        var address: URL
        /// Serves the profile to this device. It stops when the offer goes.
        let server: LoopbackFileServer
    }

    /// How a guest is run.
    enum LaunchMode {
        /// In its own process, with Harbor still there underneath: the user
        /// can come back to Harbor and have several apps open.
        case beside
        /// Harbor's own process becomes the app. Nothing of Harbor is left
        /// until the app is closed. For apps that will not run the other way.
        case wholeApp
    }

    enum AutomationHealth {
        case notSetUp, working, failing, stopped
    }

    enum RenewalError: Error, Equatable {
        /// There is no profile to renew, as on the simulator.
        case notSigned
        /// The certificate Harbor was signed with is gone from the account.
        case certificateGone
        /// Apple answered, but the named app's end date did not move.
        case notExtended(String)
    }

    enum GuestError: Error, Equatable {
        case certificateRequired
        /// iOS will not load the signed guest; `reason` is what it said.
        case signatureRejected(reason: String)
    }

    /// Where Harbor keeps its settings and records in `UserDefaults`. None
    /// is a secret: those live in the keychain (`SecretStore`).
    enum Key {
        static let expiryReminders = "HarborExpiryReminders"
        static let lastAutomaticRenewal = "HarborLastAutomaticRenewal"
        static let lastAutomaticFailure = "HarborLastAutomaticFailure"
        static let notifyAfterRenewal = "HarborNotifyAfterRenewal"
        static let fullScreenApps = "HarborAlwaysFullScreenApps"
        static let checksForUpdates = "HarborChecksForUpdates"
        static let mentionedUpdates = "HarborMentionedUpdates"
        static let renewedUntil = "HarborRenewedUntil"
        static let renewedProfile = "HarborRenewedProfile"
        /// Lists from when the default was the other way round, removed at
        /// launch: until 20 November 2026 apps opened beside Harbor unless
        /// switched on (the first), then full screen unless switched off
        /// (the second), until 11 December 2026.
        static let retiredFullScreenApps = "HarborFullScreenApps"
        static let retiredBesideHarborApps = "HarborBesideHarborApps"
    }

    // MARK: Work in progress

    /// A short description of the work in progress, or `nil` when idle.
    /// Work is noted in the journal while it runs, so work cut short by
    /// the process ending is reported at the next start.
    var activity: String? {
        didSet {
            if oldValue == nil, let activity {
                try? services.journal.begin(activity)
            } else if activity == nil, oldValue != nil {
                services.journal.end()
            }
        }
    }
    var isBusy: Bool { activity != nil }
    var problem: Problem?
    private(set) var codeRequest: CodeRequest?
    var revocationRequest: RevocationRequest?
    /// The download in progress, or the updates being put in place.
    var download: Task<Void, Never>?
    /// Whether it can still be stopped: until what was downloaded passes its
    /// check. After that the app is being put in place, and stopping half
    /// way would leave it unsigned.
    var canCancelDownload = false
    var isDownloading: Bool { download != nil && canCancelDownload }

    // MARK: Device and account

    private(set) var pairing: PairingState = .missing
    /// Launched in the background, where connecting waits until Harbor is
    /// opened.
    private var connectsWhenOpened = false
    private(set) var appleID: String?
    /// The imported signing certificate, or `nil` when there is none.
    var signingIdentity: IdentitySummary?
    var hasSigningIdentity: Bool { signingIdentity != nil }
    /// Pairing this iPhone with Harbor itself, on iOS 27 and later.
    let phonePairing: PhonePairing

    // MARK: Apps

    /// Apps installed on the Home Screen, which Harbor signed and renews.
    var apps: [InstalledApp] = []
    /// Apps installed inside Harbor's container.
    var guests: [GuestApp] = []
    /// Guests running beside Harbor, each in its own process.
    let sessions = GuestSessions()
    /// The apps the user chose to always open full screen, by folder.
    ///
    /// Every app opens inside Harbor unless switched on here: in an app
    /// extension, beside Harbor, so several can be open at once and Harbor
    /// stays a tap away. iOS gives an app extension neither Picture in
    /// Picture nor a card of its own in the app switcher. Full screen,
    /// Harbor's own process becomes the app, which then gets both, as an
    /// app opened from LiveContainer does. Harbor's interface is gone until
    /// the app is closed, and comes back about 30 seconds after the app is
    /// left idle (`GuestFixes/HandBack.m`).
    var fullScreenApps: Set<String> = {
        UserDefaults.standard.removeObject(forKey: Key.retiredFullScreenApps)
        UserDefaults.standard.removeObject(forKey: Key.retiredBesideHarborApps)
        return Set(UserDefaults.standard.stringArray(forKey: Key.fullScreenApps) ?? [])
    }()
    /// A Home Screen shortcut waiting for the user to install it.
    var shortcutOffer: ShortcutOffer?
    /// The bundle identifier of the guest a link is opening, while Harbor
    /// gets it on screen. Harbor's own interface is covered meanwhile.
    var openingFromLink: String?
    /// Guests' own icons, by folder. `nil` is remembered too.
    @ObservationIgnored var icons: [String: UIImage?] = [:]

    // MARK: Sources and updates

    /// The sources of apps the user has added.
    var sources: [SavedSource] = []
    /// A source a link asked to add, waiting for the user to agree.
    var linkedSource: URL?
    /// Sources already read since launch, by address.
    var catalogues: [String: SourceCatalogue] = [:]
    /// Where each app in Harbor came from, by bundle identifier.
    var origins: [String: AppOrigin] = [:]
    /// Newer versions offered by the sources the apps came from.
    var updates: [AppUpdate] = []
    /// Apps whose source has replaced the file of the version installed.
    var changedFiles: [ChangedFile] = []
    var isCheckingForUpdates = false
    var lastUpdateCheck: Date?
    /// Sources that couldn't be read at the last check, by name. Apps from
    /// them may have updates that aren't shown.
    var unreadSources: [String] = []
    /// Whether Harbor looks for updates by itself when it comes to the
    /// front. Looking reads the sources, as browsing them does; it never
    /// installs anything.
    var checksForUpdates = UserDefaults.standard.object(forKey: Key.checksForUpdates) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(checksForUpdates, forKey: Key.checksForUpdates)
            BackgroundWork.schedule(for: self)
        }
    }
    /// How long a check stays fresh before coming to the front looks again.
    static let updateCheckInterval: TimeInterval = 6 * 3600

    // MARK: Renewal

    /// When this copy of Harbor stops opening: the end of the profile it
    /// was installed with, or of the last renewal. `nil` where there is no
    /// profile, as on the simulator.
    var harborExpiry: Date?
    /// What the last renewal did, while Harbor stays open.
    var renewalNote: String?
    /// Whether iOS has been asked to warn ahead of that.
    var expiryReminders = UserDefaults.standard.bool(forKey: Key.expiryReminders)
    /// When a Shortcuts automation last asked Harbor to renew, which shows
    /// the automation is set up and running.
    var lastAutomaticRenewal = UserDefaults.standard.object(forKey: Key.lastAutomaticRenewal) as? Date
    /// Why that run failed, or `nil` when it worked.
    var lastAutomaticFailure = UserDefaults.standard.string(forKey: Key.lastAutomaticFailure)
    /// Whether an automatic renewal that renewed something says so. Failures
    /// are always reported.
    var notifiesAfterRenewal = UserDefaults.standard.bool(forKey: Key.notifyAfterRenewal) {
        didSet { UserDefaults.standard.set(notifiesAfterRenewal, forKey: Key.notifyAfterRenewal) }
    }

    /// Whether the automation has run recently enough to count as working:
    /// it runs daily, so two days without a run means it has stopped.
    var automationHealth: AutomationHealth {
        guard let last = lastAutomaticRenewal else { return .notSetUp }
        if lastAutomaticFailure != nil { return .failing }
        return clock.timeIntervalSince(last) > 48 * 3600 ? .stopped : .working
    }

    /// Now, as far as the interface is concerned. Moved on when Harbor comes
    /// to the front and when the day, clock or time zone changes, so dates
    /// such as "Tomorrow at 14:00" are redrawn.
    var clock = Date()

    func tick() {
        clock = Date()
    }

    // MARK: Storage

    /// The last measurement, or `nil` before the first.
    var storage: StorageReport?
    var isMeasuringStorage = false
    /// How much the last clean-up gave back, until the Storage screen closes.
    var storageFreed: Int64?

    // MARK: Internals

    let services: Services
    private var codeContinuation: CheckedContinuation<String?, Never>?
    private var revocationContinuation: CheckedContinuation<RevocationDecision, Never>?
    /// A link that arrived before the apps were loaded.
    var pendingLink: URL?
    var hasLoaded = false
    /// When this process started. Temporary files older than this were
    /// left by work that was stopped, and are removed.
    let launched = Date()
    /// Loading, started by whichever comes first: the interface, or a
    /// shortcut running Harbor in the background, where there is none.
    private var loading: Task<Void, Never>?

    init(services: Services) {
        self.services = services
        phonePairing = PhonePairing(secrets: services.secrets)
        phonePairing.onPaired = { [weak self] in
            guard let self else { return }
            self.pairing = .stored
            Task { await self.connect() }
        }
        sessions.onFailure = { [weak self] guest, reason in
            self?.problem = Problem(title: "\(guest.name) didn't open", detail: reason)
        }
        sessions.onShown = { session in
            let container = session.id == session.guest.defaultContainer ? nil : session.id
            QuickActions.opened(session.guest, container: container, scheme: Self.scheme)
        }
        Notices.showWhileOpen()
    }

    // MARK: Launch

    func start() async {
        if loading == nil {
            loading = Task { await load() }
        }
        await loading?.value
    }

    private func load() async {
        // Before anything starts work of its own and notes it.
        let interrupted = services.journal.takeInterrupted()
        sweepLeftovers()
        await perform("Loading") {
            self.appleID = try self.services.account.storedAppleID()
            self.apps = try await self.services.library.all()
            if try self.services.secrets.read(.pairingRecord) != nil {
                self.pairing = .stored
            }
            self.guests = try self.services.guests.apps()
            self.sources = try self.services.sources.all()
            self.origins = try self.services.origins.all()
            self.signingIdentity = try self.services.identities.load().map { IdentitySummary($0.certificate) }
            EngineBridge.setGuestsAreSigned(self.hasSigningIdentity)
        }
        // After what is stored, each on its own: a file from Setup that is
        // refused is reported, and keeps nothing else from loading.
        for take in [takePairingFromSetup, takeIdentityFromSetup] {
            do {
                _ = try take()
            } catch {
                problem = problem ?? Problem(error)
            }
        }
        if problem == nil, let interrupted {
            problem = Self.describe(interrupted: interrupted)
        }
        // A guest that failed to start leaves its reason behind for us.
        if problem == nil, let reason = EngineBridge.takeLastError() {
            problem = Problem(title: "The app didn't open", detail: reason)
        }
        QuickActions.keep(guests, scheme: Self.scheme)
        harborExpiry = Self.currentHarborExpiry()
        if expiryReminders, let harborExpiry {
            // Harbor was renewed since they were set: move them.
            _ = try? await ExpiryReminder.schedule(for: harborExpiry)
        }

        hasLoaded = true
        BackgroundWork.schedule(for: self)
        if let link = pendingLink {
            pendingLink = nil
            await open(link)
        }
        // Opened in the background, by a shortcut or for a task iOS gave
        // time for, only work that needs the iPhone connects to it.
        if pairing == .stored {
            if UIApplication.shared.applicationState == .background {
                connectsWhenOpened = true
            } else {
                await connectAtLaunch()
            }
        }

        #if targetEnvironment(simulator)
        await runSimulatorHooks()
        #endif
    }

    // MARK: Pairing

    /// Takes a pairing file Harbor Setup has left, when there is one.
    /// - Returns: whether there was one.
    @discardableResult
    private func takePairingFromSetup() throws -> Bool {
        let secrets = services.secrets
        let received = try services.pairingInbox.receive { record in
            try secrets.write(Redacted(record.raw.expose()), for: .pairingRecord)
        }
        if received {
            pairing = .stored
        }
        return received
    }

    /// Takes the signing certificate Harbor Setup has left, when there is
    /// one. It is the certificate this copy of Harbor was signed with.
    @discardableResult
    private func takeIdentityFromSetup() throws -> Bool {
        let identities = services.identities
        var summary: IdentitySummary?
        let received = try services.identityInbox.receive { file in
            // Setup writes the file without a password; it never leaves the
            // cable and Harbor's own storage.
            let identity = try identities.importPKCS12(
                file, password: Redacted(""), acceptedCertificates: Self.certificatesThisInstallAccepts())
            summary = IdentitySummary(identity.certificate)
        }
        if received, let summary {
            signingIdentity = summary
            EngineBridge.setGuestsAreSigned(true)
        }
        return received
    }

    /// Harbor has come to the front. Setup may have left things for it
    /// while it was in the background.
    func cameToFront() async {
        guard hasLoaded, !isBusy else { return }
        do {
            try takeIdentityFromSetup()
            if try takePairingFromSetup() {
                await connect()
            } else if connectsWhenOpened, pairing == .stored {
                // Launched in the background, and now opened: as at launch.
                connectsWhenOpened = false
                await connectAtLaunch()
            }
        } catch {
            problem = Problem(error)
        }
        BackgroundWork.schedule(for: self)
        await checkForUpdatesIfDue()
    }

    func importPairing(from url: URL) async {
        await perform("Importing pairing file") {
            let data = try Self.readSecurityScoped(url)
            // Validate before storing, so a bad file never replaces a good one.
            _ = try PairingRecord(propertyList: data)
            try self.services.secrets.write(Redacted(data), for: .pairingRecord)
            self.pairing = .stored
        }
        if pairing == .stored {
            await connect()
        }
    }

    func connect() async {
        await perform("Connecting", quietIfBusy: true) {
            try await self.connectNow()
        }
    }

    /// Connects as Harbor opens. LocalDevVPN being off then is no reason
    /// for an alert: This iPhone shows it isn't connected, and whatever
    /// needs the connection next says to turn the VPN on.
    private func connectAtLaunch() async {
        guard activity == nil else { return }
        activity = "Connecting"
        defer { activity = nil }
        do {
            try await connectNow()
        } catch let error where Self.isPassing(error) {
            // Stays paired; connected on demand.
        } catch {
            problem = Problem(error)
        }
    }

    private func connectNow() async throws {
        guard let stored = try services.secrets.read(.pairingRecord) else {
            throw DeviceIssue.pairingMissing
        }
        let record = try PairingRecord(propertyList: stored.expose())
        try await services.transport.connect(using: record)
        let identifier = try await services.transport.deviceIdentifier()
        pairing = .connected(deviceIdentifier: identifier)
    }

    func connectIfNeeded() async throws {
        if case .connected = pairing { return }
        try await connectNow()
    }

    // MARK: Account

    func signIn(appleID: String, password: String, rememberPassword: Bool) async {
        await perform("Signing in") {
            let signedIn = try await self.services.account.signIn(
                appleID: appleID,
                password: Redacted(password),
                rememberPassword: rememberPassword,
                verification: TwoFactor.handler { [weak self] prompt in
                    await self?.askForCode(prompt)
                }
            )
            self.appleID = signedIn.account.appleID
        }
    }

    func signOut() {
        do {
            try services.account.signOut()
            appleID = nil
        } catch {
            problem = Problem(error)
        }
    }

    private func askForCode(_ prompt: VerificationPrompt) async -> String? {
        await withCheckedContinuation { continuation in
            codeContinuation = continuation
            codeRequest = CodeRequest(prompt: prompt)
        }
    }

    /// Pass `nil` to cancel the sign-in.
    func answerCode(_ code: String?) {
        codeRequest = nil
        codeContinuation?.resume(returning: code)
        codeContinuation = nil
    }

    func askAboutCertificates(_ certificates: [X509Certificate]) async -> RevocationDecision {
        await withCheckedContinuation { continuation in
            revocationContinuation = continuation
            revocationRequest = RevocationRequest(certificates: certificates)
        }
    }

    func answerRevocation(_ decision: RevocationDecision) {
        revocationRequest = nil
        revocationContinuation?.resume(returning: decision)
        revocationContinuation = nil
    }

    /// Runs `work` again after problems that tend to pass by themselves:
    /// the VPN still connecting, the device or a server not answering.
    func withRetries<T>(_ work: () async throws -> T) async throws -> T {
        for delay in [5, 15] {
            do {
                return try await work()
            } catch let error where Self.isPassing(error) {
                // Connect afresh next time.
                if case .connected = pairing { pairing = .stored }
                let doing = activity
                activity = Self.isVPNOff(error) ? "Waiting for LocalDevVPN" : "No answer, trying again"
                try await Task.sleep(for: .seconds(delay))
                activity = doing
            }
        }
        return try await work()
    }

    private static func isVPNOff(_ error: any Error) -> Bool {
        if case DeviceIssue.vpnOff = error { return true }
        return false
    }

    static func isPassing(_ error: any Error) -> Bool {
        switch error {
        case DeviceIssue.vpnOff, DeviceIssue.deviceUnreachable:
            return true
        case let error as URLError:
            return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
                    .cannotFindHost, .dnsLookupFailed].contains(error.code)
        case ServerAnisette.Failure.allServersFailed(let failures):
            // The network, not the servers' answers: worth trying again.
            return failures.allSatisfy(\.isPassing)
        default:
            return false
        }
    }

    /// Runs `work`, which talks to Apple, with the stored session. When
    /// Apple has ended the session, Harbor signs in again with the password
    /// the user chose to remember, once, and runs `work` again; with none
    /// kept, the user is asked to sign in. A two-factor question is put to
    /// the user only while Harbor is on screen to answer it.
    func withAccount<T>(_ work: (SignedInAccount) async throws -> T) async throws -> T {
        guard let account = try await services.account.restore() else {
            throw AccountError.signInRequired
        }
        do {
            return try await work(account)
        } catch where AccountService.isSessionRejected(error) {
            let onScreen = UIApplication.shared.applicationState == .active
            let renewed = try await services.account.renewSession(
                verification: onScreen ? TwoFactor.handler { [weak self] in await self?.askForCode($0) } : nil)
            appleID = renewed.account.appleID
            return try await work(renewed)
        }
    }

    // MARK: Helpers

    /// Runs `work` with `description` in the progress banner. Only one runs
    /// at a time; the interface is disabled meanwhile, so a request that
    /// arrives anyway came from a link or an icon, and is told why nothing
    /// happened unless `quietIfBusy`.
    func perform(_ description: String, quietIfBusy: Bool = false, _ work: () async throws -> Void) async {
        guard activity == nil else {
            if !quietIfBusy {
                problem = Problem(title: "Harbor is busy", detail: "Try again when the current task has finished.")
            }
            return
        }
        activity = description
        defer { activity = nil }
        do {
            try await work()
        } catch is CancellationError {
            // The user stopped it; there is nothing to report.
        } catch {
            problem = Problem(error)
        }
    }

    static func describe(interrupted entry: WorkJournal.Entry) -> Problem {
        let what = entry.description.components(separatedBy: " · ").first ?? entry.description
        let detail = switch entry.kind {
        case .renewal:
            "Harbor was closed before it finished. Tap Renew to finish; nothing was lost."
        case .appChange:
            "Harbor was closed before it finished. The app is as it was, or the new version, which Harbor signs when you open it. Try again if it isn't the version you wanted."
        case .other:
            "Harbor was closed before it finished. Try it again."
        }
        return Problem(title: "\(what) didn't finish", detail: detail)
    }

    static func describe(_ step: InstallPipeline.Step) -> String {
        switch step {
        case .unpack: "Unpacking"
        case .registerDevice: "Registering iPhone"
        case .certificate: "Preparing certificate"
        case .profiles: "Getting profiles"
        case .sign: "Signing"
        case .install: "Installing"
        }
    }

    static func readSecurityScoped(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try Data(contentsOf: url)
    }

    /// Copies a picked file into Harbor's own space, so work on it does not
    /// depend on access to the original.
    static func copySecurityScoped(_ url: URL) throws -> URL {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("harbor-import-\(UUID().uuidString).ipa")
        try FileManager.default.copyItem(at: url, to: destination)
        return destination
    }
}
