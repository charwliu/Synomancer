import assert from 'node:assert/strict'
import { excerptSlice, findQuoteOffsets, selectionExcerpt, validPagePoint } from '../Applications/Synomancer/Reader/ReaderRuntime.bundle/reader-anchors.js'

const edge = 'a'.repeat(199) + '😀正文'
assert.equal(excerptSlice(edge, 0, 200), 'a'.repeat(199))
assert.equal(excerptSlice(edge, 200), '正文')
assert.equal(excerptSlice(edge, 199, 201), '😀')
assert.equal(excerptSlice(null, 0, 72), undefined)

function matchedText(source, position) {
    const range = findQuoteOffsets(source, position)
    return range && source.slice(range.start, range.end)
}

assert.equal(matchedText('😀 Before\tCafe\u0301\n\t阅读器  After', {
    quote: 'Café 阅读器', prefix: 'Before', suffix: 'After',
}), 'Cafe\u0301\n\t阅读器')
assert.equal(findQuoteOffsets('Blue sparrow read. Blue sparrow slept.', { quote: 'Blue sparrow' }), null)
assert.deepEqual(findQuoteOffsets('Blue sparrow read. Blue sparrow slept.', {
    quote: 'Blue sparrow', suffix: 'slept.',
}), { start: 19, end: 31 })
assert.equal(findQuoteOffsets('One blue sparrow.', { quote: 'sparrow', prefix: 'red' }), null)
assert.equal(findQuoteOffsets('ababa', { quote: 'aba' }), null)
assert.equal(matchedText('Opening\n\nClosing', { quote: 'Opening Closing' }), 'Opening\n\nClosing')
for (const count of [767, 768, 769, 4096, 4097, 9000]) {
    const value = '文'.repeat(count - 1) + '末'
    const position = selectionExcerpt(value)
    assert.equal(matchedText('序' + value + '終', position), value)
    assert.equal(matchedText(value + value, position), null)
}
const legacy = 'a'.repeat(768)
assert.equal(matchedText(legacy + 'unknown end', { quote: legacy }), null)
const long = 'a'.repeat(4095) + '😀' + '字'.repeat(500) + 'complete quotation'
const extent = selectionExcerpt(long)
assert.ok(extent.quote.length <= 4096 && !extent.quote.endsWith('\uD83D'))
assert.equal(matchedText(long, extent), long)
assert.equal(matchedText(long.replace('字', '改'), extent), null)
assert.equal(matchedText(long, { ...extent, quoteExtent: { ...extent.quoteExtent, length: -1 } }), null)
// Overlapping candidates have identical ends but a different character in the middle.
const repetitive = 'a'.repeat(4200) + 'b' + 'a'.repeat(140)
assert.equal(matchedText('aaa' + repetitive, selectionExcerpt(repetitive)), repetitive)
assert.equal(validPagePoint({ x: 0, y: 1 }), true)
assert.equal(validPagePoint({ x: 0.27, y: 0.64 }), true)
assert.equal(validPagePoint({ x: -0.1, y: 1.2 }), false)
assert.equal(validPagePoint({ x: NaN, y: Infinity }), false)
assert.equal(validPagePoint({ x: 0.8 }), false)
console.log('Reader quote matching, UTF-16 offsets and page points passed')

const { chapterMappings } = await import('../Applications/Synomancer/Reader/ReaderRuntime.bundle/reader-anchors.js')
const mapped = chapterMappings({
    sections: [{ id: 0 }, { id: 1 }, { id: 2 }],
    splitTOCHref: href => [Number(href)],
    toc: [{ label: 'Part One', subitems: [
        { label: 'First  chapter', href: '1' }, { label: 'Repeated', href: '0' }, { label: 'Repeated', href: '2' },
    ] }],
})
assert.equal(mapped.bySection.get(1), '["Part One","First chapter"]')
assert.equal(mapped.byPath.get('["Part One","Repeated"]'), null)
assert.equal(mapped.bySection.get(2), undefined)

const repeatedResource = chapterMappings({
    sections: [{ id: 'shared.xhtml' }, { id: 'shared.xhtml' }, { id: 'unique.xhtml' }],
    splitTOCHref: href => [href],
    toc: [{ label: 'Shared', href: 'shared.xhtml' }, { label: 'Unique', href: 'unique.xhtml' }],
})
assert.equal(repeatedResource.byPath.has('["Shared"]'), false)
assert.equal(repeatedResource.bySection.has(1), false)
assert.equal(repeatedResource.byPath.get('["Unique"]'), 2)
