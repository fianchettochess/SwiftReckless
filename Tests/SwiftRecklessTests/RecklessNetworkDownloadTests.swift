//
//  RecklessNetworkDownloadTests.swift
//  SwiftRecklessTests
//
//  The engine-neutral provisioner behind `ensure(in:progress:)`: pruning,
//  staging, verification, install, fallback and cancellation. ENGINE TWIN
//  (Tools/check-engine-twins.py): the sibling engine package runs this same
//  suite. NOTHING here touches the real network: every transport is an
//  in-process closure, and every net is synthetic.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import SwiftReckless
@testable import SwiftRecklessNetworkDownload

@Suite("Net provisioning (engine twin, hermetic)")
struct RecklessNetworkDownloadTests {

    private static let content = Data("engine-twin-provisioning-fixture".utf8)
    private static let primary = URL(string: "https://invalid.example/primary/net")!
    private static let fallback = URL(string: "https://invalid.example/fallback/net")!

    /// A net whose pinned digest really matches `content`, offered by two
    /// sources in order.
    private static var item: RecklessNetworkDownloadItem {
        let hex = sha256Hex(content)
        return RecklessNetworkDownloadItem(
            filename: "test-\(hex.prefix(8)).nnue",
            digest: RecklessNetworkDigest(full: hex, prefix: String(hex.prefix(8))),
            sources: [primary, fallback]
        )
    }

    /// A well-formed net no bytes can hash to.
    private static let absent = RecklessNetworkDownloadItem(
        filename: "test-00000000.nnue",
        digest: RecklessNetworkDigest(full: String(repeating: "0", count: 64), prefix: "00000000"),
        sources: [primary, fallback]
    )

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("net-provisioning-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Every `.part` staging file in `dir` (hidden files included).
    private func partFiles(in dir: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasSuffix(".part") }
    }

    private func provisioner(
        _ items: [RecklessNetworkDownloadItem],
        memo: RecklessVerifiedNetworkMemo = RecklessVerifiedNetworkMemo(),
        transport: @escaping RecklessNetworkTransport
    ) -> RecklessNetworkProvisioner {
        RecklessNetworkProvisioner(netPrefix: "test-", items: items, transport: transport, memo: memo)
    }

    /// Writes `body` to the staging file and answers `status`, like a
    /// finished transfer.
    private func serving(
        _ body: @escaping @Sendable (URL) -> Data, status: @escaping @Sendable (URL) -> Int = { _ in 200 },
        spy: TransportSpy
    ) -> RecklessNetworkTransport {
        { url, staging in
            spy.record(url: url, stagingURL: staging)
            let data = body(url)
            try data.write(to: staging)
            return HTTPURLResponse(
                url: url, statusCode: status(url), httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(data.count)"]
            )!
        }
    }

    /// Records the call, then parks until the surrounding task is cancelled,
    /// as the production transport reports a cancelled transfer. Never writes
    /// the staging file, like a transfer whose bytes never finished.
    private func parking(spy: TransportSpy) -> RecklessNetworkTransport {
        { url, staging in
            spy.record(url: url, stagingURL: staging)
            try await Task.sleep(nanoseconds: 3_600_000_000_000)
            Issue.record("parking transport was never cancelled")
            throw URLError(.badServerResponse)
        }
    }

    // MARK: - Cancellation

    /// GATES: cancellation before the download path starts nothing.
    /// HOW IT COULD BREAK: the leading cancellation checks are dropped.
    /// WHAT THE USER LOSES: a cancelled first launch still starts a large
    /// download.
    @Test("a pre-cancelled ensure throws CancellationError before any transport call or staging file")
    func preCancelledEnsureNeverTouchesTransportOrDisk() async throws {
        let spy = TransportSpy()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let provisioner = provisioner([Self.absent], transport: parking(spy: spy))

        let task = Task {
            // Enter `ensure` only after cancellation has landed.
            while !Task.isCancelled { await Task.yield() }
            try await provisioner.ensure(in: dir, progress: nil)
        }
        task.cancel()

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(spy.requestedURLs.isEmpty, "no download may start after cancellation")
        #expect(partFiles(in: dir).isEmpty)
    }

    /// GATES: cancelling mid-transfer is a caller decision, not a source
    /// failure. HOW IT COULD BREAK: CancellationError is caught as a source
    /// failure and the next source starts. WHAT THE USER LOSES: a cancelled
    /// download that silently restarts from the fallback, and leaked staging.
    @Test("cancelling mid-download throws CancellationError, leaves nothing behind, and never tries the next source")
    func cancelDuringDownloadCleansUpAndSkipsFallback() async throws {
        let spy = TransportSpy()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let provisioner = provisioner([Self.absent], transport: parking(spy: spy))

        let task = Task { try await provisioner.ensure(in: dir, progress: nil) }
        // Wait (bounded by polls, not time) until the first source is in flight.
        for _ in 0..<2_000 where spy.requestedURLs.isEmpty {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(spy.requestedURLs.count == 1, "the download should be in flight")
        task.cancel()

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(spy.requestedURLs == [Self.primary], "cancellation must not advance to the next source")
        #expect(partFiles(in: dir).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(Self.absent.filename).path))
    }

    // MARK: - Install

    /// GATES: a download is staged beside the destination, verified, moved in,
    /// and recorded so the engine's preflight does not hash it again.
    /// HOW IT COULD BREAK: staging moves to another volume, the `.part` leaks,
    /// or the post-install record is dropped (as it once was in one twin).
    /// WHAT THE USER LOSES: leaked tens of megabytes per download, or a second
    /// full hash of a fresh net on the first engine start.
    @Test("a successful download stages beside the net, installs it, cleans up and records it")
    func successfulDownloadInstallsAndRecords() async throws {
        let spy = TransportSpy()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let memo = RecklessVerifiedNetworkMemo()
        let reports = ProgressLog()
        let provisioner = provisioner([Self.item], memo: memo, transport: serving({ _ in Self.content }, spy: spy))

        try await provisioner.ensure(in: dir) { file, bytes, total in reports.append(file, bytes, total) }

        let installed = dir.appendingPathComponent(Self.item.filename)
        #expect(try Data(contentsOf: installed) == Self.content)
        #expect(spy.requestedURLs == [Self.primary], "a first-source success must not touch the fallback")
        let staging = try #require(spy.stagingURLs.first)
        #expect(staging.deletingLastPathComponent().path == dir.path, "staging must share the net's volume")
        #expect(staging.lastPathComponent.hasPrefix(".\(Self.item.filename)."))
        #expect(staging.lastPathComponent.hasSuffix(".part"))
        #expect(partFiles(in: dir).isEmpty)
        #expect(reports.entries == ["\(Self.item.filename) \(Self.content.count)/\(Self.content.count)"])

        #expect(memo.fileMatches(installed, Self.item.digest))
        #expect(memo.hashCount == 0, "the installed net was hashed again")
    }

    /// GATES: bad bytes from one source fall back to the next, and only
    /// verified bytes are installed. HOW IT COULD BREAK: a mismatch aborts the
    /// whole ensure, or the unverified staging file is installed.
    /// WHAT THE USER LOSES: a mirror serving a stand-in (an LFS pointer, an
    /// error page with HTTP 200) blocks the engine, or worse, installs it.
    @Test("a checksum mismatch from one source falls back to the next")
    func mismatchFallsBackToNextSource() async throws {
        let spy = TransportSpy()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let provisioner = provisioner([Self.item], transport: serving(
            { url in url == Self.primary ? Data("not the net".utf8) : Self.content }, spy: spy
        ))

        try await provisioner.ensure(in: dir, progress: nil)

        #expect(spy.requestedURLs == [Self.primary, Self.fallback])
        #expect(try Data(contentsOf: dir.appendingPathComponent(Self.item.filename)) == Self.content)
        #expect(partFiles(in: dir).isEmpty)
    }

    /// GATES: when every source fails, the error names the net and the last
    /// source's reason, a corrupt existing copy is gone, and later nets are
    /// not attempted. HOW IT COULD BREAK: the corrupt file is kept, the HTTP
    /// gate is lost, or the loop carries on. WHAT THE USER LOSES: a damaged
    /// net that stays on disk, or a misleading error.
    @Test("when every source fails, ensure throws the last failure and removes the corrupt copy")
    func everySourceFailing() async throws {
        let spy = TransportSpy()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let corrupt = dir.appendingPathComponent(Self.item.filename)
        try Data("these-are-not-the-right-bytes".utf8).write(to: corrupt)
        let provisioner = provisioner([Self.item, Self.absent], transport: serving(
            { _ in Data("<html>gone</html>".utf8) }, status: { _ in 404 }, spy: spy
        ))

        do {
            try await provisioner.ensure(in: dir, progress: nil)
            Issue.record("ensure must fail when every source fails")
        } catch RecklessNetworkDownloadError.allSourcesFailed(filename: let filename, last: .httpStatus(let status)) {
            #expect(filename == Self.item.filename)
            #expect(status == 404)
        }
        #expect(spy.requestedURLs == [Self.primary, Self.fallback], "the next net must not be attempted")
        #expect(!FileManager.default.fileExists(atPath: corrupt.path))
        #expect(partFiles(in: dir).isEmpty, "an error body must not stay staged")
    }

    // MARK: - Pruning

    /// GATES: the prune pass removes stale nets of this engine's name shape and
    /// orphaned staging files, and nothing else; a valid net is kept without a
    /// transfer, on every call. HOW IT COULD BREAK: the staging match widens
    /// or narrows, or the name shape stops being honoured.
    /// WHAT THE USER LOSES: an orphaned staging file per crashed download, a
    /// stale net per upgrade, or a deleted file that was not ours.
    @Test("prunes stale nets and orphaned staging files, keeps the valid net and bystanders")
    func prunesStaleAndOrphanedFilesOnly() async throws {
        let spy = TransportSpy()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        let valid = dir.appendingPathComponent(Self.item.filename)
        try Self.content.write(to: valid)

        let removed = [
            "test-deadbeef.nnue",
            ".\(Self.item.filename).\(UUID().uuidString).part",
            ".test-deadbeef.nnue.\(UUID().uuidString).part",
        ].map { dir.appendingPathComponent($0) }
        let kept = [".unrelated-hidden", "notes.txt", "other-deadbeef.nnue", "test.nnue"]
            .map { dir.appendingPathComponent($0) }
        for url in removed + kept { try Data("x".utf8).write(to: url) }

        let provisioner = provisioner([Self.item], transport: serving({ _ in Self.content }, spy: spy))
        try await provisioner.ensure(in: dir, progress: nil)
        try await provisioner.ensure(in: dir, progress: nil)

        #expect(spy.requestedURLs.isEmpty, "a present, valid net must never be downloaded")
        #expect(try Data(contentsOf: valid) == Self.content)
        for url in removed { #expect(!fm.fileExists(atPath: url.path), "\(url.lastPathComponent) should be pruned") }
        for url in kept { #expect(fm.fileExists(atPath: url.path), "\(url.lastPathComponent) must be untouched") }
    }
}

/// Thread-safe log of progress reports, as "file bytes/total".
private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []

    func append(_ file: String, _ bytes: Int64, _ total: Int64) {
        lock.lock()
        defer { lock.unlock() }
        log.append("\(file) \(bytes)/\(total)")
    }

    var entries: [String] {
        lock.lock()
        defer { lock.unlock() }
        return log
    }
}
