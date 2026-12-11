import Foundation
import HarborCore
import HarborSigning
import SideSign

extension AppModel {
    // MARK: Apps

    func install(ipaAt url: URL) async {
        await perform("Installing") {
            let local = try Self.copySecurityScoped(url)
            defer { try? FileManager.default.removeItem(at: local) }

            // The VPN may have come on since Harbor last tried to connect.
            // Only connecting is retried: an install that got further
            // should not be started twice.
            try await self.withRetries { try await self.connectIfNeeded() }
            let installed = try await self.withAccount { account in
                try await self.services.pipeline.install(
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
            }
            try await self.services.library.save(installed)
            self.apps = try await self.services.library.all()
        }
    }

    func refresh(_ app: InstalledApp) async {
        await perform("Renewing \(app.name)") {
            try await self.withRetries {
                try await self.connectIfNeeded()
                try await self.withAccount { try await self.renewInstalled(app, account: $0) }
            }
            self.apps = try await self.services.library.all()
        }
    }

    /// New profiles for an app on the Home Screen, checked and saved.
    func renewInstalled(_ app: InstalledApp, account: SignedInAccount) async throws {
        let refreshed = try await services.pipeline.refresh(app, account: account, deviceType: services.deviceType)
        // Apple can hand back the profiles it already issued.
        guard refreshed.expiry > app.expiry else { throw RenewalError.notExtended(app.name) }
        try await services.library.save(refreshed)
    }

    /// Harbor itself occupies one of the three slots.
    private var activeAppIdentifiers: Set<String> {
        Set(apps.map(\.id)).union([Bundle.main.bundleIdentifier ?? "harbor"])
    }
}
