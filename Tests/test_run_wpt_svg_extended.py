"""Offline controls for the separate WPT extension report."""
import json
from collections import Counter
from pathlib import Path
import runpy
import unittest

try:
    import numpy as np
except ImportError:
    raise unittest.SkipTest("NumPy required for pixel controls")

suite = runpy.run_path(str(Path(__file__).with_name("run-wpt-svg-extended.py")))
verify = suite["verify"]


class ExtendedTests(unittest.TestCase):
    def test_html_border_integral(self):
        for index, area in enumerate((2500, 54**2 - 46**2, 2500 - (4 - np.pi)*64, 800 - (4 - np.pi)*64), 1):
            image = suite["rectangle"](index)
            self.assertAlmostEqual(image[:, :, 3].sum() / 255, area, delta=.1)
            np.testing.assert_array_equal(image[:, :, 2], image[:, :, 3])
            self.assertFalse(image[:, :, :2].any())
            self.assertEqual(image[35, 35, 3], 255 if index % 2 else 0)

    def test_blank_and_equal_but_wrong(self):
        a = np.zeros((150, 300, 4), np.uint8)
        self.assertTrue(verify("blank", a, a)[0])
        for kind in ("template", "origin", "viewport", "font-face"):
            self.assertFalse(verify(kind, a, a)[0])
        a[:15, :30] = (0, 128, 0, 255)
        self.assertTrue(verify("viewport", a, a)[0])
        a[0, 0, 3] -= 1
        self.assertFalse(verify("viewport", a, a)[0])

    def test_language_requires_distinct_ink(self):
        b = np.zeros((320, 10, 4), np.uint8)
        b[20::100, 0, 3] = 255
        a = b.copy()
        a[120, 1, 3] = 255
        self.assertFalse(verify("mismatch", a, b)[0])
        a[220, 2, 3] = 255
        self.assertTrue(verify("mismatch", a, b)[0])
        b[220, 0, 3] = 0
        self.assertFalse(verify("mismatch", a, b)[0])

    def test_inventory(self):
        report = json.loads(suite["BASELINE"].read_text())
        self.assertEqual(report["digest"], suite["wpt"]["DIGEST"])
        self.assertEqual(Counter(case["kind"] for case in report["cases"].values()),
                         {"font-face": 12, "blank": 3, "rect": 4, "origin": 1,
                          "viewport": 1, "template": 4, "mismatch": 2})
