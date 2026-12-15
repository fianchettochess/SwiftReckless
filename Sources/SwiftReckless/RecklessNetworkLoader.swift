//
//  RecklessNetworkLoader.swift
//  SwiftReckless
//
//  The Reckless NNUE net check: does a directory hold the one net the engine
//  requires, with its pinned SHA-256 (or, for a signed bundle, its pinned
//  size)? `RecklessEngine` runs this before it creates the engine, because a
//  damaged net of the right size loads and evaluates wrongly with no error.
//  The net is NEVER committed to this repo.
//
//  This module never touches the network. Downloading lives in the opt-in
//  `SwiftRecklessNetworkDownload` product, which adds
//  `RecklessNetworkLoader.ensure(in:progress:)`. Apps that bundle their net,
//  or supply it some other way, link only this module.
//
//  What is Reckless-specific, as data, against the engine-neutral twins
//  (RecklessNetworkVerification.swift here, RecklessNetworkDownload.swift in
//  the download module; see Tools/check-engine-twins.py):
//    * ONE `v<NN>-<8hex>.nnue` net (``network``), pinned by full SHA-256 and
//      byte size, with no prefix-only fallback;
//    * ONE download URL, so no source fallback;
//    * a public error enum that reports a failed transfer as
//      ``LoaderError/downloadFailed(_:)`` and a bad download as
//      ``LoaderError/checksumMismatch(_:)``;
//    * ``Progress`` has no file name (one net — nothing to disambiguate), and
//      `ensure` returns the installed file's URL.
//
//  USAGE (bundled net):
//    let nets = Bundle.main.resourceURL!.appendingPathComponent("nets")
//    guard let engine = RecklessEngine(networkDirectory: nets) else { return }
//
//  USAGE (download at runtime; add the SwiftRecklessNetworkDownload product):
//    let dir = try await RecklessNetworkLoader().ensure(in: support.appendingPathComponent("reckless-nets"))
//

import Foundation

/// Checks the Reckless NNUE network, and describes it for the download module.
///
/// The network filename encodes a SHA-256 prefix in its name (the same scheme
/// Stockfish uses): `v54-5478683c.nnue`. The check compares the complete
/// pinned SHA-256 digest on every supported platform.
public struct RecklessNetworkLoader: Sendable {

    // ── Current network spec ──────────────────────────────────────────────────
    // The net is loaded at RUNTIME (its path is passed to rk_create), not baked
    // into the crate. When Reckless upgrades its net, update this constant only
    // — no Rust rebuild is needed.

    /// The single NNUE network Reckless v0.9 requires.
    public static let network = Network(
        filename: "v54-5478683c.nnue",
        // Full SHA-256 of the file.  The first 8 hex chars match the filename.
        // Verified with: shasum -a 256 networks/v54-5478683c.nnue
        sha256: "5478683cb1bababde29ae8f29468a99846726548fc6a0ed54cac40ab6d38efbf",
        // Canonical download URL from the RecklessNetworks releases page.
        downloadURL: URL(string:
            "https://github.com/codedeliveryservice/RecklessNetworks/releases/download/networks/v54-5478683c.nnue"
        )!,
        // Exact size of that file (= the fork's size_of::<Parameters>()), for
        // RecklessNetworkVerification.trustedSignedBundle.
        byteCount: 63_266_880
    )

    /// A descriptor for one NNUE network.
    public struct Network: Sendable {
        public let filename: String
        /// Full SHA-256 hex string of the network file.
        public let sha256: String
        public let downloadURL: URL
        /// Exact size of the network file in bytes, when known. The
        /// ``RecklessNetworkVerification/trustedSignedBundle`` mode compares
        /// the file's size with this value instead of hashing. `nil` (the
        /// default, for synthetic fixtures) makes the trusted mode fall back to
        /// full verification.
        public let byteCount: Int?

        init(filename: String, sha256: String, downloadURL: URL, byteCount: Int? = nil) {
            self.filename = filename
            self.sha256 = sha256
            self.downloadURL = downloadURL
            self.byteCount = byteCount
        }

        /// First 8 hex characters of the SHA-256 (embedded in the filename).
        public var shaPrefix: String { String(sha256.prefix(8)) }

        /// What this net's bytes must hash to: always the complete pinned
        /// SHA-256 (a malformed pin matches nothing).
        package var digest: RecklessNetworkDigest {
            RecklessNetworkDigest(full: sha256, prefix: shaPrefix)
        }
    }

    /// Errors thrown by `ensure(in:progress:)` (SwiftRecklessNetworkDownload).
    public enum LoaderError: Error, Sendable {
        /// The downloaded file's complete SHA-256 did not match the manifest.
        case checksumMismatch(String)
        /// The download failed.
        case downloadFailed(String)
        /// A filesystem operation failed.
        case fileSystem(String)
    }

    /// Progress snapshot for an in-flight download.
    public struct Progress: Sendable {
        public let bytesDownloaded: Int64
        public let totalBytes: Int64

        package init(bytesDownloaded: Int64, totalBytes: Int64) {
            self.bytesDownloaded = bytesDownloaded
            self.totalBytes = totalBytes
        }

        /// `nil` when the server did not send a `Content-Length`.
        public var fractionCompleted: Double? {
            guard totalBytes > 0 else { return nil }
            return min(1.0, Double(bytesDownloaded) / Double(totalBytes))
        }
    }

    /// The net this instance checks. Always ``network`` in production; the
    /// internal seam below substitutes a synthetic net for offline tests.
    package let requiredNetwork: Network

    /// Which files have already matched, so a preflight need not rehash them.
    /// Always the process-wide memo in production; tests inject their own to
    /// count hashes without seeing other tests' work.
    package let memo: RecklessVerifiedNetworkMemo

    public init() {
        self.init(network: Self.network)
    }

    /// Testability seam: offline tests substitute a synthetic net whose pinned
    /// full SHA-256 matches a fixture on disk, and may inject their own memo.
    init(network: Network, memo: RecklessVerifiedNetworkMemo = .shared) {
        self.requiredNetwork = network
        self.memo = memo
    }

    /// A non-downloading pre-flight: `true` iff the required net is present in
    /// `directory` AND its complete SHA-256 matches the pinned digest.
    ///
    /// `RecklessEngine.init?` calls this before creating the engine. A net of
    /// the right size with damaged bytes is not rejected by the Rust loader: it
    /// loads, and the engine plays and evaluates plausibly but wrongly, feeding
    /// engine consensus and annotation with no error anywhere. This turns that
    /// into a nil the caller can answer by re-provisioning the net.
    ///
    /// A file that already matched in this process, at the same path, size and
    /// modification date, is not hashed again.
    ///
    /// - Parameter verification: ``RecklessNetworkVerification/full`` (the
    ///   default) hashes the net. ``RecklessNetworkVerification/trustedSignedBundle``
    ///   checks only presence and expected byte size; use it ONLY for nets
    ///   inside a code-signed app bundle. A symlinked or non-regular net fails
    ///   closed.
    public func requiredNetworkSatisfied(
        in directory: URL,
        verification: RecklessNetworkVerification = .full
    ) -> Bool {
        memo.satisfied(
            directory.appendingPathComponent(requiredNetwork.filename),
            digest: requiredNetwork.digest,
            byteCount: requiredNetwork.byteCount,
            verification: verification
        )
    }
}
