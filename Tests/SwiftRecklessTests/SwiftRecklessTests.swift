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
    // directory; in-process cleanup is only the `defer` in ensure(), so a
    // crash/kill during the verify/install window (hashing the ~20-45 MB net)
    // orphans the file forever unless a pruning sweep reclaims it. The sweep
    // mirrors SwiftStockfish's pruneStaleNetworks (see the intentional-mirror
    // note in both loaders). Hermetic: the injected synthetic net is
    // present+valid (its full SHA-256 matches the fixture bytes), so ensure()
    // never reaches its download path.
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

        let installed = try await RecklessNetworkLoader(network: net).ensure(in: dir)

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
        let loader = RecklessNetworkLoader(
            network: fixture.net,
            transport: { url, staging in
                try content.write(to: staging)
                return HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            },
            memo: memo
        )

        _ = try await loader.ensure(in: fixture.directory)
        #expect(loader.requiredNetworkSatisfied(in: fixture.directory))
        #expect(memo.hashCount == 0, "the installed net was hashed \(memo.hashCount) more time(s)")
    }

    /// GATES: a match is remembered only for the file state that was hashed.
    /// HOW IT COULD BREAK: the post-hash re-stat is "simplified" away, so a
    /// file rewritten while it was being read is remembered as verified.
    /// WHAT THE USER WOULD LOSE: the damaged-net refusal, for that process.
    @Test("a file that changes while it is hashed is not remembered")
    func fileChangedDuringHashIsNotRemembered() throws {
        let fixture = try SyntheticNet()
        defer { fixture.remove() }
        let content = fixture.content
        let memo = RecklessVerifiedNetworkMemo(hash: { url, expected in
            let matched = RecklessNetworkLoader.fileMatchesSHA256(url, expectedSHA256: expected)
            try? (content + Data([0])).write(to: url)   // rewritten mid-hash: new size
            return matched
        })
        let loader = RecklessNetworkLoader(network: fixture.net, memo: memo)
        let fm = FileManager.default
        // A whole-second date, which every filesystem stores exactly, so the
        // restored identity below is byte-for-byte the one first seen.
        let original = Date(timeIntervalSinceReferenceDate: 700_000_000)
        try fm.setAttributes([.modificationDate: original], ofItemAtPath: fixture.file.path)

        #expect(loader.requiredNetworkSatisfied(in: fixture.directory))
        // Put back exactly the identity the first call saw before hashing —
        // same bytes, size and modification date — so only a remembered match
        // could answer the second call without hashing.
        try content.write(to: fixture.file)
        try fm.setAttributes([.modificationDate: original], ofItemAtPath: fixture.file.path)
        _ = loader.requiredNetworkSatisfied(in: fixture.directory)
        #expect(memo.hashCount == 2, "a match taken while the file changed was remembered")
    }

    @Test("Verification compares the complete SHA-256, not only the filename prefix")
    func fullSHA256Verification() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("reckless-hash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("fixture.nnue")
        try Data("swiftreckless-full-digest".utf8).write(to: file)
        let digest = "5479707c3cd8b9efb81e5ecc2285cc26e1d9d20b0dbcf5a20ddcad07f8be6f29"
        let samePrefixWrongDigest = "5479707c" + String(repeating: "0", count: 56)

        #expect(RecklessNetworkLoader.fileMatchesSHA256(file, expectedSHA256: digest))
        #expect(!RecklessNetworkLoader.fileMatchesSHA256(file, expectedSHA256: samePrefixWrongDigest))
        #expect(!RecklessNetworkLoader.fileMatchesSHA256(file, expectedSHA256: "5479707c"))
    }
}

@Suite("Reckless output cancellation")
struct RecklessOutputTests {
    @Test("pre-subscription lines remain buffered")
    func preSubscriptionBuffering() async {
        let storage = RecklessOutputStorage()
        let output = RecklessOutput(storage: storage)
        storage.yield("prebuffered")
        let iterator = output.makeAsyncIterator()
        #expect(await iterator.next() == "prebuffered")
    }

    @Test("cancelling one waiter does not terminate a successor")
    func cancellationIsPerWaiter() async {
        let storage = RecklessOutputStorage()
        let output = RecklessOutput(storage: storage)
        let cancelled = Task {
            let iterator = output.makeAsyncIterator()
            return await iterator.next()
        }
        while storage.waitingConsumerCount == 0 { await Task.yield() }
        cancelled.cancel()
        #expect(await cancelled.value == nil)

        storage.yield("after-cancel")
        let successor = output.makeAsyncIterator()
        #expect(await successor.next() == "after-cancel")
    }

    @Test("breaking an iterator leaves the channel reusable")
    func naturalBreakIsReusable() async {
        let storage = RecklessOutputStorage()
        let output = RecklessOutput(storage: storage)
        storage.yield("first")
        for await line in output {
            #expect(line == "first")
            break
        }
        storage.yield("second")
        let successor = output.makeAsyncIterator()
        #expect(await successor.next() == "second")
    }

    @Test("finish drains buffered lines before EOF")
    func finishDrainsBuffer() async {
        let storage = RecklessOutputStorage()
        let output = RecklessOutput(storage: storage)
        storage.yield("last")
        storage.finish()
        let iterator = output.makeAsyncIterator()
        #expect(await iterator.next() == "last")
        #expect(await iterator.next() == nil)
    }

    // RecklessEngine.output used to be a computed property that built a fresh
    // AsyncStream + forwarding Task per access — each access spawned a
    // competing FIFO consumer that silently stole lines. The cached box must
    // hold ONE forwarding consumer no matter how often the property is read.
    // (Tested at the box level: the property itself lives on RecklessEngine,
    // which cannot be constructed without the gitignored net + Rust engine.)
    @Test("repeated output access spawns exactly one FIFO consumer and steals no lines")
    func forwardedOutputIsSingleInstance() async {
        let storage = RecklessOutputStorage()
        let forwarded = RecklessForwardedOutput(storage: storage)

        let first = forwarded.stream
        _ = forwarded.stream   // a second access must NOT add a second consumer
        _ = forwarded.stream   // nor a third

        // Wait until the forwarding consumer is parked on the FIFO, then give
        // any would-be extra consumers ample chance to park too.
        while storage.waitingConsumerCount < 1 { await Task.yield() }
        for _ in 0..<100 { await Task.yield() }
        #expect(storage.waitingConsumerCount == 1,
                "repeated .output access must not spawn competing FIFO consumers")

        // With a single consumer, every line reaches the one stream in order —
        // nothing is stolen by a discarded stream's forwarder. Bounded by a
        // timeout race: pre-fix, stolen lines would leave this read suspended
        // forever (a hang, not a failure), so the timer converts a regression
        // into a clean red.
        storage.yield("one")
        storage.yield("two")
        let received = await withTaskGroup(of: [String].self) { group in
            group.addTask {
                var lines: [String] = []
                var iterator = first.makeAsyncIterator()
                while lines.count < 2, let line = await iterator.next() {
                    lines.append(line)
                }
                return lines
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return []  // timed out — lines were stolen by a competing consumer
            }
            let winner = await group.next() ?? []
            group.cancelAll()
            return winner
        }
        #expect(received == ["one", "two"],
                "every line must reach the single shared stream, in order")

        storage.finish()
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

    /// Race the output stream against a timeout; true if a matching line arrives.
    private func awaitLine(_ engine: RecklessEngine, timeout: Duration,
                           where pred: @escaping @Sendable (String) -> Bool) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await line in engine.cancellationSafeOutput where pred(line) { return true }
                return false
            }
            group.addTask { (try? await Task.sleep(for: timeout)) != nil ? false : false }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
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

        // Cancel an idle waiter, then prove a fresh iterator still receives
        // output from the same process-lifetime engine.
        let cancelledWaiter = Task {
            let iterator = engine.cancellationSafeOutput.makeAsyncIterator()
            return await iterator.next()
        }
        try? await Task.sleep(for: .milliseconds(25))
        cancelledWaiter.cancel()
        #expect(await cancelledWaiter.value == nil)
        engine.isReady()
        #expect(await awaitLine(engine, timeout: .seconds(5)) { $0 == "readyok" },
                "output did not survive iterator cancellation")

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
    private static func lines(from engine: RecklessEngine, timeout: Duration,
                              until done: @escaping @Sendable (String) -> Bool) async -> [String]? {
        await withTaskGroup(of: [String]?.self) { group in
            group.addTask {
                var collected: [String] = []
                for await line in engine.cancellationSafeOutput {
                    collected.append(line)
                    if done(line) { return collected }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }

    /// Threads 1, Hash 16, ucinewgame, position, then `go depth N`; the
    /// search's output with `time`/`nps` removed.
    private static func search(_ engine: RecklessEngine, _ position: String, depth: Int) async -> [String]? {
        engine.send("setoption name Threads value 1")
        engine.send("setoption name Hash value 16")
        engine.newGame()
        engine.send(position)
        engine.isReady()
        guard await lines(from: engine, timeout: .seconds(30), until: { $0 == "readyok" }) != nil else {
            return nil
        }
        engine.go(depth: depth)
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
