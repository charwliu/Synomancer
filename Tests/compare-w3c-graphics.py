"""Diagnostic only. Pass a --pixels W3C run directory. Requires Pillow, NumPy,
macOS WebKit and Node with Playwright and its Chromium headless shell."""
import argparse
import base64
import itertools
import json
import math
import re
from pathlib import Path
import subprocess

import numpy as np
from PIL import Image, ImageDraw

PROBE = """async xml => {
    const doc = new DOMParser().parseFromString(xml, 'image/svg+xml');
    if (doc.querySelector('parsererror,script,foreignObject')) throw Error('Invalid SVG');
    doc.documentElement.setAttribute('width', '480');
    doc.documentElement.setAttribute('height', '360');
    const image = new Image();
    image.src = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(new XMLSerializer().serializeToString(doc));
    await image.decode();
    const canvas = document.createElement('canvas');
    canvas.width = 480;
    canvas.height = 360;
    canvas.getContext('2d').drawImage(image, 0, 0);
    return canvas.toDataURL('image/png').split(',')[1];
}"""

CHROMIUM = """
const fs = require('node:fs');
const {chromium} = require('playwright');
(async () => {
    const browser = await chromium.launch();
    try {
        console.log(browser.version());
        const page = await browser.newPage();
        const probe = fs.readFileSync('probe.js', 'utf8');
        for (const [name, xml] of Object.entries(JSON.parse(fs.readFileSync('inputs.json')))) {
            const png = await page.evaluate(`(${probe})(${JSON.stringify(xml)})`);
            fs.writeFileSync(name + '.chromium.png', Buffer.from(png, 'base64'));
        }
    } finally { await browser.close(); }
})().catch(e => { console.error(e); process.exitCode = 1; });
"""

# Subject regions in CSS pixels, excluding frame and revision text.
REGIONS = {
    'filters-blend-01-b': [(90, 30, 360, 264)],
    'filters-color-01-b': [(20, 17 + i * 58, 440, 22) for i in range(5)],
    'filters-light-02-f': [(5, 152, 470, 96)],
    'filters-morph-01-f': [(x, y, 204, 108) for x in (16, 271) for y in (23, 163)],
    'filters-turb-01-f': [(x, y, 100, 75) for x in (25, 175, 325) for y in (25, 180)],
    'masking-path-04-b': [(20, 170, 410, 130)],
    'pservers-grad-13-b': [(x, y, 98, 58) for x in (19, 131, 244, 356) for y in (46, 111, 176, 241)],
}


TEXT_REGIONS = {
    'text-intro-03-b': [(x, 6, 44, 349) for x in (48, 208, 348)],
    'text-path-01-b': [(166, 2, 268, 103), (8, 37, 154, 130), (172, 108, 97, 59), (207, 208, 206, 28)],
    'text-spacing-01-b': [(12, y, 456, 48) for y in (6, 54, 102, 156, 204, 252)],
}


def text_controls(inputs):
    intro = inputs['text-intro-03-b']
    inputs['upright'] = intro.replace('glyph-orientation-vertical="0"', 'style="text-orientation:upright"')
    inputs['fallback'] = intro.replace("'Arial Unicode MS', 'LucidaSansUnicode','MS-Gothic'", "sans-serif")
    path = inputs['text-path-01-b']
    inputs['no-shift'] = path.replace('dy="-12"', 'dy="0"').replace('dy="12"', 'dy="0"')
    inputs['no-kern-path'] = path.replace('font-family="Georgia"', 'font-family="Georgia" style="font-kerning:none"')
    inputs['serif'] = path.replace('font-family="Georgia"', 'font-family="serif"')
    spacing = inputs['text-spacing-01-b']
    inputs['no-kern-spacing'] = spacing.replace('font-family="Arial"', 'font-family="Arial" style="font-kerning:none"')
    inputs['no-kern-line'] = path.replace('font-family="Arial"', 'font-family="Arial" style="font-kerning:none"')
    inputs['criteria-em'] = spacing.replace('letter-spacing=".3"', 'letter-spacing=".3em"').replace(
        'word-spacing="3"', 'word-spacing="3em"')
    inputs['explicit-px'] = spacing.replace('letter-spacing=".3"', 'letter-spacing=".3px"').replace(
        'word-spacing="3"', 'word-spacing="3px"')


def controls(inputs):
    # Counterfactuals only. The four primary images always use original attributes.
    def project(match):
        dx, dy = (float(x) - 10 for x in match.groups())
        distance = math.hypot(dx, dy)
        if distance <= 75:
            return match.group()
        return f'fx="{10+75*dx/distance:.10f}%" fy="{10+75*dy/distance:.10f}%"'

    radial = inputs['pservers-grad-13-b']
    result = re.sub(r'fx="([\d.]+)%" fy="([\d.]+)%"', project, radial)
    if result == radial:
        raise ValueError('Missing exterior foci')
    inputs['rim'] = result
    inputs['no-kern'] = inputs['masking-path-04-b'].replace(
        'font-family="Impact"', 'font-family="Impact" style="font-kerning:none"')
    for shift in (-0.5, 0.5):
        inputs[f'noise{shift}'] = inputs['filters-turb-01-f'].replace(
            '<rect x=', f'<rect transform="translate({shift} {shift})" x=')


def render(run, output, *, text=False):
    inputs = {}
    for name in (TEXT_REGIONS if text else REGIONS):
        xml = (run / 'fixtures/svg' / (name + '.svg')).read_text()
        for path, mime in [('resources/SVGFreeSans.svg', 'image/svg+xml'), ('images/bluesquidj.png', 'image/png')]:
            if '../' + path in xml:
                data = base64.b64encode((run / 'fixtures' / path).read_bytes()).decode()
                xml = xml.replace('../' + path, f'data:{mime};base64,{data}')
        inputs[name] = xml
    if text:
        text_controls(inputs)
    else:
        controls(inputs)
    (output / 'inputs.json').write_text(json.dumps(inputs))
    (output / 'probe.js').write_text(PROBE)
    for name, cmd in [('webkit', ['swift', str(Path(__file__).with_name('w3c-graphics-webkit.swift').resolve()), str(output)]),
                      ('chromium', ['node', '-e', CHROMIUM])]:
        version = subprocess.check_output(cmd, cwd=output, timeout=120, text=True)
        (output / (name + '.txt')).write_text(version)
        print(name, version.strip())


def white(a):
    return np.minimum(255, a[..., :3] + 255 - a[..., 3:])


def browser_pixels(path):
    with Image.open(path) as png:
        if png.size != (480, 360):
            raise ValueError(path)
        data = np.array(png.convert('RGBA'), dtype=np.int32)
    # Browser PNG stores straight samples. MVG and decoded official pixels
    # are already premultiplied. Widen before both multiplication and subtraction.
    data[..., :3] = (data[..., :3] * data[..., 3:] + 127) // 255
    return data


def pink_ink(data):
    # Measure magenta above the second guide, rejecting neutral and blue pixels.
    r, g, b = white(data)[65:160, 5:90].transpose(2, 0, 1)
    weight = np.maximum(0, np.minimum(r, b) - g)
    y, x = np.indices(weight.shape)
    mass = int(weight.sum())
    return dict(pinkMass=mass, centroid=None if not mass else [
        float((weight * (x + 5.5)).sum() / mass), float((weight * (y + 65.5)).sum() / mass)])


def body_mask(regions):
    mask = np.zeros((360, 480), dtype=bool)
    for x, y, w, h in regions:
        mask[y:y+h, x:x+w] = True
    return mask


def diagnostics(output, name, images, regions):
    comparisons = {}
    if name == 'filters-light-02-f':
        y, x = np.indices((360, 480)) + 0.5
        # Exclude the arrow shafts and tips along both axes and the page frame.
        rings = np.zeros_like(x, dtype=bool)
        for center in (80, 200, 320, 440):
            radius = np.hypot(x - center, y - 200)
            rings |= ((radius >= 36) & (radius <= 44) & (x < 475)
                      & (np.abs(x - center) > 6) & (np.abs(y - 200) > 6))
        for engine, data in images.items():
            samples = data[rings]
            comparisons[engine] = dict(count=len(samples), nonWhite=int(np.any(white(samples) < 255, axis=1).sum()),
                                       alphaRange=[int(samples[:, 3].min()), int(samples[:, 3].max())])
    if name == 'filters-morph-01-f':
        for engine, data in images.items():
            comparisons[engine] = [data[y, x].tolist() for x, y in [(83, 167), (340, 165)]]
    if name == 'text-path-01-b':
        for engine, data in images.items():
            comparisons[engine] = pink_ink(data)
    variants = {'text-intro-03-b': ['upright', 'fallback'],
                'text-path-01-b': ['no-shift', 'no-kern-path', 'no-kern-line', 'serif'],
                'text-spacing-01-b': ['criteria-em', 'explicit-px', 'no-kern-spacing'],
                'pservers-grad-13-b': ['rim'], 'masking-path-04-b': ['no-kern'],
                'filters-turb-01-f': ['noise0.5', 'noise-0.5']}
    if name in TEXT_REGIONS:
        body = body_mask(regions)
    for variant in variants.get(name, []):
        for engine in ('webkit', 'chromium'):
            probe = browser_pixels(output / f'{variant}.{engine}.png')
            # Trim two pixels on all sides to avoid displaced filter boundaries.
            for target in ('metal', 'reference'):
                values = []
                for data in (images[engine], probe):
                    diff = np.abs(data - images[target])
                    values.append([float(diff[y+2:y+h-2, x+2:x+w-2].mean()) for x, y, w, h in regions])
                result = dict(original=values[0], control=values[1])
                if name in TEXT_REGIONS:
                    result['changedPixels'] = int(np.any(probe != images[engine], axis=2).sum())
                    result['white'] = [float(np.abs(white(data) - white(images[target]))[body].mean())
                                       for data in (images[engine], probe)]
                comparisons[f'{engine}-{variant}-{target}'] = result
    return comparisons


def compare(run, output, cases=REGIONS):
    sheet = Image.new('RGB', (1920, 390 * len(cases)), 'white')
    draw = ImageDraw.Draw(sheet)
    report, probes = {}, {}
    for index, (name, regions) in enumerate(cases.items()):
        images = {}
        for engine in ('webkit', 'chromium'):
            images[engine] = browser_pixels(output / f'{name}.{engine}.png')
        for engine in ('metal', 'reference'):
            raw = run / 'pixels' / f'{name}.svg.{engine}.rgba'
            images[engine] = np.fromfile(raw, dtype=np.uint8).reshape(360, 480, 4).astype(np.int32)
        for col, (engine, data) in enumerate(images.items()):
            draw.text((480 * col + 5, 390 * index + 7), name + ' / ' + engine, fill='black')
            sheet.paste(Image.fromarray(white(data).astype('uint8')), (480 * col, 390 * index + 30))
        body = body_mask(regions)
        probes[name] = diagnostics(output, name, images, regions)
        report[name] = {}
        for left, right in itertools.combinations(images, 2):
            a, b = images[left], images[right]
            delta = np.abs(a - b)
            visible = np.abs(white(a) - white(b))
            outliers = delta.max(axis=2) > 32
            report[name][left + '-' + right] = dict(
                mean=float(delta.mean()), alpha=float(delta[..., 3].mean()),
                outliers=int(outliers.sum()), bodyOutliers=int(outliers[body].sum()),
                bodyPixels=int(body.sum()),
                bodyChanged=int(np.any(delta[body] != 0, axis=1).sum()),
                bodyAlphaChanged=int(np.count_nonzero(delta[..., 3][body])),
                bodyWhiteChanged=int(np.any(visible[body] != 0, axis=1).sum()),
                bodyMean=float(delta[body].mean()), bodyAlpha=float(delta[..., 3][body].mean()),
                bodyWhite=float(visible[body].mean()), bodyPeak=int(delta[body].max()))
        print(name, {pair: round(row['bodyMean'], 3) for pair, row in report[name].items()})
    (output / 'controls.json').write_text(json.dumps(probes, indent=2))
    (output / 'metrics.json').write_text(json.dumps(report, indent=2))
    sheet.save(output / 'comparison.png')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('run', type=Path)
    parser.add_argument('--text', action='store_true', help='Compare the three pending text pages')
    args = parser.parse_args()
    cases = TEXT_REGIONS if args.text else REGIONS
    output = args.run.resolve() / ('four-way-text' if args.text else 'four-way')
    output.mkdir(exist_ok=True)
    render(args.run, output, text=args.text)
    compare(args.run, output, cases)
