//
//  {Engine}NetworkVerificationTests.swift
//  Swift{Engine}Tests
//
//  The engine-neutral net check: digest matching, the verified-net memo and
//  the verification modes. ENGINE TWIN (Tools/check-engine-twins.py): the
//  sibling engine package runs this same suite against its own copy of
//  {Engine}NetworkVerification.swift. Synthetic files only, never a real net.
//

import Foundation
import Testing
@testable import Swift{Engine}

/// A synthetic net on disk in a directory of its own.
private struct NetFixture {
    let directory: URL
    let content: Data
    let file: URL
    var digest: {Engine}NetworkDigest {
        let hex = sha256Hex(content)
        return {Engine}NetworkDigest(full: hex, prefix: String(hex.prefix(8)))
    }

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("net-verification-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        content = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        file = directory.appendingPathComponent("test-00000000.nnue")
        try content.write(to: file)
        // A whole-second date, which every filesystem stores exactly, so an
        // identity restored later is byte-for-byte the one first seen.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceReferenceDate: 700_000_000)],
            ofItemAtPath: file.path
        )
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}

@Suite("Net verification (engine twin)")
struct {Engine}NetworkVerificationTests {

    /// GATES: a pinned full digest decides alone; the filename prefix is only
    /// a fallback when no full digest is pinned.
    /// HOW IT COULD BREAK: the comparison is "simplified" to the prefix the
    /// filename carries, or a malformed pin is accepted.
    /// WHAT THE USER LOSES: a net forged or damaged past its first bytes
    /// passes, and the engine evaluates wrongly with no error anywhere.
    @Test(
        "a pinned full digest decides; the prefix is only a fallback",
        arguments: [
            ("full", true),
            ("samePrefixWrongFull", false),
            ("truncatedFull", false),
            ("prefixOnly", true),
            ("wrongPrefixOnly", false),
            ("empty", false),
        ]
    )
    func fullDigestDecides(_ kind: String, _ expected: Bool) throws {
        let fixture = try NetFixture()
        defer { fixture.remove() }
        let hex = sha256Hex(fixture.content)
        let prefix = String(hex.prefix(8))
        let digest: {Engine}NetworkDigest
        switch kind {
        case "full": digest = .init(full: hex, prefix: prefix)
        case "samePrefixWrongFull": digest = .init(full: prefix + String(repeating: "0", count: 56), prefix: prefix)
        case "truncatedFull": digest = .init(full: prefix, prefix: prefix)
        case "prefixOnly": digest = .init(full: "", prefix: prefix)
        case "wrongPrefixOnly": digest = .init(full: "", prefix: "00000000")
        default: digest = .init(full: "", prefix: "")
        }
        #expect({Engine}VerifiedNetworkMemo.fileMatches(fixture.file, digest) == expected)
    }

    /// GATES: repeated engine creation does not rehash an unchanged net.
    /// HOW IT COULD BREAK: the memo lookup is dropped, or its key stops
    /// matching itself (a path or digest spelled two ways).
    /// WHAT THE USER LOSES: seconds, or without CryptoKit minutes, on every
    /// engine start, including each respawn after the app sheds the engine.
    @Test("a net that already matched is not hashed again")
    func matchedNetIsHashedOnce() throws {
        let fixture = try NetFixture()
        defer { fixture.remove() }
        let memo = {Engine}VerifiedNetworkMemo()
        #expect(memo.fileMatches(fixture.file, fixture.digest))
        #expect(memo.fileMatches(fixture.file, fixture.digest))
        #expect(memo.hashCount == 1)
    }

    /// GATES: a match is remembered only for the file state that was hashed.
    /// HOW IT COULD BREAK: the post-hash re-stat is removed, so a file
    /// rewritten while it was read is remembered as verified.
    /// WHAT THE USER LOSES: a later preflight accepts a damaged net.
    @Test("a file that changes while it is hashed is not remembered")
    func changedDuringHashIsNotRemembered() throws {
        let fixture = try NetFixture()
        defer { fixture.remove() }
        let content = fixture.content
        let memo = {Engine}VerifiedNetworkMemo(hash: { url, digest in
            let matched = {Engine}VerifiedNetworkMemo.fileMatches(url, digest)
            try? (content + Data([0])).write(to: url)   // rewritten mid-hash: new size
            return matched
        })
        let stamp = try #require(
            FileManager.default.attributesOfItem(atPath: fixture.file.path)[.modificationDate] as? Date
        )
        let identity = try #require({Engine}VerifiedNetworkMemo.identity(for: fixture.file, expecting: fixture.digest))

        #expect(memo.fileMatches(fixture.file, fixture.digest))

        // Restore the identity seen before hashing (same size and date) with
        // one flipped byte: only a remembered match could accept it.
        var damaged = content
        damaged[damaged.count / 2] ^= 0x01
        try damaged.write(to: fixture.file)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: fixture.file.path)
        #expect({Engine}VerifiedNetworkMemo.identity(for: fixture.file, expecting: fixture.digest) == identity)
        #expect(!memo.fileMatches(fixture.file, fixture.digest))
        #expect(memo.hashCount == 2)
    }

    /// GATES: a file recorded after install is answered without hashing, and
    /// only while it keeps the recorded identity.
    /// HOW IT COULD BREAK: recordVerified keys on another identity than the
    /// lookup, or records unconditionally.
    /// WHAT THE USER LOSES: a second full read of a fresh download on the
    /// first engine start, or a stale "verified" answer for a changed file.
    @Test("a recorded file is not hashed until it changes")
    func recordedFileIsNotHashedUntilItChanges() throws {
        let fixture = try NetFixture()
        defer { fixture.remove() }
        let memo = {Engine}VerifiedNetworkMemo()
        memo.recordVerified(fixture.file, fixture.digest)
        #expect(memo.fileMatches(fixture.file, fixture.digest))
        #expect(memo.hashCount == 0)

        try (fixture.content + Data([0])).write(to: fixture.file)
        #expect(!memo.fileMatches(fixture.file, fixture.digest))
        #expect(memo.hashCount == 1)
    }

    /// GATES: `.trustedSignedBundle` skips the hash only when the size is
    /// pinned and matches, and `.full` (or a net with no pinned size) still
    /// hashes. HOW IT COULD BREAK: the mode check inverts or the size compare
    /// is dropped. WHAT THE USER LOSES: either every launch re-hashes (the
    /// latency the mode removes) or a damaged downloaded net is accepted.
    @Test(
        "trusted-bundle verification checks size instead of hashing; full still hashes",
        arguments: [
            // (pinned size offset, verification, expected result, expected hashes)
            (Optional(0), {Engine}NetworkVerification.trustedSignedBundle, true, 0),
            (Optional(1), .trustedSignedBundle, false, 0),
            (nil, .trustedSignedBundle, false, 1),
            (Optional(0), .full, false, 1),
        ] as [(Int?, {Engine}NetworkVerification, Bool, Int)]
    )
    func trustedBundleVerification(
        sizeOffset: Int?, verification: {Engine}NetworkVerification, expected: Bool, hashes: Int
    ) throws {
        let fixture = try NetFixture()
        defer { fixture.remove() }
        // Same size, one flipped byte: only a hash can tell.
        var damaged = fixture.content
        damaged[damaged.count / 2] ^= 0x01
        try damaged.write(to: fixture.file)

        let memo = {Engine}VerifiedNetworkMemo()
        let satisfied = memo.satisfied(
            fixture.file,
            digest: fixture.digest,
            byteCount: sizeOffset.map { fixture.content.count + $0 },
            verification: verification
        )
        #expect(satisfied == expected)
        #expect(memo.hashCount == hashes)
    }

    /// GATES: the size-only mode fails closed on a missing net, on a symlink,
    /// which it never follows, and on a non-regular file.
    /// HOW IT COULD BREAK: the regular-file check is dropped, so a symlink to
    /// any file of the right size outside the signed bundle passes.
    /// WHAT THE USER LOSES: the guarantee the mode rests on, that the bytes
    /// are the signed bundle's.
    @Test("trusted-bundle verification refuses a missing net, a symlink and a non-regular file")
    func trustedBundleRefusesMissingAndSymlinkedNets() throws {
        let fixture = try NetFixture()
        defer { fixture.remove() }
        let memo = {Engine}VerifiedNetworkMemo()
        let link = fixture.directory.appendingPathComponent("test-11111111.nnue")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.file)
        let missing = fixture.directory.appendingPathComponent("test-22222222.nnue")
        let directory = fixture.directory.appendingPathComponent("test-33333333.nnue", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)

        for url in [link, missing, directory] {
            #expect(!memo.satisfied(
                url, digest: fixture.digest, byteCount: fixture.content.count,
                verification: .trustedSignedBundle
            ))
        }
        #expect(memo.satisfied(
            fixture.file, digest: fixture.digest, byteCount: fixture.content.count,
            verification: .trustedSignedBundle
        ))
        #expect(memo.hashCount == 0)
    }
}
