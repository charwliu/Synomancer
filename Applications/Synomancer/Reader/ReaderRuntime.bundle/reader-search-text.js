const blocks = 'address,article,aside,blockquote,caption,dd,div,dt,figcaption,h1,h2,h3,h4,h5,h6,li,p,pre,section,td,th'
const excluded = 'head,script,style,template,[hidden]'
const excludedFromSearch = `${excluded},ruby rt,ruby rp,ruby rtc`

export function chapterPassages(doc) {
    const root = doc.body ?? doc.documentElement
    return collectPassages(root, excluded)
}

// Use the same paragraph and line-break boundaries when capturing and resolving a selection.
export function rangeText(range) {
    if (range.startContainer === range.endContainer && range.startContainer.nodeType === Node.TEXT_NODE) {
        return range.toString()
    }
    return collectPassages(range.cloneContents(), excluded, '\n').map(passage => passage.text).join('\n')
}

export function searchPassages(doc) {
    const root = doc.body ?? doc.documentElement
    if (!root) return []
    // Keep base text contiguous. Index the rendered ruby annotations separately from the paragraph.
    const body = collectPassages(root, excludedFromSearch)
    for (const annotation of root.querySelectorAll('ruby rt')) {
        if (!annotation.closest(excluded) && !annotation.parentElement?.closest('rt')) {
            body.push(...collectPassages(annotation, excludedFromSearch))
        }
    }
    return body
}

function collectPassages(root, excludedElements, breakText = ' ') {
    if (!root) return []
    const walker = root.ownerDocument.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT | NodeFilter.SHOW_CDATA_SECTION, {
        acceptNode(node) {
            if (node.nodeType !== Node.ELEMENT_NODE) return NodeFilter.FILTER_ACCEPT
            if (node.matches(excludedElements)) return NodeFilter.FILTER_REJECT
            return node.localName.toLowerCase() === 'br' ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP
        },
    })
    const passages = []
    let block
    let nodes = []
    let strings = []
    const commit = () => {
        const text = strings.join('')
        if (text.trim()) passages.push({ text, nodes })
        nodes = []
        strings = []
    }
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        const lineBreak = node.nodeType === Node.ELEMENT_NODE
        const text = lineBreak ? breakText : node.nodeValue
        if (!text?.length) continue
        const next = node.parentElement?.closest(blocks) ?? root
        if (next !== block) {
            commit()
            block = next
        }
        nodes.push(lineBreak ? null : node)
        strings.push(text)
    }
    commit()
    return passages
}

export function passageRange(passage, offset, length) {
    if (!passage || !Number.isSafeInteger(offset) || !Number.isSafeInteger(length)
        || offset < 0 || length < 1 || offset + length > passage.text.length) return null
    let start
    let consumed = 0
    for (const node of passage.nodes) {
        const next = consumed + (node?.length ?? 1)
        if (node && !start && offset < next) start = { node, offset: offset - consumed }
        if (node && start && offset + length <= next) {
            const range = node.ownerDocument.createRange()
            range.setStart(start.node, start.offset)
            range.setEnd(node, offset + length - consumed)
            return range
        }
        consumed = next
    }
    return null
}

export function indexedPassageRange(passages, passage, offset, length, match) {
    const target = passages[passage]
    if (!target || target.text.slice(offset, offset + length) !== match) return null
    const range = passageRange(target, offset, length)
    if (!range) return null
    // The navigation anchor can span ruby readings and inline elements. Draw only
    // the text runs that contributed to the indexed match.
    const runs = []
    let consumed = 0
    for (const node of target.nodes) {
        const end = consumed + (node?.length ?? 1)
        const from = Math.max(offset, consumed)
        const to = Math.min(offset + length, end)
        if (node && from < to) {
            const run = node.ownerDocument.createRange()
            run.setStart(node, from - consumed)
            run.setEnd(node, to - consumed)
            runs.push(run)
        }
        if (end >= offset + length) break
        consumed = end
    }
    return { range, geometry: { getClientRects: () => runs.flatMap(run => Array.from(run.getClientRects())) } }
}
