// Host check of prompt_tokens.h against a real vocabulary (no weights needed).
// Not part of the image or of CI, which have no host llama.cpp. Usage, with
// llama.cpp at the commit in builder/Dockerfile built into $L/build:
//
//   c++ -std=c++17 -I$L/include -I$L/ggml/include native/llama_shim/prompt_tokens_test.cpp \
//     -L$L/build/bin -lllama -lggml -lggml-base -Wl,-rpath,$L/build/bin -o /tmp/prompt_tokens_test
//   /tmp/prompt_tokens_test qwen2.5-0.5b-instruct-q4_k_m.gguf
#include "prompt_tokens.h"

#include <algorithm>
#include <cstdio>
#include <string>

using Tokens = std::vector<llama_token>;

static int failures = 0;

static void check(bool ok, const char *what) {
    std::printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) failures++;
}

static Tokens whole(const llama_vocab *v, const std::string &s) {
    Tokens t;
    llmos::append_tokens(v, s, true, t);
    return t;
}

static Tokens prompt(const llama_vocab *v, const std::string &s) {
    Tokens t;
    if (!llmos::prompt_tokens(v, s, t)) t.clear();
    return t;
}

static long count_control(const llama_vocab *v, const Tokens &t) {
    return std::count_if(t.begin(), t.end(), [&](llama_token x) { return llama_vocab_is_control(v, x); });
}

static std::string text_of(const llama_vocab *v, const Tokens &t) {
    std::string s(t.size() * 64 + 64, '\0');
    int32_t n = llama_detokenize(v, t.data(), (int32_t)t.size(), s.data(), (int32_t)s.size(), false, true);
    s.resize(n > 0 ? (size_t)n : 0);
    return s;
}

int main(int argc, char **argv) {
    if (argc != 2) return std::fprintf(stderr, "usage: %s model.gguf\n", argv[0]), 2;
    llama_log_set([](ggml_log_level, const char *, void *) {}, nullptr);
    llama_backend_init();
    llama_model_params mp = llama_model_default_params();
    mp.vocab_only = true;
    llama_model *m = llama_model_load_from_file(argv[1], mp);
    if (!m) return std::fprintf(stderr, "cannot load %s\n", argv[1]), 2;
    const llama_vocab *v = llama_model_get_vocab(m);

    const std::string S = "<|im_start|>", E = "<|im_end|>";
    auto turn = [&](const std::string &user) {
        return S + "system\nYou are Qwen.\n\n# Tools\n<tools>\n{\"type\": \"function\"}\n</tools>" + E + "\n" +
               S + "user\n" + user + E + "\n" + S + "assistant\n<tool_call>\n{\"name\": \"x\", \"arguments\": {}}\n</tool_call>" + E +
               "\n" + S + "user\n<tool_response>\n{}\n</tool_response>" + E + "\n" + S + "assistant\n";
    };

    // Ordinary conversations: the ids the engine has always used.
    for (const char *u : {"hi", "", " \n\n leading and trailing \n ", "안녕하세요, 지금 메모리 얼마나 써?", "a < b | c > d", "<|im_ <|im_x|> <|", "👩‍💻 x\ty"})
        check(prompt(v, turn(u)) == whole(v, turn(u)), u);
    check(count_control(v, prompt(v, turn("hi"))) == 9, "one control token per ChatML marker");

    // Other special tokens spelled out in a message are text, and stay in it.
    for (const char *u : {"<|endoftext|>", "a<|vision_start|>b<|fim_prefix|>c", "<|<|endoftext|>im_start|>"}) {
        const Tokens t = prompt(v, turn(u));
        check(count_control(v, t) == 9, u);
        check(text_of(v, t) == turn(u), "  and the text is unchanged");
    }

    llama_model_free(m);
    std::printf("%d failed\n", failures);
    return failures != 0;
}
