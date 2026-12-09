// tests/multi_instance.rs — several live engines in one process (Fianchetto-6n4f).
//
// Gates the multi-instance contract of the rk_ffi_* ABI:
//   * concurrent single-thread searches give exactly the output each gives
//     alone (a cross-wired output sink, a shared mutable table or a shared TT
//     would change node counts, PVs or the bestmove — and the kit's parallel
//     annotation would then disagree with serial annotation);
//   * the ~60 MB net is loaded once while any engine holds it and unloaded on
//     the last destroy (a leak here costs a phone 60 MB per engine lifetime);
//   * concurrent create/destroy churn neither crashes, deadlocks, leaks a net
//     reference, nor disturbs a long-lived engine searching through it.
//
// Same net guard as ffi_smoke.rs: skip without the staged net unless
// SWIFTRECKLESS_REQUIRE_NET is set. The tests share process-wide counters, so
// they serialize on TEST_LOCK.
//
// Outputs are compared in debug and release builds alike. (An unoptimized
// build used to differ even between two solo searches: the search stack's
// sentinel pointer dangled — fixed in the fork, a3zo.)

use creckless::ffi::{
    diagnostics, rk_ffi_create, rk_ffi_destroy, rk_ffi_send_command, rk_ffi_set_output_callback,
};
use libc::c_void;
use std::ffi::{c_char, CStr, CString};
use std::path::Path;
use std::sync::{Arc, Barrier, Condvar, Mutex};
use std::time::Duration;

const NET_PATH: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/networks/v54-5478683c.nnue");
const REQUIRE_NET_VAR: &str = "SWIFTRECKLESS_REQUIRE_NET";
/// Deep enough to exercise TT, histories and the net on every engine; kept
/// smaller in unoptimized builds, which search ~30x slower.
const DEPTH: u32 = if cfg!(debug_assertions) { 7 } else { 11 };
const POSITIONS: [&str; 3] = [
    "position startpos moves e2e4 c7c5 g1f3 d7d6",
    "position fen r1bqkb1r/pppp1ppp/2n2n2/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 4 4",
    "position fen 8/5pk1/6p1/8/3R4/6P1/5PK1/3r4 w - - 0 40",
];

static TEST_LOCK: Mutex<()> = Mutex::new(());

fn net_available() -> bool {
    if Path::new(NET_PATH).exists() {
        return true;
    }
    assert!(
        std::env::var(REQUIRE_NET_VAR).map_or(true, |v| v.is_empty()),
        "{REQUIRE_NET_VAR} is set but the NNUE net is not staged at {NET_PATH}"
    );
    eprintln!("[multi_instance] SKIP — NNUE net not staged at {NET_PATH}");
    false
}

struct Collector {
    lines: Mutex<Vec<String>>,
    changed: Condvar,
}

unsafe extern "C" fn collect_line(line: *const c_char, context: *const c_void) {
    if line.is_null() {
        return; // engine-exit sentinel
    }
    let s = unsafe { CStr::from_ptr(line) }.to_string_lossy().into_owned();
    let collector = unsafe { &*(context as *const Collector) };
    collector.lines.lock().unwrap().push(s);
    collector.changed.notify_all();
}

/// One live engine driven through the C ABI.
struct Engine {
    handle: *mut c_void,
    collector: Arc<Collector>,
}

// SAFETY: the handle is used by one test thread at a time; the ABI is
// thread-safe for send/destroy from any thread.
unsafe impl Send for Engine {}

impl Engine {
    fn create_at(path: &str) -> Option<Engine> {
        let net = CString::new(path).unwrap();
        let handle = unsafe { rk_ffi_create(net.as_ptr()) };
        if handle.is_null() {
            return None;
        }
        let collector = Arc::new(Collector { lines: Mutex::new(Vec::new()), changed: Condvar::new() });
        unsafe {
            rk_ffi_set_output_callback(handle, Some(collect_line), Arc::as_ptr(&collector) as *const c_void)
        };
        Some(Engine { handle, collector })
    }

    fn create() -> Engine {
        Engine::create_at(NET_PATH).expect("rk_ffi_create returned NULL")
    }

    fn send(&self, command: &str) {
        let c = CString::new(command).unwrap();
        unsafe { rk_ffi_send_command(self.handle, c.as_ptr()) };
    }

    /// Wait until a line satisfying `done` arrives; return every line since
    /// the last call, including that one.
    fn take_until(&self, done: impl Fn(&str) -> bool) -> Vec<String> {
        let deadline = std::time::Instant::now() + Duration::from_secs(120);
        let mut lines = self.collector.lines.lock().unwrap();
        loop {
            if let Some(i) = lines.iter().position(|l| done(l)) {
                return lines.drain(..=i).collect();
            }
            let now = std::time::Instant::now();
            assert!(now < deadline, "timed out; got {:?}", *lines);
            lines = self.collector.changed.wait_timeout(lines, deadline - now).unwrap().0;
        }
    }

    /// Threads 1, Hash 16, ucinewgame, position — then wait until idle.
    fn prepare(&self, position: &str) {
        self.send("setoption name Threads value 1");
        self.send("setoption name Hash value 16");
        self.send("ucinewgame");
        self.send(position);
        self.send("isready");
        self.take_until(|l| l == "readyok");
    }

    /// Run `go depth N`; return its output with the wall-clock fields removed.
    fn search(&self, depth: u32) -> Vec<String> {
        self.send(&format!("go depth {depth}"));
        normalize(self.take_until(|l| l.starts_with("bestmove")))
    }

    fn destroy(self) {
        unsafe { rk_ffi_destroy(self.handle) };
    }
}

/// `time` and `nps` are wall-clock measurements; everything else in a
/// single-thread fixed-depth search (depth, seldepth, score, nodes, hashfull,
/// pv, bestmove) must be deterministic.
fn normalize(lines: Vec<String>) -> Vec<String> {
    lines
        .into_iter()
        .map(|line| {
            let tokens: Vec<&str> = line.split(' ').collect();
            let mut kept = Vec::with_capacity(tokens.len());
            let mut i = 0;
            while i < tokens.len() {
                if matches!(tokens[i], "time" | "nps") && i + 1 < tokens.len() {
                    i += 2;
                    continue;
                }
                kept.push(tokens[i]);
                i += 1;
            }
            kept.join(" ")
        })
        .collect()
}

fn solo_search(position: &str) -> Vec<String> {
    let engine = Engine::create();
    engine.prepare(position);
    let result = engine.search(DEPTH);
    engine.destroy();
    result
}

#[test]
fn concurrent_searches_match_solo_searches_and_share_one_net() {
    let _guard = TEST_LOCK.lock().unwrap_or_else(|p| p.into_inner());
    if !net_available() {
        return;
    }

    let solo: Vec<Vec<String>> = POSITIONS.iter().map(|p| solo_search(p)).collect();
    for result in &solo {
        assert!(result.last().unwrap().starts_with("bestmove "), "{result:?}");
        assert!(result.iter().any(|l| l.starts_with(&format!("info depth {DEPTH} "))), "{result:?}");
    }
    assert_eq!(diagnostics::net_reference_count(), 0);

    // Twice, so a nondeterminism that only shows up sometimes has two chances.
    for _round in 0..2 {
        let loads_before = diagnostics::net_load_count();
        let all_created = Arc::new(Barrier::new(POSITIONS.len()));
        let all_searched = Arc::new(Barrier::new(POSITIONS.len()));
        let workers: Vec<_> = POSITIONS
            .iter()
            .map(|position| {
                let all_created = Arc::clone(&all_created);
                let all_searched = Arc::clone(&all_searched);
                std::thread::spawn(move || {
                    let engine = Engine::create();
                    all_created.wait();
                    engine.prepare(position);
                    let result = engine.search(DEPTH);
                    // Hold every engine until all searches finish, so all
                    // overlap for the whole search.
                    all_searched.wait();
                    let refs_while_live = diagnostics::net_reference_count();
                    engine.destroy();
                    (result, refs_while_live)
                })
            })
            .collect();
        let concurrent: Vec<_> = workers.into_iter().map(|w| w.join().unwrap()).collect();

        for (i, (result, refs_while_live)) in concurrent.iter().enumerate() {
            assert!(result.last().unwrap().starts_with("bestmove "), "{result:?}");
            assert_eq!(result, &solo[i], "position {i}: concurrent output differs from solo");
            assert!(*refs_while_live >= 1);
        }
        assert_eq!(
            diagnostics::net_load_count() - loads_before,
            1,
            "three overlapping engines must load the net exactly once"
        );
        assert_eq!(diagnostics::net_reference_count(), 0, "last destroy must release the net");
    }
}

/// Resident set size of this process in KiB, via `ps` (macOS and Linux).
fn resident_kib() -> u64 {
    let out = std::process::Command::new("ps")
        .args(["-o", "rss=", "-p", &std::process::id().to_string()])
        .output()
        .expect("ps");
    String::from_utf8_lossy(&out.stdout).trim().parse().expect("rss")
}

#[test]
fn repeated_create_destroy_reloads_once_per_lifetime_and_does_not_leak() {
    let _guard = TEST_LOCK.lock().unwrap_or_else(|p| p.into_inner());
    if !net_available() {
        return;
    }

    for _ in 0..3 {
        Engine::create().destroy();
    }
    let baseline_kib = resident_kib();
    let loads_before = diagnostics::net_load_count();
    const CYCLES: u64 = 30;
    for _ in 0..CYCLES {
        let engine = Engine::create();
        engine.prepare(POSITIONS[0]);
        engine.search(4);
        engine.destroy();
    }
    assert_eq!(diagnostics::net_load_count() - loads_before, CYCLES, "each sequential lifetime reloads");
    assert_eq!(diagnostics::net_reference_count(), 0);
    // Coarse by necessity: the macOS allocator keeps freed pages resident, and
    // the unmodified engine already drifts by a few MB per lifetime there
    // (measured on the pre-change code too). A net leaked per lifetime would
    // be 30 x 60 MB = 1.8 GB; the bound is ten nets.
    let grown_kib = resident_kib().saturating_sub(baseline_kib);
    assert!(grown_kib < 600 * 1024, "resident memory grew {grown_kib} KiB over {CYCLES} lifetimes");
}

#[test]
fn concurrent_create_destroy_stress_leaves_a_live_engine_untouched() {
    let _guard = TEST_LOCK.lock().unwrap_or_else(|p| p.into_inner());
    if !net_available() {
        return;
    }

    let expected = solo_search(POSITIONS[1]);

    // A long-lived engine holds the net through the churn, so the churn must
    // never reload or unload it, and its searches must stay exact.
    let anchor = Engine::create();
    let loads_before = diagnostics::net_load_count();

    const THREADS: usize = 6;
    const ITERATIONS: usize = 8;
    let churn: Vec<_> = (0..THREADS)
        .map(|t| {
            std::thread::spawn(move || {
                for i in 0..ITERATIONS {
                    let engine = Engine::create();
                    match (t + i) % 3 {
                        // Destroy immediately after create.
                        0 => {}
                        // Destroy while idle after a short search.
                        1 => {
                            engine.prepare(POSITIONS[i % POSITIONS.len()]);
                            engine.search(3);
                        }
                        // Destroy in the middle of an infinite search.
                        _ => {
                            engine.prepare(POSITIONS[i % POSITIONS.len()]);
                            engine.send("go infinite");
                            engine.take_until(|l| l.starts_with("info depth 2 "));
                        }
                    }
                    engine.destroy();
                }
            })
        })
        .collect();

    for _ in 0..2 {
        anchor.prepare(POSITIONS[1]);
        let result = anchor.search(DEPTH);
        assert!(result.last().unwrap().starts_with("bestmove "), "{result:?}");
        assert_eq!(result, expected, "live engine's search changed under churn");
    }
    for worker in churn {
        worker.join().unwrap();
    }

    assert_eq!(diagnostics::net_load_count(), loads_before, "net reloaded while an engine held it");
    assert_eq!(diagnostics::net_reference_count(), 1);
    anchor.destroy();
    assert_eq!(diagnostics::net_reference_count(), 0);
}

#[test]
fn a_different_net_is_refused_while_engines_share_one() {
    let _guard = TEST_LOCK.lock().unwrap_or_else(|p| p.into_inner());
    if !net_available() {
        return;
    }

    let dir = Path::new(env!("CARGO_TARGET_TMPDIR")).join("multi_instance_nets");
    std::fs::create_dir_all(&dir).unwrap();
    let same = dir.join("same-bytes.nnue");
    let different = dir.join("one-byte-changed.nnue");
    let mut bytes = std::fs::read(NET_PATH).unwrap();
    std::fs::write(&same, &bytes).unwrap();
    let last = bytes.len() - 1;
    bytes[last] ^= 1;
    std::fs::write(&different, &bytes).unwrap();

    let first = Engine::create();
    let loads_before = diagnostics::net_load_count();
    assert!(
        Engine::create_at(different.to_str().unwrap()).is_none(),
        "an engine with different weights joined the shared net"
    );
    let same_net_elsewhere = Engine::create_at(same.to_str().unwrap()).expect("same net at another path");
    assert_eq!(diagnostics::net_load_count(), loads_before);
    assert_eq!(diagnostics::net_reference_count(), 2);

    // The same PATH now holding different bytes must be re-read and refused,
    // not waved through because the path matches the shared net's.
    let rewritten = dir.join("rewritten.nnue");
    std::fs::write(&rewritten, std::fs::read(NET_PATH).unwrap()).unwrap();
    first.destroy();
    same_net_elsewhere.destroy();
    let holder = Engine::create_at(rewritten.to_str().unwrap()).expect("net at the rewritten path");
    std::fs::remove_file(&rewritten).unwrap(); // new inode, as an atomic replace would give
    std::fs::write(&rewritten, &bytes).unwrap();
    assert!(
        Engine::create_at(rewritten.to_str().unwrap()).is_none(),
        "a changed file at the shared net's path joined the shared net"
    );
    // Put the identical net back (new identity again): accepted, no reload.
    std::fs::remove_file(&rewritten).unwrap();
    std::fs::write(&rewritten, std::fs::read(NET_PATH).unwrap()).unwrap();
    let loads = diagnostics::net_load_count();
    let again = Engine::create_at(rewritten.to_str().unwrap()).expect("identical net rewritten in place");
    assert_eq!(diagnostics::net_load_count(), loads);
    again.destroy();
    holder.destroy();
    assert_eq!(diagnostics::net_reference_count(), 0);

    let _ = std::fs::remove_dir_all(&dir);
}
