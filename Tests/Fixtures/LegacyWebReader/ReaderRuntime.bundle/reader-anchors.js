import { chapterPassages, passageRange } from './reader-search-text.js'

export const normalizedQuote = value => value.normalize('NFC').replace(/\s+/gu, ' ').trim()

// Offsets come from DOM ranges and are UTF-16 units. Cropping must still produce
// complete Unicode scalars for the native JSON bridge and the synchronized record.
export const excerptSlice = (text, start, end) =>
    text?.slice(start, end).replace(/^[\uDC00-\uDFFF]|[\uD800-\uDBFF]$/gu, '')

export const validPagePoint = point => Number.isFinite(point?.x) && point.x >= 0 && point.x <= 1
    && Number.isFinite(point?.y) && point.y >= 0 && point.y <= 1

const legacyExcerptLimit = 768
const fullExcerptLimit = 4096

// The checksum covers the middle omitted from an unusually long excerpt.
// It is a rolling polynomial over NFC UTF-16 units, independent of the DOM structure.
const checksumBase = 16777619
const appendUnit = (sum, unit) => (Math.imul(sum, checksumBase) + unit) >>> 0
function checksum(text, start, length) {
    let sum = 0
    for (let i = start; i < start + length; i++) sum = appendUnit(sum, text.charCodeAt(i))
    return sum
}

export function selectionExcerpt(raw) {
    const text = normalizedQuote(raw)
    if (text.length <= fullExcerptLimit && text.length !== legacyExcerptLimit) {
        return { quote: text }
    }
    const quote = excerptSlice(text, 0, fullExcerptLimit)
    const tail = excerptSlice(text, -96)
    return { quote, quoteExtent: { length: text.length, tail, checksum: checksum(text, 0, text.length) } }
}

export function findQuoteOffsets(source, { quote, quoteExtent, prefix, suffix }) {
    const needle = normalizedQuote(quote ?? '')
    if (!needle) return null
    const nfc = source.normalize('NFC')
    const text = nfc.replace(/\s+/gu, ' ')
    const before = normalizedQuote(prefix ?? '')
    const after = normalizedQuote(suffix ?? '')
    // Old selections exactly at this limit may contain only the beginning. A verified
    // original CFI can still resolve them, but the excerpt alone cannot establish their end.
    if (!quoteExtent && quote.length === legacyExcerptLimit) return null
    const length = quoteExtent?.length ?? needle.length
    if (!Number.isSafeInteger(length) || length < needle.length || length > text.length) return null
    if (quoteExtent && (typeof quoteExtent.tail !== 'string' || !quoteExtent.tail.length
        || quoteExtent.tail.length > length || !Number.isInteger(quoteExtent.checksum))) return null
    let previousStart
    let sum
    let leadingWeight = 1
    if (quoteExtent) {
        for (let i = 1; i < length; i++) leadingWeight = Math.imul(leadingWeight, checksumBase)
    }
    let match = -1
    for (let start = text.indexOf(needle); start !== -1; start = text.indexOf(needle, start + 1)) {
        const end = start + length
        if (end > text.length) break
        const contextEnd = text[start - 1] === ' ' ? start - 1 : start
        const contextStart = text[end] === ' ' ? end + 1 : end
        if (before && (contextEnd < before.length || !text.endsWith(before, contextEnd))) continue
        if (after && !text.startsWith(after, contextStart)) continue
        if (quoteExtent) {
            if (!text.endsWith(quoteExtent.tail, end)) continue
            if (previousStart === undefined || start - previousStart >= length) {
                sum = checksum(text, start, length)
            } else {
                // Repeated openings must not cause a full rescan of each overlapping candidate.
                for (let i = previousStart; i < start; i++) {
                    sum = appendUnit(sum - Math.imul(text.charCodeAt(i), leadingWeight), text.charCodeAt(i + length))
                }
            }
            previousStart = start
            if (sum !== quoteExtent.checksum) continue
        }
        if (match !== -1) return null
        match = start
    }
    if (match === -1) return null

    const unfold = offset => {
        let removed = 0
        for (const space of nfc.matchAll(/\s+/gu)) {
            if (space.index - removed >= offset) break
            removed += space[0].length - 1
        }
        return offset + removed
    }
    const start = unfold(match)
    const end = unfold(match + length)
    if (source === nfc) return { start, end }

    // Map composed text back to UTF-16 offsets in the original DOM strings.
    const segments = new Intl.Segmenter(undefined, { granularity: 'grapheme' }).segment(source)
    let offset = 0
    let originalStart
    for (const { segment, index } of segments) {
        offset += segment.normalize('NFC').length
        if (originalStart === undefined && start < offset) originalStart = index
        if (end <= offset) return { start: originalStart, end: index + segment.length }
    }
    return null
}

export function findQuoteRange(doc, position, passages = chapterPassages(doc)) {
    const offsets = findQuoteOffsets(passages.map(passage => passage.text).join('\n'), position)
    if (!offsets) return null
    let offset = 0
    let start
    for (const passage of passages) {
        const end = offset + passage.text.length
        if (!start && offsets.start >= offset && offsets.start < end) {
            start = passageRange(passage, offsets.start - offset, 1)
        }
        if (start && offsets.end > offset && offsets.end <= end) {
            const tail = passageRange(passage, offsets.end - offset - 1, 1)
            if (!tail) return null
            start.setEnd(tail.endContainer, tail.endOffset)
            return start
        }
        offset = end + 1
    }
    return null
}

export function indexSections(sections, keyFor) {
    const indexed = new Map()
    sections.forEach((section, index) => {
        const key = keyFor(section)
        if (key != null) indexed.set(key, indexed.has(key) ? null : index)
    })
    return indexed
}

// A converter may rename every spine resource while retaining the table of contents.
export function chapterMappings(publication) {
    const resources = indexSections(publication.sections, section => section.id)
    const byPath = new Map()
    const paths = new Map()
    function visit(items, parent) {
        for (const item of items ?? []) {
            const label = normalizedQuote(String(item.label ?? ''))
            const labels = label ? [...parent, label] : parent
            if (label && item.href) {
                try {
                    const [resource] = publication.splitTOCHref(item.href)
                    const index = resources.get(resource)
                    const path = JSON.stringify(labels)
                    if (index != null && path.length <= 1024) {
                        const previous = byPath.get(path)
                        byPath.set(path, previous === undefined || previous === index ? index : null)
                        if (!paths.has(index)) paths.set(index, [])
                        paths.get(index).push(path)
                    }
                } catch { /* Some outlines also contain external links. */ }
            }
            visit(item.subitems, labels)
        }
    }
    visit(publication.toc, [])
    const bySection = new Map([...paths].map(([index, candidates]) =>
        [index, candidates.find(path => byPath.get(path) === index)]))
    return { byPath, bySection }
}
