# Engine API

`RecklessEngine` is the public Swift interface to the Reckless UCI engine. It wraps
the C FFI bridge, exposes the engine's UCI output as one `AsyncStream<String>`, and
offers the `UCIEngine` surface — `send(_:)`, `output`, `uci()`, `isReady()`,
`quit()` — plus `shutdown()`.

Its shape mirrors `StockfishEngine` in SwiftStockfish by design, so one
send-command / read-output loop drives either engine.

## Declaration

```swift
public final class RecklessEngine: @unchecked Sendable
```

`@unchecked Sendable` is backed by a Swift teardown lock (which orders sends
against destroy) plus the Rust mutex/channel implementation.

## Lifecycle

!!! note "Several live engines per process"
    Each engine has its own search thread(s), transposition table, options and
    output. All live engines share one read-only copy of the ~60 MB NNUE net,
    loaded by the first engine and unloaded when the last one shuts down. Every
    live engine must use the same net file contents.

!!! warning "NNUE net must be present before init"
    `init(networkDirectory:)` returns `nil` if `v54-5478683c.nnue` is not present in
    `networkDirectory` or does not match its pinned SHA-256. Bundle the net, or
    call `RecklessNetworkLoader().ensure(in:)` (opt-in
    `SwiftRecklessNetworkDownload` product) first.

## Initializer

```swift
public init?(
    networkDirectory: URL,
    networkVerification: RecklessNetworkVerification = .full
)
```

- Creates and starts a Reckless engine instance. Under the hood:
    1. Checks `networkDirectory/v54-5478683c.nnue`
       (`RecklessNetworkLoader.requiredNetworkSatisfied(in:verification:)`).
       With `.full` (the default) that is the complete pinned SHA-256; a match is
       remembered for that path, size and modification date, so creating the
       engine again in the same process does not rehash the file. With
       `.trustedSignedBundle` it checks only presence and the pinned byte size —
       use that **only** for a net inside a code-signed app bundle.
    2. Calls `rk_create(network_path)`, which maps the net file, installs one copy
       of the weights if no engine holds them yet, and starts a background
       thread running the Reckless UCI loop. On Apple platforms that thread runs
       at utility QoS.
    3. Registers the C output callback that feeds `output`.
- Returns `nil` if the build links the stub backend, the net is absent or
  damaged, or the Rust FFI layer could not start.

## `output`

```swift
public let output: AsyncStream<String>
```

Ordered UCI output lines, without trailing newlines. Unbounded-buffered: lines
that arrive while nobody is reading wait for the next read. Like any
`AsyncStream` it is single-consumer — read it from one task at a time. Leaving a
`for await` loop early keeps the remaining lines for a later loop, but
cancelling a task while it is suspended in `next()` finishes the stream for
good. The simplest shape is one reader task for the engine's whole lifetime that
appends to your own buffer. The stream finishes when the engine is destroyed
(`deinit` or `shutdown()`) or its thread exits.

## Commands

| Method | Sends |
|---|---|
| `send(_ command: String)` | the raw command (no trailing newline needed); thread-safe |
| `uci()` | `uci` — the engine answers `id` / `option` lines, then `uciok` |
| `isReady()` | `isready` — the engine answers `readyok` once pending work is done |
| `quit()` | `quit` — asks the UCI loop to exit; use `shutdown()` to join and free |

Positions and searches are plain UCI through `send(_:)`, for example
`send("position startpos moves e2e4")`, `send("go depth 20")`, `send("stop")`.

### `shutdown()`

```swift
public func shutdown()
```

Send the bridge teardown, join the Rust thread, free its state, and finish
`output`. Calls after the first are no-ops; a concurrent `send(_:)` is ordered
safely before or after teardown. The join can block while a search winds down,
so call it off the main actor.

## Teardown sequence

The Rust FFI crate guarantees:

1. `rk_destroy` (called by `shutdown()` and `deinit`) sends `"quit"`, drops the command channel,
   and `join()`s the engine thread.
2. After `rk_destroy` returns, no further output callbacks can fire.
3. Memory the engine allocated (hash tables, search state) is freed; the NNUE
   weights are freed with the last live engine.

## See also

- [NNUE Network Loader](nnue-loader.md) — provisioning the net before `init`.
- [C FFI bridge](c-ffi-bridge.md) — how `RecklessEngine` maps to the four `rk_*` symbols.
- [Usage Examples](../examples.md)
