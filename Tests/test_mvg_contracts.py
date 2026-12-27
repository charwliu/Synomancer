"""Negative checks for the MVG public symbol comparison, independent of Xcode."""
import json
from pathlib import Path
import runpy
import tempfile
import unittest

verifier = runpy.run_path(str(Path(__file__).with_name("verify-shared-contracts.py")))
read_graph = verifier["read_mvg_graph"]
compare = verifier["compare_mvg"]


class MVGContractTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.write("MVG", "submit", "func submit(target: Texture? = nil)")

    def write(self, name, key, declaration, edges=()):
        symbol = {"identifier": {"precise": key}, "kind": {"identifier": "swift.method"},
                  "accessLevel": "public", "declarationFragments": [{"spelling": declaration}]}
        (self.root / f"{name}.symbols.json").write_text(json.dumps({
            "symbols": [symbol], "relationships": edges
        }))

    def test_foundation_error_extension_does_not_hide_declared_properties(self):
        synthetic = verifier["synthesized_error_description"]
        symbol = {"pathComponents": ["FontError", "localizedDescription"],
                  "identifier": {"precise": "Foundation::SYNTHESIZED::FontError"}}
        self.assertTrue(synthetic(symbol))
        symbol["pathComponents"][-1] = "other"
        self.assertFalse(synthetic(symbol))
        symbol["pathComponents"][-1] = "localizedDescription"
        symbol["identifier"]["precise"] = "FontError.localizedDescription"
        self.assertFalse(synthetic(symbol))

    def test_shipped_fingerprint_is_order_independent_but_tracks_requirements(self):
        digest = verifier["graph_fingerprint"]
        members = {"a": ("func a()",), "b": ("func b()",)}
        edges = {("requirementOf", "a", "P"), ("conformsTo", "T", "P")}
        expected = digest((members, edges))
        self.assertEqual(expected, digest((dict(reversed(list(members.items()))), edges)))
        self.assertNotEqual(expected, digest((members, set())))
        members["a"] = ("func a() throws",)
        self.assertNotEqual(expected, digest((members, edges)))

    def test_changed_default(self):
        expected = read_graph(self.root, "MVG")
        self.write("MVG", "submit", "func submit(target: Texture?)")
        with self.assertRaisesRegex(ValueError, "submit"):
            compare("MVG", expected, read_graph(self.root, "MVG"))

    def test_missing_and_unreviewed_extension(self):
        self.write("SVGMVGRenderer", "record", "func record()")
        before = read_graph(self.root, "SVGMVGRenderer")
        self.write("SVGMVGRenderer@MVG", "svgPath", "var svgPath: String { get }")
        after = read_graph(self.root, "SVGMVGRenderer")
        for wanted, found in [(before, after), (after, before)]:
            with self.assertRaisesRegex(ValueError, "svgPath"):
                compare("SVGMVGRenderer", wanted, found)

    def test_protocol_drift(self):
        expected = read_graph(self.root, "MVG")
        self.write("MVG", "submit", "func submit(target: Texture? = nil)",
                   [{"kind": "requirementOf", "source": "submit", "target": "Protocol"}])
        with self.assertRaisesRegex(ValueError, "requirementOf"):
            compare("MVG", expected, read_graph(self.root, "MVG"))

    def test_conflicting_identifiers(self):
        self.write("MVG@Metal", "submit", "func submit()")
        with self.assertRaisesRegex(ValueError, "conflicting declarations"):
            read_graph(self.root, "MVG")


if __name__ == "__main__":
    unittest.main()
