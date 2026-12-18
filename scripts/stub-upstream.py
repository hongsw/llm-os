#!/usr/bin/env python3
"""stub-upstream.py [port] [model]

A minimal OpenAI-compatible upstream for gateway-mode tests when no real model
server is available: GET /v1/models, POST /v1/chat/completions (stream or not).
The reply is fixed text, sent at once (stream: one word per chunk, 2 ms apart),
so the timings it yields are the image's and the network path's, not a model's.
Standard library only. Default 127.0.0.1:8383, model "stub".
"""
import json, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8383
MODEL = sys.argv[2] if len(sys.argv) > 2 else "stub"
WORDS = ("A unikernel is a single-purpose machine image in which one application "
         "is compiled together with only the operating-system pieces it needs, "
         "so it boots directly on a hypervisor or hardware without a general-purpose OS.").split()


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def _json(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        if self.path.rstrip("/") == "/v1/models":
            return self._json(200, {"object": "list", "data": [{"id": MODEL, "object": "model", "owned_by": "stub"}]})
        self._json(404, {"error": {"message": "not found"}})

    def do_POST(self):
        n = int(self.headers.get("content-length") or 0)
        req = json.loads(self.rfile.read(n) or b"{}")
        if self.path.rstrip("/") != "/v1/chat/completions":
            return self._json(404, {"error": {"message": "not found"}})
        words = WORDS[: int(req.get("max_tokens") or len(WORDS))]
        base = {"id": "chatcmpl-stub", "object": "chat.completion.chunk", "created": int(time.time()), "model": req.get("model", MODEL)}
        if not req.get("stream"):
            return self._json(200, dict(base, object="chat.completion", choices=[{"index": 0, "finish_reason": "stop",
                              "message": {"role": "assistant", "content": " ".join(words)}}]))
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("transfer-encoding", "chunked")
        self.end_headers()

        def send(obj):
            data = ("data: " + (obj if isinstance(obj, str) else json.dumps(obj)) + "\n\n").encode()
            self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))
            self.wfile.flush()

        send(dict(base, choices=[{"index": 0, "delta": {"role": "assistant", "content": ""}, "finish_reason": None}]))
        for i, w in enumerate(words):
            send(dict(base, choices=[{"index": 0, "delta": {"content": (" " if i else "") + w}, "finish_reason": None}]))
            time.sleep(0.002)
        send(dict(base, choices=[{"index": 0, "delta": {}, "finish_reason": "stop"}]))
        send("[DONE]")
        self.wfile.write(b"0\r\n\r\n")


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
