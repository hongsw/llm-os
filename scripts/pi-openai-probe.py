#!/usr/bin/env python3
"""Small OpenAI-compatible endpoint probe for constrained Linux hosts.

This deliberately uses only Python's standard library.  It is intended for a
Raspberry Pi (including 32-bit ARMv6) to reach an llm-os instance running on
another machine; it does not run a model locally.

Examples:
  python3 pi-openai-probe.py --endpoint http://llm-host:18080
  LLMOS_API_KEY=... python3 pi-openai-probe.py --endpoint https://host --chat 'hello'
  python3 pi-openai-probe.py --mock --chat 'hello'  # loopback-only smoke test
"""
import argparse
import json
import os
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen


def url(base, path):
    return base.rstrip("/") + path


def request_json(base, path, timeout, api_key=None, body=None):
    headers = {"accept": "application/json"}
    data = None
    if api_key:
        headers["authorization"] = "Bearer " + api_key
    if body is not None:
        headers["content-type"] = "application/json"
        data = json.dumps(body).encode("utf-8")
    req = Request(url(base, path), data=data, headers=headers)
    with urlopen(req, timeout=timeout) as response:
        return response.status, json.loads(response.read().decode("utf-8"))


class MockHandler(BaseHTTPRequestHandler):
    def log_message(self, _format, *_args):
        pass

    def send_json(self, payload):
        data = json.dumps(payload).encode("utf-8")
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/v1/models":
            self.send_json({"object": "list", "data": [{"id": "mock-llm", "object": "model"}]})
        else:
            self.send_error(404)

    def do_POST(self):
        if self.path != "/v1/chat/completions":
            self.send_error(404)
            return
        length = int(self.headers.get("content-length", "0"))
        json.loads(self.rfile.read(length).decode("utf-8"))
        self.send_json({"id": "mock", "object": "chat.completion", "model": "mock-llm",
                        "choices": [{"index": 0, "message": {"role": "assistant", "content": "mock ok"},
                                     "finish_reason": "stop"}]})


def mock_endpoint():
    server = ThreadingHTTPServer(("127.0.0.1", 0), MockHandler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server, "http://127.0.0.1:%d" % server.server_port


def main():
    parser = argparse.ArgumentParser(description="Probe a remote OpenAI-compatible API without local inference.")
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--endpoint", help="Base URL of the remote API, e.g. http://host:18080")
    group.add_argument("--mock", action="store_true", help="Run the probe against a temporary loopback mock")
    parser.add_argument("--chat", metavar="TEXT", help="Also send one non-streaming chat completion")
    parser.add_argument("--api-key", default=os.getenv("LLMOS_API_KEY"), help="Bearer token (or set LLMOS_API_KEY)")
    parser.add_argument("--timeout", type=float, default=15, help="Per-request timeout in seconds (default: 15)")
    args = parser.parse_args()

    server = None
    endpoint = args.endpoint
    if args.mock:
        server, endpoint = mock_endpoint()
        print("MODE mock-loopback endpoint=%s" % endpoint)
    else:
        print("MODE remote endpoint=%s" % endpoint)

    try:
        status, models = request_json(endpoint, "/v1/models", args.timeout, args.api_key)
        model_ids = [item.get("id") for item in models.get("data", []) if isinstance(item, dict) and item.get("id")]
        if status != 200 or not model_ids:
            raise ValueError("/v1/models returned no model ids: %r" % models)
        print("PASS models status=%d ids=%s" % (status, ",".join(model_ids)))
        if args.chat:
            status, completion = request_json(
                endpoint, "/v1/chat/completions", args.timeout, args.api_key,
                {"model": model_ids[0], "messages": [{"role": "user", "content": args.chat}], "stream": False},
            )
            choices = completion.get("choices", [])
            content = choices[0].get("message", {}).get("content") if choices else None
            if status != 200 or not content:
                raise ValueError("chat response has no assistant content: %r" % completion)
            print("PASS chat status=%d chars=%d" % (status, len(content)))
    except (HTTPError, URLError, TimeoutError, ValueError, json.JSONDecodeError) as exc:
        print("FAIL endpoint probe: %s" % exc, file=sys.stderr)
        return 1
    finally:
        if server:
            server.shutdown()
            server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
