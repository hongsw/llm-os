/* llmos_llama: the few llama.cpp calls llm-os needs, behind a flat C API.
 *
 * The Rust NIF declares these by hand (no bindgen) and the archive is linked
 * into beam.smp next to libllama.a and the ggml archives. */
#ifndef LLMOS_LLAMA_H
#define LLMOS_LLAMA_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct llmos_llama llmos_llama;

/* Receives one piece of generated text (valid UTF-8, not NUL-terminated).
 * Return non-zero to stop the generation. */
typedef int (*llmos_piece_cb)(void *user, const char *piece, int len);

typedef struct {
    int32_t  max_tokens;
    float    temperature;     /* <= 0: greedy */
    float    top_p;           /* <= 0 or >= 1: off */
    int32_t  top_k;           /* <= 0: off */
    uint32_t seed;
    float    repeat_penalty;  /* 1.0: off */
    int32_t  reuse_gap;       /* N > 0: the prompt is the cached one with a run
                                 of tokens cut out (llmos-pressure
                                 sliding_window): drop that run from the KV
                                 cache and shift what follows back instead of
                                 evaluating it again, at most N turns in a row;
                                 the next such turn evaluates it again, which
                                 refreshes KV computed against dropped tokens.
                                 0: off */
} llmos_gen_params;

typedef struct {
    int32_t prompt_tokens;
    int32_t reused_tokens;      /* prompt tokens already in the KV cache */
    int32_t completion_tokens;
    double  prompt_ms;          /* evaluating the new prompt tokens + first sample */
    double  gen_ms;             /* the remaining completion tokens */
    int32_t finish;             /* 0 stop (end of turn), 1 length, 2 cancelled */
    int32_t shifted_tokens;     /* reused_tokens kept by reuse_gap (moved back, not re-evaluated) */
} llmos_gen_stats;

/* load_mode: 1 = mmap the GGUF (one copy of the weights, shared with the page
 * cache), 0 = read it into anonymous memory, 4 = llama.cpp direct I/O.
 * OR LLMOS_LOAD_NO_REPACK to turn off llama.cpp's weight repacking (no
 * second, anonymous copy of the repackable weights).
 * Returns NULL and fills err. */
#define LLMOS_LOAD_NO_REPACK 0x100
llmos_llama *llmos_llama_load(const char *gguf_path, int32_t n_ctx, int32_t n_threads,
                              int32_t load_mode, char *err, int32_t err_len);
void llmos_llama_free(llmos_llama *m);

/* GGUF metadata value as a string; returns its length or -1. */
int32_t llmos_llama_meta(const llmos_llama *m, const char *key, char *buf, int32_t buf_len);
int32_t llmos_llama_n_ctx(const llmos_llama *m);
/* The CPUs the inference threads were placed on ("0,1") and,
 * returned, how many thread pools it took (thread_placement.h); empty and 0
 * with one thread. */
int32_t llmos_llama_thread_cpus(const llmos_llama *m, char *buf, int32_t buf_len);
int32_t llmos_llama_count_tokens(const llmos_llama *m, const char *text, int32_t len);

/* Evaluates the prompt (reusing the longest common prefix with what is
 * already in the KV cache) and generates until end of turn, max_tokens, the
 * callback returning non-zero, or *cancel becoming non-zero. Returns 0, or
 * -1 with err filled. */
int32_t llmos_llama_generate(llmos_llama *m, const char *prompt, int32_t prompt_len,
                             const llmos_gen_params *params, llmos_piece_cb cb, void *user,
                             const volatile int32_t *cancel, llmos_gen_stats *stats,
                             char *err, int32_t err_len);

#ifdef __cplusplus
}
#endif
#endif
