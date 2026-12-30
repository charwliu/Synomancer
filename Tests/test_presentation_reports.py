"""Regression checks for the independent EPUB and PDF Release probes."""
import contextlib
import io
from pathlib import Path
import runpy
from tempfile import TemporaryDirectory
import unittest


epub = runpy.run_path(str(Path(__file__).with_name("epub-presentation-report.py")))
pdf = runpy.run_path(str(Path(__file__).with_name("pdf-memory-report.py")))


class PresentationReports(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / "mac-en-1"

    def test_reverse_turns_keep_their_own_page_costs(self):
        self.path.write_text(
            "FONTS 2 100\nLAYOUT FlowMoney 17 10\n"
            "FRAME 0 1 2 3 6 0\nFRAME 1 2 3 4 9 0\nFRAME 2 10 4 5 19 0\n"
            "FRAME 1 1 0 3 4 1\nFRAME 0 2 0 6 8 2\nPASS 1000 0\n"
        )
        result = epub["read"](self.path)
        self.assertEqual(result["forward_2_capture_ms"], 10)
        self.assertEqual(result["back_1_total_ms"], 4)
        self.assertEqual(result["back_0_present_ms"], 6)
        self.assertEqual(result["back_ms"], [4, 8])

    def test_original_and_patched_digests_must_differ(self):
        a, b = "ab" * 32, "cd" * 32
        row = f"BGRA_DIGEST SHA256 digest: {a} SHA256 digest: {b}\n"
        self.path.write_text(row)
        self.assertEqual(epub["artwork"](self.path), (a, b))
        self.path.write_text(row.replace(b, a))
        with self.assertRaises(ValueError):
            epub["artwork"](self.path)

    def test_memory_trace_accounts_for_every_frame(self):
        text = "BOOK 160 0 1280 1024 1024\n"
        for i, phase in enumerate(("scroll", "inertia", "zoom"), 1):
            text += (f"BEGIN {phase} 0 0\nFRAME {i} 0 1 1 25\n"
                     f"MEM {i} 4194304 3145728 1048576 1\nEND {phase} 1 {i} 1 4194304 0\n")
        text += "PASS 4194304\n"
        self.path.write_text(text)
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            pdf["report"](self.path)
        self.assertIn("zoom frames=1 peak_MiB=4.00 device_sample_max_MiB=3.00 frame_tiles_max_MiB=1.00",
                      output.getvalue())
        for invalid in (text.replace("MEM 1", "MEM 2"), text.replace("MEM 1", "OMITTED 1"),
                        text.replace("MEM 2 4194304", "MEM 2 123")):
            self.path.write_text(invalid)
            with self.assertRaises(ValueError), contextlib.redirect_stdout(io.StringIO()):
                pdf["report"](self.path)


if __name__ == "__main__":
    unittest.main()
