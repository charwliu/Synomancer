"""Check timing correlation without a Mac, a display or a copy of the book."""
import runpy
import tempfile
import unittest
from pathlib import Path

intervals = runpy.run_path(str(Path(__file__).with_name("screen-marks.py")))["intervals"]
CLICK = "EVENT 3 1\nEVENT 1 1.5\nEVENT 2 1.55\n"
CHANGE = CLICK + "PUBLISHED blue 1.59\n"
FRAMES = "FRAME green 0.9\nFRAME blue 1.60\n"


class ScreenMarksTests(unittest.TestCase):
    def measure(self, events, frames, phases=None):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            (folder / "events.log").write_text(events)
            (folder / "frames.log").write_text(frames)
            return list(intervals(folder, phases))

    def test_phase_markers_belong_to_one_click(self):
        events = ("PHASE render 0.8\n" + CLICK + "PHASE action 1.56\nPHASE dismiss 1.57\n"
                  "PHASE dismiss 1.58\nPUBLISHED blue 1.59\nPHASE render 1.65\n"
                  "EVENT 3 2\nEVENT 1 2.5\nEVENT 2 2.55\nPHASE render 2.56\nPUBLISHED pink 2.59\n")
        phases = []
        self.measure(events, FRAMES + "FRAME pink 2.60\n", phases)
        self.assertEqual(phases, [
            {"up": 1.55, "action": 1.56, "dismiss": 1.57, "published": 1.59},
            {"up": 2.55, "render": 2.56, "published": 2.59},
        ])

    def test_first_visible_frame(self):
        [(name, publication, visible, total)] = self.measure("PUBLISHED yellow 0.1\n" + CHANGE, FRAMES + "FRAME blue 1.9\n")
        self.assertEqual(name, "blue")
        self.assertAlmostEqual(publication, 40)
        self.assertAlmostEqual(visible, 50)
        self.assertAlmostEqual(total, 100)

    def test_reject_blank_flash_and_stale_repaint(self):
        for frames in [
            FRAMES.replace("FRAME blue", "FRAME none 1.56\nFRAME blue"),
            FRAMES + "FRAME green 1.63\nFRAME blue 1.65\n",
            FRAMES + "FRAME none 1.64\n",
            FRAMES + "FRAME pink 3.8\n",
        ]:
            with self.subTest(frames=frames), self.assertRaisesRegex(ValueError, "Unstable highlight"):
                self.measure(CHANGE, frames)

    def test_next_click_starts_a_new_observation(self):
        events = CHANGE + "EVENT 3 2\nEVENT 1 2.5\nEVENT 2 2.55\nPUBLISHED pink 2.59\n"
        rows = self.measure(events, FRAMES + "FRAME pink 2.60\n")
        self.assertEqual([row[0] for row in rows], ["blue", "pink"])

    def test_incomplete_or_unrelated_changes_fail(self):
        for events, frames in [
            (CLICK, FRAMES),
            (CHANGE + CLICK, FRAMES),
            (CHANGE, FRAMES.replace("green", "blue")),
            (CHANGE, FRAMES.replace("1.60", "3.56")),
            (CHANGE, FRAMES.replace("1.60", "1.58")),
            (CHANGE + "EVENT 3 1.595\n", FRAMES),
        ]:
            with self.subTest(events=events, frames=frames), self.assertRaises(ValueError):
                self.measure(events, frames)


if __name__ == "__main__":
    unittest.main()
