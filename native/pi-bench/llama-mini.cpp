// Minimal llama.cpp driver (llama.h only, no common/) for hosts where the
// full llama-cli build is too slow.  Greedy decoding, fixed token count,
// EOS ignored.  Accepts the llama-cli flags scripts/pi-llama-bench.py passes
// and prints the same llama_perf_context_print() timing lines on stderr.
// Written against llama.cpp tag b4000.
#include "llama.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

int main(int argc, char ** argv) {
    std::string model_path, prompt;
    int n_predict = 64, n_threads = 1, n_ctx = 512;
    for (int i = 1; i < argc; i++) {
        std::string a = argv[i];
        bool has_val = i + 1 < argc;
        if      (a == "-m" && has_val) model_path = argv[++i];
        else if (a == "-p" && has_val) prompt     = argv[++i];
        else if (a == "-n" && has_val) n_predict  = atoi(argv[++i]);
        else if (a == "-t" && has_val) n_threads  = atoi(argv[++i]);
        else if (a == "-c" && has_val) n_ctx      = atoi(argv[++i]);
        else if ((a == "--temp" || a == "-s" || a == "-ngl") && has_val) i++; // greedy, CPU only
        else if (a == "--ignore-eos" || a == "--no-display-prompt") {}
        else { fprintf(stderr, "llama-mini: unknown argument %s\n", a.c_str()); return 2; }
    }
    if (model_path.empty() || prompt.empty()) {
        fprintf(stderr, "usage: llama-mini -m model.gguf -p prompt [-n 64] [-t 1] [-c 512]\n");
        return 2;
    }

    llama_backend_init();
    llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = 0;
    llama_model * model = llama_load_model_from_file(model_path.c_str(), mparams);
    if (!model) { fprintf(stderr, "llama-mini: failed to load model\n"); return 1; }

    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = n_ctx;
    cparams.n_batch = n_ctx;
    cparams.n_threads = n_threads;
    cparams.n_threads_batch = n_threads;
    cparams.no_perf = false;
    llama_context * ctx = llama_new_context_with_model(model, cparams);
    if (!ctx) { fprintf(stderr, "llama-mini: failed to create context\n"); return 1; }

    std::vector<llama_token> tokens(prompt.size() + 16);
    int n = llama_tokenize(model, prompt.c_str(), (int32_t) prompt.size(), tokens.data(),
                           (int32_t) tokens.size(), true, true);
    if (n <= 0) { fprintf(stderr, "llama-mini: tokenize failed\n"); return 1; }
    tokens.resize(n);

    llama_sampler * smpl = llama_sampler_chain_init(llama_sampler_chain_default_params());
    llama_sampler_chain_add(smpl, llama_sampler_init_greedy());

    llama_batch batch = llama_batch_get_one(tokens.data(), (int32_t) tokens.size());
    for (int i = 0; i < n_predict; i++) {
        if (llama_decode(ctx, batch) != 0) { fprintf(stderr, "llama-mini: decode failed\n"); return 1; }
        llama_token id = llama_sampler_sample(smpl, ctx, -1);
        char buf[256];
        int len = llama_token_to_piece(model, id, buf, sizeof(buf), 0, false);
        if (len > 0) { fwrite(buf, 1, len, stdout); fflush(stdout); }
        tokens.assign(1, id);
        batch = llama_batch_get_one(tokens.data(), 1);
    }
    fputc(10, stdout);
    llama_perf_context_print(ctx);

    llama_sampler_free(smpl);
    llama_free(ctx);
    llama_free_model(model);
    llama_backend_free();
    return 0;
}
