"""Offline tests for selection and the Metal baseline gate."""
import base64
import hashlib
import json
from pathlib import Path
import runpy
import tempfile
import unittest
from urllib.parse import quote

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

    def test_bitmap_geometry_and_asset_integrity(self):
        verify = self.runner["verify_geometry"]
        sizing = "styling/image-sizing-min-content.tentative.svg"
        image = np.zeros((600, 800, 4), dtype=np.uint8)
        image[:256, :256] = (0, 255, 0, 255)
        verify(sizing, image)
        for y, x, c in ((255, 255, 1), (256, 0, 3)):
            wrong = image.copy()
            wrong[y, x, c] ^= 1
            with self.assertRaises(ValueError):
                verify(sizing, wrong)
        with self.assertRaises(ValueError):
            verify("embedded/image-large-bitmap.svg", np.full((512, 512, 4), 255, dtype=np.uint8))
        with tempfile.TemporaryDirectory() as tmp:
            name = self.runner["GREEN"]
            (Path(tmp) / name).write_bytes(b"changed")
            with self.assertRaises(ValueError):
                self.runner["pinned_assets"](Path(tmp), "images", {name: self.runner["GREEN_DIGEST"]})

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
                                (LINK, "0"), (LINK, "4096"), (LINK, "50%")):
                (folder / "test.svg").write_bytes(svg(link, width))
                self.assertFalse(self.runner["select"](folder)[1])

    def test_different_viewports_keep_native_extents_and_pin_both_sizes(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / "test.svg").write_bytes(svg(LINK, "300px"))
            (folder / "ref.svg").write_bytes(svg())
            _, pairs, _, docs = self.runner["select"](folder)
            self.assertEqual(pairs, {"test.svg": "ref.svg"})
            jobs = {name: (folder / name, doc[1]) for name, doc in docs.items()}
            digest = self.runner["selection_digest"]
            before = digest(pairs, jobs)
            jobs["ref.svg"] = (folder / "ref.svg", (799, 600))
            self.assertNotEqual(before, digest(pairs, jobs))

        compare = self.runner["compare_images"]
        a, b = np.zeros((3, 40, 4), np.uint8), np.zeros((30, 4, 4), np.uint8)
        a[2, 3] = b[2, 3] = [0, 128, 0, 255]
        self.assertTrue(compare(a, b)[0])
        a[2, 39, 3] = 1
        b[29, 3, 3] = 1
        for left, right in ((a, b), (b, a)):
            ok, row = compare(left, right)
            self.assertFalse(ok)
            self.assertEqual(row, dict(absolute=2, alpha=2, outliers=0, different=2, peak=1))

    def test_new_geometry_rejects_matching_blank_and_overdraw(self):
        verify = self.runner["verify_geometry"]
        a = np.zeros((140, 340, 4), np.uint8)
        for name in ("struct/reftests/use-svg-inline-css.svg", "geometry/reftests/ellipse-005.svg"):
            with self.assertRaises(ValueError):
                verify(name, a)
        a[:100, :100] = [0, 128, 0, 255]
        verify("struct/reftests/use-svg-inline-css.svg", a)
        a[100, 0, 3] = 1
        with self.assertRaises(ValueError):
            verify("struct/reftests/use-svg-inline-css.svg", a)

    def test_unused_wpt_font_is_only_ignored_for_pure_graphics(self):
        face = self.runner["OPTIONAL_FACE"]
        style = f'<style id="test-font">{face}</style>'
        inspect = self.runner["inspect"]
        self.assertIsNone(inspect(svg(LINK + style + '<rect width="10"/>'))[2])
        for body in ('<text>x</text>', '<rect width="1ex"/>', '<script/>',
                     '<style>g{fill:url(other.svg#g)}</style>', '<image href="external.png"/>'):
            with self.subTest(body=body):
                self.assertIsNotNone(inspect(svg(LINK + style + body))[2])
        self.assertEqual(inspect(svg(LINK + style.replace("FreeSans.woff", "other.woff")))[2], "font-face")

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

    def test_ahem_is_not_a_general_resource_exemption(self):
        sheet = '<h:link rel="stylesheet" href="/fonts/ahem.css"/>'
        inspect = self.runner["inspect"]
        body = LINK + sheet + '<text font-family="Ahem">X</text>'
        self.assertIsNone(inspect(svg(body))[2])
        self.assertIsNone(inspect(svg(body + '<h:base href="http://www.example.com/"/>'))[2])
        for extra in ('<script/>', '<foreignObject/>', '<image href="other.svg"/>',
                      '<style>@font-face{font-family:Other}</style>', '<use href="other.svg#a"/>',
                      sheet.replace("ahem.css", "other.css"), sheet.replace("/fonts/", "https://host/")):
            self.assertIsNotNone(inspect(svg(body + extra))[2])

    def test_ahem_cache_rejects_substituted_font(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "Ahem.ttf"
            path.write_bytes(b"not the pinned font")
            with self.assertRaises(ValueError):
                self.runner["ahem_font"](path.parent)

    def test_ahem_independent_color_and_alpha(self):
        verify = self.runner["verify_ahem"]
        image = np.zeros((600, 800, 4), np.uint8)
        image[60:110, 100:300, 3] = 255
        with self.assertRaises(ValueError):
            verify("first-letter.svg", image)
        image[60:110, 100:150, 1] = 128
        verify("first-letter.svg", image)
        image[260:310, 100:300, 3] = 64
        verify("opacity.svg", image)
        image[260, 100, 3] = 63
        with self.assertRaises(ValueError):
            verify("opacity.svg", image)

    def test_self_contained_image_and_local_urls(self):
        inspect = self.runner["inspect"]
        for body in ("""<rect fill="url(' #green ') red"/>""", '<use href=" #green "/>',
                     '<linearGradient href=" #green "/>'):
            self.assertIsNone(inspect(svg(LINK + body))[2])
        for child, allowed in (("<rect/>", True), ("<script/>", False),
                               ("<image href='other.svg'/>", False), ("<text/>", False),
                               ("<use href='other.svg#id'/>", False)):
            uri = "data:image/svg+xml," + quote(svg(child))
            reason = inspect(svg(LINK + f'<image href="{uri}"/>'))[2]
            self.assertEqual(reason, None if allowed else "external-resource")
        self.assertEqual(inspect(svg(LINK + '<use href=" other.svg#green "/>'))[2],
                         "external-resource")

    def test_inline_svg_target_scope(self):
        def uri(child):
            return "data:image/svg+xml;base64," + base64.b64encode(svg(child)).decode() + "#m"

        inspect = self.runner["inspect"]
        marker = uri('<marker id="m"><rect/></marker>')
        rect = uri('<rect id="m"/>')
        for body in (f'<path marker-mid="url({marker})"/>', f'<use href="{rect}"/>', '<a href=""/>'):
            self.assertIsNone(inspect(svg(LINK + body))[2])
        for bad in (rect, marker + "x", "data:image/svg+xml;base64,%%%#m",
                    uri('<marker id="m"><script/></marker>'),
                    uri('<marker id="m"><use href="other.svg#x"/></marker>')):
            self.assertEqual(inspect(svg(LINK + f'<path marker-end="url({bad})"/>'))[2],
                             "external-resource")
        for body in (f'<rect fill="url({marker})"/>', '<image href=""/>', '<a href="other.svg"/>'):
            self.assertEqual(inspect(svg(LINK + body))[2], "external-resource")

    def test_link_stroke_fractional_coverage(self):
        image = np.zeros((100, 100, 4), dtype=np.uint8)
        for channel in (0, 3):
            plane = image[:, :, channel]
            plane[:] = 255
            plane[2:-2, 2:-2] = 128
            plane[3:-3, 3:-3] = 0
            for y in (2, 97):
                plane[y, [2, 97]] = 191
        name = self.runner["LINK_STROKE"]
        self.runner["verify_geometry"](name, image)
        image[2, 2, 3] += 1
        with self.assertRaises(ValueError):
            self.runner["verify_geometry"](name, image)

    def test_external_svg_closed_inventory(self):
        name = "struct/reftests/use-same-origin.svg"
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            page = folder / name
            support = page.parent / "support/sprites.svg"
            support.parent.mkdir(parents=True)
            (page.parent / "ref.svg").write_bytes(svg())
            page.write_bytes(svg(LINK + '<use href="support/sprites.svg#green"/>'))
            select = self.runner["select"]
            self.assertEqual(select(folder)[2][name], "external-resource")
            for body in ("<script/>", '<image href="other.svg"/>', LINK, "<text/>"):
                support.write_bytes(svg(body))
                self.assertEqual(select(folder)[2][name], "external-resource")
            support.write_bytes(svg('<rect id="green"/>'))
            self.assertIn(name, select(folder)[1])
            with tempfile.TemporaryDirectory() as out:
                self.runner["prepare"](folder, Path(out))
                jobs = json.loads((Path(out) / "jobs.json").read_text())
                self.assertEqual(len(jobs), 2)
                for job in jobs:
                    if job["source"] == page.as_uri():
                        self.assertEqual(job["resources"], ["support/sprites.svg"])
                    else:
                        self.assertNotIn("resources", job)
            for url in ("../sprites.svg", "/sprites.svg", "https://example.org/a.svg"):
                page.write_bytes(svg(LINK + f'<use href="{url}#green"/>'))
                self.assertEqual(select(folder)[2][name], "external-resource")

    def test_local_url_full_rgba(self):
        image = np.zeros((101, 102, 4), dtype=np.uint8)
        image[:100, :100] = [0, 128, 0, 255]
        for name in self.runner["LOCAL_URL_CASES"] | self.runner["EXTERNAL_SVG"].keys():
            self.runner["verify_geometry"](name, image)
            for point in ((100, 100, 3), (99, 99, 1), (0, 0, 3)):
                wrong = image.copy()
                wrong[point] ^= 1
                with self.assertRaises(ValueError):
                    self.runner["verify_geometry"](name, wrong)

    def test_generic_text_selection_is_scoped_to_reviewed_documents(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            folder = root / "text/reftests"
            folder.mkdir(parents=True)
            name = "text/reftests/textpath-path-attr.svg"
            ref = "text/reftests/textpath-path-attr-ref.svg"
            body = '<text><textPath path="M0 10H50">abc</textPath></text>'
            link = LINK.replace("ref.svg", Path(ref).name)
            (root / name).write_bytes(svg(link + body))
            (root / ref).write_bytes(svg(body))
            (folder / "other.svg").write_bytes(svg(link + body))
            font = root / "Ahem.ttf"
            _, pairs, _ = self.runner["prepare"](root, root, font)
            self.assertEqual(pairs, {name: ref})
            self.assertEqual([job["ahem"] for job in json.loads((root / "jobs.json").read_text())],
                             [font.as_uri(), font.as_uri()])
            for invalid in ("<script/>", '<image href="outside.png"/>', "<style>@font-face{}</style>"):
                (root / ref).write_bytes(svg(body + invalid))
                self.assertFalse(self.runner["select"](root)[1])

    def test_generic_text_ink_and_blank_probes(self):
        verify = self.runner["verify_generic"]
        self.assertEqual(len(self.runner["GENERIC_TESTS"]), 25)
        for name in self.runner["GENERIC_TESTS"]:
            with self.assertRaises(ValueError, msg=name):
                verify(name, np.zeros((600, 800, 4), np.uint8))
        name = "text/reftests/textpath-pathlength-css-display-none.tentative.svg"
        image = np.zeros((600, 800, 4), np.uint8)
        image[44:64, 110:130, 3] = 255
        verify(name, image)
        for point in ((44, 110, 3), (63, 129, 0), (64, 130, 3)):
            wrong = image.copy()
            wrong[point] ^= 1
            with self.assertRaises(ValueError):
                verify(name, wrong)

    def test_reviewed_font_documents_and_independent_geometry(self):
        verify = self.runner["verify_text_geometry"]
        self.assertEqual(len(self.runner["FONT_DOCS"]), 34)
        with tempfile.TemporaryDirectory() as tmp:
            for face in self.runner["TEXT_FONTS"]:
                (Path(tmp) / face).write_bytes(b"substituted")
                with self.assertRaises(ValueError):
                    self.runner["checked_text_font"](face, Path(tmp))
        for name in self.runner["FONT_TESTS"]:
            with self.assertRaises(ValueError, msg=name):
                verify(name, np.zeros((600, 800, 4), np.uint8))
        name = "text/reftests/tspan-opacity-mixed-direction.svg"
        image = np.zeros((200, 400, 4), np.uint8)
        image[90, [110, 130, 160, 180], 3] = [128, 255, 128, 255]
        verify(name, image)
        image[90, [130, 160], 3] = [128, 255]
        with self.assertRaises(ValueError):
            verify(name, image)

    def test_marker_overflow_and_decoration_probes(self):
        check = self.runner["verify_paint_geometry"]
        self.assertEqual(len(self.runner["PAINT_TESTS"]), 10)
        image = np.zeros((500, 500, 4), np.uint8)
        image[40, 100, 3] = 255
        for col in range(5):
            x = col * 90
            image[92, x + 41] = [128, 0, 128, 255]
            image[99, x + 40] = [26, 0, 26, 51]
            image[156, x + 78] = [0, 128, 0, 255]
            image[211, x + 47] = [0, 0, 255, 255]
            if col in (1, 2):
                image[103, x + 53] = [128, 0, 128, 255]
            else:
                image[160, x + 82] = [0, 82, 0, 163]
        name = "painting/marker-005.svg"
        check(name, image)
        for point in ((103, 143, 3), (99, 40, 3), (160, 82, 1)):
            wrong = image.copy()
            wrong[point] ^= 1
            with self.assertRaises(ValueError):
                check(name, wrong)
        image.fill(0)
        image[84, 58] = [0, 128, 127, 255]
        image[86, 57] = image[407, 62] = [0, 0, 255, 255]
        image[100, 60] = [0, 128, 0, 128]
        name = "painting/reftests/paint-order-text-decorations.svg"
        check(name, image)
        image[407, 62] = [0, 128, 127, 255]
        with self.assertRaises(ValueError):
            check(name, image)

    def test_marker_overlap_and_rotated_stroke(self):
        check = self.runner["verify_auto_overlap"]
        test = np.zeros((160, 232, 4), np.uint8)
        area = test[148:159, 220:231]
        area[:] = (128, 0, 128, 255)
        area[0] = area[:, 0] = (26, 0, 26, 51)
        area[0, 0] = (5, 0, 5, 10)
        ref = test.copy()
        area = ref[148:159, 220:231]
        area[0, 1:10] = area[1:10, 0] = (46, 0, 46, 92)
        area[0, 0] = (10, 0, 10, 20)
        area[0, 10] = area[10, 0] = (34, 0, 34, 67)
        check(test, ref)
        with self.assertRaises(ValueError):
            check(ref, ref)
        with self.assertRaises(ValueError):
            check(test, test)

        check = self.runner["verify_context_clip"]
        ref = np.zeros((90, 360, 4), np.uint8)
        ref[74, 355:358, 3] = (1, 73, 88)
        ref[81, 343] = (67, 0, 37, 255)
        test = ref.copy()
        test[:75] = 0
        check(test, ref, ref)
        with self.assertRaises(ValueError):
            check(ref, ref, ref)
        test[81, 343, 0] -= 1
        with self.assertRaises(ValueError):
            check(test, ref, ref)

    def test_baseline_consistency(self):
        frozen = self.runner["BASELINE"].read_bytes()
        self.assertEqual(hashlib.sha256(frozen).hexdigest(),
                         "073ce0885780158061b6a8bee3e027b810b80915af524c68da0e97ca227d85ae")
        report = json.loads(frozen)
        self.assertEqual(report["revision"], self.runner["REVISION"])
        self.assertEqual(report["digest"], self.runner["DIGEST"])
        self.assertEqual(len(report["cases"]), 293)
        self.assertEqual({r["status"] for r in report["cases"].values()}, {"match"})
        self.assertEqual({k: r["different"] for k, r in report["cases"].items() if r["different"]},
                         {"painting/marker-005.svg": 21, "painting/reftests/paint-context-006.svg": 3})
        for name, row in report["cases"].items():
            if row.get("different") != 0:
                self.assertNotEqual(self.runner["diagnosis"](name), "unclassified", name)
