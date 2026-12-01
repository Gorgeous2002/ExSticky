import Cocoa
import WebKit

// Read at the boundary between HTML navigation and the editor becoming usable.
private final class ReadAtNavigationFinish: NSObject, WKNavigationDelegate {
    let editor: MarkdownEditor
    var source: String?

    init(_ editor: MarkdownEditor) { self.editor = editor }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        editor.webView(webView, didFinish: navigation)
        editor.currentSource { self.source = $0 }
    }
}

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
        wait { editor.ready }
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
        // Single-clicking a pasted image opens the native enlarged preview window, supports zoom & multi-image navigation, and closes cleanly.
        let rep2 = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 480, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep2)
        NSColor.systemOrange.setFill()
        NSRect(x: 0, y: 0, width: 640, height: 480).fill()
        NSGraphicsContext.restoreGraphicsState()
        let pngData2 = rep2.representation(using: .png, properties: [:])!
        let assetURL2 = store.saveImage(data: pngData2, preferPNG: true)!
        editor.setSource("![](\(assetURL))\n\n![](\(assetURL2))")
        wait("two images rendered") {
            (evaluate(editor.webView, "document.querySelectorAll('.sticky-image img').length") as? Int) == 2
        }
        let cursorStyle = evaluate(editor.webView, "getComputedStyle(document.querySelector('.sticky-image img')).cursor") as? String
        precondition(cursorStyle == "zoom-in", "Expected zoom-in cursor on pasted image, got: \(cursorStyle ?? "nil")")
        _ = evaluate(editor.webView, "document.querySelectorAll('.sticky-image img')[1].dispatchEvent(new MouseEvent('click', { bubbles: true, button: 0 }));")
        wait("image preview open") {
            ImagePreviewController.shared.isVisible && ImagePreviewController.shared.currentAssetURL == assetURL2
        }
        precondition(ImagePreviewController.shared.imageCount == 2 && ImagePreviewController.shared.currentIndex == 1)
        let zoomBefore = ImagePreviewController.shared.currentZoom
        ImagePreviewController.shared.zoomIn()
        precondition(ImagePreviewController.shared.currentZoom > zoomBefore, "Zoom in should increase magnification")
        ImagePreviewController.shared.showPreviousImage()
        precondition(ImagePreviewController.shared.currentAssetURL == assetURL && ImagePreviewController.shared.currentIndex == 0)
        ImagePreviewController.shared.close()
        precondition(!ImagePreviewController.shared.isVisible, "Preview should close cleanly")
        // Regression 1: Truncated GIF header is rejected on import, and corrupted on-disk files never desync preview display/copy.
        let truncatedGifData = Data("GIF89a".utf8)
        precondition(store.saveImage(data: truncatedGifData, preferPNG: false) == nil, "Truncated GIF must be rejected on import")
        let corruptGifName = "deadbeefdeadbeefdeadbeefdeadbeef.gif"
        let corruptGifURL = store.assetURL(forFilename: corruptGifName)
        try! truncatedGifData.write(to: store.fileURL(forFilename: corruptGifName)!)
        // PNG followed only by a corrupted GIF: stepping Next prunes the broken file and keeps PNG active & copyable.
        let testPasteboard = NSPasteboard.withUniqueName()
        defer { testPasteboard.releaseGlobally() }
        ImagePreviewController.shared.show(
            assetURL: assetURL,
            allAssetURLs: [assetURL, corruptGifURL],
            initialIndex: 0,
            attachmentStore: store,
            sourceWindow: window
        )
        precondition(ImagePreviewController.shared.isVisible && ImagePreviewController.shared.currentAssetURL == assetURL)
        ImagePreviewController.shared.showNextImage()
        precondition(ImagePreviewController.shared.currentAssetURL == assetURL && ImagePreviewController.shared.imageCount == 1,
                     "Broken GIF must be pruned without changing displayed/copied image")
        ImagePreviewController.shared.copyCurrentImage(to: testPasteboard)
        let copiedPNG1 = testPasteboard.data(forType: .png)
        precondition(copiedPNG1 != nil && copiedPNG1 == store.loadAsset(fromAssetURL: assetURL)?.data, "Copied data must match active PNG")
        func buttons(in view: NSView) -> [NSButton] {
            view.subviews.compactMap { $0 as? NSButton } + view.subviews.flatMap { buttons(in: $0) }
        }
        let preview = ImagePreviewController.shared
        let copyButton = buttons(in: preview.panel!.contentView!).first { $0.action == #selector(ImagePreviewController.copyCurrentImage(_:)) }!
        let confirmationImage = copyButton.image
        preview.close()
        preview.show(assetURL: assetURL2, attachmentStore: store, sourceWindow: window)
        precondition(copyButton.image !== confirmationImage, "Opening another image must reset copy confirmation")
        // PNG -> corrupted GIF -> second valid PNG: stepping Next skips broken GIF and updates displayed & copied image atomically.
        ImagePreviewController.shared.show(
            assetURL: assetURL,
            allAssetURLs: [assetURL, corruptGifURL, assetURL2],
            initialIndex: 0,
            attachmentStore: store,
            sourceWindow: window
        )
        ImagePreviewController.shared.showNextImage()
        precondition(ImagePreviewController.shared.currentAssetURL == assetURL2 && ImagePreviewController.shared.imageCount == 2 && ImagePreviewController.shared.currentIndex == 1,
                     "Stepping past broken GIF must land on next valid image")
        ImagePreviewController.shared.copyCurrentImage(to: testPasteboard)
        precondition(testPasteboard.data(forType: .png) == store.loadAsset(fromAssetURL: assetURL2)?.data, "Copied data must match newly shown PNG")
        // Backward stepping over a corrupted GIF also skips cleanly.
        ImagePreviewController.shared.show(
            assetURL: assetURL,
            allAssetURLs: [assetURL2, corruptGifURL, assetURL],
            initialIndex: 2,
            attachmentStore: store,
            sourceWindow: window
        )
        ImagePreviewController.shared.showPreviousImage()
        precondition(ImagePreviewController.shared.currentAssetURL == assetURL2 && ImagePreviewController.shared.imageCount == 2 && ImagePreviewController.shared.currentIndex == 0,
                     "Stepping backward past broken GIF must land on previous valid image")
        // Regression 2: Missing image + duplicate image preserves exact clicked index mapping ([missing, A, B, A] @ 3 -> 3/3).
        let missingURL = store.assetURL(forFilename: "00000000000000000000000000000000.png")
        ImagePreviewController.shared.show(
            assetURL: assetURL,
            allAssetURLs: [missingURL, assetURL, assetURL2, assetURL],
            initialIndex: 3,
            attachmentStore: store,
            sourceWindow: window
        )
        precondition(ImagePreviewController.shared.imageCount == 3 && ImagePreviewController.shared.currentIndex == 2 && ImagePreviewController.shared.currentAssetURL == assetURL,
                     "Clicking last duplicate after a missing image must open at index 2 (3/3), got \(ImagePreviewController.shared.currentIndex)/\(ImagePreviewController.shared.imageCount)")
        ImagePreviewController.shared.showPreviousImage()
        precondition(ImagePreviewController.shared.currentIndex == 1 && ImagePreviewController.shared.currentAssetURL == assetURL2,
                     "Previous from last duplicate should navigate to B")
        ImagePreviewController.shared.close()
        precondition(!ImagePreviewController.shared.isVisible, "Preview should close cleanly")
        // Regression 3: Pasting/inserting images immediately after editor.load() (before WebKit finishes) queues and inserts them once ready.
        let earlyWindow = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 420, height: 320), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        let earlyEditor = MarkdownEditor(frame: earlyWindow.contentView!.bounds, attachmentStore: store)
        var earlySaved: String?
        earlyEditor.sourceProvider = { "" }
        earlyEditor.onChange = { earlySaved = $0 }
        earlyWindow.contentView = earlyEditor
        let navigationReader = ReadAtNavigationFinish(earlyEditor)
        earlyEditor.webView.navigationDelegate = navigationReader
        earlyEditor.load()
        earlyEditor.pasteMarkdownText("BEFORE")
        earlyEditor.insertImages([assetURL])
        earlyEditor.pasteMarkdownText("AFTER")
        let expected = "BEFORE![](\(assetURL))AFTER"
        var snapshots = [String]()
        earlyEditor.currentSource { snapshots.append($0) }
        earlyEditor.currentSource { snapshots.append($0) }
        wait("both pending reads") { snapshots.count == 2 }
        wait("snapshot during didFinish") { navigationReader.source != nil }
        precondition(snapshots == [expected, expected] && navigationReader.source == expected && earlySaved == expected)
        wait("queued early image insert markdown") { earlySaved?.contains(assetURL) == true }
        wait("queued early image insert DOM") {
            (evaluate(earlyEditor.webView, "(() => { const img = document.querySelector('.sticky-image img'); return Boolean(img && img.complete && img.naturalWidth === 24 && img.naturalHeight === 16); })()") as? Bool) == true
        }
        // An HTML navigation can finish while the bundled editor script is unavailable.
        // Reads waiting on that initialization must still complete with all pending content.
        let unavailable = MarkdownEditor(frame: .zero, attachmentStore: store)
        let disableScript = WKUserScript(source: "Object.defineProperty(window, 'getMarkdown', {get() { return undefined }, set(_) {}})", injectionTime: .atDocumentStart, forMainFrameOnly: true)
        unavailable.webView.configuration.userContentController.addUserScript(disableScript)
        unavailable.load()
        unavailable.pasteMarkdownText("before")
        unavailable.insertImages([assetURL])
        unavailable.pasteMarkdownText("after")
        var fallbackReads = [String]()
        unavailable.currentSource { fallbackReads.append($0) }
        unavailable.currentSource { fallbackReads.append($0) }
        wait("unavailable editor source fallback") { fallbackReads.count == 2 }
        let fallback = "before\n![](\(assetURL))\nafter"
        precondition(!unavailable.ready && fallbackReads == [fallback, fallback])
        // Exercise the menu paste entry and the save shared by close and application quit.
        let note = TextWindow()
        note.view.textView.string = ""
        let oldHistory = UserData.history
        defer { UserData.history = oldHistory }
        let marker = "quit-\(UUID().uuidString)"
        testPasteboard.clearContents()
        testPasteboard.setString(marker, forType: .string)
        precondition(note.view.handlePasteFromPasteboard(testPasteboard))
        note.view.insertImages([assetURL])
        var saves = 0
        note.saveContentToHistory { saves += 1 }
        note.saveContentToHistory { saves += 1 }
        wait("concurrent close and quit saves") { saves == 2 }
        let matching = UserData.history.filter { $0.content.contains(marker) }
        precondition(matching.count == 1 && matching[0].content == marker + "![](\(assetURL))")
        earlyWindow.orderOut(nil)
        editor.setSource("")
        editor.insertImages([assetURL])
        wait("single image reinserted") {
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
        editor.webView.callAsyncJavaScript("await document.fonts.ready; await new Promise(resolve => { const timer = setTimeout(resolve, 250); requestAnimationFrame(() => requestAnimationFrame(() => { clearTimeout(timer); resolve(); })); });", arguments: [:], in: nil, in: .page) { _ in painted = true }
        wait("paint") { painted }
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
