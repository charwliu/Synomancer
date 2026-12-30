"""Offline tests for selection and the Metal baseline gate."""
import json
from pathlib import Path
import runpy
import tempfile
import unittest

try:
    import numpy as np
except ImportError:
    np = None


def svg(body="", width="100%"):
    return (f'<svg xmlns="http://www.w3.org/2000/svg" xmlns:h="http://www.w3.org/1999/xhtml" '
            f'width="{width}">{body}</svg>').encode()


LINK = '<h:link rel="match" href="ref.svg"/>'


@unittest.skipIf(np is None, "WPT diagnostics require NumPy")
class WPTTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.runner = runpy.run_path(str(Path(__file__).with_name("run-wpt-svg.py")))

    def test_local_static_pair_and_digest(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / "test.svg").write_bytes(svg(LINK + '<use href="#local"/>'))
            ref = folder / "ref.svg"
            ref.write_bytes(svg())
            digest, pairs, excluded, docs = self.runner["select"](folder)
            self.assertEqual(pairs, {"test.svg": "ref.svg"})
            self.assertEqual(docs["test.svg"][1], (800, 600))
            self.assertFalse(excluded)
            ref.write_bytes(svg("<rect/>"))
            self.assertNotEqual(digest, self.runner["select"](folder)[0])

    def test_excludes_context_dependencies_on_either_side(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            for body in ('<script/>', '<rect onload="x"/>', '<set/>', '<text>A</text>',
                         '<image href="other.svg"/>', '<rect fill="url(file.svg#a)"/>',
                         '<foreignObject/>', '<style>@import "test.css";</style>'):
                for side in ("test", "ref"):
                    with self.subTest(body=body, side=side):
                        (folder / "test.svg").write_bytes(svg(LINK + (body if side == "test" else "")))
                        (folder / "ref.svg").write_bytes(svg(body if side == "ref" else ""))
                        self.assertFalse(self.runner["select"](folder)[1])

    def test_ambiguous_references_and_viewports(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / "ref.svg").write_bytes(svg())
            for link, width in ((LINK.replace("h:link", "link"), "100%"),
                                (LINK * 2, "100%"), (LINK.replace("match", "mismatch"), "100%"),
                                (LINK.replace("ref.svg", "../ref.svg"), "100%"),
                                (LINK, "300px"), (LINK, "4096"), (LINK, "50%")):
                (folder / "test.svg").write_bytes(svg(link, width))
                self.assertFalse(self.runner["select"](folder)[1])

    def test_strict_thresholds_and_alpha(self):
        actual = np.zeros((1, 2, 4), np.uint8)
        actual[:, :, 3] = [32, 33]
        self.assertEqual(self.runner["measure"](actual, np.zeros_like(actual)),
                         dict(absolute=65, alpha=65, peak=33, different=2, outliers=1))
        within = self.runner["within_limits"]
        self.assertFalse(within(dict(absolute=2400, outliers=0), 200))
        self.assertFalse(within(dict(absolute=400, outliers=11), 200))
        self.assertTrue(within(dict(absolute=2399, outliers=10), 200))

    def test_reference_failure_and_missing_readback(self):
        with tempfile.TemporaryDirectory() as tmp:
            stem = Path(tmp) / "0"
            jobs = {"a": (stem, (1, 1)), "b": (stem.with_name("1"), (1, 1))}
            stem.with_suffix(".rgba").write_bytes(bytes(4))
            with self.assertRaises(FileNotFoundError):
                self.runner["compare"]({"a": "b"}, jobs)
            (stem.parent / "1.error").write_text("scene\ninvalidGeometry")
            row = self.runner["compare"]({"a": "b"}, jobs)["a"]
            self.assertEqual(row, dict(status="error", errors={"reference": "scene"}))

    def test_known_differences_are_not_exempt(self):
        regressions = self.runner["regressions"]
        row = dict(status="difference", absolute=50, outliers=1, different=1, peak=50, alpha=0)
        for field in ("absolute", "outliers", "alpha", "different", "peak"):
            self.assertEqual(regressions({"x": row}, {"x": dict(row, **{field: row[field] + 1})}), ["x"])
        error = dict(status="error", errors={"test": "parse"})
        self.assertEqual(regressions({"x": row}, {"x": error}), ["x"])
        self.assertEqual(regressions({"x": error}, {"x": row}), [])
        with self.assertRaises(ValueError):
            regressions({"x": row}, {})

    def test_baseline_consistency(self):
        report = json.loads(self.runner["BASELINE"].read_text())
        self.assertEqual(report["revision"], self.runner["REVISION"])
        self.assertEqual(report["digest"], self.runner["DIGEST"])
        self.assertEqual(len(report["cases"]), 197)
        for name, row in report["cases"].items():
            if row.get("different") != 0:
                self.assertNotEqual(self.runner["diagnosis"](name), "unclassified", name)
