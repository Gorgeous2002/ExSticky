import Cocoa
import WebKit

@main
struct MarkdownEditorChecks {
    static func wait(_ label: String = "WebKit", _ predicate: () -> Bool) {
        let deadline = Date().addingTimeInterval(20)
        while !predicate() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        precondition(predicate(), "Timed out waiting for \(label)")
    }
    static func evaluate(_ web: WKWebView, _ script: String) -> Any? {
        var done = false
        var output: Any?
        var failure: Error?
        web.evaluateJavaScript(script) { value, error in output = value; failure = error; done = true }
        wait { done }
        precondition(failure == nil, "JavaScript failed: \(String(describing: failure))")
        return output
    }
    static func main() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 580, height: 540), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        let tempAttachments = FileManager.default.temporaryDirectory.appendingPathComponent("exsticky-md-assets-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempAttachments) }
        let store = ImageAttachmentStore(directory: tempAttachments)
        let editor = MarkdownEditor(frame: window.contentView!.bounds, attachmentStore: store)
        let source = "# Markdown 实时编辑\n\n1. 第一层\n   1. 第二层\n      1. 第三层 a\n      2. 第三层 b\n   2. 第二层 ii\n2. 第一层 2\n\n行内公式 $E=mc^2$\n\n$$\n\\sum_{i=1}^{n}i=\\frac{n(n+1)}{2}\n$$"
        editor.sourceProvider = { source }
        window.contentView = editor
        window.makeKeyAndOrderFront(nil)
        editor.load()
        wait { editor.webView.url != nil && !editor.webView.isLoading }
        wait { (evaluate(editor.webView, "typeof window.setMarkdown") as? String) == "function" }
        precondition(evaluate(editor.webView, "document.querySelectorAll('ol ol ol > li').length") as? Int == 2)
        let styles = evaluate(editor.webView, "['ol > li','ol ol > li','ol ol ol > li'].map(s=>getComputedStyle(document.querySelector(s), '::before').content).join('|')") as? String
        precondition((styles?.contains("counter(list-item)") == true || styles?.contains("decimal") == true) && styles?.contains("lower-roman") == true && styles?.contains("lower-alpha") == true, styles ?? "no list counters")
        precondition(evaluate(editor.webView, "document.querySelectorAll('.katex').length") as? Int == 2)
        precondition(evaluate(editor.webView, "document.querySelector('.ProseMirror').isContentEditable") as? Bool == true)
        // Empty list items must place the insertion caret after generated numbering.
        // An inline paragraph paints its empty caret before ::before in WebKit.
        let emptyLayout = evaluate(editor.webView, """
            (() => {
                const fixture = document.createElement('div'); fixture.className = 'ProseMirror';
                fixture.innerHTML = '<ol><li><p><br></p><ol><li><p><br></p><ol><li><p><br></p></li></ol></li></ol></li></ol>';
                document.body.append(fixture);
                const ok = [...fixture.querySelectorAll('p')].every(p => {
                    const text = p.getBoundingClientRect(), item = p.parentElement.getBoundingClientRect();
                    return text.x > item.x && text.height > 0
                        && getComputedStyle(p).display === 'block'
                        && getComputedStyle(p.parentElement).counterIncrement === 'list-item 1';
                });
                fixture.remove(); return ok;
            })()
            """) as? Bool
        precondition(emptyLayout == true, "Empty list editing boxes must follow markers at all three depths")
        // Programmatic source loading must not rewrite the stored Markdown.
        var saved: String?
        editor.onChange = { saved = $0 }
        editor.setSource("1. 原文\n2. 修改")
        _ = evaluate(editor.webView, "document.querySelector('.ProseMirror').focus()")
        precondition(saved == nil)
        // Browser editing is bridged back to the native persistence string.
        _ = evaluate(editor.webView, "document.execCommand('selectAll'); document.execCommand('insertText', false, '同步测试😀');")
        wait { saved?.contains("同步测试😀") == true }
        editor.setSource(source)
        // Verify custom task list checkbox styling and vertical alignment with first line of text.
        editor.setSource("- [ ] 待办事项：检查勾选框与行高对齐\n- [x] 已完成任务 Completed task\n  - [ ] 子任务 Nested item\n  - [x] 已完成子任务\n- 普通无序列表项")
        let taskMetrics = evaluate(editor.webView, """
            (() => {
                const boxes = [...document.querySelectorAll('input.task-checkbox')];
                if (boxes.length !== 4) return 'count:' + boxes.length;
                for (const box of boxes) {
                    const style = getComputedStyle(box);
                    if (style.webkitAppearance !== 'none' && style.appearance !== 'none') return 'appearance:' + style.appearance;
                    const boxRect = box.getBoundingClientRect();
                    const pRect = box.parentElement.querySelector('.task-content > p').getBoundingClientRect();
                    const boxMid = boxRect.top + boxRect.height / 2;
                    const pMid = pRect.top + pRect.height / 2;
                    if (Math.abs(boxMid - pMid) > 2.5) return 'align:' + boxMid + ' vs ' + pMid;
                    if (boxRect.height < pRect.height * 0.6 || boxRect.height > pRect.height * 0.95) return 'size:' + boxRect.height + ' vs ' + pRect.height;
                }
                const checked = document.querySelector('input.task-checkbox:checked');
                const after = getComputedStyle(checked, '::after');
                if (!after || after.content === 'none') return 'after:' + (after && after.content);
                return 'ok';
            })()
            """) as? String
        precondition(taskMetrics == "ok", "Task checkbox layout check failed: \(taskMetrics ?? "nil")")
        // Verify local attachment images load via custom exsticky-asset:// WKURLSchemeHandler and CSP.
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 24, pixelsHigh: 16, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 24, height: 16).fill()
        NSGraphicsContext.restoreGraphicsState()
        let pngData = rep.representation(using: .png, properties: [:])!
        let assetURL = store.saveImage(data: pngData, preferPNG: true)!
        saved = nil
        editor.setSource("")
        editor.insertImages([assetURL])
        wait { saved?.contains(assetURL) == true }
        wait {
            (evaluate(editor.webView, "(() => { const img = document.querySelector('.sticky-image img'); return Boolean(img && img.complete && img.naturalWidth === 24 && img.naturalHeight === 16); })()") as? Bool) == true
        }
        // Deleting the image, running zero-grace Clear All pruning, then Undoing must still render the image.
        saved = nil
        _ = evaluate(editor.webView, """
            (() => {
                const pm = document.querySelector('.ProseMirror');
                pm.focus();
                pm.dispatchEvent(new KeyboardEvent('keydown', { key: 'Backspace', bubbles: true, cancelable: true }));
            })()
            """)
        wait("image delete") { saved == "" }
        store.pruneUnused(referencedIn: [], gracePeriod: 0)
        editor.command("undo")
        wait("image undo markdown") { saved?.contains(assetURL) == true }
        wait("image undo reload") {
            (evaluate(editor.webView, "(() => { const img = document.querySelector('.sticky-image img'); return Boolean(img && img.complete && img.naturalWidth === 24 && img.naturalHeight === 16); })()") as? Bool) == true
        }
        // Fallback text paste from native bridge inserts Markdown cleanly.
        saved = nil
        editor.setSource("")
        editor.pasteMarkdownText("**混合剪贴板**")
        wait("fallback paste") { saved == "**混合剪贴板**" }
        editor.setSource(source)
        _ = evaluate(editor.webView, "document.body.offsetHeight")
        _ = evaluate(editor.webView, "document.documentElement.style.backgroundColor = 'white'; document.documentElement.style.colorScheme = 'light'; document.body.style.color = 'black';")
        var painted = false
        editor.webView.callAsyncJavaScript("await document.fonts.ready; await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));", arguments: [:], in: nil, in: .page) { _ in painted = true }
        wait { painted }
        var captured = false
        editor.webView.takeSnapshot(with: nil) { image, error in
            if let image = image, let data = image.tiffRepresentation, let rep = NSBitmapImageRep(data: data), let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: "/tmp/exsticky-markdown-preview.png"))
            }
            captured = true
        }
        wait { captured }
        print("PASS: real WKWebView bundled assets, empty list editing boxes at three depths, editable DOM, decimal/roman/alpha markers, KaTeX rendering, native Markdown bridge.")
        window.orderOut(nil)
    }
}
