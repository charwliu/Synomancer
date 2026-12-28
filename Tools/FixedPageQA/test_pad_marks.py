import contextlib
import io
import tempfile
import unittest
from pathlib import Path

from check_pad_marks import analyze


class PadMarksTests(unittest.TestCase):
    def check(self, text):
        with tempfile.TemporaryDirectory() as temp, contextlib.redirect_stdout(io.StringIO()):
            log = Path(temp) / "capture.txt"
            log.write_text(text)
            analyze(log, 1, screen=True, prepared=True)

    def setUp(self):
        tags = "green defaults saved actionEnd repaint hit publish submit".split()
        self.log = "".join(f"PAD 1 {tag} {i}\n" for i, tag in enumerate(tags, 1))
        self.log += ("PAD 1 present 9 ff83df76=6000\n"
                     "SCREEN 1 8 8 ffffdb00=5000\n"
                     "SCREEN 1 9 9 ff83df76=5000\nPAD done 1\n")

    def test_old_color_until_new_frame(self):
        self.check(self.log)

    def test_rollback_missing_or_mixed_pixels(self):
        for sample in ("ffffdb00=5000", "missing", "ff83df76=5000,ffffdb00=3000"):
            with self.subTest(sample=sample), self.assertRaises(ValueError):
                self.check(self.log.replace("PAD done", f"SCREEN 1 10 10 {sample}\nPAD done"))

    def test_requires_hit_transition_and_valid_presentation(self):
        for source, replacement in ((" hit ", " miss "), ("present 9", "present 0"),
                                    ("ff83df76=5000", "ffffdb00=5000"),
                                    ("ff83df76=6000", "ffffdb00=6000"),
                                    ("PAD done 1", "")):
            with self.subTest(source=source), self.assertRaises(ValueError):
                self.check(self.log.replace(source, replacement))


if __name__ == "__main__":
    unittest.main()
