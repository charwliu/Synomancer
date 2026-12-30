"""Tests for the optional four-way diagnostic, separate from the PNG gate."""
from pathlib import Path
import runpy
import tempfile
import unittest

try:
    import numpy as np
    from PIL import Image
except ImportError:
    np = None


@unittest.skipIf(np is None, 'Four-way diagnostics require NumPy and Pillow')
class GraphicsComparisonTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tools = runpy.run_path(str(Path(__file__).with_name('compare-w3c-graphics.py')))

    def test_straight_to_premultiplied_and_white(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'pixels.png'
            image = Image.new('RGBA', (480, 360), (255, 200, 0, 128))
            image.putpixel((1, 0), (255, 255, 255, 0))
            image.save(path)
            data = self.tools['browser_pixels'](path)
            self.assertEqual(data[0, :2].tolist(), [[128, 100, 0, 128], [0, 0, 0, 0]])
            self.assertEqual(self.tools['white'](data)[0, :2].tolist(), [[255, 227, 127], [255]*3])

    def test_controls_leave_originals_intact(self):
        inputs = {'pservers-grad-13-b': 'fx="10%" fy="10%" fx="90%" fy="10%"',
                  'filters-turb-01-f': '<rect x="25"/>',
                  'masking-path-04-b': '<text font-family="Impact"/>'}
        originals = inputs.copy()
        self.tools['controls'](inputs)
        self.assertEqual({key: inputs[key] for key in originals}, originals)
        self.assertEqual(inputs['rim'], 'fx="10%" fy="10%" fx="85.0000000000%" fy="10.0000000000%"')
        self.assertIn('font-kerning:none', inputs['no-kern'])
        for shift in (-0.5, 0.5):
            self.assertIn(f'translate({shift} {shift})', inputs[f'noise{shift}'])

    def test_frame_and_arrows_excluded(self):
        data = np.zeros((360, 480, 4), dtype=np.int32)
        data[200, 40, 3] = 255
        data[200, 478, 3] = 255
        data[224, 112, 3] = 255
        report = self.tools['diagnostics'](None, 'filters-light-02-f', {'probe': data}, [])
        self.assertEqual(report['probe']['nonWhite'], 1)
