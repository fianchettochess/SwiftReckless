# Getting Started

Provision the NNUE network, create the engine, and exchange UCI.

## 1. Provision the NNUE network

The NNUE network (`v54-5478683c.nnue`) is **not embedded** in the engine binary —
it is loaded from disk at runtime. The engine returns `nil` on initialization if the
file is missing or does not match its pinned SHA-256, so always ensure the net is
present before creating the engine.

Bundle the net with your app, or download it at runtime with
`RecklessNetworkLoader.ensure(in:)` from the opt-in `SwiftRecklessNetworkDownload`
product (see Installation). `ensure(in:)` is idempotent: a valid, present net is never
re-downloaded (it verifies the complete SHA-256 on Apple, Linux, and Android,
then returns immediately). Only a missing or invalid file triggers a download.

```swift
import Foundation
import SwiftReckless
import SwiftRecklessNetworkDownload   // the opt-in download product

let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
let netDir = support.appendingPathComponent("reckless-nets")

try await RecklessNetworkLoader().ensure(in: netDir) { progress in
    if let fraction = progress.fractionCompleted {
        print("Downloading net: \(Int(fraction * 100))%")
    } else {
        print("Downloading net: \(progress.bytesDownloaded) bytes")
    }
}
```

The progress closure is called only when a download is in progress. On a warm
launch where the net is already present and valid, `ensure` returns immediately
without calling the closure.

!!! note "Progress fires once — not a live counter"
    The loader uses `URLSession.downloadTask(with:completionHandler:)`, which
    reports progress inside the completion handler. The closure is called **once**,
    at download completion, with `bytesDownloaded == totalBytes` (or 0 when the
    server omitted `Content-Length`). It always prints a terminal `100%`; it does
    not count up incrementally. Add a `URLSessionDownloadDelegate` if you need
    live streaming progress.

## 2. Create the engine

`RecklessEngine.init(networkDirectory:)` is failable — it returns `nil` if the
NNUE net is absent from `networkDirectory` or damaged, or if the Rust FFI layer
could not start the engine thread.

```swift
guard let engine = RecklessEngine(networkDirectory: netDir) else {
    fatalError("engine failed to start — net missing or Rust FFI error")
}
```

!!! note "Several engines may be live at once"
    Each engine has its own search threads, hash table and output; they share
    one read-only copy of the NNUE net. After a clean `shutdown()` of the last
    engine the net is unloaded, and a later engine reloads it.

## 3. Read output and send commands

`engine.output` is an `AsyncStream<String>` of UCI lines, delivered in order, with
no trailing newline. It is buffered, so it is safe to send a command first and
start reading afterwards, and leaving a `for await` loop early keeps the
remaining lines for the next loop — which the sequential steps below rely on.

```swift
engine.uci()   // sends "uci"; engine replies with id/option lines then "uciok"

for await line in engine.output {
    print("engine>", line)
    if line == "uciok"   { engine.isReady() }
    if line == "readyok" { break }   // engine is ready; proceed below
}
```

!!! warning "Never cancel a pending read"
    Like any `AsyncStream`, `output` is single-consumer, and cancelling a task
    while it waits in `next()` finishes the stream for good. Do not race reads
    against a timeout by cancelling them; long-lived consumers keep one reader
    task for the engine's whole lifetime and buffer lines themselves.

## 4. Run a search

Once `readyok` is received, set a position and start a search with plain UCI.
The engine emits `info` lines with search progress, then a final `bestmove` line.

```swift
engine.send("position startpos")
engine.send("go depth 20")

for await line in engine.output {
    if line.hasPrefix("bestmove ") {
        let move = line.split(separator: " ").dropFirst().first.map(String.init)
        print("Best move:", move ?? "none")
        break
    }
}
```

## 5. Tear down

```swift
engine.shutdown() // sends "quit", joins the Rust thread, frees state, finishes output
// deinit also calls shutdown() if explicit teardown was omitted.
```

## Full minimal example

```swift
import Foundation
import SwiftReckless
import SwiftRecklessNetworkDownload   // the opt-in download product

@main struct MinimalReckless {
    static func main() async throws {
        let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                               in: .userDomainMask)[0]
        let netDir = support.appendingPathComponent("reckless-nets")

        // 1. Ensure the NNUE net is present.
        try await RecklessNetworkLoader().ensure(in: netDir)

        // 2. Create the engine.
        guard let engine = RecklessEngine(networkDirectory: netDir) else {
            fatalError("engine init failed")
        }

        // 3. Handshake then search.
        engine.uci()
        for await line in engine.output {
            if line == "uciok"   { engine.isReady() }
            if line == "readyok" {
                engine.send("position startpos")
                engine.send("go depth 18")
            }
            if line.hasPrefix("bestmove ") {
                print(line)
                engine.shutdown()
                break
            }
        }
    }
}
```

## API summary

```swift
public final class RecklessEngine: @unchecked Sendable {
    public init?(networkDirectory: URL,
                 networkVerification: RecklessNetworkVerification = .full)
    /// Ordered UCI output; single-consumer, finishes on shutdown.
    public let output: AsyncStream<String>
    public func send(_ command: String)
    public func uci()
    public func isReady()
    public func quit()
    public func shutdown()
}
```

## See also

- [Engine API](concepts/engine-api.md) — full reference for `RecklessEngine`.
- [NNUE Network Loader](concepts/nnue-loader.md) — the loader in depth.
- [Build model](concepts/build-model.md) — Apple XCFramework vs. Android source build.
- [Usage Examples](examples.md) — task-oriented code samples.
