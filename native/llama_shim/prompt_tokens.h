/* Tokenizes a prompt that LlmOs.ChatTemplate rendered.
 *
 * Only the two ChatML markers become control tokens. The template writes them
 * and strips them from every text it is given, so the ones left in the prompt
 * are its own. Everything between them is tokenized with parse_special=false:
 * another special token spelled out in a message (<|endoftext|>, ...) stays
 * ordinary text. llama.cpp already cuts its input at special tokens and
 * tokenizes the pieces on their own, so other prompts get the same ids as
 * before. (<tool_call> and </tool_call> are user-defined tokens, not control
 * tokens: llama.cpp keeps matching them.)
 *
 * A header of its own so that prompt_tokens_test.cpp can run it on the host.
 */
#ifndef LLMOS_PROMPT_TOKENS_H
#define LLMOS_PROMPT_TOKENS_H

#include "llama.h"

#include <string_view>
#include <vector>

namespace llmos {

inline bool append_tokens(const llama_vocab *vocab, std::string_view s, bool special, std::vector<llama_token> &out) {
    if (s.empty()) return true;
    const size_t at = out.size();
    out.resize(at + s.size() + 16);
    int32_t n = llama_tokenize(vocab, s.data(), (int32_t)s.size(), out.data() + at, (int32_t)(out.size() - at), false, special);
    if (n < 0) {
        out.resize(at + (size_t)(-n));
        n = llama_tokenize(vocab, s.data(), (int32_t)s.size(), out.data() + at, (int32_t)(out.size() - at), false, special);
    }
    if (n < 0) return false;
    out.resize(at + (size_t)n);
    return true;
}

inline bool prompt_tokens(const llama_vocab *vocab, std::string_view prompt, std::vector<llama_token> &out) {
    static constexpr std::string_view START = "<|im_start|>", END = "<|im_end|>";
    out.clear();
    size_t text = 0; // start of the text not tokenized yet
    for (size_t i = prompt.find("<|im_"); i != std::string_view::npos; i = prompt.find("<|im_", i)) {
        const std::string_view rest = prompt.substr(i);
        const size_t len = rest.substr(0, START.size()) == START ? START.size() : rest.substr(0, END.size()) == END ? END.size() : 0;
        if (len == 0) { i++; continue; }
        if (!append_tokens(vocab, prompt.substr(text, i - text), false, out)) return false;
        if (!append_tokens(vocab, prompt.substr(i, len), true, out)) return false;
        text = i += len;
    }
    return append_tokens(vocab, prompt.substr(text), false, out);
}

} // namespace llmos

#endif
