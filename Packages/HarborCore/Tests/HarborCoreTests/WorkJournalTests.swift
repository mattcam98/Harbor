import Foundation
import Testing

@testable import HarborCore

@Suite struct WorkJournalTests {
    let journal = WorkJournal(fileURL: FileManager.default.temporaryDirectory
        .appendingPathComponent("harbor-journal-\(UUID().uuidString)/work.json"))

    func cleanUp() {
        try? FileManager.default.removeItem(at: journal.fileURL.deletingLastPathComponent())
    }

    @Test func workThatEndsLeavesNothing() throws {
        defer { cleanUp() }
        try journal.begin("Renewing")
        journal.end()
        #expect(journal.takeInterrupted() == nil)
    }

    @Test func workCutShortIsReportedOnce() throws {
        defer { cleanUp() }
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        try journal.begin("Updating", at: started)

        let entry = try #require(journal.takeInterrupted())
        #expect(entry == WorkJournal.Entry(description: "Updating", startedAt: started))
        #expect(entry.kind == .appChange)
        #expect(journal.takeInterrupted() == nil)
    }

    @Test(arguments: [
        ("Renewing", WorkJournal.Kind.renewal),
        ("Signing Flighty", .renewal),
        ("Downloading Flighty · 3 MB", .appChange),
        ("Adding to Harbor", .appChange),
        ("Connecting", .other),
    ])
    func kinds(_ description: String, _ kind: WorkJournal.Kind) {
        #expect(WorkJournal.Entry(description: description, startedAt: Date()).kind == kind)
    }
}
