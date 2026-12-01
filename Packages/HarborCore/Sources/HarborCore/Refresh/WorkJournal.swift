import Foundation

/// Notes the work Harbor has started and not finished, in one small file.
///
/// Work that ends, well or badly, removes its note: a failure is reported as
/// it happens. A note still there when Harbor next starts means the process
/// was stopped part way (closed from the app switcher, or ended by iOS),
/// and nothing has said so. The journal does not redo the work; it lets
/// Harbor say what was cut short and the one thing that finishes it.
public struct WorkJournal: Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        /// What the work was, as the progress banner said it.
        public var description: String
        public var startedAt: Date

        public init(description: String, startedAt: Date) {
            self.description = description
            self.startedAt = startedAt
        }

        /// What kind of work it was, from how it was described.
        public var kind: Kind {
            let text = description.lowercased()
            if text.hasPrefix("renewing") || text.hasPrefix("signing") { return .renewal }
            if text.hasPrefix("downloading") || text.hasPrefix("updating") || text.hasPrefix("adding")
                || text.hasPrefix("checking") || text.hasPrefix("installing") {
                return .appChange
            }
            return .other
        }
    }

    public enum Kind: Equatable, Sendable {
        /// Renewing or signing: running it again finishes it.
        case renewal
        /// Adding, updating or installing an app. Replacing an app is one
        /// step (`GuestLibrary.install`), so the app is either as it was or
        /// the new copy, which is signed when it is next opened.
        case appChange
        case other
    }

    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func begin(_ description: String, at date: Date = Date()) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(Entry(description: description, startedAt: date)).write(to: fileURL, options: .atomic)
    }

    public func end() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Work left unfinished by an earlier run, removed as it is read so it
    /// is reported once. `nil` when there is none or the note is unreadable.
    public func takeInterrupted() -> Entry? {
        defer { end() }
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Entry.self, from: data)
    }
}
