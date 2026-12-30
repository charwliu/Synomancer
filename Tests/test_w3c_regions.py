"""Synthetic checks for the W3C spatial report, independent of test fonts."""
import json
from pathlib import Path
import runpy
import tempfile
import unittest

try:
    import numpy as np
    from PIL import Image
except ImportError:
    np = None


@unittest.skipIf(np is None, "Region diagnostics require NumPy and Pillow")
class RegionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tools = runpy.run_path(str(Path(__file__).with_name("diagnose-w3c-regions.py")))

    def test_layout(self):
        self.assertEqual(len(self.tools["LAYOUT"]), 9)
        for case in self.tools["LAYOUT"]:
            ids = self.tools["partition"](case)
            self.assertEqual(ids.shape, (360, 480))
            self.assertTrue(np.all(ids[:, 0] == 4))
            self.assertEqual(ids[330, 100], 3)
            self.assertIn(case, self.tools["PROBES"])
        for case, x, y in (("text-path-01-b", 235, 220),
                           ("masking-path-04-b", 130, 202),
                           ("text-spacing-01-b", 200, 100)):
            self.assertEqual(self.tools["partition"](case)[y, x], 1)

    def test_additive_contributions_and_strict_cutoff(self):
        image = np.zeros((360, 480, 4), np.uint8)
        for y, x, alpha in [(0, 1, 32), (328, 60, 33), (120, 35, 50),
                            (35, 75, 100), (305, 230, 1)]:
            image[y, x, 3] = alpha
        row = self.tools["measure"]("filters-turb-01-f", image, np.zeros_like(image))
        self.assertEqual(row["page"]["outlierCount"], 3)
        self.assertEqual(row["page"]["sumAbs"], 216)
        self.assertEqual(row["regions"]["frame"]["outlierCount"], 0)
        self.assertEqual(row["regions"]["revision"]["alphaSum"], 33)
        self.assertEqual(row["regions"]["labels"]["alphaSum"], 50)
        self.assertEqual(row["regions"]["subject"]["outliers"], 1 / 45000)
        self.assertEqual(row["withoutFrameRevisionAndLabels"]["outlierCount"], 1)
        self.assertAlmostEqual(sum(s["pageMeanContribution"] for s in row["regions"].values()),
                               row["page"]["mean"])

    def test_white_matte_does_not_replace_raw_differences(self):
        white = np.full((360, 480, 4), 255, np.uint8)
        row = self.tools["measure"]("masking-path-04-b", white, np.zeros_like(white))
        self.assertEqual(row["page"]["mean"], 255)
        self.assertEqual(row["stage417Subject"]["pixels"], 53300)
        self.assertEqual(row["stage417Subject"]["meanOnWhite"], 0)
        self.assertEqual(row["regions"]["labels"]["pixels"], 0)

    def test_mismatched_page_record_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            run = Path(tmp)
            (run / "pixels").mkdir()
            name = next(iter(self.tools["LAYOUT"])) + ".svg"
            for kind in ("metal", "reference"):
                (run / "pixels" / f"{name}.{kind}.rgba").write_bytes(bytes(480 * 360 * 4))
            for field in ("mean", "outliers", "alphaMean", "meanOnWhite", "outliersOnWhite"):
                with self.subTest(field=field):
                    record = dict(name=name, backend="metal", mean=0, outliers=0)
                    record[field] = 1
                    (run / "results.json").write_text(json.dumps([record]))
                    with self.assertRaisesRegex(ValueError, f"full-page {field}"):
                        self.tools["diagnose"](run)
