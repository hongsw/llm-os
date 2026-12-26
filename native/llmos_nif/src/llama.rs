//! CPU inference with llama.cpp, through the flat C API in
//! `native/llama_shim` (linked into `beam.smp` together with libllama.a and
//! the ggml archives; nothing here is found at build time of this crate).
//!
//! Same contract as the candle backend in `llm.rs`: `llama_load/4` runs on a
//! dirty I/O scheduler, `llama_generate/11` returns at once and the model's
//! native thread sends `{:llmos_token, job, text}` and a final
//! `{:llmos_done, job, reason, stats}` or `{:llmos_error, job, message}`.

use crate::atoms;
use rustler::{Encoder, LocalPid, OwnedEnv, ResourceArc};
use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::Instant;

#[repr(C)]
struct GenParams {
    max_tokens: i32,
    temperature: f32,
    top_p: f32,
    top_k: i32,
    seed: u32,
    repeat_penalty: f32,
    reuse_gap: i32,
}

#[repr(C)]
#[derive(Default)]
struct GenStats {
    prompt_tokens: i32,
    reused_tokens: i32,
    completion_tokens: i32,
    prompt_ms: f64,
    gen_ms: f64,
    finish: i32,
    shifted_tokens: i32,
}

type PieceCb = extern "C" fn(user: *mut c_void, piece: *const c_char, len: c_int) -> c_int;

extern "C" {
    fn llmos_llama_load(path: *const c_char, n_ctx: i32, n_threads: i32, load_mode: i32, err: *mut c_char, err_len: i32) -> *mut c_void;
    fn llmos_llama_free(m: *mut c_void);
    fn llmos_llama_meta(m: *const c_void, key: *const c_char, buf: *mut c_char, buf_len: i32) -> i32;
    fn llmos_llama_thread_cpus(h: *const c_void, buf: *mut c_char, buf_len: i32) -> i32;
    fn llmos_llama_n_ctx(m: *const c_void) -> i32;
    fn llmos_llama_count_tokens(m: *const c_void, text: *const c_char, len: i32) -> i32;
    #[allow(clippy::too_many_arguments)]
    fn llmos_llama_generate(
        m: *mut c_void,
        prompt: *const c_char,
        prompt_len: i32,
        params: *const GenParams,
        cb: PieceCb,
        user: *mut c_void,
        cancel: *const i32,
        stats: *mut GenStats,
        err: *mut c_char,
        err_len: i32,
    ) -> i32;
}

/// One native thread per model does everything that touches the llama.cpp
/// context: it loads the model, creates ggml's thread pool, and then runs
/// every generation.
///
/// That is deliberate. ggml's threads spin at each graph node until all of
/// them have arrived, so two of them sharing a CPU cost a scheduler time
/// slice per node (seconds per token). Linux migrates such threads apart;
/// Asterinas picks a thread's CPU once, when it is spawned (least loaded,
/// round robin on ties), and never moves it. So the threads must be apart from
/// the start and stay the same: this thread creates the pool workers once and
/// checks where they landed (llama_shim/thread_placement.h); a thread spawned
/// per request would land on a sleeping worker's CPU.
enum Job {
    Generate { pid: LocalPid, job: u64, prompt: String, params: GenParams },
}

pub struct LlamaModel {
    /// Dropping the sender ends the model thread, which frees the model.
    tx: Mutex<mpsc::Sender<Job>>,
    /// Stable for the model's lifetime; only used for tokenizing (read-only).
    handle: usize,
    busy: Arc<AtomicBool>,
    cancel: Arc<AtomicI32>,
}

#[rustler::resource_impl]
impl rustler::Resource for LlamaModel {}

fn err_string(buf: &[u8]) -> String {
    CStr::from_bytes_until_nul(buf).map(|c| c.to_string_lossy().into_owned()).unwrap_or_else(|_| "unknown error".into())
}

fn meta(h: *const c_void, key: &str) -> String {
    let key = CString::new(key).unwrap();
    let mut buf = [0u8; 256];
    let n = unsafe { llmos_llama_meta(h, key.as_ptr(), buf.as_mut_ptr() as *mut c_char, buf.len() as i32) };
    if n < 0 { String::new() } else { err_string(&buf) }
}

/// `load_mode`: 0 = read into anonymous memory, 1 = mmap, 4 = direct I/O;
/// OR 0x100 to turn off weight repacking.
/// `n_threads` 0 = one per online CPU.
#[rustler::nif(schedule = "DirtyIo")]
fn llama_load(
    gguf_path: String,
    n_ctx: i32,
    n_threads: i32,
    load_mode: i32,
) -> Result<(ResourceArc<LlamaModel>, Vec<(String, String)>), String> {
    let t0 = Instant::now();
    let threads = if n_threads > 0 {
        n_threads
    } else {
        std::thread::available_parallelism().map(|n| n.get() as i32).unwrap_or(1)
    };
    let path = CString::new(gguf_path).map_err(|_| "path contains NUL".to_string())?;
    let busy = Arc::new(AtomicBool::new(false));
    let cancel = Arc::new(AtomicI32::new(0));
    let (tx, rx) = mpsc::channel::<Job>();
    let (loaded_tx, loaded_rx) = mpsc::channel::<Result<usize, String>>();

    let (t_busy, t_cancel) = (busy.clone(), cancel.clone());
    std::thread::Builder::new()
        .name("llmos-llama".into())
        .stack_size(8 << 20)
        .spawn(move || {
            let mut err = [0u8; 512];
            let h = unsafe { llmos_llama_load(path.as_ptr(), n_ctx, threads, load_mode, err.as_mut_ptr() as *mut c_char, err.len() as i32) };
            if h.is_null() {
                let _ = loaded_tx.send(Err(err_string(&err)));
                return;
            }
            let _ = loaded_tx.send(Ok(h as usize));
            // Ends when the resource (the only sender) is garbage collected.
            while let Ok(Job::Generate { pid, job, prompt, params }) = rx.recv() {
                run(h, &pid, job, &prompt, &params, &t_cancel);
                t_busy.store(false, Ordering::SeqCst);
            }
            unsafe { llmos_llama_free(h) }
        })
        .map_err(|e| format!("could not start the model thread: {e}"))?;

    let h = loaded_rx.recv().map_err(|_| "model thread died while loading".to_string())?? as *const c_void;
    let arch = meta(h, "general.architecture");
    let mut cpus = [0u8; 512];
    let pool_tries = unsafe { llmos_llama_thread_cpus(h, cpus.as_mut_ptr() as *mut c_char, cpus.len() as i32) };
    let mut info = vec![
        ("engine".to_string(), "llama.cpp".to_string()),
        ("name".to_string(), meta(h, "general.name")),
        ("architecture".to_string(), arch.clone()),
        ("file_type".to_string(), meta(h, "general.file_type")),
        ("trained_context_length".to_string(), meta(h, &format!("{arch}.context_length"))),
        ("context_length".to_string(), unsafe { llmos_llama_n_ctx(h) }.to_string()),
        // For the KV size in llmos-pressure heartbeats (LlmOs.Engine.kv_bytes_per_token/1).
        ("block_count".to_string(), meta(h, &format!("{arch}.block_count"))),
        ("embedding_length".to_string(), meta(h, &format!("{arch}.embedding_length"))),
        ("head_count".to_string(), meta(h, &format!("{arch}.attention.head_count"))),
        ("head_count_kv".to_string(), meta(h, &format!("{arch}.attention.head_count_kv"))),
        ("threads".to_string(), threads.to_string()),
        ("load_mode".to_string(), load_mode.to_string()),
        ("load_total_ms".to_string(), t0.elapsed().as_millis().to_string()),
    ];
    if pool_tries > 0 {
        info.push(("thread_cpus".to_string(), err_string(&cpus)));
        info.push(("thread_pool_tries".to_string(), pool_tries.to_string()));
    }
    let model = LlamaModel { tx: Mutex::new(tx), handle: h as usize, busy, cancel };
    Ok((ResourceArc::new(model), info))
}

struct Sink {
    env: OwnedEnv,
    pid: LocalPid,
    job: u64,
}

extern "C" fn on_piece(user: *mut c_void, piece: *const c_char, len: c_int) -> c_int {
    let sink = unsafe { &mut *(user as *mut Sink) };
    let bytes = unsafe { std::slice::from_raw_parts(piece as *const u8, len as usize) };
    let text = String::from_utf8_lossy(bytes).into_owned();
    let job = sink.job;
    // A dead receiver stops the generation.
    match sink.env.send_and_clear(&sink.pid, |env| (atoms::llmos_token(), job, text).encode(env)) {
        Ok(()) => 0,
        Err(_) => 1,
    }
}

fn run(h: *mut c_void, pid: &LocalPid, job: u64, prompt: &str, params: &GenParams, cancel: &AtomicI32) {
    let mut sink = Sink { env: OwnedEnv::new(), pid: *pid, job };
    let mut stats = GenStats::default();
    let mut err = [0u8; 512];
    let rc = unsafe {
        llmos_llama_generate(
            h,
            prompt.as_ptr() as *const c_char,
            prompt.len() as i32,
            params,
            on_piece,
            &mut sink as *mut Sink as *mut c_void,
            cancel.as_ptr(),
            &mut stats,
            err.as_mut_ptr() as *mut c_char,
            err.len() as i32,
        )
    };
    let mut env = OwnedEnv::new();
    if rc == 0 {
        let reason = match stats.finish {
            0 => atoms::stop(),
            1 => atoms::length(),
            _ => atoms::cancelled(),
        };
        let s: Vec<(&str, f64)> = vec![
            ("prompt_tokens", stats.prompt_tokens as f64),
            ("reused_tokens", stats.reused_tokens as f64),
            ("shifted_tokens", stats.shifted_tokens as f64),
            ("completion_tokens", stats.completion_tokens as f64),
            ("prompt_ms", stats.prompt_ms),
            ("gen_ms", stats.gen_ms),
        ];
        let _ = env.send_and_clear(pid, |env| (atoms::llmos_done(), job, reason, s).encode(env));
    } else {
        let msg = err_string(&err);
        let _ = env.send_and_clear(pid, |env| (atoms::llmos_error(), job, msg).encode(env));
    }
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn llama_generate(
    model: ResourceArc<LlamaModel>,
    pid: LocalPid,
    job: u64,
    prompt: String,
    max_tokens: usize,
    temperature: f64,
    top_p: f64,
    top_k: usize,
    seed: u64,
    repeat_penalty: f64,
    reuse_gap: i64,
) -> Result<rustler::Atom, rustler::Atom> {
    if model.busy.swap(true, Ordering::SeqCst) {
        return Err(atoms::busy());
    }
    model.cancel.store(0, Ordering::SeqCst);
    let params = GenParams {
        max_tokens: max_tokens.min(i32::MAX as usize) as i32,
        temperature: temperature as f32,
        top_p: top_p as f32,
        top_k: top_k.min(i32::MAX as usize) as i32,
        seed: seed as u32,
        repeat_penalty: repeat_penalty as f32,
        reuse_gap: reuse_gap.clamp(0, i32::MAX as i64) as i32,
    };
    let sent = model.tx.lock().map(|tx| tx.send(Job::Generate { pid, job, prompt, params }).is_ok()).unwrap_or(false);
    if sent {
        Ok(rustler::types::atom::ok())
    } else {
        model.busy.store(false, Ordering::SeqCst);
        Err(rustler::types::atom::error())
    }
}

#[rustler::nif]
fn llama_cancel(model: ResourceArc<LlamaModel>) -> rustler::Atom {
    model.cancel.store(1, Ordering::SeqCst);
    rustler::types::atom::ok()
}

/// Tokenizes with the model's vocabulary only, so it is safe while a
/// generation is running.
#[rustler::nif(schedule = "DirtyCpu")]
fn llama_count_tokens(model: ResourceArc<LlamaModel>, text: String) -> Result<usize, String> {
    let n = unsafe { llmos_llama_count_tokens(model.handle as *const c_void, text.as_ptr() as *const c_char, text.len() as i32) };
    if n < 0 { Err("tokenize failed".into()) } else { Ok(n as usize) }
}
