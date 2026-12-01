import { Schema, Slice, Fragment } from 'prosemirror-model';
import { EditorState, TextSelection } from 'prosemirror-state';
import { EditorView } from 'prosemirror-view';
import { schema as baseSchema, defaultMarkdownParser, defaultMarkdownSerializer, MarkdownParser, MarkdownSerializer } from 'prosemirror-markdown';
import { inputRules, wrappingInputRule, textblockTypeInputRule, InputRule, undoInputRule } from 'prosemirror-inputrules';
import { keymap } from 'prosemirror-keymap';
import { baseKeymap, chainCommands, toggleMark, exitCode } from 'prosemirror-commands';
import { splitListItem, sinkListItem, liftListItem, wrapInList } from 'prosemirror-schema-list';
import { history, undo, redo, closeHistory } from 'prosemirror-history';
import MarkdownIt from 'markdown-it';
import katex from 'katex';
import mathPlugin from './math-plugin';

const isSafeAssetUrl = src => typeof src === 'string' && /^exsticky-asset:\/\/attachments\/[a-f0-9]{16,64}\.(png|jpe?g|webp|gif)$/i.test(src);

const mathSpec = inline => ({
    group: inline ? 'inline' : 'block', inline, atom: true,
    attrs: { latex: { default: '' } },
    toDOM: node => [inline ? 'span' : 'div', { 'data-math': node.attrs.latex, class: 'math-node' }, node.attrs.latex],
    parseDOM: [{ tag: (inline ? 'span' : 'div') + '[data-math]', getAttrs: dom => ({ latex: dom.getAttribute('data-math') }) }]
});
const cellSpec = tag => ({
    content: 'inline*',
    isolating: true,
    attrs: { align: { default: null } },
    parseDOM: [{ tag, getAttrs: dom => ({ align: dom.style?.textAlign || null }) }],
    toDOM: node => [tag, node.attrs.align ? { style: 'text-align:' + node.attrs.align } : {}, 0]
});
let nodes = baseSchema.spec.nodes
    .update('heading', { ...baseSchema.spec.nodes.get('heading'), content: 'inline*' })
    .update('hard_break', {
        ...baseSchema.spec.nodes.get('hard_break'),
        attrs: { soft: { default: false } },
        toDOM: node => ['br', node.attrs.soft ? { 'data-soft-break': '' } : {}],
        parseDOM: [{ tag: 'br', getAttrs: dom => ({ soft: dom.hasAttribute('data-soft-break') }) }]
    })
    .update('list_item', {
        ...baseSchema.spec.nodes.get('list_item'),
        content: 'paragraph block*',
        attrs: { checked: { default: null } },
        parseDOM: [{
            tag: 'li',
            getAttrs: dom => {
                const v = dom.getAttribute('data-checked');
                return { checked: v === 'true' ? true : v === 'false' ? false : null };
            }
        }],
        toDOM: node => node.attrs.checked === null
            ? ['li', 0]
            : ['li', { 'data-checked': String(node.attrs.checked), class: 'task-item' }, 0]
    })
    .update('image', {
        ...baseSchema.spec.nodes.get('image'),
        toDOM: node => isSafeAssetUrl(node.attrs.src)
            ? ['span', { class: 'sticky-image' }, ['img', { src: node.attrs.src, alt: node.attrs.alt || '' }]]
            : ['span', { class: 'image-placeholder' }, node.attrs.alt || node.attrs.src]
    })
    .append({
        table: {
            content: 'table_row+',
            group: 'block',
            isolating: true,
            parseDOM: [{ tag: 'table' }],
            toDOM: () => ['table', ['tbody', 0]]
        },
        table_row: {
            content: '(table_header | table_cell)+',
            parseDOM: [{ tag: 'tr' }],
            toDOM: () => ['tr', 0]
        },
        table_header: cellSpec('th'),
        table_cell: cellSpec('td'),
        math_inline: mathSpec(true),
        math_block: mathSpec(false)
    });
let marks = baseSchema.spec.marks.append({
    s: {
        parseDOM: [{ tag: 's' }, { tag: 'del' }, { tag: 'strike' }],
        toDOM: () => ['s', 0]
    },
    escaped_pipe: {
        inclusive: false,
        parseDOM: [{ tag: 'span[data-escaped-pipe]' }],
        toDOM: () => ['span', { 'data-escaped-pipe': '' }, 0]
    }
});
export const schema = new Schema({ nodes, marks });

function taskListPlugin(md) {
    md.core.ruler.after('inline', 'tasklist', state => {
        const tokens = state.tokens;
        for (let i = 0; i < tokens.length - 2; i++) {
            if (tokens[i].type !== 'list_item_open') continue;
            if (tokens[i + 1].type !== 'paragraph_open' || tokens[i + 2].type !== 'inline') continue;
            const inline = tokens[i + 2];
            const first = inline.children?.[0];
            if (!first || first.type !== 'text') continue;
            const match = /^\[([ xX])\](?: +|$)/.exec(first.content);
            if (!match) continue;
            tokens[i].attrSet('data-checked', match[1].toLowerCase() === 'x' ? 'true' : 'false');
            first.content = first.content.slice(match[0].length);
            inline.content = inline.content.slice(match[0].length);
        }
    });
}
function escapedPipePlugin(md) {
    md.inline.ruler.before('escape', 'escaped_pipe', (state, silent) => {
        const pos = state.pos;
        if (state.src.charCodeAt(pos) !== 0x5C || pos + 1 >= state.posMax) return false;
        if (state.src.charCodeAt(pos + 1) !== 0x7C) return false;
        if (!silent) {
            state.push('escaped_pipe_open', 'span', 1);
            const tok = state.push('text', '', 0);
            tok.content = '|';
            state.push('escaped_pipe_close', 'span', -1);
        }
        state.pos = pos + 2;
        return true;
    });
}
// Markdown paragraphs trim terminal newlines. Recognize only the two break
// spellings emitted below, keeping the general HTML parser disabled.
function trailingBreakPlugin(md) {
    md.inline.ruler.before('html_inline', 'sticky_break', (state, silent) => {
        if (state.src[state.pos] !== '<') return false;
        const match = /^<br( \/)?>/.exec(state.src.slice(state.pos, state.posMax));
        if (!match) return false;
        if (!silent) state.push(match[1] ? 'hardbreak' : 'softbreak', 'br', 0);
        state.pos += match[0].length;
        return true;
    });
}

function cellAlign(tok) {
    const style = tok.attrGet('style') || '';
    const match = /text-align:\s*(left|center|right)/.exec(style);
    return match ? match[1] : null;
}

const tokenizer = new MarkdownIt('commonmark', { html: false })
    .enable(['strikethrough', 'table'])
    .use(mathPlugin)
    .use(escapedPipePlugin)
    .use(trailingBreakPlugin)
    .use(taskListPlugin);
export const parser = new MarkdownParser(schema, tokenizer, {
    ...defaultMarkdownParser.tokens,
    softbreak: { node: 'hard_break', attrs: { soft: true } },
    hardbreak: { node: 'hard_break', attrs: { soft: false } },
    list_item: {
        block: 'list_item',
        getAttrs: tok => {
            const v = tok.attrGet('data-checked');
            return { checked: v === 'true' ? true : v === 'false' ? false : null };
        }
    },
    table: { block: 'table' },
    thead: { ignore: true },
    tbody: { ignore: true },
    tr: { block: 'table_row' },
    th: { block: 'table_header', getAttrs: tok => ({ align: cellAlign(tok) }) },
    td: { block: 'table_cell', getAttrs: tok => ({ align: cellAlign(tok) }) },
    s: { mark: 's' },
    escaped_pipe: { mark: 'escaped_pipe' },
    math_inline: { node: 'math_inline', getAttrs: token => ({ latex: token.content }) },
    math_block: { node: 'math_block', getAttrs: token => ({ latex: token.content }) }
});
function codeDelimiter(side, state, mark, parent, index) {
    const text = parent.child(side === 'open' ? index : index - 1).textContent;
    const delimiter = defaultMarkdownSerializer.marks.code[side](state, mark, parent, index);
    // The default backtick delimiter already adds padding around embedded ticks.
    if (!text.includes('`') && text.startsWith(' ') && text.endsWith(' ') && /[^ ]/.test(text)) {
        return side === 'open' ? delimiter + ' ' : ' ' + delimiter;
    }
    return delimiter;
}

export const serializer = new MarkdownSerializer({
    ...defaultMarkdownSerializer.nodes,
    hard_break(state, node, parent, index) {
        const next = parent.maybeChild(index + 1);
        if (!next || next.type === node.type || index === 0) {
            state.write(node.attrs.soft ? '<br>' : '<br />');
        } else {
            state.write(node.attrs.soft ? '\n' : '\\\n');
        }
    },
    bullet_list(state, node) {
        state.renderList(node, '  ', () => (node.attrs.bullet || '-') + ' ');
    },
    list_item(state, node) {
        if (node.attrs.checked !== null) {
            state.write(node.attrs.checked ? '[x] ' : '[ ] ');
        }
        state.renderContent(node);
    },
    table(state, node) {
        const serializeCell = cell => {
            const raw = serializer.serialize(schema.nodes.doc.create(null, schema.nodes.paragraph.create(null, cell.content)));
            return raw.replace(/\\\n|\n/g, ' ').replace(/\|/g, '\\|');
        };
        const alignMark = align => align === 'left' ? ':---' : align === 'center' ? ':---:' : align === 'right' ? '---:' : '---';
        const rows = [];
        node.forEach(row => {
            const cells = [];
            row.forEach(cell => cells.push(cell));
            rows.push(cells);
        });
        if (!rows.length) return;
        const colCount = Math.max(...rows.map(r => r.length));
        const formatRow = cells => '| ' + Array.from({ length: colCount }, (_, i) => cells[i] ? serializeCell(cells[i]) : '').join(' | ') + ' |';
        state.write(formatRow(rows[0]));
        state.write('\n');
        state.write('| ' + Array.from({ length: colCount }, (_, i) => alignMark(rows[0][i]?.attrs.align)).join(' | ') + ' |');
        for (let r = 1; r < rows.length; r++) {
            state.write('\n');
            state.write(formatRow(rows[r]));
        }
        state.closeBlock(node);
    },
    table_row() {},
    table_header() {},
    table_cell() {},
    math_inline(state, node) { state.write('$' + node.attrs.latex + '$'); },
    math_block(state, node) { state.write('$$\n' + node.attrs.latex + '\n$$'); state.closeBlock(node); },
    text(state, node) {
        if (!state.inAutolink && schema.marks.escaped_pipe.isInSet(node.marks)) {
            state.write(state.esc(node.text, state.atBlank()).replace(/\|/g, '\\|'));
        } else {
            state.text(node.text, !state.inAutolink);
        }
    }
}, {
    ...defaultMarkdownSerializer.marks,
    code: { ...defaultMarkdownSerializer.marks.code, open: codeDelimiter.bind(null, 'open'), close: codeDelimiter.bind(null, 'close') },
    s: { open: '~~', close: '~~', mixable: true, expelEnclosingWhitespace: true },
    escaped_pipe: { open: '', close: '', mixable: true }
}, { escapeExtraCharacters: /\$|<(?=br(?: \/)?>)/g });

function inCodeContext(state, start) {
    const $from = state.selection.$from;
    if ($from.parent.type.spec.code) return true;
    const activeMarks = state.storedMarks || $from.marks();
    if (schema.marks.code.isInSet(activeMarks)) return true;
    // Skip non-code rules while typing inside an unclosed inline backtick span.
    const prefix = state.doc.textBetween($from.start(), start, '\ufffc', '\ufffc');
    let backticks = 0;
    for (let i = 0; i < prefix.length; i++) {
        if (prefix[i] === '\\') { i++; continue; }
        if (prefix[i] === '`') backticks++;
    }
    return backticks % 2 === 1;
}

function markRule(pattern, type, avoidPrefix) {
    return new InputRule(pattern, (state, match, start, end) => {
        const content = match[1];
        if (!content || content.includes('\ufffc')) return null;
        if (avoidPrefix) {
            const $from = state.selection.$from;
            if (start > $from.start() && state.doc.textBetween(start - 1, start, '\ufffc', '\ufffc') === avoidPrefix) return null;
        }
        if (type !== schema.marks.code && inCodeContext(state, start)) return null;
        const tr = state.tr.insertText(content, start, end).addMark(start, start + content.length, type.create());
        tr.removeStoredMark(type);
        return tr;
    });
}

function enterCodeFence(state, dispatch) {
    const { $from, empty } = state.selection;
    if (!empty || $from.parent.type !== schema.nodes.paragraph || $from.parentOffset !== $from.parent.content.size) return false;
    const match = /^```([\w-]*)$/.exec($from.parent.textContent);
    if (!match) return false;
    if (dispatch) {
        const tr = state.tr.delete($from.start(), $from.end()).setBlockType($from.start(), $from.start(), schema.nodes.code_block, { params: match[1] });
        dispatch(tr.scrollIntoView());
    }
    return true;
}

function isWhitespaceOnlyNodes(nodes) {
    return nodes.every(node => node.isText && !node.text.trim());
}

function trimCellNodes(nodes) {
    const out = nodes.slice();
    while (out.length && out[0].isText && !schema.marks.code.isInSet(out[0].marks)) {
        const trimmed = out[0].text.replace(/^\s+/, '');
        if (!trimmed) { out.shift(); continue; }
        if (trimmed !== out[0].text) out[0] = schema.text(trimmed, out[0].marks);
        break;
    }
    while (out.length && out[out.length - 1].isText && !schema.marks.code.isInSet(out[out.length - 1].marks)) {
        const last = out[out.length - 1];
        const trimmed = last.text.replace(/\s+$/, '');
        if (!trimmed) { out.pop(); continue; }
        if (trimmed !== last.text) out[out.length - 1] = schema.text(trimmed, last.marks);
        break;
    }
    return out;
}

function splitTableHeaderCells(paragraph) {
    const segments = [[]];
    let hasHardBreak = false;
    paragraph.forEach(child => {
        if (child.type === schema.nodes.hard_break) {
            hasHardBreak = true;
            return;
        }
        if (!child.isText || schema.marks.code.isInSet(child.marks)) {
            segments[segments.length - 1].push(child);
            return;
        }
        if (schema.marks.escaped_pipe.isInSet(child.marks)) {
            segments[segments.length - 1].push(child.mark(schema.marks.escaped_pipe.removeFromSet(child.marks)));
            return;
        }
        const text = child.text;
        let buf = '';
        const flush = () => {
            if (buf) {
                segments[segments.length - 1].push(schema.text(buf, child.marks));
                buf = '';
            }
        };
        for (let i = 0; i < text.length; i++) {
            if (text[i] === '\\' && i + 1 < text.length) {
                if (text[i + 1] === '|') {
                    buf += '|';
                    i++;
                    continue;
                }
                if (text[i + 1] === '\\') {
                    buf += '\\\\';
                    i++;
                    continue;
                }
            }
            if (text[i] === '|') {
                flush();
                segments.push([]);
            } else {
                buf += text[i];
            }
        }
        flush();
    });
    if (hasHardBreak || segments.length < 3) return null;
    if (!isWhitespaceOnlyNodes(segments[0]) || !isWhitespaceOnlyNodes(segments[segments.length - 1])) return null;
    const cells = segments.slice(1, -1).map(trimCellNodes);
    if (cells.length < 2) return null;
    const isEmptyOrSeparator = nodes => {
        if (!nodes.length) return true;
        if (!nodes.every(nd => nd.isText)) return false;
        return /^:?-+:?$/.test(nodes.map(nd => nd.text).join(''));
    };
    if (cells.every(isEmptyOrSeparator)) return null;
    return cells;
}

function enterTableHeader(state, dispatch) {
    const { $from, empty } = state.selection;
    if (!empty || $from.parent.type !== schema.nodes.paragraph || $from.parentOffset !== $from.parent.content.size) return false;
    const cells = splitTableHeaderCells($from.parent);
    if (!cells) return false;
    if (dispatch) {
        const n = schema.nodes;
        const headerRow = n.table_row.create(null, cells.map(nodes => n.table_header.create(null, nodes.length ? Fragment.from(nodes) : null)));
        const bodyRow = n.table_row.create(null, cells.map(() => n.table_cell.create()));
        const table = n.table.create(null, [headerRow, bodyRow]);
        const pos = $from.before();
        const tr = state.tr.replaceWith(pos, $from.after(), table);
        tr.setSelection(TextSelection.near(tr.doc.resolve(pos + 1 + headerRow.nodeSize + 2)));
        dispatch(tr.scrollIntoView());
    }
    return true;
}

function tableContext(state) {
    const $from = state.selection.$from;
    const cellType = $from.parent.type;
    if (cellType !== schema.nodes.table_cell && cellType !== schema.nodes.table_header) return null;
    if ($from.depth < 3 || $from.node(-1).type !== schema.nodes.table_row || $from.node(-2).type !== schema.nodes.table) return null;
    return {
        table: $from.node(-2),
        tablePos: $from.before(-2),
        row: $from.node(-1),
        rowPos: $from.before(-1),
        rowIndex: $from.index(-2),
        cellIndex: $from.index(-1)
    };
}

function cellInnerPos(table, tablePos, rowIndex, cellIndex) {
    let pos = tablePos + 1;
    for (let r = 0; r < rowIndex; r++) pos += table.child(r).nodeSize;
    pos += 1;
    const row = table.child(rowIndex);
    const clampedCol = Math.min(cellIndex, row.childCount - 1);
    for (let c = 0; c < clampedCol; c++) pos += row.child(c).nodeSize;
    return pos + 1 + row.child(clampedCol).content.size;
}

function appendTableRow(state, ctx, targetCol) {
    const n = schema.nodes;
    const headerRow = ctx.table.child(0);
    const cells = [];
    headerRow.forEach(cell => cells.push(n.table_cell.create({ align: cell.attrs.align })));
    const newRow = n.table_row.create(null, cells);
    const insertPos = ctx.tablePos + ctx.table.nodeSize - 1;
    const tr = state.tr.insert(insertPos, newRow);
    const col = Math.min(targetCol, cells.length - 1);
    return tr.setSelection(TextSelection.near(tr.doc.resolve(insertPos + 2 + col * 2)));
}

function moveTableCell(direction) {
    return (state, dispatch) => {
        const ctx = tableContext(state);
        if (!ctx) return false;
        let nextRow = ctx.rowIndex;
        let nextCol = ctx.cellIndex + direction;
        if (nextCol >= ctx.row.childCount) {
            nextRow += 1;
            nextCol = 0;
        } else if (nextCol < 0) {
            nextRow -= 1;
            if (nextRow >= 0) nextCol = ctx.table.child(nextRow).childCount - 1;
        }
        if (nextRow < 0) return true;
        if (nextRow >= ctx.table.childCount) {
            if (dispatch) dispatch(appendTableRow(state, ctx, 0).scrollIntoView());
            return true;
        }
        if (dispatch) {
            const target = cellInnerPos(ctx.table, ctx.tablePos, nextRow, nextCol);
            dispatch(state.tr.setSelection(TextSelection.near(state.doc.resolve(target))).scrollIntoView());
        }
        return true;
    };
}

function exitTable(state, dispatch) {
    const ctx = tableContext(state);
    if (!ctx) return false;
    if (dispatch) {
        const afterPos = ctx.tablePos + ctx.table.nodeSize;
        const tr = state.tr.insert(afterPos, schema.nodes.paragraph.create());
        tr.setSelection(TextSelection.near(tr.doc.resolve(afterPos + 1)));
        dispatch(tr.scrollIntoView());
    }
    return true;
}

function tableEnter(state, dispatch) {
    const ctx = tableContext(state);
    if (!ctx) return false;
    const isLastRow = ctx.rowIndex === ctx.table.childCount - 1;
    let rowEmpty = true;
    ctx.row.forEach(cell => { if (cell.content.size > 0) rowEmpty = false; });
    if (isLastRow && ctx.rowIndex > 0 && rowEmpty) {
        if (dispatch) {
            let tr = state.tr.delete(ctx.rowPos, ctx.rowPos + ctx.row.nodeSize);
            const afterPos = tr.mapping.map(ctx.tablePos + ctx.table.nodeSize);
            tr = tr.insert(afterPos, schema.nodes.paragraph.create());
            tr.setSelection(TextSelection.near(tr.doc.resolve(afterPos + 1)));
            dispatch(tr.scrollIntoView());
        }
        return true;
    }
    if (isLastRow) {
        if (dispatch) dispatch(appendTableRow(state, ctx, ctx.cellIndex).scrollIntoView());
        return true;
    }
    if (dispatch) {
        const target = cellInnerPos(ctx.table, ctx.tablePos, ctx.rowIndex + 1, ctx.cellIndex);
        dispatch(state.tr.setSelection(TextSelection.near(state.doc.resolve(target))).scrollIntoView());
    }
    return true;
}

function splitTaskListItem(state, dispatch) {
    const { $from } = state.selection;
    const isTask = $from.depth >= 2 && $from.node(-1).type === schema.nodes.list_item && $from.node(-1).attrs.checked !== null;
    if (!isTask) return splitListItem(schema.nodes.list_item)(state, dispatch);
    const wrappedDispatch = dispatch ? tr => {
        const $after = tr.selection.$from;
        if ($after.depth >= 2 && $after.node(-1).type === schema.nodes.list_item && $after.node(-1).attrs.checked === null) {
            tr.setNodeMarkup($after.before(-1), undefined, { checked: false });
        }
        dispatch(tr);
    } : undefined;
    return splitListItem(schema.nodes.list_item)(state, wrappedDispatch);
}

function backspaceTaskItem(state, dispatch) {
    const { $from, empty } = state.selection;
    if (!empty || $from.parentOffset !== 0 || $from.depth < 2) return false;
    if ($from.node(-1).type !== schema.nodes.list_item || $from.index(-1) !== 0 || $from.node(-1).attrs.checked === null) return false;
    if (dispatch) {
        dispatch(state.tr.setNodeMarkup($from.before(-1), undefined, { checked: null }).scrollIntoView());
    }
    return true;
}

function backspaceImage(state, dispatch) {
    const { $from, empty } = state.selection;
    if (!empty) return false;
    const before = $from.nodeBefore;
    if (!before || before.type !== schema.nodes.image) return false;
    if (dispatch) {
        dispatch(closeHistory(state.tr.delete($from.pos - before.nodeSize, $from.pos)).scrollIntoView());
    }
    return true;
}

function toggleBulletList(state, dispatch) {
    const { $from } = state.selection;
    for (let d = $from.depth; d > 0; d--) {
        if ($from.node(d).type === schema.nodes.bullet_list) {
            return liftListItem(schema.nodes.list_item)(state, dispatch);
        }
        if ($from.node(d).type === schema.nodes.ordered_list) break;
    }
    return wrapInList(schema.nodes.bullet_list, { tight: true })(state, dispatch);
}

export function plugins() {
    const n = schema.nodes, m = schema.marks;
    return [
        inputRules({ rules: [
            wrappingInputRule(/^(\d+)\.\s$/, n.ordered_list, match => ({ order: +match[1], tight: true }),
                (match, node) => node.childCount + node.attrs.order === +match[1]),
            new InputRule(/^\[([ xX])\]\s$/, (state, match, start, end) => {
                const $from = state.selection.$from;
                if ($from.depth < 2 || $from.node(-1).type !== n.list_item || $from.index(-1) !== 0) return null;
                if (start !== $from.start() || $from.node(-1).attrs.checked !== null) return null;
                return state.tr.delete(start, end).setNodeMarkup($from.before(-1), undefined, { checked: match[1].toLowerCase() === 'x' });
            }),
            new InputRule(/^\s*[-+*]\s\[([ xX])\]\s$/, (state, match, start, end) => {
                const $from = state.selection.$from;
                if ($from.parent.type !== n.paragraph || start !== $from.start() || end !== $from.end()) return null;
                const item = n.list_item.create({ checked: match[1].toLowerCase() === 'x' }, n.paragraph.create());
                const tr = state.tr.replaceWith(start - 1, end + 1, n.bullet_list.create({ tight: true }, item));
                return tr.setSelection(TextSelection.near(tr.doc.resolve(start + 1)));
            }),
            wrappingInputRule(/^\s*([-+*])\s$/, n.bullet_list, () => ({ tight: true })),
            wrappingInputRule(/^>\s$/, n.blockquote),
            textblockTypeInputRule(/^(#{1,6})\s$/, n.heading, match => ({ level: match[1].length })),
            textblockTypeInputRule(/^```([\w-]*)\s$/, n.code_block, match => ({ params: match[1] })),
            new InputRule(/^(?:---|___|\*\*\*)\s$/, (state, _match, start, end) => {
                const $from = state.selection.$from;
                if ($from.parent.type !== n.paragraph || start !== $from.start() || end !== $from.end()) return null;
                const tr = state.tr.replaceWith(start - 1, end + 1, [n.horizontal_rule.create(), n.paragraph.create()]);
                return tr.setSelection(TextSelection.near(tr.doc.resolve(start + 1))).scrollIntoView();
            }),
            new InputRule(/^\$\$(.+)\$\$$/, (state, match, start, end) => {
                const $from = state.selection.$from;
                const latex = match[1].trim();
                if (!latex || latex.includes('\ufffc')) return null;
                if ($from.parent.type !== n.paragraph || start !== $from.start() || end !== $from.end()) return null;
                return state.tr.replaceWith(start - 1, end + 1, n.math_block.create({ latex }));
            }),
            new InputRule(/\$([^\s$](?:[^$\n]*[^\s$])?)\$$/, (state, match, start, end) => {
                const $from = state.selection.$from;
                if (start > $from.start() && state.doc.textBetween(start - 1, start, '\ufffc', '\ufffc') === '$') return null;
                if (match[1].includes('\ufffc') || inCodeContext(state, start)) return null;
                return state.tr.replaceWith(start, end, n.math_inline.create({ latex: match[1] }));
            }),
            markRule(/~~([^~]+)~~$/, m.s),
            markRule(/\*\*([^*]+)\*\*$/, m.strong),
            markRule(/\*([^*]+)\*$/, m.em, '*'),
            markRule(/`([^`]+)`$/, m.code)
        ] }),
        keymap({
            'Enter': chainCommands(tableEnter, enterTableHeader, enterCodeFence, splitTaskListItem),
            'Tab': chainCommands(moveTableCell(1), sinkListItem(n.list_item)),
            'Shift-Tab': chainCommands(moveTableCell(-1), liftListItem(n.list_item)),
            'Mod-]': sinkListItem(n.list_item), 'Mod-[': liftListItem(n.list_item),
            'Backspace': chainCommands(undoInputRule, backspaceTaskItem, backspaceImage),
            'Mod-z': undo, 'Shift-Mod-z': redo, 'Mod-y': redo,
            'Mod-b': toggleMark(m.strong), 'Mod-i': toggleMark(m.em), 'Shift-Mod-x': toggleMark(m.s),
            'Mod-Enter': chainCommands(exitTable, exitCode),
            'Shift-Enter': chainCommands(exitTable, exitCode, (state, dispatch) => {
                if (dispatch) dispatch(state.tr.replaceSelectionWith(n.hard_break.create({ soft: true })).scrollIntoView());
                return true;
            })
        }), keymap(baseKeymap), history()
    ];
}

function collectSafeImageUrls(doc, targetPos) {
    const images = [];
    let index = -1;
    doc.descendants((node, pos) => {
        if (node.type === schema.nodes.image && isSafeAssetUrl(node.attrs.src)) {
            if (typeof targetPos === 'number' && pos === targetPos) index = images.length;
            images.push(node.attrs.src);
        }
    });
    return { images, index };
}

function imageView(node, view, getPos) {
    if (!isSafeAssetUrl(node.attrs.src)) {
        const span = document.createElement('span');
        span.className = 'image-placeholder';
        span.textContent = node.attrs.alt || node.attrs.src || '';
        return { dom: span };
    }
    const wrap = document.createElement('span');
    wrap.className = 'sticky-image';
    wrap.contentEditable = 'false';
    const img = document.createElement('img');
    img.src = node.attrs.src;
    img.alt = node.attrs.alt || '';
    img.title = (typeof navigator !== 'undefined' && navigator.language?.startsWith('zh')) ? '单击放大查看' : 'Click to zoom';
    img.draggable = false;
    wrap.append(img);

    let pointerDown = null;
    wrap.addEventListener('mousedown', event => {
        pointerDown = event.button === 0 ? { x: event.clientX, y: event.clientY } : null;
    });
    wrap.addEventListener('click', event => {
        const down = pointerDown;
        pointerDown = null;
        if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
        if (down && Math.hypot(event.clientX - down.x, event.clientY - down.y) > 5) return;
        if (!window.webkit?.messageHandlers?.previewImage) return;
        const pos = typeof getPos === 'function' ? getPos() : null;
        const { images, index } = collectSafeImageUrls(view.state.doc, pos);
        const resolvedIndex = index >= 0 ? index : Math.max(0, images.indexOf(node.attrs.src));
        event.preventDefault();
        window.webkit.messageHandlers.previewImage.postMessage({
            src: node.attrs.src,
            alt: node.attrs.alt || '',
            images: images.length ? images : [node.attrs.src],
            index: resolvedIndex
        });
    });

    return {
        dom: wrap,
        stopEvent(event) {
            return event.type === 'click'
                && event.button === 0
                && !event.metaKey && !event.ctrlKey && !event.shiftKey && !event.altKey;
        }
    };
}

function listItemView(node, view, getPos) {
    const dom = document.createElement('li');
    if (node.attrs.checked === null) {
        return {
            dom,
            contentDOM: dom,
            update(updated) {
                return updated.type === node.type && updated.attrs.checked === null;
            }
        };
    }
    dom.className = 'task-item';
    dom.dataset.checked = String(node.attrs.checked);
    const checkbox = document.createElement('input');
    checkbox.type = 'checkbox';
    checkbox.className = 'task-checkbox';
    checkbox.contentEditable = 'false';
    checkbox.checked = Boolean(node.attrs.checked);
    checkbox.setAttribute('aria-label', 'Task completed');
    checkbox.addEventListener('mousedown', e => e.preventDefault());
    checkbox.addEventListener('change', () => {
        const pos = getPos();
        if (typeof pos === 'number') {
            const current = view.state.doc.nodeAt(pos);
            if (current && current.type === schema.nodes.list_item) {
                view.dispatch(view.state.tr.setNodeMarkup(pos, undefined, { ...current.attrs, checked: checkbox.checked }));
            }
        }
    });
    const contentDOM = document.createElement('div');
    contentDOM.className = 'task-content';
    dom.append(checkbox, contentDOM);
    return {
        dom,
        contentDOM,
        stopEvent(event) { return event.target === checkbox; },
        update(updated) {
            if (updated.type !== node.type || updated.attrs.checked === null) return false;
            checkbox.checked = Boolean(updated.attrs.checked);
            dom.dataset.checked = String(updated.attrs.checked);
            return true;
        }
    };
}

function mathView(node, view, getPos) {
    const dom = document.createElement(node.isInline ? 'span' : 'div');
    dom.className = 'math-node';
    dom.contentEditable = 'false';
    dom.setAttribute('aria-label', node.attrs.latex);
    katex.render(node.attrs.latex, dom, { displayMode: !node.isInline, throwOnError: false, trust: false, maxExpand: 1000, maxSize: 20 });
    dom.addEventListener('click', event => {
        event.preventDefault();
        openMathEditor(node, view, getPos);
    });
    return { dom, stopEvent: event => event.type === 'click' };
}
function openMathEditor(node, view, getPos) {
    const panel = document.getElementById('math-editor');
    const input = document.getElementById('math-source');
    const preview = document.getElementById('math-preview');
    input.value = node.attrs.latex;
    panel.hidden = false;
    const render = () => katex.render(input.value, preview, { displayMode: !node.isInline, throwOnError: false, trust: false, maxExpand: 1000, maxSize: 20 });
    input.oninput = render;
    const close = () => { panel.hidden = true; view.focus(); };
    document.getElementById('math-apply').onclick = () => {
        const pos = getPos();
        if (typeof pos === 'number') {
            const current = view.state.doc.nodeAt(pos);
            if (current && (current.type === schema.nodes.math_inline || current.type === schema.nodes.math_block)) {
                const normalized = current.isInline ? input.value.replace(/\s*\n\s*/g, ' ').trim() : input.value.trim();
                if (!normalized) view.dispatch(view.state.tr.delete(pos, pos + current.nodeSize));
                else view.dispatch(view.state.tr.setNodeMarkup(pos, undefined, { latex: normalized }));
            }
        }
        close();
    };
    document.getElementById('math-cancel').onclick = close;
    input.onkeydown = e => {
        if (e.key === 'Escape') { e.preventDefault(); close(); }
        if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) document.getElementById('math-apply').click();
    };
    render(); input.focus();
}

function moveBlock(direction) {
    return (state, dispatch) => {
        const $pos = state.selection.$from;
        let depth = $pos.depth;
        while (depth > 1 && $pos.node(depth).type !== schema.nodes.list_item) depth--;
        if (!depth) return false;
        const parent = $pos.node(depth - 1), index = $pos.index(depth - 1);
        const neighbor = index + direction;
        if (neighbor < 0 || neighbor >= parent.childCount) return false;
        const node = $pos.node(depth), other = parent.child(neighbor);
        const start = $pos.before(depth);
        const offset = state.selection.from - start;
        const from = direction < 0 ? start - other.nodeSize : start;
        const to = direction < 0 ? start + node.nodeSize : start + node.nodeSize + other.nodeSize;
        const tr = state.tr.replaceWith(from, to, direction < 0 ? [node, other] : [other, node]);
        tr.setSelection(TextSelection.near(tr.doc.resolve(from + (direction < 0 ? 0 : other.nodeSize) + offset)));
        if (dispatch) dispatch(tr.scrollIntoView());
        return true;
    };
}

export function createEditor(host) {
    let lastSource = '';
    function pasteMarkdownText(text) {
        if (!text) return false;
        const parentType = view.state.selection.$from.parent.type;
        if (parentType.spec.code || !text.trim()) {
            view.dispatch(view.state.tr.insertText(text).scrollIntoView());
            return true;
        }
        if (parentType === schema.nodes.table_cell || parentType === schema.nodes.table_header) {
            const flat = text.replace(/\r?\n/g, ' ');
            const parsed = parser.parse(flat);
            if (parsed.childCount === 1 && parsed.firstChild.type === schema.nodes.paragraph) {
                view.dispatch(view.state.tr.replaceSelection(new Slice(parsed.firstChild.content, 0, 0)).scrollIntoView());
            } else {
                view.dispatch(view.state.tr.insertText(flat).scrollIntoView());
            }
            return true;
        }
        // Markdown clipboard content follows the same parser as source mode.
        const parsed = parser.parse(text);
        let slice;
        if (parsed.childCount === 1 && parsed.firstChild.type === schema.nodes.paragraph) {
            let content = parsed.firstChild.content;
            if (!/[\r\n]/.test(text)) {
                const lead = /^ +/.exec(text)?.[0] || '';
                const trail = / +$/.exec(text)?.[0] || '';
                if (lead) content = Fragment.from(schema.text(lead)).append(content);
                if (trail) content = content.append(Fragment.from(schema.text(trail)));
            }
            slice = new Slice(content, 0, 0);
        } else {
            const openStart = parsed.firstChild?.type === schema.nodes.paragraph ? 1 : 0;
            const openEnd = parsed.lastChild?.type === schema.nodes.paragraph ? 1 : 0;
            slice = new Slice(parsed.content, openStart, openEnd);
        }
        view.dispatch(view.state.tr.replaceSelection(slice).scrollIntoView());
        return true;
    }
    const view = new EditorView(host, {
        state: EditorState.create({ schema, plugins: plugins() }),
        attributes: { 'aria-label': 'Markdown editor', spellcheck: 'false' },
        nodeViews: { math_inline: mathView, math_block: mathView, list_item: listItemView, image: imageView },
        dispatchTransaction(tr) {
            view.updateState(view.state.apply(tr));
            if (tr.docChanged) {
                lastSource = serializer.serialize(view.state.doc);
                window.webkit?.messageHandlers?.markdownChanged?.postMessage(lastSource);
            }
        },
        handleClick(_view, _pos, event) {
            if (!event.metaKey && !event.ctrlKey) return false;
            const link = event.target?.closest?.('a[href]');
            if (!link) return false;
            const href = link.getAttribute('href');
            if (href && window.webkit?.messageHandlers?.openLink) {
                event.preventDefault();
                window.webkit.messageHandlers.openLink.postMessage(href);
                return true;
            }
            return false;
        },
        handlePaste(_view, event) {
            const text = event.clipboardData?.getData('text/plain') || '';
            const files = event.clipboardData?.files;
            const hasImageFile = Boolean(files && Array.from(files).some(f => f.type && f.type.startsWith('image/')));
            if ((hasImageFile || !text) && window.webkit?.messageHandlers?.pasteImage) {
                event.preventDefault();
                window.webkit.messageHandlers.pasteImage.postMessage({ fallbackText: text });
                return true;
            }
            return pasteMarkdownText(text);
        }
    });
    window.pasteMarkdownText = text => {
        pasteMarkdownText(text);
        view.focus();
    };
    window.insertImages = items => {
        const list = (Array.isArray(items) ? items : [items])
            .map(item => typeof item === 'string' ? { src: item, alt: null } : item)
            .filter(item => item && isSafeAssetUrl(item.src));
        if (!list.length) return;
        const { state } = view;
        if (state.selection.$from.parent.type.spec.code) {
            const md = list.map(item => `![${item.alt || ''}](${item.src})`).join('\n');
            view.dispatch(state.tr.insertText(md).scrollIntoView());
            view.focus();
            return;
        }
        const nodes = list.map(item => schema.nodes.image.create({ src: item.src, alt: item.alt || null }));
        let tr;
        if (nodes.length === 1) {
            tr = state.tr.replaceSelectionWith(nodes[0]).scrollIntoView();
        } else {
            const paragraphs = nodes.map(img => schema.nodes.paragraph.create(null, img));
            tr = state.tr.replaceSelection(new Slice(Fragment.from(paragraphs), 1, 1)).scrollIntoView();
        }
        view.dispatch(closeHistory(tr));
        view.dispatch(closeHistory(view.state.tr));
        view.focus();
    };
    window.getMarkdown = () => lastSource;
    window.setMarkdown = source => {
        if (source === lastSource) return;
        lastSource = source;
        document.getElementById('math-editor').hidden = true;
        view.updateState(EditorState.create({ doc: parser.parse(source), plugins: plugins() }));
    };
    window.editorCommand = name => {
        const mathPanel = document.getElementById('math-editor');
        const mathInput = document.getElementById('math-source');
        if ((name === 'undo' || name === 'redo') && mathPanel && !mathPanel.hidden && document.activeElement === mathInput) {
            document.execCommand(name);
            return;
        }
        const commands = {
            indent: sinkListItem(schema.nodes.list_item),
            outdent: liftListItem(schema.nodes.list_item),
            bullet: toggleBulletList,
            moveUp: moveBlock(-1),
            moveDown: moveBlock(1),
            bold: toggleMark(schema.marks.strong),
            italic: toggleMark(schema.marks.em),
            strike: toggleMark(schema.marks.s),
            undo,
            redo
        };
        commands[name]?.(view.state, view.dispatch, view);
        view.focus();
    };
    return view;
}
if (typeof document !== 'undefined' && document.getElementById('content')) {
    createEditor(document.getElementById('content'));
    if (navigator.language.startsWith('zh')) {
        document.getElementById('math-apply').textContent = '应用';
        document.getElementById('math-cancel').textContent = '取消';
        document.getElementById('math-source').setAttribute('aria-label', 'LaTeX 公式');
    }
}
