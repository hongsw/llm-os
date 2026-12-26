//! The candle side of `native/llama_shim/prompt_tokens.h`: only the two ChatML
//! markers of a rendered prompt become control tokens. `LlmOs.ChatTemplate`
//! writes them and strips them from every text it is given; another special
//! token spelled out in a message stays ordinary text.

use tokenizers::Tokenizer;

const MARKERS: [&str; 2] = ["<|im_start|>", "<|im_end|>"];

/// `tokenizer` must have been set up with `set_encode_special_tokens(true)`.
pub fn encode(tokenizer: &Tokenizer, prompt: &str) -> tokenizers::Result<Vec<u32>> {
    let mut ids = Vec::new();
    let mut rest = prompt;
    loop {
        let next = MARKERS
            .iter()
            .filter_map(|m| Some((rest.find(m)?, m.len(), tokenizer.token_to_id(m)?)))
            .min();
        let text = next.map_or(rest, |(at, _, _)| &rest[..at]);
        if !text.is_empty() {
            ids.extend_from_slice(tokenizer.encode(text, false)?.get_ids());
        }
        match next {
            Some((at, len, id)) => {
                ids.push(id);
                rest = &rest[at + len..];
            }
            None => return Ok(ids),
        }
    }
}
