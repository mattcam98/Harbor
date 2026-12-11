import Foundation
import HarborCore
import SideSign
import Testing

@testable import HarborSigning

@Suite struct SafeArchiveTests {
    static func archive(containing names: [String]) throws -> Data {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("harbor-archive-\(UUID().uuidString)", isDirectory: true)
        let contents = root.appendingPathComponent("contents", isDirectory: true)
        try fileManager.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }

        for name in names {
            try Data("stub".utf8).write(to: contents.appendingPathComponent(name))
        }
        let zipURL = root.appendingPathComponent("archive.zip")
        try fileManager.zipDirectory(at: contents, to: zipURL)
        return try Data(contentsOf: zipURL)
    }

    @Test func refusesEntriesThatEscapeTheDestination() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("harbor-zipslip-\(UUID().uuidString)", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }

        let zipURL = root.appendingPathComponent("hostile.zip")
        let writer = try Archive.Writer.create(at: zipURL)
        try writer.writeFile(path: "ok.txt", data: Data("fine".utf8), permissions: 0o100644)
        try writer.writeFile(path: "../escaped.txt", data: Data("gotcha".utf8), permissions: 0o100644)
        try writer.close()

        #expect(throws: ArchivePolicyError.unsafePath("../escaped.txt")) {
            try SafeArchive.extract(archiveAt: zipURL, to: destination, limits: .smallPackage)
        }
        // Nothing is written, not even the harmless entry that came first.
        #expect(!fileManager.fileExists(atPath: root.appendingPathComponent("escaped.txt").path))
        #expect(try fileManager.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    @Test func extractsAnOrdinaryArchive() throws {
        let fileManager = FileManager.default
        let archive = try Self.archive(containing: ["a.txt", "b.txt"])
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("harbor-unzip-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }

        let zipURL = root.appendingPathComponent("archive.zip")
        try archive.write(to: zipURL)
        let destination = root.appendingPathComponent("out", isDirectory: true)
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)

        try SafeArchive.extract(archiveAt: zipURL, to: destination, limits: .smallPackage)

        #expect(try Set(fileManager.contentsOfDirectory(atPath: destination.path)) == ["a.txt", "b.txt"])
    }
}
