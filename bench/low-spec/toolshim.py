#!/usr/bin/env python3
"""toolshim.py --backend URL --format qwen|bitnet|plain [--port 8390]

A small OpenAI-compatible /v1/chat/completions server in front of a model
server's raw /completion endpoint (llama.cpp, bitnet.cpp, or mmfree-server.py
here). It exists so that the M4 harness can drive models whose servers do not
parse tool calls, with the same tool prompt for every model:

  * the tool block is the one llm-os's built-in engine writes
    (app/lib/llmos/chat_template.ex: "# Tools ... <tools></tools> ...
    <tool_call>{json}</tool_call>", keys in the same order), and tool
    results go back as <tool_response> blocks in a user turn;
  * only the turn markers differ per model:
      qwen    ChatML, the built-in engine's prompt byte for byte
      bitnet  "Role: text<|eot_id|>" (the chat_template in
              microsoft/bitnet-b1.58-2B-4T tokenizer_config.json)
      plain   "User: ...\\n\\nAssistant:" for a base model without chat tuning
  * the answer is parsed like ChatTemplate.parse_tool_calls/1: text before the
    first <tool_call> is content, every block is one call.

Non-streaming only (the M4 harness sends stream=false). Standard library only.
"""
import argparse, json, re, secrets, time, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

QWEN_SYSTEM = "You are Qwen, created by Alibaba Cloud. You are a helpful assistant."
OTHER_SYSTEM = "You are a helpful assistant."
TOOLS_HEAD = ("\n\n# Tools\n\nYou may call one or more functions to assist with the user query.\n\n"
              "You are provided with function signatures within <tools></tools> XML tags:\n<tools>")
TOOLS_TAIL = ("\n</tools>\n\nFor each function call, return a json object with function name and "
              "arguments within <tool_call></tool_call> XML tags:\n<tool_call>\n"
              "{\"name\": <function-name>, \"arguments\": <args-json-object>}\n</tool_call>")
KEY_ORDER = ["type", "function", "name", "description", "parameters", "properties", "required"]
MARKERS = ["<|im_start|>", "<|im_end|>", "<|eot_id|>", "<|begin_of_text|>",
           "<tool_call>", "</tool_call>", "<tool_response>", "</tool_response>"]

FORMATS = {
    # turn(role, body) -> text; gen = generation prompt; stop strings
    "qwen": dict(system=QWEN_SYSTEM, turn=lambda r, b: f"<|im_start|>{r}{b}<|im_end|>\n",
                 nl=True, gen="<|im_start|>assistant\n", stop=["<|im_end|>", "<|endoftext|>"], bos=""),
    "bitnet": dict(system=OTHER_SYSTEM, turn=lambda r, b: f"{r.capitalize()}: {b.strip()}<|eot_id|>",
                   nl=False, gen="Assistant: ", stop=["<|eot_id|>", "<|end_of_text|>"], bos=""),
    "plain": dict(system=OTHER_SYSTEM, turn=lambda r, b: f"{r.capitalize()}: {b.strip()}\n\n",
                  nl=False, gen="Assistant:", stop=["\nUser:", "\n\nUser", "</s>"], bos=""),
}


def pyjson(v):
    if isinstance(v, dict):
        keys = sorted(v, key=lambda k: (0, KEY_ORDER.index(k)) if k in KEY_ORDER else (1, k))
        return "{" + ", ".join(json.dumps(k, ensure_ascii=False) + ": " + pyjson(v[k]) for k in keys) + "}"
    if isinstance(v, list):
        return "[" + ", ".join(pyjson(x) for x in v) + "]"
    return json.dumps(v, ensure_ascii=False)


def sanitize(s):
    for m in MARKERS:
        s = s.replace(m, "")
    return s


def text_of(c):
    if c is None:
        return ""
    if isinstance(c, str):
        return c
    return "\n".join(p.get("text", "") for p in c if isinstance(p, dict) and p.get("type") == "text")


def render(fmt, messages, tools):
    f = FORMATS[fmt]
    msgs = list(messages)
    if not msgs or msgs[0].get("role") != "system":
        msgs = [{"role": "system", "content": f["system"]}] + msgs
    sys = sanitize(text_of(msgs[0]["content"]))
    if tools:
        sys += TOOLS_HEAD + "".join("\n" + pyjson(t) for t in tools) + TOOLS_TAIL
    nl = "\n" if f["nl"] else ""
    out = f["bos"] + f["turn"]("system", nl + sys)
    i, rest = 0, msgs[1:]
    while i < len(rest):
        m = rest[i]
        role = m.get("role")
        if role == "tool":
            body = ""
            while i < len(rest) and rest[i].get("role") == "tool":
                body += "\n<tool_response>\n" + sanitize(text_of(rest[i]["content"])) + "\n</tool_response>"
                i += 1
            out += f["turn"]("user", body)
            continue
        if role == "assistant" and m.get("tool_calls"):
            t = sanitize(text_of(m.get("content")))
            body = ("\n" + t if t else "")
            for c in m["tool_calls"]:
                fn = c.get("function", {})
                args = fn.get("arguments") or "{}"
                if not isinstance(args, str):
                    args = json.dumps(args, ensure_ascii=False)
                body += "\n<tool_call>\n{\"name\": " + pyjson(fn.get("name", "")) + ", \"arguments\": " + args + "}\n</tool_call>"
            out += f["turn"]("assistant", body)
        else:
            out += f["turn"](role, nl + sanitize(text_of(m.get("content"))))
        i += 1
    return out + f["gen"]


def parse_calls(text):
    if "<tool_call>" not in text:
        return text.strip(), []
    content, after = text.split("<tool_call>", 1)
    calls = []
    for b in ("<tool_call>" + after).split("<tool_call>"):
        if not b.strip():
            continue
        js = b.split("</tool_call>", 1)[0].strip()
        try:
            obj = json.loads(js)
            name, args = obj["name"], obj.get("arguments", {})
            if not isinstance(name, str) or not isinstance(args, dict):
                raise ValueError
        except Exception:
            # not a valid call: keep it as text, as the built-in engine does
            return text.strip(), []
        calls.append({"id": "call_" + secrets.token_hex(8), "type": "function",
                      "function": {"name": name, "arguments": json.dumps(args, ensure_ascii=False)}})
    return content.strip(), calls


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, code, obj):
        b = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        if self.path.rstrip("/").endswith("/models"):
            return self.reply(200, {"object": "list", "data": [{"id": ARGS.model, "object": "model"}]})
        self.reply(200 if self.path.startswith("/health") else 404, {"status": "ok"})

    def do_POST(self):
        if not self.path.rstrip("/").endswith("/chat/completions"):
            return self.reply(404, {"error": "not found"})
        req = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))) or b"{}")
        if req.get("stream"):
            return self.reply(400, {"error": {"message": "toolshim: stream not supported"}})
        prompt = render(ARGS.format, req.get("messages", []), req.get("tools") or [])
        body = {"prompt": prompt, "n_predict": int(req.get("max_tokens") or ARGS.max_tokens),
                "temperature": float(req["temperature"]) if req.get("temperature") is not None else ARGS.temperature,
                "top_p": float(req.get("top_p", 0.8)), "top_k": 20, "repeat_penalty": 1.05,
                "stop": FORMATS[ARGS.format]["stop"], "cache_prompt": True}
        t0 = time.time()
        r = urllib.request.urlopen(urllib.request.Request(ARGS.backend.rstrip("/") + "/completion",
                                                          json.dumps(body).encode(),
                                                          {"content-type": "application/json"}), timeout=1800)
        res = json.loads(r.read())
        text = res.get("content", "")
        content, calls = parse_calls(text) if req.get("tools") else (text.strip(), [])
        msg = {"role": "assistant", "content": content or (None if calls else "")}
        if calls:
            msg["tool_calls"] = calls
        stopped_limit = res.get("stopped_limit") or res.get("stop_type") == "limit"
        fin = "tool_calls" if calls else ("length" if stopped_limit else "stop")
        usage = {"prompt_tokens": res.get("tokens_evaluated", 0), "completion_tokens": res.get("tokens_predicted", 0)}
        usage["total_tokens"] = usage["prompt_tokens"] + usage["completion_tokens"]
        if ARGS.log:
            with open(ARGS.log, "a") as fh:
                fh.write(json.dumps({"t": round(time.time() - t0, 2), "prompt_tail": prompt[-300:], "raw": text},
                                    ensure_ascii=False) + "\n")
        self.reply(200, {"id": "chatcmpl-" + secrets.token_hex(6), "object": "chat.completion",
                         "created": int(time.time()), "model": ARGS.model,
                         "choices": [{"index": 0, "message": msg, "finish_reason": fin}], "usage": usage})


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--backend", required=True, help="model server base URL with a llama.cpp-style /completion")
    p.add_argument("--format", choices=FORMATS, required=True)
    p.add_argument("--model", default="shim")
    p.add_argument("--port", type=int, default=8390)
    p.add_argument("--max-tokens", type=int, default=512, help="when the request sets none (built-in default)")
    p.add_argument("--temperature", type=float, default=0.7, help="when the request sets none (built-in default)")
    p.add_argument("--log", help="append prompt tails and raw answers here")
    ARGS = p.parse_args()
    ThreadingHTTPServer(("0.0.0.0", ARGS.port), H).serve_forever()
