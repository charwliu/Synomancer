import './view.js'
import { EPUB } from './epub.js'
import { KindlePublicationError, MOBI } from './mobi.js'
import { Overlayer } from './overlayer.js'
import { unzlibSync } from './vendor/fflate.js'
import { configure, ZipReader } from './vendor/zip.js'
import { chapterPassages, indexedPassageRange, rangeText, searchPassages } from './reader-search-text.js'
import { chapterMappings, excerptSlice, normalizedQuote, selectionExcerpt, findQuoteRange, indexSections, validPagePoint } from './reader-anchors.js'

const RESOURCE_LIMIT = 48 * 1024 * 1024
const BOOK_EXPANSION_LIMIT = 1536 * 1024 * 1024
const SOURCE_URL = 'synoreader://reader/book'
const parser = new DOMParser()
const serializer = new XMLSerializer()
const documentPolicy = "default-src 'none'; script-src 'none'; style-src 'unsafe-inline' blob:; img-src blob: data:; font-src blob: data:; form-action 'none'; base-uri 'none'"
const htmlTypes = new Set(['application/xhtml+xml', 'text/html', 'image/svg+xml'])
const blockedTags = new Set(['script', 'iframe', 'frame', 'frameset', 'object', 'embed', 'applet', 'base', 'foreignobject', 'form', 'input', 'button', 'textarea', 'select', 'audio', 'video'])
const post = (event, data = {}) => window.webkit?.messageHandlers?.reader?.postMessage(JSON.stringify({ event, ...data }))

let reader
let book
let publicationRevision
let sectionsByResource
let chapters
let sectionsBySpine
let activeSearch = 0
let ready = false
let lastLocation
let progress
let navigationVersion = 0
let scrollInputUntil = 0
let applyingAppearance = false
let appearanceQueue = Promise.resolve()
let navigationQueue = Promise.resolve()
let textMarks = []
let anchorTicket = 0
const silentJumps = new Set()
const drawnMarks = new WeakMap()
let nativePageCurl = false
let pageTurnEffect = 'curl'
let searchChapter
let indexedSearchOverlay
let indexedSearchRequest
let movingToIndexedSearchHit = false
let citationOverlay
const markColors = { yellow: '#efba29', green: '#54b581', blue: '#58a2e6', pink: '#e871a2' }

function cleanMarkup(text, requestedType) {
    let type = requestedType
    let document = parser.parseFromString(text, type)
    if (type === 'application/xhtml+xml' && document.querySelector('parsererror')) {
        type = 'text/html'
        document = parser.parseFromString(text, type)
    }
    if (!document.documentElement || document.querySelector('parsererror')) {
        return { text: '', type }
    }
    document.doctype?.remove()
    const instructions = document.createTreeWalker(document, NodeFilter.SHOW_PROCESSING_INSTRUCTION)
    const nodes = []
    for (let node = instructions.nextNode(); node; node = instructions.nextNode()) nodes.push(node)
    nodes.forEach(node => node.remove())
    for (const element of document.querySelectorAll('*')) {
        const tag = element.localName.toLowerCase()
        if (blockedTags.has(tag) || (tag === 'meta' && element.hasAttribute('http-equiv'))) {
            element.remove()
            continue
        }
        for (const attribute of Array.from(element.attributes)) {
            const name = attribute.localName.toLowerCase()
            const value = attribute.value.trim().replace(/[\u0000-\u0020]/g, '').toLowerCase()
            if (name.startsWith('on') || ['srcdoc', 'ping', 'formaction', 'action'].includes(name)
                || /^(javascript|vbscript|file|synoreader):/.test(value)) {
                element.removeAttributeNode(attribute)
            }
        }
    }
    if (type !== 'image/svg+xml') {
        const head = document.querySelector('head')
        if (head) {
            const meta = document.createElementNS('http://www.w3.org/1999/xhtml', 'meta')
            meta.setAttribute('http-equiv', 'Content-Security-Policy')
            meta.setAttribute('content', documentPolicy)
            head.prepend(meta)
        }
    }
    return { text: serializer.serializeToString(document), type }
}

class PublicationBytes {
    constructor(size) {
        this.size = size
    }

    async readUint8Array(offset, length) {
        if (!Number.isSafeInteger(offset) || !Number.isSafeInteger(length)
            || offset < 0 || length < 0 || length > RESOURCE_LIMIT || offset + length > this.size) {
            throw new Error('Invalid book range')
        }
        if (length === 0) return new Uint8Array()
        const response = await fetch(SOURCE_URL, {
            headers: { Range: `bytes=${offset}-${offset + length - 1}` },
        })
        if (response.status !== 206) throw new Error('Could not read the book')
        const bytes = new Uint8Array(await response.arrayBuffer())
        if (bytes.length !== length) throw new Error('Incomplete book range')
        return bytes
    }

    slice(start = 0, end = this.size) {
        return {
            arrayBuffer: async () => (await this.readUint8Array(start, Math.max(0, end - start))).buffer,
        }
    }

    get readable() {
        let consumed = 0
        const stream = new ReadableStream({
            pull: async controller => {
                const length = Math.min(this.chunkSize ?? 256 * 1024, stream.size - consumed)
                if (stream.diskNumberStart > 0 || !Number.isSafeInteger(length) || length < 0) {
                    throw new Error('Invalid EPUB entry range')
                }
                if (length === 0) { controller.close(); return }
                controller.enqueue(await this.readUint8Array(stream.offset + consumed, length))
                consumed += length
                if (consumed === stream.size) controller.close()
            },
        })
        return stream
    }
}

class PublicationFailure extends Error {
    constructor(status, message) {
        super(message)
        this.status = status
    }
}

async function openEPUB(source) {
    configure({ useWebWorkers: false })
    const archive = new ZipReader(source)
    const entries = new Map()
    let size = 0
    const enumerator = archive.getEntriesGenerator()
    for await (const entry of enumerator) {
        if (entry.directory) continue
        const name = entry.filename.normalize('NFC')
        if (name.startsWith('/') || name.includes('\\') || name.includes('\0')
            || name.split('/').some(part => !part || part === '.' || part === '..')
            || entries.has(name) || (entry.unixMode & 0xf000) === 0xa000) {
            throw new Error('Invalid EPUB archive path')
        }
        if (entry.encrypted) throw new PublicationFailure('protected', 'This EPUB is protected by DRM')
        size += entry.uncompressedSize
        if (!Number.isSafeInteger(size) || size > BOOK_EXPANSION_LIMIT
            || entry.uncompressedSize > RESOURCE_LIMIT || entries.size >= 20_000) {
            throw new PublicationFailure('oversized', 'The EPUB archive exceeds resource limits')
        }
        entries.set(name, entry)
    }
    const loadBlob = async (name, type) => {
        const entry = entries.get(name.normalize('NFC'))
        if (!entry) return null
        const chunks = []
        let length = 0
        const output = new WritableStream({
            write(chunk) {
                length += chunk.length
                if (length > entry.uncompressedSize || length > RESOURCE_LIMIT) {
                    throw new Error('Invalid EPUB entry size')
                }
                chunks.push(chunk.slice())
            },
        })
        await entry.getData(output, { checkSignature: true })
        if (length !== entry.uncompressedSize) throw new Error('Incomplete EPUB entry')
        return new Blob(chunks, { type })
    }
    const loadText = async name => (await loadBlob(name))?.text() ?? null
    const encryption = await loadText('META-INF/encryption.xml')
    if (encryption) {
        const document = parser.parseFromString(encryption, 'application/xml')
        const allowed = new Set(['http://www.idpf.org/2008/embedding', 'http://ns.adobe.com/pdf/enc#RC'])
        if (document.querySelector('parsererror')) throw new Error('Invalid EPUB encryption metadata')
        if (Array.from(document.getElementsByTagNameNS('*', 'EncryptionMethod'))
            .some(element => !allowed.has(element.getAttribute('Algorithm')))) {
            throw new PublicationFailure('protected', 'This EPUB is protected by DRM')
        }
    }
    return new EPUB({
        loadText, loadBlob,
        getSize: name => entries.get(name.normalize('NFC'))?.uncompressedSize ?? 0,
    }).init()
}

async function loadPublication(format, size) {
    const source = new PublicationBytes(size)
    const publication = format === 'epub'
        ? await openEPUB(source)
        : await new MOBI({ unzlib: unzlibSync }).open(source)
    if (!publication.sections?.length) throw new Error('The publication contains no readable sections')
    return publication
}

async function validatePublication(format, size) {
    try {
        const publication = await loadPublication(format, size)
        if (format === 'epub' && (publication.sections.length !== publication.resources.spine.length
            || publication.sections.some(section => !section.size))) {
            throw new Error('A section is missing from the EPUB archive')
        }
        isolatePublication(publication)
        const first = publication.sections.find(section => section.linear !== 'no') ?? publication.sections[0]
        try {
            if (!await first.load()) throw new Error('The first section could not be loaded')
        } finally { first.unload?.() }
        return { status: 'valid', ...await publicationPreview(publication, true) }
    } catch (error) {
        if (error instanceof PublicationFailure || error instanceof KindlePublicationError) {
            return { status: error.status }
        }
        return { status: format === 'epub' ? 'invalid' : 'damagedKindle' }
    }
}

function isolatePublication(publication) {
    publication.transformTarget?.addEventListener('data', ({ detail }) => {
        if (!htmlTypes.has(detail.type)) return
        detail.data = Promise.resolve(detail.data).then(async data => {
            const input = data instanceof Blob ? await data.text() : String(data ?? '')
            const result = cleanMarkup(input, detail.type)
            detail.type = result.type
            return result.text
        })
    })
    for (const section of publication.sections) {
        const load = section.load?.bind(section)
        const unload = section.unload?.bind(section)
        const create = section.createDocument?.bind(section)
        let activeURL
        section.unload = () => {
            if (activeURL) URL.revokeObjectURL(activeURL)
            activeURL = undefined
            unload?.()
        }
        if (load) section.load = async () => {
            if (activeURL) return activeURL
            const source = await load()
            if (!source || !source.startsWith('blob:')) throw new Error('Invalid chapter resource')
            const blob = await (await fetch(source)).blob()
            const type = blob.type.split(';')[0]
            if (htmlTypes.has(type)) {
                const clean = cleanMarkup(await blob.text(), type)
                activeURL = URL.createObjectURL(new Blob([clean.text], { type: clean.type }))
                return activeURL
            }
            if (type.startsWith('image/') && type !== 'image/svg+xml') return source
            throw new Error('Unsupported chapter resource')
        }
        if (create) section.createDocument = async () => {
            const original = await create()
            const clean = cleanMarkup(serializer.serializeToString(original), original.contentType)
            return parser.parseFromString(clean.text, clean.type)
        }
        section.mediaOverlay = undefined
    }
}

function location(detail) {
    const { cfi, range, fraction, index, pagePoint } = detail
    return {
        schemaVersion: 1,
        selectorVersion: 1,
        publicationRevision,
        selector: cfi,
        resource: String(book.sections[index].id),
        spineID: book.sections[index].spineID,
        chapterPath: chapters.bySection.get(index),
        quote: range ? excerptSlice(normalizedQuote(rangeText(range)), 0, 200) || undefined : undefined,
        progression: Number.isFinite(fraction) ? fraction : undefined,
        sectionProgression: detail.sectionProgression,
        reachedPublicationEnd: detail.reachedPublicationEnd,
        pagePoint,
    }
}

function textBoundaryRange(range) {
    const { startContainer, startOffset, endContainer, endOffset } = range
    if (startContainer.nodeType === Node.TEXT_NODE && endContainer.nodeType === Node.TEXT_NODE) return range
    const root = range.commonAncestorContainer
    const walker = (root.ownerDocument ?? root).createTreeWalker(root, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_CDATA_SECTION)
    let start, end
    const include = node => {
        if (!range.intersectsNode(node)) return
        const lower = node === startContainer ? startOffset : 0
        const upper = node === endContainer ? endOffset : node.length
        if (lower >= upper) return
        start ??= { node, offset: lower }
        end = { node, offset: upper }
    }
    if (root.nodeType === Node.TEXT_NODE || root.nodeType === Node.CDATA_SECTION_NODE) include(root)
    for (let node = walker.nextNode(); node; node = walker.nextNode()) include(node)
    if (!start || !end) return null
    const text = range.cloneRange()
    text.setStart(start.node, start.offset)
    text.setEnd(end.node, end.offset)
    return text
}

function textSelection(document, index) {
    const selection = document.getSelection()
    if (!selection || selection.isCollapsed || selection.rangeCount !== 1) return undefined
    // CFIs carry offsets on text nodes. An element with an ID can otherwise
    // lose its child offsets when the same DOM range is resolved later.
    const range = textBoundaryRange(selection.getRangeAt(0))
    if (!range) return undefined
    const excerpt = selectionExcerpt(rangeText(range))
    if (!excerpt.quote) return undefined
    const prefix = excerptSlice(range.startContainer.nodeValue, Math.max(0, range.startOffset - 72), range.startOffset)
    const suffix = excerptSlice(range.endContainer.nodeValue, range.endOffset, range.endOffset + 72)
    return {
        schemaVersion: 1,
        selectorVersion: 1,
        publicationRevision,
        selector: reader.getCFI(index, range),
        resource: String(book.sections[index].id),
        spineID: book.sections[index].spineID,
        chapterPath: chapters.bySection.get(index),
        ...excerpt, prefix, suffix,
        pagePoint: reader.renderer.pointForTextRange?.(range, index) ?? undefined,
    }
}

async function speechChapter(selector, selectionOnly, chapterIndex, revision) {
    if (!ready || revision !== publicationRevision) return null
    const first = chapterIndex == null
    const position = first && selector ? reader.resolveNavigation(selector) : null
    if (first && selector && !position) throw new Error('The narration position could not be opened.')
    const index = first ? position?.index ?? reader.renderer.getContents()[0]?.index : chapterIndex
    const publication = book
    if (!Number.isSafeInteger(index) || !publication.sections[index]) return null
    let next = null
    if (!selectionOnly) {
        for (let following = index + 1; following < publication.sections.length; following++) {
            if (publication.sections[following].linear === 'no') continue
            next = following
            break
        }
    }
    const doc = await sectionDocument(index)
    if (!ready || revision !== publicationRevision || publication !== book) return null
    const root = doc?.body ?? doc?.documentElement
    if (!root) return { index, next, passages: [] }

    // Fixed pages report a spine position without a document range.
    const target = typeof position?.anchor === 'function' && selector !== reader.getCFI(index)
        ? position.anchor(doc) : null
    const scope = doc.createRange()
    scope.selectNodeContents(root)
    if (target?.startContainer && root.contains(target.startContainer)) {
        scope.setStart(target.startContainer, target.startOffset)
        if (selectionOnly) scope.setEnd(target.endContainer, target.endOffset)
    } else if (selectionOnly) return { index, next, passages: [] }

    const contexts = new WeakMap()
    const view = doc.defaultView
    const inlineStyle = view ? null : document.createElement('span').style
    const silentTags = new Set(['head', 'style', 'script', 'rt', 'rp', 'title', 'desc'])
    const blockTags = new Set(['article', 'aside', 'blockquote', 'dd', 'details', 'div', 'dt', 'figcaption', 'h1', 'h2',
        'h3', 'h4', 'h5', 'h6', 'li', 'p', 'pre', 'section', 'td', 'th'])
    const speechContext = element => {
        if (!element) return { language: doc.documentElement.getAttribute('lang') || doc.documentElement.getAttribute('xml:lang') }
        if (contexts.has(element)) return contexts.get(element)
        const parent = speechContext(element.parentElement)
        if (inlineStyle) inlineStyle.cssText = element.getAttribute('style') ?? ''
        const style = view?.getComputedStyle(element) ?? inlineStyle
        const display = style.display || (blockTags.has(element.localName) ? 'block' : 'inline')
        const context = {
            silent: parent.silent || silentTags.has(element.localName) || element.hasAttribute('hidden')
                || element.getAttribute('aria-hidden') === 'true' || display === 'none' || style.visibility === 'hidden',
            language: element.getAttribute('lang') || element.getAttribute('xml:lang') || parent.language,
            block: display.startsWith('inline') || display === 'contents' ? parent.block : element,
        }
        contexts.set(element, context)
        return context
    }

    const limit = 600
    const segments = []
    let parts = []
    let previous
    const flush = () => {
        const text = parts.join('').replace(/\s+/gu, ' ').trim()
        parts = []
        for (let offset = 0; offset < text.length;) {
            let end = Math.min(offset + limit, text.length)
            if (end !== text.length) {
                const window = text.slice(offset + limit / 2, end)
                const boundaries = Array.from(window.matchAll(/[.!?。！？](?=\s|$)|[。！？]|\s/gu))
                const split = boundaries.at(-1)
                if (split) end = offset + limit / 2 + split.index + 1
                else if (/[\uD800-\uDBFF]/.test(text[end - 1])) end--
            }
            const value = text.slice(offset, end).trim()
            if (value) segments.push({ text: value, language: previous?.language || undefined })
            offset = end
        }
    }

    const walker = doc.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, node => {
        if (!scope.intersectsNode(node)) return NodeFilter.FILTER_REJECT
        const context = speechContext(node.nodeType === Node.TEXT_NODE ? node.parentElement : node)
        if (context.silent) return NodeFilter.FILTER_REJECT
        return node.nodeType === Node.TEXT_NODE || node.localName === 'br'
            ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP
    })
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        if (node.nodeType !== Node.TEXT_NODE) { flush(); continue }
        const start = node === scope.startContainer ? scope.startOffset : 0
        const end = node === scope.endContainer ? scope.endOffset : node.length
        if (start >= end) continue
        const context = speechContext(node.parentElement)
        if (context.block !== previous?.block || context.language !== previous?.language) flush()
        previous = context
        parts.push(node.data.slice(start, end))
    }
    flush()
    return { index, next, passages: segments }
}

function isSamePublication(position) {
    return !position.publicationRevision || position.publicationRevision === publicationRevision
}

function anchorSection(position) {
    // This renderer resolves selections within one spine item at a time.
    if (position.epubRangeEnd) return null
    const samePublication = isSamePublication(position)
    const structural = samePublication && typeof position.selector === 'string' && (position.selectorVersion ?? 1) === 1
        ? reader.resolveNavigation(position.selector) : null
    const section = book.sections[structural?.index]
    if (section && (position.resource == null || position.resource === String(section.id))
        && (position.spineID == null || position.spineID === section.spineID)) {
        return { index: structural.index, structural }
    }
    const mapped = chapters.byPath.get(position.chapterPath)
    const resource = sectionsByResource.get(position.resource)
    // Conversions can preserve a chapter path while renaming its resource. Spine IDs are edition-local.
    const index = samePublication ? resource ?? sectionsBySpine.get(position.spineID) ?? mapped : mapped ?? resource
    if (!Number.isInteger(index) || !book.sections[index]) return null
    return { index, structural: structural?.index === index ? structural : null }
}

function* approximateReadingTargets(position) {
    if (position?.epubRangeEnd) return
    const valid = fraction => Number.isFinite(fraction) && fraction >= 0 && fraction <= 1
    if (!reader.isFixedLayout && valid(position?.sectionProgression)) {
        const section = anchorSection(position)
        if (section) yield { index: section.index, sectionProgression: position.sectionProgression }
    }
    if (valid(position?.progression)) yield { fraction: position.progression }
}

function verifiedRange(doc, structural, position) {
    if (!structural?.anchor || !isSamePublication(position)) return null
    try {
        const range = structural.anchor(doc)
        if (typeof range?.setStart !== 'function') return null
        if (!position.quote) return range
        if (position.quoteExtent) {
            const excerpt = selectionExcerpt(rangeText(range))
            const expected = position.quoteExtent
            if (excerpt.quote !== position.quote || excerpt.quoteExtent?.checksum !== expected.checksum
                || excerpt.quoteExtent?.length !== expected.length || excerpt.quoteExtent?.tail !== expected.tail) return null
        } else if (!normalizedQuote(range.toString()).startsWith(normalizedQuote(position.quote))
            && !normalizedQuote(rangeText(range)).startsWith(normalizedQuote(position.quote))) return null
        if (position.prefix && !normalizedQuote(range.startContainer.nodeValue?.slice(0, range.startOffset) ?? '')
            .endsWith(normalizedQuote(position.prefix))) return null
        if (position.suffix && !normalizedQuote(range.endContainer.nodeValue?.slice(range.endOffset) ?? '')
            .startsWith(normalizedQuote(position.suffix))) return null
        return range
    } catch {
        return null
    }
}

async function sectionDocument(index) {
    return reader.renderer.getContents().find(item => item.index === index)?.doc
        ?? book.sections[index].createDocument?.()
}

function citationStructure(position) {
    if (!ready || position?.publicationRevision !== publicationRevision || position.selectorVersion !== 1
        || typeof position.selector !== 'string' || !position.selector.startsWith('epubcfi(')
        || !position.quote || position.epubRangeEnd || position.kf8Source) return null
    const structural = reader.resolveNavigation(position.selector)
    const section = book.sections[structural?.index]
    if (!section || String(section.id) !== position.resource || (section.spineID ?? null) !== (position.spineID ?? null)) return null
    return structural
}

function citationRange(doc, structural, position) {
    const range = verifiedRange(doc, structural, position)
    return range && !range.collapsed && reader.getCFI(structural.index, range) === position.selector ? range : null
}

async function citationText(position) {
    const structural = citationStructure(position)
    if (!structural) return null
    const doc = await sectionDocument(structural.index).catch(() => null)
    if (!doc || !ready || position.publicationRevision !== publicationRevision) return null
    const range = citationRange(doc, structural, position)
    if (!range) return null
    const text = rangeText(range)
    return text.length <= 32768 && new TextEncoder().encode(text).length <= 32768 ? { text, index: structural.index } : null
}

// Read offscreen chapters without navigating or changing the user's selection.
async function exportQuotes(positions, revision) {
    if (!ready || publicationRevision !== revision) throw new Error('The reading edition changed.')
    const result = positions.map(() => null)
    const bySection = new Map()
    positions.forEach((position, offset) => {
        const section = anchorSection(position)
        if (!section) return
        if (!bySection.has(section.index)) bySection.set(section.index, [])
        bySection.get(section.index).push({ position, structural: section.structural, offset })
    })
    for (const [index, items] of bySection) {
        // A damaged chapter still has its saved excerpts and must not drop notes from other chapters.
        const doc = await sectionDocument(index).catch(() => null)
        if (!doc) continue
        let passages
        for (const { position, structural, offset } of items) {
            const range = verifiedRange(doc, structural, position)
                ?? findQuoteRange(doc, position, passages ??= chapterPassages(doc))
            if (range) result[offset] = rangeText(range).trim() || null
        }
    }
    return result
}

async function resolveAnchor(position) {
    const section = anchorSection(position)
    if (!section) return null
    const { index, structural } = section
    if (reader.isFixedLayout && isSamePublication(position) && !position.quote && (position.resource != null || structural)) {
        return { index, selector: reader.getCFI(index), pagePoint: validPagePoint(position.pagePoint) ? position.pagePoint : undefined }
    }
    const doc = await sectionDocument(index)
    if (!doc) return null
    const range = verifiedRange(doc, structural, position) ?? findQuoteRange(doc, position)
    const pagePoint = reader.isFixedLayout && isSamePublication(position) && validPagePoint(position.pagePoint)
        ? position.pagePoint : undefined
    return range ? { index, selector: reader.getCFI(index, range), pagePoint } : null
}

function redrawMarks() {
    for (const { index, doc, overlayer } of reader.renderer.getContents()) {
        if (!doc || !overlayer || drawnMarks.get(overlayer) === textMarks) continue
        const previous = drawnMarks.get(overlayer) ?? []
        for (const mark of previous) overlayer.remove(mark.id)
        drawnMarks.set(overlayer, textMarks)
        let passages
        for (const mark of textMarks) {
            const section = anchorSection(mark.location)
            if (section?.index !== index) continue
            const range = verifiedRange(doc, section.structural, mark.location)
                ?? findQuoteRange(doc, mark.location, passages ??= chapterPassages(doc))
            if (range) overlayer.add(mark.id, range, Overlayer.highlight, { color: markColors[mark.color] })
        }
    }
}

function metadataText(value) {
    if (typeof value === 'string') return value.slice(0, 512)
    if (Array.isArray(value)) return value.map(metadataText).filter(Boolean).join(', ').slice(0, 512)
    if (!value || typeof value !== 'object') return ''
    if (value.name) return metadataText(value.name)
    return Object.values(value).find(item => typeof item === 'string')?.slice(0, 512) ?? ''
}

async function renderCoverPreview(publication) {
    try {
        const blob = await publication.getCover?.()
        if (!blob?.size || blob.size > 8 * 1024 * 1024) return ''
        const image = await createImageBitmap(blob, { resizeWidth: 144 })
        try {
            const scale = Math.min(1, 144 / image.width, 320 / image.height)
            const canvas = document.createElement('canvas')
            canvas.width = Math.max(1, Math.round(image.width * scale))
            canvas.height = Math.max(1, Math.round(image.height * scale))
            const graphics = canvas.getContext('2d', { alpha: false })
            graphics.fillStyle = 'white'
            graphics.fillRect(0, 0, canvas.width, canvas.height)
            graphics.drawImage(image, 0, 0, canvas.width, canvas.height)
            const encoded = canvas.toDataURL('image/jpeg', 0.70).split(',')[1]
            if (encoded?.length <= 64 * 1024) return encoded
        } finally { image.close() }
    } catch {}
    return ''
}

async function publicationPreview(publication, needsCover) {
    const metadata = publication.metadata
    const languages = Array.isArray(metadata?.language) ? metadata.language : [metadata?.language]
    const language = languages.find(value => typeof value === 'string' && value.trim())?.trim().slice(0, 128) ?? ''
    let cover = ''
    if (needsCover) {
        // A slow or malformed cover should not delay an otherwise readable book.
        let timer
        const deadline = new Promise(resolve => { timer = setTimeout(() => resolve(''), 1500) })
        try { cover = await Promise.race([renderCoverPreview(publication), deadline]) }
        finally { clearTimeout(timer) }
    }
    return { title: metadataText(metadata?.title).trim(), author: metadataText(metadata?.author).trim(), language, cover }
}

function readingProgress(detail) {
    return {
        chapter: detail.tocItem?.label,
        chapterID: detail.tocItem?.id,
        page: detail.pageItem?.label,
        pageID: detail.pageItem?.id,
        sectionIndex: detail.section?.current,
        sectionCount: detail.section?.total,
        fraction: Number.isFinite(detail.fraction) ? detail.fraction : null,
        rightToLeft: pageIsRightToLeft(),
        singleFixedPage: reader.isFixedLayout ? reader.renderer.showsSinglePage : undefined,
        spread: !reader.isFixedLayout && reader.renderer.heads?.length === 2,
    }
}

function announceLocation(reading) {
    if (lastLocation && !movingToIndexedSearchHit) post('location', { location: lastLocation, progress, reading })
}

function startNavigation() {
    navigationVersion++
}

function isReadingRelocation(reason) {
    // Foliate re-anchors the visible text after layout and focus changes.
    if (reason === 'anchor') return false
    if (reason === 'scroll') {
        const reading = performance.now() < scrollInputUntil
        scrollInputUntil = 0
        return reading
    }
    return navigationVersion > 0
}

function installReadingScroll(target) {
    const markInput = event => {
        if (!ready || applyingAppearance || !event.isTrusted || event.ctrlKey || event.metaKey
            || (event.type === 'touchmove' && event.touches.length !== 1)) return
        startNavigation()
        scrollInputUntil = performance.now() + 1000
    }
    for (const name of ['touchmove', 'wheel']) target.addEventListener(name, markInput, { passive: true })
    target.addEventListener('keydown', event => {
        if (['ArrowUp', 'ArrowDown', 'PageUp', 'PageDown', 'Home', 'End', ' '].includes(event.key)) markInput(event)
    })
}

function rememberJumpOrigin(origin) {
    if (origin?.selector) {
        const { selector, pagePoint } = origin
        reader.history.replaceState(pagePoint ? { selector, pagePoint } : selector)
    }
}

function prepareJump() {
    rememberJumpOrigin(lastLocation)
    startNavigation()
}

function queueNavigation(navigate) {
    navigationQueue = navigationQueue.then(navigate, navigate)
    return navigationQueue
}

const navigationTarget = ({ selector, pagePoint }) => pagePoint ? { selector, pagePoint } : selector

let historyReport = 0
function announceHistory() {
    const report = ++historyReport
    const { history } = reader
    const flags = { canGoBack: history.canGoBack, canGoForward: history.canGoForward }
    const page = async entry => {
        if (entry == null) return
        const target = await reader.resolveNavigation(entry)
        if (!Number.isInteger(target?.index)) return
        if (reader.isFixedLayout) return target.index + 1
        const label = reader.getProgressOf(target.index).pageItem?.label?.trim()
        if (label && /^\d+$/.test(label)) return Number(label)
    }
    post('history', flags)
    if (flags.canGoBack || flags.canGoForward) {
        void Promise.all([page(history.previous), page(history.following)]).then(([previousPositionPage, nextPositionPage]) => {
            if (report === historyReport) post('history', { ...flags, previousPositionPage, nextPositionPage })
        }).catch(() => {})
    }
}

function installReadingTap(target, doc) {
    let pending
    target.addEventListener('click', event => {
        clearTimeout(pending)
        if (!ready || !event.isTrusted || event.detail > 1 || event.button !== 0
            || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return
        const element = event.target?.nodeType === Node.ELEMENT_NODE ? event.target : event.target?.parentElement
        if (element?.closest('a[href], area[href], button, input, textarea, select, summary, [contenteditable]:not([contenteditable="false"])')
            || doc.getSelection()?.isCollapsed === false) return
        pending = setTimeout(() => {
            if (!event.defaultPrevented && doc.getSelection()?.isCollapsed !== false
                && (doc === document || reader.renderer.getContents().some(item => item.doc === doc))) post('reading-tap')
        }, 300)
    })
    target.addEventListener('dblclick', () => clearTimeout(pending))
    doc.addEventListener('selectionchange', () => {
        if (doc.getSelection()?.isCollapsed === false) clearTimeout(pending)
    })
}

function canTurnWithSwipe() {
    return ready && !applyingAppearance && !reader.renderer.scrolled
        && (globalThis.visualViewport?.scale ?? 1) < 1.01
        && (!reader.isFixedLayout || reader.renderer.scrollWidth <= reader.renderer.clientWidth + 1)
}

function installPageSwipe(target, doc) {
    let gesture

    target.addEventListener('touchstart', event => {
        const touch = event.touches[0]
        const element = event.target?.nodeType === Node.ELEMENT_NODE ? event.target : event.target?.parentElement
        if (!canTurnWithSwipe() || event.touches.length !== 1 || doc.getSelection()?.isCollapsed === false
            || element?.closest('input, textarea, select, button, [contenteditable]:not([contenteditable="false"])')) {
            gesture = null
            return
        }
        gesture = { id: touch.identifier, x: touch.clientX, y: touch.clientY, time: event.timeStamp, axis: null }
    }, { passive: true })

    target.addEventListener('touchmove', event => {
        if (!gesture) return
        const touch = event.touches[0]
        if (!canTurnWithSwipe() || event.touches.length !== 1 || touch.identifier !== gesture.id
            || doc.getSelection()?.isCollapsed === false) {
            gesture = null
            return
        }
        if (!gesture.axis) {
            const x = Math.abs(touch.clientX - gesture.x)
            const y = Math.abs(touch.clientY - gesture.y)
            if (Math.max(x, y) < 12) return
            if (event.timeStamp - gesture.time > 450) { gesture = null; return }
            const axis = x > 1.2 * y ? 'x' : y > 1.2 * x ? 'y' : null
            if (!axis) return
            if (axis === 'y' && !reader.renderer.verticalWriting) { gesture = null; return }
            gesture.axis = axis
        }
        if (event.cancelable) event.preventDefault()
    }, { passive: false })

    target.addEventListener('touchend', event => {
        const swipe = gesture
        gesture = null
        if (!swipe?.axis || !canTurnWithSwipe() || event.touches.length
            || doc.getSelection()?.isCollapsed === false) return
        const touch = Array.from(event.changedTouches).find(item => item.identifier === swipe.id)
        if (!touch) return
        const delta = swipe.axis === 'x' ? touch.clientX - swipe.x : touch.clientY - swipe.y
        const bounds = reader.renderer.getBoundingClientRect()
        const extent = swipe.axis === 'x' ? bounds.width : bounds.height
        const threshold = Math.min(70, Math.max(36, extent * 0.06))
        const quickFlick = event.timeStamp - swipe.time < 160 && Math.abs(delta) >= 26
        if (Math.abs(delta) < threshold && !quickFlick) return
        if (event.cancelable) event.preventDefault()
        const reversed = swipe.axis === 'x' ? pageIsRightToLeft() : reader.renderer.verticalInlineReversed
        const advance = reversed ? delta > 0 : delta < 0
        const sweep = swipe.axis === 'x' ? (delta < 0 ? 'left' : 'right') : (delta < 0 ? 'up' : 'down')
        void window.reader.navigate(advance ? 'next' : 'previous', sweep)
    }, { passive: false })

    target.addEventListener('touchcancel', () => { gesture = null })
}

function installPageKeys(doc, spaceTurnsPage) {
    doc.addEventListener('keydown', event => {
        if (!ready || applyingAppearance || event.defaultPrevented || event.isComposing
            || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return
        const space = spaceTurnsPage && event.key === ' ' && (reader.isFixedLayout || !reader.renderer.scrolled)
        if (!space && event.key !== 'ArrowLeft' && event.key !== 'ArrowRight') return
        const element = event.target?.nodeType === Node.ELEMENT_NODE ? event.target : event.target?.parentElement
        if (element?.isContentEditable || element?.closest('input, textarea, select, button')
            || doc.getSelection()?.isCollapsed === false) return
        event.preventDefault()
        if (!event.repeat) {
            const right = space ? !pageIsRightToLeft() : event.key === 'ArrowRight'
            post('page-arrow', { direction: right ? 'right' : 'left' })
        }
    })
}

function installFixedMagnification(target, doc) {
    const renderer = reader.renderer
    let touchDistance
    let usingGestureEvent = false
    let pointer

    // Events from a scaled iframe use its own viewport coordinates.
    const rendererPoint = (x, y) => {
        const frame = doc.defaultView?.frameElement
        if (!frame) return { x, y }
        const rect = frame.getBoundingClientRect()
        return { x: rect.left + x * rect.width / frame.clientWidth,
            y: rect.top + y * rect.height / frame.clientHeight }
    }

    const gesturePoint = event => {
        if (Number.isFinite(event.clientX) && Number.isFinite(event.clientY) && (event.clientX || event.clientY)) {
            return rendererPoint(event.clientX, event.clientY)
        }
        const bounds = renderer.getBoundingClientRect()
        return pointer ?? { x: (bounds.left + bounds.right) / 2, y: (bounds.top + bounds.bottom) / 2 }
    }

    const measure = event => {
        const [first, second] = event.touches
        return {
            distance: Math.hypot(first.screenX - second.screenX, first.screenY - second.screenY),
            point: rendererPoint((first.clientX + second.clientX) / 2, (first.clientY + second.clientY) / 2),
        }
    }

    const touchPinch = event => {
        if (!ready || !event.isTrusted || event.touches.length !== 2) return
        const { distance, point } = measure(event)
        if (distance <= 0) return
        if (event.cancelable) event.preventDefault()
        if (touchDistance == null) {
            usingGestureEvent = false
            if (renderer.beginMagnifying(point)) touchDistance = distance
        } else renderer.magnifyBy(distance / touchDistance, point)
    }

    const finish = () => {
        if (touchDistance != null || usingGestureEvent) renderer.endMagnifying()
        touchDistance = undefined
        usingGestureEvent = false
    }

    for (const event of ['touchstart', 'touchmove']) target.addEventListener(event, touchPinch, { passive: false })
    for (const event of ['touchend', 'touchcancel']) target.addEventListener(event, finish)

    target.addEventListener('mousemove', event => {
        if (event.isTrusted) pointer = rendererPoint(event.clientX, event.clientY)
    }, { passive: true })

    target.addEventListener('gesturestart', event => {
        if (!ready || !event.isTrusted) return
        event.preventDefault()
        if (touchDistance == null) usingGestureEvent = renderer.beginMagnifying(gesturePoint(event))
    })
    target.addEventListener('gesturechange', event => {
        if (!ready || !event.isTrusted) return
        event.preventDefault()
        if (usingGestureEvent) renderer.magnifyBy(event.scale, gesturePoint(event))
    })
    target.addEventListener('gestureend', event => { if (usingGestureEvent) finish() })
}

function setAppearance(options = {}) {
    pageTurnEffect = options.pageTurnEffect === 'instant' ? 'instant' : 'curl'
    const renderer = reader.renderer
    if (reader.isFixedLayout) {
        const zoom = { fitPage: 'fit-page', fitWidth: 'fit-width', actualSize: '1' }
        const preset = zoom[options.fixedZoom] ?? 'fit-page'
        if (renderer.getAttribute('zoom') !== preset) renderer.setAttribute('zoom', preset)
        return
    }

    const palettes = {
        paper: ['#f7f3eb', '#26221e', '#174b8c'],
        light: ['#fff', '#161616', '#174b8c'],
        dark: ['#191a1e', '#eeeeef', '#9ac6f5'],
    }
    const theme = Object.hasOwn(palettes, options.theme) ? options.theme : 'light'
    const [background, foreground, link] = palettes[theme]
    const fonts = { serif: 'ui-serif, Georgia, serif', sansSerif: '-apple-system, system-ui, sans-serif' }
    const lineHeights = { compact: '1.3', regular: '1.6', relaxed: '1.9' }
    const letterSpacing = { tight: '-0.025em', regular: '0em', wide: '0.07em' }
    const margins = { narrow: ['18px', '4%'], regular: ['38px', '7%'], wide: ['58px', '11%'] }
    const size = Number.isFinite(options.textSize) ? Math.max(70, Math.min(220, options.textSize)) : 100
    const typography = []
    if (Object.hasOwn(fonts, options.font)) typography.push(`font-family:${fonts[options.font]} !important`)
    if (Object.hasOwn(lineHeights, options.lineSpacing)) typography.push(`line-height:${lineHeights[options.lineSpacing]} !important`)
    if (Object.hasOwn(letterSpacing, options.letterSpacing)) typography.push(`letter-spacing:${letterSpacing[options.letterSpacing]} !important`)
    const prose = ':where(p, div, span, li, blockquote, dt, dd, td, th, figcaption, h1, h2, h3, h4, h5, h6)'

    if (Object.hasOwn(margins, options.margins)) {
        const [margin, gap] = margins[options.margins]
        renderer.setAttribute('margin', margin)
        renderer.setAttribute('gap', gap)
    } else {
        renderer.setAttribute('margin', '48px')
        renderer.setAttribute('gap', '7%')
    }
    if (options.columns === 'single' || options.columns === 'double') {
        renderer.setAttribute('reader-columns', options.columns === 'single' ? '1' : '2')
    } else renderer.removeAttribute('reader-columns')
    const scrolled = options.flow === 'scrolled'
    renderer.setAttribute('flow', scrolled ? 'scrolled' : 'paginated')
    renderer.style.touchAction = scrolled ? 'auto' : 'pinch-zoom'
    renderer.setStyles(`
        :root { background: ${background} !important; color: ${foreground} !important;
            ${scrolled ? '' : 'touch-action: pinch-zoom !important;'} }
        ${size === 100 ? '' : `:root { font-size: ${size}% !important; } body { font-size: 1rem !important; }`}
        ${typography.length ? `body, body ${prose} { ${typography.join(';')} }` : ''}
        ${theme === 'dark' ? `body, body ${prose} { background-color: transparent !important; color: inherit !important; }
            body a:link, body a:visited { color: ${link} !important; }` : ''}
    `)
    document.body.style.background = background
    renderer.render()
}

async function reflowAppearance(options) {
    if (!ready) return
    const anchor = lastLocation?.selector
    const before = navigationVersion
    applyingAppearance = true
    scrollInputUntil = 0
    try {
        setAppearance(options)
        if (anchor && !reader.isFixedLayout) {
            const loaded = reader.renderer.getContents()[0]?.doc
            await Promise.race([loaded?.fonts?.ready, new Promise(resolve => setTimeout(resolve, 300))])
            if (before === navigationVersion) {
                const destination = reader.resolveNavigation(anchor)
                if (destination) await reader.renderer.goTo(destination)
            }
        }
    } finally {
        applyingAppearance = false
        announceLocation(before !== navigationVersion && lastLocation?.selector !== anchor)
    }
}

async function openBook({ format, size, position, appearance, pageCurl, revision, needsCover, spaceTurnsPage }) {
    try {
        nativePageCurl = pageCurl === true
        publicationRevision = revision
        book = await loadPublication(format, size)
        sectionsByResource = indexSections(book.sections, section => section.id == null ? undefined : String(section.id))
        sectionsBySpine = indexSections(book.sections, section => section.spineID)
        chapters = chapterMappings(book)
        isolatePublication(book)
        reader = document.createElement('foliate-view')
        reader.addEventListener('external-link', event => {
            event.preventDefault()
            try {
                const url = new URL(event.detail.href_)
                if (['https:', 'http:'].includes(url.protocol)) post('external', { url: url.href })
            } catch {}
        })
        reader.addEventListener('relocate', ({ detail }) => {
            lastLocation = location(detail)
            progress = readingProgress(detail)
            if (ready && !applyingAppearance) announceLocation(!silentJumps.has(navigationVersion) && isReadingRelocation(detail.reason))
            if (textMarks.length) redrawMarks()
        })
        reader.addEventListener('link', event => {
            event.preventDefault()
            if (!ready) return
            const { href } = event.detail
            void queueNavigation(async () => {
                await appearanceQueue.catch(() => {})
                prepareJump()
                await reader.goTo(href)
            }).catch(() => {})
        })
        reader.history.addEventListener('index-change', () => { if (ready) announceHistory() })
        reader.addEventListener('create-overlay', () => queueMicrotask(redrawMarks))
        reader.addEventListener('load', ({ detail: { doc, index } }) => {
            if (reader.isFixedLayout) installFixedMagnification(doc, doc)
            installPageSwipe(doc, doc)
            installReadingTap(doc, doc)
            installPageKeys(doc, spaceTurnsPage)
            doc.addEventListener('selectionchange', () => {
                if (ready) post('selection', { location: textSelection(doc, index) })
            })
            installReadingScroll(doc)
        })
        document.body.append(reader)
        await reader.open(book)
        if (reader.isFixedLayout) {
            installFixedMagnification(reader.renderer, document)
            reader.renderer.addEventListener('horizontal-overflow', ({ detail }) => {
                post('horizontal-overflow', { horizontalOverflow: detail })
            })
        }
        installReadingScroll(reader.renderer)
        reader.renderer.addEventListener('scroll', () => {
            // Keep the input alive while a touch scroll decelerates.
            const now = performance.now()
            if (now < scrollInputUntil) scrollInputUntil = Math.max(scrollInputUntil, now + 400)
        })
        installPageSwipe(reader.renderer, document)
        installReadingTap(reader.renderer, document)
        installPageKeys(document, spaceTurnsPage)
        setAppearance(appearance)
        const anchor = position ? await resolveAnchor(position).catch(() => null) : null
        let restored = false
        if (anchor) {
            const destination = await reader.goTo(navigationTarget(anchor))
            restored = destination?.index === anchor.index && progress?.sectionIndex === anchor.index
        }
        if (!restored) {
            let approximate
            for (const target of approximateReadingTargets(position)) {
                approximate = await reader.goTo(target)
                if (approximate) break
            }
            if (!approximate) await reader.init({ showTextStart: true })
        }
        ready = true
        const pages = (book.pageList ?? []).filter(item => typeof item.href === 'string' && typeof item.label === 'string')
            .map(item => ({ id: item.id, label: item.label, href: item.href }))
        post('opened', { toc: book.toc ?? [], pages, location: lastLocation, progress, fixed: reader.isFixedLayout,
            restored,
            progressStarts: reader.getSectionFractions().map(value => value - Number.EPSILON),
            progressTitles: book.sections.map((_, index) => reader.getProgressOf(index).tocItem?.label ?? null),
            progressChapterIDs: book.sections.map((_, index) => reader.getProgressOf(index).tocItem?.id ?? null),
            progressPrintPages: book.sections.map((_, index) => reader.getProgressOf(index).pageItem?.label ?? null),
            fixedPositionGroups: reader.isFixedLayout ? reader.renderer.getPositionGroups() : undefined,
            searchUnits: book.sections.length })
        announceHistory()
        void publicationPreview(book, needsCover !== false).then(preview => {
            if (Object.values(preview).some(Boolean)) post('preview', preview)
        })
    } catch (error) {
        post('error', { message: String(error.message ?? error) })
    }
}

function turnPage(direction) {
    return queueNavigation(async () => {
        startNavigation()
        if (direction === 'previous') await reader.prev()
        else await reader.next()
    })
}

function pageIsRightToLeft() {
    return (reader.renderer.pageDirection ?? book.dir) === 'rtl'
}

function pageSweep(direction, input) {
    if (['left', 'right', 'up', 'down'].includes(input)) return input
    if (reader.renderer.verticalWriting) {
        return (direction === 'next') !== reader.renderer.verticalInlineReversed ? 'up' : 'down'
    }
    const rtl = pageIsRightToLeft()
    return (direction === 'next') !== rtl ? 'left' : 'right'
}

function loadSearchChapter(index) {
    if (!Number.isSafeInteger(index) || !book.sections[index]) throw new Error('Invalid search chapter')
    if (searchChapter?.index === index) return searchChapter.promise
    const section = book.sections[index]
    const promise = section.createDocument ? section.createDocument().then(searchPassages) : Promise.resolve([])
    searchChapter = { index, promise }
    promise.catch(() => { if (searchChapter?.promise === promise) searchChapter = undefined })
    return promise
}

function clearIndexedSearch() {
    if (indexedSearchOverlay) {
        indexedSearchOverlay.overlayer.remove(indexedSearchOverlay.key)
        indexedSearchOverlay = undefined
    }
}

function showsIndexedSearchHit(hit, page) {
    const doc = hit?.range.startContainer.ownerDocument
    if (!doc || page?.doc !== doc) return false
    const frame = doc.defaultView?.frameElement
    if (!frame?.clientWidth || !frame.clientHeight) return false
    const bounds = frame.getBoundingClientRect()
    const viewport = reader.renderer.getBoundingClientRect()
    const scaleX = bounds.width / frame.clientWidth
    const scaleY = bounds.height / frame.clientHeight
    if (!(scaleX > 0 && scaleY > 0)) return false
    const left = Math.max(bounds.left, viewport.left, 0)
    const top = Math.max(bounds.top, viewport.top, 0)
    const right = Math.min(bounds.right, viewport.right, window.innerWidth)
    const bottom = Math.min(bounds.bottom, viewport.bottom, window.innerHeight)
    return hit.geometry.getClientRects().some(rect => rect.width > 0 && rect.height > 0
        && Math.max(bounds.left + rect.left * scaleX, left) < Math.min(bounds.left + rect.right * scaleX, right)
        && Math.max(bounds.top + rect.top * scaleY, top) < Math.min(bounds.top + rect.bottom * scaleY, bottom))
}

window.reader = {
    openBook,
    validatePublication,
    exportQuotes,
    resetMagnification() { if (reader?.isFixedLayout) reader.renderer.resetMagnification() },
    speechChapter,
    async turnWithArrow(right) {
        if (!ready || applyingAppearance) return
        const rtl = pageIsRightToLeft()
        await window.reader.navigate(right !== rtl ? 'next' : 'previous')
    },
    async turnWithTrackpad(right) {
        if (canTurnWithSwipe()) await window.reader.turnWithArrow(right)
    },
    async selectionText(cfi) {
        if (!ready || typeof cfi !== 'string') return null
        const resolved = await reader.resolveNavigation(cfi)
        if (typeof resolved?.anchor !== 'function') return null
        const content = reader.renderer.getContents().find(item => item.index === resolved.index)
        return (content?.doc ? resolved.anchor(content.doc)?.toString() : null) ?? null
    },
    citationText,
    async goToCitation(position, text) {
        const ticket = ++anchorTicket
        const before = navigationVersion
        await appearanceQueue.catch(() => {})
        const structural = citationStructure(position)
        if (!structural || typeof text !== 'string' || !text.trim() || (await citationText(position))?.text !== text) return false
        return queueNavigation(async () => {
            if (ticket !== anchorTicket || before !== navigationVersion) return false
            const origin = lastLocation
            prepareJump()
            const navigating = navigationVersion
            const isCurrent = () => ticket === anchorTicket && navigating === navigationVersion
            const { index } = structural
            silentJumps.add(navigating)
            let landed
            try {
                await reader.renderer.goTo({
                    index,
                    anchor: doc => {
                        if (!isCurrent() || !doc) return null
                        const range = citationRange(doc, structural, position)
                        if (!range || rangeText(range) !== text) return null
                        landed = range
                        return range
                    },
                })
                if (!isCurrent()) return false
                const page = reader.renderer.getContents().find(item => item.index === index)
                if (!landed || page?.doc !== landed.startContainer.ownerDocument || !page.overlayer) {
                    const previous = origin?.selector && reader.resolveNavigation(navigationTarget(origin))
                    if (previous) await reader.renderer.goTo(previous)
                    return false
                }
                const key = 'reader-citation'
                citationOverlay?.remove(key)
                page.overlayer.add(key, landed, Overlayer.highlight, { color: markColors.yellow })
                citationOverlay = page.overlayer
                reader.history.pushState(position.selector)
                announceLocation(false)
                return true
            } finally {
                silentJumps.delete(navigating)
            }
        })
    },
    setMarks(values) {
        if (!ready) return
        textMarks = values.filter(item => item.location && Object.hasOwn(markColors, item.color))
        redrawMarks()
    },
    async goToAnchor(position, reading, allowsApproximation = false) {
        if (!ready) return null
        const ticket = ++anchorTicket
        const before = navigationVersion
        await appearanceQueue.catch(() => {})
        const anchor = await resolveAnchor(position).catch(() => undefined)
        if (ticket !== anchorTicket || before !== navigationVersion) return false
        if (anchor === undefined) return null
        const targets = anchor ? [navigationTarget(anchor)]
            : allowsApproximation ? [...approximateReadingTargets(position)] : []
        if (!targets.length) return null
        return queueNavigation(async () => {
            if (ticket !== anchorTicket || before !== navigationVersion) return false
            prepareJump()
            const navigating = navigationVersion
            silentJumps.add(navigating)
            try {
                for (const target of targets) {
                    const result = await reader.goTo(target)
                    if (ticket !== anchorTicket || navigating !== navigationVersion) return false
                    if (result && lastLocation && progress?.sectionIndex === result.index
                        && (!anchor || result.index === anchor.index)) {
                        if (anchor && reading) announceLocation(true)
                        return anchor ? lastLocation : { approximate: true }
                    }
                }
                return null
            } finally {
                silentJumps.delete(navigating)
            }
        })
    },
    async navigate(direction, value) {
        if (!ready) return
        await appearanceQueue.catch(() => {})
        if (direction === 'previous' || direction === 'next') {
            const renderer = reader.renderer
            if (nativePageCurl && pageTurnEffect === 'curl' && !renderer.scrolled
                && (globalThis.visualViewport?.scale ?? 1) < 1.01
                && (!reader.isFixedLayout || renderer.scrollWidth <= renderer.clientWidth + 1)) {
                post('page-turn', { direction, sweep: pageSweep(direction, value) })
            } else await turnPage(direction)
            return
        }
        return queueNavigation(async () => {
            prepareJump()
            if (direction === 'back') await reader.goThroughHistory(-1)
            else if (direction === 'forward') await reader.goThroughHistory(1)
            else if (direction === 'fraction' && Number.isFinite(value)) {
                await reader.goToFraction(Math.max(0, Math.min(1, value)))
            } else if (direction === 'page-index' && Number.isSafeInteger(value) && reader.isFixedLayout) {
                await reader.goTo(value)
            } else if (direction === 'location') await reader.goTo(value)
        })
    },
    async commitPageTurn(direction, animated) {
        if (!ready || !['next', 'previous'].includes(direction)) return false
        await appearanceQueue.catch(() => {})
        const before = lastLocation?.selector
        const fraction = progress?.fraction
        await turnPage(direction)
        if (animated) await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(() => resolve())))
        return lastLocation?.selector !== before || progress?.fraction !== fraction
    },
    async searchChapterBatch(index, start) {
        if (!ready || !Number.isSafeInteger(start) || start < 0) return { passages: [], done: true }
        const chapter = await loadSearchChapter(index)
        const passages = []
        let characters = 0
        for (let i = start; i < chapter.length; i++) {
            const text = chapter[i].text
            if (passages.length && characters + text.length > 192 * 1024) break
            characters += text.length
            passages.push(text)
        }
        return { passages, done: start + passages.length >= chapter.length }
    },
    clearIndexedSearch() {
        indexedSearchRequest = undefined
        clearIndexedSearch()
    },
    cancelIndexedSearchHit(requestID) {
        if (indexedSearchRequest?.id === requestID) indexedSearchRequest = undefined
    },
    async goToIndexedSearchHit(index, passage, offset, length, match, requestID) {
        if (!ready) return false
        const ticket = ++anchorTicket
        const before = navigationVersion
        const request = { id: requestID }
        indexedSearchRequest = request
        const isCurrent = version => indexedSearchRequest === request && ticket === anchorTicket && version === navigationVersion
        try {
            await appearanceQueue.catch(() => {})
            const chapter = await loadSearchChapter(index)
            if (!isCurrent(before)) return 'superseded'
            if (!indexedPassageRange(chapter, passage, offset, length, match)) return false
            return await queueNavigation(async () => {
                if (!isCurrent(before)) return 'superseded'
                clearIndexedSearch()
                reader.clearSearch()
                const origin = lastLocation
                startNavigation()
                const navigating = navigationVersion
                let renderedHit
                let committed = false
                movingToIndexedSearchHit = true
                try {
                    const landed = await reader.renderer.goTo({
                        index,
                        anchor: doc => {
                            if (!isCurrent(navigating) || !doc) return null
                            renderedHit = indexedPassageRange(searchPassages(doc), passage, offset, length, match)
                            return renderedHit?.range ?? null
                        },
                    })
                    if (!isCurrent(navigating)) return 'superseded'
                    const page = reader.renderer.getContents().find(item => item.index === index)
                    if (landed === false || !showsIndexedSearchHit(renderedHit, page)) return false
                    if (page.overlayer) {
                        const key = 'foliate-search:reader-index'
                        page.overlayer.add(key, renderedHit.geometry, Overlayer.outline)
                        indexedSearchOverlay = { key, overlayer: page.overlayer }
                    }
                    rememberJumpOrigin(origin)
                    reader.history.pushState(reader.getCFI(index, renderedHit.range))
                    committed = true
                    return true
                } finally {
                    try {
                        // Keep speculative relocations private, including the move back before the next queued jump.
                        if (!committed && navigationVersion === navigating && origin?.selector) {
                            const previous = reader.resolveNavigation(navigationTarget(origin))
                            if (previous) await reader.renderer.goTo(previous)
                            rememberJumpOrigin(origin)
                        }
                    } finally {
                        movingToIndexedSearchHit = false
                        if (committed) announceLocation(true)
                    }
                }
            })
        } finally {
            if (indexedSearchRequest === request) indexedSearchRequest = undefined
        }
    },
    style(options) {
        const apply = () => reflowAppearance(options)
        appearanceQueue = appearanceQueue.then(apply, apply)
        return appearanceQueue
    },
    async search(query) {
        if (!ready) return
        const ticket = ++activeSearch
        if (!query) { reader.clearSearch(); return }
        try {
            for await (const result of reader.search({ query })) {
                if (ticket !== activeSearch) break
                post('search', { result })
            }
        } catch (error) {
            if (ticket === activeSearch) post('error', { message: String(error.message ?? error) })
        }
    },
}

post('ready')
