import json
from pathlib import Path
import runpy
import unittest


RUNNER = runpy.run_path(str(Path(__file__).with_name("run-w3c-svg.py")))


class W3CStaticTests(unittest.TestCase):
    def test_requested_fonts_are_available_named_files_only(self):
        from tempfile import TemporaryDirectory
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            supplemental = root / "Supplemental"
            supplemental.mkdir()
            select = RUNNER["requested_fonts"]
            self.assertEqual(select(root), [])
            for name in ["Impact.ttf", "Arial Bold.ttf", "Other.ttf", "Arial Narrow.ttf"]:
                (supplemental / name).touch()
            (root / "ArialHB.ttc").touch()
            self.assertEqual([p.name for p in select(root)], ["Arial Bold.ttf", "Impact.ttf", "ArialHB.ttc"])
    def test_font_review_covers_known_differences(self):
        folder = Path(__file__).parent
        notes = json.loads((folder / "w3c-svg11-font-review.json").read_text())
        baseline = json.loads((folder / "w3c-svg11-baseline.json").read_text())
        self.assertEqual(len(notes), 68)
        self.assertTrue(all(note.strip() for note in notes.values()))
        self.assertTrue(set(baseline["difference"]).issubset(notes))
        self.assertLessEqual(set(notes), set(baseline["match"]) | set(baseline["difference"]))

    def test_selection(self):
        exclude = RUNNER["exclude"]
        self.assertIsNone(exclude("shapes-rect-01-t.svg", b"<defs><font-face/></defs><!-- <set/> -->"))
        self.assertIsNone(exclude("linking-a-10-f.svg", b"<a/>"))
        self.assertEqual(exclude("linking-a-09-b.svg", b"<a/>"), "interaction")
        self.assertEqual(exclude("filters-light-04-f.svg", b"<svg:animate/>"), "animation")
        self.assertEqual(exclude("example.svg", b'<svg onload="init()"/>'), "script-dom")

    def test_inventory(self):
        baseline = json.loads(Path(__file__).with_name("w3c-svg11-baseline.json").read_text())
        names = [name for group in baseline.values() for name in group]
        self.assertEqual(len(names), 272)
        self.assertEqual(len(set(names)), len(names))
        self.assertEqual({status: len(group) for status, group in baseline.items()},
                         {"match": 204, "difference": 68})

    def test_status_gate(self):
        check = RUNNER["check_baseline"]
        baseline = {"match": ["a"], "difference": ["b"]}
        rows = [dict(name="a", backend="metal", status="difference"),
                dict(name="b", backend="metal", status="render")]
        self.assertEqual(len(check(["a", "b"], rows, baseline)), 2)
        self.assertFalse(check(["a", "b"], [dict(name="b", backend="metal", status="match")], baseline))
        with self.assertRaises(ValueError):
            check(["a"], rows, baseline)

    def test_matte_and_label_never_change_verdict(self):
        for alpha, label in [(200, "matte"), (8, "label-region")]:
            row = dict(name="paths-data-01-t.svg", status="difference", alphaMean=alpha,
                       mean=100, meanOnWhite=2, outlierShareNearText=0.99)
            self.assertEqual(RUNNER["classify"](row), label)
            self.assertEqual(row["status"], "difference")

    def test_new_failures_do_not_inherit_known_causes(self):
        image = dict(name="struct-image-05-b.svg", status="scene")
        self.assertEqual(RUNNER["classify"](image), "external-svg-doctype")
        for stage in ("parse", "scene"):
            self.assertEqual(RUNNER["classify"](dict(name="shapes-rect-01-t.svg", status=stage)), stage)
