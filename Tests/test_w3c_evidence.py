import runpy
import unittest
from pathlib import Path


RUNNER = runpy.run_path(str(Path(__file__).with_name("run-w3c-svg.py")))


class W3CEvidenceTests(unittest.TestCase):
    def test_independent_probes_never_replace_png_verdict(self):
        cases = ["paths-data-19-f.svg", "filters-morph-01-f.svg", "unknown.svg"]
        rows = [dict(name=name, status="difference", backend="metal", mean=4, alphaMean=3,
                     meanOnWhite=2, outliers=0.1) for name in cases]
        evidence = RUNNER["difference_evidence"](rows)
        probes = {item["name"]: (bool(item["sceneProbe"]), bool(item["pixelProbe"])) for item in evidence}
        self.assertEqual(probes, dict(zip(cases, [(True, True), (False, True), (False, False)])))
        self.assertEqual(len(RUNNER["check_baseline"](cases, rows, {"match": cases})), 3)

    def test_pending_reviews_have_pixel_probes_without_png_exemptions(self):
        import json
        for group in ("graphics", "text"):
            notes = json.loads(Path(__file__).with_name(f"w3c-svg11-{group}-criteria.json").read_text())
            for name, note in notes.items():
                if note["verdict"] != "pending":
                    continue
                case = dict(name=name, status="difference", backend="metal", mean=4, alphaMean=3,
                            meanOnWhite=2, outliers=0.1)
                self.assertTrue(RUNNER["difference_evidence"]([case])[0]["pixelProbe"], name)
                accepted = RUNNER["acceptance_rows"]([case], ["W3C_LANGUAGE_LINES 7"], None, notes)
                self.assertEqual(accepted[0]["status"], "difference", name)

    def test_matte_precedes_text_and_missing_diagnostics_stay_unknown(self):
        row = dict(name="text-intro-03-b.svg", status="difference", mean=240, alphaMean=245,
                   meanOnWhite=10, outliers=0.95)
        evidence = RUNNER["difference_evidence"]([row, dict(name="a.svg", status="match")])
        self.assertEqual(len(evidence), 1)
        self.assertEqual(evidence[0]["lead"], "matte")
        self.assertIsNone(evidence[0]["outlierShareNearText"])

    def test_text_evidence_requires_each_text_case_once(self):
        cases = ["text-align-02-b.svg", "paths-data-19-f.svg"]
        line = 'W3C_TEXT {"text-align-02-b.svg":[{"glyph":78,"dx":21.72,"y":140}]}'
        records = RUNNER["text_evidence"](["prefix " + line], cases)
        self.assertEqual(records[cases[0]][0]["dx"], 21.72)
        for lines in ([], [line, line], [line.replace("align", "another")]):
            with self.assertRaises(ValueError):
                RUNNER["text_evidence"](lines, cases)

    def test_reviewed_text_requires_unchanged_output_and_official_criteria(self):
        import hashlib
        import json
        from tempfile import TemporaryDirectory
        from unittest.mock import patch

        name = "text-example.svg"
        note = dict(category="font", review="Visible", verdict="pass", reviewedCriteria="Visible",
                    reviewedRGBA=[hashlib.sha256(b"rgba").hexdigest()])
        rows = [dict(name=name, status="difference")]
        with TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / "w3c-svg11-text-criteria.json").write_text(json.dumps({name: note}))
            trace = folder / "font-trace"
            trace.mkdir()
            (trace / (name + ".json")).write_text('[{"names":["Example"]}]')
            pixels = trace / (name + ".rgba")
            pixels.write_bytes(b"rgba")
            source = folder / "fixtures/svg" / name
            source.parent.mkdir(parents=True)
            source.write_text('<svg xmlns:d="http://www.w3.org/2000/02/svg/testsuite/description/">'
                              '<d:passCriteria><p>Visible</p></d:passCriteria></svg>')
            review = RUNNER["review_text"]
            with patch.dict(review.__globals__, __file__=str(folder / "runner.py")):
                def accept():
                    return RUNNER["acceptance_rows"](rows, ["W3C_LANGUAGE_LINES 7"], folder,
                                                     review(folder, rows))[0]
                self.assertEqual(accept()["status"], "pass")
                self.assertEqual(rows[0]["status"], "difference")
                original = source.read_text()
                source.write_text(original.replace("Visible", "Visible and identical"))
                self.assertEqual(accept()["status"], "difference")
                self.assertIsNone(review(folder, rows)[name]["review"])
                source.write_text(original)
                pixels.write_bytes(b"rgbA")
                self.assertEqual(accept()["status"], "difference")
                pixels.write_bytes(b"rgba")
                source.write_text("<svg/>")
                with self.assertRaises(ValueError):
                    accept()

    def test_text_review_scope(self):
        import json
        notes = json.loads(Path(__file__).with_name("w3c-svg11-text-criteria.json").read_text())
        self.assertEqual(len(notes), 19)
        self.assertEqual({name for name, item in notes.items() if item["verdict"] != "pass"},
                         {"text-path-01-b.svg", "text-spacing-01-b.svg"})
        self.assertEqual(notes["text-intro-03-b.svg"]["verdict"], "pass")
        self.assertNotIn("text-intro-03-b.svg", RUNNER["REQUESTED_MATCHES"])
        for item in notes.values():
            self.assertTrue(item["reviewedRGBA"])
            for digest in item["reviewedRGBA"]:
                self.assertRegex(digest, "^[a-f0-9]{64}$")

    def test_graphics_review_inventory(self):
        import json
        from collections import Counter
        notes = json.loads(Path(__file__).with_name("w3c-svg11-graphics-criteria.json").read_text())
        self.assertEqual(Counter(note["verdict"] for note in notes.values()),
                         {"match": 4, "pass": 28, "pending": 7})
        name = "painting-render-02-b.svg"
        baseline = json.loads(Path(__file__).with_name("w3c-svg11-baseline.json").read_text())
        self.assertIn(name, baseline["match"])
        self.assertEqual(notes[name]["verdict"], "match")
        self.assertIn(Path(name).stem, RUNNER["PIXEL_PROBES"])
        for index in (13, 14, 15):
            name = f"struct-image-{index}-f.svg"
            self.assertEqual(notes[name]["verdict"], "pass")
            self.assertNotIn(name, RUNNER["REQUESTED_MATCHES"])
        self.assertEqual(notes["filters-displace-01-f.svg"]["verdict"], "pass")
        self.assertNotIn("filters-displace-01-f.svg", RUNNER["REQUESTED_MATCHES"])
        self.assertEqual(notes["painting-render-01-b.svg"]["verdict"], "pass")
        self.assertNotIn("painting-render-01-b.svg", RUNNER["REQUESTED_MATCHES"])
        self.assertEqual(notes["pservers-grad-11-b.svg"]["verdict"], "pass")
        self.assertNotIn("pservers-grad-11-b.svg", RUNNER["REQUESTED_MATCHES"])
        self.assertEqual(notes["pservers-grad-08-b.svg"]["verdict"], "pass")
        self.assertNotIn("pservers-grad-08-b.svg", RUNNER["REQUESTED_MATCHES"])
        self.assertEqual(notes["masking-path-07-b.svg"]["verdict"], "pass")
        self.assertNotIn("masking-path-07-b.svg", RUNNER["REQUESTED_MATCHES"])
        self.assertEqual(notes["paths-data-19-f.svg"]["verdict"], "pass")
        self.assertNotIn("paths-data-19-f.svg", RUNNER["REQUESTED_MATCHES"])
        self.assertEqual(notes["filters-comptran-01-b.svg"]["verdict"], "match")
        self.assertIn("filters-comptran-01-b.svg", RUNNER["REQUESTED_MATCHES"])
        self.assertEqual(notes["painting-marker-03-f.svg"]["verdict"], "pass")
        self.assertEqual(notes["coords-viewattr-03-b.svg"]["verdict"], "pass")
        self.assertIn("filters-overview-01-b.svg", RUNNER["REQUESTED_MATCHES"])
        self.assertEqual(notes["pservers-grad-21-b.svg"]["verdict"], "match")
        self.assertIn("pservers-grad-21-b.svg", RUNNER["REQUESTED_MATCHES"])
        for name, note in notes.items():
            self.assertFalse(name.startswith("text-"))
            self.assertTrue(note["review"].strip())
            self.assertTrue(note["reviewedRGBA"])
            for digest in note["reviewedRGBA"]:
                self.assertRegex(digest, "^[a-f0-9]{64}$")

    def test_graphics_review_keeps_png_status(self):
        names = ["reviewed.svg", "pending.svg", "changed.svg", "match.svg"]
        rows = [dict(name=name, status="difference") for name in names]
        rows[-1]["status"] = "match"
        reviews = dict(zip(names, [dict(verdict=v) for v in ("pass", "pending", "changed", "match")]))
        accepted = RUNNER["acceptance_rows"](rows, ["W3C_LANGUAGE_LINES 7"], None, reviews)
        self.assertEqual([a["status"] for a in accepted], ["pass", "difference", "difference", "match"])
        self.assertEqual(accepted[0]["pngStatus"], "difference")
        self.assertEqual(rows[0]["status"], "difference")
