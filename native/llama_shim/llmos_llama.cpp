// llmos_llama: see llmos_llama.h. Written against llama.cpp e73bdeb (2026-12-12).
#include "llmos_llama.h"
#include "prompt_tokens.h"
#include "thread_placement.h"
#include "llama.h"
#include "ggml-cpu.h"

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <pthread.h>
#include <string>
#include <string_view>
#include <vector>

struct llmos_llama {
    llama_model *model = nullptr;
    llama_context *ctx = nullptr;
    const llama_vocab *vocab = nullptr;
    ggml_threadpool *threadpool = nullptr;
    std::vector<int> cpus;           // the CPUs its threads were placed on
    int32_t pool_tries = 0;          // pools created until they were apart
    // Tokens of a prompt evaluated at a time. A cancel is seen between two
    // batches, so this is how long it can take (docs/gates/exp2-barge-in.md).
    int32_t n_batch = 256;
    std::vector<llama_token> cached; // tokens currently in the KV cache (sequence 0)
    int32_t shift_streak = 0;        // reuse_gap turns in a row since KV was last evaluated in full
};

namespace {

void set_err(char *err, int32_t len, const std::string &msg) {
    if (err && len > 0) std::snprintf(err, (size_t)len, "%s", msg.c_str());
}

// Only errors reach the console; llmos.verbose=1 adds everything else.
// Warnings stay out by default: the console is also the boot screen, and
// llama.cpp's load warnings (e.g. "control-looking token ... is probably a
// bug in the model") are long lines about the model file, not this boot.
void log_cb(enum ggml_log_level level, const char *text, void *) {
    static const bool verbose = [] { const char *c = std::getenv("KERNEL_CMDLINE"); return c && std::strstr(c, "llmos.verbose=1"); }();
    if (verbose || level == GGML_LOG_LEVEL_ERROR) std::fputs(text, stderr);
}

std::once_flag g_init;

void init_once() {
    // musl gives threads created without attributes a 128 kB stack; ggml's
    // worker threads are created that way. Raise the default before any exist.
    pthread_attr_t attr;
    if (pthread_attr_init(&attr) == 0) {
        pthread_attr_setstacksize(&attr, 4u << 20);
        pthread_setattr_default_np(&attr);
        pthread_attr_destroy(&attr);
    }
    llama_log_set(log_cb, nullptr);
    llama_backend_init();
}

double ms_since(std::chrono::steady_clock::time_point t0) {
    return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
}

bool tokenize(const llama_vocab *vocab, const char *text, int32_t len, std::vector<llama_token> &out) {
    return llmos::prompt_tokens(vocab, std::string_view(text, (size_t)len), out);
}

// Length of the longest prefix of s that does not end inside a UTF-8 sequence.
size_t utf8_complete_prefix(const std::string &s) {
    size_t n = s.size();
    for (size_t back = 1; back <= 4 && back <= n; back++) {
        unsigned char c = (unsigned char)s[n - back];
        if ((c & 0xC0) == 0x80) continue;           // continuation byte: keep looking
        size_t need = (c & 0x80) == 0 ? 1 : (c & 0xE0) == 0xC0 ? 2 : (c & 0xF0) == 0xE0 ? 3 : (c & 0xF8) == 0xF0 ? 4 : 1;
        return need > back ? n - back : n;
    }
    return n;
}

int decode(llmos_llama *m, llama_token *tokens, int32_t n) {
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
    // Positions continue from the end of sequence 0 in the context's memory.
    return llama_decode(m->ctx, llama_batch_get_one(tokens, n));
#pragma GCC diagnostic pop
}

} // namespace

extern "C" llmos_llama *llmos_llama_load(const char *gguf_path, int32_t n_ctx, int32_t n_threads,
                                         int32_t load_mode, char *err, int32_t err_len) {
    std::call_once(g_init, init_once);
    try {
        auto *m = new llmos_llama();
        llama_model_params mp = llama_model_default_params();
        mp.n_gpu_layers = 0;
        // Bit 0x100: no weight repacking (llama.cpp's CPU_REPACK buffer keeps
        // a second, interleaved copy of Q4_K weights in anonymous memory).
        mp.use_extra_bufts = (load_mode & LLMOS_LOAD_NO_REPACK) == 0;
        load_mode &= 0xff;
        mp.load_mode = load_mode == 1 ? LLAMA_LOAD_MODE_MMAP : load_mode == 4 ? LLAMA_LOAD_MODE_DIRECT_IO : LLAMA_LOAD_MODE_NONE;
        m->model = llama_model_load_from_file(gguf_path, mp);
        if (!m->model) {
            delete m;
            set_err(err, err_len, std::string("llama.cpp could not load ") + gguf_path);
            return nullptr;
        }
        m->vocab = llama_model_get_vocab(m->model);

        llama_context_params cp = llama_context_default_params();
        cp.n_ctx = (uint32_t)n_ctx;
        cp.n_batch = (uint32_t)m->n_batch;
        cp.n_ubatch = (uint32_t)m->n_batch;
        cp.n_seq_max = 1;
        cp.n_threads = n_threads;
        cp.n_threads_batch = n_threads;
        cp.no_perf = true;
        m->ctx = llama_init_from_model(m->model, cp);
        if (!m->ctx) {
            llama_model_free(m->model);
            delete m;
            set_err(err, err_len, "llama.cpp could not create a context (not enough memory for the KV cache?)");
            return nullptr;
        }
        // One pool for the model's lifetime, created by the thread that will
        // run every generation (see llama.rs). Without it ggml creates and
        // joins n_threads - 1 threads for every llama_decode, i.e. per token.
        if (n_threads > 1) {
            llmos::placed_pool p = llmos::new_pool_apart(n_threads);
            m->threadpool = p.pool;
            m->cpus = p.cpus;
            m->pool_tries = p.tries;
            if (m->threadpool) llama_attach_threadpool(m->ctx, m->threadpool, m->threadpool);
        }
        // Warm-up: one token through every layer. With mmap this is what
        // actually brings the weights in from the volume, so the cost lands in
        // the load instead of in the first request.
        std::vector<llama_token> warm;
        if (tokenize(m->vocab, "Hello", 5, warm) && !warm.empty()) {
            decode(m, warm.data(), 1);
            llama_memory_clear(llama_get_memory(m->ctx), true);
        }
        return m;
    } catch (const std::exception &e) {
        set_err(err, err_len, std::string("llama.cpp: ") + e.what());
        return nullptr;
    }
}

extern "C" void llmos_llama_free(llmos_llama *m) {
    if (!m) return;
    if (m->ctx && m->threadpool) llama_detach_threadpool(m->ctx);
    if (m->ctx) llama_free(m->ctx);
    if (m->threadpool) ggml_threadpool_free(m->threadpool);
    if (m->model) llama_model_free(m->model);
    delete m;
}

extern "C" int32_t llmos_llama_meta(const llmos_llama *m, const char *key, char *buf, int32_t buf_len) {
    return llama_model_meta_val_str(m->model, key, buf, (size_t)buf_len);
}

extern "C" int32_t llmos_llama_n_ctx(const llmos_llama *m) { return (int32_t)llama_n_ctx(m->ctx); }

extern "C" int32_t llmos_llama_thread_cpus(const llmos_llama *m, char *buf, int32_t buf_len) {
    std::string s;
    for (int c : m->cpus) s += (s.empty() ? "" : ",") + std::to_string(c);
    set_err(buf, buf_len, s);
    return m->pool_tries;
}

extern "C" int32_t llmos_llama_count_tokens(const llmos_llama *m, const char *text, int32_t len) {
    std::vector<llama_token> toks;
    return tokenize(m->vocab, text, len, toks) ? (int32_t)toks.size() : -1;
}

extern "C" int32_t llmos_llama_generate(llmos_llama *m, const char *prompt, int32_t prompt_len,
                                        const llmos_gen_params *p, llmos_piece_cb cb, void *user,
                                        const volatile int32_t *cancel, llmos_gen_stats *stats,
                                        char *err, int32_t err_len) {
    llama_sampler *smpl = nullptr;
    try {
        std::vector<llama_token> tokens;
        if (!tokenize(m->vocab, prompt, prompt_len, tokens) || tokens.empty()) {
            set_err(err, err_len, "could not tokenize the prompt");
            return -1;
        }
        const int32_t n_ctx = (int32_t)llama_n_ctx(m->ctx);
        if ((int32_t)tokens.size() + 1 >= n_ctx) {
            set_err(err, err_len, "prompt has " + std::to_string(tokens.size()) + " tokens, context is " + std::to_string(n_ctx));
            return -1;
        }
        int32_t max_new = p->max_tokens;
        if (max_new > n_ctx - (int32_t)tokens.size() - 1) max_new = n_ctx - (int32_t)tokens.size() - 1;
        if (max_new < 1) max_new = 1;

        // Keep the longest common prefix of the KV cache; at least the last
        // prompt token must be evaluated again to get fresh logits.
        size_t keep = 0;
        while (keep < m->cached.size() && keep < tokens.size() && m->cached[keep] == tokens[keep]) keep++;
        llama_memory_t mem = llama_get_memory(m->ctx);

        // llmos-pressure sliding_window: the new prompt is the cached one
        // with whole messages cut out after the protected prefix. Find where
        // the rest of the prompt picks up again in the cache, remove the cut
        // run from the KV cache and shift what follows back by its length
        // (RoPE shift, as llama.cpp's own context shift does), so the kept
        // recent turns are not evaluated again. Only asked for on a turn the
        // Engine compressed; any other prompt keeps the plain prefix reuse.
        //
        // The kept KV was computed while the cut tokens were still in front
        // of it, so it is an approximation of evaluating again, and it
        // compounds: measured on Qwen2.5-0.5B, answers fell into a loop and
        // lost the code words of the last turns after ~8 shifts in a row. So
        // after p->reuse_gap shifted turns the next compressed turn is
        // evaluated in full (from the protected prefix on), which refreshes it.
        int32_t shifted = 0;
        bool refresh = p->reuse_gap > 0 && m->shift_streak >= p->reuse_gap;
        if (refresh) m->shift_streak = 0;
        if (p->reuse_gap > 0 && !refresh && keep < m->cached.size() && keep < tokens.size() && llama_memory_can_shift(mem)) {
            size_t best_q = 0, best_len = 0;
            for (size_t q = keep + 1; q < m->cached.size(); q++) {
                if (m->cached[q] != tokens[keep]) continue;
                size_t len = 0;
                while (q + len < m->cached.size() && keep + len < tokens.size() && m->cached[q + len] == tokens[keep + len]) len++;
                if (len > best_len) { best_len = len; best_q = q; }
            }
            if (best_len >= 16 && llama_memory_seq_rm(mem, 0, (llama_pos)keep, (llama_pos)best_q)) {
                llama_memory_seq_add(mem, 0, (llama_pos)best_q, -1, -(llama_pos)(best_q - keep));
                m->cached.erase(m->cached.begin() + (long)keep, m->cached.begin() + (long)best_q);
                keep += best_len;
                shifted = (int32_t)best_len;
                m->shift_streak++;
            }
        }
        if (keep == tokens.size()) { keep--; if (shifted > 0) shifted--; }
        if (keep < m->cached.size()) {
            if (!llama_memory_seq_rm(mem, 0, (llama_pos)keep, -1)) {
                llama_memory_clear(mem, true);
                keep = 0;
            }
            m->cached.resize(keep);
        }

        llama_sampler_chain_params sp = llama_sampler_chain_default_params();
        sp.no_perf = true;
        smpl = llama_sampler_chain_init(sp);
        if (p->repeat_penalty != 1.0f)
            llama_sampler_chain_add(smpl, llama_sampler_init_penalties(llama_vocab_n_tokens(m->vocab), 64, p->repeat_penalty, 0.0f, 0.0f));
        if (p->temperature <= 0.0f) {
            llama_sampler_chain_add(smpl, llama_sampler_init_greedy());
        } else {
            if (p->top_k > 0) llama_sampler_chain_add(smpl, llama_sampler_init_top_k(p->top_k));
            if (p->top_p > 0.0f && p->top_p < 1.0f) llama_sampler_chain_add(smpl, llama_sampler_init_top_p(p->top_p, 1));
            llama_sampler_chain_add(smpl, llama_sampler_init_temp(p->temperature));
            llama_sampler_chain_add(smpl, llama_sampler_init_dist(p->seed));
        }

        auto t0 = std::chrono::steady_clock::now();
        for (size_t i = keep; i < tokens.size() && !(cancel && *cancel);) {
            int32_t n = (int32_t)std::min((size_t)m->n_batch, tokens.size() - i);
            int rc = decode(m, tokens.data() + i, n);
            if (rc != 0) {
                llama_memory_clear(mem, true);
                m->cached.clear();
                llama_sampler_free(smpl);
                set_err(err, err_len, "llama_decode(prompt) failed with " + std::to_string(rc));
                return -1;
            }
            m->cached.insert(m->cached.end(), tokens.begin() + (long)i, tokens.begin() + (long)i + n);
            i += (size_t)n;
        }

        // Cancelled before the whole prompt was in the KV cache: what is there
        // is whole and stays for the next prompt, and it is what this
        // generation is counted with.
        const bool unread = m->cached.size() < tokens.size();
        stats->prompt_tokens = (int32_t)(unread ? m->cached.size() : tokens.size());
        stats->reused_tokens = (int32_t)keep;
        stats->shifted_tokens = shifted;
        stats->completion_tokens = 0;
        stats->finish = 1;
        stats->prompt_ms = unread ? ms_since(t0) : 0;
        stats->gen_ms = 0;

        std::string pending; // generated bytes not yet delivered (incomplete UTF-8 tail)
        auto t1 = t0;
        char buf[256];
        while (true) {
            if (unread || (cancel && *cancel)) { stats->finish = 2; break; }
            llama_token tok = llama_sampler_sample(smpl, m->ctx, -1);
            if (stats->completion_tokens == 0) {
                stats->prompt_ms = ms_since(t0);
                t1 = std::chrono::steady_clock::now();
            }
            if (llama_vocab_is_eog(m->vocab, tok)) { stats->finish = 0; break; }
            stats->completion_tokens++;

            int32_t n = llama_token_to_piece(m->vocab, tok, buf, (int32_t)sizeof buf, 0, false);
            if (n > 0) pending.append(buf, (size_t)n);
            size_t ready = utf8_complete_prefix(pending);
            if (ready > 0) {
                int stop = cb(user, pending.data(), (int)ready);
                pending.erase(0, ready);
                if (stop) { stats->finish = 2; break; }
            }
            if (stats->completion_tokens >= max_new) { stats->finish = 1; break; }

            int rc = decode(m, &tok, 1);
            if (rc != 0) {
                llama_memory_clear(mem, true);
                m->cached.clear();
                llama_sampler_free(smpl);
                set_err(err, err_len, "llama_decode failed with " + std::to_string(rc));
                return -1;
            }
            m->cached.push_back(tok);
        }
        if (!pending.empty()) cb(user, pending.data(), (int)pending.size());
        stats->gen_ms = stats->completion_tokens > 0 ? ms_since(t1) : 0.0;
        llama_sampler_free(smpl);
        return 0;
    } catch (const std::exception &e) {
        if (smpl) llama_sampler_free(smpl);
        m->cached.clear();
        llama_memory_clear(llama_get_memory(m->ctx), true);
        set_err(err, err_len, std::string("llama.cpp: ") + e.what());
        return -1;
    }
}
