import Foundation
import HarborCore
import HarborPlatform
import HarborSigning
import SideSign
import UIKit

extension AppModel {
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
    func installGuest(fromIPAAt local: URL, expectedBundleIdentifier: String? = nil) async throws -> GuestApp {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("harbor-guest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        activity = "Adding to Harbor"
        let library = services.guests
        let unpacked = try await Task.detached { try IPA.unpack(local, into: work) }.value
        // A copy of this app open beside Harbor would have its code replaced
        // under it.
        if let identifier = Bundle(url: unpacked)?.bundleIdentifier {
            for open in guests where open.bundleIdentifier == identifier {
                sessions.close(open)
            }
        }
        let guest = try await Task.detached {
            try library.install(appBundleAt: unpacked, expectedBundleIdentifier: expectedBundleIdentifier)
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

    /// The way guests run unless asked otherwise.
    var defaultLaunchMode: LaunchMode {
        GuestSessions.isAvailable ? .beside : .wholeApp
    }

    /// Whether this app takes over the screen, as Harbor's own process,
    /// rather than running beside Harbor. Apps do unless set otherwise.
    func opensFullScreen(_ guest: GuestApp) -> Bool {
        !besideHarborApps.contains(guest.folderName)
    }

    func setOpensFullScreen(_ guest: GuestApp, _ wanted: Bool) {
        if wanted {
            besideHarborApps.remove(guest.folderName)
        } else {
            besideHarborApps.insert(guest.folderName)
        }
        UserDefaults.standard.set(besideHarborApps.sorted(), forKey: Key.besideHarborApps)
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
                sessions.close(guest)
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
            // Only one of its own: a link can't hand an app another's data.
            if let container, !services.guests.containerFolders(of: guest).contains(container) {
                problem = Problem(title: "App not found", detail: "This icon opens data that's no longer in Harbor.")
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

    func removeGuest(_ guest: GuestApp) async {
        sessions.close(guest)
        icons[guest.folderName] = nil
        // Forget its setting: back to the default.
        setOpensFullScreen(guest, true)
        let library = services.guests
        await perform("Removing \(guest.name)") {
            // An app's data can be many files: not deleted on the main thread.
            try await Task.detached(priority: .userInitiated) { try library.remove(guest) }.value
            self.guests = try library.apps()
            try self.recordOrigin(nil, of: guest)
            QuickActions.keep(self.guests, scheme: Self.scheme)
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

    func sign(_ guest: GuestApp) async throws {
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
    static func certificatesThisInstallAccepts() -> [X509Certificate]? {
        guard let certificates = installedProfile()?.certificates, !certificates.isEmpty else { return nil }
        return certificates
    }

    /// The provisioning profile this copy of Harbor was installed with.
    static func installedProfile() -> ProvisioningProfile? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") else { return nil }
        return try? ProvisioningProfile(fileURL: url)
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
}
