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

    def test_scalar_trace_preserves_ligatures_and_fallback(self):
        import csv
        from tempfile import TemporaryDirectory

        with TemporaryDirectory() as tmp:
            folder = Path(tmp)
            trace = folder / "font-trace"
            trace.mkdir()
            cases = ["with.svg", "empty.svgz"]
            cluster = dict(fragment=3, start=2, end=4, scalars=[102, 105], requested=["Absent", "Other"],
                           names=["other"], glyphs=[33], outline=False)
            (trace / "with.svg.json").write_text(json.dumps([cluster]))
            (trace / "empty.svgz.json").write_text("[]")
            RUNNER["font_evidence"](folder, cases)
            with (folder / "font-characters.csv").open(encoding="utf-8-sig") as source:
                rows = list(csv.DictReader(source))
            self.assertEqual([r["character"] for r in rows], ["f", "i"])
            self.assertEqual([r["scalarIndex"] for r in rows], ["2", "3"])
            for item in rows:
                self.assertEqual((item["clusterStart"], item["clusterEnd"], item["glyphIDs"]), ("2", "4", "33"))
                self.assertEqual(item["selection"], "listed-fallback")
            self.assertEqual(json.loads((folder / "font-summary.json").read_text())["empty.svgz"], {})
            self.assertEqual(RUNNER["font_choice"](dict(cluster, glyphs=[0])), "missing-glyph")
            self.assertEqual(RUNNER["font_choice"](dict(cluster, names=["third"])), "unlisted-fallback")
            with self.assertRaises(FileNotFoundError):
                RUNNER["font_evidence"](folder, ["missing.svg"])

    def test_supplemental_font_allowlist(self):
        from tempfile import TemporaryDirectory

        with TemporaryDirectory() as tmp:
            folder = Path(tmp)
            for name in ["ZalamanderCaps-Regular.otf", "msgothic.ttc", "Other.ttf", "JAF_Zalamander.pdf"]:
                (folder / name).touch()
            fonts = RUNNER["supplemental_fonts"](folder)
            self.assertEqual({p.name for p in fonts}, {"ZalamanderCaps-Regular.otf", "msgothic.ttc"})
            self.assertEqual(set(RUNNER["IGNORED"]), {"text-fonts-202-t.svg"})

    def test_requested_profile_protects_previous_matches_and_records_optional_case(self):
        from contextlib import redirect_stdout
        from io import StringIO
        from tempfile import TemporaryDirectory

        baseline = json.loads(Path(__file__).with_name("w3c-svg11-baseline.json").read_text())
        cases = baseline["match"] + baseline["difference"]
        rows = [dict(name=name, backend="metal", status="match") for name in cases]
        optional = "text-fonts-202-t.svg"
        guarded = "text-fonts-02-t.svg"
        for row in rows:
            if row["name"] in (optional, guarded):
                row.update(status="difference", mean=5, alphaMean=4, meanOnWhite=3, outliers=0.1)
        with TemporaryDirectory() as tmp, redirect_stdout(StringIO()):
            folder = Path(tmp)
            (folder / "font-trace").mkdir()
            for name in RUNNER["WEBKIT_CASES"]:
                (folder / "font-trace" / (name + ".json")).write_text("[]")
            RUNNER["report"](folder, cases, rows, lines=["W3C_LANGUAGE_LINES 7"], requested=False)
            with self.assertRaisesRegex(SystemExit, guarded):
                RUNNER["report"](folder, cases, rows, lines=["W3C_LANGUAGE_LINES 7"], requested=True)
            self.assertEqual(len(json.loads((folder / "results.json").read_text())), len(cases))
            ignored = json.loads((folder / "ignored.json").read_text())
            self.assertEqual([row["name"] for row in ignored], [optional])
            self.assertEqual(ignored[0]["status"], "difference")

    def test_language_lines_are_required_even_when_png_matches(self):
        accept = RUNNER["acceptance_rows"]
        marker = ["W3C_LANGUAGE_LINES 7"]
        for status in ("match", "difference"):
            case = dict(name="text-intro-01-t.svg", status=status)
            other = dict(name="text-intro-02-b.svg", status="difference")
            row, untouched = accept([case, other], marker, None)
            self.assertEqual((row["status"], row["pngStatus"]), ("pass", status))
            self.assertEqual(case["status"], status)
            self.assertEqual(untouched, other)
            for invalid in ([], ["W3C_LANGUAGE_LINES 6"], marker * 2):
                with self.assertRaises(ValueError):
                    accept([case], invalid, None)
        with self.assertRaises(ValueError):
            accept([dict(name="text-intro-01-t.svg", status="render")], marker, None)

    def test_browser_oracle_requires_actual_amiri_fallback(self):
        from tempfile import TemporaryDirectory

        with TemporaryDirectory() as tmp:
            folder = Path(tmp)
            trace = folder / "font-trace"
            trace.mkdir()
            name = "text-intro-06-t.svg"
            path = trace / (name + ".json")
            cluster = dict(scalars=[0x644], requested=["Andalus"], names=["amiri-regular"],
                           outline=False, glyphs=[21])
            path.write_text(json.dumps([cluster]))
            row = dict(name=name, status="difference")
            def verdict():
                return RUNNER["acceptance_rows"]([row], ["W3C_LANGUAGE_LINES 7"], folder)[0]
            with self.assertRaises(ValueError):
                verdict()
            row["webkitMatch"] = 1
            self.assertEqual(verdict()["status"], "pass")
            self.assertEqual(verdict()["pngStatus"], "difference")
            row["webkitMatch"] = 0
            self.assertEqual(verdict()["status"], "difference")
            row["webkitMatch"] = 1
            path.write_text(json.dumps([cluster, dict(cluster, names=["andalus"])]))
            self.assertEqual(verdict(), row)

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
                         {"match": 205, "difference": 67})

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
