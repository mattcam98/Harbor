import Foundation
import HarborCore

extension AppModel {
    // MARK: Storage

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
    func sweepLeftovers() {
        let temporary = FileManager.default.temporaryDirectory
        let launched = launched
        Task.detached(priority: .background) {
            try? FolderContents.remove(in: temporary, prefixes: FolderContents.leftoverPrefixes, changedBefore: launched)
        }
    }
}
