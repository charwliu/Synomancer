const blocks = 'address,article,aside,blockquote,caption,dd,div,dt,figcaption,h1,h2,h3,h4,h5,h6,li,p,pre,section,td,th'
const excluded = 'head,script,style,template,[hidden]'

export function chapterPassages(doc) {
    const root = doc.body ?? doc.documentElement
    if (!root) return []
    const walker = doc.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT | NodeFilter.SHOW_CDATA_SECTION, {
        acceptNode(node) {
            if (node.nodeType !== Node.ELEMENT_NODE) return NodeFilter.FILTER_ACCEPT
            if (node.matches(excluded)) return NodeFilter.FILTER_REJECT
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
        const text = lineBreak ? ' ' : node.nodeValue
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
