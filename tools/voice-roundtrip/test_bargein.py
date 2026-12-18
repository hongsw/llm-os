import unittest

from bargein import decide, heard, phase


def trace(*runs, step=0.032):
    """runs of (count, speech, dB) -> a trace starting at 0."""
    out, t = [], 0.0
    for n, s, db in runs:
        for _ in range(n):
            t += step
            out.append((round(t, 3), s, db))
    return out


class Decide(unittest.TestCase):
    def test_stops_after_min_speech(self):
        t = trace((5, False, -60), (20, True, -26))
        self.assertAlmostEqual(decide(t, 0.3), 0.032 * 6 + 0.032 * 10, places=3)

    def test_short_speech_does_not_stop(self):
        self.assertIsNone(decide(trace((5, False, -60), (6, True, -26), (20, False, -60)), 0.3))

    def test_break_restarts_the_run(self):
        t = trace((8, True, -26), (1, False, -60), (8, True, -26))
        self.assertIsNone(decide(t, 0.3))

    def test_quiet_speech_is_ignored_with_a_level(self):
        t = trace((30, True, -41))
        self.assertIsNotNone(decide(t, 0.3))
        self.assertIsNone(decide(t, 0.3, min_db=-36))


class Heard(unittest.TestCase):
    spoken = [("안녕하세요.", 1.0), ("오늘은 날씨가 아주 좋습니다.", 2.0)]
    starts = [0.5, 1.5]

    def test_nothing_before_sound(self):
        self.assertEqual(heard(self.spoken, self.starts, 0.4), "")

    def test_whole_pieces_and_part_of_the_next(self):
        self.assertEqual(heard(self.spoken, self.starts, 2.8), "안녕하세요. 오늘은 날씨가")

    def test_part_without_a_space_is_dropped(self):
        self.assertEqual(heard(self.spoken, self.starts, 1.6), "안녕하세요.")

    def test_everything(self):
        self.assertEqual(heard(self.spoken, self.starts, 9), "안녕하세요. 오늘은 날씨가 아주 좋습니다.")


class Phase(unittest.TestCase):
    def test_phases(self):
        spoken, starts = [("가", 1.0)], [2.0]
        self.assertEqual(phase(0.5, None, [], []), "prefill")
        self.assertEqual(phase(0.5, 1.0, starts, spoken), "prefill")
        self.assertEqual(phase(1.5, 1.0, starts, spoken), "first")
        self.assertEqual(phase(2.5, 1.0, starts, spoken), "first")
        self.assertEqual(phase(3.5, 1.0, starts, spoken), "later")


if __name__ == "__main__":
    unittest.main()
