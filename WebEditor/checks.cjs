const assert = require('node:assert/strict');
const { JSDOM } = require('jsdom');
const esbuild = require('esbuild');
const vm = require('node:vm');
const dom = new JSDOM('<!doctype html><main id="host"></main><section id="math-editor" hidden><textarea id="math-source"></textarea><div id="math-preview"></div><button id="math-apply"></button><button id="math-cancel"></button></section>', { pretendToBeVisual: true });
for (const key of ['window', 'document', 'navigator', 'Node', 'HTMLElement', 'MutationObserver', 'getComputedStyle']) {
    Object.defineProperty(globalThis, key, { value: dom.window[key], configurable: true });
}
dom.window.Range.prototype.getClientRects = () => [];
dom.window.Range.prototype.getBoundingClientRect = () => ({ left: 0, right: 0, top: 0, bottom: 0 });
document.elementFromPoint = () => null;
global.requestAnimationFrame = dom.window.requestAnimationFrame.bind(dom.window);
global.cancelAnimationFrame = dom.window.cancelAnimationFrame.bind(dom.window);
const built = esbuild.buildSync({ entryPoints: [__dirname + '/editor.js'], bundle: true, platform: 'node', format: 'cjs', write: false });
const mod = { exports: {} };
vm.runInThisContext('(function(require,module,exports){' + built.outputFiles[0].text + '\n})')(require, mod, mod.exports);
const { parser, serializer, createEditor } = mod.exports;
const fixtures = [
    '1. 一级\n   1. 二级\n      1. 三级\n      2. 三级乙\n   2. 二级乙\n2. 一级乙',
    '# 标题😀\n\n**粗体**、*斜体*、~~删除线~~，`code`\n\n> 引用第一行\n> 引用第二行\n\n- 无序列表\n\n---',
    '- [ ] 待办事项\n- [x] 已完成\n  - [ ] 子任务',
    '| 列A | 列B | 列C |\n| :--- | :---: | ---: |\n| **粗体** | `a\\|b` | $x^2$ |\n| x \\| y | 居中 | 右对齐 |',
    '公式 $x_i^2 + \\frac{1}{2}$\n\n$$\n\\begin{matrix}a & b \\\\ c & d\\end{matrix}\n$$',
    '```tex\n$x_i$\n```\n\n价格 \\$5 和 \\$10\n\n\\(x_1\\)\n\n\\[\nx^2\n\\]',
    '<script>alert(1)</script>\n\n[bad](javascript:alert(1))\n\n中文\n下一行\n\n硬换行\\\n第二行'
];
for (const source of fixtures) {
    const doc = parser.parse(source);
    assert.deepEqual(parser.parse(serializer.serialize(doc)).toJSON(), doc.toJSON(), source);
}
let changes = [];
let openedLinks = [];
let pasteImagePayloads = [];
let previewImagePayloads = [];
window.webkit = {
    messageHandlers: {
        markdownChanged: { postMessage: s => changes.push(s) },
        openLink: { postMessage: href => openedLinks.push(href) },
        pasteImage: { postMessage: payload => pasteImagePayloads.push(payload) },
        previewImage: { postMessage: payload => previewImagePayloads.push(payload) }
    }
};
const view = createEditor(document.getElementById('host'));
function type(text) {
    for (const ch of text) {
        const { from, to } = view.state.selection;
        const handled = view.someProp('handleTextInput', f => f(view, from, to, ch));
        if (!handled) view.dispatch(view.state.tr.insertText(ch));
    }
}
function key(name, extra = {}) {
    return view.someProp('handleKeyDown', f => f(view, new window.KeyboardEvent('keydown', { key: name, ...extra })));
}
type('1. ');
assert.equal(view.state.doc.firstChild.type.name, 'ordered_list');
type('一级'); key('Enter'); type('二级'); key('Tab');
assert.equal(document.querySelectorAll('ol ol').length, 1);
key('Enter'); type('三级'); key('Tab');
assert.equal(document.querySelectorAll('ol ol ol').length, 1);
key('Enter'); type('三级乙');
assert.equal(document.querySelector('ol ol ol').children.length, 2);
key('Tab', { shiftKey: true });
assert.equal(document.querySelector('ol ol').children.length, 2);
const before = serializer.serialize(view.state.doc);
window.setMarkdown(before);
assert.equal(serializer.serialize(view.state.doc), before);
window.editorCommand('undo');
assert.notEqual(serializer.serialize(view.state.doc), before);
window.editorCommand('redo');
assert.equal(serializer.serialize(view.state.doc), before);
window.setMarkdown(''); type('$x_i^2$');
assert.equal(view.state.doc.firstChild.firstChild.type.name, 'math_inline');
assert.ok(document.querySelector('.katex'));
window.setMarkdown(''); type('$5 and $10');
assert.equal(view.state.doc.firstChild.textContent, '$5 and $10');
assert.equal(view.state.doc.firstChild.childCount, 1);
window.setMarkdown(''); type('$$x^2$$');
assert.equal(view.state.doc.firstChild.type.name, 'math_block');
window.setMarkdown('1. first\n2. second');
window.editorCommand('moveDown');
assert.equal(view.state.doc.firstChild.firstChild.textContent, 'second');
window.editorCommand('moveUp');
assert.equal(view.state.doc.firstChild.firstChild.textContent, 'first');
window.setMarkdown(''); type('**粗体**');
assert.equal(view.state.doc.firstChild.firstChild.marks[0].type.name, 'strong');
window.setMarkdown(''); type('*斜体*');
assert.equal(view.state.doc.firstChild.firstChild.marks[0].type.name, 'em');
window.setMarkdown(''); type('a*b*');
assert.equal(serializer.serialize(view.state.doc), 'a*b*');
window.setMarkdown(''); type('~~删除线~~');
assert.equal(serializer.serialize(view.state.doc), '~~删除线~~');
window.setMarkdown(''); type('--- ');
assert.equal(view.state.doc.firstChild.type.name, 'horizontal_rule');
window.setMarkdown(''); type('```js'); key('Enter');
assert.equal(view.state.doc.firstChild.type.name, 'code_block');
assert.equal(view.state.doc.firstChild.attrs.params, 'js');
// Inline code containing $ or ** must not fire math/strong rules or produce U+FFFC.
window.setMarkdown(''); type('`$x$`');
assert.equal(serializer.serialize(view.state.doc), '`$x$`');
assert.ok(!view.state.doc.textContent.includes('\ufffc'));
// Block math rule must not split a non-empty paragraph.
window.setMarkdown('hello');
const { TextSelection } = require('prosemirror-state');
view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 1)));
type('$$x^2$$');
assert.equal(view.state.doc.childCount, 1);
assert.equal(view.state.doc.firstChild.type.name, 'paragraph');
// Paste inside a code block preserves plain text; inline paste mid-paragraph preserves paragraph & spaces.
window.setMarkdown('```\n\n```');
view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 1)));
view.someProp('handlePaste', f => f(view, { clipboardData: { getData: () => '# heading\n**bold**' } }));
assert.equal(view.state.doc.firstChild.type.name, 'code_block');
assert.equal(view.state.doc.firstChild.textContent, '# heading\n**bold**');
window.setMarkdown('hello world');
view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 7)));
view.someProp('handlePaste', f => f(view, { clipboardData: { getData: () => 'big ' } }));
assert.equal(serializer.serialize(view.state.doc), 'hello big world');
// Bullet command toggles on and off.
window.setMarkdown('item');
window.editorCommand('bullet');
assert.equal(view.state.doc.firstChild.type.name, 'bullet_list');
window.editorCommand('bullet');
assert.equal(view.state.doc.firstChild.type.name, 'paragraph');
// Math modal normalizes inline newlines and removes empty formulas.
window.setMarkdown('$a$');
document.querySelector('.math-node').dispatchEvent(new window.MouseEvent('click', { bubbles: true }));
assert.equal(document.getElementById('math-editor').hidden, false);
document.getElementById('math-source').value = 'a +\nb';
document.getElementById('math-apply').click();
assert.equal(serializer.serialize(view.state.doc), '$a + b$');
document.querySelector('.math-node').dispatchEvent(new window.MouseEvent('click', { bubbles: true }));
document.getElementById('math-source').value = '   ';
document.getElementById('math-apply').click();
assert.equal(serializer.serialize(view.state.doc), '');
// Soft break round-trip does not inject backslashes; explicit hard break is preserved.
assert.equal(serializer.serialize(parser.parse('第一行\n第二行')), '第一行\n第二行');
assert.equal(serializer.serialize(parser.parse('第一行\\\n第二行')), '第一行\\\n第二行');
window.setMarkdown(''); type('lineA'); key('Enter', { shiftKey: true }); type('lineB');
assert.equal(serializer.serialize(view.state.doc), 'lineA\nlineB');
// Consecutive breaks inside one paragraph stay in one paragraph.
window.setMarkdown(''); type('a'); key('Enter', { shiftKey: true }); key('Enter', { shiftKey: true }); type('b');
assert.equal(parser.parse(serializer.serialize(view.state.doc)).childCount, 1);
// Terminal breaks survive rebuilding the editor from saved Markdown.
window.setMarkdown('hello');
view.dispatch(view.state.tr.setSelection(view.state.selection.constructor.atEnd(view.state.doc)));
for (let count = 1; count <= 2; count++) {
    key('Enter', { shiftKey: true });
    const doc = view.state.doc;
    assert.equal(doc.firstChild.lastChild.type.name, 'hard_break');
    assert.deepEqual(parser.parse(serializer.serialize(doc)).toJSON(), doc.toJSON());
}
for (const source of ['| `  x  ` | B |\n| --- | --- |', '`   `', '``  a`b  ``', 'literal \\<br>', 'hello<br />']) {
    const doc = parser.parse(source);
    assert.deepEqual(parser.parse(serializer.serialize(doc)).toJSON(), doc.toJSON(), source);
}
// GFM task lists: live typing, Enter continuation, checkbox toggle, Backspace un-task, empty Enter exit.
window.setMarkdown(''); type('- [ ] 任务一');
assert.equal(serializer.serialize(view.state.doc), '- [ ] 任务一');
assert.equal(document.querySelectorAll('input.task-checkbox').length, 1);
key('Enter'); type('任务二');
assert.equal(serializer.serialize(view.state.doc), '- [ ] 任务一\n- [ ] 任务二');
const firstBox = document.querySelector('input.task-checkbox');
firstBox.checked = true;
firstBox.dispatchEvent(new window.Event('change', { bubbles: true }));
assert.equal(serializer.serialize(view.state.doc), '- [x] 任务一\n- [ ] 任务二');
key('Enter'); key('Enter');
assert.equal(view.state.doc.lastChild.type.name, 'paragraph');
window.setMarkdown('- [ ] 取消任务');
view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 3)));
key('Backspace');
assert.equal(serializer.serialize(view.state.doc), '- 取消任务');
// GFM tables: live creation, Tab navigation & auto-append row, Shift-Tab, Enter exit, cell paste.
window.setMarkdown(''); type('| 名称 | 备注 |'); key('Enter');
assert.equal(view.state.doc.firstChild.type.name, 'table');
type('项目1'); key('Tab'); type('说明1');
assert.equal(serializer.serialize(view.state.doc), '| 名称 | 备注 |\n| --- | --- |\n| 项目1 | 说明1 |');
key('Tab'); type('项目2');
assert.equal(view.state.doc.firstChild.childCount, 3);
key('Tab', { shiftKey: true });
type('补充');
assert.equal(view.state.doc.firstChild.child(1).child(1).textContent, '说明1补充');
key('Enter'); // now on row 2 col 1
view.someProp('handlePaste', f => f(view, { clipboardData: { getData: () => '多行\n内容' } }));
assert.equal(view.state.doc.firstChild.type.name, 'table');
assert.equal(view.state.doc.firstChild.child(2).child(1).textContent, '多行 内容');
key('Enter'); // appends empty row 3
assert.equal(view.state.doc.firstChild.childCount, 4);
key('Enter'); // empty last row exits table to paragraph
assert.equal(view.state.doc.firstChild.childCount, 3);
assert.equal(view.state.doc.lastChild.type.name, 'paragraph');
// Live table creation preserves rich inline marks, inline code with pipes, escaped pipes, and math atoms in header cells.
window.setMarkdown(''); type('| **A** | $x$ | `a|b` | c \\| d |'); key('Enter');
assert.equal(view.state.doc.firstChild.type.name, 'table');
assert.equal(serializer.serialize(view.state.doc), '| **A** | $x$ | `a\\|b` | c \\| d |\n| --- | --- | --- | --- |\n|  |  |  |  |');
window.setMarkdown(''); type('| $x$ | $y$ |'); key('Enter');
assert.equal(view.state.doc.firstChild.type.name, 'table');
assert.equal(serializer.serialize(view.state.doc), '| $x$ | $y$ |\n| --- | --- |\n|  |  |');
// Whole-line paste of a table header with escaped pipes preserves 3 columns on Enter (no extra split).
window.setMarkdown('');
view.someProp('handlePaste', f => f(view, { clipboardData: { getData: () => '| **A** | $x$ | c \\| d |' } }));
assert.ok(!view.state.doc.textContent.includes('\uE000'));
// Undo then Redo before Enter still preserves escaped pipes as 3 columns.
window.editorCommand('undo');
assert.equal(serializer.serialize(view.state.doc), '');
window.editorCommand('redo');
key('Enter');
assert.equal(view.state.doc.firstChild.type.name, 'table');
assert.equal(view.state.doc.firstChild.firstChild.childCount, 3);
assert.equal(serializer.serialize(view.state.doc), '| **A** | $x$ | c \\| d |\n| --- | --- | --- |\n|  |  |  |');
// Isolated currency $5 or price "$5 and $10" does not disable escaped-pipe protection.
window.setMarkdown('');
view.someProp('handlePaste', f => f(view, { clipboardData: { getData: () => '| $5 | c \\| d |' } }));
key('Enter');
assert.equal(view.state.doc.firstChild.type.name, 'table');
assert.equal(view.state.doc.firstChild.firstChild.childCount, 2);
assert.equal(serializer.serialize(view.state.doc), '| \\$5 | c \\| d |\n| --- | --- |\n|  |  |');
window.setMarkdown('');
view.someProp('handlePaste', f => f(view, { clipboardData: { getData: () => '| $a \\| b$ | c \\| d |' } }));
key('Enter');
assert.equal(view.state.doc.firstChild.type.name, 'table');
assert.equal(view.state.doc.firstChild.firstChild.childCount, 2);
const normTableMd = serializer.serialize(view.state.doc);
assert.equal(normTableMd, '| $a \\\\| b$ | c \\| d |\n| --- | --- |\n|  |  |');
// Reloading table Markdown must preserve LaTeX norm \| (not degrade into single-bar |).
assert.deepEqual(parser.parse(normTableMd).toJSON(), view.state.doc.toJSON());
assert.equal(parser.parse(normTableMd).firstChild.firstChild.firstChild.firstChild.attrs.latex, 'a \\| b');
// Direct live table creation with LaTeX norm $\|x\|$ and absolute value $|x|$ round-trips losslessly.
window.setMarkdown('');
type('| $\\|x\\|$ | $|x|$ |');
key('Enter');
const mathPipesMd = serializer.serialize(view.state.doc);
const reparsedMathPipes = parser.parse(mathPipesMd);
assert.deepEqual(reparsedMathPipes.toJSON(), view.state.doc.toJSON());
assert.equal(reparsedMathPipes.firstChild.firstChild.child(0).firstChild.attrs.latex, '\\|x\\|');
assert.equal(reparsedMathPipes.firstChild.firstChild.child(1).firstChild.attrs.latex, '|x|');
// Consecutive escaped pipes x\|\|y preserve escaping through Source mode and table creation.
window.setMarkdown('');
view.someProp('handlePaste', f => f(view, { clipboardData: { getData: () => '| A | x\\|\\|y |' } }));
const consecutiveSource = serializer.serialize(view.state.doc);
assert.equal(consecutiveSource, '| A | x\\|\\|y |');
window.setMarkdown(consecutiveSource.replace('A', 'AA'));
view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, view.state.doc.firstChild.content.size + 1)));
key('Enter');
assert.equal(view.state.doc.firstChild.type.name, 'table');
assert.equal(view.state.doc.firstChild.firstChild.childCount, 2);
const consecutiveTableMd = serializer.serialize(view.state.doc);
assert.equal(consecutiveTableMd, '| AA | x\\|\\|y |\n| --- | --- |\n|  |  |');
assert.deepEqual(parser.parse(consecutiveTableMd).toJSON(), view.state.doc.toJSON());
// Source-mode round-trip edit preserves escaped pipe before live table creation.
window.setMarkdown('');
view.someProp('handlePaste', f => f(view, { clipboardData: { getData: () => '| A | c \\| d |' } }));
const pastedSource = serializer.serialize(view.state.doc);
assert.equal(pastedSource, '| A | c \\| d |');
window.setMarkdown(pastedSource.replace('A', 'AA'));
view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, view.state.doc.firstChild.content.size + 1)));
key('Enter');
assert.equal(view.state.doc.firstChild.type.name, 'table');
assert.equal(view.state.doc.firstChild.firstChild.childCount, 2);
assert.equal(serializer.serialize(view.state.doc), '| AA | c \\| d |\n| --- | --- |\n|  |  |');
// Escaped pipe inside a link URL is not corrupted by any sentinel, and link stays intact on Enter.
window.setMarkdown('');
view.someProp('handlePaste', f => f(view, { clipboardData: { getData: () => '| [A](https://example.org/a\\|b) | C |' } }));
const pastedLinkHref = document.querySelector('a[href]')?.getAttribute('href');
assert.equal(pastedLinkHref, 'https://example.org/a%7Cb');
key('Enter');
assert.equal(view.state.doc.firstChild.type.name, 'table');
assert.equal(view.state.doc.firstChild.firstChild.childCount, 2);
assert.equal(document.querySelector('th a[href]')?.getAttribute('href'), 'https://example.org/a%7Cb');
// Explicit escaped dollar \$5 with trailing $ does not disrupt escaped pipe protection.
window.setMarkdown('');
view.someProp('handlePaste', f => f(view, { clipboardData: { getData: () => '| \\$5 | c \\| d | total$ |' } }));
key('Enter');
assert.equal(view.state.doc.firstChild.type.name, 'table');
assert.equal(view.state.doc.firstChild.firstChild.childCount, 3);
assert.equal(serializer.serialize(view.state.doc), '| \\$5 | c \\| d | total\\$ |\n| --- | --- | --- |\n|  |  |  |');
// Bold mark wrapping escaped pipes serializes with ** outer and \ inner.
window.setMarkdown('');
view.someProp('handlePaste', f => f(view, { clipboardData: { getData: () => '| **a \\| b** | **\\|** |' } }));
assert.equal(serializer.serialize(view.state.doc), '| **a \\| b** | **\\|** |');
key('Enter');
assert.equal(view.state.doc.firstChild.type.name, 'table');
assert.equal(view.state.doc.firstChild.firstChild.childCount, 2);
assert.equal(serializer.serialize(view.state.doc), '| **a \\| b** | **\\|** |\n| --- | --- |\n|  |  |');
// Non-table paste with escaped pipe never leaks sentinel characters.
window.setMarkdown('');
view.someProp('handlePaste', f => f(view, { clipboardData: { getData: () => '# heading \\| part' } }));
assert.ok(!view.state.doc.textContent.includes('\uE000'));
// Safe local asset images render as <img> and round-trip; untrusted URLs stay placeholders and are rejected by insertImages.
const validAsset = 'exsticky-asset://attachments/0123456789abcdef0123456789abcdef.png';
const validAsset2 = 'exsticky-asset://attachments/fedcba9876543210fedcba9876543210.jpg';
window.setMarkdown('');
window.insertImages([validAsset, 'https://evil.example/a.png', 'exsticky-asset://attachments/../secret.png']);
assert.equal(serializer.serialize(view.state.doc), `![](${validAsset})`);
assert.equal(document.querySelectorAll('.sticky-image img').length, 1);
assert.equal(document.querySelector('.sticky-image img').getAttribute('src'), validAsset);
assert.deepEqual(parser.parse(serializer.serialize(view.state.doc)).toJSON(), view.state.doc.toJSON());
// Single-clicking a pasted image posts to previewImage; drag selection and modifier clicks do not.
previewImagePayloads.length = 0;
const renderedImg = document.querySelector('.sticky-image img');
renderedImg.dispatchEvent(new window.MouseEvent('mousedown', { bubbles: true, button: 0, clientX: 20, clientY: 20 }));
renderedImg.dispatchEvent(new window.MouseEvent('click', { bubbles: true, button: 0, clientX: 21, clientY: 20 }));
assert.equal(previewImagePayloads.length, 1);
assert.deepEqual(previewImagePayloads[0], { src: validAsset, alt: '', images: [validAsset], index: 0 });
// Dragging across the image (> 5px) should not open preview.
renderedImg.dispatchEvent(new window.MouseEvent('mousedown', { bubbles: true, button: 0, clientX: 10, clientY: 10 }));
renderedImg.dispatchEvent(new window.MouseEvent('click', { bubbles: true, button: 0, clientX: 40, clientY: 10 }));
assert.equal(previewImagePayloads.length, 1);
// Shift/Cmd-click should not open preview.
renderedImg.dispatchEvent(new window.MouseEvent('click', { bubbles: true, button: 0, shiftKey: true }));
renderedImg.dispatchEvent(new window.MouseEvent('click', { bubbles: true, button: 0, metaKey: true }));
assert.equal(previewImagePayloads.length, 1);
// Multiple pasted images report ordered gallery list and accurate clicked index.
window.setMarkdown(`![first](${validAsset})\n\n![second](${validAsset2})`);
const renderedImgs = document.querySelectorAll('.sticky-image img');
assert.equal(renderedImgs.length, 2);
renderedImgs[1].dispatchEvent(new window.MouseEvent('click', { bubbles: true, button: 0 }));
assert.equal(previewImagePayloads.length, 2);
assert.deepEqual(previewImagePayloads[1], {
    src: validAsset2,
    alt: 'second',
    images: [validAsset, validAsset2],
    index: 1
});
window.setMarkdown('![remote](https://example.com/pic.png)');
assert.equal(document.querySelectorAll('.sticky-image img').length, 0);
assert.equal(document.querySelectorAll('.image-placeholder').length, 1);
document.querySelector('.image-placeholder').dispatchEvent(new window.MouseEvent('click', { bubbles: true, button: 0 }));
assert.equal(previewImagePayloads.length, 2);
// Mixed clipboard (text + image preview) forwards fallbackText to native bridge and falls back cleanly when no image is saved.
window.setMarkdown('');
const prevPasteCalls = pasteImagePayloads.length;
view.someProp('handlePaste', f => f(view, { preventDefault() {}, clipboardData: { getData: () => 'mixed **text**', files: [{ type: 'image/png' }] } }));
assert.equal(pasteImagePayloads.length, prevPasteCalls + 1);
assert.equal(pasteImagePayloads.at(-1).fallbackText, 'mixed **text**');
window.pasteMarkdownText(pasteImagePayloads.at(-1).fallbackText);
assert.equal(serializer.serialize(view.state.doc), 'mixed **text**');
// Ensure Safari 15 bundle output contains no regex lookbehind assertions.
const safariBundle = esbuild.buildSync({ entryPoints: [__dirname + '/editor.js'], bundle: true, minify: true, target: ['safari15'], write: false });
assert.equal(/\(\?<[=!]/.test(safariBundle.outputFiles[0].text), false, 'Safari 15 bundle must not contain regex lookbehind assertions');
// Cmd+Click on a link posts to openLink handler.
window.setMarkdown('[ExSticky](https://example.com)');
const anchor = document.querySelector('a[href]');
view.someProp('handleClick', f => f(view, 1, { metaKey: true, ctrlKey: false, target: anchor, preventDefault() {} }));
assert.deepEqual(openedLinks, ['https://example.com']);
window.setMarkdown(''); type('1. '); key('Backspace');
assert.equal(view.state.doc.firstChild.type.name, 'paragraph');
window.setMarkdown('1. 项目'); view.dispatch(view.state.tr.setSelection(view.state.selection.constructor.atEnd(view.state.doc))); // Explicit source parsing does not emit a save.
assert.ok(changes.length > 0);
assert.equal(document.querySelectorAll('script').length, 0);
view.destroy();
console.log('PASS: Markdown round trips, soft/hard breaks, task lists, tables, live lists, strike/HR/code-fence, paste, math modal, link click, undo/redo.');
