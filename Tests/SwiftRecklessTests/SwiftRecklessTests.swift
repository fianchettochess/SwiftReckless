import Testing
import Foundation
// HTTPURLResponse lives here on Linux and Windows (swift-corelibs-foundation).
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
// SHA-256 for the fixture hashing assertion lives in TestSHA256.swift, which
// mirrors the loader's seam. swift-crypto was dropped from this package (see
// Package.swift); importing `Crypto` here is what broke the non-Apple build.
@testable import SwiftReckless
@testable import SwiftRecklessNetworkDownload
// Imported directly so the backend test can compare the Swift report against
// the C bridge's own answer rather than against itself.
import CReckless

// ─────────────────────────────────────────────────────────────────────────────
// Suite 1 — Offline / pure-logic (always run, no engine, no net)
// ─────────────────────────────────────────────────────────────────────────────

/// A synthetic net on disk whose pinned full SHA-256 really matches its bytes,
/// named the way the loader names nets, in a directory of its own.
private struct SyntheticNet {
    let directory: URL
    let content: Data
    let net: RecklessNetworkLoader.Network
    var file: URL { directory.appendingPathComponent(net.filename) }

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("reckless-preflight-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        content = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        let sha = sha256Hex(content)
        net = RecklessNetworkLoader.Network(
            filename: "v54-\(String(sha.prefix(8))).nnue",
            sha256: sha,
            downloadURL: URL(string: "https://invalid.example/never-fetched")!
        )
        try content.write(to: directory.appendingPathComponent(net.filename))
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}

/// A transport for tests whose net is present and valid: any call is a
/// failure, and nothing can reach the real network.
private let offlineTransport: RecklessNetworkTransport = { url, _ in
    Issue.record("unexpected download of \(url)")
    throw URLError(.notConnectedToInternet)
}

@Suite("RecklessNetworkLoader offline tests")
struct NetworkLoaderTests {

    @Test("Network spec is the pinned v54 net")
    func networkSpec() {
        let net = RecklessNetworkLoader.network
        #expect(net.filename == "v54-5478683c.nnue")
        #expect(net.shaPrefix == "5478683c")
        #expect(net.sha256 == "5478683cb1bababde29ae8f29468a99846726548fc6a0ed54cac40ab6d38efbf")
        #expect(net.downloadURL.scheme == "https")
    }

    @Test("Filename encodes the SHA-256 prefix")
    func filenameEncodesSHA() {
        let net = RecklessNetworkLoader.network
        let parts = net.filename.replacingOccurrences(of: ".nnue", with: "").split(separator: "-")
        #expect(parts.count == 2)
        #expect(String(parts[1]) == net.shaPrefix)
        #expect(net.sha256.hasPrefix(net.shaPrefix))
    }

    @Test("Engine init returns nil when the net is absent")
    func initNilWithoutNet() {
        // A directory that cannot contain the net → init? must fail gracefully.
        let empty = FileManager.default.temporaryDirectory
            .appendingPathComponent("reckless-empty-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        #expect(RecklessEngine(networkDirectory: empty) == nil)
    }

    // ensure() stages downloads at a hidden `.<net>.<UUID>.part` in the net
    // directory; in-process cleanup is only a `defer`, so a crash/kill during
    // the verify/install window orphans the file forever unless a pruning
    // sweep reclaims it. The sweep itself is the engine twin (gated by
    // RecklessNetworkDownloadTests); this gates the Reckless data it is given:
    // the `v…-….nnue` name shape. Hermetic: the injected synthetic net is
    // present+valid, so ensure() never reaches its download path.
    @Test("ensure prunes orphaned .part staging files and stale nets, keeps the valid net and bystanders")
    func prunesOrphanedStagingAndStaleNets() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("reckless-prune-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default

        // A synthetic net whose pinned SHA-256 really matches the fixture.
        let content = Data("swiftreckless-synthetic-net".utf8)
        let sha = sha256Hex(content)
        let net = RecklessNetworkLoader.Network(
            filename: "v54-\(String(sha.prefix(8))).nnue",
            sha256: sha,
            downloadURL: URL(string: "https://invalid.example/never-fetched")!
        )
        let validURL = dir.appendingPathComponent(net.filename)
        try content.write(to: validURL)

        // Orphaned staging files, named exactly as ensure() stages them —
        // one for the current net, one from a previous version's crashed run.
        let orphanCurrent = dir.appendingPathComponent(
            ".\(net.filename).\(UUID().uuidString).part"
        )
        let orphanOld = dir.appendingPathComponent(
            ".v53-deadbeef.nnue.\(UUID().uuidString).part"
        )
        try Data("half-downloaded".utf8).write(to: orphanCurrent)
        try Data("half-downloaded".utf8).write(to: orphanOld)

        // A stale net from a previous Reckless version, and bystanders the
        // sweep must never touch.
        let staleNet = dir.appendingPathComponent("v53-deadbeef.nnue")
        let hiddenBystander = dir.appendingPathComponent(".unrelated-hidden")
        let notes = dir.appendingPathComponent("notes.txt")
        try Data("stale".utf8).write(to: staleNet)
        try Data("keep me".utf8).write(to: hiddenBystander)
        try Data("keep me too".utf8).write(to: notes)

        let installed = try await RecklessNetworkLoader(network: net)
            .ensure(in: dir, progress: nil, transport: offlineTransport)

        #expect(installed == validURL)
        #expect(fm.fileExists(atPath: validURL.path), "the valid net must be kept")
        #expect(!fm.fileExists(atPath: orphanCurrent.path),
                "orphaned .part staging file for the current net must be pruned")
        #expect(!fm.fileExists(atPath: orphanOld.path),
                "orphaned .part staging file from a previous version must be pruned")
        #expect(!fm.fileExists(atPath: staleNet.path),
                "a stale previous-version net must be pruned")
        #expect(fm.fileExists(atPath: hiddenBystander.path),
                "unrelated hidden files must be untouched")
        #expect(fm.fileExists(atPath: notes.path), "non-net files must be untouched")
        #expect(try Data(contentsOf: validURL) == content, "the kept net's bytes are undisturbed")
    }

    /// GATES: the engine preflight refuses a net whose bytes are damaged but
    /// whose name and size are right (Fianchetto-b32.166).
    /// HOW IT COULD BREAK BY ACCIDENT: the preflight slides back to a presence
    /// or size check, or compares only the 8-hex filename prefix — each is a
    /// one-line "simplification" and each accepts this file.
    /// WHAT THE USER WOULD LOSE: a bit-rotted net loads without error and
    /// plays and annotates plausibly but wrongly, with nothing to say so.
    @Test("the preflight refuses a net of the right size with one flipped byte")
    func preflightRefusesCorruptNetOfCorrectSize() throws {
        let fixture = try SyntheticNet()
        defer { fixture.remove() }
        let loader = RecklessNetworkLoader(network: fixture.net, memo: RecklessVerifiedNetworkMemo())
        // Both files get the same whole-second date, as a coarse-timestamp
        // filesystem would give them, so this test behaves the same everywhere.
        let stamp: [FileAttributeKey: Any] = [.modificationDate: Date(timeIntervalSinceReferenceDate: 700_000_000)]
        try FileManager.default.setAttributes(stamp, ofItemAtPath: fixture.file.path)

        #expect(loader.requiredNetworkSatisfied(in: fixture.directory), "the intact net must pass")

        // A FRESH memo for the damaged file: the first memo already holds the
        // intact file's path|size|mtime, and on a filesystem with coarse
        // timestamps (Linux before 6.13, NTFS) a same-size rewrite can keep
        // that identity. That is the memo's documented limit, not what this
        // test is about; here the question is whether the hash refuses it.
        var damaged = fixture.content
        damaged[damaged.count / 2] ^= 0x01
        try damaged.write(to: fixture.file)
        try FileManager.default.setAttributes(stamp, ofItemAtPath: fixture.file.path)
        #expect(try Data(contentsOf: fixture.file).count == fixture.content.count)
        let fresh = RecklessNetworkLoader(network: fixture.net, memo: RecklessVerifiedNetworkMemo())
        #expect(!fresh.requiredNetworkSatisfied(in: fixture.directory),
                "a same-size net with one flipped bit must be refused")

        try FileManager.default.removeItem(at: fixture.file)
        #expect(!loader.requiredNetworkSatisfied(in: fixture.directory), "an absent net must be refused")
    }

    /// GATES: repeated engine creation does not rehash an unchanged net.
    /// HOW IT COULD BREAK BY ACCIDENT: the memo lookup is dropped or its key
    /// stops matching itself (a path spelled two ways, a digest cased two
    /// ways), and every preflight silently reads the whole file again.
    /// WHAT THE USER WOULD LOSE: seconds, or on hosts without CryptoKit
    /// minutes, on every engine start — including each respawn after the app
    /// sheds the engine in the background.
    @Test("a net that already matched is not hashed again")
    func matchedNetIsHashedOnce() throws {
        let fixture = try SyntheticNet()
        defer { fixture.remove() }
        let memo = RecklessVerifiedNetworkMemo()
        let loader = RecklessNetworkLoader(network: fixture.net, memo: memo)

        #expect(loader.requiredNetworkSatisfied(in: fixture.directory))
        #expect(loader.requiredNetworkSatisfied(in: fixture.directory))
        #expect(memo.hashCount == 1, "an unchanged, already-verified net was hashed \(memo.hashCount) times")
    }

    /// GATES: a net installed by `ensure` is not hashed again by the engine
    /// preflight that follows. HOW IT COULD BREAK: the post-install record is
    /// dropped, or keyed on the staging name instead of the installed one.
    /// WHAT THE USER WOULD LOSE: a second full read of a fresh 60 MB download
    /// on the first engine start (minutes without CryptoKit).
    @Test("a net ensure just downloaded is not hashed again by the preflight")
    func downloadedNetIsRecordedAfterInstall() async throws {
        let fixture = try SyntheticNet()
        defer { fixture.remove() }
        try FileManager.default.removeItem(at: fixture.file)
        let content = fixture.content
        let memo = RecklessVerifiedNetworkMemo()
        let loader = RecklessNetworkLoader(network: fixture.net, memo: memo)

        _ = try await loader.ensure(in: fixture.directory, progress: nil, transport: { url, staging in
            try content.write(to: staging)
            return HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        })
        #expect(loader.requiredNetworkSatisfied(in: fixture.directory))
        #expect(memo.hashCount == 0, "the installed net was hashed \(memo.hashCount) more time(s)")
    }

    // Fianchetto-k34ji. Gates: `.trustedSignedBundle` skips the ~60 MB hash
    // only when the file has the pinned size, and `.full` (and any net
    // without a pinned size) still hashes. How it breaks by accident: the
    // mode check inverts or the size compare is dropped, so either every
    // launch re-hashes (the latency the mode exists to remove) or a
    // downloaded, damaged net is accepted (wrong evaluations everywhere).
    @Test(
        "trusted-bundle verification checks size instead of hashing; full still hashes",
        arguments: [
            // (pinned size offset, verification, expected result, expected hashes)
            (Optional(0), RecklessNetworkVerification.trustedSignedBundle, true, 0),
            (Optional(1), .trustedSignedBundle, false, 0),
            (nil, .trustedSignedBundle, false, 1),
            (Optional(0), .full, false, 1),
        ] as [(Int?, RecklessNetworkVerification, Bool, Int)]
    )
    func trustedBundleVerification(
        sizeOffset: Int?, verification: RecklessNetworkVerification, expected: Bool, hashes: Int
    ) throws {
        let fixture = try SyntheticNet()
        defer { fixture.remove() }
        // Same size, one flipped byte: only a hash can tell.
        var damaged = fixture.content
        damaged[damaged.count / 2] ^= 0x01
        try damaged.write(to: fixture.file)

        let net = RecklessNetworkLoader.Network(
            filename: fixture.net.filename,
            sha256: fixture.net.sha256,
            downloadURL: fixture.net.downloadURL,
            byteCount: sizeOffset.map { fixture.content.count + $0 }
        )
        let memo = RecklessVerifiedNetworkMemo()
        let loader = RecklessNetworkLoader(network: net, memo: memo)
        #expect(loader.requiredNetworkSatisfied(in: fixture.directory, verification: verification) == expected)
        #expect(memo.hashCount == hashes)
    }

    /// GATES: the public errors of Reckless's `ensure` keep their meaning now
    /// that the transfer runs in the engine-neutral provisioner: a bad
    /// download is `checksumMismatch`, a failed transfer or HTTP status is
    /// `downloadFailed`, and only the one pinned URL is ever asked.
    /// HOW IT COULD BREAK: the wrapper's mapping of the provisioner's failure
    /// is reordered or collapsed. WHAT THE USER WOULD LOSE: an app that tells
    /// "corrupt download" from "offline" (retry vs. report) gets the wrong one.
    @Test(
        "ensure maps a failed download onto the public LoaderError",
        arguments: ["mismatch", "http", "offline"]
    )
    func downloadFailuresMapToLoaderError(_ failure: String) async throws {
        let fixture = try SyntheticNet()
        defer { fixture.remove() }
        try FileManager.default.removeItem(at: fixture.file)
        let spy = TransportSpy()
        let loader = RecklessNetworkLoader(network: fixture.net, memo: RecklessVerifiedNetworkMemo())

        do {
            _ = try await loader.ensure(in: fixture.directory, progress: nil, transport: { url, staging in
                spy.record(url: url, stagingURL: staging)
                if failure == "offline" { throw URLError(.notConnectedToInternet) }
                try Data("not the net".utf8).write(to: staging)
                let status = failure == "http" ? 503 : 200
                return HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            })
            Issue.record("ensure must fail")
        } catch let error as RecklessNetworkLoader.LoaderError {
            switch (failure, error) {
            case ("mismatch", .checksumMismatch(let name)):
                #expect(name == fixture.net.filename)
            case ("http", .downloadFailed(let message)):
                #expect(message == "\(fixture.net.filename): HTTP 503")
            case ("offline", .downloadFailed(let message)):
                #expect(message.hasPrefix("\(fixture.net.filename): "))
            default:
                Issue.record("\(failure) mapped to \(error)")
            }
        }
        #expect(spy.requestedURLs == [fixture.net.downloadURL])
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Suite 1b — Backend reporting (always runs, no engine, no net)
// ─────────────────────────────────────────────────────────────────────────────
// The stub backend is a supported configuration; an UNDETECTED stub backend is
// the bug this package refuses to ship. These tests hold the reporting honest.

@Suite("Reckless backend reporting")
struct RecklessBackendTests {

    @Test("current mirrors the C bridge's compile-time report")
    func currentMirrorsBridge() {
        #expect((RecklessBackend.current == .stub) == (rk_backend_is_stub() != 0))
        #expect(RecklessBackend.isEngineAvailable == (RecklessBackend.current == .real))
    }

    // A recorded skip on a real link, never a silent pass (the trait, not a
    // `#require` guard: a guard would fail the run on every real build).
    @Test(
        "a stub build cannot start an engine, whatever the net directory holds",
        .enabled(if: RecklessBackend.current == .stub, "only meaningful on a stub link")
    )
    func stubBuildNeverStarts() throws {
        // Point at the real staged dev net if the developer has one: on a stub
        // build even a perfectly provisioned directory must still fail, which
        // is exactly why the failure needs a name of its own.
        let netDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("rust/networks", isDirectory: true)
        #expect(RecklessEngine(networkDirectory: netDir) == nil)
    }

    // CI's contract test. A build pipeline knows which backend it MEANT to
    // produce; without this, "Linux built green" is equally consistent with
    // "linked the real archive" and "silently linked stubs" — and the second
    // is the failure this whole design targets. Set
    // SWIFTRECKLESS_EXPECT_BACKEND=real|stub in any job that has an opinion.
    @Test(
        "linked backend matches SWIFTRECKLESS_EXPECT_BACKEND",
        .enabled(
            if: ProcessInfo.processInfo.environment["SWIFTRECKLESS_EXPECT_BACKEND"] != nil,
            "set SWIFTRECKLESS_EXPECT_BACKEND=real|stub to assert the link"
        )
    )
    func matchesDeclaredExpectation() throws {
        let raw = try #require(ProcessInfo.processInfo.environment["SWIFTRECKLESS_EXPECT_BACKEND"])
        let expected = try #require(
            RecklessBackend(rawValue: raw),
            "SWIFTRECKLESS_EXPECT_BACKEND must be exactly 'real' or 'stub', got '\(raw)'"
        )
        #expect(RecklessBackend.current == expected,
                "build linked the \(RecklessBackend.current) backend but the job declared \(expected)")
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Suite 2 — Engine smoke (net-guarded; runs by default when the net is staged)
// ─────────────────────────────────────────────────────────────────────────────
// Serialized so each test controls exactly which engines overlap (the
// concurrency tests below create their own overlap on purpose). Guarded on the
// gitignored dev net.

@Suite("RecklessEngine smoke", .serialized)
struct RecklessEngineSmokeTests {

    /// The gitignored dev net at <package>/rust/networks/, if present.
    private static var stagedNetDir: URL? {
        let dir = URL(fileURLWithPath: #filePath)   // .../Tests/SwiftRecklessTests/ThisFile.swift
            .deletingLastPathComponent()            // SwiftRecklessTests
            .deletingLastPathComponent()            // Tests
            .deletingLastPathComponent()            // package root
            .appendingPathComponent("rust/networks", isDirectory: true)
        let net = dir.appendingPathComponent(RecklessNetworkLoader.network.filename)
        return FileManager.default.fileExists(atPath: net.path) ? dir : nil
    }

    /// True when this build intentionally links the host no-op stubs. A
    /// developer may still have the ignored net staged locally, which must not
    /// turn a stub configuration into a false integration failure.
    ///
    /// This used to be inferred from `os(macOS) && SWIFTRECKLESS_FORCE_SOURCE_BUILD`
    /// — a guess about the build, made from the environment. It is now the
    /// build's own report (`rk_backend_is_stub()`), which is exact on every
    /// platform and stays correct for the desktop arm, where the same env var
    /// can mean either backend depending on whether an archive was supplied.
    private static var isForcedSourceStubBuild: Bool {
        RecklessBackend.current == .stub
    }

    /// Wait for a matching line; true if one arrives before the timeout.
    /// Lines before the match are consumed. A timeout leaves the engine's
    /// output stream and the lines already buffered intact.
    private func awaitLine(_ engine: RecklessEngine, timeout: Duration,
                           where pred: @escaping @Sendable (String) -> Bool) async -> Bool {
        await Self.lines(from: engine, timeout: timeout, until: pred) != nil
    }

    // A RECORDED skip, never a silent pass: this is the package's only
    // real-engine test, and its old body early-returned green both when the
    // gitignored net wasn't staged (every CI/fresh checkout) and on the
    // forced-source macOS arm — a suite run could show 100% pass with zero
    // engine code executed. `.enabled(if:)` (the mechanism the sibling
    // SwiftStockfish suite uses) makes the not-run state visible as a skip.
    @Test(
        "uci → uciok, isready → readyok, go → bestmove, end-to-end",
        .enabled(
            if: RecklessEngineSmokeTests.stagedNetDir != nil
                && !RecklessEngineSmokeTests.isForcedSourceStubBuild,
            "needs the gitignored dev net staged in rust/networks and a real (non-stub) engine link"
        )
    )
    func fullHandshake() async throws {
        let netDir = try #require(Self.stagedNetDir)
        guard let engine = RecklessEngine(networkDirectory: netDir) else {
            Issue.record("RecklessEngine(networkDirectory:) returned nil — net present but engine failed to start")
            return
        }
        defer { engine.shutdown() }

        engine.uci()
        #expect(await awaitLine(engine, timeout: .seconds(10)) { $0 == "uciok" }, "no uciok")

        engine.isReady()
        #expect(await awaitLine(engine, timeout: .seconds(5)) { $0 == "readyok" }, "no readyok")

        engine.send("go depth 1")
        #expect(await awaitLine(engine, timeout: .seconds(30)) { $0.hasPrefix("bestmove") }, "no bestmove")

        // The injected-channel engine must remain command-responsive while
        // its synchronous search loop is running. The ready barrier is
        // deliberately awaited after bestmove: if readyok overtakes the old
        // terminal result, the first matcher consumes it and the second wait
        // fails, exposing stale-output handoff risk in app consumers.
        engine.send("go infinite")
        #expect(await awaitLine(engine, timeout: .seconds(5)) { $0.hasPrefix("info ") },
                "infinite search did not start")
        engine.send("stop")
        engine.isReady()
        #expect(await awaitLine(engine, timeout: .seconds(2)) { $0.hasPrefix("bestmove") },
                "stop did not terminate the active search promptly")
        #expect(await awaitLine(engine, timeout: .seconds(2)) { $0 == "readyok" },
                "post-stop readyok did not follow the old bestmove")

        engine.shutdown()
        engine.shutdown() // idempotent
        engine.send("isready") // safe no-op after teardown

        // Shutdown must finish `output`, or a consumer's lifetime read loop
        // (FianchettoKit's EngineProbe pump) waits forever on a dead engine.
        // Lines still buffered drain first; then the stream ends.
        let drained = Task {
            var count = 0
            for await _ in engine.output { count += 1 }
            return count
        }
        let ended = await withTaskGroup(of: Bool.self) { group in
            group.addTask { _ = await drained.value; return true }
            group.addTask { try? await Task.sleep(for: .seconds(5)); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        #expect(ended, "output did not finish after shutdown()")
    }

    // The same refusal as the loader test above, through the real entry point
    // and the real 60 MB net: before Fianchetto-b32.166 this file reached the
    // Rust loader, which accepted it, and the engine started.
    @Test(
        "engine init refuses the real net with one flipped byte",
        .enabled(
            if: RecklessEngineSmokeTests.stagedNetDir != nil
                && !RecklessEngineSmokeTests.isForcedSourceStubBuild,
            "needs the gitignored dev net staged in rust/networks and a real (non-stub) engine link"
        )
    )
    func initRefusesDamagedRealNet() throws {
        let source = try #require(Self.stagedNetDir)
            .appendingPathComponent(RecklessNetworkLoader.network.filename)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("reckless-damaged-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var bytes = try Data(contentsOf: source)
        // Past the header, in the weights, where a flip is silent.
        bytes[bytes.count / 2] ^= 0x01
        try bytes.write(to: dir.appendingPathComponent(RecklessNetworkLoader.network.filename))

        let engine = RecklessEngine(networkDirectory: dir)
        engine?.shutdown()
        #expect(engine == nil, "an engine started on a net that fails its pinned SHA-256")
    }

    // Fianchetto-k34ji: the pinned byteCount must be the real net's size, or
    // a signed-bundle app (which opts into `.trustedSignedBundle`) could never
    // start Reckless. Also proves init threads the mode through.
    @Test(
        "a trusted-bundle engine starts on the real net",
        .enabled(
            if: RecklessEngineSmokeTests.stagedNetDir != nil
                && !RecklessEngineSmokeTests.isForcedSourceStubBuild,
            "needs the gitignored dev net staged in rust/networks and a real (non-stub) engine link"
        )
    )
    func trustedBundleEngineStarts() async throws {
        let netDir = try #require(Self.stagedNetDir)
        let engine = try #require(
            RecklessEngine(networkDirectory: netDir, networkVerification: .trustedSignedBundle),
            "the real net failed the pinned byteCount"
        )
        defer { engine.shutdown() }
        engine.isReady()
        #expect(await awaitLine(engine, timeout: .seconds(10)) { $0 == "readyok" })
    }

    // The restart contract (fork swiftreckless-v0.9.1): a clean shutdown of
    // the last engine joins its thread and unloads the ~60 MB net — so a
    // SECOND full lifetime must work, reloading it. This is the
    // package-level guarantee the host app's background engine shed depends
    // on (shed on background, respawn on demand).
    @Test(
        "second engine lifetime after shutdown: fresh handshake and search",
        .enabled(
            if: RecklessEngineSmokeTests.stagedNetDir != nil
                && !RecklessEngineSmokeTests.isForcedSourceStubBuild,
            "needs the gitignored dev net staged in rust/networks and a real (non-stub) engine link"
        )
    )
    func restartAfterShutdown() async throws {
        let netDir = try #require(Self.stagedNetDir)
        guard let first = RecklessEngine(networkDirectory: netDir) else {
            Issue.record("first RecklessEngine lifetime failed to start")
            return
        }
        first.isReady()
        #expect(await awaitLine(first, timeout: .seconds(10)) { $0 == "readyok" },
                "first lifetime never answered readyok")
        // shutdown() is synchronous through rk_destroy: it joins the engine
        // thread before returning, so the slot is free when it returns.
        first.shutdown()

        guard let second = RecklessEngine(networkDirectory: netDir) else {
            Issue.record("second RecklessEngine lifetime was rejected after a clean shutdown")
            return
        }
        defer { second.shutdown() }
        second.uci()
        #expect(await awaitLine(second, timeout: .seconds(10)) { $0 == "uciok" },
                "restarted engine never answered uciok")
        second.isReady()
        #expect(await awaitLine(second, timeout: .seconds(5)) { $0 == "readyok" },
                "restarted engine never answered readyok")
        second.send("go depth 1")
        #expect(await awaitLine(second, timeout: .seconds(30)) { $0.hasPrefix("bestmove") },
                "restarted engine never produced a bestmove")
    }

    /// GATES: Chess960 through the wrapper (Fianchetto-27ge6, full 960 support).
    ///
    /// HOW IT COULD BREAK BY ACCIDENT: a fork rebase or an FFI change stops
    /// forwarding `setoption`, the option is renamed, or the FEN parser loses
    /// Shredder/X-FEN castling rights, so a 960 position loses its castling or
    /// castling is spoken in standard notation (`f1g1`, which in this position
    /// is also a plain king move).
    ///
    /// WHAT THE USER WOULD LOSE: Chess960 games analysed with the wrong rules,
    /// silently: a missed or invented castle changes every evaluation after it.
    ///
    /// Three checks: the engine offers and acknowledges `UCI_Chess960`; it
    /// analyses a real 960 start position given as a Shredder-FEN (`HFhf`) to a
    /// legal move; and in a position given as an X-FEN (`K`) where castling is
    /// the only mate in one, it plays the castle as king-takes-rook (`f1h1`),
    /// and after that castle is applied from the move list the side to move has
    /// no move.
    @Test(
        "Chess960: UCI_Chess960 is offered, a Shredder-FEN start is analysed, castling is king-takes-rook",
        .enabled(
            if: RecklessEngineSmokeTests.stagedNetDir != nil
                && !RecklessEngineSmokeTests.isForcedSourceStubBuild,
            "needs the gitignored dev net staged in rust/networks and a real (non-stub) engine link"
        )
    )
    func chess960() async throws {
        let netDir = try #require(Self.stagedNetDir)
        let engine = try #require(RecklessEngine(networkDirectory: netDir), "engine failed to start")
        defer { engine.shutdown() }

        engine.uci()
        let handshake = try #require(await Self.lines(from: engine, timeout: .seconds(10)) { $0 == "uciok" })
        #expect(handshake.contains("option name UCI_Chess960 type check default false"))

        engine.send("setoption name UCI_Chess960 value true")
        engine.send("ucinewgame")
        engine.isReady()
        let ready = try #require(await Self.lines(from: engine, timeout: .seconds(10)) { $0 == "readyok" })
        #expect(ready.contains("info string set UCI_Chess960 to true"))

        // Chess960 start position 0 (BBQNNRKR), Shredder-FEN castling rights.
        engine.send("position fen bbqnnrkr/pppppppp/8/8/8/8/PPPPPPPP/BBQNNRKR w HFhf - 0 1")
        engine.send("go depth 10")
        let opening = try #require(
            await Self.lines(from: engine, timeout: .seconds(120)) { $0.hasPrefix("bestmove ") }?.last
        )
        let move = opening.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        #expect(
            move.range(of: "^[a-h][1-8][a-h][1-8][nbrq]?$", options: .regularExpression) != nil,
            "\(opening) is not a move"
        )

        // King f1, rook h1 (X-FEN `K`): O-O puts the rook on f1, mating the
        // boxed-in king on f8. No other white move mates.
        let castleMate = "4rkr1/4p1p1/8/8/8/8/8/5K1R w K - 0 1"
        engine.send("position fen \(castleMate)")
        engine.send("go depth 6")
        let mate = await Self.lines(from: engine, timeout: .seconds(60)) { $0.hasPrefix("bestmove ") }?.last
        #expect(mate?.hasPrefix("bestmove f1h1") == true, "\(mate ?? "no bestmove")")

        engine.send("position fen \(castleMate) moves f1h1")
        engine.send("go depth 1")
        let after = await Self.lines(from: engine, timeout: .seconds(30)) { $0.hasPrefix("bestmove ") }?.last
        #expect(after == "bestmove (none)", "f1h1 was not applied as a castle: \(after ?? "no bestmove")")
    }

    // ── Several live engines (Fianchetto-6n4f) ───────────────────────────────
    //
    // The kit annotates several positions of a game in parallel engines and
    // promises results byte-identical to serial annotation. That holds only if
    // a Threads-1 search sees nothing of the other engines: not their output
    // (a cross-wired sink), not their TT or histories, not a net being
    // reloaded underneath it. Each search below must equal the same search on
    // an engine running alone, apart from the wall-clock `time`/`nps` fields.

    private static let concurrentDepth = 11
    private static let concurrentPositions = [
        "position startpos moves e2e4 c7c5 g1f3 d7d6",
        "position fen r1bqkb1r/pppp1ppp/2n2n2/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 4 4",
        "position fen 8/5pk1/6p1/8/3R4/6P1/5PK1/3r4 w - - 0 40",
    ]

    /// Read lines until one matches `done`; nil on timeout or end of output.
    /// The engine's output is drained by one long-lived pump into a buffer,
    /// and waiters poll that buffer, so a timeout never cancels a reader of
    /// the shared stream (cancelling one terminates it, which would turn one
    /// timeout into misleading failures in every later wait on the engine).
    private static func lines(from engine: RecklessEngine, timeout: Duration,
                              until done: @escaping @Sendable (String) -> Bool) async -> [String]? {
        let buffer = LineBuffer.forEngine(engine)
        let deadline = ContinuousClock.now + timeout
        var collected: [String] = []
        while true {
            while let line = buffer.popFirst() {
                collected.append(line)
                if done(line) { return collected }
            }
            if buffer.isFinished || ContinuousClock.now >= deadline { return nil }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Threads 1, Hash 16, ucinewgame, position, then `go depth N`; the
    /// search's output with `time`/`nps` removed.
    private static func search(_ engine: RecklessEngine, _ position: String, depth: Int) async -> [String]? {
        engine.send("setoption name Threads value 1")
        engine.send("setoption name Hash value 16")
        engine.send("ucinewgame")
        engine.send(position)
        engine.isReady()
        guard await lines(from: engine, timeout: .seconds(30), until: { $0 == "readyok" }) != nil else {
            return nil
        }
        engine.send("go depth \(depth)")
        return await lines(from: engine, timeout: .seconds(120), until: { $0.hasPrefix("bestmove") })?
            .map { line in
                var kept: [Substring] = []
                var tokens = line.split(separator: " ")[...]
                while let token = tokens.popFirst() {
                    if token == "time" || token == "nps" { _ = tokens.popFirst(); continue }
                    kept.append(token)
                }
                return kept.joined(separator: " ")
            }
    }

    @Test(
        "three concurrent engines each search exactly as one engine alone",
        .enabled(
            if: RecklessEngineSmokeTests.stagedNetDir != nil
                && !RecklessEngineSmokeTests.isForcedSourceStubBuild,
            "needs the gitignored dev net staged in rust/networks and a real (non-stub) engine link"
        )
    )
    func concurrentEnginesMatchSoloSearches() async throws {
        let netDir = try #require(Self.stagedNetDir)
        let positions = Self.concurrentPositions
        let depth = Self.concurrentDepth

        var solo: [[String]] = []
        for position in positions {
            let engine = try #require(RecklessEngine(networkDirectory: netDir), "solo engine failed to start")
            let result = try #require(await Self.search(engine, position, depth: depth), "solo search timed out")
            engine.shutdown()
            #expect(result.contains { $0.hasPrefix("info depth \(depth) ") })
            solo.append(result)
        }

        // Every engine is created before any search starts and shut down only
        // after all have finished, so all three overlap for the whole search.
        let engines = try positions.map { _ in
            try #require(RecklessEngine(networkDirectory: netDir), "a concurrent engine failed to start")
        }
        let concurrent = await withTaskGroup(of: (Int, [String]?).self) { group in
            for (index, engine) in engines.enumerated() {
                group.addTask { (index, await Self.search(engine, positions[index], depth: depth)) }
            }
            var results = [[String]?](repeating: nil, count: positions.count)
            for await (index, result) in group { results[index] = result }
            return results
        }
        engines.forEach { $0.shutdown() }

        for index in positions.indices {
            #expect(concurrent[index] == solo[index], "position \(index): concurrent search differs from solo")
        }
    }

    /// Releasing an engine while it prints must never leave its own thread
    /// holding the last reference: `deinit` would then join the thread it runs
    /// on, which deadlocks or aborts. Each round floods the output and drops
    /// the engine at a different moment, then waits for the stream to finish.
    @Test(
        "dropping the last reference while output arrives ends the engine",
        .timeLimit(.minutes(2)),
        .enabled(
            if: RecklessEngineSmokeTests.stagedNetDir != nil
                && !RecklessEngineSmokeTests.isForcedSourceStubBuild,
            "needs the gitignored dev net staged in rust/networks and a real (non-stub) engine link"
        )
    )
    func droppingTheLastReferenceDuringOutput() async throws {
        let netDir = try #require(Self.stagedNetDir)
        // Keeps the shared net loaded, so each round starts quickly.
        let anchor = try #require(RecklessEngine(networkDirectory: netDir))
        defer { anchor.shutdown() }

        for round in 0..<200 {
            var engine = RecklessEngine(networkDirectory: netDir)
            let output = try #require(engine?.output, "no engine in round \(round)")
            for _ in 0..<200 { engine?.uci() }
            for await _ in output { break }
            try await Task.sleep(for: .microseconds(round % 20 * 25))
            engine = nil
            // The time limit cancels this wait if the engine never ends.
            for await _ in output {}
            try Task.checkCancellation()
        }
    }

    @Test(
        "concurrent engine creation and shutdown leave a live engine's search unchanged",
        .enabled(
            if: RecklessEngineSmokeTests.stagedNetDir != nil
                && !RecklessEngineSmokeTests.isForcedSourceStubBuild,
            "needs the gitignored dev net staged in rust/networks and a real (non-stub) engine link"
        )
    )
    func createShutdownChurnAlongsideALiveEngine() async throws {
        let netDir = try #require(Self.stagedNetDir)
        let position = Self.concurrentPositions[1]
        let depth = Self.concurrentDepth

        let solo = try #require(RecklessEngine(networkDirectory: netDir))
        let expected = try #require(await Self.search(solo, position, depth: depth))
        solo.shutdown()

        let anchor = try #require(RecklessEngine(networkDirectory: netDir))
        defer { anchor.shutdown() }

        // Churn: engines created and shut down from several threads at once —
        // immediately, after a short search, or in the middle of a search.
        let churn = Task.detached {
            await withTaskGroup(of: Bool.self) { group in
                for worker in 0..<6 {
                    group.addTask {
                        for iteration in 0..<6 {
                            guard let engine = RecklessEngine(networkDirectory: netDir) else { return false }
                            switch (worker + iteration) % 3 {
                            case 0:
                                break
                            case 1:
                                guard await Self.search(engine, Self.concurrentPositions[0], depth: 3) != nil else {
                                    engine.shutdown()
                                    return false
                                }
                            default:
                                engine.send("go infinite")
                                _ = await Self.lines(from: engine, timeout: .seconds(30)) { $0.hasPrefix("info depth 2 ") }
                            }
                            engine.shutdown()
                        }
                        return true
                    }
                }
                var allStarted = true
                for await ok in group { allStarted = allStarted && ok }
                return allStarted
            }
        }

        for _ in 0..<2 {
            #expect(await Self.search(anchor, position, depth: depth) == expected,
                    "live engine's search changed while other engines came and went")
        }
        #expect(await churn.value, "an engine failed to start or search during churn")
    }
}

/// Drains one engine's output stream for the life of the engine; see
/// `RecklessEngineSmokeTests.lines(from:timeout:until:)`.
private final class LineBuffer: @unchecked Sendable {
    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [ObjectIdentifier: LineBuffer] = [:]

    static func forEngine(_ engine: RecklessEngine) -> LineBuffer {
        registryLock.lock()
        defer { registryLock.unlock() }
        if let existing = registry[ObjectIdentifier(engine)], existing.engine === engine { return existing }
        let fresh = LineBuffer(engine)
        registry[ObjectIdentifier(engine)] = fresh
        return fresh
    }

    private let engine: RecklessEngine
    private let lock = NSLock()
    private var pending: [String] = []
    private var finished = false

    private init(_ engine: RecklessEngine) {
        self.engine = engine
        let stream = engine.output
        Task.detached { [self] in
            for await line in stream {
                append(line)
            }
            markFinished()
        }
    }

    private func append(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        pending.append(line)
    }

    private func markFinished() {
        lock.lock(); defer { lock.unlock() }
        finished = true
    }

    /// Removes and returns the oldest buffered line; lines after a match stay.
    func popFirst() -> String? {
        lock.lock(); defer { lock.unlock() }
        return pending.isEmpty ? nil : pending.removeFirst()
    }

    var isFinished: Bool {
        lock.lock(); defer { lock.unlock() }
        return finished && pending.isEmpty
    }
}
