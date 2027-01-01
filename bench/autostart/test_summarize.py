import json
import unittest
from pathlib import Path

from summarize import stats, summarize


class ComparisonTest(unittest.TestCase):
    def setUp(self):
        path = Path(__file__).with_name("synthetic.example.json")
        self.log = json.loads(path.read_text(encoding="utf-8"))

    def test_example(self):
        report = summarize(self.log)
        self.assertEqual(report["source"], "synthetic")
        os, app = report["results"]["llm_os"], report["results"]["linux_app"]
        self.assertEqual(os["recovery"], dict(planned=2, ok=1, failed=0, missing=1, success_pct=50))
        self.assertEqual(app["install"]["failed"], 1)
        self.assertEqual(app["recovery"]["success_pct"], 50)
        self.assertEqual(os["voice"]["failed"], 1)
        self.assertEqual(os["voice"]["audio_ms"], dict(n=2, p50=300, p95=500, missing_in_ok=0))
        self.assertEqual(os["voice"]["answer_ms"]["p50"], 400)
        self.assertEqual(app["voice"]["audio_ms"], dict(n=2, p50=400, p95=600, missing_in_ok=1))
        self.assertEqual(app["voice"]["done_ms"], dict(n=3, p50=1800, p95=2000, missing_in_ok=0))

    def test_nearest_rank(self):
        self.assertEqual(stats(list(range(20, 0, -1))), dict(n=20, p50=10, p95=19))
        self.assertEqual(stats([0]), dict(n=1, p50=0, p95=0))

    def test_no_valid_samples(self):
        trial = self.log["trials"][-1]
        trial["llm_os"].update(user_end_ms=0, audio_ms=100)
        del trial["linux_app"]["user_end_ms"]
        self.log["trials"] = [trial]
        for side in summarize(self.log)["results"].values():
            self.assertIsNone(side["install"]["success_pct"])
            for key in ("audio_ms", "answer_ms", "done_ms"):
                self.assertEqual(side["voice"][key]["n"], 0)
                self.assertIsNone(side["voice"][key]["p95"])

    def test_bad_timestamp(self):
        for value in (True, -1, 499, 901, "800", 0.5):
            with self.subTest(value=value), self.assertRaises(ValueError):
                self.log["trials"][4]["llm_os"]["audio_ms"] = value
                summarize(self.log)

    def test_duplicate(self):
        self.log["trials"].append(self.log["trials"][0])
        with self.assertRaisesRegex(ValueError, "duplicate"):
            summarize(self.log)

    def test_mixed_conditions_rejected(self):
        for field in ("source", "device", "model_sha256"):
            with self.subTest(field=field), self.assertRaises(ValueError):
                summarize(dict(self.log, trials=[dict(self.log["trials"][0], **{field: "other"})]))


if __name__ == "__main__":
    unittest.main()
