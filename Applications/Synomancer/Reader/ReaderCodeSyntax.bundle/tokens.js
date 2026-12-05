"use strict";

// These palette entries match ReaderCodeToken.Kind.
const readerCodeScopes = {
    keyword: 1, selector_tag: 1, variable_language: 1,
    string: 2, char: 2, regexp: 2, selector_attr: 2, selector_pseudo: 2,
    number: 3, literal: 3, symbol: 3,
    comment: 4, quote: 4, doctag: 4,
    type: 5, built_in: 5, selector_class: 5,
    title: 6, name: 6, attr: 6, attribute: 6, property: 6, selector_id: 6,
    meta: 7, section: 7,
    addition: 8, deletion: 9,
    subst: 0, params: 0
};
const readerCodeEntities = { "&lt;": "<", "&gt;": ">", "&amp;": "&", "&quot;": '"', "&#x27;": "'" };

function readerCodeTokens(source, language) {
    if (!readerHighlight.getLanguage(language)) return [];
    const html = readerHighlight.highlight(source, { language, ignoreIllegals: true }).value;
    const parts = /<span class="([^"]+)">|<\/span>|&(?:lt|gt|amp|quot|#x27);|[^<&]+/g;
    const tokens = [];
    const scopes = [0];
    let cursor = 0;
    let offset = 0;
    for (const part of html.matchAll(parts)) {
        if (part.index !== cursor) return [];
        cursor += part[0].length;
        if (part[1]) {
            const scope = /^hljs-([\w-]+)/.exec(part[1])?.[1]?.replaceAll("-", "_");
            scopes.push(Object.hasOwn(readerCodeScopes, scope) ? readerCodeScopes[scope] : scopes.at(-1));
        } else if (part[0] === "</span>") {
            if (scopes.length === 1) return [];
            scopes.pop();
        } else {
            const value = Object.hasOwn(readerCodeEntities, part[0]) ? readerCodeEntities[part[0]] : part[0];
            if (!source.startsWith(value, offset)) return [];
            const scope = scopes.at(-1);
            const previous = tokens.at(-1);
            if (scope && previous && previous[2] === scope && previous[0] + previous[1] === offset) {
                previous[1] += value.length;
            } else if (scope) {
                tokens.push([offset, value.length, scope]);
            }
            offset += value.length;
        }
    }
    return cursor === html.length && offset === source.length && scopes.length === 1 ? tokens : [];
}
