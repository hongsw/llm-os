"""The defaults of roundtrip.py without importing it (it needs the speech models).
Run: python3 -m unittest test_defaults"""
import ast
import unittest
from pathlib import Path

from phrases import COMMA_MIN, FIRST_WRAP


def constants():
    tree = ast.parse((Path(__file__).parent / "roundtrip.py").read_text(encoding="utf-8"))
    names = {}
    for node in tree.body:
        if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
            names[node.targets[0].id] = node.value
    env = {"FIRST_WRAP": FIRST_WRAP, "COMMA_MIN": COMMA_MIN}
    env["SILENCE"] = ast.literal_eval(names["SILENCE"])
    env["DEFAULT_VARIANT"] = ast.literal_eval(names["DEFAULT_VARIANT"])
    env["VARIANTS"] = eval(compile(ast.Expression(names["VARIANTS"]), "roundtrip.py", "eval"), {}, env)
    return env


class Defaults(unittest.TestCase):
    def test_turn_ends_after_0_3_s_and_the_first_phrase_is_unchanged(self):
        c = constants()
        self.assertEqual(c["SILENCE"], 0.3)
        self.assertEqual(c["VARIANTS"][c["DEFAULT_VARIANT"]], (0.3, FIRST_WRAP, COMMA_MIN))

    def test_the_old_default_and_the_short_first_phrase_stay_options(self):
        v = constants()["VARIANTS"]
        self.assertEqual(v["base"], (0.5, FIRST_WRAP, COMMA_MIN))
        self.assertEqual(v["short"][1:], (6, 2))


if __name__ == "__main__":
    unittest.main()
