"""Integration tests. Run with Supervisor on PATH after compiling app in test mode."""
import contextlib
import io
import json
import unittest
from unittest.mock import patch

import smoke
from summarize import summarize


class SmokeTest(unittest.TestCase):
    def setUp(self):
        self.output = io.StringIO()

    def results(self):
        log = json.loads(self.output.getvalue())
        self.assertEqual(log["source"], "synthetic")
        results = summarize(log)["results"]
        self.assertEqual(results["llm_os"]["recovery"]["missing"], 1)
        for side in results.values():
            self.assertEqual(side["install"]["planned"], 0)
            self.assertEqual(side["voice"]["planned"], 0)
        return results["linux_app"]["recovery"]

    def test_restart(self):
        with contextlib.redirect_stdout(self.output):
            smoke.main()
        self.assertEqual(self.results()["ok"], 1)

    def test_changed_model(self):
        probe = smoke.probe

        def change_model(work, supervisor, deadline, previous=None):
            pid = probe(work, supervisor, deadline, previous)
            if previous is None:
                path = work / "llmos/setup.json"
                settings = json.loads(path.read_text())
                settings["model"] = "other"
                path.write_text(json.dumps(settings))
            return pid

        with patch.object(smoke, "probe", change_model), contextlib.redirect_stdout(self.output):
            with self.assertRaisesRegex(RuntimeError, "unexpected reply"):
                smoke.main()
        self.assertEqual(self.results()["failed"], 1)


if __name__ == "__main__":
    unittest.main()
