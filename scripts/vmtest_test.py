#!/usr/bin/env python3
"""vmtest_test.py: do the judges of scripts/vmtest.py fail what is broken?

Each good sample passes, and each sample with one thing wrong with it does
not. No VM, no image: about a second, on every PR (.github/workflows/test.yml).
"""
import copy, json, os, sys, unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import vmtest as v


def sse(*events, done=True):
    return ["data: " + json.dumps(e) for e in events] + (["data: [DONE]"] if done else [])


def piece(text=None, end=None):
    return {"choices": [{"index": 0, "delta": {"content": text} if text is not None else {}, "finish_reason": end}]}


USAGE = {"choices": [], "usage": {"prompt_tokens": 9, "completion_tokens": 2}}
SSE = "text/event-stream; charset=utf-8"


class Judges(unittest.TestCase):
    def fails(self, fn, *args):
        with self.assertRaises(v.Failed):
            fn(*args)

    def test_stream(self):
        good = [piece("Hel"), piece("lo"), piece(end="stop"), USAGE]
        self.assertEqual(v.judge_stream(SSE, sse(*good))["text"], "Hello")
        for name, type_, lines in [
            ("not a stream", "application/json", sse(*good)),
            ("cut off", SSE, sse(*good, done=False)),
            ("nothing", SSE, []),
            ("no text", SSE, sse(piece(end="stop"), USAGE)),
            ("only spaces", SSE, sse(piece(" \n"), piece(end="stop"), USAGE)),
            ("an error half way", SSE, sse(piece("Hel"), {"error": {"message": "x"}})),
            ("no finish_reason", SSE, sse(piece("Hello"), USAGE)),
            ("two finish_reasons", SSE, sse(piece("Hello", "stop"), piece(end="length"), USAGE)),
            ("another finish_reason", SSE, sse(piece("Hello", "error"), USAGE)),
            ("no usage", SSE, sse(piece("Hello", "stop"))),
            ("no tokens counted", SSE, sse(piece("Hello", "stop"), {"usage": {"prompt_tokens": 9, "completion_tokens": 0}})),
            ("half a character", SSE, sse(piece("안\ufffd", "stop"), USAGE)),
        ]:
            with self.subTest(name):
                self.fails(v.judge_stream, type_, lines)

    def test_serial(self):
        good = "[init] init     ...\nLLMOS nif          loaded  add(40,2)=42  echo=ok\nLLMOS listening    port=8080\n"
        v.judge_serial(good)
        for line in ["Kernel panic - not syncing", "ERROR: Uncaught panic:", "[init] rebooting",
                     "LLMOS nif          NOT loaded:  {:error, :x}", "LLMOS nif          loaded  echo=MISMATCH",
                     "LLMOS model_error  no *.gguf in /data/models", "EXT2-fs error (device nvme0n1): x",
                     "LLMOS ui=flutter exited status=139; again in 3000 ms",
                     "LLMOS ui=flutter exited status=1; 3 starts without a frame, the console keeps the screen"]:
            with self.subTest(line):
                self.fails(v.judge_serial, good + line)
        v.judge_serial(good + "LLMOS model_error  no *.gguf in /data/models", False)

    def test_models(self):
        self.assertEqual(v.judge_models({"object": "list", "data": [{"id": "m"}]}), ["m"])
        for bad in [{"object": "list", "data": []}, {"data": [{"id": "m"}]}, {"object": "list", "data": [{"id": ""}]}]:
            with self.subTest(bad):
                self.fails(v.judge_models, bad)

    def test_screen(self):
        w, h = 800, 600
        flutter = bytearray(bytes(v.BG) * (w * h))
        for y in range(100, 120):
            flutter[(y * w + 100) * 3:(y * w + 400) * 3] = b"\xe6\xed\xf3" * 300
        v.judge_screen(w, h, bytes(flutter))
        text_console = bytearray(w * h * 3)
        text_console[:30000] = b"\xaa" * 30000
        for name, size, rgb in [("black", (w, h), bytes(w * h * 3)), ("text console", (w, h), bytes(text_console)),
                                ("empty first frame", (w, h), bytes(v.BG) * (w * h)),
                                ("VGA text mode", (720, 400), bytes(720 * 400 * 3)), ("white", (w, h), b"\xff" * (w * h * 3))]:
            with self.subTest(name):
                self.fails(v.judge_screen, *size, rgb)

    def test_audit(self):
        good = {"persistence": {"mode": "disk"}, "integrity": {"audit": "ok", "tasks": "ok"},
                "data": [{"seq": 1, "change": "boot"}, {"seq": 2, "change": "set"}, {"seq": 3, "change": "boot"}]}
        v.judge_audit(good, 2)
        self.fails(v.judge_audit, good, 1)
        for name, path, value in [("in memory", ("persistence", "mode"), "memory"), ("degraded", ("persistence", "mode"), "degraded"),
                                  ("chain broken", ("integrity", "audit"), "broken"), ("number missing", ("data", 1, "seq"), 7),
                                  ("number twice", ("data", 1, "seq"), 1), ("empty", ("data",), [])]:
            with self.subTest(name):
                bad = copy.deepcopy(good)
                at = bad
                for k in path[:-1]:
                    at = at[k]
                at[path[-1]] = value
                self.fails(v.judge_audit, bad, 2)


if __name__ == "__main__":
    unittest.main()
