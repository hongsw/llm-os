#!/usr/bin/env python3
"""mmfree-server.py --model DIR [--port 8080] [--threads 2] [--dtype float32|bfloat16] [--cpu-patch]

The smallest llama.cpp-compatible HTTP surface (GET /health, POST /completion
with or without "stream") around a MatMul-free LM (ridger/MMfreeLM-*,
github.com/ridgerchu/matmulfreellm) on the CPU with PyTorch, so speed.py and
toolshim.py can drive it like the other two servers.

The upstream package targets CUDA + Triton. This is the CPU attempt: import
`mmfreelm` to register the HGRNBit architecture with transformers, load the
weights on the CPU, and decode one token at a time with the model's own
recurrent cache. --cpu-patch swaps the Triton/CUDA kernels for the plain
PyTorch ones in mmfree_cpu.py. Whatever fails is printed with its traceback; that is a
result too (docs/low-spec-models.ko.md).
"""
import argparse, json, sys, threading, time, traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

p = argparse.ArgumentParser()
p.add_argument("--model", required=True)
p.add_argument("--port", type=int, default=8080)
p.add_argument("--threads", type=int, default=2)
p.add_argument("--dtype", default="float32")
p.add_argument("--cpu-patch", action="store_true", help="replace the GPU kernels with mmfree_cpu.py")
ARGS = p.parse_args()

STATE = {"ready": False, "error": None}
LOCK = threading.Lock()


def load():
    try:
        import torch
        torch.set_num_threads(ARGS.threads)
        import mmfreelm  # noqa: F401  registers hgrn_bit
        if ARGS.cpu_patch:
            import mmfree_cpu
            mmfree_cpu.apply()
        from transformers import AutoModelForCausalLM, AutoTokenizer
        t0 = time.time()
        tok = AutoTokenizer.from_pretrained(ARGS.model)
        model = AutoModelForCausalLM.from_pretrained(ARGS.model, torch_dtype=getattr(torch, ARGS.dtype))
        model.eval()
        if ARGS.cpu_patch:
            mmfree_cpu.quantize_weights(model)
        STATE.update(torch=torch, tok=tok, model=model, ready=True, load_s=time.time() - t0)
        print(f"loaded in {STATE['load_s']:.1f}s, torch {torch.__version__}, threads {torch.get_num_threads()}",
              flush=True)
    except Exception:
        STATE["error"] = traceback.format_exc()
        print(STATE["error"], file=sys.stderr, flush=True)


def generate(prompt, n_predict, temperature, stop, ignore_eos, emit):
    torch, tok, model = STATE["torch"], STATE["tok"], STATE["model"]
    ids = tok(prompt, return_tensors="pt").input_ids
    n_prompt = ids.shape[1]
    out_ids, text, t_first, past = [], "", None, None
    t0 = time.time()
    with torch.inference_mode():
        cur = ids
        for _ in range(n_predict):
            o = model(input_ids=cur, past_key_values=past, use_cache=True)
            past = o.past_key_values
            logits = o.logits[0, -1].float()
            if temperature and temperature > 0:
                nxt = int(torch.multinomial(torch.softmax(logits / temperature, -1), 1))
            else:
                nxt = int(torch.argmax(logits))
            if nxt == tok.eos_token_id and not ignore_eos:
                break
            out_ids.append(nxt)
            new = tok.decode(out_ids, skip_special_tokens=True)
            piece, text = new[len(text):], new
            if t_first is None:
                t_first = time.time()
            emit(piece)
            if any(s and s in text for s in stop):
                for s in stop:
                    if s and s in text:
                        text = text[:text.index(s)]
                break
            cur = torch.tensor([[nxt]])
    t_end = time.time()
    dec = (len(out_ids) - 1) / (t_end - t_first) if t_first and len(out_ids) > 1 else None
    return text, {"prompt_n": n_prompt, "predicted_n": len(out_ids),
                  "prompt_ms": ((t_first or t_end) - t0) * 1000, "predicted_per_second": dec}


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send_json(self, code, obj):
        b = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        if STATE["error"]:
            return self.send_json(500, {"error": STATE["error"]})
        self.send_json(200 if STATE["ready"] else 503, {"status": "ok" if STATE["ready"] else "loading"})

    def do_POST(self):
        if not STATE["ready"]:
            return self.send_json(503, {"error": STATE["error"] or "loading"})
        req = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))) or b"{}")
        args = (req.get("prompt", ""), int(req.get("n_predict", 128)), float(req.get("temperature", 0.7)),
                req.get("stop") or [], bool(req.get("ignore_eos")))
        with LOCK:
            if req.get("stream"):
                self.send_response(200)
                self.send_header("content-type", "text/event-stream")
                self.end_headers()

                def emit(piece):
                    self.wfile.write(b"data: " + json.dumps({"content": piece, "stop": False}).encode() + b"\n\n")
                    self.wfile.flush()

                text, timings = generate(*args, emit)
                self.wfile.write(b"data: " + json.dumps({"content": "", "stop": True, "timings": timings,
                                                         "tokens_predicted": timings["predicted_n"]}).encode() + b"\n\n")
            else:
                text, timings = generate(*args, lambda _: None)
                self.send_json(200, {"content": text, "timings": timings, "tokens_predicted": timings["predicted_n"],
                                     "tokens_evaluated": timings["prompt_n"],
                                     "stopped_limit": timings["predicted_n"] >= args[1]})


threading.Thread(target=load, daemon=True).start()
ThreadingHTTPServer(("127.0.0.1", ARGS.port), H).serve_forever()
