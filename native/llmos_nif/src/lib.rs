//! llmos_nif: the native half of llm-os.
//!
//! Built as a static archive and linked into `beam.smp`. The guest image has
//! no dynamic loader, so this is the only way native code gets in.

mod atoms {
    rustler::atoms! {
        llmos_token,
        llmos_done,
        llmos_error,
        busy,
        stop,
        length,
        cancelled,
    }
}

#[cfg(feature = "llama")]
mod llama;
#[cfg(feature = "llm")]
mod llm;
#[cfg(feature = "llm")]
mod prompt_tokens;
mod tty;

/// Gate 2 probe: integer arithmetic through the NIF boundary.
#[rustler::nif]
fn add(a: i64, b: i64) -> i64 {
    a + b
}

/// Gate 2 probe: a binary in, a new binary out.
#[rustler::nif]
fn echo(s: String) -> String {
    format!("rust echo: {s}")
}

/// Build and CPU facts, as `[{key, value}]`.
#[rustler::nif]
fn info() -> Vec<(String, String)> {
    let mut v = vec![
        ("crate_version".to_string(), env!("CARGO_PKG_VERSION").to_string()),
        ("llm".to_string(), cfg!(feature = "llm").to_string()),
        ("llama".to_string(), cfg!(feature = "llama").to_string()),
        ("compiled_avx2".to_string(), cfg!(target_feature = "avx2").to_string()),
        ("compiled_fma".to_string(), cfg!(target_feature = "fma").to_string()),
        ("compiled_f16c".to_string(), cfg!(target_feature = "f16c").to_string()),
        (
            "threads".to_string(),
            std::thread::available_parallelism().map(|n| n.get()).unwrap_or(0).to_string(),
        ),
    ];
    #[cfg(target_arch = "x86_64")]
    {
        v.push(("cpu_avx2".to_string(), std::is_x86_feature_detected!("avx2").to_string()));
        v.push(("cpu_fma".to_string(), std::is_x86_feature_detected!("fma").to_string()));
        v.push(("cpu_avx512f".to_string(), std::is_x86_feature_detected!("avx512f").to_string()));
    }
    v
}

rustler::init!("Elixir.LlmOs.Native");
