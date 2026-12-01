import Foundation

/// Where an app in Harbor came from: the source listing it was added from,
/// and what that listing said about the copy that was added.
///
/// Updates are looked for in this source only. Another source listing the
/// same bundle identifier may be someone else's build of it, and is never
/// taken for this app's own.
public struct AppOrigin: Codable, Equatable, Sendable {
    /// The source's address, as saved in the source list.
    public var sourceURL: URL
    /// The listing's name; with the bundle identifier, it tells apart the
    /// variants a source may list of one app.
    public var listingName: String
    /// The version the source listed for the copy that was added.
    public var version: String
    /// The digest the copy was checked against, if the source gave one. An
    /// update without one is a step down in assurance, and is shown as such.
    public var sha256: ContentDigest?
    public var addedAt: Date

    public init(sourceURL: URL, listingName: String, version: String, sha256: ContentDigest?, addedAt: Date) {
        self.sourceURL = sourceURL
        self.listingName = listingName
        self.version = version
        self.sha256 = sha256
        self.addedAt = addedAt
    }

    public var sourceID: String { sourceURL.absoluteString }
}

/// The origins of the apps in Harbor, by bundle identifier, kept in one file.
///
/// An app added from Files has none: nothing says where to look for a newer
/// copy, and adding one from Files forgets any origin it had.
public struct AppOriginList: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func all() throws -> [String: AppOrigin] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([String: AppOrigin].self, from: Data(contentsOf: fileURL))
    }

    /// Records where the app with `bundleIdentifier` came from, or with
    /// `nil` forgets it.
    @discardableResult
    public func set(_ origin: AppOrigin?, for bundleIdentifier: String) throws -> [String: AppOrigin] {
        var origins = try all()
        origins[bundleIdentifier] = origin
        try write(origins)
        return origins
    }

    private func write(_ origins: [String: AppOrigin]) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(origins).write(to: fileURL, options: .atomic)
    }
}
