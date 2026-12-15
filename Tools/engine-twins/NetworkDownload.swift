//
//  {Engine}NetworkDownload.swift
//  Swift{Engine}NetworkDownload
//
//  The engine-neutral half of runtime net provisioning: make a directory hold
//  EXACTLY the required nets, keeping valid ones, downloading missing or
//  corrupt ones through a staging file, and pruning leftovers from an earlier
//  engine version and orphaned staging files from a crashed run.
//
//  ENGINE TWIN. The sibling engine package carries this file under its own
//  names, and Tools/check-engine-twins.py fails CI unless the two are
//  byte-identical after name normalisation. Change both packages together:
//  edit here, run `python3 Tools/check-engine-twins.py --update`, then copy
//  Tools/engine-twins/ to the sibling and port the edit there. The engine's
//  own facts (which nets, which URLs, its name shape, its public errors) are
//  passed in as data by {Engine}NetworkLoader+Download.swift.
//

import Foundation
// On Linux and Windows, URLSession lives in FoundationNetworking (split out of
// swift-corelibs-foundation); on Apple it is part of Foundation. Only this
// opt-in module imports it: the engine module never touches the network.
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Swift{Engine}

/// How bytes get from a source URL into the staging file. The transport must
/// write the full payload to `stagingURL` and return the transfer's
/// `URLResponse`; the provisioner owns the HTTP-status policy, verification
/// and install. On task cancellation it must throw `CancellationError`.
///
/// This is the testability seam: tests inject an in-process transport so the
/// download and cancellation paths run hermetically on EVERY platform. A stub
/// `URLProtocol` cannot serve download tasks on swift-corelibs-foundation (its
/// bytes never materialize as a downloaded file), which is why the seam is a
/// closure.
typealias {Engine}NetworkTransport = @Sendable (_ url: URL, _ stagingURL: URL) async throws -> URLResponse

/// One net to install: its filename, what it must hash to, and the URLs to
/// try for it, in order.
struct {Engine}NetworkDownloadItem: Sendable {
    let filename: String
    let digest: {Engine}NetworkDigest
    let sources: [URL]
}

/// Why one source failed to deliver a net. Only the last source's failure is
/// reported; the engine's wrapper maps it onto its public error.
enum {Engine}NetworkSourceFailure: Error {
    /// The transfer itself failed (no connection, TLS, DNS, ...).
    case transport(any Error)
    /// The server answered with a non-2xx status.
    case httpStatus(Int)
    /// The bytes arrived but did not match the pinned digest.
    case checksumMismatch
}

/// Why provisioning failed. Cancellation is not here: it is always thrown as
/// `CancellationError`, and never advances to another source.
enum {Engine}NetworkDownloadError: Error {
    /// Every source failed for `filename`; `last` is the final source's reason.
    case allSourcesFailed(filename: String, last: {Engine}NetworkSourceFailure)
    /// A filesystem operation failed. Not source-specific, so no other source
    /// is tried.
    case fileSystem(String)
}

/// Makes a directory hold exactly `items`.
struct {Engine}NetworkProvisioner: Sendable {
    /// The engine's net filename shape is `<netPrefix>…-….nnue`; its staging
    /// files are `.<filename>.<UUID>.part`. Pruning touches nothing else.
    let netPrefix: String
    let items: [{Engine}NetworkDownloadItem]
    let transport: {Engine}NetworkTransport
    let memo: {Engine}VerifiedNetworkMemo

    /// Steps, in order:
    ///   1. Ensure `directory` exists.
    ///   2. PRUNE: delete every managed net not in `items` (leftovers from an
    ///      earlier engine version) and every orphaned staging file.
    ///   3. For each item: keep it if present and verified (through the memo);
    ///      otherwise remove it, then try each source in order: stage, verify
    ///      the staged bytes, move them into place, and record the installed
    ///      file in the memo so the engine's preflight does not hash it again.
    ///
    /// A present, valid net is never re-downloaded (idempotent). A failed or
    /// aborted download never leaves a corrupt net or a staging file behind.
    /// Cancelling the calling task cancels the active transfer and throws
    /// `CancellationError`. Concurrent calls on one directory are not
    /// supported.
    func ensure(
        in directory: URL,
        progress: (@Sendable (_ filename: String, _ bytesDownloaded: Int64, _ totalBytes: Int64) -> Void)?
    ) async throws {
        let fm = FileManager.default
        try Task.checkCancellation()

        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw {Engine}NetworkDownloadError.fileSystem(
                "could not create \(directory.path): \(error.localizedDescription)"
            )
        }
        try Task.checkCancellation()

        try prune(directory, keeping: Set(items.map(\.filename)), fm: fm)
        try Task.checkCancellation()

        for item in items {
            try Task.checkCancellation()
            let destination = directory.appendingPathComponent(item.filename)
            if fm.fileExists(atPath: destination.path), memo.fileMatches(destination, item.digest) {
                try Task.checkCancellation()
                continue
            }
            // Remove an invalid or partial file before re-fetching.
            try? fm.removeItem(at: destination)
            try await download(item, to: destination, in: directory, progress: progress, fm: fm)
        }
    }

    // MARK: - Pruning

    private func prune(_ directory: URL, keeping required: Set<String>, fm: FileManager) throws {
        let contents: [URL]
        do {
            // No `.skipsHiddenFiles`: the staging files this pruner must
            // reclaim are dot-prefixed (hidden) by design.
            contents = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch {
            // A directory we just created should be enumerable; treat a failure
            // here as fatal so pruning is never silently skipped.
            throw {Engine}NetworkDownloadError.fileSystem(
                "could not enumerate \(directory.path): \(error.localizedDescription)"
            )
        }

        for url in contents {
            let name = url.lastPathComponent

            // Orphaned staging files. In-process cleanup is a `defer` in
            // download(), so a crash or kill during the verify/install window
            // (which includes hashing a net of tens of megabytes) orphans the
            // file forever. Any `.part` present NOW is from a dead run: live
            // staging files exist only during a download, and downloads start
            // strictly after this prune. The three-piece match is exact to the
            // staging scheme, so no unrelated hidden file is touched.
            if name.hasPrefix(".\(netPrefix)"), name.contains(".nnue."), name.hasSuffix(".part") {
                try? fm.removeItem(at: url)
                continue
            }

            // Stale nets from an earlier engine version, by the engine's name
            // shape; every other file is left alone.
            guard name.hasPrefix(netPrefix), name.contains("-"), name.hasSuffix(".nnue") else { continue }
            if !required.contains(name) {
                try? fm.removeItem(at: url)
            }
        }
    }

    // MARK: - Downloading

    private func download(
        _ item: {Engine}NetworkDownloadItem,
        to destination: URL,
        in directory: URL,
        progress: (@Sendable (String, Int64, Int64) -> Void)?,
        fm: FileManager
    ) async throws {
        var lastFailure: {Engine}NetworkSourceFailure?

        for source in item.sources {
            let staged: URL
            do {
                staged = try await stage(item, from: source, in: directory, progress: progress)
            } catch let failure as {Engine}NetworkSourceFailure {
                lastFailure = failure
                continue  // a source failure: try the next source
            }
            // Cancellation and filesystem errors propagate from stage().
            defer { try? fm.removeItem(at: staged) }
            try Task.checkCancellation()

            // Verify the staged bytes directly (no memo: this name is about to
            // disappear), then install them.
            guard {Engine}VerifiedNetworkMemo.fileMatches(staged, item.digest) else {
                lastFailure = .checksumMismatch
                continue
            }
            try Task.checkCancellation()

            try? fm.removeItem(at: destination)
            do {
                try fm.moveItem(at: staged, to: destination)
            } catch {
                throw {Engine}NetworkDownloadError.fileSystem(
                    "could not install \(item.filename): \(error.localizedDescription)"
                )
            }
            // A rename does not change the bytes that just matched; record the
            // installed file so the engine's preflight does not hash it again.
            memo.recordVerified(destination, item.digest)
            return
        }

        throw {Engine}NetworkDownloadError.allSourcesFailed(
            filename: item.filename,
            last: lastFailure ?? .transport(URLError(.unsupportedURL))
        )
    }

    /// Fetch `item` from `source` into a staging file beside the destination
    /// and return the staging URL; the caller verifies and installs it. THIS
    /// layer owns the transport-independent policy (staging-file naming,
    /// cancellation, the HTTP-status gate, cleanup on failure, progress) so
    /// every transport gets identical semantics.
    private func stage(
        _ item: {Engine}NetworkDownloadItem,
        from source: URL,
        in directory: URL,
        progress: (@Sendable (String, Int64, Int64) -> Void)?
    ) async throws -> URL {
        // A hidden `.part` alongside the final file, so the install move stays
        // on one volume.
        let staging = directory.appendingPathComponent(".\(item.filename).\(UUID().uuidString).part")
        try Task.checkCancellation()

        // A failed transfer must never leak a staging file, whatever the
        // transport did before throwing.
        let response: URLResponse
        do {
            response = try await transport(source, staging)
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: staging)
            throw CancellationError()
        } catch let error as {Engine}NetworkDownloadError {
            try? FileManager.default.removeItem(at: staging)
            throw error
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw {Engine}NetworkSourceFailure.transport(error)
        }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: staging)
            throw {Engine}NetworkSourceFailure.httpStatus(http.statusCode)
        }

        // Coarse progress: without a URLSessionDownloadDelegate there are no
        // byte-by-byte counts, so report completion only. -1 means unknown.
        if let progress {
            let total = response.expectedContentLength > 0 ? response.expectedContentLength : -1
            progress(item.filename, max(total, 0), total)
        }
        return staging
    }
}

// MARK: - The production transport

/// Cancellation bridge for the callback-based URLSession API. Parent-task
/// cancellation can race task creation, so the state and task reference share
/// one lock.
private final class {Engine}DownloadTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var cancellationRequested = false

    func installAndResume(_ task: URLSessionDownloadTask) {
        lock.lock()
        self.task = task
        let shouldCancel = cancellationRequested
        lock.unlock()

        task.resume()
        if shouldCancel { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancellationRequested = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    var wasCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancellationRequested
    }
}

enum {Engine}URLSessionTransport {
    /// The one production transport. A `static let` is initialised on first
    /// use, so the URLSession exists only once a download is actually needed,
    /// and is shared by every loader instead of being built per loader.
    static let shared: {Engine}NetworkTransport = make(URLSession(configuration: .ephemeral))

    /// URLSession's download-to-disk path, NOT the `bytes(from:)` async byte
    /// stream, which would iterate once per byte of a net of tens of megabytes.
    ///
    /// Implemented with `URLSession.downloadTask(with:completionHandler:)`
    /// bridged through `withCheckedThrowingContinuation` so the floor stays at
    /// iOS 13 / macOS 10.15 (the async `download(from:)` is iOS 15 / macOS 12).
    ///
    /// CRITICAL temp-file lifetime: the completion handler is handed a URL in
    /// the system temp dir that the OS DELETES the instant the handler returns.
    /// So the handler SYNCHRONOUSLY relocates that file to the caller's stable
    /// `stagingURL` before resuming the continuation.
    static func make(_ session: URLSession) -> {Engine}NetworkTransport {
        { url, stagingURL in
            let taskBox = {Engine}DownloadTaskBox()
            return try await withTaskCancellationHandler(operation: {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URLResponse, Error>) in
                    let task = session.downloadTask(with: url) { downloadedURL, response, error in
                        // Transport-level failure (no file produced). A cancel
                        // surfaces here as NSURLErrorCancelled; report it as
                        // CancellationError so the caller can tell a caller
                        // decision apart from a source failure.
                        if let error {
                            continuation.resume(throwing: taskBox.wasCancelled ? CancellationError() : error)
                            return
                        }
                        guard let downloadedURL, let response else {
                            continuation.resume(throwing: URLError(.badServerResponse))
                            return
                        }

                        // RELOCATE NOW, before this handler returns. Move first
                        // (fast, same volume); copy if the system temp dir is
                        // on another volume than the staging directory.
                        let fm = FileManager.default
                        try? fm.removeItem(at: stagingURL)
                        do {
                            do {
                                try fm.moveItem(at: downloadedURL, to: stagingURL)
                            } catch {
                                try fm.copyItem(at: downloadedURL, to: stagingURL)
                            }
                        } catch {
                            continuation.resume(throwing: {Engine}NetworkDownloadError.fileSystem(
                                "could not stage download for \(url.lastPathComponent): \(error.localizedDescription)"
                            ))
                            return
                        }
                        continuation.resume(returning: response)
                    }
                    taskBox.installAndResume(task)
                }
            }, onCancel: {
                taskBox.cancel()
            })
        }
    }
}
