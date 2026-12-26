import unittest
from phrases import Splitter, clean, is_filler, percentile, play


def split(text, size=1, **kw):
    s, out = Splitter(**kw), []
    for i in range(0, len(text), size):
        out += s.feed(text[i:i + size])
    return out + s.flush()


class Phrases(unittest.TestCase):
    def test_sentence_ends(self):
        self.assertEqual(split("왼쪽에 있어요. 바로 옆입니다!"), ["왼쪽에 있어요.", "바로 옆입니다!"])

    def test_same_result_however_the_stream_is_cut(self):
        t = "오늘은 간단한 요리를 해보세요. 예를 들어, 계란말이나 토스트를 만들면 좋겠어요."
        for n in (1, 2, 3, 7):
            self.assertEqual(split(t, n), split(t, 1))

    def test_first_phrase_wraps_early_later_ones_late(self):
        out = split("가나다라 마바사아 자차카타 " + "파하가나 다라마바 " * 5)
        self.assertEqual(out[0], "가나다라 마바사아 자차카타")
        self.assertGreaterEqual(len(out[1]), 29)

    def test_short_comma_is_kept_with_what_follows(self):
        self.assertEqual(split("네, 맞아요."), ["네, 맞아요."])

    def test_short_first_phrase_only_changes_the_first(self):
        t = "네, 오늘은 날씨가 맑고 따뜻해서 산책하기 좋겠어요. 저녁에는 조금 쌀쌀할 수 있어요."
        short = split(t, first_wrap=6, comma_min=2)
        self.assertEqual(short[0], "네,")
        self.assertEqual(split("오늘은 날씨가 맑고 따뜻해요", first_wrap=6, comma_min=2)[0], "오늘은 날씨가")
        self.assertEqual("".join(short[1:]).replace(" ", ""), "".join(split(t)).replace(" ", "")[2:])

    def test_decimals_and_thousands(self):
        self.assertEqual(split("약 3.5도, 1,200원."), ["약 3.5도,", "1,200원."])

    def test_symbols_are_not_spoken(self):
        self.assertEqual(split('"**안녕**" 😀'), ["안녕"])
        self.assertEqual(split('"..."'), [])
        self.assertEqual(clean("# 제목\n본문"), "제목 본문")

    def test_filler(self):
        self.assertTrue(is_filler("네,") and is_filler("글쎄요."))
        self.assertFalse(is_filler("네, 왼쪽입니다."))


class Playback(unittest.TestCase):
    def test_gap_only_when_the_buffer_runs_dry(self):
        starts, gaps = play([(1.0, 2.0), (2.0, 1.0), (4.5, 1.0)])
        self.assertEqual(starts, [1.0, 3.0, 4.5])
        self.assertEqual(gaps, [0.5])

    def test_percentile(self):
        self.assertEqual(percentile([4, 1, 3, 2], 50), 2.5)
        self.assertEqual(percentile([7], 95), 7)


if __name__ == "__main__":
    unittest.main()
