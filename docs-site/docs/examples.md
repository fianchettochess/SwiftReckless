# Usage Examples

The following examples use only the public Swift API (`RecklessEngine` and
`RecklessNetworkLoader`, with `ensure(in:)` from the opt-in
`SwiftRecklessNetworkDownload` product). Each standalone snippet includes its required
imports.

!!! warning "Read `output` sequentially; never cancel a pending read"
    `output` is a single-consumer `AsyncStream`. Leaving a `for await` loop early
    keeps the remaining lines for the next loop (as every example below relies
    on), but cancelling a task while it waits in `next()` finishes the stream
    for good. Long-lived consumers keep one reader task for the engine's whole
    life and buffer lines themselves.

## Setup: provision the net, create the engine, and handshake

```swift
import Foundation
import SwiftReckless
import SwiftRecklessNetworkDownload   // the opt-in download product

func makeEngine() async throws -> RecklessEngine {
    let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                           in: .userDomainMask)[0]
    let netDir = support.appendingPathComponent("reckless-nets")

    // 1. Ensure the NNUE net is present. Idempotent — fast no-op if already valid.
    // Note: the progress closure fires once at download completion (terminal
    // byte count), not incrementally. fractionCompleted is 1.0 on success.
    try await RecklessNetworkLoader().ensure(in: netDir) { p in
        if let f = p.fractionCompleted {
            print("Downloading net: \(Int(f * 100))%")
        }
    }

    // 2. Create the engine.
    guard let engine = RecklessEngine(networkDirectory: netDir) else {
        throw NSError(domain: "SwiftReckless", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "engine init failed"])
    }

    // 3. Handshake: uci → uciok → isready → readyok.
    // Lines after the `break` stay buffered for the next loop.
    engine.uci()
    for await line in engine.output {
        if line == "uciok"   { engine.isReady() }
        if line == "readyok" { break }
    }
    return engine
}
```

## Best move at fixed depth

```swift
func bestMove(for fen: String, depth: Int, engine: RecklessEngine) async -> String? {
    engine.send("position fen \(fen)")
    engine.send("go depth \(depth)")
    for await line in engine.output {
        if line.hasPrefix("bestmove ") {
            return line.split(separator: " ").dropFirst().first.map(String.init)
        }
    }
    return nil
}

// Usage:
let engine = try await makeEngine()
let move = await bestMove(
    for: "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1",
    depth: 20,
    engine: engine
)
print("Best move:", move ?? "none")
```

## Stream a live evaluation bar

Parse `info` lines to drive a centipawn evaluation bar or depth readout:

```swift
struct Eval {
    var depth = 0
    var scoreCp: Int?
    var mateIn: Int?
    var pv: [String] = []
}

func parseInfo(_ line: String) -> Eval? {
    guard line.hasPrefix("info "), line.contains(" pv ") else { return nil }
    var eval = Eval()
    let tokens = line.split(separator: " ").map(String.init)
    var i = 0
    while i < tokens.count {
        switch tokens[i] {
        case "depth": eval.depth = Int(tokens[i + 1]) ?? 0; i += 2
        case "score":
            if tokens[i + 1] == "cp"   { eval.scoreCp = Int(tokens[i + 2]) }
            if tokens[i + 1] == "mate" { eval.mateIn  = Int(tokens[i + 2]) }
            i += 3
        case "pv":
            eval.pv = Array(tokens[(i + 1)...]); i = tokens.count
        default: i += 1
        }
    }
    return eval
}

engine.send("position startpos moves e2e4 e7e5")
engine.send("go depth 24")
for await line in engine.output {
    if let eval = parseInfo(line) {
        let score = eval.scoreCp.map { "\($0)cp" } ?? "mate \(eval.mateIn ?? 0)"
        print("depth \(eval.depth)  score \(score)  pv \(eval.pv.prefix(5).joined(separator: " "))")
    }
    if line.hasPrefix("bestmove ") { break }
}
```

## Infinite analysis with `stop`

```swift
engine.send("position startpos")
engine.send("go infinite")

// Let it run for a few seconds, then stop.
try await Task.sleep(for: .seconds(5))
engine.send("stop")

// Collect the bestmove after stop.
for await line in engine.output {
    if line.hasPrefix("bestmove ") {
        print("Stopped at:", line)
        break
    }
}
```

## Time-managed search (clock game)

```swift
// White has 2 minutes, Black has 1 minute 55 seconds, 2s increment each.
engine.send("position startpos moves e2e4 e7e5 g1f3")
engine.send("go wtime 120000 btime 115000 winc 2000 binc 2000")
for await line in engine.output {
    if line.hasPrefix("bestmove ") {
        print(line)
        break
    }
}
```

## Top-3 candidates (MultiPV)

```swift
engine.send("setoption name MultiPV value 3")
engine.send("position startpos")
engine.send("go depth 18")

var candidates: [Int: String] = [:]   // multipv index → first pv move

for await line in engine.output {
    if line.hasPrefix("info "),
       let idxRange = line.range(of: "multipv ") {
        let idxStr = line[idxRange.upperBound...].prefix { $0.isNumber }
        let idx = Int(idxStr) ?? 0
        if let pvRange = line.range(of: " pv ") {
            candidates[idx] = line[pvRange.upperBound...]
                .split(separator: " ").first.map(String.init)
        }
    }
    if line.hasPrefix("bestmove ") { break }
}

print(candidates)   // e.g. [1: "e2e4", 2: "d2d4", 3: "g1f3"]
```

## Setting a position with a move list

```swift
// Start position + first three moves of the Italian Game.
engine.send("position startpos moves e2e4 e7e5 g1f3 b8c6 f1c4")
engine.send("go depth 22")
```

## New game between searches

```swift
// Reset hash tables between independent positions.
engine.send("ucinewgame")
engine.send("position startpos")
engine.send("go depth 20")
```

## Tear down

```swift
engine.shutdown() // joins the Rust thread, frees state, and finishes output
// Releasing the reference also triggers deinit-based teardown if omitted.
```

Several engines may be live at once; they share one read-only copy of the NNUE
net. After the last engine's `shutdown()` the net is unloaded, and a new
`RecklessEngine` reloads it.
