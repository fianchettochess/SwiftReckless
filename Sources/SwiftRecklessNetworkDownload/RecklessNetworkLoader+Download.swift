//
//  RecklessNetworkLoader+Download.swift
//  SwiftRecklessNetworkDownload
//
//  The opt-in runtime download of Reckless's NNUE net. Add the
//  `SwiftRecklessNetworkDownload` product and import this module to get
//  `RecklessNetworkLoader.ensure(in:progress:)`; the engine module itself
//  never touches the network.
//
//  The Reckless data handed to the engine-neutral provisioner
//  (RecklessNetworkDownload.swift, an engine twin): the one net with its
//  pinned digest, its one URL, the `v` name shape for pruning, and the mapping
//  onto ``RecklessNetworkLoader/LoaderError``.
//

import Foundation
import SwiftReckless

extension RecklessNetworkLoader {

    /// Ensure `directory` contains the required NNUE network.
    ///
    /// First PRUNES the directory: stale `v…-….nnue` nets from a previous
    /// Reckless version and orphaned `.v….nnue.<UUID>.part` download staging
    /// files left by a crashed or killed earlier run are deleted. If the net is
    /// already present and passes full SHA-256 verification, nothing is
    /// downloaded (idempotent). Otherwise it is downloaded to a staging file,
    /// verified, and moved atomically into place, and remembered as verified so
    /// the `RecklessEngine` created next does not hash it again. Cancelling the
    /// calling task cancels the active transfer and throws `CancellationError`.
    ///
    /// - Parameters:
    ///   - directory: Directory to store the net (created if absent).
    ///   - progress:  Optional progress callback, invoked once when the
    ///                download completes. May be called from a background task.
    /// - Returns: The URL of the verified network file inside `directory`.
    @discardableResult
    public func ensure(
        in directory: URL,
        progress: (@Sendable (Progress) -> Void)? = nil
    ) async throws -> URL {
        try await ensure(in: directory, progress: progress, transport: RecklessURLSessionTransport.shared)
    }

    /// Testability seam: the same, over an injected transport.
    func ensure(
        in directory: URL,
        progress: (@Sendable (Progress) -> Void)?,
        transport: @escaping RecklessNetworkTransport
    ) async throws -> URL {
        let net = requiredNetwork
        let provisioner = RecklessNetworkProvisioner(
            netPrefix: "v",
            items: [RecklessNetworkDownloadItem(filename: net.filename, digest: net.digest, sources: [net.downloadURL])],
            transport: transport,
            memo: memo
        )
        var report: (@Sendable (String, Int64, Int64) -> Void)?
        if let progress {
            report = { _, bytes, total in
                progress(Progress(bytesDownloaded: bytes, totalBytes: total))
            }
        }
        do {
            try await provisioner.ensure(in: directory, progress: report)
        } catch let error as RecklessNetworkDownloadError {
            switch error {
            case .fileSystem(let message):
                throw LoaderError.fileSystem(message)
            case .allSourcesFailed(_, .checksumMismatch):
                throw LoaderError.checksumMismatch(net.filename)
            case .allSourcesFailed(_, .httpStatus(let status)):
                throw LoaderError.downloadFailed("\(net.filename): HTTP \(status)")
            case .allSourcesFailed(_, .transport(let underlying)):
                throw LoaderError.downloadFailed("\(net.filename): \(underlying.localizedDescription)")
            }
        }
        return directory.appendingPathComponent(net.filename)
    }
}
