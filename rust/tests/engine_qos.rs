// tests/engine_qos.rs — engine and search threads run at utility QoS on Apple
// (Fianchetto-92xcy).
//
// Gates: the engine (UCI loop) thread runs at QOS_CLASS_UTILITY even when the
// engine is created from a userInitiated caller. Search workers do NOT yet: on
// Darwin a new pthread starts at default QoS, so they need the Reckless fork
// change (ignored test `search_workers_run_at_utility_qos`). How it breaks by
// accident: the spawn path loses its QoS call (or someone moves engine
// startup to a thread builder that cannot set it), and the workers silently
// inherit the creating Swift queue's QoS again. What the user loses: search
// workers compete with the main thread at the same class, which on the
// Stockfish path produced 300-380 ms Microhangs while scrolling.
//
// The probe reads the QoS of the thread delivering each output line, inside
// the C callback, so it observes the real engine-owned threads rather than a
// mock. Same net guard as multi_instance.rs.
#![cfg(target_vendor = "apple")]

use creckless::ffi::{
    rk_ffi_create, rk_ffi_destroy, rk_ffi_send_command, rk_ffi_set_output_callback,
};
use libc::c_void;
use std::ffi::{c_char, CStr, CString};
use std::path::Path;
use std::sync::{Condvar, Mutex};
use std::time::{Duration, Instant};

const NET_PATH: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/networks/v54-5478683c.nnue");
const REQUIRE_NET_VAR: &str = "SWIFTRECKLESS_REQUIRE_NET";

fn net_available() -> bool {
    if Path::new(NET_PATH).exists() {
        return true;
    }
    assert!(
        std::env::var(REQUIRE_NET_VAR).map_or(true, |v| v.is_empty()),
        "{REQUIRE_NET_VAR} is set but the NNUE net is not staged at {NET_PATH}"
    );
    eprintln!("[engine_qos] SKIP — NNUE net not staged at {NET_PATH}");
    false
}

/// (line, QoS class of the delivering thread, that thread's id)
struct Probe {
    lines: Mutex<Vec<(String, u32, u64)>>,
    changed: Condvar,
}

fn current_qos() -> u32 {
    let mut class = libc::qos_class_t::QOS_CLASS_UNSPECIFIED;
    let mut priority = 0;
    let rc =
        unsafe { libc::pthread_get_qos_class_np(libc::pthread_self(), &mut class, &mut priority) };
    assert_eq!(rc, 0);
    class as u32
}

fn current_thread_id() -> u64 {
    let mut id = 0u64;
    unsafe { libc::pthread_threadid_np(0 as libc::pthread_t, &mut id) };
    id
}

unsafe extern "C" fn record_line(line: *const c_char, context: *const c_void) {
    if line.is_null() {
        return; // engine-exit sentinel
    }
    let text = unsafe { CStr::from_ptr(line) }
        .to_string_lossy()
        .into_owned();
    let probe = unsafe { &*(context as *const Probe) };
    probe
        .lines
        .lock()
        .unwrap()
        .push((text, current_qos(), current_thread_id()));
    probe.changed.notify_all();
}

fn wait_for(probe: &Probe, done: impl Fn(&str) -> bool) {
    let deadline = Instant::now() + Duration::from_secs(120);
    let mut lines = probe.lines.lock().unwrap();
    while !lines.iter().any(|(l, _, _)| done(l)) {
        let now = Instant::now();
        assert!(now < deadline, "timed out; got {:?}", *lines);
        lines = probe.changed.wait_timeout(lines, deadline - now).unwrap().0;
    }
}

/// Creates an engine from a userInitiated thread, runs a 2-thread search and
/// returns every output line with the QoS and id of the thread delivering it.
fn run_probe_search() -> Vec<(String, u32, u64)> {
    // A creator above utility: if QoS were inherited, engine threads would
    // run here; in fact Darwin starts new threads at default.
    let rc = unsafe {
        libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_USER_INITIATED, 0)
    };
    assert_eq!(rc, 0);

    let net = CString::new(NET_PATH).unwrap();
    let handle = unsafe { rk_ffi_create(net.as_ptr()) };
    assert!(!handle.is_null(), "rk_ffi_create returned NULL");
    let probe = Box::new(Probe {
        lines: Mutex::new(Vec::new()),
        changed: Condvar::new(),
    });
    unsafe {
        rk_ffi_set_output_callback(
            handle,
            Some(record_line),
            &*probe as *const Probe as *const c_void,
        )
    };
    let send = |command: &str| {
        let c = CString::new(command).unwrap();
        unsafe { rk_ffi_send_command(handle, c.as_ptr()) };
    };
    send("setoption name Threads value 2");
    send("position startpos");
    send("isready");
    wait_for(&probe, |l| l == "readyok");
    send("go depth 8");
    wait_for(&probe, |l| l.starts_with("bestmove"));
    unsafe { rk_ffi_destroy(handle) };
    let lines = probe.lines.lock().unwrap().clone();
    lines
}

const UTILITY: u32 = libc::qos_class_t::QOS_CLASS_UTILITY as u32;

#[test]
fn engine_thread_runs_at_utility_qos_whatever_the_creator_runs_at() {
    if !net_available() {
        return;
    }
    let lines = run_probe_search();
    // `readyok` is answered by the engine (UCI loop) thread itself.
    let (_, class, _) = lines.iter().find(|(l, _, _)| l == "readyok").unwrap();
    assert_eq!(
        *class, UTILITY,
        "engine thread at QoS {class:#x}, not utility"
    );
}

/// The search workers are spawned by the Reckless fork with plain pthread
/// attributes, and Darwin's pthread_create does not inherit QoS, so they run
/// at default until the fork's spawn_inheriting_sink copies the spawning
/// thread's QoS (fork patch for Fianchetto-92xcy; un-ignore with the tag bump).
#[test]
#[ignore = "needs the Reckless fork tag that inherits QoS in spawn_inheriting_sink (Fianchetto-92xcy)"]
fn search_workers_run_at_utility_qos() {
    if !net_available() {
        return;
    }
    let lines = run_probe_search();
    let uci_thread = lines.iter().find(|(l, _, _)| l == "readyok").unwrap().2;
    let search_thread = lines
        .iter()
        .find(|(l, _, _)| l.starts_with("info depth"))
        .unwrap()
        .2;
    // Otherwise this would only re-test the engine thread.
    assert_ne!(
        uci_thread, search_thread,
        "search output came from the engine thread"
    );
    for (line, class, _) in &lines {
        assert_eq!(
            *class, UTILITY,
            "line {line:?} came from a thread at QoS {class:#x}, not utility"
        );
    }
}
