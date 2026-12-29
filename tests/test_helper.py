import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import fa_sub_helper as h  # noqa: E402


class TestPersianNormalization(unittest.TestCase):
    def test_arabic_urdu_letters_normalized(self):
        self.assertEqual(h.normalize_persian("كتاب عربي و يادگيري"), "کتاب عربی و یادگیری")
        self.assertEqual(h.normalize_persian("سلام ، خوبی ؟"), "سلام، خوبی؟")

    def test_zwnj_and_noise_cleaned(self):
        self.assertEqual(h.normalize_persian("می\u200c\u200cخواهم \u200c بروم ♪ [موزیک]"), "می\u200cخواهم بروم")

    def test_collapse_repetitions(self):
        self.assertEqual(
            h.collapse_repetitions("اینجا به اینجا به اینجا به اینجا به بریم"),
            "اینجا به بریم",
        )
        self.assertEqual(h.collapse_repetitions("سلام سلام"), "سلام سلام")


class TestGlossary(unittest.TestCase):
    def test_glossary_replacement_and_targets(self):
        with tempfile.TemporaryDirectory() as td:
            gp = Path(td) / "g.txt"
            gp.write_text(
                "# comment\n"
                "فول سگ => فول\u200cاستک\n"
                "لارو => لاراول\n"
                "برنامه سک => برنامه\u200cنویس فول\u200cاستک\n",
                encoding="utf-8",
            )
            rules = h.load_glossary(gp)
            self.assertEqual(
                h.apply_glossary("من فول سگ و لارو کار میکنم", rules),
                "من فول\u200cاستک و لاراول کار میکنم",
            )
            targets = h.glossary_targets(gp)
            self.assertEqual(targets, ["فول\u200cاستک", "لاراول", "برنامه\u200cنویس فول\u200cاستک"])


class TestWordsToCuesAndOutputs(unittest.TestCase):
    def test_words_to_cues_join_and_pause_break(self):
        words = [
            {"text": "سلام", "start": 0.2, "end": 0.5},
            {"text": "،", "start": 0.5, "end": 0.55, "join": True},
            {"text": "خوبی؟", "start": 0.6, "end": 1.0},
            {"text": "شروع", "start": 2.5, "end": 2.9},
            {"text": "می\u200cکنیم.", "start": 3.0, "end": 3.5},
        ]
        cues = h.words_to_cues(words, offset_s=0.0, max_chars=42)
        self.assertEqual(len(cues), 2)
        self.assertEqual(cues[0].text, "سلام، خوبی؟")
        self.assertEqual(cues[1].text, "شروع می\u200cکنیم.")
        self.assertLessEqual(cues[0].end_ms, cues[1].start_ms)

    def test_merge_and_clean_wraps_and_repairs_overlaps(self):
        raw = [
            h.Cue(1000, 1000, "یک جمله\u200cی نسبتاً طولانی برای تست شکستن خط روی مرز کلمه در زیرنویس فارسی"),
            h.Cue(1200, 2000, "جمله دوم"),
        ]
        cleaned = h.merge_and_clean(raw, max_len=30, max_lines=1, rtl_mark=True)
        self.assertGreaterEqual(len(cleaned), 3)
        for idx in range(len(cleaned)):
            self.assertTrue(cleaned[idx].text.startswith("\u200f"))
            self.assertGreater(cleaned[idx].end_ms, cleaned[idx].start_ms)
            if idx > 0:
                self.assertGreaterEqual(cleaned[idx].start_ms, cleaned[idx - 1].end_ms)

    def test_write_srt_vtt_txt(self):
        cues = [
            h.Cue(500, 2100, "سلام دنیا"),
            h.Cue(2500, 4000, "خط اول\nخط دوم"),
        ]
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            h.write_srt_atomic(cues, d / "out.srt")
            h.write_vtt_atomic(cues, d / "out.vtt")
            h.write_txt_atomic(cues, d / "out.txt")

            srt = (d / "out.srt").read_text(encoding="utf-8")
            vtt = (d / "out.vtt").read_text(encoding="utf-8")
            txt = (d / "out.txt").read_text(encoding="utf-8")

            self.assertIn("00:00:00,500 --> 00:00:02,100", srt)
            self.assertTrue(vtt.startswith("WEBVTT\n"))
            self.assertIn("00:00:00.500 --> 00:00:02.100", vtt)
            self.assertEqual(txt, "سلام دنیا خط اول خط دوم\n")


class TestChunkPlanning(unittest.TestCase):
    def test_plan_chunks_splits_on_silence(self):
        segs = [(0.0, 50.0), (52.0, 110.0), (113.0, 175.0), (178.0, 250.0), (252.0, 320.0)]
        chunks = h.plan_chunks(segs, duration=325.0, target_s=180.0, max_s=240.0)
        self.assertEqual(len(chunks), 2)
        self.assertEqual(chunks[0]["start"], 0.0)
        self.assertGreaterEqual(chunks[0]["end"], 175.0)
        self.assertLessEqual(chunks[0]["end"], 178.0)
        self.assertEqual(chunks[1]["start"], chunks[0]["end"])
        self.assertEqual(chunks[1]["end"], 325.0)

    def test_parse_vad_json(self):
        with tempfile.TemporaryDirectory() as td:
            vp = Path(td) / "vad.json"
            vp.write_text(json.dumps([[1.5, 4.0], [0.2, 1.0], [5.0, 4.0]]), encoding="utf-8")
            self.assertEqual(h.parse_vad_json(str(vp)), [(0.2, 1.0), (1.5, 4.0)])


if __name__ == "__main__":
    unittest.main()
