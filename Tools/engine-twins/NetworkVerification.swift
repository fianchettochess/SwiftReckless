//
//  {Engine}NetworkVerification.swift
//  Swift{Engine}
//
//  How a net on disk is checked before the engine may load it: the SHA-256
//  hasher, the digest a net must match, the per-process memo of nets already
//  verified, and the verification modes.
//
//  ENGINE TWIN. The sibling engine package carries this file under its own
//  names, and Tools/check-engine-twins.py fails CI unless the two are
//  byte-identical after name normalisation. Change both packages together:
//  edit here, run `python3 Tools/check-engine-twins.py --update`, then copy
//  Tools/engine-twins/ to the sibling and port the edit there. Everything that
//  differs between the engines (net names, digests, sizes, sources, error
//  cases) lives in {Engine}NetworkLoader.swift, never in a twin.
//

import Foundation
// SHA-256 for network verification. Apple ships CryptoKit; other platforms use
// the vendored streaming SHA-256 (SHA256.swift, FIPS 180-4), which exposes the
// same `init()` / `update(data:)` / `finalize()` shape, so the call sites below
// are identical on every platform and no external crypto dependency is needed.
#if canImport(CryptoKit)
import CryptoKit
#endif

/// The SHA-256 implementation used to verify NNUE nets. Apple platforms get
/// CryptoKit's hardware-accelerated hasher; everywhere else falls back to the
/// vendored FIPS 180-4 implementation. The alias is deliberate: naming the
/// vendored type `SHA256` instead would shadow `CryptoKit.SHA256` here with no
/// diagnostic, because both digests are `UInt8` collections.
#if canImport(CryptoKit)
typealias NetworkHasher = CryptoKit.SHA256
#else
typealias NetworkHasher = VendoredSHA256
#endif

/// How strictly the engine checks its NNUE nets before it is created.
public enum {Engine}NetworkVerification: Sendable, Equatable {
    /// Hash every required net (SHA-256) against its pinned digest, using the
    /// in-process memo for nets already verified. The right choice for nets
    /// that were downloaded or live anywhere writable.
    case full
    /// Check only that each required net is present and has its expected byte
    /// size (the network's `byteCount`); no SHA-256. Use this ONLY for nets
    /// inside a code-signed app bundle, where the code signature already
    /// guarantees the contents. A net without a known byte count is still
    /// fully verified. A net that is a symlink (never followed) or not a
    /// regular file fails closed: the check reports it unsatisfied.
    case trustedSignedBundle
}

/// What a net's bytes must hash to.
///
/// `full` is the complete lowercase 64-hex SHA-256 when it is pinned, and then
/// it alone decides: a file whose digest merely starts with `prefix` fails.
/// An empty `full` falls back to `prefix`, the hex the engine's naming scheme
/// encodes in the filename (used only by synthetic and custom manifests).
package struct {Engine}NetworkDigest: Sendable, Hashable {
    package let full: String
    package let prefix: String

    package init(full: String, prefix: String) {
        self.full = full.lowercased()
        self.prefix = prefix.lowercased()
    }

    /// The part of the digest that decides a match; it keys the memo.
    var key: String { full.isEmpty ? prefix : full }

    /// Whether a file whose lowercase hex SHA-256 is `hex` matches.
    func matches(hex: String) -> Bool {
        if !full.isEmpty {
            return full.count == 64 && full.allSatisfy(\.isHexDigit) && hex == full
        }
        return !prefix.isEmpty && hex.hasPrefix(prefix)
    }
}

/// Process-wide memo of nets that have already passed verification.
///
/// The engine preflights its nets on EVERY creation, and a net is tens of
/// megabytes. Without this memo each creation re-reads and re-hashes it: a
/// fraction of a second with CryptoKit, but seconds to minutes with the
/// vendored hasher on platforms without CryptoKit, and a host that sheds and
/// respawns the engine on backgrounding creates it often.
///
/// The key includes path, size, modification date and expected digest, so a
/// net that is replaced, truncated, or rewritten on disk misses the memo and is
/// verified again from scratch. Same-size rewrites that restore the
/// modification date cannot be detected by this key. The path is not resolved
/// and the attributes are the link's own, so a symlinked net is keyed on the
/// link itself: retargeting the link is invisible to the memo. Only successful
/// verifications are recorded: a mismatch is cheap to re-detect and must never
/// be sticky.
package final class {Engine}VerifiedNetworkMemo: @unchecked Sendable {
    package static let shared = {Engine}VerifiedNetworkMemo()

    private let lock = NSLock()
    private var verified = Set<String>()
    private var hashes = 0
    private let hash: @Sendable (URL, {Engine}NetworkDigest) -> Bool

    /// `hash` is a test seam: a test substitutes one that rewrites the file
    /// mid-hash, to prove such a match is not remembered.
    package init(
        hash: @escaping @Sendable (URL, {Engine}NetworkDigest) -> Bool = {Engine}VerifiedNetworkMemo.fileMatches
    ) {
        self.hash = hash
    }

    /// How many times this memo has read and hashed a file, rather than
    /// answering from what it already verified.
    package var hashCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return hashes
    }

    /// `true` iff the file at `url` matches `digest`, hashing it only if this
    /// exact file state has not already matched.
    package func fileMatches(_ url: URL, _ digest: {Engine}NetworkDigest) -> Bool {
        // A file that cannot be stat'ed has no identity; it takes the slow
        // path and is never recorded.
        let identity = Self.identity(for: url, expecting: digest)
        lock.lock()
        if let identity, verified.contains(identity) {
            lock.unlock()
            return true
        }
        hashes += 1
        lock.unlock()

        let matched = hash(url, digest)
        // Record only if the file still has the identity it had BEFORE the
        // hash. A rewrite during the read would otherwise attach this match to
        // bytes nobody hashed.
        if matched, let identity, Self.identity(for: url, expecting: digest) == identity {
            lock.lock()
            verified.insert(identity)
            lock.unlock()
        }
        return matched
    }

    /// Record a file whose bytes were verified under another name and then
    /// moved here (a download hashes its staging file, then renames it), so the
    /// first engine created after a download does not hash the net again.
    package func recordVerified(_ url: URL, _ digest: {Engine}NetworkDigest) {
        guard let identity = Self.identity(for: url, expecting: digest) else { return }
        lock.lock()
        verified.insert(identity)
        lock.unlock()
    }

    /// The engine preflight for one net. `.trustedSignedBundle` with a known
    /// size compares sizes only; everything else hashes through the memo.
    package func satisfied(
        _ url: URL,
        digest: {Engine}NetworkDigest,
        byteCount: Int?,
        verification: {Engine}NetworkVerification
    ) -> Bool {
        if verification == .trustedSignedBundle, let byteCount {
            return Self.regularFileSize(at: url) == byteCount
        }
        return fileMatches(url, digest)
    }

    /// Identity that changes whenever the file's bytes could have changed, or
    /// whenever the digest expected of it changes. `nil` when the file cannot
    /// be stat'ed.
    package static func identity(for url: URL, expecting digest: {Engine}NetworkDigest) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value
        else { return nil }
        let modified = (attributes[.modificationDate] as? Date)?
            .timeIntervalSinceReferenceDate ?? .nan
        return "\(url.path)|\(size)|\(modified)|\(digest.key)"
    }

    /// Read and hash the file at `url`; `true` iff it matches `digest`. This
    /// is the slow path, with no memo: use it for a staging file that is about
    /// to be renamed, then ``recordVerified(_:_:)`` the installed name.
    package static func fileMatches(_ url: URL, _ digest: {Engine}NetworkDigest) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        // `closeFile()` / `readData(ofLength:)` are the classic (non-throwing)
        // FileHandle APIs available since iOS 13.0 / macOS 10.15.0. Their
        // throwing replacements `close()` / `read(upToCount:)` are 10.15.4-only,
        // which is above this package's 10.15.0 floor.
        defer { handle.closeFile() }

        var hasher = NetworkHasher()
        while true {
            let chunk = handle.readData(ofLength: 1 << 20)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return digest.matches(hex: hex)
    }

    /// Size in bytes of a regular file, or `nil` when absent, unreadable, a
    /// symlink (not followed) or any other non-regular file.
    package static func regularFileSize(at url: URL) -> Int? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue
        else { return nil }
        return size
    }
}
