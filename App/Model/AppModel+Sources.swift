import Foundation
import HarborCore
import HarborPlatform
import UIKit

extension AppModel {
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

    func add(_ version: SourceCatalogue.Version, of app: SourceCatalogue.App, from source: SavedSource) async {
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

    // MARK: Updates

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
        // Oldest first, so the newest 200 are the ones kept.
        let mentioned = UserDefaults.standard.stringArray(forKey: Key.mentionedUpdates) ?? []
        let new = updates.filter { !mentioned.contains(Self.mentionKey($0)) }
        guard !new.isEmpty else { return }
        UserDefaults.standard.set(
            Array((mentioned + new.map(Self.mentionKey)).suffix(200)), forKey: Key.mentionedUpdates)
        let names = new.map(\.guest.name).formatted(.list(type: .and))
        Notices.post(
            title: new.count == 1 ? "Update Available" : "Updates Available",
            body: "\(names) \(new.count == 1 ? "has" : "have") a newer version. Open Harbor to update.",
            identifier: "harbor.updates")
    }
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
    func recordOrigin(_ origin: AppOrigin?, of guest: GuestApp) throws {
        origins = try services.origins.set(origin, for: guest.bundleIdentifier)
        updates.removeAll { $0.guest.folderName == guest.folderName }
        changedFiles.removeAll { $0.guest.folderName == guest.folderName }
    }
}
