//! CPU inference with candle: a quantized Qwen2/Qwen2.5 GGUF.
//!
//! `load_model/2` runs on a dirty I/O scheduler (it reads the whole GGUF).
//! `generate/9` returns at once and does the work on its own OS thread, which
//! sends `{:llmos_token, job, text}` messages and a final
//! `{:llmos_done, job, reason, stats}` (or `{:llmos_error, job, message}`) to
//! the given pid. No BEAM scheduler is ever blocked by a generation.

use crate::atoms;
use candle_core::quantized::gguf_file;
use candle_core::{Device, Tensor};
use candle_transformers::generation::{LogitsProcessor, Sampling};
use candle_transformers::models::quantized_qwen2::ModelWeights;
use rustler::{Encoder, LocalPid, OwnedEnv, ResourceArc};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::Instant;
use tokenizers::Tokenizer;

struct Inner {
    weights: ModelWeights,
    tokenizer: Tokenizer,
    /// Tokens currently held in the model's KV cache. When the next prompt
    /// starts with exactly these (the usual case in a multi-turn chat), only
    /// the new suffix is evaluated.
    cached: Vec<u32>,
    stop_ids: Vec<u32>,
    context_length: usize,
}

pub struct Model {
    inner: Mutex<Inner>,
    busy: AtomicBool,
    cancel: AtomicBool,
}

#[rustler::resource_impl]
impl rustler::Resource for Model {}

fn err<E: std::fmt::Display>(what: &str) -> impl Fn(E) -> String + '_ {
    move |e| format!("{what}: {e}")
}

#[rustler::nif(schedule = "DirtyIo")]
fn load_model(
    gguf_path: String,
    tokenizer_path: String,
) -> Result<(ResourceArc<Model>, Vec<(String, String)>), String> {
    let t0 = Instant::now();
    let mut file = std::fs::File::open(&gguf_path).map_err(err("open gguf"))?;
    let content = gguf_file::Content::read(&mut file).map_err(err("read gguf header"))?;

    let mut bytes = 0usize;
    for t in content.tensor_infos.values() {
        bytes += t.shape.elem_count() * t.ggml_dtype.type_size() / t.ggml_dtype.block_size();
    }
    let n_tensors = content.tensor_infos.len();
    let md_str = |k: &str| {
        content.metadata.get(k).and_then(|v| v.to_string().ok()).cloned().unwrap_or_default()
    };
    let name = md_str("general.name");
    let arch = md_str("general.architecture");
    let context_length = content
        .metadata
        .get(&format!("{arch}.context_length"))
        .and_then(|v| v.to_u32().ok())
        .unwrap_or(4096) as usize;

    let weights =
        ModelWeights::from_gguf(content, &mut file, &Device::Cpu).map_err(err("build model"))?;
    let t_weights = t0.elapsed();

    let tokenizer = Tokenizer::from_file(&tokenizer_path).map_err(err("load tokenizer"))?;
    let stop_ids: Vec<u32> = ["<|im_end|>", "<|endoftext|>"]
        .iter()
        .filter_map(|t| tokenizer.token_to_id(t))
        .collect();
    if stop_ids.is_empty() {
        return Err("tokenizer has no <|im_end|> / <|endoftext|> token".into());
    }

    let meta = vec![
        ("name".to_string(), name),
        ("architecture".to_string(), arch),
        ("tensors".to_string(), n_tensors.to_string()),
        ("tensor_bytes".to_string(), bytes.to_string()),
        ("context_length".to_string(), context_length.to_string()),
        ("load_weights_ms".to_string(), t_weights.as_millis().to_string()),
        ("load_total_ms".to_string(), t0.elapsed().as_millis().to_string()),
    ];
    let model = Model {
        inner: Mutex::new(Inner { weights, tokenizer, cached: Vec::new(), stop_ids, context_length }),
        busy: AtomicBool::new(false),
        cancel: AtomicBool::new(false),
    };
    Ok((ResourceArc::new(model), meta))
}

struct Params {
    max_tokens: usize,
    temperature: f64,
    top_p: f64,
    top_k: usize,
    seed: u64,
    repeat_penalty: f32,
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn generate(
    model: ResourceArc<Model>,
    pid: LocalPid,
    job: u64,
    prompt: String,
    max_tokens: usize,
    temperature: f64,
    top_p: f64,
    top_k: usize,
    seed: u64,
    repeat_penalty: f64,
) -> Result<rustler::Atom, rustler::Atom> {
    if model.busy.swap(true, Ordering::SeqCst) {
        return Err(atoms::busy());
    }
    model.cancel.store(false, Ordering::SeqCst);
    let p = Params { max_tokens, temperature, top_p, top_k, seed, repeat_penalty: repeat_penalty as f32 };
    let m = model.clone();
    let spawned = std::thread::Builder::new()
        .name("llmos-generate".into())
        .stack_size(8 << 20)
        .spawn(move || {
            let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| run(&m, &pid, job, &prompt, &p)));
            let failure = match res {
                Ok(Ok(())) => None,
                Ok(Err(e)) => Some(e),
                Err(_) => Some("panic in generation thread".to_string()),
            };
            if let Some(msg) = failure {
                // The KV cache may be half-updated: drop it.
                if let Ok(mut inner) = m.inner.lock() {
                    inner.weights.clear_kv_cache();
                    inner.cached.clear();
                }
                let mut env = OwnedEnv::new();
                let _ = env.send_and_clear(&pid, |env| (atoms::llmos_error(), job, msg).encode(env));
            }
            m.busy.store(false, Ordering::SeqCst);
        });
    match spawned {
        Ok(_) => Ok(rustler::types::atom::ok()),
        Err(_) => {
            model.busy.store(false, Ordering::SeqCst);
            Err(rustler::types::atom::error())
        }
    }
}

/// Asks the running generation, if any, to stop after the current token.
#[rustler::nif]
fn cancel(model: ResourceArc<Model>) -> rustler::Atom {
    model.cancel.store(true, Ordering::SeqCst);
    rustler::types::atom::ok()
}

/// Number of tokens in `text`, for prompt budgeting on the Elixir side.
#[rustler::nif(schedule = "DirtyCpu")]
fn count_tokens(model: ResourceArc<Model>, text: String) -> Result<usize, String> {
    let inner = model.inner.lock().map_err(err("lock"))?;
    let enc = inner.tokenizer.encode(text, false).map_err(err("tokenize"))?;
    Ok(enc.get_ids().len())
}

fn run(model: &Model, pid: &LocalPid, job: u64, prompt: &str, p: &Params) -> Result<(), String> {
    let mut guard = model.inner.lock().map_err(err("lock"))?;
    let inner = &mut *guard;
    let mut env = OwnedEnv::new();
    let dev = Device::Cpu;

    // The ChatML markers are "special" added tokens, so they map to single ids
    // without asking the tokenizer to add anything itself.
    let enc = inner.tokenizer.encode(prompt, false).map_err(err("tokenize"))?;
    let tokens: Vec<u32> = enc.get_ids().to_vec();
    if tokens.is_empty() {
        return Err("empty prompt".into());
    }
    if tokens.len() + 1 >= inner.context_length {
        return Err(format!("prompt has {} tokens, context is {}", tokens.len(), inner.context_length));
    }
    let max_new = p.max_tokens.min(inner.context_length - tokens.len() - 1).max(1);

    // Reuse the KV cache when the cached tokens are a strict prefix.
    let reused = if !inner.cached.is_empty()
        && inner.cached.len() < tokens.len()
        && tokens[..inner.cached.len()] == inner.cached[..]
    {
        inner.cached.len()
    } else {
        inner.weights.clear_kv_cache();
        inner.cached.clear();
        0
    };

    let sampling = if p.temperature <= 0.0 {
        Sampling::ArgMax
    } else {
        match (p.top_k > 0, p.top_p > 0.0 && p.top_p < 1.0) {
            (false, false) => Sampling::All { temperature: p.temperature },
            (true, false) => Sampling::TopK { k: p.top_k, temperature: p.temperature },
            (false, true) => Sampling::TopP { p: p.top_p, temperature: p.temperature },
            (true, true) => Sampling::TopKThenTopP { k: p.top_k, p: p.top_p, temperature: p.temperature },
        }
    };
    let mut sampler = LogitsProcessor::from_sampling(p.seed, sampling);

    let t_prompt = Instant::now();
    let input = Tensor::new(&tokens[reused..], &dev).and_then(|t| t.unsqueeze(0)).map_err(err("tensor"))?;
    let logits = inner.weights.forward(&input, reused).and_then(|l| l.squeeze(0)).map_err(err("forward(prompt)"))?;
    inner.cached = tokens.clone();
    let mut next = sampler.sample(&logits).map_err(err("sample"))?;
    let prompt_ms = t_prompt.elapsed().as_secs_f64() * 1000.0;

    let t_gen = Instant::now();
    let mut generated: Vec<u32> = Vec::new();
    let mut sent_chars = 0usize; // bytes of the decoded text already sent
    let mut reason = atoms::length();
    loop {
        if inner.stop_ids.contains(&next) {
            reason = atoms::stop();
            break;
        }
        generated.push(next);

        // Decode everything generated so far and send what is new, holding
        // back while the tail is an incomplete UTF-8 sequence (U+FFFD).
        let text = inner.tokenizer.decode(&generated, true).map_err(err("decode"))?;
        if text.len() > sent_chars && !text.ends_with('\u{FFFD}') {
            let piece = text[sent_chars..].to_string();
            sent_chars = text.len();
            if env.send_and_clear(pid, |env| (atoms::llmos_token(), job, piece).encode(env)).is_err() {
                reason = atoms::cancelled(); // receiver is gone
                break;
            }
        }

        if generated.len() >= max_new {
            break;
        }
        if model.cancel.load(Ordering::SeqCst) {
            reason = atoms::cancelled();
            break;
        }

        let input = Tensor::new(&[next], &dev).and_then(|t| t.unsqueeze(0)).map_err(err("tensor"))?;
        let logits = inner
            .weights
            .forward(&input, inner.cached.len())
            .and_then(|l| l.squeeze(0))
            .map_err(err("forward"))?;
        inner.cached.push(next);
        let logits = if p.repeat_penalty == 1.0 {
            logits
        } else {
            let start = generated.len().saturating_sub(64);
            candle_transformers::utils::apply_repeat_penalty(&logits, p.repeat_penalty, &generated[start..])
                .map_err(err("repeat penalty"))?
        };
        next = sampler.sample(&logits).map_err(err("sample"))?;
    }
    let gen_ms = t_gen.elapsed().as_secs_f64() * 1000.0;

    // Whatever the incremental decode was still holding back.
    if let Ok(text) = inner.tokenizer.decode(&generated, true) {
        if text.len() > sent_chars {
            let piece = text[sent_chars..].to_string();
            let _ = env.send_and_clear(pid, |env| (atoms::llmos_token(), job, piece).encode(env));
        }
    }

    let stats: Vec<(&str, f64)> = vec![
        ("prompt_tokens", tokens.len() as f64),
        ("reused_tokens", reused as f64),
        ("completion_tokens", generated.len() as f64),
        ("prompt_ms", prompt_ms),
        ("gen_ms", gen_ms),
    ];
    let _ = env.send_and_clear(pid, |env| (atoms::llmos_done(), job, reason, stats).encode(env));
    Ok(())
}
