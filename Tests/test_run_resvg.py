"""Exercise resvg CLI font errors before any fixture or Xcode access."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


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


if __name__ == "__main__":
    unittest.main()
