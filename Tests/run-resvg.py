#!/usr/bin/env python3
"""Compare SVG renders against pinned resvg inputs and regenerated references."""
import argparse
from copy import deepcopy
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import unicodedata
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / ".build"
SUITE = BUILD / "resvg-test-suite"
URL = "https://github.com/linebender/resvg-test-suite.git"
REV = "d8e064337faf01bc5a9579187a56dbdbe3eacc72"
RESVG_VERSION = "0.51.0"
REDRAW_CASES = json.loads(Path(__file__).with_name("resvg-redraw-cases.json").read_text())
COLOR_DODGE = "painting/mix-blend-mode/color-dodge.svg"
EMOJIS = "text/text/emojis.svg"
JAPANESE_FALLBACK = "text/text/xml-lang=ja.svg"
FONT_SHORTHAND = "text/font/simple-case.svg"
NOTO_BOLD_ITALIC_SHA256 = "871c3129a8ba4dcd6b37949c9931f1087ff0434731e6db15798f00fc98808480"
POINT_SPECULAR = "filters/feSpecularLighting/with-fePointLight.svg"
HSLA_SPECULAR = "filters/feSpecularLighting/lighting-color=hsla.svg"
SPOT_SPECULAR = "filters/feSpecularLighting/with-feSpotLight.svg"
SPOT_SPECULAR_EXPONENT = "filters/feSpecularLighting/with-feSpotLight-and-specular-and-exponent.svg"
SPOT_SPECULAR_CONSTANT = "filters/feSpecularLighting/with-feSpotLight-and-specularConstant=5.svg"
POINT_BOUNDING_BOX = "filters/fePointLight/primitiveUnits=objectBoundingBox.svg"
SPOT_BOUNDING_BOX = "filters/feSpotLight/primitiveUnits=objectBoundingBox.svg"
NEGATIVE_SPOT_FOCUS = "filters/feSpotLight/specularExponent=-10.svg"
ZERO_REFLECTION_EXPONENT = "filters/feSpecularLighting/specularExponent=0.svg"
HIGH_REFLECTION_EXPONENT = "filters/feSpecularLighting/specularExponent=256.svg"
BACKENDS = ("system", "metal")
TEXT_ALPHA_POINTS = {
    "text/textPath/link-to-rect.svg": (197, 95),
    "text/textPath/with-invalid-path-and-xlink-href.svg": (108, 282),
    "text/textPath/with-path-and-xlink-href.svg": (108, 282),
    "text/textPath/with-path.svg": (108, 282),
    "text/font-size-adjust/simple-case.svg": (315, 218),
    "text/text-anchor/coordinates-list.svg": (285, 285),
}
PLACEHOLDER_SHA256 = "131f32bfb5bcdb78b9e97021ee94fa0f6c5cb4564254a15bc02add2cedb168e2"
COINCIDENT_RADIAL = "paint-servers/radialGradient/fr=0.5.svg"
TRANSFORMED_TILE = "filters/feTile/complex-transform.svg"
MARKER_PERCENTAGES = "painting/marker/percent-values.svg"
MARKER_VIEWBOX_MEET = "painting/marker/with-viewBox-1.svg"
MARKER_VIEWBOX_STRETCH = "painting/marker/with-viewBox-2.svg"
MARKER_PLACEHOLDERS = {"painting/marker/target-with-subpaths-2.svg", MARKER_VIEWBOX_MEET}
MARKER_OUTLINES = MARKER_PLACEHOLDERS | {
    "painting/marker/target-with-subpaths-1.svg",
    MARKER_VIEWBOX_STRETCH,
    "painting/marker/marker-on-circle.svg",
    "painting/marker/marker-on-rect.svg",
    "painting/marker/marker-on-rounded-rect.svg",
}
BACKGROUND_INHERIT = "filters/enable-background/inherit.svg"
ICC_FALLBACK = "painting/fill/icc-color.svg"
EXTERNAL_USE = "structure/use/xlink-to-an-external-file.svg"
EXTERNAL_CSS = "structure/style/external-CSS.svg"
ARC_LINE_JOIN = "painting/stroke-linejoin/arcs.svg"
MITER_CLIP = "painting/stroke-linejoin/miter-clip.svg"
SQUARE_POINT_CAPS = "painting/stroke-linecap/zero-length-path-with-square.svg"
LINE_GRADIENT_FALLBACK = "painting/stroke/gradient-with-objectBoundingBox-and-fallback-on-lines.svg"
NEGATIVE_STROKE_WIDTH = "painting/stroke-width/negative.svg"
GRADIENT_UNITS_FALLBACK = "paint-servers/radialGradient/invalid-gradientUnits.svg"
PATTERN_OVERFLOW = "paint-servers/pattern/overflow=visible.svg"
USE_PATTERN_BOUNDS = "painting/context/with-pattern-objectBoundingBox-in-use.svg"
PAINT_SERVER_PLACEHOLDERS = {GRADIENT_UNITS_FALLBACK, PATTERN_OVERFLOW}
PAINT_SERVER_CONTROLS = PAINT_SERVER_PLACEHOLDERS | {USE_PATTERN_BOUNDS}
CONVOLUTION_PLACEHOLDERS = {"filters/feConvolveMatrix/" + case for case in (
    "bias=-0.5.svg", "bias=0.5.svg", "bias=9999.svg", "edgeMode=wrap-with-matrix-larger-than-target.svg",
)}
CONVOLUTION_CONTROLS = CONVOLUTION_PLACEHOLDERS | {"filters/feConvolveMatrix/" + case for case in (
    "divisor=0.svg", "edgeMode=none.svg", "empty-kernelMatrix.svg", "kernelMatrix-with-not-enough-values.svg",
    "kernelMatrix-with-too-many-values.svg", "no-kernelMatrix.svg", "order-with-a-negative-value-1.svg",
    "order-with-a-negative-value-2.svg", "order=0.svg", "targetX=-1.svg", "targetX=3.svg",
)}
REPEATED_FILTER_URL = "filters/filter-functions/two-exact-urls.svg"
FILTER_LIST_CONTROLS = {REPEATED_FILTER_URL, "filters/filter-functions/url-and-grayscale.svg"}
ROOT_FILTER = "filters/filter/on-the-root-svg.svg"
HUGE_GAUSSIAN_BLUR = "filters/feGaussianBlur/huge-stdDeviation.svg"
INTEGER_RGB_FILL = "painting/fill/rgb-int-int-int.svg"
FILTER_REGION_CONTROLS = {"filters/filter/" + name + ".svg" for name in (
    "complex-order-and-xlink-href", "everything-via-xlink-href", "negative-subregion",
    "some-attributes-via-xlink-href", "with-region-and-subregion", "with-subregion-1", "with-subregion-2",
)}
LEGACY_IMAGE_CLIP = "masking/clip/simple-case.svg"
VIEW_BOX_CIRCLE_CLIP = "masking/clipPath/circle-shorthand-with-view-box.svg"
ROOT_VIEW_BOX_CLIP = "masking/clipPath/on-the-root-svg-without-size.svg"
CLIP_GEOMETRY_CONTROLS = {LEGACY_IMAGE_CLIP, VIEW_BOX_CIRCLE_CLIP, ROOT_VIEW_BOX_CLIP}
STRUCTURE_PLACEHOLDERS = {"structure/image/" + name + ".svg" for name in (
    "float-size", "no-height-on-svg", "no-width-on-svg", "no-width-and-height-on-svg",
)} | {"structure/svg/" + name + ".svg" for name in (
    "funcIRI-parsing", "funcIRI-with-invalid-characters", "invalid-id-attribute-1", "invalid-id-attribute-2",
)}
STRUCTURE_CONTROLS = STRUCTURE_PLACEHOLDERS | {"structure/image/url-to-png.svg", "structure/image/url-to-svg.svg"}
REMAINING_FILTER_CONTROLS = {
    "filters/enable-background/with-mask.svg",
    "filters/feColorMatrix/type=saturate-with-a-large-coefficient.svg",
    "filters/feColorMatrix/type=saturate-with-negative-coefficient.svg",
    "filters/feTurbulence/stitchTiles=stitch.svg",
    ROOT_FILTER,
}
NESTED_PATTERN = "paint-servers/pattern/out-of-order-referencing.svg"
PAINT_INPUT_PLACEHOLDERS = {
    "filters/filter/in=FillPaint-on-g-without-children.svg",
    "filters/filter/in=FillPaint-with-gradient.svg",
    "filters/filter/in=FillPaint-with-pattern.svg",
    "filters/filter/in=FillPaint-with-target-on-g.svg",
    "filters/filter/in=FillPaint.svg",
    "filters/filter/in=StrokePaint.svg",
}
TEXT_PLACEHOLDER_CASES = {
    "text/alignment-baseline/after-edge.svg",
    "text/alignment-baseline/baseline.svg",
    "text/alignment-baseline/ideographic.svg",
    "text/alignment-baseline/text-after-edge.svg",
    "text/direction/rtl-with-vertical-writing-mode.svg",
    "text/dominant-baseline/reset-size.svg",
    "text/dominant-baseline/use-script.svg",
    "text/font-size/negative-size.svg",
    "text/letter-spacing/large-negative.svg",
    "text/text/complex-grapheme-split-by-tspan.svg",
    "text/textPath/complex.svg",
    "text/textPath/with-baseline-shift-and-rotate.svg",
    "text/word-spacing/large-negative.svg",
    "text/writing-mode/tb-with-rotate.svg",
    "text/writing-mode/tb-with-rotate-and-underline.svg",
}
EMPTY_FILTER = "filters/filter/no-children.svg"
FALLBACK_PLACEHOLDER_CASES = {
    "masking/mask/recursive-on-child.svg",
    "paint-servers/linearGradient/invalid-gradientTransform.svg",
    "paint-servers/pattern/invalid-patternTransform.svg",
    "paint-servers/radialGradient/fr=-1.svg",
    "paint-servers/radialGradient/invalid-gradientTransform.svg",
    "paint-servers/radialGradient/negative-r.svg",
}
PLACEHOLDER_CASES = TEXT_PLACEHOLDER_CASES | FALLBACK_PLACEHOLDER_CASES | {COINCIDENT_RADIAL, TRANSFORMED_TILE, ICC_FALLBACK}
PLACEHOLDER_CASES |= PAINT_INPUT_PLACEHOLDERS | {ARC_LINE_JOIN, NEGATIVE_STROKE_WIDTH}
PLACEHOLDER_CASES |= MARKER_PLACEHOLDERS
PLACEHOLDER_CASES |= PAINT_SERVER_PLACEHOLDERS
PLACEHOLDER_CASES |= CONVOLUTION_PLACEHOLDERS
PLACEHOLDER_CASES.add(REPEATED_FILTER_URL)
PLACEHOLDER_CASES |= REMAINING_FILTER_CONTROLS
PLACEHOLDER_CASES.add(ROOT_VIEW_BOX_CLIP)
PLACEHOLDER_CASES |= STRUCTURE_PLACEHOLDERS
PLACEHOLDER_CASES.add(INTEGER_RGB_FILL)
FALLBACK_REFERENCE_DIFFERENCES = FALLBACK_PLACEHOLDER_CASES | {
    "filters/filter-functions/one-invalid-url-in-list.svg",
    "filters/filter/invalid-FuncIRI.svg",
    "masking/mask/invalid-FuncIRI.svg",
    "masking/mask/recursive-on-self.svg",
    "painting/fill/invalid-FuncIRI-with-a-currentColor-fallback.svg",
    "painting/fill/invalid-FuncIRI-with-a-fallback-color.svg",
}
FONT_METRIC_GEOMETRY_CASES = {
    "shapes/rect/ex-values.svg",
    "shapes/rect/ic-values.svg",
}
GEOMETRY_REFERENCE_DIFFERENCES = FONT_METRIC_GEOMETRY_CASES | {
    "shapes/rect/vi-and-vb-values.svg",
    "shapes/rect/vmin-and-vmax-values.svg",
    "shapes/rect/vw-and-vh-values.svg",
    "structure/style-attribute/non-presentational-attribute.svg",
    "structure/style/non-presentational-attribute.svg",
    "structure/svg/no-size.svg",
}
COORDINATE_REFERENCE_DIFFERENCES = {
    TRANSFORMED_TILE,
    "filters/feTurbulence/primitiveUnits=objectBoundingBox.svg",
    "filters/filter/subregion-and-primitiveUnits=objectBoundingBox-1.svg",
    "filters/filter/subregion-and-primitiveUnits=objectBoundingBox-2.svg",
    "masking/clipPath/circle-shorthand-with-stroke-box.svg",
    "masking/clipPath/transform-on-clipPath.svg",
    "structure/symbol/with-transform.svg",
}
TEXT_REDRAW_CONTROLS = {
    "text/textPath/with-filter.svg",
    "text/tspan/with-filter.svg",
    "text/writing-mode/inheritance.svg",
    "text/writing-mode/tb.svg",
    "text/writing-mode/tb-rl.svg",
    "text/writing-mode/tb-with-alignment.svg",
    "text/writing-mode/tb-with-dx-on-second-tspan.svg",
}
TEXT_PATH_CONTINUATION_CASES = {
    "text/textPath/mixed-children-1.svg",
    "text/textPath/mixed-children-2.svg",
}
TEXT_EQUIVALENCE_CASES = TEXT_PLACEHOLDER_CASES | TEXT_ALPHA_POINTS.keys() | TEXT_PATH_CONTINUATION_CASES | {
    EMOJIS,
    FONT_SHORTHAND,
    "text/kerning/10percent.svg",
    "text/lengthAdjust/vertical.svg",
    "text/text/compound-emojis-and-coordinates-list.svg",
    "text/text/em-and-ex-coordinates.svg",
}
LIGHTING_EQUIVALENCE_CASES = {
    POINT_SPECULAR, HSLA_SPECULAR, SPOT_SPECULAR, SPOT_SPECULAR_EXPONENT, SPOT_SPECULAR_CONSTANT,
    POINT_BOUNDING_BOX, SPOT_BOUNDING_BOX,
    NEGATIVE_SPOT_FOCUS, ZERO_REFLECTION_EXPONENT, HIGH_REFLECTION_EXPONENT,
}
SMOKE = [
    "filters/enable-background/accumulate-with-new.svg",
    "filters/enable-background/accumulate.svg",
    "filters/enable-background/filter-on-shape.svg",
    "filters/enable-background/new-with-invalid-region-1.svg",
    "filters/enable-background/new-with-invalid-region-2.svg",
    "filters/enable-background/new-with-invalid-region-3.svg",
    "filters/enable-background/new-with-region.svg",
    "filters/enable-background/new.svg",
    "filters/enable-background/shapes-after-filter.svg",
    "filters/enable-background/stop-on-the-first-new-1.svg",
    "filters/enable-background/stop-on-the-first-new-2.svg",
    "filters/enable-background/with-clip-path.svg",
    "filters/enable-background/with-filter-on-the-same-element.svg",
    "filters/enable-background/with-filter.svg",
    "filters/enable-background/with-opacity-1.svg",
    "filters/enable-background/with-opacity-2.svg",
    "filters/enable-background/with-opacity-3.svg",
    "filters/enable-background/with-opacity-4.svg",
    "filters/enable-background/with-transform.svg",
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
    "filters/feColorMatrix/invalid-type.svg",
    "filters/feColorMatrix/type=matrix-with-not-enough-values.svg",
    "filters/feColorMatrix/type=matrix-with-too-many-values.svg",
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
    "filters/feGaussianBlur/negative-stdDeviation.svg",
    "filters/feGaussianBlur/stdDeviation-with-multiple-values.svg",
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
    POINT_BOUNDING_BOX,
    HSLA_SPECULAR,
    ZERO_REFLECTION_EXPONENT,
    HIGH_REFLECTION_EXPONENT,
    "filters/feSpecularLighting/with-feDistantLight.svg",
    SPOT_SPECULAR,
    "filters/feTile/empty-region.svg",
    "filters/feTile/simple-case.svg",
    "filters/feTile/with-region.svg",
    "filters/feTile/with-subregion-1.svg",
    "filters/feTile/with-subregion-2.svg",
    "filters/feTile/with-subregion-3.svg",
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
    SPOT_BOUNDING_BOX,
    NEGATIVE_SPOT_FOCUS,
    "filters/feSpotLight/specularExponent=0.5.svg",
    "filters/feSpotLight/specularExponent=10.svg",
    "filters/feSpotLight/with-all-pointsAt.svg",
    "filters/filter-functions/blur-function-negative-value.svg",
    "filters/filter-functions/blur-function-percent-value.svg",
    "filters/filter-functions/blur-function-two-values.svg",
    "filters/filter-functions/color-adjust-functions-negative.svg",
    "filters/filter-functions/drop-shadow-function-comma-spearated.svg",
    "filters/filter-functions/drop-shadow-function-extra-value.svg",
    "filters/filter-functions/drop-shadow-function-no-values.svg",
    "filters/filter-functions/drop-shadow-function-only-X-offset.svg",
    "filters/filter-functions/drop-shadow-function-percent-values.svg",
    "filters/filter-functions/hue-rotate-function-45.svg",
    "filters/filter-functions/one-invalid-function-in-list.svg",
    "filters/filter-functions/two-drop-shadow-function.svg",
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
    "filters/filter/huge-region.svg",
    "filters/filter/invalid-filterUnits.svg",
    "filters/filter/invalid-primitive-1.svg",
    "filters/filter/invalid-region.svg",
    "filters/filter/invalid-subregion.svg",
    "filters/filter/in=SourceAlpha.svg",
    "filters/filter/invalid-primitive-2.svg",
    "filters/filter/in-to-invalid-1.svg",
    "filters/filter/in-to-invalid-2.svg",
    "filters/filter/in=BackgroundAlpha-with-enable-background.svg",
    "filters/filter/in=BackgroundAlpha.svg",
    "filters/filter/in=BackgroundImage-with-enable-background.svg",
    "filters/filter/in=BackgroundImage.svg",
    "filters/filter/multiple-primitives-4.svg",
    "filters/filter/invalid-xlink-href.svg",
    "filters/filter/on-a-vertical-line.svg",
    "filters/filter/on-an-empty-group-1.svg",
    "filters/filter/on-an-empty-group-2.svg",
    "filters/filter/on-group-with-child-outside-of-canvas.svg",
    "filters/filter/on-zero-sized-shape.svg",
    "filters/filter/path-bbox.svg",
    "filters/filter/recursive-xlink-href.svg",
    "filters/filter/self-recursive-xlink-href.svg",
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
    "masking/clipPath/image-is-not-a-valid-child.svg",
    "masking/clipPath/invalid-FuncIRI.svg",
    "masking/clipPath/recursive-on-child.svg",
    "masking/clipPath/recursive-on-self.svg",
    "masking/clipPath/recursive.svg",
    "masking/clipPath/self-recursive.svg",
    "masking/clipPath/simple-case.svg",
    "masking/clipPath/symbol-via-use-is-not-a-valid-child.svg",
    "masking/clipPath/switch-is-not-a-valid-child.svg",
    "masking/clipPath/with-invalid-child-via-use.svg",
    "painting/display/none-on-clipPath.svg",
    "paint-servers/linearGradient/spreadMethod=reflect.svg",
    "paint-servers/pattern/child-with-invalid-FuncIRI.svg",
    "paint-servers/pattern/invalid-patternUnits-and-patternContentUnits.svg",
    "paint-servers/pattern/missing-height.svg",
    "paint-servers/pattern/missing-width.svg",
    "paint-servers/pattern/nested-objectBoundingBox.svg",
    "paint-servers/pattern/out-of-order-referencing.svg",
    "paint-servers/pattern/patternContentUnits-with-viewBox.svg",
    "paint-servers/pattern/patternContentUnits=objectBoundingBox.svg",
    "paint-servers/pattern/patternUnits=objectBoundingBox-with-percent.svg",
    "paint-servers/pattern/patternUnits=objectBoundingBox.svg",
    "paint-servers/pattern/patternUnits=userSpaceOnUse-with-percent.svg",
    "paint-servers/pattern/recursive-on-child.svg",
    "paint-servers/pattern/self-recursive-on-child.svg",
    "paint-servers/pattern/self-recursive.svg",
    "paint-servers/pattern/simple-case.svg",
    "paint-servers/pattern/with-x-and-y.svg",
    "painting/context/with-pattern-and-transform-in-use.svg",
    "painting/context/with-pattern-in-use.svg",
    "painting/color/recursive-nested-context.svg",
    "painting/context/in-use.svg",
    "painting/context/in-nested-use.svg",
    "painting/context/in-nested-use-and-marker.svg",
    "painting/context/with-gradient-in-use.svg",
    "painting/context/with-gradient-and-gradient-transform.svg",
    "painting/context/with-text.svg",
    "painting/fill-rule/evenodd.svg",
    "painting/image-rendering/on-feImage.svg",
    "painting/image-rendering/optimizeSpeed-on-SVG.svg",
    "painting/image-rendering/optimizeSpeed.svg",
    "painting/marker/invalid-child.svg",
    "painting/marker/marker-with-a-negative-size.svg",
    "painting/marker/recursive-1.svg",
    "painting/marker/recursive-2.svg",
    "painting/marker/recursive-3.svg",
    "painting/marker/recursive-4.svg",
    "painting/marker/recursive-5.svg",
    "painting/marker/the-marker-property.svg",
    "painting/marker/the-marker-property-in-CSS.svg",
    "painting/marker/with-an-image-child.svg",
    "painting/marker/with-invalid-markerUnits.svg",
    "painting/visibility/bbox-impact-1.svg",
    "painting/visibility/bbox-impact-2.svg",
    "painting/visibility/bbox-impact-3.svg",
    "painting/stroke/funcIRI-to-unsupported-element.svg",
    "painting/stroke/gradient-with-objectBoundingBox-and-fallback-on-lines.svg",
    "painting/stroke/gradient-with-objectBoundingBox-on-path-without-a-bbox-1.svg",
    "painting/stroke/gradient-with-objectBoundingBox-on-path-without-a-bbox-2.svg",
    "painting/stroke/gradient-with-objectBoundingBox-on-shape-without-a-bbox.svg",
    "painting/stroke/pattern-with-objectBoundingBox-fallback-on-zero-bbox-shape.svg",
    "painting/stroke/pattern-with-objectBoundingBox-on-zero-bbox-shape.svg",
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
    "shapes/circle/negative-r-attribute.svg",
    "shapes/ellipse/missing-rx-attribute.svg",
    "shapes/ellipse/missing-ry-attribute.svg",
    "shapes/ellipse/negative-rx-and-ry-attributes.svg",
    "shapes/ellipse/negative-rx-attribute.svg",
    "shapes/ellipse/negative-ry-attribute.svg",
    "shapes/ellipse/percent-values-missing-ry.svg",
    "shapes/rect/cap-values.svg",
    "shapes/rect/ch-values.svg",
    "shapes/rect/em-values.svg",
    "shapes/rect/invalid-coordinates.svg",
    "shapes/rect/invalid-length.svg",
    "shapes/rect/lh-values.svg",
    "shapes/rect/negative-height-attribute-processing.svg",
    "shapes/rect/negative-rx-and-ry-attributes-resolving.svg",
    "shapes/rect/negative-rx-attribute-resolving.svg",
    "shapes/rect/negative-ry-attribute-resolving.svg",
    "shapes/rect/negative-width-attribute-processing.svg",
    "shapes/rect/rem-values.svg",
    "shapes/rect/rounded-rect.svg",
    "shapes/rect/rlh-values.svg",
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
    "structure/svg/nested-svg-with-overflow-auto.svg",
    "structure/svg/xmlns-validation.svg",
    "structure/style/invalid-type.svg",
    "painting/overflow/auto-on-marker.svg",
    "structure/switch/comment-as-first-child.svg",
    "structure/switch/display-none-on-child.svg",
    "structure/switch/non-SVG-child.svg",
    "structure/switch/requiredFeatures.svg",
    "structure/switch/simple-case.svg",
    "structure/switch/single-child.svg",
    "structure/switch/systemLanguage.svg",
    "structure/switch/systemLanguage=en-GB.svg",
    "structure/switch/systemLanguage=en-US.svg",
    "structure/switch/systemLanguage=en.svg",
    "structure/switch/systemLanguage=ru-Ru.svg",
    "structure/switch/systemLanguage=ru-en.svg",
    "structure/switch/with-attributes.svg",
    "structure/transform-origin/on-clippath-objectBoundingBox.svg",
    "structure/transform-origin/on-clippath.svg",
    "structure/transform-origin/on-gradient-object-bounding-box.svg",
    "structure/transform-origin/on-gradient-user-space-on-use.svg",
    "structure/transform-origin/on-pattern-object-bounding-box.svg",
    "structure/transform-origin/on-pattern-user-space-on-use.svg",
    "structure/systemLanguage/en-GB.svg",
    "structure/systemLanguage/en-US.svg",
    "structure/systemLanguage/en.svg",
    "structure/systemLanguage/on-clipPath.svg",
    "structure/systemLanguage/on-defs.svg",
    "structure/systemLanguage/on-linearGradient.svg",
    "structure/systemLanguage/on-svg.svg",
    "structure/systemLanguage/on-tspan.svg",
    "structure/systemLanguage/ru-Ru.svg",
    "structure/systemLanguage/ru-en.svg",
    "structure/svg/rect-inside-a-non-SVG-element.svg",
    "structure/use/duplicated-IDs.svg",
    "structure/use/indirect-recursive-1.svg",
    "structure/use/indirect-recursive-2.svg",
    "structure/use/indirect-recursive-3.svg",
    "structure/use/nested-recursive-1.svg",
    "structure/use/nested-recursive-2.svg",
    "structure/use/recursive.svg",
    "structure/use/self-recursive.svg",
    "structure/use/xlink-to-a-child-of-a-non-SVG-element.svg",
    "structure/use/xlink-to-an-invalid-element-1.svg",
    "structure/use/xlink-to-an-invalid-element-2.svg",
    "structure/image/external-png.svg",
    "text/text/simple-case.svg",
    EMOJIS,
    "text/text/compound-emojis.svg",
    JAPANESE_FALLBACK,
    "text/alignment-baseline/two-textPath-with-middle-on-first.svg",
    "text/lengthAdjust/spacingAndGlyphs.svg",
    "text/lengthAdjust/text-on-path.svg",
    "text/lengthAdjust/with-underline.svg",
    "text/text-decoration/with-textLength-on-a-single-character.svg",
    "text/textLength/150-on-tspan.svg",
    "text/textLength/150.svg",
    "text/textLength/40mm.svg",
    "text/textLength/75percent.svg",
    "text/textLength/arabic-with-lengthAdjust.svg",
    "text/textLength/arabic.svg",
    "text/textLength/inherit.svg",
    "text/textLength/negative.svg",
    "text/textLength/on-a-single-tspan.svg",
    "text/textLength/on-text-and-tspan.svg",
    "text/textLength/zero.svg",
    "text/tref/link-to-a-complex-text.svg",
    "text/tref/link-to-a-non-SVG-element.svg",
    "text/tref/link-to-a-non-text-element.svg",
    "text/tref/link-to-an-external-file-element.svg",
    "text/tref/link-to-text.svg",
    "text/tref/nested.svg",
    "text/tref/position-attributes.svg",
    "text/tref/style-attributes.svg",
    "text/tref/with-a-title-child.svg",
    "text/tref/with-text.svg",
    "text/tref/xml-space.svg",
    "painting/display/none-on-tref.svg",
    "text/textPath/simple-case.svg",
    "text/baseline-shift/nested-with-baseline-1.svg",
    "text/baseline-shift/nested-with-baseline-2.svg",
    "text/textPath/method=stretch.svg",
    "text/textPath/writing-mode=tb.svg",
    "text/tspan/outside-the-text.svg",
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
    "text/textPath/link-to-rect.svg",
    "text/textPath/tspan-with-absolute-position.svg",
    "text/textPath/tspan-with-relative-position.svg",
    "text/textPath/two-paths.svg",
    "text/textPath/with-invalid-path-and-xlink-href.svg",
    "text/textPath/with-path-and-xlink-href.svg",
    "text/textPath/with-path.svg",
    # Transparent gradients, mask coverage and compositing.
    "masking/mask/color-interpolation=linearRGB.svg",
    "masking/mask/mask-on-child.svg",
    "masking/mask/mask-type=invalid.svg",
    "masking/mask/mask-type=luminance.svg",
    "masking/mask/maskUnits=objectBoundingBox-with-percent.svg",
    "masking/mask/maskUnits=userSpaceOnUse-with-percent.svg",
    "masking/mask/maskUnits=userSpaceOnUse-with-rect.svg",
    "masking/mask/maskUnits=userSpaceOnUse-with-width-only.svg",
    "masking/mask/maskUnits=userSpaceOnUse-without-rect.svg",
    "masking/mask/on-a-horizontal-line.svg",
    "masking/mask/nested-objectBoundingBox.svg",
    "masking/mask/recursive.svg",
    "masking/mask/self-recursive.svg",
    "masking/mask/simple-case.svg",
    "masking/mask/transform-has-no-effect.svg",
    "masking/mask/transform-on-shape.svg",
    "masking/mask/with-opacity-1.svg",
    "masking/mask/with-opacity-2.svg",
    "paint-servers/linearGradient/attributes-via-xlink-href-from-rect.svg",
    "paint-servers/linearGradient/hsla-color.svg",
    "paint-servers/linearGradient/invalid-gradientUnits.svg",
    "paint-servers/linearGradient/invalid-spreadMethod.svg",
    "paint-servers/linearGradient/invalid-xlink-href.svg",
    "paint-servers/linearGradient/recursive-xlink-href-1.svg",
    "paint-servers/linearGradient/recursive-xlink-href-2.svg",
    "paint-servers/linearGradient/recursive-xlink-href-3.svg",
    "paint-servers/linearGradient/self-recursive-xlink-href.svg",
    "paint-servers/linearGradient/stops-via-xlink-href-from-rect.svg",
    "paint-servers/linearGradient/unresolved-xlink-href.svg",
    "paint-servers/radialGradient/attributes-via-xlink-href-from-rect.svg",
    "paint-servers/radialGradient/fr=0.7.svg",
    "paint-servers/radialGradient/invalid-spreadMethod.svg",
    "paint-servers/radialGradient/recursive-xlink-href.svg",
    "paint-servers/radialGradient/self-recursive-xlink-href.svg",
    "paint-servers/radialGradient/stops-via-xlink-href-from-rect.svg",
    "paint-servers/radialGradient/unresolved-xlink-href.svg",
    "paint-servers/radialGradient/xlink-href-not-to-gradient.svg",
    "paint-servers/stop-opacity/simple-case.svg",
    "paint-servers/stop/hsla-color.svg",
    "paint-servers/stop/invalid-offset-1.svg",
    "paint-servers/stop/invalid-offset-2.svg",
    "paint-servers/stop/stops-with-equal-offset-5.svg",
    "paint-servers/stop/stops-with-equal-offset-6.svg",
    # SVG paint declaration recovery and local paint-server fallback.
    "painting/fill/funcIRI-to-an-unsupported-element.svg",
    "painting/fill/invalid-#RRGGBB-1.svg",
    "painting/fill/invalid-#RRGGBB-2.svg",
    "painting/fill/invalid-#RRGGBB-3.svg",
    "painting/fill/random-value.svg",
    "painting/fill/rgba-0-50percent-0-0.5.svg",
    "painting/opacity/invalid-value-2.svg",
    "painting/paint-order/duplicates.svg",
    "painting/paint-order/invalid.svg",
    "painting/paint-order/stroke-invalid.svg",
    "painting/paint-order/trailing-data.svg",
    "painting/paint-order/on-text.svg",
    "painting/context/with-pattern-on-marker.svg",
    "painting/fill/pattern-on-text.svg",
    "painting/stroke/pattern-on-text.svg",
    "text/text/rotate-with-multiple-values-underline-and-pattern.svg",
    "masking/clipPath/circle-shorthand.svg",
    "masking/clipPath/circle-shorthand-with-stroke-box.svg",
    "masking/clipPath/circle-shorthand-with-view-box.svg",
    "paint-servers/radialGradient/invalid-xlink-href.svg",
    "shapes/path/invalid-transform.svg",
    "structure/image/recursive-1.svg",
    "structure/image/recursive-2.svg",
    EXTERNAL_USE,
    "text/font-size/zero-size-on-parent-1.svg",
    "text/font-size/zero-size.svg",
    "text/font-weight/invalid-number-1.svg",
    "text/kerning/0.svg",
    "text/letter-spacing/filter-bbox.svg",
    "text/letter-spacing/mixed-scripts.svg",
    "text/letter-spacing/on-Arabic.svg",
    "text/text-anchor/invalid-value-on-text.svg",
    "text/text/complex-graphemes-and-coordinates-list.svg",
    "text/text/filter-bbox.svg",
    "text/text/nested.svg",
    "text/text/rotate-with-an-invalid-angle.svg",
    "text/text/rotate-with-multiple-values-and-complex-text.svg",
    "structure/svg/attribute-value-via-ENTITY-reference.svg",
    "structure/svg/elements-via-ENTITY-reference-1.svg",
    "structure/svg/elements-via-ENTITY-reference-2.svg",
    "structure/svg/elements-via-ENTITY-reference-3.svg",
    "structure/svg/negative-size.svg",
    "structure/svg/not-UTF-8-encoding.svg",
    "structure/svg/zero-size.svg",
    "painting/stroke-dasharray/negative-sum.svg",
    "painting/stroke-dasharray/negative-values.svg",
    "painting/stroke-dasharray/zero-sum.svg",
    "painting/stroke-dasharray/comma-ws-separator.svg",
    "painting/stroke-dasharray/em-units.svg",
    "painting/stroke-dasharray/even-count.svg",
    "painting/stroke-dasharray/mm-units.svg",
    "painting/stroke-dasharray/odd-count.svg",
    "painting/stroke-dasharray/on-a-circle.svg",
    "painting/stroke-dasharray/percent-units.svg",
    "painting/stroke-dasharray/ws-separator.svg",
    "painting/stroke-dashoffset/default.svg",
    "painting/stroke-dashoffset/em-units.svg",
    "painting/stroke-dashoffset/mm-units.svg",
    "painting/stroke-dashoffset/negative-value.svg",
    "painting/stroke-dashoffset/percent-units.svg",
    "painting/stroke-dashoffset/px-units.svg",
    "painting/stroke-miterlimit/default.svg",
    "painting/stroke-miterlimit/invalid-value.svg",
    "painting/stroke-miterlimit/valid-value.svg",
    "painting/stroke-miterlimit/value-with-mm.svg",
    "painting/stroke-miterlimit/value-with-percent.svg",
    "painting/isolation/as-property.svg",
    "painting/isolation/isolate.svg",
    "painting/mix-blend-mode/as-property.svg",
    "painting/mix-blend-mode/color-burn.svg",
    COLOR_DODGE,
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
    if len(names) != 1679 or not REDRAW_CASES.keys() <= set(names):
        raise SystemExit("Incomplete SVG fixture set")
    return names


BACKGROUND_INPUTS = {
    "accumulate-with-new": ("g3", ("rect1",)),
    "filter-on-shape": ("rect2", ("rect1",)),
    "new": ("g2", ("rect1",)),
    "shapes-after-filter": ("g3", ("rect1",)),
    "stop-on-the-first-new-1": ("g2", ("rect2",)),
    "stop-on-the-first-new-2": ("g3", ("rect3",)),
    "with-clip-path": ("g3", ("rect2",)),
    "with-filter-on-the-same-element": ("g1", ()),
    "with-filter": ("g3", ("rect1", "rect2")),
    "with-opacity-1": ("g3", ("rect1", "rect2")),
    "with-opacity-2": ("g3", ("rect1", "rect2")),
    "with-opacity-3": ("g3", ("rect1", "rect2")),
    "with-opacity-4": ("g4", ("rect1", "rect2")),
    "with-transform": ("g3", ("rect2",)),
    "in=BackgroundAlpha-with-enable-background": ("g2", ("rect1",)),
    "in=BackgroundAlpha": ("rect2", ("rect1",)),
    "in=BackgroundImage-with-enable-background": ("g2", ("rect1",)),
}
FRAME = '<rect x="1" y="1" width="198" height="198" fill="none" stroke="black"/>'
OUTLINE = '<rect x="40" y="40" width="120" height="120" fill="none" stroke="black"/>'
# A horizontal minimum on the radial ramp selects the closest point to
# x=100 within x±10. The two lobes meet a vertical ramp over [90,110].
MORPHOLOGY = """
<defs>
  <radialGradient id="left" gradientUnits="userSpaceOnUse" cx="90" cy="100" r="80">
    <stop offset="0" stop-color="seagreen"/><stop offset="1" stop-color="white"/>
  </radialGradient>
  <radialGradient id="right" gradientUnits="userSpaceOnUse" cx="110" cy="100" r="80">
    <stop offset="0" stop-color="seagreen"/><stop offset="1" stop-color="white"/>
  </radialGradient>
  <linearGradient id="middle" gradientUnits="userSpaceOnUse" x1="0" y1="20" x2="0" y2="180">
    <stop offset="0" stop-color="white"/><stop offset=".5" stop-color="seagreen"/>
    <stop offset="1" stop-color="white"/>
  </linearGradient>
</defs>
<rect x="30" y="20" width="60" height="160" fill="url(#left)"/>
<rect x="90" y="20" width="20" height="160" fill="url(#middle)"/>
<rect x="110" y="20" width="60" height="160" fill="url(#right)"/>
"""
EXPLICIT_SHAPES = {
    "filters/feImage/recursive-links-1.svg": OUTLINE,
    "filters/feImage/recursive-links-2.svg": OUTLINE,
    "filters/feImage/self-recursive.svg": "",
    "filters/feMorphology/radius=10-0.svg": MORPHOLOGY,
    "filters/feTurbulence/numOctaves=-1.svg": "",

    "masking/clipPath/circle-shorthand.svg": '<circle cx="100" cy="100" r="80" fill="green"/>',
    "painting/fill/rgba-0-127-0-50percent.svg":
        '<rect x="20" y="20" width="160" height="160" fill="#007f00" fill-opacity=".5"/>',
    "painting/fill/valid-FuncIRI-with-a-fallback-ICC-color.svg":
        '<linearGradient id="g"><stop offset="0" stop-color="white"/><stop offset="1" stop-color="black"/></linearGradient>'
        '<rect x="20" y="20" width="160" height="160" fill="url(#g)"/>',
}


def green_square(origin, size):
    return f'<rect x="{origin}" y="{origin}" width="{size}" height="{size}" fill="green"/>'


# Noto Sans zero advance 572/1000 em, root 32 px, quarter millimetres at 96 dpi.
EXPLICIT_SHAPES.update({
    "shapes/rect/ch-values.svg": green_square(32 * .572, 9 * 32 * .572),
    "shapes/rect/rem-values.svg": green_square(32, 4.3 * 32),
    "shapes/rect/q-values.svg": green_square(30 * 96 / 101.6, 150 * 96 / 101.6),
})
BACKGROUND_CONTROLS = {
    ("filters/filter/" if stem.startswith("in=") else "filters/enable-background/") + stem + ".svg"
    for stem in BACKGROUND_INPUTS
}
NORMAL_CONTROLS = {
    "filters/feDiffuseLighting/complex-transform.svg",
    "filters/feDiffuseLighting/lighting-color=currentColor.svg",
    "filters/feDiffuseLighting/lighting-color=inherit.svg",
    "filters/feDiffuseLighting/lighting-color=seagreen.svg",
    "filters/feDiffuseLighting/linearRGB-color-interpolation.svg",
    "filters/feDiffuseLighting/multiple-light-sources.svg",
    "filters/feDiffuseLighting/single-light-source-with-comment.svg",
    "filters/feDiffuseLighting/single-light-source-with-desc.svg",
    "filters/feDiffuseLighting/single-light-source-with-invalid-child.svg",
    "filters/feDiffuseLighting/single-light-source-with-title-and-desc.svg",
    "filters/feDiffuseLighting/single-light-source-with-title.svg",
    "filters/feDiffuseLighting/single-light-source.svg",
    "filters/feDiffuseLighting/surfaceScale=-10.svg",
    "filters/feDiffuseLighting/surfaceScale=5.svg",
    "filters/feSpecularLighting/with-feDistantLight.svg",
    "filters/feSpotLight/custom-attributes.svg",
}
EXPLICIT_CONTROLS = BACKGROUND_CONTROLS | NORMAL_CONTROLS | EXPLICIT_SHAPES.keys()
KNOWN_LIMITS = json.loads(Path(__file__).with_name("resvg-known-limits.json").read_text())


def explicit_control(case, source, width):
    if case in EXPLICIT_SHAPES:
        return ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 200">'
                + EXPLICIT_SHAPES[case] + FRAME + '</svg>')
    svg = "{http://www.w3.org/2000/svg}"
    root = ET.parse(source).getroot()
    if case in NORMAL_CONTROLS:
        # resvg measures the normal in user units. Convert the 200-unit
        # fixture's raster-relative slope without changing its light.
        light = next(node for node in root.iter()
                     if node.tag in (svg + "feDiffuseLighting", svg + "feSpecularLighting"))
        light.set("surfaceScale", str(float(light.get("surfaceScale", "1")) * 200 / width))
    else:
        # Select only siblings visible to this backdrop, before ancestor
        # opacity/blur. BackgroundAlpha is the same silhouette in black.
        stem = Path(case).stem
        target_id, inputs = BACKGROUND_INPUTS[stem]
        nodes = {node.get("id"): node for node in root.iter() if "id" in node.attrib}
        target = nodes[target_id]
        parent = next(node for node in root.iter() if target in node)
        group = ET.Element(svg + "g", {k: v for k, v in target.attrib.items()
                                       if k in ("opacity", "clip-path", "transform")})
        for key in inputs:
            rect = deepcopy(nodes[key])
            del rect.attrib["id"]
            rect.set("x", str(float(rect.get("x")) + 100))
            if stem.startswith("in=BackgroundAlpha"):
                rect.set("fill", "black")
            group.append(rect)
        effect = nodes["filter1"]
        effect.remove(effect.find(svg + "feOffset"))
        if len(effect):
            group.set("filter", "url(#filter1)")
        else:
            root.remove(effect)
        parent[list(parent).index(target)] = group
    return ET.tostring(root, encoding="unicode")


def redraw_references(executable, selected, directory):
    cases = sorted(REDRAW_CASES.keys() & set(selected))
    if not cases:
        return {}, {}
    executable = executable or shutil.which("resvg")
    if executable is None:
        raise SystemExit(f"Install resvg {RESVG_VERSION} or pass --resvg PATH to regenerate reference images.")
    executable = Path(executable).resolve()
    try:
        version = subprocess.check_output([executable, "--version"], text=True, timeout=10).strip()
    except (OSError, subprocess.SubprocessError) as error:
        raise SystemExit(f"Could not run resvg at {executable}: {error}") from error
    if version.removeprefix("resvg ") != RESVG_VERSION:
        raise SystemExit(f"Expected resvg {RESVG_VERSION}, got {version!r} from {executable}")

    def render(case, control=False):
        entry = REDRAW_CASES[case]
        width, height = entry["width"], entry["height"]
        source = SUITE / "tests" / case
        target = ((directory / "controls" if control else directory) / case).with_suffix(".png")
        target.parent.mkdir(parents=True, exist_ok=True)
        if control:
            xml = explicit_control(case, source, width)
            source = target.with_suffix(".svg")
            source.write_text(xml)
        try:
            result = subprocess.run([
                executable, "--width", str(width), "--height", str(height),
                "--skip-system-fonts", "--use-fonts-dir", SUITE / "fonts",
                "--font-family", "Noto Sans", "--serif-family", "Noto Serif",
                "--sans-serif-family", "Noto Sans", "--monospace-family", "Noto Mono",
                source, target,
            ], capture_output=True, text=True, timeout=60)
            if result.returncode:
                raise ValueError(result.stderr.strip() or f"exit {result.returncode}")
            with target.open("rb") as image:
                header = image.read(24)
            expected = b"\x89PNG\r\n\x1a\n" + struct.pack(">I4sII", 13, b"IHDR", width, height)
            if header != expected:
                raise ValueError(f"expected a {width} × {height} PNG")
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            raise SystemExit(f"resvg {RESVG_VERSION} could not redraw {case}: {error}") from error
        return case, str(target), result.stderr.strip()

    with ThreadPoolExecutor(max_workers=4) as workers:
        generated = list(workers.map(render, cases))
        list(workers.map(lambda case: render(case, True), sorted(set(cases) & EXPLICIT_CONTROLS)))
    return ({case: path for case, path, _ in generated},
            {case: message for case, _, message in generated if message})


def summarize(rows):
    by_case = {}
    for row in rows:
        by_case.setdefault(row["name"], {})[row["backend"]] = row["status"]
    groups = {}
    for name, results in by_case.items():
        pair = results.get("system", "missing") + "/" + results.get("metal", "missing")
        groups.setdefault(name.split("/")[0], Counter())[pair] += 1
    return groups


def font_profile(fonts):
    names = sorted(unicodedata.normalize("NFC", font.name).casefold() for font in fonts)
    if not names:
        return "suite-default"
    if names == sorted(["pingfang.ttc", "ヒラギノ角ゴシック w3.ttc"]):
        return "apple-cjk"
    if names == ["notosans-bolditalic.ttf"]:
        digest = hashlib.sha256()
        with fonts[0].open("rb") as file:
            for chunk in iter(lambda: file.read(1 << 20), b""):
                digest.update(chunk)
        if digest.hexdigest() == NOTO_BOLD_ITALIC_SHA256:
            return "noto-bold-italic"
    return "custom"


# Check actual alpha independently of the raw reference-image verdict.
# Each probe is (x, y, minimum alpha, maximum alpha) in the 500 × 500 image.
STROKE_ALPHA_PROBES = {
    # Interior of the arc join, then a sample painted only by the old miter.
    ARC_LINE_JOIN: [(346, 130, 250, 255), (346, 128, 0, 1)],
    # A pixel between the bevel and the cut, then a pixel past the cut.
    MITER_CLIP: [(328, 131, 250, 255), (337, 131, 0, 1)],
    SQUARE_POINT_CAPS: [(229, 151, 255, 255), (250, 142, 0, 0)],
    LINE_GRADIENT_FALLBACK: [(250, 100, 255, 255), (150, 250, 255, 255), (240, 100, 0, 0)],
    NEGATIVE_STROKE_WIDTH: [(100, 150, 255, 255), (105, 150, 0, 0)],
}
MARKER_ALPHA_PROBES = {
    MARKER_VIEWBOX_MEET: [(250, 20, 190, 192), (250, 10, 0, 0)],
    MARKER_VIEWBOX_STRETCH: [(250, 28, 190, 192), (250, 24, 0, 0)],
    "painting/marker/marker-on-circle.svg": [(453, 252, 238, 240)],
    "painting/marker/marker-on-rect.svg": [(50, 40, 238, 240)],
    "painting/marker/marker-on-rounded-rect.svg": [(88, 40, 238, 240)],
}
ROOT_FILTER_ALPHA_PROBES = {
    # A 2.5 px stroke and a half-plane blurred with a 10 px standard deviation.
    ROOT_FILTER: [(250, 2, 24, 26), (250, 49, 121, 124), (250, 250, 255, 255)],
}
CLIP_MASK_ALPHA_PROBES = {
    # The PNG spans [50, 450) on each device axis.
    LEGACY_IMAGE_CLIP: [(60, 60, 255, 255), (446, 250, 255, 255), (460, 250, 0, 0)],
    VIEW_BOX_CIRCLE_CLIP: [(250, 250, 255, 255), (65, 95, 255, 255), (52, 52, 0, 0)],
    ROOT_VIEW_BOX_CLIP: [(250, 250, 255, 255), (250, 50, 255, 255), (250, 2, 0, 0), (250, 450, 0, 0)],
    # These samples fall inside the stroked rim and just beyond the clip.
    "masking/clipPath/circle-shorthand-with-stroke-box.svg": [(420, 250, 255, 255), (430, 250, 0, 0)],
    "masking/clipPath/transform-on-clipPath.svg": [(250, 250, 0, 0), (250, 2, 255, 255)],
    "masking/mask/invalid-FuncIRI.svg": [(250, 250, 0, 0), (150, 150, 0, 0), (250, 2, 255, 255)],
    # At a normalized gradient position t, luminance times opacity is t(1-t).
    # The child cycle multiplies two horizontal masks. The self cycle uses one of each axis.
    "masking/mask/recursive-on-child.svg": [(250, 180, 15, 17), (250, 320, 15, 17), (150, 180, 8, 10), (250, 250, 0, 0)],
    "masking/mask/recursive-on-self.svg": [(250, 250, 15, 17), (110, 250, 7, 9), (250, 110, 7, 9), (250, 60, 1, 3)],
}
FILTER_ALPHA_PROBES = {
    **STROKE_ALPHA_PROBES,
    **MARKER_ALPHA_PROBES,
    **ROOT_FILTER_ALPHA_PROBES,
    **CLIP_MASK_ALPHA_PROBES,
    INTEGER_RGB_FILL: [(49, 250, 0, 0), (50, 250, 255, 255), (250, 250, 255, 255),
                       (449, 250, 255, 255), (450, 250, 0, 0)],
    "filters/feConvolveMatrix/edgeMode=none.svg": [(126, 126, 218, 222), (250, 250, 189, 193)],
    POINT_SPECULAR: [(250, 250, 255, 255), (220, 210, 188, 202), (150, 150, 38, 55), (7, 250, 0, 0)],
    HSLA_SPECULAR: [(250, 250, 255, 255), (220, 210, 176, 185), (150, 150, 36, 51), (7, 250, 0, 0)],
    SPOT_SPECULAR_EXPONENT: [(250, 250, 79, 83), (400, 400, 0, 0), (200, 140, 28, 34)],
    SPOT_SPECULAR_CONSTANT: [(250, 250, 255, 255), (400, 400, 0, 0), (380, 160, 221, 227)],
    "filters/filter/complex-order-and-xlink-href.svg": [(250, 250, 255, 255), (20, 20, 0, 0)],
    "filters/filter/everything-via-xlink-href.svg": [(250, 250, 255, 255), (110, 110, 0, 0), (400, 400, 210, 214)],
    "filters/filter/negative-subregion.svg": [(250, 250, 255, 255), (353, 250, 255, 255), (356, 250, 0, 0)],
    "filters/filter/some-attributes-via-xlink-href.svg": [(250, 250, 255, 255), (110, 110, 0, 0), (400, 400, 210, 214)],
    "filters/filter/subregion-and-primitiveUnits=objectBoundingBox-1.svg": [(150, 150, 255, 255), (220, 210, 0, 0)],
    "filters/filter/subregion-and-primitiveUnits=objectBoundingBox-2.svg": [(150, 150, 255, 255), (220, 210, 0, 0)],
    "filters/filter/with-region-and-subregion.svg": [(250, 250, 255, 255), (110, 110, 0, 0), (126, 126, 151, 155),
                                                   (373, 250, 255, 255), (374, 250, 0, 0)],
    "filters/filter/with-subregion-1.svg": [(150, 150, 255, 255), (200, 99, 0, 0), (200, 224, 255, 255), (200, 226, 0, 0),
                                          (262, 150, 126, 130)],
    "filters/filter/with-subregion-2.svg": [(150, 150, 255, 255), (258, 250, 255, 255), (262, 250, 0, 0)],
    **{name: [(10, 10, 0, 0), (x, y, 255, 255)] for name, (x, y) in TEXT_ALPHA_POINTS.items()},
}
WHITE_MATTE_CASES = {
    "masking/clipPath/circle-shorthand-with-stroke-box.svg",
    "masking/clipPath/circle-shorthand-with-view-box.svg",
    EXTERNAL_USE,
} | (FILTER_ALPHA_PROBES.keys() - STROKE_ALPHA_PROBES.keys() - MARKER_ALPHA_PROBES.keys()
     - ROOT_FILTER_ALPHA_PROBES.keys() - CLIP_MASK_ALPHA_PROBES.keys() - {HSLA_SPECULAR, INTEGER_RGB_FILL})


def expected_pixel_status(case, backend, text_backend, profile):
    if case in REDRAW_CASES:
        return "difference" if "difference" in REDRAW_CASES[case] else "match"
    if profile == "suite-default" and case in TEXT_EQUIVALENCE_CASES:
        if case in TEXT_PATH_CONTINUATION_CASES or case == EMOJIS:
            return "match"
        return "difference"
    if case in WHITE_MATTE_CASES or case in FALLBACK_REFERENCE_DIFFERENCES or case in {HSLA_SPECULAR, COINCIDENT_RADIAL}:
        return "difference"
    if case in GEOMETRY_REFERENCE_DIFFERENCES and (profile == "suite-default" or case not in FONT_METRIC_GEOMETRY_CASES):
        return "difference"
    if (case in COORDINATE_REFERENCE_DIFFERENCES or case in PAINT_INPUT_PLACEHOLDERS or case in MARKER_PLACEHOLDERS
            or case in PAINT_SERVER_CONTROLS or case in CONVOLUTION_CONTROLS or case in FILTER_LIST_CONTROLS
            or case in REMAINING_FILTER_CONTROLS or case in CLIP_GEOMETRY_CONTROLS or case in STRUCTURE_CONTROLS
            or case in {BACKGROUND_INHERIT, ICC_FALLBACK, ARC_LINE_JOIN, NEGATIVE_STROKE_WIDTH,
                        HUGE_GAUSSIAN_BLUR, INTEGER_RGB_FILL}):
        return "difference"
    if case == JAPANESE_FALLBACK and text_backend == "harfbuzz" and profile == "suite-default":
        return "difference"
    if case == FONT_SHORTHAND and text_backend == "harfbuzz" and profile == "noto-bold-italic":
        return "difference"
    return "match"


def equivalent_cases(text_backend, profile):
    shared = LIGHTING_EQUIVALENCE_CASES | FALLBACK_REFERENCE_DIFFERENCES | {COINCIDENT_RADIAL, EMPTY_FILTER}
    shared |= GEOMETRY_REFERENCE_DIFFERENCES - FONT_METRIC_GEOMETRY_CASES
    shared |= COORDINATE_REFERENCE_DIFFERENCES | {MARKER_PERCENTAGES}
    shared |= CLIP_GEOMETRY_CONTROLS
    shared |= STRUCTURE_CONTROLS
    shared |= PAINT_INPUT_PLACEHOLDERS
    shared |= {BACKGROUND_INHERIT, ICC_FALLBACK, EXTERNAL_USE, EXTERNAL_CSS, COLOR_DODGE}
    shared |= STROKE_ALPHA_PROBES.keys()
    shared |= MARKER_OUTLINES
    shared |= PAINT_SERVER_CONTROLS | CONVOLUTION_CONTROLS | FILTER_LIST_CONTROLS | REMAINING_FILTER_CONTROLS
    shared |= FILTER_REGION_CONTROLS | {HUGE_GAUSSIAN_BLUR, INTEGER_RGB_FILL}
    shared.add(NESTED_PATTERN)
    shared |= EXPLICIT_CONTROLS
    if profile != "suite-default":
        shared.discard("shapes/rect/ch-values.svg")
    if text_backend == "harfbuzz" and profile in {"suite-default", "apple-cjk"}:
        shared.add(JAPANESE_FALLBACK)
    if profile == "suite-default":
        return shared | TEXT_EQUIVALENCE_CASES | FONT_METRIC_GEOMETRY_CASES | TEXT_REDRAW_CONTROLS
    if text_backend == "harfbuzz" and profile == "noto-bold-italic":
        return shared | {FONT_SHORTHAND}
    return shared


def check_known_limits(rows, profile):
    for row in rows:
        name = row["name"]
        if profile != "suite-default" or row.get("expectedStatus") != "difference":
            continue
        limits = KNOWN_LIMITS.get(name, {}).get(row["backend"])
        # Stage 284 metrics, in (mean absolute channel error, outlier fraction)
        # order. Never replace the raw pixel verdict with a baseline match.
        if not limits or len(limits) != 2 or not all(
            isinstance(row.get(key), (int, float)) and 0 <= row[key] <= limit
            for key, limit in zip(("mean", "outliers"), limits)
        ):
            row["acceptance"] = "unexpected"
            row["metricRegression"] = True
            row["metricLimits"] = limits


def annotate_acceptance(rows, selected, text_backend, profile, survey):
    known_cases = {EMOJIS, JAPANESE_FALLBACK} | WHITE_MATTE_CASES
    equivalents = equivalent_cases(text_backend, profile)
    acceptance = Counter()
    for row in rows:
        name, backend = row["name"], row["backend"]
        redraw = REDRAW_CASES.get(name)
        if redraw:
            row["referenceKind"] = "resvg-redraw"
            if "difference" in redraw:
                row["referenceDifference"] = redraw["difference"]
        elif name in PLACEHOLDER_CASES:
            row["referenceKind"] = "placeholder"
        if name not in selected or backend not in BACKENDS:
            verdict = "unexpected"
        elif survey and not redraw and name not in known_cases and name not in equivalents and name not in SMOKE:
            verdict = "unclassified"
        else:
            expected = expected_pixel_status(name, backend, text_backend, profile)
            row["expectedStatus"] = expected
            matte_mismatch = not redraw and name in WHITE_MATTE_CASES and (
                row.get("meanOnWhite", float("inf")) >= 3 or row.get("outliersOnWhite", float("inf")) >= 0.055
            )
            probes = FILTER_ALPHA_PROBES.get(name, [])
            alpha = row.get("filterAlphaSamples", [])
            alpha_mismatch = len(alpha) != len(probes) or any(
                not minimum <= value <= maximum for (_, _, minimum, maximum), value in zip(probes, alpha)
            )
            if not redraw and name in TEXT_ALPHA_POINTS:
                alpha_mismatch |= row.get("referenceAlphaSamples") != [255] * len(probes)
            equivalent_mismatch = name in equivalents and row.get("equivalentPixels") is not True
            if row["status"] != expected or matte_mismatch or alpha_mismatch or equivalent_mismatch:
                verdict = "unexpected"
            else:
                verdict = "knownDifference" if expected == "difference" else "match"
        row["acceptance"] = verdict
        acceptance[verdict] += 1
    return acceptance


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fetch", action="store_true", help="download missing fixtures at the pinned revision")
    parser.add_argument("--ipad", metavar="UDID", help="run on this iPad simulator instead of macOS")
    parser.add_argument("--survey", action="store_true", help="report all differences without enforcing pixel matches")
    parser.add_argument("--prefix", help="select by case path prefix relative to tests/ (default: smoke, or all in survey)")
    parser.add_argument("--resvg", type=Path,
                        help=f"path to the resvg {RESVG_VERSION} executable (default: search PATH)")
    parser.add_argument("--text-backend", choices=["harfbuzz"], default="harfbuzz")
    parser.add_argument("--font", type=Path, action="append", default=[],
                        help="include a local TTF, OTF, TTC or OTC font file (repeatable)")
    args = parser.parse_args()
    fonts = []
    for path in args.font:
        try:
            font = path.resolve(strict=True)
            is_file = font.is_file()
        except (OSError, RuntimeError) as error:
            parser.error(f"--font cannot resolve {path}: {error}")
        if not is_file or font.suffix.lower() not in {".ttf", ".otf", ".ttc", ".otc"}:
            parser.error(f"--font requires a local TTF, OTF, TTC or OTC file: {path}")
        fonts.append(font)
    names = fixtures(args.fetch)
    profile = font_profile(fonts)
    equivalents = equivalent_cases(args.text_backend, profile)
    strict = equivalents | FILTER_ALPHA_PROBES.keys() | REDRAW_CASES.keys()
    selected = names if args.survey else SMOKE + sorted(strict - set(SMOKE))
    if args.prefix is not None:
        selected = [name for name in names if name.startswith(args.prefix)]
    if not selected or not set(selected).issubset(names):
        raise SystemExit("Empty or invalid case selection")
    fixed = set(selected) - REDRAW_CASES.keys()
    if any(not (SUITE / "tests" / case).with_suffix(".png").is_file() for case in fixed):
        raise SystemExit("Incomplete fixed SVG/PNG pairs")
    for case in sorted(PLACEHOLDER_CASES & fixed):
        png = (SUITE / "tests" / case).with_suffix(".png")
        if hashlib.sha256(png.read_bytes()).hexdigest() != PLACEHOLDER_SHA256:
            raise SystemExit(f"Placeholder reference changed: {case}")

    platform = "ipad" if args.ipad else "mac"
    folder = Path(tempfile.mkdtemp(prefix=f"resvg-{platform}-", dir=BUILD))
    manifest = folder / "manifest.json"
    references, diagnostics = redraw_references(args.resvg, selected, folder / "redraw")
    expectations = {}
    for case in selected:
        differences = {backend: expected_pixel_status(case, backend, args.text_backend, profile)
                       for backend in BACKENDS}
        if "difference" in differences.values():
            expectations[case] = differences
    manifest.write_text(json.dumps(dict(root=str(SUITE), cases=selected, survey=args.survey,
                                         referenceImages=references,
                                         controlImages={case: str((folder / "redraw" / "controls" / case).with_suffix(".png"))
                                                        for case in EXPLICIT_CONTROLS & equivalents & set(selected)},
                                         textBackend=args.text_backend, fontProfile=profile,
                                         fontFiles=[str(font) for font in fonts],
                                         equivalentCases=sorted(equivalents.intersection(selected)),
                                         whiteMatteCases=sorted(WHITE_MATTE_CASES & fixed),
                                         filterAlphaProbes={
                                             name: [dict(x=x, y=y, minimum=minimum, maximum=maximum)
                                                    for x, y, minimum, maximum in FILTER_ALPHA_PROBES[name]]
                                             for name in selected if name in FILTER_ALPHA_PROBES
                                         },
                                         expectedStatuses=expectations)))
    if args.ipad:
        cmd = ["xcodebuild", "-scheme", "MVG-Package", "-configuration", "Release", "ENABLE_TESTABILITY=YES",
               "-destination", f"platform=iOS Simulator,id={args.ipad}",
               "-derivedDataPath", str(BUILD / "DerivedData/MVGResvg"), "-jobs", "6", "test",
               "-only-testing:SVGRendererTests/ResvgSuiteTests"]
    else:
        cmd = ["swift", "test", "--scratch-path", str(BUILD / "MVGResvg"), "-c", "release",
               "--filter", "ResvgSuiteTests"]
    log = folder / "run.log"
    print(f"{platform} | {len(selected)} cases | {log}", flush=True)
    env = os.environ.copy()
    env["TEST_RUNNER_MVG_RESVG_MANIFEST" if args.ipad else "MVG_RESVG_MANIFEST"] = str(manifest)
    with log.open("w") as output:
        run = subprocess.run(cmd, cwd=ROOT / "Libraries/MVG", env=env, stdout=output, stderr=subprocess.STDOUT)
    rows, unavailable_fonts = [], []
    for line in log.read_text(errors="replace").splitlines():
        if "RESVG_RESULT " in line:
            rows.append(json.loads(line.split("RESVG_RESULT ", 1)[1]))
        elif "RESVG_FONT_UNAVAILABLE " in line:
            unavailable_fonts.append(line.split("RESVG_FONT_UNAVAILABLE ", 1)[1])
    actual = Counter((row["name"], row["backend"]) for row in rows)
    expected = Counter((name, backend) for name in selected for backend in BACKENDS)
    counts = {api: Counter(row["status"] for row in rows if row["backend"] == api) for api in BACKENDS}
    annotate_acceptance(rows, set(selected), args.text_backend, profile, args.survey)
    check_known_limits(rows, profile)
    acceptance = Counter(row["acceptance"] for row in rows)
    complete = actual == expected
    passed = complete and run.returncode == 0 and acceptance["unexpected"] == 0
    report = dict(revision=REV, platform=platform, simulator=args.ipad, textBackend=args.text_backend,
                  fontProfile=profile, survey=args.survey, counts=counts, acceptanceCounts=acceptance,
                  redrawVersion=RESVG_VERSION if references else None,
                  redrawCount=len(references), redrawDiagnostics=diagnostics,
                  byCategorySystemMetal=summarize(rows), unavailableFonts=unavailable_fonts,
                  extraFonts=[font.name for font in fonts], complete=complete,
                  strictPassed=None if args.survey else passed, exitCode=run.returncode, results=rows)
    (folder / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(counts), "unavailable fonts:", unavailable_fonts)
    print(f"{args.text_backend} / {profile} | acceptance {json.dumps(acceptance)}")
    if not complete or run.returncode:
        raise SystemExit(f"Failed or incomplete run. See {log}")
    if args.survey:
        print("Survey only. Pixel results and acceptance classifications are recorded separately.")
    elif not passed:
        raise SystemExit("Unexpected reference comparison status")


if __name__ == "__main__":
    main()
