"""Verify resvg font arguments and pixel acceptance rules without rendering."""
from pathlib import Path
import runpy
import unicodedata
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


class ResvgFontArgumentTests(unittest.TestCase):
    def assert_font_error(self, path, message):
        runner = Path(__file__).with_name("run-resvg.py")
        result = subprocess.run(
            [sys.executable, str(runner), "--font", str(path)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("--font", result.stderr)
        self.assertIn(str(path), result.stderr)
        self.assertIn(message, result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    def test_missing_and_dangling_font_paths(self):
        with tempfile.TemporaryDirectory() as directory:
            missing = Path(directory) / "missing.otf"
            self.assert_font_error(missing, "cannot resolve")
            link = Path(directory) / "dangling.ttc"
            link.symlink_to(missing)
            self.assert_font_error(link, "cannot resolve")

    def test_directory_and_unsupported_extension(self):
        with tempfile.TemporaryDirectory() as directory:
            fonts = Path(directory) / "directory.ttc"
            fonts.mkdir()
            unsupported = Path(directory) / "font.woff2"
            unsupported.touch()
            for path in (fonts, unsupported):
                self.assert_font_error(path, "requires a local TTF, OTF, TTC or OTC file")


class ResvgAcceptanceTests(unittest.TestCase):
    rules = runpy.run_path(str(Path(__file__).with_name("run-resvg.py")))

    def test_known_limits_cover_both_backends_and_require_controls(self):
        limits = self.rules["KNOWN_LIMITS"]
        controls = self.rules["EXPLICIT_CONTROLS"]
        self.assertEqual(len(controls), 44)
        self.assertEqual(len(limits), 94)
        self.assertTrue(controls <= limits.keys())
        self.assertTrue(controls <= self.rules["REDRAW_CASES"].keys())
        self.assertTrue(limits.keys() <= self.rules["equivalent_cases"]("harfbuzz", "suite-default"))
        for name, values in limits.items():
            self.assertEqual(set(values), {"metal", "system"})
            for backend, (mean, fraction) in values.items():
                self.assertEqual(self.rules["expected_pixel_status"](
                    name, backend, "harfbuzz", "suite-default"), "difference")
                self.assertTrue(0 <= mean <= 255 and 0 <= fraction <= 1)

    def test_known_regressions_are_rejected_independently(self):
        check = self.rules["check_known_limits"]
        for name, limits in self.rules["KNOWN_LIMITS"].items():
            for api, (mean, fraction) in limits.items():
                row = dict(name=name, backend=api, expectedStatus="difference", status="difference",
                           acceptance="knownDifference", mean=mean, outliers=fraction)
                check([row], "suite-default")
                self.assertEqual(row["acceptance"], "knownDifference")
                for change in (dict(mean=mean + 1e-9), dict(outliers=fraction + 1e-9),
                               dict(mean=None), dict(outliers=float("nan")), dict(name="unregistered")):
                    worse = dict(row, **change)
                    check([worse], "suite-default")
                    self.assertEqual(worse["acceptance"], "unexpected")
                    self.assertTrue(worse["metricRegression"])
                    self.assertEqual(worse["status"], "difference")

    def test_explicit_controls_cannot_be_skipped(self):
        cases = self.rules["EXPLICIT_CONTROLS"]
        for survey in (False, True):
            rows = [dict(name=name, backend="metal", status="difference") for name in cases]
            totals = self.rules["annotate_acceptance"](rows, cases, "harfbuzz", "suite-default", survey)
            self.assertEqual(totals, {"unexpected": len(cases)})

    def test_font_profiles_use_the_exact_external_font_pair(self):
        profile = self.rules["font_profile"]
        pingfang = Path("/fonts/PingFang.ttc")
        hiragino = Path(unicodedata.normalize("NFD", "/fonts/ヒラギノ角ゴシック W3.ttc"))
        self.assertEqual(profile([]), "suite-default")
        self.assertEqual(profile([hiragino, pingfang]), "apple-cjk")
        self.assertEqual(profile([pingfang]), "custom")
        self.assertEqual(profile([hiragino, pingfang, Path("other.otf")]), "custom")

    def test_expected_status_by_backend_and_fonts(self):
        expected = self.rules["expected_pixel_status"]
        text_backend = "harfbuzz"
        for backend in ("system", "metal"):
            with self.subTest(text_backend=text_backend, backend=backend):
                self.assertEqual(expected(self.rules["COLOR_DODGE"], backend, text_backend, "suite-default"),
                                 "match")
                self.assertEqual(expected(self.rules["EMOJIS"], backend, text_backend, "suite-default"),
                                 "match")
                self.assertEqual(expected(self.rules["JAPANESE_FALLBACK"], backend, text_backend, "suite-default"),
                                 "difference")
                for profile in ("apple-cjk", "custom"):
                    self.assertEqual(expected(self.rules["JAPANESE_FALLBACK"], backend, text_backend, profile),
                                     "match")

    def test_known_difference_keeps_raw_status_and_rejects_errors(self):
        annotate = self.rules["annotate_acceptance"]
        case = self.rules["ICC_FALLBACK"]
        for status, verdict in (("difference", "knownDifference"), ("match", "unexpected"), ("draw", "unexpected")):
            with self.subTest(status=status):
                rows = [{"name": case, "backend": "system", "status": status, "equivalentPixels": True}]
                totals = annotate(rows, {case}, "harfbuzz", "suite-default", False)
                self.assertEqual(totals, {verdict: 1})
                self.assertEqual(rows[0]["status"], status)
                self.assertEqual(rows[0]["expectedStatus"], "difference")
                self.assertEqual(rows[0]["acceptance"], verdict)

    def test_miscellaneous_svg_cases_require_independent_controls(self):
        annotate = self.rules["annotate_acceptance"]
        for equivalent in (True, False):
            for backend in ("metal", "system"):
                rows = [
                    {"name": self.rules[key], "backend": backend, "equivalentPixels": equivalent,
                     "status": status, "meanOnWhite": 0, "outliersOnWhite": 0}
                    for key, status in (("COLOR_DODGE", "match"), ("EXTERNAL_USE", "difference"),
                                        ("ICC_FALLBACK", "difference"), ("BACKGROUND_INHERIT", "difference"))
                ]
                self.assertEqual(annotate(rows, {row["name"] for row in rows}, "harfbuzz", "suite-default", False),
                                 {"match": 1, "knownDifference": 3} if equivalent else {"unexpected": 4})

    def test_survey_classifies_named_cases_and_leaves_other_cases_unclassified(self):
        annotate = self.rules["annotate_acceptance"]
        case = self.rules["JAPANESE_FALLBACK"]
        rows = [{"name": case, "backend": "metal", "status": "match", "equivalentPixels": True},
                {"name": "untracked.svg", "backend": "metal", "status": "difference"}]
        totals = annotate(rows, {case, "untracked.svg"}, "harfbuzz", "apple-cjk", True)
        self.assertEqual(totals, {"match": 1, "unclassified": 1})
        self.assertEqual(rows[0]["expectedStatus"], "match")
        self.assertNotIn("expectedStatus", rows[1])

    def test_coincident_radial_requires_frame_equivalence(self):
        annotate = self.rules["annotate_acceptance"]
        case = self.rules["COINCIDENT_RADIAL"]
        for equivalent, verdict in ((True, "knownDifference"), (False, "unexpected")):
            rows = [{"name": case, "backend": "metal", "status": "difference", "equivalentPixels": equivalent}]
            self.assertEqual(annotate(rows, {case}, "harfbuzz", "suite-default", True), {verdict: 1})
            self.assertEqual(rows[0]["referenceKind"], "resvg-redraw")

    def test_redraw_scope_excludes_font_and_offline_resource_cases(self):
        cases = self.rules["REDRAW_CASES"]
        self.assertEqual(len(cases), 171)
        self.assertEqual(sum("difference" in case for case in cases.values()), 90)
        for name in (self.rules["JAPANESE_FALLBACK"], self.rules["FONT_SHORTHAND"],
                     "structure/image/url-to-png.svg", "structure/image/url-to-svg.svg"):
            self.assertNotIn(name, cases)

    def test_redraw_skips_legacy_matte_check_but_keeps_alpha_probes(self):
        annotate = self.rules["annotate_acceptance"]
        case = "text/textPath/link-to-rect.svg"
        self.assertIn(case, self.rules["REDRAW_CASES"])
        for alpha, verdict in (([0, 255], "match"), ([0, 128], "unexpected")):
            rows = [{"name": case, "backend": "system", "status": "match", "equivalentPixels": True,
                     "filterAlphaSamples": alpha, "referenceAlphaSamples": [0, 255]}]
            self.assertEqual(annotate(rows, {case}, "harfbuzz", "suite-default", False), {verdict: 1})
            self.assertEqual(rows[0]["referenceKind"], "resvg-redraw")

    def test_redraw_fails_on_unpinned_renderer(self):
        render = self.rules["redraw_references"]
        case = self.rules["COINCIDENT_RADIAL"]
        with patch("subprocess.check_output", return_value="0.50.0\n"):
            with self.assertRaisesRegex(SystemExit, "Expected resvg 0.51.0"):
                render(Path("/unused/resvg"), [case], Path("/unused/redraw"))

    def test_redraw_does_not_fall_back_to_fixed_image(self):
        render = self.rules["redraw_references"]
        case = self.rules["COINCIDENT_RADIAL"]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            fixed = (root / "tests" / case).with_suffix(".png")
            fixed.parent.mkdir(parents=True)
            fixed.write_bytes(b"fixed reference")
            with (patch.dict(render.__globals__, SUITE=root),
                  patch("subprocess.check_output", return_value="0.51.0\n"),
                  patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0, "", ""))):
                with self.assertRaisesRegex(SystemExit, "could not redraw"):
                    render(Path("/unused/resvg"), [case], root / "redraw")
            self.assertEqual(fixed.read_bytes(), b"fixed reference")

    def test_empty_and_missing_filters_have_distinct_reference_verdicts(self):
        annotate = self.rules["annotate_acceptance"]
        empty = self.rules["EMPTY_FILTER"]
        missing = "filters/filter/invalid-FuncIRI.svg"
        for equivalent in (True, False):
            rows = [
                {"name": empty, "backend": "metal", "status": "match", "equivalentPixels": equivalent},
                {"name": missing, "backend": "metal", "status": "difference", "equivalentPixels": equivalent},
            ]
            self.assertEqual(annotate(rows, {empty, missing}, "harfbuzz", "suite-default", False),
                             {"match": 1, "knownDifference": 1} if equivalent else {"unexpected": 2})

    def test_geometry_reference_differences_require_explicit_controls(self):
        annotate = self.rules["annotate_acceptance"]
        cases = self.rules["GEOMETRY_REFERENCE_DIFFERENCES"]
        font_cases = self.rules["FONT_METRIC_GEOMETRY_CASES"]
        self.assertFalse(font_cases & self.rules["equivalent_cases"]("harfbuzz", "custom"))
        for equivalent in (True, False):
            rows = [{"name": case, "backend": "system", "status": "difference", "equivalentPixels": equivalent}
                    for case in sorted(cases)]
            self.assertEqual(annotate(rows, cases, "harfbuzz", "suite-default", False),
                             {"knownDifference" if equivalent else "unexpected": len(cases)})

    def test_coordinate_cases_require_controls_even_when_fixed_reference_matches(self):
        annotate = self.rules["annotate_acceptance"]
        marker = self.rules["MARKER_PERCENTAGES"]
        tile = self.rules["TRANSFORMED_TILE"]
        for equivalent in (True, False):
            rows = [
                {"name": marker, "backend": "metal", "status": "match", "equivalentPixels": equivalent},
                {"name": tile, "backend": "metal", "status": "difference", "equivalentPixels": equivalent},
            ]
            self.assertEqual(annotate(rows, {marker, tile}, "harfbuzz", "suite-default", False),
                             {"match": 1, "knownDifference": 1} if equivalent else {"unexpected": 2})


if __name__ == "__main__":
    unittest.main()
