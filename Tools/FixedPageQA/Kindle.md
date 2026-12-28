# Native Kindle reading on macOS

2026-12-28 · macOS 27.3.1 arm64 · Release · baseline `dffd107a`

## Original files

The local iCloud Books collection supplied 28 AZW3 files, four dual-format MOBI
files with KF8 content and eight MOBI6 files. The native scanner opened each
original with `KindleContainer`, selected the reflow publication via `usesKF8`
and recorded `parsedChapter(at:).text.length` for the first 22 spine items or
the entire book if shorter. All 40 opened in both runs (783 items per run).
The window test uses byte-identical local copies, an isolated library and the
original file URL for the session. No EPUB export or conversion is involved.

## Lost MOBI6 sections

The old splitter left a closing page-break tag at the beginning of the next
HTML fragment. The parser could return an empty chapter. The fix consumes
a matching end tag separated only by ASCII whitespace and preserves the
opening byte offset used in spine identifiers.

We repeated the comparison over **all 453 items** in the eight MOBI6 books.
43 previously empty items gained 925,736 UTF-16 units. No previously
nonempty item changed length. Length equality does not prove text identity.
14 items still have zero text, which can include image-only pages and empty
boundaries. This check alone cannot classify them as correct or defective.

| MOBI6 title | Items with restored text |
| --- | ---: |
| 国富论 | 17 |
| Practical SQL | 1 |
| 14 Habits of Highly Productive Developers | 7 |
| The Master Money Blueprint | 4 |
| What's Your Problem? | 14 |

The two synthetic tests cover paired and self-closing tags, case, whitespace,
nonempty elements, UTF-8 byte offsets and a filepos target inside the closing tag.
Both passed with `swift test --package-path Libraries/EBook --filter KindlePageBreakTests`.

## Window checks

A test-only entry point hosted the production `EBookSession.readingSurface`
in an AppKit window. Single column, 760 × 900 points at 2×, instant page
turns, HarfBuzz and the default non-EPUB system renderer (Metal disabled).
The probe checks the native publication type and absence of an EPUB revision.
It invokes session navigation directly, without simulating mouse gestures.
ScreenCaptureKit captured only the test window on opening, jumping to a text
section, moving forward and moving back. The comparison excluded the 64-pixel
title bar. These are sample checks, not a visual review of every page.

In *14 Habits*, the old build displayed the contents but section 2 opened
blank, moved to another blank section and returned blank. With the fix,
section 2 contains 23,727 UTF-16 units and nine pages. The first two pages
showed different English text and navigating back restored the first page.
In *国富论*, section 8 recovered 30,215 units across 48 pages, including
the illustrated portrait on the second page.

| Original | Native format | Section (zero-based) | Pages | Changed pixels forward | Changed pixels back vs. initial section page |
| --- | --- | ---: | ---: | ---: | ---: |
| 历史深处的民国壹晚清 | AZW3 KF8 | 5 | 32 | 256662 | 0 |
| Financially Forward | AZW3 KF8 | 5 | 6 | 392817 | 0 |
| 大明王朝的七张面孔 | Hybrid MOBI KF8 | 4 | 14 | 257471 | 0 |
| 国富论 | MOBI6 | 8 | 48 | 425610 | 0 |
| 14 Habits of Highly Productive Developers | MOBI6 | 2 | 9 | 317191 | 0 |
| Automate the Boring Stuff with Python | MOBI6 | 8 | 13 | 295992 | 0 |
| Practical SQL | MOBI6 | 7 | 3 | 329829 | 0 |
| The Master Money Blueprint | MOBI6 | 3 | 28 | 307865 | 0 |

## Reproduction

From a committed checkout with the local signing configuration, package cache,
sibling kernstride checkout and macOS screen capture access, run the following
with an absolute path to a local original. Choose a multi-page text section
or omit KINDLE_SECTION to probe the first long section.

```sh
swift test --package-path Libraries/EBook --filter 'ContainerTests|KindlePageBreakTests'
KINDLE_FILE="/path/to/original.mobi" KINDLE_SECTION=2 bash Tools/FixedPageQA/kindle.sh
```

All eight focused tests passed. The script builds HEAD, prints its temporary
workspace and saves four private PNGs and a log in results. Inspect the images
and compare page-1 with page-2 and page-3 respectively. For the 2× geometry
above use ImageMagick from the results directory (exit 1 means pixels differ).

```sh
magick compare -metric AE -extract 1520x1800+0+64 page-1.png page-2.png null:
magick compare -metric AE -extract 1520x1800+0+64 page-1.png page-3.png null:
```
