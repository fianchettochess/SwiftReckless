//
//  RecklessEngine.swift
//  SwiftReckless
//
//  A Swift wrapper over the C bridge in CReckless.  The bridge drives
//  Reckless's UCI loop on a background thread (inside the Rust FFI crate)
//  and delivers each output line via a C callback; this class turns that into
//  an `AsyncStream<String>` and exposes `send(_:)` for UCI commands.
//
//  PUBLIC SHAPE mirrors `StockfishEngine` in SwiftStockfish: the `UCIEngine`
//  surface (`output`, `send`, `uci`, `isReady`, `quit`) plus `shutdown()`, so
//  the app's UCIInfoParser / EngineProbe layer drives either engine the same
//  way.
//
//  NNUE NOTE: Reckless requires the network file `v54-5478683c.nnue` to exist
//  in `networkDirectory` before calling `init(networkDirectory:)`.  Use
//  `RecklessNetworkLoader.ensure(in:)` (opt-in SwiftRecklessNetworkDownload
//  module) or bundle it to provision the net first.  The Rust
//  FFI reads the net at runtime (`rk_ffi_create` receives the full path).
//  `init` first checks the net's complete pinned SHA-256 (memoized per path,
//  size and modification date) and returns nil if it is missing or damaged;
//  `networkVerification: .trustedSignedBundle` checks only its size instead.
//
//  CONCURRENCY: several `RecklessEngine`s may be live at once (Fianchetto-6n4f).
//  Each has its own search thread(s), transposition table, search state and
//  output; all share one read-only copy of the ~60 MB NNUE net and the
//  engine's lookup tables. The net loads with the first live engine and
//  unloads when the last one shuts down. `@unchecked Sendable` is backed by
//  the teardown lock below and the Rust mutex/channel implementation.
//

import Foundation
import CReckless

// Swift 6 strict concurrency: the C `stderr` global (from Android NDK stdio.h)
// is declared as a mutable variable, which the compiler flags as shared mutable
// state.  We route all diagnostic output through this nonisolated helper instead
// of calling fputs(_, stderr) directly.
@inline(__always)
private func recklessLog(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

/// A live Reckless engine instance.
///
/// Talk to it in UCI: send commands with ``send(_:)`` and read replies from
/// the ``output`` async stream.  Convenience methods ``uci()``,
/// ``isReady()`` and ``quit()`` cover the handshake tokens.
///
/// - Important: The caller MUST ensure the required NNUE network already
///   exists in `networkDirectory` BEFORE creating the engine (the file
///   `v54-5478683c.nnue` must be present there and match its pinned SHA-256).
///   A missing or damaged net makes `init` return `nil`.  Run
///   `RecklessNetworkLoader.ensure(in:progress:)` (from the opt-in
///   `SwiftRecklessNetworkDownload` module) first, or bundle the net.
///
/// - Important: Several engines may be alive at once. Each is independent —
///   own search thread(s), transposition table (`Hash`), options and output —
///   and they share one read-only copy of the NNUE net, so each extra engine
///   costs its `Hash` plus a few MB of search state, not another net. With
///   `Threads 1`, the same commands give the same search on an engine running
///   alongside others as on one running alone. All live engines must use the
///   same net file contents (a different net is refused while one is shared).
///   The net is loaded by the first live engine and unloaded when the last
///   one shuts down; a later `init` reloads it. UCI options reset to defaults
///   per engine — callers must send any `setoption` state to each engine.
public final class RecklessEngine: @unchecked Sendable {

    // Opaque Rust handle (`const void *` in C, OpaquePointer in Swift).
    private let engine: RKEngineRef

    /// Orders every send before destroy and makes explicit teardown
    /// idempotent. Without this, a send concurrent with shutdown could hand a
    /// freed opaque pointer to the C bridge.
    private let teardownLock = NSLock()
    private var isShutdown = false

    /// What the C callback feeds on the engine's threads, in place of the
    /// engine itself: a callback that held the last reference to the engine
    /// would run `deinit` there, and the engine's thread would join itself.
    /// `AsyncStream.Continuation` is thread-safe; `.unbounded` keeps lines
    /// that arrive before (or between) reads.
    private final class OutputSink: Sendable {
        let continuation: AsyncStream<String>.Continuation
        init(_ continuation: AsyncStream<String>.Continuation) { self.continuation = continuation }
    }
    private let sink: OutputSink

    /// Ordered UCI output lines from the engine, without trailing newlines.
    ///
    /// Unbounded-buffered: lines that arrive while nobody is reading wait for
    /// the next read. Like any `AsyncStream` it is single-consumer: read it
    /// from one task at a time. Leaving a `for await` loop early (`break`,
    /// `return`) keeps the remaining lines for a later loop, but cancelling a
    /// task while it is suspended in `next()` terminates the stream for good,
    /// so do not race reads against a timeout by cancelling them. The simplest
    /// shape is one reading task for the engine's whole lifetime that appends
    /// to your own buffer, as FianchettoKit's EngineProbe does. The stream
    /// finishes when the engine is destroyed (``shutdown()`` / `deinit`) or
    /// its thread exits.
    public let output: AsyncStream<String>

    /// Create and start a Reckless engine instance.
    ///
    /// - Parameter networkDirectory: A directory that already contains
    ///   `v54-5478683c.nnue` (the required NNUE net).  Use
    ///   `RecklessNetworkLoader.ensure(in:progress:)` (opt-in
    ///   `SwiftRecklessNetworkDownload` module) to provision it, or bundle it.
    /// - Parameter networkVerification: ``RecklessNetworkVerification/full``
    ///   (the default) hashes the net; ``RecklessNetworkVerification/trustedSignedBundle``
    ///   checks only presence and byte size and is ONLY for nets inside a
    ///   code-signed app bundle.
    ///
    /// - Returns: `nil` if this build links the stub backend
    ///   (``RecklessBackend/current`` is `.stub` — no engine exists to start),
    ///   if the net file in `networkDirectory` is missing or does not match its
    ///   pinned SHA-256 (or, under `.trustedSignedBundle`, its pinned size;
    ///   re-provision it with
    ///   `RecklessNetworkLoader.ensure(in:progress:)`), if the Rust FFI
    ///   layer could not start it (for example, the net file's contents differ
    ///   from the net already shared by live engines). An engine whose startup
    ///   hangs is abandoned on its own: it keeps the shared net loaded but
    ///   does not stop other engines from starting. Each of these logs a
    ///   distinct line to stderr; the stub case is a build-configuration
    ///   problem and no amount of re-provisioning will fix it.
    public init?(
        networkDirectory: URL,
        networkVerification: RecklessNetworkVerification = .full
    ) {
        var continuation: AsyncStream<String>.Continuation!
        self.output = AsyncStream(bufferingPolicy: .unbounded) { continuation = $0 }
        self.sink = OutputSink(continuation)

        // A stub build can never start an engine. Say so BEFORE the net check,
        // because otherwise this failure is indistinguishable from a missing
        // network file and a caller will keep re-provisioning a net that was
        // never the problem. See `RecklessBackend`.
        guard RecklessBackend.current == .real else {
            recklessLog(
                """
                [RecklessEngine] this build links the no-op stub backend, not the \
                Reckless engine — RecklessEngine cannot start. Check \
                RecklessBackend.current before creating an engine. Desktop \
                (Linux/Windows) builds need a creckless archive on the linker \
                search path plus SWIFTRECKLESS_LINK_ARCHIVE=1; see the \
                SwiftReckless README.
                """
            )
            continuation.finish()
            return nil
        }

        // Verify the net's complete pinned SHA-256 before handing it to the
        // Rust FFI. Presence is not enough: a net of the right size with
        // damaged bytes loads without complaint and evaluates wrongly
        // (Fianchetto-b32.166). The loader memoizes a match per path, size and
        // modification date, so repeated creation does not rehash ~60 MB.
        // `.trustedSignedBundle` leaves integrity to the code signature.
        let netFile = networkDirectory.appendingPathComponent(
            RecklessNetworkLoader.network.filename
        )
        guard RecklessNetworkLoader().requiredNetworkSatisfied(
            in: networkDirectory, verification: networkVerification
        ) else {
            recklessLog(
                "[RecklessEngine] net file missing or not the pinned \(networkVerification == .full ? "SHA-256" : "size"): \(netFile.path)"
            )
            continuation.finish()
            return nil
        }

        // No process-wide gate: the native layer allows several live engines
        // (Fianchetto-6n4f) and serializes net load/unload itself, so a create
        // that overlaps another engine's shutdown simply proceeds.
        guard let ref = netFile.path.withCString({ rk_create($0) }) else {
            continuation.finish()
            return nil
        }
        self.engine = ref

        // The callback gets the sink, never `self`: see `OutputSink`. The sink
        // outlives the callbacks, because this engine owns it and `deinit`
        // joins the engine's threads before the engine's properties go.
        let context = Unmanaged.passUnretained(sink).toOpaque()
        rk_set_output_callback(engine, { linePtr, ctx in
            guard let ctx else { return }
            let sink = Unmanaged<OutputSink>.fromOpaque(ctx).takeUnretainedValue()
            guard let linePtr else {
                // A NULL line is the engine-thread-exit sentinel (a normal quit
                // OR a contained Rust panic): finish the output stream so a
                // consumer awaiting it receives EOF rather than hanging forever.
                // Idempotent with shutdown()'s own finish().
                sink.continuation.finish()
                return
            }
            sink.continuation.yield(String(cString: linePtr))
        }, context)
    }

    deinit {
        shutdown()
    }

    // MARK: - Raw UCI

    /// Send a raw UCI command string (no trailing newline needed).
    public func send(_ command: String) {
        teardownLock.lock()
        defer { teardownLock.unlock() }
        guard !isShutdown else { return }
        command.withCString { rk_send_command(engine, $0) }
    }

    /// Destroy the engine, join its background thread, and finish ``output``.
    /// Idempotent and safe to race with ``send(_:)``. The join can block while
    /// a search winds down, so call this from a background context rather than
    /// the main actor when deterministic teardown timing matters.
    public func shutdown() {
        teardownLock.lock()
        defer { teardownLock.unlock() }
        guard !isShutdown else { return }
        isShutdown = true
        rk_destroy(engine)
        sink.continuation.finish()
    }

    // MARK: - Convenience UCI commands

    /// Send `uci`.  The engine replies with its `id`/`option` lines then `uciok`.
    public func uci() { send("uci") }

    /// Send `isready`.  The engine replies `readyok` once all pending work is done.
    public func isReady() { send("isready") }

    /// Send `quit`, asking the UCI loop to exit.
    /// This is a UCI command only; call ``shutdown()`` to synchronously join
    /// the thread and release its resources.
    public func quit() { send("quit") }
}
