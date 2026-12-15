// creckless/src/ffi.rs
//
// C FFI surface for the SwiftReckless bridge.
//
// ── Threading model ──────────────────────────────────────────────────────────
//
// PER-INSTANCE ENGINES — SHARED READ-ONLY NET (Fianchetto-6n4f)
// Each engine instance owns an mpsc channel (Sender in EngineState; Receiver
// passed into reckless::run_io on a dedicated thread), its own search state,
// transposition table and worker pool, and its own output sink (the fork routes
// every engine-owned thread's UCI output to the sink of the engine that spawned
// it).  There is NO fd redirection, NO dup2, NO pipe — fd 0 and fd 1 are
// never touched.  Any number of engines may be live at once.
//
// What IS process-global in the engine, and how each is shared safely:
//   * NNUE weights (`reckless::nnue::PARAMETERS`, ~60 MB): immutable once
//     installed. `NetRegistry` below loads them on the first create, counts a
//     reference per live engine, and unloads on the last clean destroy.
//   * Attack/cuckoo/threat lookup tables (`static mut` in lookup.rs and
//     nnue/threats.rs): written exactly once under `std::sync::Once` by the
//     first `run_io`, read-only afterwards; concurrent first calls block until
//     initialisation completes.
//   * Everything else a search touches (TT, histories, counters, status,
//     thread pool, settings) lives in the engine's own SharedContext.
//
// rk_ffi_create:
//   0. Take a NetLease: load the net if no engine holds it, else reuse it
//      (after checking that the requested file is the same net).
//   1. Create an mpsc channel (tx stored in EngineState; rx consumed by the
//      engine thread).
//   2. Create Arc<Mutex<SharedCallback>> shared between EngineState and the
//      output closure.
//   3. Spawn ONE engine thread: calls reckless::run_io(VecDeque::new(), rx,
//      Box::new(move |line| { /* look up C callback + call it */ })).
//      This thread blocks reading from the channel until "quit" or channel close.
//
// STUCK-THREAD POISON IS PER INSTANCE. If the startup handshake times out and
// the engine thread cannot be joined, create returns NULL, detaches that
// thread and leaks ITS NetLease, so the net can never be unloaded underneath
// it. Other engines — already live or created later — are unaffected: the
// detached thread owns no process-wide slot and its output sink is its own.
//
// rk_ffi_send_command:
//   tx.send(cmd_string) — thread-safe by mpsc contract.
//
// rk_ffi_set_output_callback:
//   Store callback+context into the shared Arc<Mutex<SharedCallback>>.  Lines
//   that arrive before the callback is set are dropped (same contract as the
//   old fd-redirect model).
//
// rk_ffi_destroy — SHUTDOWN ORDER (deadlock-free reasoning):
//   A. Send "quit" through the channel.  reckless::run_io's message loop reads
//      it, breaks, and run_io returns, clearing the output sink.  Engine thread
//      exits.
//   B. Drop the Sender (closes the channel).  Backup in case "quit" was already
//      processed; also guarantees the channel is closed so run_io sees
//      Err(RecvError) if the quit message raced.
//   C. Join the engine thread.  After join all UCI output has been delivered.
//   D. Drop the Box<EngineState> — resources freed, including its NetLease
//      (the last lease unloads the net; the engine thread and its whole
//      worker pool are joined by then).
//
//   WHY THIS ORDER IS DEADLOCK-FREE:
//   - The engine thread only blocks on channel recv() or search.  It holds no
//     lock that the destructor needs.
//   - The output closure holds Arc<Mutex<SharedCallback>>.  The closure fires
//     from inside run_io on the engine thread.  We join the engine thread before
//     dropping EngineState, so the Arc refcount reaches zero safely.
//   - No fd manipulation means no risk of restoring the wrong fd or racing with
//     another process that also manipulates fd 0/1.
//
// CALLBACK ORDERING:
//   Same as the old model: the app sets the callback after rk_ffi_create and
//   before sending any command that produces output.

use libc::{c_char, c_void};
use std::collections::VecDeque;
use std::ffi::{CStr, CString};
use std::io;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread;
use std::time::Duration;

// ── Types ─────────────────────────────────────────────────────────────────────

/// C-visible callback type (matches RecklessBridge.h).
pub type RKOutputCallback =
    Option<unsafe extern "C" fn(line: *const c_char, context: *const c_void)>;

/// Shared between EngineState and the output closure on the engine thread.
struct SharedCallback {
    callback: RKOutputCallback,
    callback_context: *const c_void,
}

// SAFETY: callback_context is an opaque void* managed by the Swift caller.
// SwiftReckless guarantees the pointed-to object outlives the engine
// (same contract as StockfishBridge.cpp).
unsafe impl Send for SharedCallback {}
unsafe impl Sync for SharedCallback {}

/// Heap-allocated engine state.  Owned by the caller between
/// rk_ffi_create and rk_ffi_destroy.
struct EngineState {
    /// Sender half of the command channel.  Send UCI command strings here.
    sender: Mutex<Option<std::sync::mpsc::Sender<String>>>,
    /// Engine thread handle.
    engine_handle: Option<thread::JoinHandle<()>>,
    /// Shared callback state (also held by the engine thread's output closure).
    shared_cb: Arc<Mutex<SharedCallback>>,
    /// This engine's reference on the shared NNUE net. Declared after
    /// `engine_handle`, and only dropped once destroy has joined the engine
    /// thread, so the net outlives every reader.
    _net_lease: NetLease,
}

// SAFETY: See SharedCallback above.
unsafe impl Send for EngineState {}
unsafe impl Sync for EngineState {}

// ── Shared NNUE net: load once, refcount, unload on last destroy ────────────

struct NetRegistry {
    /// Live (or deliberately leaked) leases. The net is installed iff > 0.
    refs: usize,
    /// Path the installed net was read from, and that file's identity when it
    /// was read: a create naming the same, unchanged file skips the 60 MB read.
    path: Option<String>,
    identity: Option<FileIdentity>,
    /// Content fingerprint of the installed net. Any create that cannot take
    /// the fast path (another path, or the same path whose file has changed)
    /// must read a net with this fingerprint, or it would silently evaluate
    /// with weights it did not ask for.
    fingerprint: u64,
    /// Diagnostics: how many times a net was read and installed.
    loads: u64,
}

fn net_registry() -> &'static Mutex<NetRegistry> {
    static REGISTRY: OnceLock<Mutex<NetRegistry>> = OnceLock::new();
    REGISTRY.get_or_init(|| {
        Mutex::new(NetRegistry {
            refs: 0,
            path: None,
            identity: None,
            fingerprint: 0,
            loads: 0,
        })
    })
}

fn lock_net_registry() -> std::sync::MutexGuard<'static, NetRegistry> {
    // Nothing panics while holding this lock, but never let a poisoned lock
    // turn every later create/destroy into a panic across the C boundary.
    net_registry()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// A cheap, non-cryptographic content fingerprint. The Swift layer already
/// checks the net before every create (its pinned SHA-256, or only its size
/// for a net inside a code-signed bundle); this only has to tell two different
/// nets apart within one process.
fn net_fingerprint(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0x9E37_79B9_7F4A_7C15 ^ bytes.len() as u64;
    let mut chunks = bytes.chunks_exact(8);
    for chunk in &mut chunks {
        let word = u64::from_le_bytes(chunk.try_into().unwrap());
        hash = (hash ^ word).wrapping_mul(0x0000_0100_0000_01B3).rotate_left(29);
    }
    for &byte in chunks.remainder() {
        hash = (hash ^ byte as u64).wrapping_mul(0x0000_0100_0000_01B3);
    }
    hash
}

/// The net file's bytes for the duration of one load: a read-only private
/// mapping on unix, an owned buffer elsewhere.
///
/// `std::fs::read` held a second, dirty ~60 MB heap copy alive while
/// `load_network` made the copy it keeps, so a cold create peaked at twice the
/// net in memory footprint. A mapping's pages are clean and file-backed: the
/// kernel can drop them under pressure and they do not count towards the
/// footprint jetsam judges, and the mapping is released as soon as the load
/// returns. They still appear in resident-set size while mapped.
///
/// Limitation: a file truncated by another process while it is mapped makes
/// the next read of a vanished page raise SIGBUS. Nets live in the app bundle
/// or a directory only `RecklessNetworkLoader.ensure` writes (by atomic
/// rename, which leaves a mapped old inode intact), so this is documented
/// rather than guarded.
enum NetBytes {
    #[cfg(unix)]
    Mapped { ptr: *mut c_void, len: usize },
    Owned(Vec<u8>),
}

impl NetBytes {
    #[cfg(unix)]
    fn open(path: &str) -> Result<NetBytes, String> {
        use std::os::unix::io::AsRawFd;
        let file = std::fs::File::open(path)
            .map_err(|e| format!("failed to open net file '{path}': {e}"))?;
        let len = file
            .metadata()
            .map_err(|e| format!("failed to stat net file '{path}': {e}"))?
            .len();
        let len = usize::try_from(len)
            .map_err(|_| format!("net file '{path}' is too large to map"))?;
        if len == 0 {
            // mmap rejects zero lengths; load_network rejects the size anyway.
            return Ok(NetBytes::Owned(Vec::new()));
        }
        // SAFETY: a fresh read-only private mapping of an open file; the fd
        // may be closed once mmap returns (the mapping keeps the file alive).
        let ptr = unsafe {
            libc::mmap(
                std::ptr::null_mut(),
                len,
                libc::PROT_READ,
                libc::MAP_PRIVATE,
                file.as_raw_fd(),
                0,
            )
        };
        if ptr == libc::MAP_FAILED {
            return Err(format!(
                "failed to map net file '{path}': {}",
                io::Error::last_os_error()
            ));
        }
        // Advisory only: both passes (fingerprint, then copy) are sequential.
        // SAFETY: `ptr`/`len` are the live mapping just created above and
        // checked against MAP_FAILED; madvise only hints the kernel, and its
        // result is deliberately ignored because failure is harmless.
        unsafe { libc::madvise(ptr, len, libc::MADV_SEQUENTIAL) };
        Ok(NetBytes::Mapped { ptr, len })
    }

    #[cfg(not(unix))]
    fn open(path: &str) -> Result<NetBytes, String> {
        std::fs::read(path)
            .map(NetBytes::Owned)
            .map_err(|e| format!("failed to read net file '{path}': {e}"))
    }
}

impl std::ops::Deref for NetBytes {
    type Target = [u8];
    fn deref(&self) -> &[u8] {
        match self {
            #[cfg(unix)]
            // SAFETY: the mapping is live and read-only until drop.
            NetBytes::Mapped { ptr, len } => unsafe {
                std::slice::from_raw_parts(*ptr as *const u8, *len)
            },
            NetBytes::Owned(bytes) => bytes,
        }
    }
}

impl Drop for NetBytes {
    fn drop(&mut self) {
        #[cfg(unix)]
        if let NetBytes::Mapped { ptr, len } = *self {
            // SAFETY: unmapping the mapping created in `open`; no slice into
            // it outlives `self`.
            unsafe { libc::munmap(ptr, len) };
        }
    }
}

/// One engine's reference on the shared net. Dropping the last one unloads
/// the net. A stuck engine thread's lease is `mem::forget`-ed instead, so the
/// net stays resident for that thread for the rest of the process.
struct NetLease {
    _private: (),
}

/// Cheap identity of a file on disk: a replaced or rewritten net changes at
/// least one of these.
#[derive(Clone, PartialEq, Eq, Debug)]
struct FileIdentity {
    len: u64,
    modified: Option<std::time::SystemTime>,
    #[cfg(unix)]
    device: u64,
    #[cfg(unix)]
    inode: u64,
}

fn file_identity(path: &str) -> Result<FileIdentity, String> {
    let metadata =
        std::fs::metadata(path).map_err(|e| format!("failed to stat net file '{path}': {e}"))?;
    #[cfg(unix)]
    use std::os::unix::fs::MetadataExt;
    Ok(FileIdentity {
        len: metadata.len(),
        modified: metadata.modified().ok(),
        #[cfg(unix)]
        device: metadata.dev(),
        #[cfg(unix)]
        inode: metadata.ino(),
    })
}

impl NetLease {
    fn acquire(path: &str) -> Result<NetLease, String> {
        // Fast path: engines already share the net read from this very file,
        // and the file is unchanged since — no read at all.
        let identity_before_read = file_identity(path)?;
        {
            let mut registry = lock_net_registry();
            if registry.refs > 0
                && registry.path.as_deref() == Some(path)
                && registry.identity.as_ref() == Some(&identity_before_read)
            {
                registry.refs += 1;
                return Ok(NetLease { _private: () });
            }
        }

        // Map and fingerprint the ~60 MB file OUTSIDE the registry lock, so a
        // slow disk never stalls other creates or a destroy's unload. Mapping
        // rather than reading means the only anonymous (dirty) copy of the net
        // is the one load_network installs (Fianchetto-49suh).
        let bytes = NetBytes::open(path)?;
        let fingerprint = net_fingerprint(&bytes);

        // Commit under the lock. Two creates may both have read; whichever
        // commits first installs the net, and the other is checked against it.
        let mut registry = lock_net_registry();
        if registry.refs > 0 {
            if fingerprint != registry.fingerprint {
                return Err(format!(
                    "net file '{path}' differs from the net already shared by live engines \
                     ('{}'); every concurrent engine must use the same net",
                    registry.path.as_deref().unwrap_or("?")
                ));
            }
            if registry.path.as_deref() == Some(path) {
                // Same contents under a new identity (touched or replaced with
                // an identical file): remember it so the next create is fast.
                registry.identity = Some(identity_before_read);
            }
            registry.refs += 1;
            return Ok(NetLease { _private: () });
        }

        eprintln!("[creckless] rk_ffi_create: loading NNUE net from {path}");
        // Installing (the one 60 MB anonymous copy) stays under the lock so it is ordered
        // against the last lease's unload.
        match reckless::nnue::load_network(&bytes) {
            Ok(()) => {}
            // Unreachable with refs == 0 unless a net was installed outside this
            // registry; keep the pre-registry "continue" behaviour.
            Err(e) if e.contains("already loaded") => {
                eprintln!("[creckless] rk_ffi_create: NNUE net already loaded, continuing")
            }
            Err(e) => return Err(format!("load_network failed: {e}")),
        }
        eprintln!(
            "[creckless] rk_ffi_create: NNUE net loaded ({} bytes)",
            bytes.len()
        );
        registry.refs = 1;
        registry.path = Some(path.to_owned());
        registry.identity = Some(identity_before_read);
        registry.fingerprint = fingerprint;
        registry.loads += 1;
        Ok(NetLease { _private: () })
    }
}

impl Drop for NetLease {
    fn drop(&mut self) {
        let mut registry = lock_net_registry();
        registry.refs -= 1;
        if registry.refs == 0 {
            registry.path = None;
            registry.identity = None;
            registry.fingerprint = 0;
            // SAFETY: refs == 0 means every engine that could read the net has
            // had its engine thread (and therefore its run_io worker pool and
            // listener) joined — leases are only dropped after that join — and
            // stuck engines leak their lease, so they never get here. Unloading
            // under the registry lock orders it before any later load.
            unsafe { reckless::nnue::unload_network() };
        }
    }
}

/// Test and diagnostic hooks (not part of the C ABI).
#[doc(hidden)]
pub mod diagnostics {
    /// How many times a net file has been read and installed in this process.
    pub fn net_load_count() -> u64 {
        super::lock_net_registry().loads
    }

    /// Live engines holding the shared net (including leaked stuck engines).
    pub fn net_reference_count() -> usize {
        super::lock_net_registry().refs
    }
}

// ── Failure containment and command validation ──────────────────────────────

const MAX_HASH_MIB: usize = 262_144;
const MIN_THREAD_OPTION: usize = 1;
const MIN_RECKLESS_THREAD_LIMIT: usize = 512;
const MAX_MOVE_OVERHEAD_MS: u64 = 2_000;
const MAX_MULTI_PV: usize = 256;

/// Mirrors the pinned engine's advertised `Threads` maximum without reaching
/// into its private `threadpool` module.
fn maximum_reckless_threads() -> usize {
    thread::available_parallelism()
        .map(|count| count.get().saturating_mul(4).max(MIN_RECKLESS_THREAD_LIMIT))
        .unwrap_or(MIN_RECKLESS_THREAD_LIMIT)
}

fn parses_inclusive<T>(value: &str, minimum: T, maximum: T) -> bool
where
    T: std::str::FromStr + PartialOrd,
{
    value
        .parse::<T>()
        .map(|parsed| parsed >= minimum && parsed <= maximum)
        .unwrap_or(false)
}

/// The pinned Reckless parser still uses `parse().unwrap()` for these exact
/// command shapes. `rk_ffi_send_command` is a public raw-string boundary, so a
/// malformed value must be rejected before it can reach a release engine.
/// Other `setoption` shapes fall through to the engine's non-panicking
/// "unknown option" handling. Unexpected engine defects are separately
/// contained at the engine-thread boundary below.
fn command_avoids_known_parser_abort(command: &str) -> bool {
    let tokens = command.split_whitespace().collect::<Vec<_>>();
    match tokens.as_slice() {
        ["setoption", "name", "Hash", "value", value] => {
            parses_inclusive(value, 1usize, MAX_HASH_MIB)
        }
        ["setoption", "name", "Threads", "value", value] => {
            parses_inclusive(value, MIN_THREAD_OPTION, maximum_reckless_threads())
        }
        ["setoption", "name", "MoveOverhead", "value", value] => {
            parses_inclusive(value, 0u64, MAX_MOVE_OVERHEAD_MS)
        }
        ["setoption", "name", "MultiPV", "value", value] => {
            parses_inclusive(value, 1usize, MAX_MULTI_PV)
        }
        ["setoption", "name", "UCI_Chess960" | "Minimal", "value", value] => {
            matches!(*value, "true" | "false")
        }
        // The engine's perft implementation subtracts one from depth before
        // recurring. Reject zero as well as values that fail usize parsing.
        ["perft", depth] => parses_inclusive(depth, 1usize, usize::MAX),
        _ => true,
    }
}

fn spawn_engine_thread_with<F, S>(thread_main: F, spawn: S) -> io::Result<thread::JoinHandle<()>>
where
    F: FnOnce() + Send + 'static,
    S: FnOnce(thread::Builder, F) -> io::Result<thread::JoinHandle<()>>,
{
    let builder = thread::Builder::new()
        .name("reckless-uci".into())
        .stack_size(8 * 1024 * 1024); // 8 MB — search is stack-heavy
    spawn(builder, thread_main)
}

/// On Apple platforms, drop the calling (engine/UCI) thread to
/// QOS_CLASS_UTILITY before the engine starts. Only this thread is affected:
/// on Darwin a new pthread starts at the default QoS rather than inheriting
/// its creator's, so the search worker pool and listener threads (created by
/// the pinned engine with plain pthread attributes) stay at default QoS until
/// the fork patch (.lane-scratch/reckless-fork-92xcy-inherit-qos.patch) lands
/// (Fianchetto-92xcy). Mirrors SwiftStockfish's StockfishBridge.cpp, whose
/// Instruments trace showed Microhangs when search workers ran above utility
/// and starved main-thread SwiftUI commits. A no-op elsewhere.
fn run_at_engine_qos() {
    #[cfg(target_vendor = "apple")]
    // SAFETY: changes only the calling thread's own QoS; failure (an
    // out-of-range class, impossible here) leaves the inherited QoS.
    unsafe {
        libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_UTILITY, 0);
    }
}

fn spawn_engine_thread<F>(thread_main: F) -> io::Result<thread::JoinHandle<()>>
where
    F: FnOnce() + Send + 'static,
{
    spawn_engine_thread_with(thread_main, |builder, main| builder.spawn(main))
}

/// Contain panics raised by the pinned engine (including worker-thread
/// creation failures propagated by its joins) inside the Rust engine thread.
/// The release profile must remain `panic = "unwind"` for this boundary to be
/// effective.
fn run_engine_contained<F>(engine_main: F) -> bool
where
    F: FnOnce(),
{
    catch_unwind(AssertUnwindSafe(engine_main)).is_ok()
}

// ── FFI functions (rk_ffi_* prefix) ──────────────────────────────────────────

/// Create and start a Reckless engine instance.
///
/// `network_path` must be a valid NUL-terminated C string pointing to the
/// Reckless NNUE net file (e.g. "v54-5478683c.nnue").  NULL is not accepted.
///
/// Returns an opaque non-NULL pointer on success, NULL on failure.
/// The returned pointer must be passed to rk_ffi_destroy exactly once.
///
/// # Safety
/// `network_path` must be a valid NUL-terminated C string (not NULL).
#[no_mangle]
pub unsafe extern "C" fn rk_ffi_create(network_path: *const c_char) -> *mut c_void {
    // ── 0. Reference (loading if needed) the NNUE net at the supplied path ────
    if network_path.is_null() {
        eprintln!("[creckless] rk_ffi_create: network_path is NULL — net is required");
        return std::ptr::null_mut();
    }
    let net_path_str = match CStr::from_ptr(network_path).to_str() {
        Ok(s) => s.to_owned(),
        Err(_) => {
            eprintln!("[creckless] rk_ffi_create: network_path is not valid UTF-8");
            return std::ptr::null_mut();
        }
    };
    // Several engines may be live at once; they share the read-only net.
    let net_lease = match NetLease::acquire(&net_path_str) {
        Ok(lease) => lease,
        Err(e) => {
            eprintln!("[creckless] rk_ffi_create: {e}");
            return std::ptr::null_mut();
        }
    };

    // ── 1. Create the command channel ─────────────────────────────────────────
    let (tx, rx) = std::sync::mpsc::channel::<String>();

    // ── 2. Shared callback state ──────────────────────────────────────────────
    let shared_cb = Arc::new(Mutex::new(SharedCallback {
        callback: None,
        callback_context: std::ptr::null(),
    }));
    let shared_cb_engine = Arc::clone(&shared_cb);
    // A second handle used only to emit an end-of-output signal when the engine
    // thread exits (see the thread body below).
    let shared_cb_exit = Arc::clone(&shared_cb);
    // `rk_ffi_create` must not return while run_io is still constructing its
    // worker pool. An immediate destroy in that window exposed a Reckless
    // startup/teardown race that could hang the join. A private isready probe
    // gives us an unambiguous "message loop is live" handshake.
    let (startup_ready_tx, startup_ready_rx) = std::sync::mpsc::channel::<()>();
    let startup_probe_pending = std::sync::atomic::AtomicBool::new(true);

    // ── 3. Spawn engine thread ────────────────────────────────────────────────
    // reckless::run_io blocks until "quit" or channel close.
    // The output closure captures shared_cb_engine and fires for every UCI line.
    let engine_handle = match spawn_engine_thread(move || {
        // Lowers only this engine (UCI) thread to utility, before run_io.
        // Worker and listener threads start at default QoS on Darwin until the
        // fork patch lands (Fianchetto-92xcy).
        run_at_engine_qos();
        let completed_without_panic = run_engine_contained(|| {
            reckless::run_io(
                VecDeque::new(),
                rx,
                Box::new(move |line: &str| {
                    if line == "readyok"
                        && startup_probe_pending.swap(false, std::sync::atomic::Ordering::AcqRel)
                    {
                        // The private startup probe's answer is the engine's
                        // first readyok (isready is the first command it
                        // receives). Consume it here: create returns as soon
                        // as this send lands, and the host installs its
                        // callback right after, so forwarding it would race
                        // a stray readyok into the client's output, where it
                        // can satisfy the client's own isready barrier early.
                        let _ = startup_ready_tx.send(());
                        return;
                    }
                    let cb_guard = shared_cb_engine.lock().unwrap();
                    if let Some(cb) = cb_guard.callback {
                        if let Ok(cstr) = CString::new(line) {
                            let ctx = cb_guard.callback_context;
                            // Drop the lock before calling into C to avoid
                            // holding it during the (potentially slow) callback.
                            drop(cb_guard);
                            // SAFETY: cstr is valid; ctx outlives the engine per
                            // the Swift caller's contract.
                            unsafe { cb(cstr.as_ptr(), ctx) };
                        }
                    }
                    // else: no callback installed yet; drop the line silently.
                }),
            );
        });
        // run_io's output sink is per engine and scoped to run_io (restored on
        // unwind too), and run_io joins every thread it started before it
        // returns or unwinds, so no engine output can follow this point except
        // the sentinel below.
        if !completed_without_panic {
            eprintln!("[creckless] reckless engine panicked; terminating this engine instance");
        }
        // Signal end-of-output to the host: a NULL line pointer tells the Swift
        // output callback the engine thread has exited — a normal quit OR a
        // contained panic — so a consumer awaiting the output stream gets EOF
        // instead of hanging forever. The C callback lives in `shared_cb`
        // (separate from the reckless sink cleared just above).
        {
            let cb_guard = shared_cb_exit.lock().unwrap();
            if let Some(cb) = cb_guard.callback {
                let ctx = cb_guard.callback_context;
                drop(cb_guard);
                // SAFETY: a NULL line is the agreed engine-exit sentinel; ctx
                // outlives the engine per the Swift caller's contract.
                unsafe { cb(std::ptr::null(), ctx) };
            }
        }
    }) {
        Ok(handle) => handle,
        Err(error) => {
            eprintln!("[creckless] rk_ffi_create: failed to spawn engine thread: {error}");
            // No engine thread exists; dropping the lease unloads the net if no
            // other engine holds it.
            drop(net_lease);
            return std::ptr::null_mut();
        }
    };

    if tx.send("isready".to_string()).is_err()
        || startup_ready_rx
            .recv_timeout(Duration::from_secs(30))
            .is_err()
    {
        eprintln!("[creckless] rk_ffi_create: engine startup handshake failed");
        let _ = tx.send("quit".to_string());
        drop(tx);
        if engine_handle.is_finished() {
            let _ = engine_handle.join();
            // Thread joined: this engine can no longer touch the net.
            drop(net_lease);
        } else {
            // Rust has no safe way to kill a stuck thread. Detach it so the C
            // caller receives NULL after the bounded timeout, and leak THIS
            // engine's net lease so the net is never unloaded under the
            // still-running thread. The poison is per instance: the detached
            // thread holds no process-wide slot and writes only to its own
            // output sink, so other engines keep working and new ones can
            // still start. Closing tx above lets a merely slow (not stuck)
            // loop observe EOF and exit eventually.
            eprintln!(
                "[creckless] rk_ffi_create: engine thread did not stop; detaching it \
                 and keeping the net loaded for it"
            );
            std::mem::forget(net_lease);
            drop(engine_handle);
        }
        return std::ptr::null_mut();
    }

    // ── 4. Box up state and return ────────────────────────────────────────────
    let state = Box::new(EngineState {
        sender: Mutex::new(Some(tx)),
        engine_handle: Some(engine_handle),
        shared_cb,
        _net_lease: net_lease,
    });

    eprintln!("[creckless] rk_ffi_create: engine started (per-instance I/O, no fd redirect)");
    Box::into_raw(state) as *mut c_void
}

/// Destroy the engine: clean shutdown, no hangs.
///
/// Shutdown order:
///   1. Send "quit" through the channel.
///   2. Drop the Sender (close the channel — backup EOF signal).
///   3. Join the engine thread.
///   4. Free Box<EngineState>.
///
/// # Safety
/// `engine` must be a pointer previously returned by rk_ffi_create (non-NULL),
/// and must not be used again after this call.
#[no_mangle]
pub unsafe extern "C" fn rk_ffi_destroy(engine: *mut c_void) {
    if engine.is_null() {
        return;
    }
    let mut state = Box::from_raw(engine as *mut EngineState);

    // ── Step 1 & 2: send "quit" then close the channel ───────────────────────
    {
        let mut guard = state.sender.lock().unwrap();
        if let Some(tx) = guard.take() {
            // Send "quit" so the engine breaks its recv() loop promptly.
            let _ = tx.send("quit".to_string());
            // tx is dropped here — closing the channel (backup EOF).
        }
    }

    // ── Step 3: join engine thread ────────────────────────────────────────────
    if let Some(handle) = state.engine_handle.take() {
        eprintln!("[creckless] destroy: joining engine thread…");
        let _ = handle.join();
        eprintln!("[creckless] destroy: engine thread joined");
    }

    // ── Step 4: free state, releasing this engine's net lease ────────────────
    // Safe exactly here: the engine thread is joined, and run_io joins its
    // worker pool and listener before returning, so no thread of THIS engine
    // can still read the net. If it was the last lease the ~60 MB net is
    // unloaded, returning the host to its no-engine memory baseline; the next
    // rk_ffi_create reloads it from disk.
    drop(state);
    eprintln!("[creckless] destroy: complete");
}

/// Register a callback for UCI output lines.
///
/// May be called at any time after rk_ffi_create.  The callback fires from the
/// engine thread (or search worker threads); it must be reentrant and must NOT
/// call back into rk_ffi_*.
///
/// # Safety
/// `engine` must be non-NULL and valid.  `context` must remain valid until
/// rk_ffi_destroy is called.
#[no_mangle]
pub unsafe extern "C" fn rk_ffi_set_output_callback(
    engine: *mut c_void,
    callback: RKOutputCallback,
    context: *const c_void,
) {
    if engine.is_null() {
        return;
    }
    let state = &*(engine as *mut EngineState);
    let mut cb_guard = state.shared_cb.lock().unwrap();
    cb_guard.callback = callback;
    cb_guard.callback_context = context;
}

/// Send a UCI command to the engine.
///
/// Appends a newline is NOT needed — the engine receives whole strings.
/// Thread-safe (mpsc Sender is Send).
///
/// # Safety
/// `engine` must be non-NULL and valid.  `command` must be a valid
/// NUL-terminated C string.
#[no_mangle]
pub unsafe extern "C" fn rk_ffi_send_command(engine: *mut c_void, command: *const c_char) {
    if engine.is_null() || command.is_null() {
        return;
    }
    let state = &*(engine as *mut EngineState);
    let cmd_str = match CStr::from_ptr(command).to_str() {
        Ok(s) => s.to_owned(),
        Err(_) => return,
    };
    if !command_avoids_known_parser_abort(&cmd_str) {
        eprintln!("[creckless] rejected malformed or out-of-range UCI command");
        return;
    }

    let guard = state.sender.lock().unwrap();
    if let Some(tx) = &*guard {
        let _ = tx.send(cmd_str);
    }
    // If sender is None (destroy in progress), silently discard.
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};

    #[test]
    fn rejects_values_that_can_panic_the_pinned_uci_parser() {
        assert!(command_avoids_known_parser_abort(
            "setoption name Hash value 1"
        ));
        assert!(command_avoids_known_parser_abort(
            "setoption name Hash value 262144"
        ));
        assert!(!command_avoids_known_parser_abort(
            "setoption name Hash value nope"
        ));
        assert!(!command_avoids_known_parser_abort(
            "setoption name Hash value 0"
        ));
        assert!(!command_avoids_known_parser_abort(
            "setoption name Hash value 262145"
        ));

        assert!(command_avoids_known_parser_abort(
            "setoption name Threads value 1"
        ));
        assert!(!command_avoids_known_parser_abort(
            "setoption name Threads value nope"
        ));
        assert!(!command_avoids_known_parser_abort(
            "setoption name Threads value 0"
        ));

        assert!(command_avoids_known_parser_abort(
            "setoption name MoveOverhead value 0"
        ));
        assert!(command_avoids_known_parser_abort(
            "setoption name MoveOverhead value 2000"
        ));
        assert!(!command_avoids_known_parser_abort(
            "setoption name MoveOverhead value -1"
        ));
        assert!(!command_avoids_known_parser_abort(
            "setoption name MoveOverhead value 2001"
        ));

        assert!(command_avoids_known_parser_abort(
            "setoption name MultiPV value 1"
        ));
        assert!(command_avoids_known_parser_abort(
            "setoption name MultiPV value 256"
        ));
        assert!(!command_avoids_known_parser_abort(
            "setoption name MultiPV value 0"
        ));
        assert!(!command_avoids_known_parser_abort(
            "setoption name MultiPV value 257"
        ));

        assert!(command_avoids_known_parser_abort("perft 1"));
        assert!(!command_avoids_known_parser_abort("perft 0"));
        assert!(!command_avoids_known_parser_abort("perft nope"));
        assert!(command_avoids_known_parser_abort("position startpos"));
    }

    #[test]
    fn thread_spawn_failure_is_returned_without_running_engine_main() {
        let ran = Arc::new(AtomicBool::new(false));
        let ran_on_thread = Arc::clone(&ran);
        let result = spawn_engine_thread_with(
            move || ran_on_thread.store(true, Ordering::SeqCst),
            |_builder, _main| Err(io::Error::from(io::ErrorKind::WouldBlock)),
        );

        assert!(result.is_err());
        assert!(!ran.load(Ordering::SeqCst));
    }

    #[test]
    fn engine_panics_are_contained_on_the_rust_thread() {
        assert!(!run_engine_contained(|| panic!("synthetic engine panic")));
    }
}
