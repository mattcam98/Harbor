import Foundation

/// A newer version of an app in Harbor, offered by the source it came from.
public struct AppUpdate: Equatable, Sendable, Identifiable {
    /// How Harbor knows this source is where the app came from.
    public enum Match: Equatable, Sendable {
        /// The app was added from this source's listing, and Harbor recorded it.
        case recorded
        /// Nothing was recorded (the app was added before Harbor kept
        /// origins), but this is the only saved source that lists its bundle
        /// identifier. Updating records it.
        case onlySourceListingIt
    }

    public var guest: GuestApp
    public var source: SavedSource
    public var listing: SourceCatalogue.App
    public var version: SourceCatalogue.Version
    public var match: Match
    /// The copy in Harbor was checked against a digest and this one has
    /// none, so the update is less assured than what it replaces.
    public var losesChecksum: Bool
    /// The source now lists the installed version with a different digest
    /// from the one it was checked against: the file was replaced since.
    public var sourceChangedInstalledFile: Bool

    public var id: String { guest.folderName }
    public var isVerifiable: Bool { version.sha256 != nil }

    public init(
        guest: GuestApp,
        source: SavedSource,
        listing: SourceCatalogue.App,
        version: SourceCatalogue.Version,
        match: Match,
        losesChecksum: Bool,
        sourceChangedInstalledFile: Bool = false
    ) {
        self.guest = guest
        self.source = source
        self.listing = listing
        self.version = version
        self.match = match
        self.losesChecksum = losesChecksum
        self.sourceChangedInstalledFile = sourceChangedInstalledFile
    }

    /// What to record once this update is in place.
    public func origin(addedAt date: Date) -> AppOrigin {
        AppOrigin(
            sourceURL: source.url, listingName: listing.name, version: version.version,
            sha256: version.sha256, addedAt: date)
    }
}

/// A source as read for an update check.
public struct ReadSource: Sendable {
    public var source: SavedSource
    public var catalogue: SourceCatalogue

    public init(source: SavedSource, catalogue: SourceCatalogue) {
        self.source = source
        self.catalogue = catalogue
    }
}

/// Decides which apps in Harbor have updates. It reads nothing itself.
///
/// The rules, each a principle Harbor holds elsewhere too:
///
/// - **Only from where it came from.** An app's recorded source is the only
///   one asked. With no record, a source is used only when it is the one
///   saved source listing that bundle identifier; with two, which is the
///   app's own can't be known, and none is. Nor is one when a saved source
///   couldn't be read (`everySourceRead` false): it might have been the
///   second.
/// - **Only forwards.** The offer is the newest version this iPhone can run
///   (by the source's `minOSVersion`), and only if it is newer than the
///   installed copy. When the two versions can't be compared by number,
///   it is offered only if the source lists the installed version as an
///   older one. A downgrade is never offered as an update.
/// - **Assurance is shown, not assumed.** Whether the update has a digest,
///   and whether that is less than the installed copy had, travels with the
///   offer, so the confirmation can say so.
public enum UpdateFinder {
    public static func updates(
        for guests: [GuestApp],
        origins: [String: AppOrigin],
        sources: [ReadSource],
        everySourceRead: Bool = true,
        systemVersion: String
    ) -> [AppUpdate] {
        guests.compactMap { guest in
            guard let update = update(
                for: guest, origin: origins[guest.bundleIdentifier], sources: sources, systemVersion: systemVersion)
            else {
                return nil
            }
            return update.match == .onlySourceListingIt && !everySourceRead ? nil : update
        }
    }

    static func update(
        for guest: GuestApp,
        origin: AppOrigin?,
        sources: [ReadSource],
        systemVersion: String
    ) -> AppUpdate? {
        guard let (read, listing, match) = listing(for: guest, origin: origin, sources: sources),
              let offer = newestRunnable(listing.versions, systemVersion: systemVersion),
              isUpdate(offer, over: guest.version, in: listing.versions)
        else {
            return nil
        }
        // Already installed from this listing. A source may write the
        // version differently from the app itself ("2.5.1" for 2.5, or
        // "454.0.0 (123)"), and that is not a newer one.
        if match == .recorded, origin?.version == offer.version {
            return nil
        }
        return AppUpdate(
            guest: guest,
            source: read.source,
            listing: listing,
            version: offer,
            match: match,
            losesChecksum: origin?.sha256 != nil && offer.sha256 == nil,
            sourceChangedInstalledFile: match == .recorded && origin.map { changed($0, in: listing) } == true
        )
    }

    /// Apps whose source now lists the very version that is installed with
    /// a different digest, or none, from the one it was checked against.
    ///
    /// Trust on first use, as for the anisette library: the first digest
    /// seen is the one held to. A source may have rebuilt the file for a
    /// good reason, but nothing says so, and Harbor says what it sees.
    public static func changedFiles(
        for guests: [GuestApp],
        origins: [String: AppOrigin],
        sources: [ReadSource]
    ) -> [ChangedFile] {
        guests.compactMap { guest in
            guard let origin = origins[guest.bundleIdentifier], origin.sha256 != nil,
                  let (read, listing, match) = listing(for: guest, origin: origin, sources: sources),
                  match == .recorded, changed(origin, in: listing)
            else {
                return nil
            }
            return ChangedFile(guest: guest, source: read.source, version: origin.version)
        }
    }

    private static func changed(_ origin: AppOrigin, in listing: SourceCatalogue.App) -> Bool {
        guard let recorded = origin.sha256,
              let listed = listing.versions.first(where: { $0.version == origin.version })
        else {
            return false
        }
        return listed.sha256 != recorded
    }

    private static func listing(
        for guest: GuestApp,
        origin: AppOrigin?,
        sources: [ReadSource]
    ) -> (ReadSource, SourceCatalogue.App, AppUpdate.Match)? {
        if let origin, let read = sources.first(where: { $0.source.id == origin.sourceID }) {
            let sameApp = read.catalogue.apps.filter { $0.bundleIdentifier == guest.bundleIdentifier }
            // The listing it was added from; if the source renamed it, the
            // one listing left with that bundle identifier.
            if let named = sameApp.first(where: { $0.name == origin.listingName }) {
                return (read, named, .recorded)
            }
            return sameApp.count == 1 ? (read, sameApp[0], .recorded) : nil
        }

        // Nothing recorded, or its source was removed: only an unambiguous
        // match will do, one source with one listing.
        var found: [(ReadSource, SourceCatalogue.App)] = []
        for read in sources {
            for app in read.catalogue.apps where app.bundleIdentifier == guest.bundleIdentifier {
                found.append((read, app))
            }
        }
        guard found.count == 1 else { return nil }
        return (found[0].0, found[0].1, .onlySourceListingIt)
    }

    /// Sources list versions newest first; the first this system can run.
    static func newestRunnable(_ versions: [SourceCatalogue.Version], systemVersion: String) -> SourceCatalogue.Version? {
        versions.first { version in
            guard let minimum = version.minOSVersion, !minimum.isEmpty else { return true }
            // A minimum that can't be read doesn't stop the offer; iOS
            // itself refuses an app it can't run.
            return VersionOrder.compare(minimum, systemVersion) != .orderedDescending
        }
    }

    static func isUpdate(_ offer: SourceCatalogue.Version, over installed: String, in versions: [SourceCatalogue.Version]) -> Bool {
        guard !offer.version.isEmpty, offer.version != installed else { return false }
        if let newer = VersionOrder.isNewer(offer.version, than: installed) {
            return newer
        }
        // Not comparable by number: trust the source's own order, and only
        // when it lists the installed version below the offer.
        guard let offered = versions.firstIndex(of: offer),
              let current = versions.firstIndex(where: { $0.version == installed })
        else {
            return false
        }
        return current > offered
    }
}

/// An installed version whose file the source has replaced since.
public struct ChangedFile: Equatable, Sendable, Identifiable {
    public var guest: GuestApp
    public var source: SavedSource
    public var version: String

    public var id: String { guest.folderName }

    public init(guest: GuestApp, source: SavedSource, version: String) {
        self.guest = guest
        self.source = source
        self.version = version
    }
}
