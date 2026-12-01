import Cocoa
import WebKit

/// Keeps Markdown as the persistence format while WebKit owns the live editing surface.
final class MarkdownEditor: NSView, WKNavigationDelegate, WKScriptMessageHandler {
    private(set) var webView: WKWebView!
    let attachmentStore: ImageAttachmentStore
    var onChange: ((String) -> Void)?
    var onPreviewImage: ((_ assetURL: String, _ allAssetURLs: [String], _ index: Int?) -> Void)?
    var sourceProvider: (() -> String)?
    var fontProvider: (() -> NSFont?)?
    private(set) var ready = false
    private var isLoadingEditor = false
    private var waitingForSource: [(String) -> Void] = []
    private var navigation: WKNavigation?
    private var loadedEditorURL: URL?
    private enum Paste {
        case images([String])
        case text(String)

        var markdown: String {
            switch self {
            case .images(let urls): return urls.map { "![](\($0))" }.joined(separator: "\n")
            case .text(let text): return text
            }
        }
    }
    private var pendingPastes: [Paste] = []
    private var initialSource: String?
    private var selectionBackground = "Highlight"
    private var selectionForeground = "HighlightText"
    private let errorLabel = NSTextField(wrappingLabelWithString: String(localized: "Markdown editor could not load. Switch to Source to continue editing."))

    init(frame: NSRect, attachmentStore: ImageAttachmentStore = .shared) {
        self.attachmentStore = attachmentStore
        super.init(frame: frame)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(AssetSchemeHandler(store: attachmentStore), forURLScheme: ImageAttachmentStore.scheme)
        let stickyWebView = StickyWebView(frame: .zero, configuration: configuration, attachmentStore: attachmentStore)
        stickyWebView.onDropImages = { [weak self] urls in
            self?.insertImages(urls)
        }
        webView = stickyWebView
        // Register through a weak proxy: WKUserContentController retains its handlers.
        let handler = WeakScriptHandler(self)
        configuration.userContentController.add(handler, name: "markdownChanged")
        configuration.userContentController.add(handler, name: "openLink")
        configuration.userContentController.add(handler, name: "pasteImage")
        configuration.userContentController.add(handler, name: "previewImage")
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        addSubview(webView)
        webView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: leadingAnchor), webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor), webView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        errorLabel.isHidden = true
        addSubview(errorLabel)
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            errorLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            errorLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            errorLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func load() {
        guard let url = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Markdown") else {
            loadingFailed()
            return
        }
        isLoadingEditor = true
        loadedEditorURL = url
        navigation = webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }

    func setSource(_ source: String) {
        guard ready else {
            initialSource = source
            pendingPastes.removeAll()
            return
        }
        webView.callAsyncJavaScript("window.setMarkdown(source)", arguments: ["source": source], in: nil, in: .page) { [weak self] result in
            if case .failure = result { self?.errorLabel.isHidden = false }
        }
    }

    func currentSource(_ completion: @escaping (String) -> Void) {
        guard ready else {
            if isLoadingEditor && !pendingPastes.isEmpty {
                waitingForSource.append(completion)
                return
            }
            var source = initialSource ?? sourceProvider?() ?? ""
            if !pendingPastes.isEmpty {
                let additions = pendingPastes.map(\.markdown).joined(separator: "\n")
                source = source.isEmpty ? additions : source + "\n" + additions
                // Commit once so a second save, mode switch or reload sees the same text.
                initialSource = source
                pendingPastes.removeAll()
                onChange?(source)
            }
            completion(source)
            return
        }
        webView.callAsyncJavaScript("return window.getMarkdown()", arguments: [:], in: nil, in: .page) { [weak self] result in
            if case .success(let value) = result, let source = value as? String { completion(source) }
            else { completion(self?.sourceProvider?() ?? "") }
        }
    }

    func updateSelection(background: NSColor, foreground: NSColor) {
        func css(_ color: NSColor) -> String {
            let rgb = color.usingColorSpace(.sRGB) ?? .black
            return "rgb(\(Int(rgb.redComponent * 255)),\(Int(rgb.greenComponent * 255)),\(Int(rgb.blueComponent * 255)))"
        }
        selectionBackground = css(background)
        selectionForeground = css(foreground)
        applySelection()
    }

    private func applySelection() {
        guard ready else { return }
        webView.callAsyncJavaScript("document.documentElement.style.setProperty('--selection-background', background); document.documentElement.style.setProperty('--selection-foreground', foreground);",
                                   arguments: ["background": selectionBackground, "foreground": selectionForeground], in: nil, in: .page, completionHandler: nil)
    }

    func updateStyle(font: NSFont?) {
        guard ready else { return }
        let resolvedFont = font ?? fontProvider?() ?? NSFont(name: UserSettings.text.font, size: CGFloat(UserSettings.text.size))
        let size = resolvedFont?.pointSize ?? CGFloat(UserSettings.text.size)
        let family = resolvedFont?.familyName ?? UserSettings.text.font
        webView.callAsyncJavaScript(
            "document.body.style.fontSize = size + 'px'; document.body.style.fontFamily = '\"' + family.replace(/[\"\\\\]/g, '\\\\$&') + '\", -apple-system, sans-serif';",
            arguments: ["size": size, "family": family], in: nil, in: .page, completionHandler: nil
        )
    }

    func command(_ name: String) {
        guard ready else { return }
        webView.callAsyncJavaScript("window.editorCommand(name)", arguments: ["name": name], in: nil, in: .page, completionHandler: nil)
    }

    func insertImages(_ urls: [String]) {
        guard !urls.isEmpty else { return }
        guard ready else {
            pendingPastes.append(.images(urls))
            return
        }
        webView.callAsyncJavaScript("window.insertImages(urls)", arguments: ["urls": urls], in: nil, in: .page, completionHandler: nil)
    }

    func pasteMarkdownText(_ text: String) {
        guard !text.isEmpty else { return }
        guard ready else {
            pendingPastes.append(.text(text))
            return
        }
        webView.callAsyncJavaScript("window.pasteMarkdownText(text)", arguments: ["text": text], in: nil, in: .page, completionHandler: nil)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame else { return }
        if message.name == "markdownChanged", let source = message.body as? String {
            onChange?(source)
        } else if message.name == "openLink", let raw = message.body as? String,
                  let url = URL(string: raw),
                  ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "") {
            NSWorkspace.shared.open(url)
        } else if message.name == "pasteImage" {
            let urls = attachmentStore.saveImages(fromPasteboard: .general)
            if !urls.isEmpty {
                insertImages(urls)
            } else if let dict = message.body as? [String: Any],
                      let fallback = dict["fallbackText"] as? String, !fallback.isEmpty {
                pasteMarkdownText(fallback)
            }
        } else if message.name == "previewImage" {
            let src: String?
            let images: [String]
            let index: Int?
            if let dict = message.body as? [String: Any] {
                src = dict["src"] as? String
                images = (dict["images"] as? [String]) ?? []
                index = (dict["index"] as? NSNumber)?.intValue
            } else if let raw = message.body as? String {
                src = raw
                images = [raw]
                index = 0
            } else {
                src = nil
                images = []
                index = nil
            }
            guard let assetURL = src,
                  ImageAttachmentStore.filename(fromAssetURL: assetURL) != nil else {
                return
            }
            if let onPreviewImage = onPreviewImage {
                onPreviewImage(assetURL, images, index)
            } else {
                ImagePreviewController.shared.show(
                    assetURL: assetURL,
                    allAssetURLs: images,
                    initialIndex: index,
                    attachmentStore: attachmentStore,
                    sourceWindow: window
                )
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard self.navigation === navigation else { return }
        // A finished HTML navigation does not guarantee that its bundled editor loaded.
        webView.evaluateJavaScript("typeof window.getMarkdown === 'function'") { [weak self] value, _ in
            guard let self = self, self.navigation === navigation else { return }
            guard value as? Bool == true else {
                self.loadingFailed()
                return
            }
            self.startEditing()
        }
    }

    private func startEditing() {
        errorLabel.isHidden = true
        isLoadingEditor = false
        ready = true
        // Submit initialization and every pending edit in the same main-thread turn.
        // WebKit receives them before a subsequent getMarkdown (including during quit).
        setSource(initialSource ?? sourceProvider?() ?? "")
        initialSource = nil
        for paste in pendingPastes {
            switch paste {
            case .images(let urls): insertImages(urls)
            case .text(let text): pasteMarkdownText(text)
            }
        }
        pendingPastes.removeAll()
        finishSourceReads()
        updateStyle(font: fontProvider?())
        applySelection()
    }

    private func finishSourceReads() {
        let readers = waitingForSource
        waitingForSource.removeAll()
        for reader in readers { currentSource(reader) }
    }

    private func loadingFailed() {
        ready = false
        isLoadingEditor = false
        errorLabel.isHidden = false
        finishSourceReads()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if self.navigation === navigation { loadingFailed() }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if self.navigation === navigation { loadingFailed() }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false
        load()
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.navigationType == .linkActivated {
            if let url = navigationAction.request.url, ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                NSWorkspace.shared.open(url)
            }
            decisionHandler(.cancel)
        } else {
            let allowed = navigationAction.request.url?.standardizedFileURL == loadedEditorURL?.standardizedFileURL
            decisionHandler(allowed ? .allow : .cancel)
        }
    }
}

private final class StickyWebView: WKWebView {
    private let attachmentStore: ImageAttachmentStore
    var onDropImages: (([String]) -> Void)?

    init(frame: CGRect, configuration: WKWebViewConfiguration, attachmentStore: ImageAttachmentStore) {
        self.attachmentStore = attachmentStore
        super.init(frame: frame, configuration: configuration)
        registerForDraggedTypes([.fileURL, .png, .tiff])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if attachmentStore.pasteboardHasImages(sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if attachmentStore.pasteboardHasImages(sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if attachmentStore.pasteboardHasImages(sender.draggingPasteboard) {
            let urls = attachmentStore.saveImages(fromPasteboard: sender.draggingPasteboard)
            if !urls.isEmpty {
                onDropImages?(urls)
                return true
            }
        }
        return super.performDragOperation(sender)
    }
}

private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
