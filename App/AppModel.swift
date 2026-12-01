import Foundation
import HarborCore
import HarborPlatform
import HarborSigning
import Observation
import SideSign
import UIKit

/// Everything the interface shows and can do.
@MainActor
@Observable
final class AppModel {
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

    private(set) var pairing: PairingState = .missing
    private(set) var appleID: String?
    private(set) var apps: [InstalledApp] = []
    /// Apps installed inside Harbor's container.
    private(set) var guests: [GuestApp] = []
    /// When this copy of Harbor stops opening: the end of the profile it
    /// was installed with, or of the last renewal. `nil` where there is no
    /// profile, as on the simulator.
    private(set) var harborExpiry: Date?
    /// What the last renewal did, while Harbor stays open.
    private(set) var renewalNote: String?
    /// Whether iOS has been asked to warn ahead of that.
    private(set) var expiryReminders = UserDefaults.standard.bool(forKey: AppModel.expiryRemindersKey)
    private static let expiryRemindersKey = "HarborExpiryReminders"
    /// When a Shortcuts automation last asked Harbor to renew, which shows
    /// the automation is set up and running.
    private(set) var lastAutomaticRenewal = UserDefaults.standard.object(forKey: AppModel.lastAutomaticKey) as? Date
    private static let lastAutomaticKey = "HarborLastAutomaticRenewal"
    /// Why that run failed, or `nil` when it worked.
    private(set) var lastAutomaticFailure = UserDefaults.standard.string(forKey: AppModel.lastFailureKey)
    private static let lastFailureKey = "HarborLastAutomaticFailure"

    /// Whether the automation has run recently enough to count as working:
    /// it runs daily, so two days without a run means it has stopped.
    var automationHealth: AutomationHealth {
        guard let last = lastAutomaticRenewal else { return .notSetUp }
        if lastAutomaticFailure != nil { return .failing }
        return clock.timeIntervalSince(last) > 48 * 3600 ? .stopped : .working
    }

    enum AutomationHealth {
        case notSetUp, working, failing, stopped
    }

    /// Now, as far as the interface is concerned. Moved on when Harbor comes
    /// to the front and when the day, clock or time zone changes, so dates
    /// such as "Tomorrow at 14:00" are redrawn.
    private(set) var clock = Date()

    func tick() {
        clock = Date()
    }
    /// Whether an automatic renewal that renewed something says so. Failures
    /// are always reported.
    var notifiesAfterRenewal = UserDefaults.standard.bool(forKey: AppModel.notifyKey) {
        didSet { UserDefaults.standard.set(notifiesAfterRenewal, forKey: Self.notifyKey) }
    }
    private static let notifyKey = "HarborNotifyAfterRenewal"

    /// Guests running beside Harbor, each in its own process.
    let sessions = GuestSessions()
    /// A Home Screen shortcut waiting for the user to install it.
    var shortcutOffer: ShortcutOffer?
    /// A source a link asked to add, waiting for the user to agree.
    var linkedSource: URL?
    /// The bundle identifier of the guest a link is opening, while Harbor
    /// gets it on screen. Harbor's own interface is covered meanwhile.
    private(set) var openingFromLink: String?

    /// How a guest is run.
    enum LaunchMode {
        /// In its own process, with Harbor still there underneath: the user
        /// can come back to Harbor and have several apps open.
        case beside
        /// Harbor's own process becomes the app. Nothing of Harbor is left
        /// until the app is closed. For apps that will not run the other way.
        case wholeApp
    }

    /// A configuration profile, at the address Safari is sent to.
    struct ShortcutOffer: Identifiable {
        let id = UUID()
        var name: String
        var address: URL
        /// Serves the profile to this device. It stops when the offer goes.
        let server: LoopbackFileServer
    }

    /// The sources of apps the user has added.
    private(set) var sources: [SavedSource] = []
    /// The download in progress, or the updates being put in place.
    private(set) var download: Task<Void, Never>?
    /// Whether it can still be stopped: until what was downloaded passes its
    /// check. After that the app is being put in place, and stopping half
    /// way would leave it unsigned.
    private(set) var canCancelDownload = false
    var isDownloading: Bool { download != nil && canCancelDownload }
    /// The imported signing certificate, or `nil` when there is none.
    private(set) var signingIdentity: IdentitySummary?
    var hasSigningIdentity: Bool { signingIdentity != nil }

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
    /// A short description of the work in progress, or `nil` when idle.
    /// Work is noted in the journal while it runs, so work cut short by
    /// the process ending is reported at the next start.
    private(set) var activity: String? {
        didSet {
            if oldValue == nil, let activity {
                try? services.journal.begin(activity)
            } else if activity == nil, oldValue != nil {
                services.journal.end()
            }
        }
    }
    var problem: Problem?
    private(set) var codeRequest: CodeRequest?
    private(set) var revocationRequest: RevocationRequest?

    /// A pending question about existing certificates. Answer it with
    /// `answerRevocation`.
    struct RevocationRequest: Identifiable {
        let id = UUID()
        var certificates: [X509Certificate]
    }

    private let services: Services
    private var codeContinuation: CheckedContinuation<String?, Never>?
    private var revocationContinuation: CheckedContinuation<RevocationDecision, Never>?
    /// Sources already read since launch, by address.
    private var catalogues: [String: SourceCatalogue] = [:]
    /// Guests' own icons, by folder. `nil` is remembered too.
    @ObservationIgnored private var icons: [String: UIImage?] = [:]
    /// A link that arrived before the apps were loaded.
    private var pendingLink: URL?
    private var hasLoaded = false
    /// When this process started. Temporary files older than this were
    /// left by work that was stopped, and are removed.
    private let launched = Date()
    /// Loading, started by whichever comes first: the interface, or a
    /// shortcut running Harbor in the background, where there is none.
    private var loading: Task<Void, Never>?

    /// Pairing this iPhone with Harbor itself, on iOS 27 and later.
    let phonePairing: PhonePairing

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

    var isBusy: Bool { activity != nil }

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
            try self.takePairingFromSetup()
            try self.takeIdentityFromSetup()
            self.guests = try self.services.guests.apps()
            self.sources = try self.services.sources.all()
            self.origins = try self.services.origins.all()
            self.signingIdentity = try self.services.identities.load().map { IdentitySummary($0.certificate) }
            EngineBridge.setGuestsAreSigned(self.hasSigningIdentity)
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
        if pairing == .stored {
            await connectAtLaunch()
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

    private func connectIfNeeded() async throws {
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

    // MARK: Apps

    func install(ipaAt url: URL) async {
        await perform("Installing") {
            let local = try Self.copySecurityScoped(url)
            defer { try? FileManager.default.removeItem(at: local) }

            // The VPN may have come on since Harbor last tried to connect.
            // Only connecting is retried: an install that got further
            // should not be started twice.
            try await self.withRetries { try await self.connectIfNeeded() }
            let account = try await self.currentAccount()
            let installed = try await self.services.pipeline.install(
                ipaAt: local,
                account: account,
                activeApps: self.activeAppIdentifiers,
                deviceType: self.services.deviceType,
                onExistingCertificates: { [weak self] certificates in
                    await self?.askAboutCertificates(certificates) ?? .cancel
                },
                progress: { [weak self] step in
                    Task { @MainActor in
                        // Only while the install is still running.
                        guard let self, self.activity != nil else { return }
                        self.activity = Self.describe(step)
                    }
                }
            )
            try await self.services.library.save(installed)
            self.apps = try await self.services.library.all()
        }
    }

    func refresh(_ app: InstalledApp) async {
        await perform("Renewing \(app.name)") {
            let refreshed = try await self.withRetries {
                try await self.connectIfNeeded()
                let account = try await self.currentAccount()
                return try await self.services.pipeline.refresh(
                    app, account: account, deviceType: self.services.deviceType)
            }
            guard refreshed.expiry > app.expiry else { throw RenewalError.notExtended(app.name) }
            try await self.services.library.save(refreshed)
            self.apps = try await self.services.library.all()
        }
    }

    private func askAboutCertificates(_ certificates: [X509Certificate]) async -> RevocationDecision {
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

    // MARK: Apps inside Harbor

    /// Puts an app into Harbor's container. It is not installed on the Home
    /// Screen and does not count towards the three-app limit.
    func addGuest(ipaAt url: URL) async {
        await perform("Adding to Harbor") {
            let local = try Self.copySecurityScoped(url)
            defer { try? FileManager.default.removeItem(at: local) }
            let guest = try await self.installGuest(fromIPAAt: local)
            // A copy from Files is no longer the source's: nothing says
            // where a newer one would come from.
            try self.recordOrigin(nil, of: guest)
        }
    }

    /// Unpacks an IPA that is already in Harbor's own space, adds the app to
    /// the container and signs it. With `expectedBundleIdentifier`, the IPA
    /// must be that app.
    @discardableResult
    private func installGuest(fromIPAAt local: URL, expectedBundleIdentifier: String? = nil) async throws -> GuestApp {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("harbor-guest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        activity = "Adding to Harbor"
        let library = services.guests
        let guest = try await Task.detached {
            try library.install(
                appBundleAt: IPA.unpack(local, into: work), expectedBundleIdentifier: expectedBundleIdentifier)
        }.value
        icons[guest.folderName] = nil
        guests = try library.apps()

        #if targetEnvironment(simulator)
        let bundle = library.bundleURL(of: guest)
        let signer = services.guestSigner
        try await Task.detached { try signer.signAdHoc(bundleAt: bundle) }.value
        #else
        if hasSigningIdentity {
            activity = "Signing \(guest.name)"
            try await sign(guest)
        }
        #endif
        return guest
    }

    // MARK: Sources

    /// Adds a source after reading it once, so an address that is not a
    /// source is never saved.
    func addSource(_ typed: String) async {
        await perform("Reading the source") {
            let url = try SourceList.address(from: typed)
            let catalogue = try await self.fetchCatalogue(url)
            self.catalogues[url.absoluteString] = catalogue
            self.sources = try self.services.sources.save(SavedSource(url: url, name: catalogue.name))
        }
    }

    func removeSource(_ source: SavedSource) {
        do {
            sources = try services.sources.remove(source)
            catalogues[source.id] = nil
        } catch {
            problem = Problem(error)
        }
    }

    /// What a source lists. Read once per launch unless `reload`.
    func catalogue(of source: SavedSource, reload: Bool = false) async throws -> SourceCatalogue {
        if !reload, let known = catalogues[source.id] {
            return known
        }
        let catalogue = try await fetchCatalogue(source.url)
        catalogues[source.id] = catalogue
        if catalogue.name != source.name {
            sources = try services.sources.save(SavedSource(url: source.url, name: catalogue.name))
        }
        return catalogue
    }

    private func fetchCatalogue(_ url: URL) async throws -> SourceCatalogue {
        let file = try await services.downloader.download(url, limit: ArtifactDownloader.catalogueLimit)
        return try await Task.detached {
            defer { try? FileManager.default.removeItem(at: file) }
            // Sources the user adds are third parties: nothing vouches for
            // them, so nothing they list is treated as verified.
            return try SourceCatalogue.decode(Data(contentsOf: file), trust: .unverified)
        }.value
    }

    /// Downloads a version of an app from a source and adds it to Harbor.
    /// Returns at once; `cancelDownload` stops it.
    func startAdding(_ version: SourceCatalogue.Version, of app: SourceCatalogue.App, from source: SavedSource) {
        guard download == nil, !isBusy else { return }
        download = Task {
            await self.add(version, of: app, from: source)
            self.download = nil
        }
    }

    func cancelDownload() {
        guard canCancelDownload else { return }
        download?.cancel()
    }

    private func add(_ version: SourceCatalogue.Version, of app: SourceCatalogue.App, from source: SavedSource) async {
        await perform("Downloading \(app.name)") {
            let guest = try await self.fetchAndInstall(version, name: app.name, replacing: nil)
            // Some sources list an app under one identifier and serve it
            // under another. Where that happens, which listing is this app's
            // can't be said, and it is not recorded.
            try self.recordOrigin(
                guest.bundleIdentifier == app.bundleIdentifier
                    ? AppOrigin(
                        sourceURL: source.url, listingName: app.name, version: version.version,
                        sha256: version.sha256, addedAt: Date())
                    : nil,
                of: guest)
        }
    }

    /// Downloads `version`, checks it against what the source published,
    /// and puts it in Harbor. It can be cancelled until the check passes.
    ///
    /// With `replacing`, as for an update, the download must be that app;
    /// it replaces the code and keeps the app's data.
    private func fetchAndInstall(
        _ version: SourceCatalogue.Version,
        name: String,
        replacing guest: GuestApp?
    ) async throws -> GuestApp {
        activity = "Downloading \(name)"
        canCancelDownload = true
        defer { canCancelDownload = false }

        let file = try await services.downloader.download(
            version.downloadURL, limit: ArtifactDownloader.appLimit
        ) { [weak self] received, expected in
            Task { @MainActor in
                self?.showDownload(of: name, received: received, expected: expected ?? version.size)
            }
        }
        defer { try? FileManager.default.removeItem(at: file) }

        activity = "Checking \(name)"
        let expectation = version.expectation
        _ = try await Task.detached {
            try ArtifactVerifier.verify(fileAt: file, against: expectation, policy: .allowUnverified)
        }.value
        try Task.checkCancellation()
        canCancelDownload = false

        if let guest {
            // Its code is about to be replaced under it.
            for session in sessions.running where session.guest.folderName == guest.folderName {
                sessions.close(session.id)
            }
        }
        return try await installGuest(fromIPAAt: file, expectedBundleIdentifier: guest?.bundleIdentifier)
    }

    private func showDownload(of name: String, received: Int64, expected: Int64?) {
        // Reports can arrive after the download has moved on.
        guard isDownloading, activity?.hasPrefix("Downloading \(name)") == true else { return }
        let done = received.formatted(.byteCount(style: .file))
        if let expected, expected >= received {
            activity = "Downloading \(name) · \(done) of \(expected.formatted(.byteCount(style: .file)))"
        } else {
            activity = "Downloading \(name) · \(done)"
        }
    }

    /// The way guests run unless asked otherwise.
    var defaultLaunchMode: LaunchMode {
        GuestSessions.isAvailable ? .beside : .wholeApp
    }

    /// The apps the user chose to always open full screen, by folder.
    ///
    /// Beside Harbor an app runs in an app extension, which iOS gives
    /// neither Picture in Picture nor a card of its own in the app switcher.
    /// Full screen, Harbor's own process becomes the app, which then gets
    /// both, as an app opened from LiveContainer does. Harbor's interface is
    /// gone until the app is closed, and comes back about 30 seconds after
    /// the app is left idle (`GuestFixes/HandBack.m`).
    ///
    /// Every app opens full screen unless switched off; this keeps the ones
    /// that were. (Until 20 November 2026 it was off unless switched on, and
    /// kept those instead, under "HarborFullScreenApps".)
    private(set) var besideHarborApps: Set<String> = {
        UserDefaults.standard.removeObject(forKey: "HarborFullScreenApps")
        return Set(UserDefaults.standard.stringArray(forKey: AppModel.besideHarborAppsKey) ?? [])
    }()
    private static let besideHarborAppsKey = "HarborBesideHarborApps"

    func opensFullScreen(_ guest: GuestApp) -> Bool {
        !besideHarborApps.contains(guest.folderName)
    }

    func setOpensFullScreen(_ guest: GuestApp, _ wanted: Bool) {
        if wanted {
            besideHarborApps.remove(guest.folderName)
        } else {
            besideHarborApps.insert(guest.folderName)
        }
        UserDefaults.standard.set(besideHarborApps.sorted(), forKey: Self.besideHarborAppsKey)
    }

    /// How this app runs unless asked otherwise: from the Library, its Home
    /// Screen icon and Harbor's quick actions alike.
    func launchMode(for guest: GuestApp) -> LaunchMode {
        opensFullScreen(guest) ? .wholeApp : defaultLaunchMode
    }

    /// - Parameter fromHomeScreen: the user asked for this app directly,
    ///   from its Home Screen icon or Harbor's: it is opened as an app of
    ///   its own, without the way back to Harbor on screen.
    func launch(_ guest: GuestApp, mode: LaunchMode? = nil, container: String? = nil, fromHomeScreen: Bool = false) async {
        let mode = mode ?? launchMode(for: guest)
        // Already open beside Harbor: just bring it back.
        if mode == .beside, sessions.isRunning(guest) {
            try? sessions.open(guest, container: container, fromHomeScreen: fromHomeScreen)
            return
        }
        // Opening an app is not work that has to wait for Harbor's other
        // work, such as connecting, to finish. Signing it is.
        do {
            if hasSigningIdentity {
                if try verdict(on: guest) != .accepted {
                    var signed = false
                    await perform("Signing \(guest.name)") {
                        try await self.sign(guest)
                        signed = true
                    }
                    guard signed else { return }
                }
            } else if Self.signedGuestsRequired {
                throw GuestError.certificateRequired
            }
            try services.guests.prepareForLaunch(guest)

            switch mode {
            case .beside:
                try sessions.open(guest, container: container, icon: icon(for: guest), fromHomeScreen: fromHomeScreen)
            case .wholeApp:
                // One process for the app's data: not its own picture beside
                // Harbor as well.
                for session in sessions.running where session.guest.folderName == guest.folderName {
                    sessions.close(session.id)
                }
                try EngineBridge.launch(folderName: guest.folderName, container: container)
            }
        } catch {
            problem = Problem(error)
        }
    }

    // MARK: Links and Home Screen shortcuts

    /// Notes a link that is about to be acted on, as soon as it is known:
    /// at launch, before Harbor's interface is first drawn. A link that
    /// opens a guest covers Harbor's interface until the guest is on screen,
    /// so that the user goes from the Home Screen straight to the app.
    func expect(_ url: URL) {
        if case .launchApp(let bundleIdentifier, _) = try? DeepLinkRouter(scheme: Self.scheme).route(url) {
            openingFromLink = bundleIdentifier
        }
    }

    /// Acts on a link sent to Harbor, such as a Home Screen shortcut's.
    func open(_ url: URL) async {
        guard hasLoaded else {
            pendingLink = url
            return
        }
        defer { openingFromLink = nil }
        switch try? DeepLinkRouter(scheme: Self.scheme).route(url) {
        case .launchApp(let bundleIdentifier, let container):
            guard let guest = guests.first(where: { $0.bundleIdentifier == bundleIdentifier }) else {
                problem = Problem(
                    title: "App not found",
                    detail: "This icon opens an app that's no longer in Harbor. Add the app again or delete the icon.")
                return
            }
            await launch(guest, container: container, fromHomeScreen: true)
        case .showHarbor:
            sessions.showHarbor()
        case .refreshAll(let callback):
            await renewWhatIsDue(callback: callback, automatic: true)
        case .addSource(let address):
            // Asked about first: a source decides what can be downloaded.
            linkedSource = address
        case .installApp, .enableJIT:
            problem = Problem(title: "Link not supported", detail: "Harbor can't open this kind of link yet.")
        case nil:
            problem = Problem(title: "Link not recognised", detail: "Harbor couldn't open this link.")
        }
    }

    /// Acts on a quick action chosen on Harbor's Home Screen icon.
    /// - Returns: whether it was one of Harbor's.
    @discardableResult
    func handle(_ item: UIApplicationShortcutItem) -> Bool {
        guard let url = QuickActions.link(of: item) else { return false }
        expect(url)
        Task { await open(url) }
        return true
    }

    /// The scheme of links to Harbor: the first one in its Info.plist, which
    /// is also the one the container engine answers to.
    static let scheme: String = {
        let types = Bundle.main.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]]
        return (types?.first?["CFBundleURLSchemes"] as? [String])?.first ?? "harbor"
    }()

    /// Offers a Home Screen icon for a guest: a bookmark with the app's own
    /// name and icon that opens it inside Harbor.
    func offerShortcut(for guest: GuestApp) async {
        await perform("Preparing icon") {
            let shortcut = HomeScreenShortcut(
                app: guest,
                hostScheme: Self.scheme,
                hostBundleIdentifier: Bundle.main.bundleIdentifier ?? "harbor"
            )
            let profile = try shortcut.profile(icon: self.icon(for: guest).map { GuestIcon.shortcutPNG(from: $0) })
            // iOS only installs a profile that Safari downloads from a web
            // address, so the profile is served from this iPhone to itself.
            let server = LoopbackFileServer(
                body: profile, contentType: "application/x-apple-aspen-config", fileName: "\(guest.name).mobileconfig")
            self.shortcutOffer = ShortcutOffer(name: guest.name, address: try await server.start(), server: server)
        }
    }

    func icon(for guest: GuestApp) -> UIImage? {
        if let known = icons[guest.folderName] {
            return known
        }
        let image = GuestIcon.image(inBundleAt: services.guests.bundleURL(of: guest))
        icons[guest.folderName] = image
        return image
    }

    func removeGuest(_ guest: GuestApp) {
        for session in sessions.running where session.guest.folderName == guest.folderName {
            sessions.close(session.id)
        }
        icons[guest.folderName] = nil
        // Forget its setting: back to the default.
        setOpensFullScreen(guest, true)
        do {
            try services.guests.remove(guest)
            guests = try services.guests.apps()
            try recordOrigin(nil, of: guest)
            QuickActions.keep(guests, scheme: Self.scheme)
        } catch {
            problem = Problem(error)
        }
    }

    // MARK: Updates

    /// Where each app in Harbor came from, by bundle identifier.
    private(set) var origins: [String: AppOrigin] = [:]
    /// Newer versions offered by the sources the apps came from.
    private(set) var updates: [AppUpdate] = []
    /// Apps whose source has replaced the file of the version installed.
    private(set) var changedFiles: [ChangedFile] = []
    private(set) var isCheckingForUpdates = false
    private(set) var lastUpdateCheck: Date?
    /// Sources that couldn't be read at the last check, by name. Apps from
    /// them may have updates that aren't shown.
    private(set) var unreadSources: [String] = []

    /// Whether Harbor looks for updates by itself when it comes to the
    /// front. Looking reads the sources, as browsing them does; it never
    /// installs anything.
    var checksForUpdates = UserDefaults.standard.object(forKey: AppModel.checksForUpdatesKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(checksForUpdates, forKey: Self.checksForUpdatesKey)
            BackgroundWork.schedule(for: self)
        }
    }
    private static let checksForUpdatesKey = "HarborChecksForUpdates"
    /// How long a check stays fresh before coming to the front looks again.
    private static let updateCheckInterval: TimeInterval = 6 * 3600

    func update(for guest: GuestApp) -> AppUpdate? {
        updates.first { $0.guest.folderName == guest.folderName }
    }

    /// Where `guest` came from, for the Library to say.
    func origin(of guest: GuestApp) -> SavedSource? {
        guard let origin = origins[guest.bundleIdentifier] else { return nil }
        return sources.first { $0.id == origin.sourceID }
    }

    /// A check iOS gave Harbor time for. Posts a notification for updates
    /// that haven't been mentioned before; installs nothing.
    func checkForUpdatesInBackground() async {
        guard checksForUpdates else { return }
        await checkForUpdates()
        let mentioned = Set(UserDefaults.standard.stringArray(forKey: Self.mentionedUpdatesKey) ?? [])
        let new = updates.filter { !mentioned.contains(Self.mentionKey($0)) }
        guard !new.isEmpty else { return }
        UserDefaults.standard.set(
            Array(mentioned.union(new.map(Self.mentionKey))).suffix(200), forKey: Self.mentionedUpdatesKey)
        let names = new.map(\.guest.name).formatted(.list(type: .and))
        Notices.post(
            title: new.count == 1 ? "Update Available" : "Updates Available",
            body: "\(names) \(new.count == 1 ? "has" : "have") a newer version. Open Harbor to update.",
            identifier: "harbor.updates")
    }
    private static let mentionedUpdatesKey = "HarborMentionedUpdates"
    private static func mentionKey(_ update: AppUpdate) -> String {
        "\(update.guest.bundleIdentifier)@\(update.version.version)"
    }

    func checkForUpdatesIfDue() async {
        guard checksForUpdates, hasLoaded else { return }
        if let lastUpdateCheck, Date().timeIntervalSince(lastUpdateCheck) < Self.updateCheckInterval { return }
        await checkForUpdates()
    }

    /// Reads the sources the apps came from again and works out which apps
    /// have newer versions. It installs nothing.
    func checkForUpdates() async {
        guard hasLoaded, !isCheckingForUpdates else { return }
        guard !guests.isEmpty, !sources.isEmpty else {
            updates = []
            changedFiles = []
            unreadSources = []
            lastUpdateCheck = Date()
            return
        }
        isCheckingForUpdates = true
        defer { isCheckingForUpdates = false }

        // Only the sources apps came from, unless an app has no recorded
        // source: then any source might be its own.
        let recorded = Set(guests.compactMap { origin(of: $0)?.id })
        let needsAll = guests.contains { origin(of: $0) == nil }
        let wanted = needsAll ? sources : sources.filter { recorded.contains($0.id) }

        var read: [ReadSource] = []
        var unread: [String] = []
        // Read side by side; each waits on the network, not on the others.
        let reads = wanted.map { source in
            Task { @MainActor in
                (source: source, catalogue: try? await self.catalogue(of: source, reload: true))
            }
        }
        for task in reads {
            let result = await task.value
            if let catalogue = result.catalogue {
                read.append(ReadSource(source: result.source, catalogue: catalogue))
            } else {
                unread.append(result.source.name)
            }
        }

        updates = UpdateFinder.updates(
            for: guests,
            origins: origins,
            sources: read,
            everySourceRead: unread.isEmpty,
            systemVersion: UIDevice.current.systemVersion
        ).sorted { $0.guest.name.localizedStandardCompare($1.guest.name) == .orderedAscending }
        changedFiles = UpdateFinder.changedFiles(for: guests, origins: origins, sources: read)
        unreadSources = unread.sorted()
        lastUpdateCheck = Date()
    }

    /// Downloads and puts in place `chosen`, one after another. Returns at
    /// once; `cancelDownload` stops it while a download is running, and the
    /// updates already done stay done. One that fails doesn't stop the rest.
    func startUpdating(_ chosen: [AppUpdate]) {
        guard download == nil, !isBusy, !chosen.isEmpty else { return }
        download = Task {
            await self.apply(chosen)
            self.download = nil
        }
    }

    private func apply(_ chosen: [AppUpdate]) async {
        var failures: [(name: String, error: any Error)] = []
        await perform("Updating") {
            for (index, update) in chosen.enumerated() {
                try Task.checkCancellation()
                do {
                    // Recording it withdraws the offer.
                    let guest = try await self.fetchAndInstall(
                        update.version,
                        name: chosen.count == 1 ? update.guest.name : "\(update.guest.name) (\(index + 1) of \(chosen.count))",
                        replacing: update.guest)
                    try self.recordOrigin(update.origin(addedAt: Date()), of: guest)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Its offer stays, to try again.
                    failures.append((update.guest.name, error))
                }
            }
        }
        guard let first = failures.first else { return }
        if failures.count == 1 {
            let reason = Problem(first.error)
            problem = Problem(title: "\(first.name) wasn't updated", detail: "\(reason.title). \(reason.detail)")
        } else {
            let names = failures.map(\.name).formatted(.list(type: .and))
            problem = Problem(
                title: "\(failures.count) apps weren't updated",
                detail: "\(names) kept the version they had. \(Problem(first.error).detail)")
        }
    }

    /// Records where `guest` came from, or with `nil` forgets it. Any update
    /// offered for it is withdrawn: what it is has changed.
    private func recordOrigin(_ origin: AppOrigin?, of guest: GuestApp) throws {
        origins = try services.origins.set(origin, for: guest.bundleIdentifier)
        updates.removeAll { $0.guest.folderName == guest.folderName }
        changedFiles.removeAll { $0.guest.folderName == guest.folderName }
    }

    // MARK: Storage

    /// The last measurement, or `nil` before the first.
    private(set) var storage: StorageReport?
    private(set) var isMeasuringStorage = false
    /// How much the last clean-up gave back, until the Storage screen closes.
    private(set) var storageFreed: Int64?

    /// What the user can ask Harbor to clean up.
    enum CleanUp {
        /// Harbor's temporary folder.
        case temporaryFiles
        /// The caches of every app that is not open, and Harbor's own.
        case caches
        /// One app's caches.
        case cachesOf(GuestApp)
        /// Data containers no app uses any more.
        case unusedData
    }

    func measureStorage() async {
        guard !isMeasuringStorage else { return }
        isMeasuringStorage = true
        defer { isMeasuringStorage = false }
        let inventory = services.storage
        let measuring = Task.detached(priority: .utility) { try inventory.measure() }
        do {
            storage = try await withTaskCancellationHandler {
                try await measuring.value
            } onCancel: {
                measuring.cancel()
            }
        } catch is CancellationError {
            // The screen closed before it finished.
        } catch {
            problem = Problem(error)
        }
    }

    /// The data containers of apps that are open beside Harbor. Their
    /// caches are in use, so they are left alone.
    var containersInUse: Set<String> {
        Set(sessions.running.map(\.id))
    }

    func cleanUp(_ what: CleanUp) async {
        let before = storage?.total
        let library = services.guests
        let temporary = FileManager.default.temporaryDirectory
        let harborCaches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        let inUse = containersInUse
        let report = storage
        await perform("Cleaning up") {
            try await Task.detached(priority: .userInitiated) {
                switch what {
                case .temporaryFiles:
                    try FolderContents.remove(in: temporary)
                case .caches:
                    for usage in report?.apps ?? [] {
                        for container in usage.containers where !inUse.contains(container) {
                            try library.clearCaches(inContainer: container)
                        }
                    }
                    if let harborCaches {
                        try FolderContents.remove(in: harborCaches)
                    }
                case .cachesOf(let app):
                    for container in library.containerFolders(of: app) where !inUse.contains(container) {
                        try library.clearCaches(inContainer: container)
                    }
                case .unusedData:
                    // Asked again now: an app may have been added since.
                    try library.removeContainers(library.unusedContainers())
                }
            }.value
        }
        await measureStorage()
        if let before, let after = storage?.total {
            storageFreed = max(0, before - after)
        }
    }

    func forgetStorageFreed() {
        storageFreed = nil
    }

    /// Removes what earlier runs of Harbor left in its temporary folder
    /// when they were stopped part way through a download or an install.
    private func sweepLeftovers() {
        let temporary = FileManager.default.temporaryDirectory
        let launched = launched
        Task.detached(priority: .background) {
            try? FolderContents.remove(in: temporary, prefixes: FolderContents.leftoverPrefixes, changedBefore: launched)
        }
    }

    /// Imports the signing identity from a `.p12` file and signs every guest
    /// with it.
    func importIdentity(from url: URL, password: String) async {
        await perform("Importing certificate") {
            let file = try Self.readSecurityScoped(url)
            let identity = try self.services.identities.importPKCS12(
                file,
                password: Redacted(password),
                acceptedCertificates: Self.certificatesThisInstallAccepts()
            )
            self.signingIdentity = IdentitySummary(identity.certificate)
            EngineBridge.setGuestsAreSigned(true)

            for guest in self.guests {
                self.activity = "Signing \(guest.name)"
                try await self.sign(guest)
            }
        }
    }

    private func sign(_ guest: GuestApp) async throws {
        guard let identity = try services.identities.load() else {
            throw GuestError.certificateRequired
        }
        let bundle = services.guests.bundleURL(of: guest)
        let signer = services.guestSigner
        let host = Bundle.main.bundleIdentifier ?? ""
        _ = try await Task.detached {
            try signer.sign(bundleAt: bundle, identity: identity, hostBundleIdentifier: host)
        }.value

        switch try verdict(on: guest) {
        case .accepted:
            return
        case .unsigned:
            throw GuestError.signatureRejected(reason: "The app has no signature after signing.")
        case .rejected(let stage, let code, let reason):
            throw GuestError.signatureRejected(reason: "\(reason) (\(stage.rawValue), error \(code))")
        }
    }

    /// Whether iOS would let this process load the guest's executable.
    private func verdict(on guest: GuestApp) throws -> LibraryValidation.Verdict {
        #if targetEnvironment(simulator)
        // The simulator does not check whose signature it is.
        return .accepted
        #else
        let executable = services.guests.bundleURL(of: guest).appendingPathComponent(guest.executableName)
        return try LibraryValidation.check(executableAt: executable)
        #endif
    }

    /// The certificates in the provisioning profile this copy of Harbor was
    /// installed with: the only ones iOS will accept on a guest. `nil` when
    /// there is no profile to read, as on the simulator.
    private static func certificatesThisInstallAccepts() -> [X509Certificate]? {
        guard let certificates = installedProfile()?.certificates, !certificates.isEmpty else { return nil }
        return certificates
    }

    /// The provisioning profile this copy of Harbor was installed with.
    private static func installedProfile() -> ProvisioningProfile? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") else { return nil }
        return try? ProvisioningProfile(fileURL: url)
    }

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
                try await self.renewHost(account: try await self.currentAccount(), previous: before)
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
        let background = UIApplication.shared.beginBackgroundTask(withName: "Renew Harbor")
        defer { UIApplication.shared.endBackgroundTask(background) }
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
            UserDefaults.standard.set(now, forKey: Self.lastAutomaticKey)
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
        UserDefaults.standard.set(failure, forKey: Self.lastFailureKey)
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
        let account = try await currentAccount()
        var renewed: [String] = []
        for item in plan.due {
            if item.isHost {
                try await renewHost(account: account, previous: item.expiry)
            } else if let app = installed.first(where: { $0.id == item.bundleIdentifier }) {
                let refreshed = try await services.pipeline.refresh(
                    app, account: account, deviceType: services.deviceType)
                guard refreshed.expiry > app.expiry else { throw RenewalError.notExtended(app.name) }
                try await services.library.save(refreshed)
            }
            renewed.append(item.name)
        }
        apps = try await services.library.all()
        return RenewalSummary(renewed: renewed, harborExpiry: harborExpiry)
    }

    /// Runs `work` again after problems that tend to pass by themselves:
    /// the VPN still connecting, the device or a server not answering.
    private func withRetries<T>(_ work: () async throws -> T) async throws -> T {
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

    private static func isPassing(_ error: any Error) -> Bool {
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
        UserDefaults.standard.set(renewed.expiry, forKey: Self.renewedUntilKey)
        UserDefaults.standard.set(profile.uuid.uuidString, forKey: Self.renewedProfileKey)
        harborExpiry = renewed.expiry
        if expiryReminders {
            _ = try? await ExpiryReminder.schedule(for: renewed.expiry)
        }
    }

    /// Stands for Harbor among the installed apps when planning a renewal.
    private static let hostKey = "harbor.host"
    private static let renewedUntilKey = "HarborRenewedUntil"
    private static let renewedProfileKey = "HarborRenewedProfile"

    /// When this copy of Harbor stops opening: the profile it was installed
    /// with, unless this same install has been renewed since.
    private static func currentHarborExpiry() -> Date? {
        guard let profile = installedProfile() else { return nil }
        let defaults = UserDefaults.standard
        if defaults.string(forKey: renewedProfileKey) == profile.uuid.uuidString,
           let renewed = defaults.object(forKey: renewedUntilKey) as? Date,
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
        UserDefaults.standard.set(wanted, forKey: Self.expiryRemindersKey)
    }

    /// From iOS 26 the engine cannot load unsigned code even with a debugger
    /// attached, so a certificate is the only way.
    static var signedGuestsRequired: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        if #available(iOS 26, *) { return true }
        return false
        #endif
    }

    /// What the refresh planner says about the installed apps right now.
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

    func plan(now: Date = Date()) -> RefreshPlan {
        RefreshPlanner().plan(apps: apps.map(\.signedApp), now: now)
    }

    /// Harbor itself occupies one of the three slots.
    private var activeAppIdentifiers: Set<String> {
        Set(apps.map(\.id)).union([Bundle.main.bundleIdentifier ?? "harbor"])
    }

    private func currentAccount() async throws -> SignedInAccount {
        guard let account = try await services.account.restore() else {
            throw AccountError.signInRequired
        }
        return account
    }

    // MARK: Helpers

    /// Runs `work` with `description` in the progress banner. Only one runs
    /// at a time; the interface is disabled meanwhile, so a request that
    /// arrives anyway came from a link or an icon, and is told why nothing
    /// happened unless `quietIfBusy`.
    private func perform(_ description: String, quietIfBusy: Bool = false, _ work: () async throws -> Void) async {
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

    private static func describe(_ step: InstallPipeline.Step) -> String {
        switch step {
        case .unpack: "Unpacking"
        case .registerDevice: "Registering iPhone"
        case .certificate: "Preparing certificate"
        case .profiles: "Getting profiles"
        case .sign: "Signing"
        case .install: "Installing"
        }
    }

    private static func readSecurityScoped(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try Data(contentsOf: url)
    }

    /// Copies a picked file into Harbor's own space, so work on it does not
    /// depend on access to the original.
    private static func copySecurityScoped(_ url: URL) throws -> URL {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("harbor-import-\(UUID().uuidString).ipa")
        try FileManager.default.copyItem(at: url, to: destination)
        return destination
    }
}
