"""Synthetic startup timelines for pdf-motion-report.py."""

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
    def analyze(self, scroll, strict=True):
        path = Mock(name="motion")
        path.read_text.return_value = scroll + phase("inertia") + phase("zoom") + "PASS 1\n"
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()) as log:
            report(path, None, verify_startup=strict)
        return log.getvalue()

    def test_callback_order_and_overlap(self):
        log = self.analyze(phase("scroll"))
        for value in ("first_show_ms=32.000", "move_to_show_ms=23.900", "first_gap_ms=16.000",
                      "show_to_next_commit_ms=-7.000", "gpu_end_to_show_ms=21.000"):
            self.assertIn(value, log)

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
