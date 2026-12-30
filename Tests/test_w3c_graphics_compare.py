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

    def test_exact_counts_separate_alpha_from_visible_changes(self):
        import json
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / 'pixels').mkdir()
            for engine in ('webkit', 'chromium'):
                Image.new('RGBA', (480, 360)).save(folder / f'probe.{engine}.png')
            pixels = np.zeros((360, 480, 4), dtype=np.uint8)
            pixels.tofile(folder / 'pixels/probe.svg.reference.rgba')
            pixels[0, 0] = [1, 1, 1, 1]  # invisible over white
            pixels[0, 1] = [0, 0, 0, 1]
            pixels[0, 2] = [0, 0, 0, 255]  # outside the subject
            pixels.tofile(folder / 'pixels/probe.svg.metal.rgba')
            self.tools['compare'](folder, folder, {'probe': [(0, 0, 2, 1)]})
            pair = json.loads((folder / 'metrics.json').read_text())['probe']['metal-reference']
            self.assertEqual(pair['bodyPixels'], 2)
            self.assertEqual(pair['bodyChanged'], 2)
            self.assertEqual(pair['bodyAlphaChanged'], 2)
            self.assertEqual(pair['bodyWhiteChanged'], 1)
            self.assertEqual(pair['bodyOutliers'], 0)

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

    def test_pink_centroid_ignores_guide_and_neutral_pixels(self):
        data = np.zeros((360, 480, 4), dtype=np.int32)
        data[85, 20] = [0, 0, 255, 255]
        data[86, 21] = [127, 127, 127, 255]
        measure = self.tools['pink_ink']
        self.assertIsNone(measure(data)['centroid'])
        data[97, 24] = [64, 0, 64, 64]
        data[97, 28] = [192, 0, 192, 192]
        self.assertEqual(measure(data), dict(pinkMass=256, centroid=[27.5, 97.5]))

    def test_text_controls_are_separate_from_the_three_sources(self):
        inputs = {
            'text-intro-03-b': '<text glyph-orientation-vertical="0"/>',
            'text-path-01-b': '<tspan dy="-12">Te</tspan><tspan dy="12">x</tspan>',
            'text-spacing-01-b': '<text letter-spacing=".3" word-spacing="3"/>',
        }
        originals = inputs.copy()
        self.assertEqual(set(inputs), set(self.tools['TEXT_REGIONS']))
        self.tools['text_controls'](inputs)
        self.assertEqual({key: inputs[key] for key in originals}, originals)
        self.assertIn('text-orientation:upright', inputs['upright'])
        self.assertEqual(inputs['no-shift'].count('dy="0"'), 2)
        self.assertEqual(inputs['criteria-em'], '<text letter-spacing=".3em" word-spacing="3em"/>')
        self.assertEqual(inputs['explicit-px'], '<text letter-spacing=".3px" word-spacing="3px"/>')
