import { validPagePoint } from './reader-anchors.js'

const centerPoint = Object.freeze({ x: 0.5, y: 0.5 })
const unitCoordinate = value => Math.round(Math.min(1, Math.max(0, value)) * 10000) / 10000

const parseViewport = str => str
    ?.split(/[,;\s]/) // NOTE: technically, only the comma is valid
    ?.filter(x => x)
    ?.map(x => x.split('=').map(x => x.trim()))

const getViewport = (doc, viewport) => {
    // use `viewBox` for SVG
    if (doc.documentElement.localName === 'svg') {
        const [, , width, height] = doc.documentElement
            .getAttribute('viewBox')?.split(/\s/) ?? []
        return { width, height }
    }

    // get `viewport` `meta` element
    const meta = parseViewport(doc.querySelector('meta[name="viewport"]')
        ?.getAttribute('content'))
    if (meta) return Object.fromEntries(meta)

    // fallback to book's viewport
    if (typeof viewport === 'string') return parseViewport(viewport)
    if (viewport?.width && viewport.height) return viewport

    // if no viewport (possibly with image directly in spine), get image size
    const img = doc.querySelector('img')
    if (img) return { width: img.naturalWidth, height: img.naturalHeight }

    // just show *something*, i guess...
    console.warn(new Error('Missing viewport properties'))
    return { width: 1000, height: 2000 }
}

export class FixedLayout extends HTMLElement {
    static observedAttributes = ['zoom']
    #root = this.attachShadow({ mode: 'closed' })
    #observer = new ResizeObserver(() => this.#render())
    #spreads
    #index = -1
    defaultViewport
    spread
    #portrait = false
    #left
    #right
    #center
    #side
    #zoom
    #magnification = 1
    #pinch
    #horizontalOverflow = false
    #point = centerPoint
    #scrollOffset = { left: 0, top: 0 }
    #didScroll
    #spreadQueue = Promise.resolve()
    constructor() {
        super()

        const sheet = new CSSStyleSheet()
        this.#root.adoptedStyleSheets = [sheet]
        sheet.replaceSync(`:host {
            width: 100%;
            height: 100%;
            display: flex;
            direction: ltr;
            justify-content: safe center;
            align-items: safe center;
            overflow: auto;
            touch-action: pan-y;
        }`)

        this.#observer.observe(this)
        this.addEventListener('scroll', () => this.#readScrollPosition())
    }
    attributeChangedCallback(name, _, value) {
        switch (name) {
            case 'zoom':
                this.#zoom = value !== 'fit-width' && value !== 'fit-page'
                    ? parseFloat(value) : value
                this.#magnification = 1
                this.#pinch = null
                this.#render()
                break
        }
    }
    async #createFrame({ index, src: srcOption }) {
        const srcOptionIsString = typeof srcOption === 'string'
        const src = srcOptionIsString ? srcOption : srcOption?.src
        const onZoom = srcOptionIsString ? null : srcOption?.onZoom
        const element = document.createElement('div')
        element.style.position = 'relative'
        element.setAttribute('dir', 'ltr')
        const iframe = document.createElement('iframe')
        element.append(iframe)
        Object.assign(iframe.style, {
            border: '0',
            display: 'none',
            overflow: 'hidden',
        })
        // `allow-scripts` is needed for events because of WebKit bug
        // https://bugs.webkit.org/show_bug.cgi?id=218086
        iframe.setAttribute('sandbox', 'allow-same-origin allow-scripts')
        iframe.setAttribute('scrolling', 'no')
        iframe.setAttribute('part', 'filter')
        this.#root.append(element)
        if (!src) return { blank: true, element, iframe }
        return new Promise(resolve => {
            iframe.addEventListener('load', () => {
                const doc = iframe.contentDocument
                this.dispatchEvent(new CustomEvent('load', { detail: { doc, index } }))
                const { width, height } = getViewport(doc, this.defaultViewport)
                const frame = {
                    element, iframe, index,
                    width: parseFloat(width),
                    height: parseFloat(height),
                    onZoom,
                }
                this.dispatchEvent(new CustomEvent('create-overlayer', {
                    detail: {
                        doc, index,
                        attach: overlayer => {
                            frame.overlayer = overlayer
                            element.append(overlayer.element)
                            doc.fonts?.ready.then(() => {
                                if (element.isConnected) overlayer.redraw()
                            })
                        },
                    },
                }))
                resolve(frame)
            }, { once: true })
            iframe.src = src
        })
    }
    #render(focus) {
        const side = this.#side
        if (!side) return
        const left = this.#left ?? {}
        const right = this.#center ?? this.#right ?? {}
        const target = side === 'left' ? left : right
        const { width, height } = this.getBoundingClientRect()
        const portrait = this.spread !== 'both' && this.spread !== 'portrait'
            && height > width
        this.#portrait = portrait
        const blankWidth = left.width ?? right.width ?? 0
        const blankHeight = left.height ?? right.height ?? 0

        const baseScale = typeof this.#zoom === 'number' && !isNaN(this.#zoom)
            ? this.#zoom
            : (this.#zoom === 'fit-width'
                ? (portrait || this.#center
                    ? width / (target.width ?? blankWidth)
                    : width / ((left.width ?? blankWidth) + (right.width ?? blankWidth)))
                : (portrait || this.#center
                    ? Math.min(
                        width / (target.width ?? blankWidth),
                        height / (target.height ?? blankHeight))
                    : Math.min(
                        width / ((left.width ?? blankWidth) + (right.width ?? blankWidth)),
                        height / Math.max(
                            left.height ?? blankHeight,
                            right.height ?? blankHeight)))
            ) || 1
        const scale = (Number.isFinite(baseScale) && baseScale > 0 ? baseScale : 1) * this.#magnification

        const transform = frame => {
            const { element, iframe, width, height, blank, onZoom, overlayer } = frame
            if (!iframe) return
            if (onZoom) onZoom({ doc: frame.iframe.contentDocument, scale })
            const iframeScale = onZoom ? scale : 1
            Object.assign(iframe.style, {
                width: `${width * iframeScale}px`,
                height: `${height * iframeScale}px`,
                transform: onZoom ? 'none' : `scale(${scale})`,
                transformOrigin: 'top left',
                display: blank ? 'none' : 'block',
            })
            if (overlayer) {
                Object.assign(overlayer.element.style, {
                    width: iframe.style.width,
                    height: iframe.style.height,
                    transform: iframe.style.transform,
                    transformOrigin: iframe.style.transformOrigin,
                })
                if (onZoom) overlayer.redraw()
            }
            Object.assign(element.style, {
                width: `${(width ?? blankWidth) * scale}px`,
                height: `${(height ?? blankHeight) * scale}px`,
                overflow: 'hidden',
                display: 'block',
                flexShrink: '0',
                marginBlock: 'auto',
            })
            if (portrait && frame !== target) {
                element.style.display = 'none'
            }
        }
        if (this.#center) {
            transform(this.#center)
        } else {
            transform(left)
            transform(right)
        }
        const horizontalOverflow = this.scrollWidth > this.clientWidth + 1
        const touchAction = horizontalOverflow ? 'pan-x pan-y' : 'pan-y'
        this.style.touchAction = touchAction
        for (const { doc } of this.getContents()) {
            if (doc?.documentElement) doc.documentElement.style.touchAction = touchAction
        }
        this.#scrollToPoint(focus)
        if (horizontalOverflow !== this.#horizontalOverflow) {
            this.#horizontalOverflow = horizontalOverflow
            this.dispatchEvent(new CustomEvent('horizontal-overflow', { detail: horizontalOverflow }))
        }
    }

    #activeFrame() {
        return this.#center ?? (this.#side === 'left' ? this.#left : this.#right)
    }

    #selectVisibleFrame(x) {
        const active = this.#activeFrame()
        for (const [side, frame] of [['left', this.#left], ['right', this.#right]]) {
            if (!frame || frame.blank || frame === active) continue
            const bounds = frame.element.getBoundingClientRect()
            if (bounds.width && x >= bounds.left && x <= bounds.right) {
                this.#side = side
                return frame
            }
        }
        return active
    }

    #viewportCenter() {
        const viewport = this.getBoundingClientRect()
        return {
            x: viewport.left + this.clientLeft + this.clientWidth / 2,
            y: viewport.top + this.clientTop + this.clientHeight / 2,
        }
    }

    #scrollToPoint(focus) {
        const frame = this.#activeFrame()
        if (!frame || frame.blank) return
        const page = frame.element.getBoundingClientRect()
        if (!page.width || !page.height) return
        const { x, y } = focus?.center ?? this.#viewportCenter()
        const point = focus?.point ?? this.#point
        this.scrollLeft += page.left + page.width * point.x - x
        this.scrollTop += page.top + page.height * point.y - y
        this.#scrollOffset = { left: this.scrollLeft, top: this.scrollTop }
    }

    beginMagnifying(center) {
        if (!Number.isFinite(center.x) || !Number.isFinite(center.y)) return false
        const frame = this.#selectVisibleFrame(center.x)
        const page = frame?.element.getBoundingClientRect()
        if (!page?.width || !page.height) return false
        clearTimeout(this.#didScroll)
        this.#pinch = { initialMagnification: this.#magnification, index: frame.index,
            point: { x: unitCoordinate((center.x - page.left) / page.width),
                y: unitCoordinate((center.y - page.top) / page.height) } }
        return true
    }

    magnifyBy(ratio, center) {
        const gesture = this.#pinch
        const frame = this.#activeFrame()
        if (!gesture || frame?.index !== gesture.index || !Number.isFinite(ratio) || ratio <= 0) return
        if (!Number.isFinite(center.x) || !Number.isFinite(center.y)) return
        this.#magnification = Math.min(6, Math.max(1, gesture.initialMagnification * ratio))
        this.#render({ center, point: gesture.point })
        const page = frame.element.getBoundingClientRect()
        const viewport = this.#viewportCenter()
        if (page.width && page.height) {
            this.#point = {
                x: this.scrollWidth > this.clientWidth + 1 ? unitCoordinate((viewport.x - page.left) / page.width) : gesture.point.x,
                y: this.scrollHeight > this.clientHeight + 1 ? unitCoordinate((viewport.y - page.top) / page.height) : gesture.point.y,
            }
            this.#reportLocation('anchor')
        }
    }

    endMagnifying() {
        this.#pinch = null
    }

    resetMagnification() {
        this.endMagnifying()
        this.#magnification = 1
        this.#render()
    }

    #readScrollPosition() {
        const offset = { left: this.scrollLeft, top: this.scrollTop }
        if (offset.left === this.#scrollOffset.left && offset.top === this.#scrollOffset.top) return
        const movedHorizontally = offset.left !== this.#scrollOffset.left
        const movedVertically = offset.top !== this.#scrollOffset.top
        this.#scrollOffset = offset
        if (this.#pinch) return
        const { x, y } = this.#viewportCenter()
        const active = this.#activeFrame()
        const frame = this.#selectVisibleFrame(x)
        const page = frame?.element.getBoundingClientRect()
        if (!page?.width || !page.height) return
        this.#point = {
            x: movedHorizontally || frame !== active ? unitCoordinate((x - page.left) / page.width) : this.#point.x,
            y: movedVertically || frame !== active ? unitCoordinate((y - page.top) / page.height) : this.#point.y,
        }
        this.#reportLocation('anchor')
        clearTimeout(this.#didScroll)
        this.#didScroll = setTimeout(() => this.#reportLocation('scroll'), 160)
    }

    pointForTextRange(range, index) {
        const frame = [this.#center, this.#left, this.#right].find(item => item?.index === index)
        const rect = range?.getBoundingClientRect?.()
        const width = frame?.iframe.clientWidth
        const height = frame?.iframe.clientHeight
        if (!rect || !width || !height || (!rect.width && !rect.height)) return null
        return { x: unitCoordinate((rect.left + rect.right) / 2 / width),
            y: unitCoordinate((rect.top + rect.bottom) / 2 / height) }
    }
    async #showSpread({ left, right, center, side }) {
        this.#root.replaceChildren()
        this.#left = null
        this.#right = null
        this.#center = null
        if (center) {
            this.#center = await this.#createFrame(center)
            this.#side = 'center'
            this.#render()
        } else {
            this.#left = await this.#createFrame(left)
            this.#right = await this.#createFrame(right)
            this.#side = this.#left.blank ? 'right'
                : this.#right.blank ? 'left' : side
            this.#render()
        }
    }
    #goLeft() {
        if (this.#center || this.#left?.blank) return
        if (this.#portrait && this.#left?.element?.style?.display === 'none') {
            this.#side = 'left'
            this.#point = centerPoint
            clearTimeout(this.#didScroll)
            this.#render()
            this.#reportLocation('page')
            return true
        }
    }
    #goRight() {
        if (this.#center || this.#right?.blank) return
        if (this.#portrait && this.#right?.element?.style?.display === 'none') {
            this.#side = 'right'
            this.#point = centerPoint
            clearTimeout(this.#didScroll)
            this.#render()
            this.#reportLocation('page')
            return true
        }
    }
    open(book) {
        this.book = book
        const { rendition } = book
        this.spread = rendition?.spread
        this.defaultViewport = rendition?.viewport

        const rtl = book.dir === 'rtl'
        const ltr = !rtl
        this.rtl = rtl

        if (rendition?.spread === 'none')
            this.#spreads = book.sections.map(section => ({ center: section }))
        else this.#spreads = book.sections.reduce((arr, section, i) => {
            const last = arr[arr.length - 1]
            const { pageSpread } = section
            const newSpread = () => {
                const spread = {}
                arr.push(spread)
                return spread
            }
            if (pageSpread === 'center') {
                const spread = last.left || last.right ? newSpread() : last
                spread.center = section
            }
            else if (pageSpread === 'left') {
                const spread = last.center || last.left || ltr && i ? newSpread() : last
                spread.left = section
            }
            else if (pageSpread === 'right') {
                const spread = last.center || last.right || rtl && i ? newSpread() : last
                spread.right = section
            }
            else if (ltr) {
                if (last.center || last.right) newSpread().left = section
                else if (last.left || !i) last.right = section
                else last.left = section
            }
            else {
                if (last.center || last.left) newSpread().right = section
                else if (last.right || !i) last.left = section
                else last.right = section
            }
            return arr
        }, [{}])
    }
    get index() {
        const spread = this.#spreads[this.#index]
        const section = spread?.center ?? (this.#side === 'left'
            ? spread.left ?? spread.right : spread.right ?? spread.left)
        return this.book.sections.indexOf(section)
    }
    #reportLocation(reason) {
        this.dispatchEvent(new CustomEvent('relocate', { detail:
            { reason, range: null, index: this.index, pagePoint: this.#point, fraction: 0, size: 1, reachedSectionEnd: true } }))
    }
    get showsSinglePage() { return this.#portrait }
    getPositionGroups() {
        const indices = new Map(this.book.sections.map((section, index) => [section, index]))
        const groups = this.book.sections.map((_, index) => [index])
        for (const { left, right, center } of this.#spreads) {
            const pages = [left, right, center].flatMap(section => indices.has(section) ? [indices.get(section)] : [])
                .sort((a, b) => a - b)
            for (const index of pages) groups[index] = pages
        }
        return groups
    }
    getSpreadOf(section) {
        const spreads = this.#spreads
        for (let index = 0; index < spreads.length; index++) {
            const { left, right, center } = spreads[index]
            if (left === section) return { index, side: 'left' }
            if (right === section) return { index, side: 'right' }
            if (center === section) return { index, side: 'center' }
        }
    }
    goToSpread(index, side, reason, destination) {
        const navigate = () => this.#navigateToSpread(index, side, reason, destination)
        this.#spreadQueue = this.#spreadQueue.catch(() => {}).then(navigate)
        return this.#spreadQueue
    }

    async #navigateToSpread(index, side, reason, destination) {
        if (index < 0 || index > this.#spreads.length - 1) return
        const point = validPagePoint(destination?.pagePoint) ? destination.pagePoint : centerPoint
        if (index === this.#index) {
            this.endMagnifying()
            clearTimeout(this.#didScroll)
            this.#point = point
            this.#side = side
            this.#render()
            this.#finishNavigation(reason, destination)
            return
        }
        const spread = this.#spreads[index]
        let frames
        if (spread.center) {
            const index = this.book.sections.indexOf(spread.center)
            const src = await spread.center?.load?.()
            frames = { center: { index, src } }
        } else {
            const indexL = this.book.sections.indexOf(spread.left)
            const indexR = this.book.sections.indexOf(spread.right)
            const srcL = await spread.left?.load?.()
            const srcR = await spread.right?.load?.()
            const left = { index: indexL, src: srcL }
            const right = { index: indexR, src: srcR }
            frames = { left, right, side }
        }
        clearTimeout(this.#didScroll)
        this.endMagnifying()
        this.#index = index
        this.#point = point
        await this.#showSpread(frames)
        this.#finishNavigation(reason, destination)
    }

    #finishNavigation(reason, destination) {
        if (destination?.anchor && !validPagePoint(destination.pagePoint)) {
            const frame = this.#activeFrame()
            if (frame && !frame.blank) {
                // A page-level CFI may have no text range.
                try {
                    const range = destination.anchor(frame.iframe.contentDocument)
                    const point = this.pointForTextRange(range, frame.index)
                    if (point) {
                        this.#point = point
                        this.#scrollToPoint()
                    }
                } catch {}
            }
        }
        this.#reportLocation(reason)
    }
    async select(target) {
        await this.goTo(target)
        // TODO
    }
    async goTo(target) {
        const { book } = this
        const resolved = await target
        const section = book.sections[resolved?.index]
        if (!section) return false
        const { index, side } = this.getSpreadOf(section)
        await this.goToSpread(index, side, 'navigation', resolved)
        return this.index === resolved.index
    }
    async next() {
        const s = this.rtl ? this.#goLeft() : this.#goRight()
        if (!s) return this.goToSpread(this.#index + 1, this.rtl ? 'right' : 'left', 'page')
    }
    async prev() {
        const s = this.rtl ? this.#goRight() : this.#goLeft()
        if (!s) return this.goToSpread(this.#index - 1, this.rtl ? 'left' : 'right', 'page')
    }
    getContents() {
        return [this.#center, this.#left, this.#right].filter(frame => frame && !frame.blank)
            .map(({ iframe, index, overlayer }) => ({ doc: iframe.contentDocument, index, overlayer }))
    }
    destroy() {
        this.#observer.unobserve(this)
        clearTimeout(this.#didScroll)
    }
}

customElements.define('foliate-fxl', FixedLayout)
