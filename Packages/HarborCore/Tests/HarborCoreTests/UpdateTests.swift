import Foundation
import Testing

@testable import HarborCore

@Suite struct VersionOrderTests {
    @Test(arguments: [
        ("1.2", "1.1"),
        ("1.10", "1.9"),
        ("1.2.1", "1.2"),
        ("2.0", "1.99.99"),
        ("1.0.1", "1.0b1"),
        ("1.2", "1.2b1"),
        ("1.2", "1.2.0b1"),
        ("1.2.0.1", "1.2"),
        ("1.2b2", "1.2b1"),
        ("455.0.0", "454.0.0 (123)"),
        ("2024.11.30", "2024.11.4"),
        ("v1.3", "1.2"),
    ])
    func newer(_ candidate: String, _ installed: String) {
        #expect(VersionOrder.compare(candidate, installed) == .orderedDescending)
        #expect(VersionOrder.compare(installed, candidate) == .orderedAscending)
    }

    @Test(arguments: [("1.2", "1.2"), ("1.2", "1.2.0"), ("1.2.0.0", "1.2"), ("1.0B1", "1.0b1")])
    func same(_ a: String, _ b: String) {
        #expect(VersionOrder.compare(a, b) == .orderedSame)
    }

    @Test(arguments: [("", "1.0"), ("beta", "1.0"), ("1.0", "nightly")])
    func notComparable(_ a: String, _ b: String) {
        #expect(VersionOrder.compare(a, b) == nil)
    }

    @Test func aVeryLongBuildNumberIsStillANumber() {
        #expect(VersionOrder.compare("1.0.123456789012345678901", "1.0.123456789012345678900") == .orderedDescending)
    }
}

@Suite struct UpdateFinderTests {
    static let digest = ContentDigest(hex: String(repeating: "ab", count: 32))!

    static func guest(_ bundleIdentifier: String = "com.example.app", version: String = "1.0") -> GuestApp {
        GuestApp(
            folderName: "\(bundleIdentifier).app", bundleIdentifier: bundleIdentifier, name: "App",
            version: version, executableName: "App", defaultContainer: "C", tweakLoaderInjected: true)
    }

    static func version(_ number: String, sha256: ContentDigest? = digest, minOS: String? = nil) -> SourceCatalogue.Version {
        SourceCatalogue.Version(
            version: number, downloadURL: URL(string: "https://example.com/\(number).ipa")!,
            sha256: sha256, minOSVersion: minOS)
    }

    static func source(
        _ host: String = "one.example.com",
        listing: String = "App",
        bundleIdentifier: String = "com.example.app",
        versions: [SourceCatalogue.Version]
    ) -> ReadSource {
        let saved = SavedSource(url: URL(string: "https://\(host)/apps.json")!, name: host)
        let app = SourceCatalogue.App(name: listing, bundleIdentifier: bundleIdentifier, versions: versions)
        return ReadSource(source: saved, catalogue: SourceCatalogue(name: host, apps: [app]))
    }

    static func origin(_ read: ReadSource, listing: String = "App", sha256: ContentDigest? = digest) -> AppOrigin {
        AppOrigin(sourceURL: read.source.url, listingName: listing, version: "1.0", sha256: sha256, addedAt: Date())
    }

    func find(
        _ guest: GuestApp = guest(),
        origin: AppOrigin? = nil,
        in sources: [ReadSource],
        system: String = "18.0"
    ) -> AppUpdate? {
        UpdateFinder.updates(
            for: [guest], origins: origin.map { [guest.bundleIdentifier: $0] } ?? [:],
            sources: sources, systemVersion: system
        ).first
    }

    @Test func offersTheNewestVersionFromTheRecordedSource() throws {
        let read = Self.source(versions: [Self.version("1.2"), Self.version("1.1"), Self.version("1.0")])
        let update = try #require(find(origin: Self.origin(read), in: [read]))
        #expect(update.version.version == "1.2")
        #expect(update.match == .recorded)
        #expect(update.losesChecksum == false)
        #expect(update.isVerifiable)
    }

    @Test func nothingWhenUpToDateOrAhead() {
        let read = Self.source(versions: [Self.version("1.0")])
        #expect(find(origin: Self.origin(read), in: [read]) == nil)
        #expect(find(Self.guest(version: "1.5"), origin: Self.origin(read), in: [read]) == nil)
    }

    /// The source writes the version it was added in differently from the
    /// app's own Info.plist: that version isn't offered again.
    @Test func theVersionItWasAddedInIsNotAnUpdate() {
        let read = Self.source(versions: [Self.version("2.5.1")])
        var origin = Self.origin(read)
        origin.version = "2.5.1"
        #expect(find(Self.guest(version: "2.5"), origin: origin, in: [read]) == nil)
    }

    @Test func neverAsksAnotherSourceWhenTheOriginIsKnown() {
        let own = Self.source("own.example.com", versions: [Self.version("1.0")])
        let other = Self.source("other.example.com", versions: [Self.version("9.0")])
        #expect(find(origin: Self.origin(own), in: [own, other]) == nil)
    }

    @Test func picksTheListingItWasAddedFromAmongVariants() throws {
        var read = Self.source(listing: "App", versions: [Self.version("1.1")])
        read.catalogue.apps.append(SourceCatalogue.App(
            name: "App (Patched)", bundleIdentifier: "com.example.app", versions: [Self.version("3.0")]))

        let update = try #require(find(origin: Self.origin(read, listing: "App"), in: [read]))
        #expect(update.version.version == "1.1")
        #expect(update.listing.name == "App")
    }

    @Test func followsARenamedListingOnlyWhenThereIsOne() throws {
        let renamed = Self.source(listing: "App 2", versions: [Self.version("1.1")])
        #expect(try #require(find(origin: Self.origin(renamed, listing: "App"), in: [renamed])).version.version == "1.1")

        var two = renamed
        two.catalogue.apps.append(SourceCatalogue.App(
            name: "App 3", bundleIdentifier: "com.example.app", versions: [Self.version("1.2")]))
        #expect(find(origin: Self.origin(two, listing: "App"), in: [two]) == nil)
    }

    @Test func withoutAnOriginOnlyAnUnambiguousSourceIsUsed() throws {
        let one = Self.source("one.example.com", versions: [Self.version("1.1")])
        let update = try #require(find(in: [one]))
        #expect(update.match == .onlySourceListingIt)
        #expect(update.origin(addedAt: Date()).sourceURL == one.source.url)

        let two = Self.source("two.example.com", versions: [Self.version("1.2")])
        #expect(find(in: [one, two]) == nil)

        // A source that couldn't be read might have been the second.
        let partial = UpdateFinder.updates(
            for: [Self.guest()], origins: [:], sources: [one], everySourceRead: false, systemVersion: "18.0")
        #expect(partial.isEmpty)
    }

    @Test func aRemovedOriginFallsBackToAnUnambiguousSource() throws {
        let gone = Self.source("gone.example.com", versions: [])
        let remaining = Self.source("still.example.com", versions: [Self.version("1.1")])
        let update = try #require(find(origin: Self.origin(gone), in: [remaining]))
        #expect(update.match == .onlySourceListingIt)
    }

    @Test func skipsVersionsThisSystemCannotRun() throws {
        let read = Self.source(versions: [
            Self.version("2.0", minOS: "19.0"), Self.version("1.5", minOS: "17.0"), Self.version("1.0"),
        ])
        #expect(try #require(find(origin: Self.origin(read), in: [read], system: "18.2")).version.version == "1.5")
        #expect(try #require(find(origin: Self.origin(read), in: [read], system: "19.0")).version.version == "2.0")
        // Nothing newer that runs: no offer, and certainly not a downgrade.
        let onlyNew = Self.source(versions: [Self.version("2.0", minOS: "19.0"), Self.version("0.9")])
        #expect(find(origin: Self.origin(onlyNew), in: [onlyNew], system: "18.2") == nil)
    }

    @Test func versionsThatAreNotNumbersFollowTheSourcesOrder() throws {
        let read = Self.source(versions: [Self.version("nightly-b"), Self.version("nightly-a")])
        let update = try #require(find(Self.guest(version: "nightly-a"), origin: Self.origin(read), in: [read]))
        #expect(update.version.version == "nightly-b")

        // Installed version not listed: can't tell, so no offer.
        #expect(find(Self.guest(version: "nightly-z"), origin: Self.origin(read), in: [read]) == nil)
    }

    @Test func saysWhenAnUpdateHasNoChecksumWhereTheInstalledCopyHadOne() throws {
        let read = Self.source(versions: [Self.version("1.1", sha256: nil)])
        let update = try #require(find(origin: Self.origin(read, sha256: Self.digest), in: [read]))
        #expect(update.losesChecksum)
        #expect(!update.isVerifiable)

        let neverHad = try #require(find(origin: Self.origin(read, sha256: nil), in: [read]))
        #expect(!neverHad.losesChecksum)
    }
}

extension UpdateFinderTests {
    static let other = ContentDigest(hex: String(repeating: "cd", count: 32))!

    @Test func noticesWhenTheSourceReplacesTheInstalledVersionsFile() throws {
        let swapped = Self.source(versions: [Self.version("1.1"), Self.version("1.0", sha256: Self.other)])
        let origin = Self.origin(swapped)

        let changes = UpdateFinder.changedFiles(for: [Self.guest()], origins: [Self.guest().bundleIdentifier: origin], sources: [swapped])
        #expect(changes.map(\.version) == ["1.0"])
        #expect(try #require(find(origin: origin, in: [swapped])).sourceChangedInstalledFile)

        // A checksum taken away counts too.
        let stripped = Self.source(versions: [Self.version("1.0", sha256: nil)])
        #expect(UpdateFinder.changedFiles(for: [Self.guest()], origins: [Self.guest().bundleIdentifier: origin], sources: [stripped]).count == 1)
    }

    @Test func theSameFileOrNoRecordedDigestIsNoChange() throws {
        let same = Self.source(versions: [Self.version("1.1"), Self.version("1.0")])
        #expect(UpdateFinder.changedFiles(for: [Self.guest()], origins: [Self.guest().bundleIdentifier: Self.origin(same)], sources: [same]).isEmpty)
        #expect(try #require(find(origin: Self.origin(same), in: [same])).sourceChangedInstalledFile == false)

        let neverHad = Self.origin(same, sha256: nil)
        let other = Self.source(versions: [Self.version("1.0", sha256: Self.other)])
        #expect(UpdateFinder.changedFiles(for: [Self.guest()], origins: [Self.guest().bundleIdentifier: neverHad], sources: [other]).isEmpty)
    }
}

@Suite struct AppOriginListTests {
    @Test func recordsAndForgets() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("harbor-origins-\(UUID().uuidString)/origins.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let list = AppOriginList(fileURL: file)
        #expect(try list.all().isEmpty)

        let origin = AppOrigin(
            sourceURL: URL(string: "https://example.com/apps.json")!, listingName: "App", version: "1.0",
            sha256: UpdateFinderTests.digest, addedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try list.set(origin, for: "com.example.app")
        #expect(try list.all() == ["com.example.app": origin])

        try list.set(nil, for: "com.example.app")
        #expect(try list.all().isEmpty)
    }
}
