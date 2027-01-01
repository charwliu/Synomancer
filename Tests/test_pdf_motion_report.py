"""Synthetic startup and zoom timelines for pdf-motion-report.py."""

import contextlib
import io
from pathlib import Path
import runpy
import unittest
from unittest.mock import Mock


report = runpy.run_path(str(Path(__file__).with_name("pdf-motion-report.py")))["report"]


def phase(name):
    # The host receives the second presentation callback first. Scheduled
    # notifications can arrive after the corresponding GPU work has finished.
    return f"""BEGIN {name} 1 3
TICK {name} 1.008 0.008 1
OFFSET 1.0001 1.0002 0
TICK {name} 1.016 0.008 1.008
OFFSET 1.0081 1.0084 15
FRAME 4 0 100 100 25
GPU 4 1.0082 1.0083 1.0085 1.009 1.010 1.011 1.012
SCHEDULED 4 1.013
FRAME 5 0 100 100 25
GPU 5 1.024 1.0241 1.0242 1.025 1.026 1.027 1.028
SCHEDULED 5 1.026
SHOW 5 1.048 1.049 1.050
SHOW 4 1.032 1.051 1.052
STOP {name} 1.1
END {name} 1.2 5 1 1048576 0
"""


class StartupTests(unittest.TestCase):
    def analyze(self, scroll, strict=True, zoom=None):
        path = Mock(name="motion")
        path.read_text.return_value = scroll + phase("inertia") + (zoom or phase("zoom")) + "PASS 1\n"
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()) as log:
            report(path, None, verify_startup=strict, verify_zoom=strict)
        return log.getvalue()

    def test_callback_order_and_overlap(self):
        log = self.analyze(phase("scroll"))
        for value in ("first_show_ms=32.000", "move_to_show_ms=23.900", "first_gap_ms=16.000",
                      "show_to_next_commit_ms=-7.000", "gpu_end_to_show_ms=21.000"):
            self.assertIn(value, log)

    def test_zoom_intervals_in_presentation_order(self):
        zoom = phase("zoom").replace("FRAME 5 0", "FRAME 5 1").replace(
            "STOP zoom", """FRAME 6 0 100 100 25
GPU 6 1.040 1.044 1.045 1.046 1.047 1.049 1.050
SHOW 6 1.073 1.074 1.075
STOP zoom""").replace("END zoom 1.2 5", "END zoom 1.2 6")
        log = self.analyze(phase("scroll"), zoom=zoom)
        self.assertIn("zoom initial ids=4,5 previews=0,1 offset_ms=32.000 gap_ms=16.000", log)
        slow = next(line for line in log.splitlines() if "zoom slow" in line)
        for value in ("ids=5,6 previews=1,0", "gap_ms=25.000", "commit_gap_ms=21.000",
                      "show_to_next_commit_ms=-2.000", "execution_ms=2.000", "gpu_end_to_show_ms=24.000"):
            self.assertIn(value, slow)

    def test_reject_skipped_or_partial_zoom(self):
        for old, new in (("SHOW 4 1.032", "SHOW 4 0"), ("SHOW 4 1.032", "SHOW 4 1.055"),
                         ("FRAME 5 0 100", "FRAME 5 0 50")):
            with self.subTest(new=new), self.assertRaisesRegex(ValueError, "zoom"):
                self.analyze(phase("scroll"), zoom=phase("zoom").replace(old, new))

    def test_missing_evidence(self):
        for line in ("OFFSET 1.0081", "SCHEDULED 4", "SCHEDULED 5"):
            with self.subTest(line=line), self.assertRaises(ValueError):
                self.analyze("".join(x for x in phase("scroll").splitlines(True) if not x.startswith(line)))
        with self.assertRaises(ValueError):
            self.analyze(phase("scroll").replace("SHOW 4 1.032", "SHOW 4 0"))

    def test_second_frame_finishes_after_presentation(self):
        with self.assertRaisesRegex(ValueError, "invalid startup timing for submission 5"):
            self.analyze(phase("scroll").replace("1.027 1.028", "1.049 1.050"))

    def test_legacy_trace(self):
        old = "".join(x for x in phase("scroll").splitlines(True) if not x.startswith(("OFFSET", "SCHEDULED")))
        self.assertIn("first_show_ms=32.000", self.analyze(old, strict=False))


if __name__ == "__main__":
    unittest.main()
