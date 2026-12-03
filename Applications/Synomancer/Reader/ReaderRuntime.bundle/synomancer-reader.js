import './view.js'
import { EPUB } from './epub.js'
import { MOBI } from './mobi.js'
import { Overlayer } from './overlayer.js'
import { unzlibSync } from './vendor/fflate.js'
import { configure, ZipReader } from './vendor/zip.js'
import { chapterPassages, passageRange } from './reader-search-text.js'

const RESOURCE_LIMIT = 48 * 1024 * 1024
const BOOK_EXPANSION_LIMIT = 1536 * 1024 * 1024
const SOURCE_URL = 'synoreader://reader/book'
const parser = new DOMParser()
const serializer = new XMLSerializer()
const documentPolicy = "default-src 'none'; script-src 'none'; style-src 'unsafe-inline' blob:; img-src blob: data:; font-src blob: data:; form-action 'none'; base-uri 'none'"
const htmlTypes = new Set(['application/xhtml+xml', 'text/html', 'image/svg+xml'])
const blockedTags = new Set(['script', 'iframe', 'frame', 'frameset', 'object', 'embed', 'applet', 'base', 'foreignobject', 'form', 'input', 'button', 'textarea', 'select', 'audio', 'video'])
const post = (event, data = {}) => window.webkit.messageHandlers.reader.postMessage(JSON.stringify({ event, ...data }))

let reader
let book
let activeSearch = 0
let ready = false
let lastLocation
let userNavigation = false
let progress
let navigationVersion = 0
let applyingAppearance = false
let appearanceQueue = Promise.resolve()
let textMarks = []
let nativePageCurl = false
let pageTurnEffect = 'curl'
let searchChapter
let indexedSearchOverlay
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
        if (entry.encrypted) throw new Error('This EPUB is protected by DRM')
        size += entry.uncompressedSize
        if (!Number.isSafeInteger(size) || size > BOOK_EXPANSION_LIMIT
            || entry.uncompressedSize > RESOURCE_LIMIT || entries.size >= 20_000) {
            throw new Error('The EPUB archive exceeds resource limits')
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
        if (document.querySelector('parsererror') || Array.from(document.getElementsByTagNameNS('*', 'EncryptionMethod'))
            .some(element => !allowed.has(element.getAttribute('Algorithm')))) {
            throw new Error('This EPUB is protected by DRM')
        }
    }
    return new EPUB({
        loadText, loadBlob,
        getSize: name => entries.get(name.normalize('NFC'))?.uncompressedSize ?? 0,
    }).init()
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
    const { cfi, range, fraction } = detail
    const index = reader.renderer.getContents().find(item => item.doc === range?.startContainer?.ownerDocument)?.index
    return {
        schemaVersion: 1,
        selector: cfi,
        resource: index == null ? undefined : String(book.sections[index].id),
        quote: range?.toString().slice(0, 200) || undefined,
        progression: typeof fraction === 'number' ? fraction : undefined,
    }
}

function textSelection(document, index) {
    const selection = document.getSelection()
    if (!selection || selection.isCollapsed || selection.rangeCount !== 1) return undefined
    const range = selection.getRangeAt(0)
    const quote = range.toString().trim().slice(0, 768)
    if (!quote) return undefined
    const prefix = range.startContainer.nodeValue?.slice(Math.max(0, range.startOffset - 72), range.startOffset)
    const suffix = range.endContainer.nodeValue?.slice(range.endOffset, range.endOffset + 72)
    return {
        schemaVersion: 1,
        selector: reader.getCFI(index, range),
        resource: String(book.sections[index].id),
        quote, prefix, suffix,
    }
}

function speechSegments(selector) {
    if (!ready) return []
    const source = selector ?? lastLocation?.selector
    const position = source ? reader.resolveNavigation(source) : null
    const contents = reader.renderer.getContents()
    const doc = (position ? contents.find(item => item.index === position.index) : contents[0])?.doc
    const root = doc?.body ?? doc?.documentElement
    if (!root) return []

    const target = selector ? position?.anchor?.(doc) : reader.lastLocation?.range
    const scope = doc.createRange()
    scope.selectNodeContents(root)
    if (target?.startContainer && root.contains(target.startContainer)) {
        scope.setStart(target.startContainer, target.startOffset)
        if (selector) scope.setEnd(target.endContainer, target.endOffset)
    } else if (selector) return []

    const contexts = new WeakMap()
    const silentTags = new Set(['head', 'style', 'script', 'rt', 'rp', 'title', 'desc'])
    const speechContext = element => {
        if (!element) return { language: doc.documentElement.getAttribute('lang') || doc.documentElement.getAttribute('xml:lang') }
        if (contexts.has(element)) return contexts.get(element)
        const parent = speechContext(element.parentElement)
        const style = doc.defaultView.getComputedStyle(element)
        const context = {
            silent: parent.silent || silentTags.has(element.localName) || element.hasAttribute('hidden')
                || element.getAttribute('aria-hidden') === 'true' || style.display === 'none' || style.visibility === 'hidden',
            language: element.getAttribute('lang') || element.getAttribute('xml:lang') || parent.language,
            block: style.display.startsWith('inline') || style.display === 'contents' ? parent.block : element,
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
    return segments
}

function redrawMarks() {
    for (const mark of textMarks) void reader.addAnnotation(mark).catch(() => {})
}

function normalizedQuote(value) {
    return value.normalize('NFC').replace(/\s+/g, ' ').trim()
}

function metadataText(value) {
    if (typeof value === 'string') return value.slice(0, 512)
    if (Array.isArray(value)) return value.map(metadataText).filter(Boolean).join(', ').slice(0, 512)
    if (!value || typeof value !== 'object') return ''
    if (value.name) return metadataText(value.name)
    return Object.values(value).find(item => typeof item === 'string')?.slice(0, 512) ?? ''
}

async function sendPreview(publication) {
    const title = metadataText(publication.metadata?.title)
    const author = metadataText(publication.metadata?.author)
    let cover
    try {
        const blob = await publication.getCover?.()
        if (blob && blob.size > 0 && blob.size <= 8 * 1024 * 1024) {
            const image = await createImageBitmap(blob, { resizeWidth: 144 })
            if (image.height <= 320) {
                const canvas = document.createElement('canvas')
                canvas.width = image.width
                canvas.height = image.height
                const graphics = canvas.getContext('2d', { alpha: false })
                graphics.fillStyle = 'white'
                graphics.fillRect(0, 0, canvas.width, canvas.height)
                graphics.drawImage(image, 0, 0)
                cover = canvas.toDataURL('image/jpeg', 0.70).split(',')[1]
            }
            image.close()
        }
    } catch {}
    if (title || author || cover) post('preview', { title, author, cover })
}

function readingProgress(detail) {
    return {
        chapter: detail.tocItem?.label,
        page: detail.pageItem?.label,
        sectionIndex: detail.section?.current,
        sectionCount: detail.section?.total,
        fraction: Number.isFinite(detail.fraction) ? detail.fraction : null,
    }
}

function announceLocation(reading) {
    if (lastLocation) post('location', { location: lastLocation, progress, reading })
}

function startNavigation() {
    navigationVersion++
    userNavigation = true
}

function prepareJump() {
    if (lastLocation?.selector) reader.history.replaceState(lastLocation.selector)
    startNavigation()
}

function announceHistory() {
    post('history', { canGoBack: reader.history.canGoBack, canGoForward: reader.history.canGoForward })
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

function installPageSwipe(target, doc) {
    let gesture
    const canTurn = () => ready && !applyingAppearance && !reader.renderer.scrolled
        && (globalThis.visualViewport?.scale ?? 1) < 1.01
        && (!reader.isFixedLayout || reader.renderer.scrollWidth <= reader.renderer.clientWidth + 1)

    target.addEventListener('touchstart', event => {
        const touch = event.touches[0]
        const element = event.target?.nodeType === Node.ELEMENT_NODE ? event.target : event.target?.parentElement
        if (!canTurn() || event.touches.length !== 1 || doc.getSelection()?.isCollapsed === false
            || element?.closest('input, textarea, select, button, [contenteditable]:not([contenteditable="false"])')) {
            gesture = null
            return
        }
        gesture = { id: touch.identifier, x: touch.clientX, y: touch.clientY, time: event.timeStamp, axis: null }
    }, { passive: true })

    target.addEventListener('touchmove', event => {
        if (!gesture) return
        const touch = event.touches[0]
        if (!canTurn() || event.touches.length !== 1 || touch.identifier !== gesture.id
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
        if (!swipe?.axis || !canTurn() || event.touches.length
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
        const rtl = (reader.renderer.pageDirection ?? book.dir) === 'rtl'
        const advance = swipe.axis === 'x' && rtl ? delta > 0 : delta < 0
        const sweep = swipe.axis === 'x' ? (delta < 0 ? 'left' : 'right') : (delta < 0 ? 'up' : 'down')
        void window.reader.navigate(advance ? 'next' : 'previous', sweep)
    }, { passive: false })

    target.addEventListener('touchcancel', () => { gesture = null })
}

function setAppearance(options = {}) {
    pageTurnEffect = options.pageTurnEffect === 'instant' ? 'instant' : 'curl'
    const renderer = reader.renderer
    if (reader.isFixedLayout) {
        const zoom = { fitPage: 'fit-page', fitWidth: 'fit-width', actualSize: '1' }
        renderer.setAttribute('zoom', zoom[options.fixedZoom] ?? 'fit-page')
        const touchAction = options.fixedZoom === 'actualSize' ? 'auto' : 'pan-y pinch-zoom'
        renderer.style.touchAction = touchAction
        for (const { doc } of renderer.getContents()) {
            if (doc) doc.documentElement.style.touchAction = touchAction
        }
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
    userNavigation = false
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
        announceLocation(before !== navigationVersion && userNavigation && lastLocation?.selector !== anchor)
    }
}

async function openBook({ format, size, position, appearance, pageCurl }) {
    try {
        nativePageCurl = pageCurl === true
        const source = new PublicationBytes(size)
        book = format === 'epub'
            ? await openEPUB(source)
            : await new MOBI({ unzlib: unzlibSync }).open(source)
        if (!book.sections?.length) throw new Error('The publication contains no readable sections')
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
            if (ready && !applyingAppearance) announceLocation(userNavigation)
        })
        reader.addEventListener('link', prepareJump)
        reader.history.addEventListener('index-change', () => { if (ready) announceHistory() })
        reader.addEventListener('create-overlay', () => queueMicrotask(redrawMarks))
        reader.addEventListener('draw-annotation', ({ detail: { draw, annotation, range } }) => {
            if (!range?.toString || !Object.hasOwn(markColors, annotation.color)) return
            if (annotation.quote && !normalizedQuote(range.toString()).startsWith(normalizedQuote(annotation.quote))) return
            draw(Overlayer.highlight, { color: markColors[annotation.color] })
        })
        reader.addEventListener('load', ({ detail: { doc, index } }) => {
            if (reader.isFixedLayout) doc.documentElement.style.touchAction = reader.renderer.style.touchAction
            installPageSwipe(doc, doc)
            installReadingTap(doc, doc)
            doc.addEventListener('selectionchange', () => {
                if (ready) post('selection', { location: textSelection(doc, index) })
            })
            for (const event of ['pointerdown', 'touchstart', 'wheel', 'keydown']) {
                doc.addEventListener(event, event => {
                    if (event.isTrusted) startNavigation()
                }, { passive: true })
            }
        })
        document.body.append(reader)
        await reader.open(book)
        installPageSwipe(reader.renderer, document)
        installReadingTap(reader.renderer, document)
        setAppearance(appearance)
        await reader.init({ lastLocation: position?.selector, showTextStart: true })
        ready = true
        const pages = (book.pageList ?? []).filter(item => typeof item.href === 'string' && typeof item.label === 'string')
            .map(item => ({ label: item.label, href: item.href }))
        post('opened', { toc: book.toc ?? [], pages, location: lastLocation, progress, fixed: reader.isFixedLayout,
            searchUnits: book.sections.length })
        announceHistory()
        void sendPreview(book)
    } catch (error) {
        post('error', { message: String(error.message ?? error) })
    }
}

async function turnPage(direction) {
    startNavigation()
    if (direction === 'previous') await reader.prev()
    else await reader.next()
}

function pageSweep(direction, input) {
    if (['left', 'right', 'up', 'down'].includes(input)) return input
    if (reader.renderer.verticalWriting) return direction === 'next' ? 'up' : 'down'
    const rtl = (reader.renderer.pageDirection ?? book.dir) === 'rtl'
    return (direction === 'next') !== rtl ? 'left' : 'right'
}

function loadSearchChapter(index) {
    if (!Number.isSafeInteger(index) || !book.sections[index]) throw new Error('Invalid search chapter')
    if (searchChapter?.index === index) return searchChapter.promise
    const section = book.sections[index]
    const promise = section.createDocument ? section.createDocument().then(chapterPassages) : Promise.resolve([])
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

window.reader = {
    openBook,
    speechSegments,
    async selectionText(cfi) {
        if (!ready || typeof cfi !== 'string') return null
        const resolved = await reader.resolveNavigation(cfi)
        if (typeof resolved?.anchor !== 'function') return null
        const content = reader.renderer.getContents().find(item => item.index === resolved.index)
        return (content?.doc ? resolved.anchor(content.doc)?.toString() : null) ?? null
    },
    async setMarks(values) {
        if (!ready) return
        const marks = values.filter(item => typeof item.location?.selector === 'string'
            && Object.hasOwn(markColors, item.color)).map(item => ({
            value: item.location.selector, quote: item.location.quote, color: item.color,
        }))
        const retained = new Set(marks.map(mark => mark.value))
        for (const mark of textMarks) {
            if (!retained.has(mark.value)) await reader.deleteAnnotation(mark).catch(() => {})
        }
        textMarks = marks
        redrawMarks()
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
        if (direction === 'location' || direction === 'fraction') prepareJump()
        else startNavigation()
        if (direction === 'back') reader.history.back()
        else if (direction === 'forward') reader.history.forward()
        else if (direction === 'fraction' && Number.isFinite(value)) await reader.goToFraction(Math.max(0, Math.min(1, value)))
        else if (direction === 'location') await reader.goTo(value)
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
    clearIndexedSearch,
    async goToIndexedSearchHit(index, passage, offset, length, match) {
        if (!ready) return false
        await appearanceQueue.catch(() => {})
        const chapter = await loadSearchChapter(index)
        const target = chapter[passage]
        const range = passageRange(target, offset, length)
        if (!range || target.text.slice(offset, offset + length) !== match) return false
        clearIndexedSearch()
        reader.clearSearch()
        const selector = reader.getCFI(index, range)
        prepareJump()
        const destination = await reader.goTo(selector)
        const page = reader.renderer.getContents().find(item => item.index === index && item.overlayer)
        if (destination && page?.doc) {
            const anchor = destination.anchor?.(page.doc)
            if (anchor) {
                const key = 'foliate-search:reader-index'
                page.overlayer.add(key, anchor, Overlayer.outline)
                indexedSearchOverlay = { key, overlayer: page.overlayer }
            }
        }
        return Boolean(destination)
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
