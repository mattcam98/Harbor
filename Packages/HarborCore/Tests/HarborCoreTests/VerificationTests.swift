import Foundation
import Testing

@testable import HarborCore

@Suite struct ContentDigestTests {
    @Test func matchesKnownVector() {
        let digest = ContentDigest(hashing: Data("abc".utf8))
        #expect(digest.hex == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func parsesHexInEitherCase() throws {
        let lower = try #require(ContentDigest(hex: String(repeating: "ab", count: 32)))
        let upper = try #require(ContentDigest(hex: String(repeating: "AB", count: 32)))
        #expect(lower == upper)
    }

    @Test(arguments: ["", "abcd", String(repeating: "zz", count: 32), String(repeating: "a", count: 63)])
    func rejectsMalformedHex(_ hex: String) {
        #expect(ContentDigest(hex: hex) == nil)
    }

    @Test func hashesFilesInChunks() throws {
        let data = Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0) })
        let url = try TemporaryFile(data)
        defer { url.remove() }

        let streamed = try ContentDigest(hashingFileAt: url.url, chunkSize: 97)
        #expect(streamed == ContentDigest(hashing: data))
    }
}

@Suite struct ArtifactVerifierTests {
    let data = Data("payload".utf8)
    var digest: ContentDigest { ContentDigest(hashing: data) }
    let other = ContentDigest(hashing: Data("something else".utf8))

    @Test func acceptsMatchingDigest() throws {
        let outcome = try ArtifactVerifier.verify(
            data, against: ArtifactExpectation(sha256: digest, size: 7), policy: .required)
        #expect(outcome == .verified(digest))
    }

    @Test(arguments: [VerificationPolicy.required, .allowUnverified])
    func mismatchIsAlwaysAnError(_ policy: VerificationPolicy) {
        #expect(throws: VerificationError.digestMismatch(expected: other, actual: digest)) {
            try ArtifactVerifier.verify(data, against: ArtifactExpectation(sha256: other), policy: policy)
        }
    }

    @Test func missingDigestFailsWhenRequired() {
        #expect(throws: VerificationError.digestMissing) {
            try ArtifactVerifier.verify(data, against: ArtifactExpectation(sha256: nil), policy: .required)
        }
    }

    @Test func missingDigestIsReportedWhenTolerated() throws {
        let outcome = try ArtifactVerifier.verify(
            data, against: ArtifactExpectation(sha256: nil), policy: .allowUnverified)
        #expect(outcome == .unverified(actual: digest))
    }

    @Test func rejectsWrongSize() {
        #expect(throws: VerificationError.sizeMismatch(expected: 8, actual: 7)) {
            try ArtifactVerifier.verify(
                data, against: ArtifactExpectation(sha256: digest, size: 8), policy: .required)
        }
    }

    @Test func verifiesFiles() throws {
        let file = try TemporaryFile(data)
        defer { file.remove() }

        let outcome = try ArtifactVerifier.verify(
            fileAt: file.url, against: ArtifactExpectation(sha256: digest, size: 7), policy: .required)
        #expect(outcome == .verified(digest))

        #expect(throws: VerificationError.digestMismatch(expected: other, actual: digest)) {
            try ArtifactVerifier.verify(
                fileAt: file.url, against: ArtifactExpectation(sha256: other), policy: .required)
        }
    }
}

struct TemporaryFile {
    let url: URL

    init(_ data: Data) throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("harbor-test-\(UUID().uuidString)")
        try data.write(to: url)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}
