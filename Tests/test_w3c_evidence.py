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
