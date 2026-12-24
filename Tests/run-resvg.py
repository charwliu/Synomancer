#!/usr/bin/env python3
"""Run pinned resvg reference pairs without adding fixtures to the app or package."""
import argparse
from collections import Counter
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / ".build"
SUITE = BUILD / "resvg-test-suite"
URL = "https://github.com/linebender/resvg-test-suite.git"
REV = "d8e064337faf01bc5a9579187a56dbdbe3eacc72"
SMOKE = [
    "filters/feBlend/empty.svg",
    "filters/feBlend/mode=color-burn.svg",
    "filters/feBlend/mode=darken.svg",
    "filters/feBlend/mode=hue.svg",
    "filters/feBlend/mode=lighten.svg",
    "filters/feBlend/mode=multiply.svg",
    "filters/feBlend/mode=normal.svg",
    "filters/feBlend/mode=screen.svg",
    "filters/feBlend/with-subregion-on-input-1.svg",
    "filters/feBlend/with-subregion-on-input-2.svg",
    "filters/feComponentTransfer/invalid-type.svg",
    "filters/feComponentTransfer/mixed-types.svg",
    "filters/feComponentTransfer/no-children.svg",
    "filters/feComponentTransfer/type=discrete-on-blue.svg",
    "filters/feComponentTransfer/type=gamma-on-blue.svg",
    "filters/feComponentTransfer/type=gamma-with-an-invalid-offset.svg",
    "filters/feComponentTransfer/type=gamma-with-invalid-values.svg",
    "filters/feComponentTransfer/type=identity-on-all.svg",
    "filters/feComponentTransfer/type=linear-on-blue.svg",
    "filters/feComponentTransfer/type=linear-with-invalid-values.svg",
    "filters/feComponentTransfer/type=linear-with-large-values.svg",
    "filters/feComponentTransfer/type=table-and-tableValues=1-0-1.svg",
    "filters/feComponentTransfer/type=table-and-tableValues=1.svg",
    "filters/feComponentTransfer/type=table-and-tableValues=100--100.svg",
    "filters/feComponentTransfer/type=table-and-tableValues=1px.svg",
    "filters/feComponentTransfer/type=table-on-alpha.svg",
    "filters/feComponentTransfer/type=table-on-blue-twice.svg",
    "filters/feComponentTransfer/type=table-on-blue-with-sRGB-interpolation.svg",
    "filters/feComponentTransfer/type=table-on-blue.svg",
    "filters/feComponentTransfer/type=table-with-an-empty-tableValues.svg",
    "filters/feComponentTransfer/type=table-with-large-values.svg",
    "filters/feComponentTransfer/type=table-without-tableValues.svg",
    "filters/feComposite/default-operator.svg",
    "filters/feComposite/empty.svg",
    "filters/feComposite/invalid-operator.svg",
    "filters/feComposite/operator=arithmetic-and-invalid-k1-4.svg",
    "filters/feComposite/operator=arithmetic-on-sRGB.svg",
    "filters/feComposite/operator=arithmetic-with-large-k1-4.svg",
    "filters/feComposite/operator=arithmetic-with-opacity-on-sRGB.svg",
    "filters/feComposite/operator=arithmetic-with-opacity.svg",
    "filters/feComposite/operator=arithmetic-with-some-k1-4.svg",
    "filters/feComposite/operator=arithmetic-without-k1-4.svg",
    "filters/feComposite/operator=arithmetic.svg",
    "filters/feComposite/operator=atop.svg",
    "filters/feComposite/operator=in.svg",
    "filters/feComposite/operator=out.svg",
    "filters/feComposite/operator=over.svg",
    "filters/feComposite/operator=xor.svg",
    "filters/feComposite/with-subregion-on-input-1.svg",
    "filters/feComposite/with-subregion-on-input-2.svg",
    "filters/feColorMatrix/type=hueRotate-without-an-angle.svg",
    "filters/feColorMatrix/type=hueRotate.svg",
    "filters/feColorMatrix/type=luminanceToAlpha.svg",
    "filters/feColorMatrix/type=matrix-with-empty-values.svg",
    "filters/feColorMatrix/type=matrix-with-non-normalized-values.svg",
    "filters/feColorMatrix/type=matrix-without-values.svg",
    "filters/feColorMatrix/type=matrix.svg",
    "filters/feColorMatrix/type=saturate-without-a-coefficient.svg",
    "filters/feColorMatrix/type=saturate.svg",
    "filters/feColorMatrix/without-a-type.svg",
    "filters/feColorMatrix/without-attributes.svg",
    "filters/feConvolveMatrix/custom-divisor.svg",
    "filters/feConvolveMatrix/edgeMode=wrap.svg",
    "filters/feConvolveMatrix/kernelMatrix-with-zero-sum-and-no-divisor.svg",
    "filters/feConvolveMatrix/order=4-2.svg",
    "filters/feConvolveMatrix/order=4-4.svg",
    "filters/feConvolveMatrix/order=4.svg",
    "filters/feConvolveMatrix/preserveAlpha=true.svg",
    "filters/feConvolveMatrix/targetX=0.svg",
    "filters/feConvolveMatrix/targetX=2.svg",
    "filters/feConvolveMatrix/unset-order.svg",
    "filters/feDiffuseLighting/complex-transform.svg",
    "filters/feDiffuseLighting/diffuseConstant=-1.svg",
    "filters/feDiffuseLighting/diffuseConstant=0.svg",
    "filters/feDiffuseLighting/diffuseConstant=5.svg",
    "filters/feDiffuseLighting/lighting-color=currentColor-without-color.svg",
    "filters/feDiffuseLighting/lighting-color=currentColor.svg",
    "filters/feDiffuseLighting/lighting-color=hsla.svg",
    "filters/feDiffuseLighting/lighting-color=inherit.svg",
    "filters/feDiffuseLighting/lighting-color=seagreen.svg",
    "filters/feDiffuseLighting/linearRGB-color-interpolation.svg",
    "filters/feDiffuseLighting/multiple-light-sources.svg",
    "filters/feDiffuseLighting/no-light-source.svg",
    "filters/feDiffuseLighting/single-light-source-with-comment.svg",
    "filters/feDiffuseLighting/single-light-source-with-desc.svg",
    "filters/feDiffuseLighting/single-light-source-with-invalid-child.svg",
    "filters/feDiffuseLighting/single-light-source-with-title-and-desc.svg",
    "filters/feDiffuseLighting/single-light-source-with-title.svg",
    "filters/feDiffuseLighting/single-light-source.svg",
    "filters/feDiffuseLighting/surfaceScale=-10.svg",
    "filters/feDiffuseLighting/surfaceScale=0.svg",
    "filters/feDiffuseLighting/surfaceScale=1.33.svg",
    "filters/feDiffuseLighting/surfaceScale=5.svg",
    "filters/feDistantLight/default-attributes.svg",
    "filters/feDistantLight/negative-azimuth-and-elevation.svg",
    "filters/feDistantLight/only-azimuth.svg",
    "filters/feDistantLight/only-elevation.svg",
    "filters/feFlood/complex-transform.svg",
    "filters/feFlood/default-values.svg",
    "filters/feFlood/partial-subregion.svg",
    "filters/feFlood/seagreen.svg",
    "filters/feFlood/subregion-inheritance.svg",
    "filters/feFlood/subregion-with-primitiveUnits=objectBoundingBox.svg",
    "filters/feFlood/with-opacity-on-target-element.svg",
    "filters/feFlood/with-opacity.svg",
    "filters/feDropShadow/hsla-color.svg",
    "filters/feDropShadow/only-stdDeviation.svg",
    "filters/feDropShadow/stdDeviation=0.svg",
    "filters/feDropShadow/with-flood-color.svg",
    "filters/feDropShadow/with-flood-opacity.svg",
    "filters/feDropShadow/with-offset-clipped.svg",
    "filters/feDropShadow/with-offset.svg",
    "filters/feDropShadow/with-percent-offset.svg",
    "filters/feImage/chained-feImage.svg",
    "filters/feImage/embedded-png.svg",
    "filters/feImage/empty.svg",
    "filters/feImage/link-on-an-element-with-complex-transform.svg",
    "filters/feImage/link-on-an-element-with-transform.svg",
    "filters/feImage/link-to-an-element-outside-defs-1.svg",
    "filters/feImage/link-to-an-element-outside-defs-2.svg",
    "filters/feImage/link-to-an-element-with-opacity.svg",
    "filters/feImage/link-to-an-element-with-transform.svg",
    "filters/feImage/link-to-an-element.svg",
    "filters/feImage/link-to-an-invalid-element.svg",
    "filters/feImage/link-to-g.svg",
    "filters/feImage/link-to-use.svg",
    "filters/feImage/preserveAspectRatio=none.svg",
    "filters/feImage/recursive-links-1.svg",
    "filters/feImage/recursive-links-2.svg",
    "filters/feImage/self-recursive.svg",
    "filters/feImage/simple-case.svg",
    "filters/feImage/svg.svg",
    "filters/feImage/with-subregion-1.svg",
    "filters/feImage/with-subregion-2.svg",
    "filters/feImage/with-subregion-3.svg",
    "filters/feImage/with-subregion-4.svg",
    "filters/feImage/with-subregion-5.svg",
    "filters/feImage/with-x-y-and-protruding-subregion-1.svg",
    "filters/feImage/with-x-y-and-protruding-subregion-2.svg",
    "filters/feImage/with-x-y.svg",
    "filters/feMerge/color-interpolation-filters=linearRGB.svg",
    "filters/feMerge/color-interpolation-filters=sRGB.svg",
    "filters/feMerge/complex-transform.svg",
    "filters/feMorphology/empty-radius.svg",
    "filters/feMorphology/huge-radius.svg",
    "filters/feMorphology/negative-radius.svg",
    "filters/feMorphology/no-radius.svg",
    "filters/feMorphology/operator=dilate.svg",
    "filters/feMorphology/radius-with-too-many-values.svg",
    "filters/feMorphology/radius=0.5-with-objectBoundingBox.svg",
    "filters/feMorphology/radius=0.5.svg",
    "filters/feMorphology/radius=1-10.svg",
    "filters/feMorphology/radius=10-0.svg",
    "filters/feMorphology/radius=10-1.svg",
    "filters/feMorphology/simple-case.svg",
    "filters/feMorphology/source-with-opacity.svg",
    "filters/feMorphology/zero-radius.svg",
    "filters/feOffset/complex-transform.svg",
    "filters/feOffset/fractional-offset.svg",
    "filters/feOffset/negative-offset.svg",
    "filters/feOffset/no-offset.svg",
    "filters/feOffset/only-dx.svg",
    "filters/feOffset/only-dy.svg",
    "filters/feOffset/percentage-values.svg",
    "filters/feOffset/simple-case.svg",
    "filters/feOffset/with-primitiveUnits=objectBoundingBox.svg",
    "filters/feGaussianBlur/complex-transform.svg",
    "filters/feGaussianBlur/empty-stdDeviation.svg",
    "filters/feGaussianBlur/no-stdDeviation.svg",
    "filters/feGaussianBlur/simple-case.svg",
    "filters/feGaussianBlur/small-stdDeviation.svg",
    "filters/feGaussianBlur/stdDeviation-with-two-different-values.svg",
    "filters/feGaussianBlur/stdDeviation-with-two-values.svg",
    "filters/feGaussianBlur/stdDeviation=0-5.svg",
    "filters/feGaussianBlur/stdDeviation=5-0.svg",
    "filters/feGaussianBlur/tiny-stdDeviation.svg",
    "filters/fePointLight/complex-transform.svg",
    "filters/fePointLight/custom-attributes.svg",
    "filters/fePointLight/default-attributes.svg",
    "filters/fePointLight/primitiveUnits=objectBoundingBox.svg",
    "filters/feSpecularLighting/lighting-color=hsla.svg",
    "filters/feSpecularLighting/specularExponent=0.svg",
    "filters/feSpecularLighting/specularExponent=256.svg",
    "filters/feSpecularLighting/with-feDistantLight.svg",
    "filters/feSpecularLighting/with-feSpotLight.svg",
    "filters/feTile/empty-region.svg",
    "filters/feTile/simple-case.svg",
    "filters/feTile/with-region.svg",
    "filters/feTurbulence/baseFrequency=-0.05.svg",
    "filters/feTurbulence/baseFrequency=0.01.svg",
    "filters/feTurbulence/baseFrequency=0.05--0.01.svg",
    "filters/feTurbulence/baseFrequency=0.05-0.01.svg",
    "filters/feTurbulence/baseFrequency=0.05-0.05.svg",
    "filters/feTurbulence/baseFrequency=0.05-0.svg",
    "filters/feTurbulence/color-interpolation-filters=sRGB.svg",
    "filters/feTurbulence/complex-transform.svg",
    "filters/feTurbulence/no-attributes.svg",
    "filters/feTurbulence/numOctaves=-1.svg",
    "filters/feTurbulence/numOctaves=0.svg",
    "filters/feTurbulence/numOctaves=5.svg",
    "filters/feTurbulence/seed=-20.svg",
    "filters/feTurbulence/seed=1.5.svg",
    "filters/feTurbulence/seed=20.svg",
    "filters/feTurbulence/type=fractalNoise.svg",
    "filters/feTurbulence/type=invalid.svg",
    "filters/feSpotLight/complex-transform.svg",
    "filters/feSpotLight/custom-attributes.svg",
    "filters/feSpotLight/default-attributes.svg",
    "filters/feSpotLight/limitingConeAngle-anti-aliasing.svg",
    "filters/feSpotLight/limitingConeAngle=-30.svg",
    "filters/feSpotLight/limitingConeAngle=0.svg",
    "filters/feSpotLight/limitingConeAngle=30.svg",
    "filters/feSpotLight/primitiveUnits=objectBoundingBox.svg",
    "filters/feSpotLight/specularExponent=-10.svg",
    "filters/feSpotLight/specularExponent=0.5.svg",
    "filters/feSpotLight/specularExponent=10.svg",
    "filters/feSpotLight/with-all-pointsAt.svg",
    "filters/filter-functions/blur-function-mm-value.svg",
    "filters/filter-functions/blur-function-no-values.svg",
    "filters/filter-functions/blur-function.svg",
    "filters/filter-functions/color-adjust-functions-0percent.svg",
    "filters/filter-functions/color-adjust-functions-100percent.svg",
    "filters/filter-functions/color-adjust-functions-2.svg",
    "filters/filter-functions/color-adjust-functions-200percent.svg",
    "filters/filter-functions/color-adjust-functions-50percent.svg",
    "filters/filter-functions/color-adjust-functions-default-value.svg",
    "filters/filter-functions/drop-shadow-function-color-as-attribute.svg",
    "filters/filter-functions/drop-shadow-function-color-last.svg",
    "filters/filter-functions/drop-shadow-function-currentColor.svg",
    "filters/filter-functions/drop-shadow-function-em-values.svg",
    "filters/filter-functions/drop-shadow-function-filter-region.svg",
    "filters/filter-functions/drop-shadow-function-mm-values.svg",
    "filters/filter-functions/drop-shadow-function-no-color.svg",
    "filters/filter-functions/drop-shadow-function-only-offset.svg",
    "filters/filter-functions/drop-shadow-function.svg",
    "filters/filter-functions/grayscale-and-opacity.svg",
    "filters/filter-functions/hue-rotate-function-0.25turn.svg",
    "filters/filter-functions/hue-rotate-function-45deg.svg",
    "filters/filter-functions/hue-rotate-function-45grad.svg",
    "filters/filter-functions/hue-rotate-function-45rad.svg",
    "filters/filter-functions/hue-rotate-function-999deg.svg",
    "filters/filter-functions/hue-rotate-function-default-value.svg",
    "filters/filter-functions/hue-rotate-function-zero.svg",
    "filters/filter-functions/two-urls.svg",
    "filters/filter/in=SourceAlpha.svg",
    "filters/filter/invalid-primitive-2.svg",
    "filters/filter/invalid-xlink-href.svg",
    "filters/filter/on-a-vertical-line.svg",
    "filters/filter/on-an-empty-group-1.svg",
    "filters/filter/on-an-empty-group-2.svg",
    "filters/filter/on-group-with-child-outside-of-canvas.svg",
    "filters/filter/on-zero-sized-shape.svg",
    "filters/filter/path-bbox.svg",
    "filters/filter/subregion-bigger-that-region.svg",
    "filters/filter/unresolved-xlink-href.svg",
    "filters/filter/with-mask-on-parent.svg",
    "filters/filter/with-subregion-3.svg",
    "filters/filter/with-transform-outside-of-canvas.svg",
    "filters/filter/zero-sized-subregion.svg",
    "filters/flood-color/hsla-color.svg",
    "filters/flood-color/inheritance-1.svg",
    "filters/flood-color/inheritance-2.svg",
    "filters/flood-color/inheritance-3.svg",
    "filters/flood-color/inheritance-4.svg",
    "filters/flood-color/inheritance-5.svg",
    "filters/flood-color/simple-case.svg",
    "filters/flood-opacity/50percent.svg",
    "filters/flood-opacity/simple-case.svg",
    "masking/clipPath/simple-case.svg",
    "paint-servers/linearGradient/spreadMethod=reflect.svg",
    "paint-servers/pattern/simple-case.svg",
    "painting/fill-rule/evenodd.svg",
    "painting/image-rendering/on-feImage.svg",
    "painting/image-rendering/optimizeSpeed-on-SVG.svg",
    "painting/image-rendering/optimizeSpeed.svg",
    "painting/marker/with-an-image-child.svg",
    "painting/stroke/gradient-with-objectBoundingBox-and-fallback-on-lines.svg",
    "painting/stroke/gradient-with-objectBoundingBox-on-path-without-a-bbox-1.svg",
    "painting/stroke/gradient-with-objectBoundingBox-on-path-without-a-bbox-2.svg",
    "painting/stroke/gradient-with-objectBoundingBox-on-shape-without-a-bbox.svg",
    "painting/stroke-linecap/butt.svg",
    "painting/stroke-linecap/open-path-with-butt.svg",
    "painting/stroke-linecap/open-path-with-round.svg",
    "painting/stroke-linecap/open-path-with-square.svg",
    "painting/stroke-linecap/round.svg",
    "painting/stroke-linecap/square.svg",
    "painting/stroke-linecap/zero-length-path-with-butt.svg",
    "painting/stroke-linecap/zero-length-path-with-round.svg",
    "painting/stroke-linecap/zero-length-path-with-square.svg",
    "shapes/path/A.svg",
    "shapes/path/invalid-data-in-L.svg",
    "shapes/path/missing-coordinate-in-L.svg",
    "shapes/path/negative-large-arc-flag-value.svg",
    "shapes/path/negative-sweep-flag-value.svg",
    "shapes/path/no-commawsp-before-arc-flags.svg",
    "shapes/path/out-of-range-large-arc-flag-value.svg",
    "shapes/path/out-of-range-sweep-flag-value.svg",
    "shapes/polygon/ignore-odd-points.svg",
    "shapes/polygon/not-enough-points.svg",
    "shapes/polygon/stop-processing-on-invalid-data.svg",
    "shapes/polyline/ignore-odd-points.svg",
    "shapes/polyline/not-enough-points.svg",
    "shapes/polyline/stop-processing-on-invalid-data.svg",
    "shapes/rect/rounded-rect.svg",
    "structure/image/embedded-gif.svg",
    "structure/image/embedded-jpeg-as-image-jpg.svg",
    "structure/image/embedded-jpeg-without-mime.svg",
    "structure/image/embedded-svg-with-text.svg",
    "structure/image/embedded-svg-without-mime.svg",
    "structure/image/embedded-svg.svg",
    "structure/image/embedded-svgz.svg",
    "structure/image/external-gif.svg",
    "structure/image/external-svg-with-transform.svg",
    "structure/image/external-svg.svg",
    "structure/image/external-svgz.svg",
    "structure/image/preserveAspectRatio=none-on-svg.svg",
    "structure/image/preserveAspectRatio=xMaxYMax-meet-on-svg.svg",
    "structure/image/preserveAspectRatio=xMaxYMax-slice-on-svg.svg",
    "structure/image/preserveAspectRatio=xMidYMid-meet-on-svg.svg",
    "structure/image/preserveAspectRatio=xMidYMid-slice-on-svg.svg",
    "structure/image/preserveAspectRatio=xMinYMin-meet-on-svg.svg",
    "structure/image/preserveAspectRatio=xMinYMin-slice-on-svg.svg",
    "structure/svg/mixed-namespaces.svg",
    "structure/svg/xmlns-validation.svg",
    "structure/use/duplicated-IDs.svg",
    "structure/image/external-png.svg",
    "text/text/simple-case.svg",
    "text/alignment-baseline/two-textPath-with-middle-on-first.svg",
    "text/textPath/simple-case.svg",
    "text/textPath/method=stretch.svg",
    "text/textPath/writing-mode=tb.svg",
    "text/writing-mode/arabic-with-rl.svg",
    "text/writing-mode/horizontal-tb.svg",
    "text/writing-mode/inheritance.svg",
    "text/writing-mode/invalid-value.svg",
    "text/writing-mode/japanese-with-tb.svg",
    "text/writing-mode/lr-tb.svg",
    "text/writing-mode/lr.svg",
    "text/writing-mode/mixed-languages-with-tb-and-underline.svg",
    "text/writing-mode/mixed-languages-with-tb.svg",
    "text/writing-mode/on-tspan.svg",
    "text/writing-mode/rl-tb.svg",
    "text/writing-mode/rl.svg",
    "text/writing-mode/tb-and-punctuation.svg",
    "text/writing-mode/tb.svg",
    "text/writing-mode/tb-rl.svg",
    "text/writing-mode/tb-with-alignment.svg",
    "text/writing-mode/tb-with-dx-on-second-tspan.svg",
    "text/writing-mode/tb-with-dx-on-tspan.svg",
    "text/writing-mode/tb-with-dy-on-second-tspan.svg",
    "text/writing-mode/vertical-lr.svg",
    "text/writing-mode/vertical-rl.svg",
    "text/textPath/invalid-link.svg",
    "text/textPath/invalid-textPath-in-the-middle.svg",
    "text/textPath/no-link.svg",
    "text/textPath/side=right.svg",
    "text/textPath/nested.svg",
    "text/textPath/with-coordinates-on-text.svg",
    "text/textPath/with-coordinates-on-textPath.svg",
    "text/textPath/dy-with-tiny-coordinates.svg",
    "text/textPath/with-baseline-shift.svg",
    "text/textPath/m-L-Z-path.svg",
    "text/textPath/tspan-with-absolute-position.svg",
    "text/textPath/tspan-with-relative-position.svg",
    "text/textPath/two-paths.svg",
    # Transparent gradients, mask coverage and compositing.
    "masking/mask/color-interpolation=linearRGB.svg",
    "masking/mask/mask-on-child.svg",
    "masking/mask/mask-type=luminance.svg",
    "masking/mask/maskUnits=objectBoundingBox-with-percent.svg",
    "masking/mask/maskUnits=userSpaceOnUse-with-percent.svg",
    "masking/mask/maskUnits=userSpaceOnUse-with-rect.svg",
    "masking/mask/maskUnits=userSpaceOnUse-with-width-only.svg",
    "masking/mask/maskUnits=userSpaceOnUse-without-rect.svg",
    "masking/mask/nested-objectBoundingBox.svg",
    "masking/mask/simple-case.svg",
    "masking/mask/transform-has-no-effect.svg",
    "masking/mask/transform-on-shape.svg",
    "masking/mask/with-opacity-1.svg",
    "masking/mask/with-opacity-2.svg",
    "paint-servers/linearGradient/hsla-color.svg",
    "paint-servers/stop-opacity/simple-case.svg",
    "paint-servers/stop/hsla-color.svg",
    # Core Graphics color-dodge differs for partial alpha. Keep it in the survey.
    "painting/isolation/as-property.svg",
    "painting/isolation/isolate.svg",
    "painting/mix-blend-mode/as-property.svg",
    "painting/mix-blend-mode/color-burn.svg",
    "painting/mix-blend-mode/color.svg",
    "painting/mix-blend-mode/darken.svg",
    "painting/mix-blend-mode/difference.svg",
    "painting/mix-blend-mode/exclusion.svg",
    "painting/mix-blend-mode/hard-light.svg",
    "painting/mix-blend-mode/hue.svg",
    "painting/mix-blend-mode/lighten.svg",
    "painting/mix-blend-mode/luminosity.svg",
    "painting/mix-blend-mode/multiply.svg",
    "painting/mix-blend-mode/normal.svg",
    "painting/mix-blend-mode/opacity-on-element.svg",
    "painting/mix-blend-mode/opacity-on-group.svg",
    "painting/mix-blend-mode/overlay.svg",
    "painting/mix-blend-mode/saturation.svg",
    "painting/mix-blend-mode/screen.svg",
    "painting/mix-blend-mode/soft-light.svg",
    "painting/mix-blend-mode/xor.svg",
]


def fixtures(fetch):
    if not SUITE.exists() and fetch:
        BUILD.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=BUILD) as tmp:
            path = Path(tmp) / "suite"
            subprocess.run(["git", "init", "-q", path], check=True)
            subprocess.run(["git", "fetch", "--depth=1", URL, REV], cwd=path, check=True)
            subprocess.run(["git", "checkout", "--detach", REV], cwd=path, check=True)
            path.rename(SUITE)
    if not (SUITE / ".git").exists():
        raise SystemExit("Missing resvg-test-suite. Run again with --fetch.")

    def git(*args):
        return subprocess.check_output(["git", *args], cwd=SUITE, text=True).strip()

    if git("rev-parse", "HEAD") != REV or git("status", "--porcelain", "--ignored", "--", "tests", "fonts", "resources"):
        raise SystemExit(f"Expected clean fixtures at {REV}. Existing checkout was left untouched.")
    base = SUITE / "tests"
    names = sorted(str(p.relative_to(base)) for p in base.rglob("*.svg"))
    if len(names) != 1679 or any(not (base / name).with_suffix(".png").is_file() for name in names):
        raise SystemExit("Incomplete SVG/PNG pairs")
    return names


def summarize(rows):
    by_case = {}
    for row in rows:
        by_case.setdefault(row["name"], {})[row["backend"]] = row["status"]
    groups = {}
    for name, results in by_case.items():
        pair = results.get("system", "missing") + "/" + results.get("metal", "missing")
        groups.setdefault(name.split("/")[0], Counter())[pair] += 1
    return groups


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fetch", action="store_true", help="download missing fixtures at the pinned revision")
    parser.add_argument("--ipad", metavar="UDID", help="run on this iPad simulator instead of macOS")
    parser.add_argument("--survey", action="store_true", help="report all differences without enforcing pixel matches")
    parser.add_argument("--prefix", help="select by case path prefix relative to tests/ (default: smoke, or all in survey)")
    args = parser.parse_args()
    names = fixtures(args.fetch)
    selected = names if args.survey else SMOKE
    if args.prefix is not None:
        selected = [name for name in names if name.startswith(args.prefix)]
    if not selected or not set(selected).issubset(names):
        raise SystemExit("Empty or invalid case selection")

    platform = "ipad" if args.ipad else "mac"
    folder = Path(tempfile.mkdtemp(prefix=f"resvg-{platform}-", dir=BUILD))
    manifest = folder / "manifest.json"
    manifest.write_text(json.dumps(dict(root=str(SUITE), cases=selected, survey=args.survey)))
    if args.ipad:
        cmd = ["xcodebuild", "-scheme", "MVG-Package", "-configuration", "Release", "ENABLE_TESTABILITY=YES",
               "-destination", f"platform=iOS Simulator,id={args.ipad}",
               "-derivedDataPath", str(BUILD / "DerivedData/MVGResvg"), "-jobs", "6", "test",
               "-only-testing:SVGMVGRendererTests/ResvgSuiteTests"]
    else:
        cmd = ["swift", "test", "--scratch-path", str(BUILD / "MVGResvg"), "-c", "release",
               "--filter", "ResvgSuiteTests"]
    log = folder / "run.log"
    print(f"{platform} | {len(selected)} cases | {log}", flush=True)
    env = os.environ.copy()
    env["TEST_RUNNER_MVG_RESVG_MANIFEST" if args.ipad else "MVG_RESVG_MANIFEST"] = str(manifest)
    with log.open("w") as output:
        run = subprocess.run(cmd, cwd=ROOT / "Libraries/MVG", env=env, stdout=output, stderr=subprocess.STDOUT)
    rows, fonts = [], []
    for line in log.read_text(errors="replace").splitlines():
        if "RESVG_RESULT " in line:
            rows.append(json.loads(line.split("RESVG_RESULT ", 1)[1]))
        elif "RESVG_FONT_UNAVAILABLE " in line:
            fonts.append(line.split("RESVG_FONT_UNAVAILABLE ", 1)[1])
    backends = ["system", "metal"]
    actual = Counter((row["name"], row["backend"]) for row in rows)
    expected = Counter((name, backend) for name in selected for backend in backends)
    counts = {api: Counter(row["status"] for row in rows if row["backend"] == api) for api in backends}
    report = dict(revision=REV, platform=platform, simulator=args.ipad, survey=args.survey, counts=counts,
                  byCategorySystemMetal=summarize(rows), unavailableFonts=fonts,
                  complete=actual == expected, exitCode=run.returncode, results=rows)
    (folder / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(counts), "unavailable fonts:", fonts)
    if actual != expected or run.returncode:
        raise SystemExit(f"Failed or incomplete run. See {log}")
    if args.survey:
        print("Survey only. Differences and unsupported inputs are recorded, not passes.")
    elif any(row["status"] != "match" for row in rows):
        raise SystemExit("Reference mismatch")


if __name__ == "__main__":
    main()
