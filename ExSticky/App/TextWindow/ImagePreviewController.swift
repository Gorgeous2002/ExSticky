import Cocoa
import ImageIO
import UniformTypeIdentifiers

/// Native floating lightbox window for inspecting pasted sticky-note images at full size.
final class ImagePreviewController: NSObject, NSWindowDelegate {
    static let shared = ImagePreviewController()

    private static let minZoom: CGFloat = 0.1
    private static let maxZoom: CGFloat = 8.0
    private static let minWindowSize = NSSize(width: 420, height: 320)
    private static let horizontalFitPadding: CGFloat = 40
    private static let verticalFitPadding: CGFloat = 112

    private(set) var panel: ImagePreviewPanel?
    private weak var sourceWindow: NSWindow?
    private var attachmentStore: ImageAttachmentStore = .shared
    private var assetURLs: [String] = []
    private(set) var currentIndex: Int = 0
    private var currentAssetData: Data?
    private var currentAssetMimeType: String?
    private var currentImage: NSImage?
    private var baseDisplaySize: NSSize = .zero
    private var isFitMode = true
    private var copyFeedbackWorkItem: DispatchWorkItem?

    private var scrollView: PreviewScrollView!
    private var imageView: PreviewImageView!
    private var hudContainer: NSVisualEffectView!
    private var prevButton: NSButton!
    private var nextButton: NSButton!
    private var indexLabel: NSTextField!
    private var galleryDivider: NSView!
    private var zoomOutButton: NSButton!
    private var zoomLabelButton: NSButton!
    private var zoomInButton: NSButton!
    private var actualSizeButton: NSButton!
    private var copyButton: NSButton!

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    var currentAssetURL: String? {
        guard currentIndex >= 0, currentIndex < assetURLs.count else { return nil }
        return assetURLs[currentIndex]
    }

    var imageCount: Int {
        assetURLs.count
    }

    var currentZoom: CGFloat {
        scrollView?.magnification ?? 1.0
    }

    private struct DecodedImage {
        let assetURL: String
        let data: Data
        let mimeType: String
        let image: NSImage
        let displaySize: NSSize
        let hasAlpha: Bool
    }

    func show(
        assetURL: String,
        allAssetURLs: [String] = [],
        initialIndex: Int? = nil,
        attachmentStore: ImageAttachmentStore = .shared,
        sourceWindow: NSWindow? = nil
    ) {
        // Read and decode only the clicked image once; other images are loaded lazily on navigation.
        guard let decoded = decodeImage(at: assetURL, using: attachmentStore) else { return }
        self.attachmentStore = attachmentStore
        self.sourceWindow = sourceWindow

        var existsCache: [String: Bool] = [assetURL: true]
        var filteredURLs: [String] = []
        var mappedIndex: Int?
        for (originalIndex, candidateURL) in allAssetURLs.enumerated() {
            let exists: Bool
            if let cached = existsCache[candidateURL] {
                exists = cached
            } else {
                let checked = attachmentStore.assetExists(forAssetURL: candidateURL)
                existsCache[candidateURL] = checked
                exists = checked
            }
            guard exists else { continue }
            if let initialIndex = initialIndex,
               originalIndex == initialIndex,
               candidateURL == assetURL {
                mappedIndex = filteredURLs.count
            }
            filteredURLs.append(candidateURL)
        }

        if filteredURLs.isEmpty {
            self.assetURLs = [assetURL]
            self.currentIndex = 0
        } else if let mappedIndex = mappedIndex {
            self.assetURLs = filteredURLs
            self.currentIndex = mappedIndex
        } else if let fallbackIndex = filteredURLs.firstIndex(of: assetURL) {
            self.assetURLs = filteredURLs
            self.currentIndex = fallbackIndex
        } else {
            self.assetURLs = [assetURL]
            self.currentIndex = 0
        }

        let previewPanel = ensurePanel()
        configureWindowPlacement(previewPanel, relativeTo: sourceWindow)
        applyDecodedImage(decoded, resizeWindow: true)
        previewPanel.makeKeyAndOrderFront(nil)
    }

    func close() {
        resetCopyFeedback()
        guard let previewPanel = panel, previewPanel.isVisible else { return }
        let returnTarget = sourceWindow
        previewPanel.orderOut(nil)
        if let returnTarget = returnTarget, returnTarget.isVisible {
            returnTarget.makeKeyAndOrderFront(nil)
        }
    }

    func closeIfOwned(by window: NSWindow) {
        if sourceWindow === window {
            sourceWindow = nil
            close()
        }
    }

    // MARK: - Zoom & Navigation API

    @objc func zoomIn(_ sender: Any? = nil) {
        setZoom(currentZoom * 1.25)
    }

    @objc func zoomOut(_ sender: Any? = nil) {
        setZoom(currentZoom / 1.25)
    }

    @objc func fitToWindow(_ sender: Any? = nil) {
        isFitMode = true
        applyFitMagnification()
    }

    @objc func zoomToActualSize(_ sender: Any? = nil) {
        isFitMode = false
        setZoom(1.0)
    }

    func toggleDoubleClickZoom(at documentPoint: NSPoint) {
        let fit = fitMagnification()
        let nearFit = abs(currentZoom - fit) < 0.04
        if nearFit {
            let target: CGFloat = fit < 0.92 ? 1.0 : 2.0
            isFitMode = false
            setZoom(target, centeredAt: documentPoint)
        } else {
            fitToWindow()
        }
    }

    @objc func showPreviousImage(_ sender: Any? = nil) {
        stepImage(direction: -1)
    }

    @objc func showNextImage(_ sender: Any? = nil) {
        stepImage(direction: 1)
    }

    private func stepImage(direction: Int) {
        guard assetURLs.count > 1 else { return }
        let offset = direction > 0 ? 1 : -1
        let maxAttempts = assetURLs.count - 1
        var visited = 0
        while visited < maxAttempts && assetURLs.count > 1 {
            let count = assetURLs.count
            let probeIndex = ((currentIndex + offset) % count + count) % count
            if probeIndex == currentIndex { break }
            let candidateURL = assetURLs[probeIndex]
            if let decoded = decodeImage(at: candidateURL, using: attachmentStore) {
                currentIndex = probeIndex
                applyDecodedImage(decoded, resizeWindow: false)
                return
            }
            // Remove undecodable/corrupted entry without disturbing the currently displayed valid image.
            assetURLs.remove(at: probeIndex)
            if probeIndex < currentIndex {
                currentIndex -= 1
            }
            visited += 1
        }
        updateGalleryControls()
    }

    @objc func copyCurrentImage(_ sender: Any? = nil) {
        copyCurrentImage(to: .general)
    }

    func copyCurrentImage(to pasteboard: NSPasteboard) {
        guard let data = currentAssetData, let image = currentImage else { return }
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        if currentAssetMimeType == "image/png" {
            item.setData(data, forType: .png)
        } else if currentAssetMimeType == "image/gif" {
            item.setData(data, forType: NSPasteboard.PasteboardType(UTType.gif.identifier))
        } else if currentAssetMimeType == "image/jpeg" {
            item.setData(data, forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier))
        }
        if let tiff = image.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
        pasteboard.writeObjects([item])
        flashCopyConfirmation()
    }

    // MARK: - NSWindowDelegate

    func windowDidResize(_ notification: Notification) {
        guard isFitMode else {
            updateZoomLabel()
            return
        }
        applyFitMagnification()
    }

    func windowWillClose(_ notification: Notification) {
        resetCopyFeedback()
        if let returnTarget = sourceWindow, returnTarget.isVisible {
            DispatchQueue.main.async {
                returnTarget.makeKeyAndOrderFront(nil)
            }
        }
    }

    // MARK: - Panel Construction

    private func ensurePanel() -> ImagePreviewPanel {
        if let existing = panel {
            return existing
        }

        let styleMask: NSWindow.StyleMask = [.titled, .closable, .resizable, .fullSizeContentView]
        let newPanel = ImagePreviewPanel(
            contentRect: NSRect(origin: .zero, size: Self.minWindowSize),
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        newPanel.delegate = self
        newPanel.previewController = self
        newPanel.isFloatingPanel = false
        newPanel.hidesOnDeactivate = false
        newPanel.isReleasedWhenClosed = false
        newPanel.titlebarAppearsTransparent = true
        newPanel.titleVisibility = .hidden
        newPanel.isMovableByWindowBackground = true
        newPanel.minSize = Self.minWindowSize
        newPanel.standardWindowButton(.miniaturizeButton)?.isHidden = true

        let rootView = NSVisualEffectView()
        rootView.material = .underWindowBackground
        rootView.blendingMode = .behindWindow
        rootView.state = .active
        newPanel.contentView = rootView

        let clipView = CenteringClipView()
        clipView.drawsBackground = false
        clipView.postsBoundsChangedNotifications = true

        let previewScroll = PreviewScrollView()
        previewScroll.contentView = clipView
        previewScroll.drawsBackground = false
        previewScroll.hasHorizontalScroller = true
        previewScroll.hasVerticalScroller = true
        previewScroll.autohidesScrollers = true
        previewScroll.allowsMagnification = true
        previewScroll.minMagnification = Self.minZoom
        previewScroll.maxMagnification = Self.maxZoom
        previewScroll.translatesAutoresizingMaskIntoConstraints = false
        previewScroll.onManualZoom = { [weak self] in
            self?.isFitMode = false
            self?.updateZoomLabel()
        }
        previewScroll.onDoubleClick = { [weak self] point in
            self?.toggleDoubleClickZoom(at: point)
        }
        previewScroll.onBackdropClick = { [weak self] in
            self?.close()
        }

        let previewImage = PreviewImageView()
        previewImage.imageScaling = .scaleProportionallyUpOrDown
        previewImage.imageAlignment = .alignCenter
        previewImage.animates = true
        previewScroll.documentView = previewImage

        rootView.addSubview(previewScroll)
        NSLayoutConstraint.activate([
            previewScroll.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            previewScroll.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            previewScroll.topAnchor.constraint(equalTo: rootView.topAnchor),
            previewScroll.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
        ])

        scrollView = previewScroll
        imageView = previewImage

        setupHUD(in: rootView)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScrollMagnify(_:)),
            name: NSScrollView.willStartLiveMagnifyNotification,
            object: previewScroll
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScrollMagnify(_:)),
            name: NSScrollView.didEndLiveMagnifyNotification,
            object: previewScroll
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleClipBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification,
            object: clipView
        )

        panel = newPanel
        return newPanel
    }

    private func setupHUD(in rootView: NSView) {
        let hud = NSVisualEffectView()
        hud.material = .hudWindow
        hud.blendingMode = .withinWindow
        hud.state = .active
        hud.wantsLayer = true
        hud.layer?.cornerRadius = 16
        hud.layer?.masksToBounds = true
        hud.layer?.borderWidth = 0.5
        hud.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        hud.translatesAutoresizingMaskIntoConstraints = false

        prevButton = makeIconButton(
            symbol: "chevron.left",
            tooltip: String(localized: "Previous Image"),
            action: #selector(showPreviousImage(_:))
        )
        indexLabel = NSTextField(labelWithString: "1 / 1")
        indexLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        indexLabel.textColor = .secondaryLabelColor
        indexLabel.alignment = .center

        nextButton = makeIconButton(
            symbol: "chevron.right",
            tooltip: String(localized: "Next Image"),
            action: #selector(showNextImage(_:))
        )
        galleryDivider = makeDivider()

        zoomOutButton = makeIconButton(
            symbol: "minus.magnifyingglass",
            tooltip: String(localized: "Zoom Out"),
            action: #selector(zoomOut(_:))
        )

        zoomLabelButton = NSButton(title: "100%", target: self, action: #selector(fitToWindow(_:)))
        zoomLabelButton.isBordered = false
        zoomLabelButton.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        zoomLabelButton.contentTintColor = .labelColor
        zoomLabelButton.toolTip = String(localized: "Fit to Window")
        zoomLabelButton.setAccessibilityLabel(String(localized: "Fit to Window"))
        zoomLabelButton.translatesAutoresizingMaskIntoConstraints = false
        zoomLabelButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true

        zoomInButton = makeIconButton(
            symbol: "plus.magnifyingglass",
            tooltip: String(localized: "Zoom In"),
            action: #selector(zoomIn(_:))
        )

        actualSizeButton = makeIconButton(
            symbol: "1.magnifyingglass",
            tooltip: String(localized: "Actual Size"),
            action: #selector(zoomToActualSize(_:))
        )

        let copyDivider = makeDivider()
        copyButton = makeIconButton(
            symbol: "doc.on.doc",
            tooltip: String(localized: "Copy Image"),
            action: #selector(copyCurrentImage(_:))
        )

        let stack = NSStackView(views: [
            prevButton, indexLabel, nextButton, galleryDivider,
            zoomOutButton, zoomLabelButton, zoomInButton, actualSizeButton,
            copyDivider, copyButton,
        ])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false

        hud.addSubview(stack)
        rootView.addSubview(hud)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: hud.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: hud.trailingAnchor),
            stack.topAnchor.constraint(equalTo: hud.topAnchor),
            stack.bottomAnchor.constraint(equalTo: hud.bottomAnchor),
            hud.centerXAnchor.constraint(equalTo: rootView.centerXAnchor),
            hud.bottomAnchor.constraint(equalTo: rootView.bottomAnchor, constant: -14),
        ])
        hudContainer = hud
    }

    private func makeIconButton(symbol: String, tooltip: String, action: Selector) -> NSButton {
        let button = NSButton(frame: .zero)
        button.bezelStyle = .regularSquare
        button.isBordered = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        button.contentTintColor = .labelColor
        button.target = self
        button.action = action
        button.toolTip = tooltip
        button.setAccessibilityLabel(tooltip)
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 26),
            button.heightAnchor.constraint(equalToConstant: 24),
        ])
        return button
    }

    private func makeDivider() -> NSView {
        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.separatorColor.cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.heightAnchor.constraint(equalToConstant: 14),
        ])
        return divider
    }

    private func configureWindowPlacement(_ previewPanel: ImagePreviewPanel, relativeTo sourceWindow: NSWindow?) {
        if let sourceWindow = sourceWindow,
           sourceWindow.level.rawValue >= NSWindow.Level.floating.rawValue {
            previewPanel.level = NSWindow.Level(rawValue: sourceWindow.level.rawValue + 1)
        } else {
            previewPanel.level = .normal
        }

        var behavior: NSWindow.CollectionBehavior = [.managed]
        if let sourceWindow = sourceWindow, sourceWindow.collectionBehavior.contains(.canJoinAllSpaces) {
            behavior.formUnion([.canJoinAllSpaces, .fullScreenAuxiliary])
        }
        previewPanel.collectionBehavior = behavior
    }

    // MARK: - Image Loading & Sizing

    private func decodeImage(at rawURL: String, using store: ImageAttachmentStore) -> DecodedImage? {
        guard let asset = store.loadAsset(fromAssetURL: rawURL),
              let source = CGImageSourceCreateWithData(asset.data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil,
              let image = NSImage(data: asset.data) else {
            return nil
        }

        var displaySize = image.size
        var hasAlpha = false
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            if let pxW = props[kCGImagePropertyPixelWidth] as? CGFloat,
               let pxH = props[kCGImagePropertyPixelHeight] as? CGFloat,
               pxW > 0, pxH > 0 {
                displaySize = NSSize(width: pxW, height: pxH)
            }
            if let alphaFlag = props[kCGImagePropertyHasAlpha] as? Bool {
                hasAlpha = alphaFlag
            }
        }
        if displaySize.width <= 0 || displaySize.height <= 0 {
            displaySize = NSSize(width: 320, height: 240)
        }
        return DecodedImage(
            assetURL: rawURL,
            data: asset.data,
            mimeType: asset.mimeType,
            image: image,
            displaySize: displaySize,
            hasAlpha: hasAlpha
        )
    }

    private func applyDecodedImage(_ decoded: DecodedImage, resizeWindow: Bool) {
        guard let previewPanel = panel else { return }

        resetCopyFeedback()
        currentAssetData = decoded.data
        currentAssetMimeType = decoded.mimeType
        currentImage = decoded.image

        baseDisplaySize = decoded.displaySize
        imageView.showsCheckerboard = decoded.hasAlpha
        imageView.animates = decoded.mimeType == "image/gif"
        imageView.image = decoded.image
        imageView.frame = NSRect(origin: .zero, size: baseDisplaySize)

        if resizeWindow {
            let screen = sourceWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first
            let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let maxSize = NSSize(width: visibleFrame.width * 0.85, height: visibleFrame.height * 0.85)
            let desiredSize = preferredWindowSize(for: baseDisplaySize, maxSize: maxSize)
            let origin = NSPoint(
                x: visibleFrame.midX - desiredSize.width / 2,
                y: visibleFrame.midY - desiredSize.height / 2
            )
            previewPanel.setFrame(NSRect(origin: origin, size: desiredSize), display: false)
        }

        updateGalleryControls()
        isFitMode = true
        previewPanel.contentView?.layoutSubtreeIfNeeded()
        applyFitMagnification()
        scrollView.window?.invalidateCursorRects(for: scrollView)
    }

    private func preferredWindowSize(for imageSize: NSSize, maxSize: NSSize) -> NSSize {
        let maxCanvasW = max(1, maxSize.width - Self.horizontalFitPadding)
        let maxCanvasH = max(1, maxSize.height - Self.verticalFitPadding)
        let scale = min(1.0, min(maxCanvasW / imageSize.width, maxCanvasH / imageSize.height))
        let fittedW = ceil(imageSize.width * scale) + Self.horizontalFitPadding
        let fittedH = ceil(imageSize.height * scale) + Self.verticalFitPadding
        let width = min(maxSize.width, max(Self.minWindowSize.width, fittedW))
        let height = min(maxSize.height, max(Self.minWindowSize.height, fittedH))
        return NSSize(width: width, height: height)
    }

    private func fitMagnification() -> CGFloat {
        guard baseDisplaySize.width > 0, baseDisplaySize.height > 0 else { return 1.0 }
        let viewport = scrollView.contentView.frame.size
        let availableW = max(1, viewport.width - Self.horizontalFitPadding)
        let availableH = max(1, viewport.height - Self.verticalFitPadding)
        let scale = min(availableW / baseDisplaySize.width, availableH / baseDisplaySize.height)
        return max(Self.minZoom, min(1.0, scale))
    }

    private func applyFitMagnification() {
        let target = fitMagnification()
        setZoom(target, keepFitMode: true)
    }

    private func setZoom(_ target: CGFloat, centeredAt point: NSPoint? = nil, keepFitMode: Bool = false) {
        let clamped = max(Self.minZoom, min(Self.maxZoom, target))
        if !keepFitMode {
            isFitMode = false
        }
        if let point = point {
            scrollView.setMagnification(clamped, centeredAt: point)
        } else {
            let center = NSPoint(x: baseDisplaySize.width / 2, y: baseDisplaySize.height / 2)
            scrollView.setMagnification(clamped, centeredAt: center)
        }
        let constrained = scrollView.contentView.constrainBoundsRect(scrollView.contentView.bounds)
        scrollView.contentView.setBoundsOrigin(constrained.origin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        updateZoomLabel()
        scrollView.window?.invalidateCursorRects(for: scrollView)
    }

    @objc private func handleScrollMagnify(_ notification: Notification) {
        isFitMode = false
        updateZoomLabel()
        scrollView.window?.invalidateCursorRects(for: scrollView)
    }

    @objc private func handleClipBoundsChanged(_ notification: Notification) {
        updateZoomLabel()
    }

    private func updateZoomLabel() {
        let percent = Int((currentZoom * 100).rounded())
        zoomLabelButton?.title = "\(percent)%"
    }

    private func updateGalleryControls() {
        let multi = assetURLs.count > 1
        prevButton?.isHidden = !multi
        nextButton?.isHidden = !multi
        indexLabel?.isHidden = !multi
        galleryDivider?.isHidden = !multi
        if multi {
            indexLabel?.stringValue = "\(currentIndex + 1) / \(assetURLs.count)"
        }
    }

    private func resetCopyFeedback() {
        copyFeedbackWorkItem?.cancel()
        copyFeedbackWorkItem = nil
        copyButton?.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: String(localized: "Copy Image"))
    }

    private func flashCopyConfirmation() {
        copyFeedbackWorkItem?.cancel()
        copyButton?.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: String(localized: "Copied"))
        let item = DispatchWorkItem { [weak self] in
            self?.resetCopyFeedback()
        }
        copyFeedbackWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item)
    }
}

// MARK: - Panel & Views

final class ImagePreviewPanel: NSPanel {
    weak var previewController: ImagePreviewController?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        previewController?.close()
    }

    @objc func copy(_ sender: Any?) {
        previewController?.copyCurrentImage(sender)
    }

    override func keyDown(with event: NSEvent) {
        guard let controller = previewController else {
            super.keyDown(with: event)
            return
        }
        switch event.keyCode {
        case 53, 49: // Escape, Space
            controller.close()
            return
        case 123: // Left arrow
            controller.showPreviousImage()
            return
        case 124: // Right arrow
            controller.showNextImage()
            return
        default:
            break
        }
        if let chars = event.charactersIgnoringModifiers {
            switch chars {
            case "+", "=":
                controller.zoomIn()
                return
            case "-", "_":
                controller.zoomOut()
                return
            case "0":
                controller.fitToWindow()
                return
            case "1":
                controller.zoomToActualSize()
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }
}

private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let documentView = documentView else { return rect }
        let docFrame = documentView.frame
        if rect.width > docFrame.width {
            rect.origin.x = docFrame.origin.x - (rect.width - docFrame.width) / 2
        }
        if rect.height > docFrame.height {
            rect.origin.y = docFrame.origin.y - (rect.height - docFrame.height) / 2
        }
        return rect
    }
}

private final class PreviewScrollView: NSScrollView {
    var onManualZoom: (() -> Void)?
    var onDoubleClick: ((NSPoint) -> Void)?
    var onBackdropClick: (() -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }

    private var canPanDocument: Bool {
        guard let doc = documentView else { return false }
        let visible = contentView.bounds.size
        return visible.width < doc.frame.width - 1 || visible.height < doc.frame.height - 1
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if canPanDocument, let doc = documentView {
            let docRectInSelf = convert(doc.bounds, from: doc)
            let clipped = docRectInSelf.intersection(bounds)
            if !clipped.isEmpty {
                addCursorRect(clipped, cursor: .openHand)
            }
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let wantsZoom = !event.hasPreciseScrollingDeltas
            || event.modifierFlags.contains(.option)
            || event.modifierFlags.contains(.command)
        guard wantsZoom, event.scrollingDeltaY != 0 else {
            super.scrollWheel(with: event)
            return
        }
        let delta = event.scrollingDeltaY
        let factor: CGFloat = event.hasPreciseScrollingDeltas
            ? exp(delta * 0.01)
            : (delta > 0 ? 1.15 : 1.0 / 1.15)
        let target = max(minMagnification, min(maxMagnification, magnification * factor))
        let localPoint = convert(event.locationInWindow, from: nil)
        let docPoint = contentView.convert(localPoint, from: self)
        setMagnification(target, centeredAt: docPoint)
        let constrained = contentView.constrainBoundsRect(contentView.bounds)
        contentView.setBoundsOrigin(constrained.origin)
        reflectScrolledClipView(contentView)
        onManualZoom?()
        window?.invalidateCursorRects(for: self)
    }

    override func mouseDown(with event: NSEvent) {
        guard let doc = documentView, let window = window else {
            super.mouseDown(with: event)
            return
        }
        let pointInDoc = doc.convert(event.locationInWindow, from: nil)
        let hitImage = doc.bounds.contains(pointInDoc)

        if event.clickCount == 2 && hitImage {
            onDoubleClick?(pointInDoc)
            return
        }

        let startInWindow = event.locationInWindow
        let startOrigin = contentView.bounds.origin
        let scale = max(0.01, magnification)

        if hitImage && canPanDocument {
            NSCursor.closedHand.push()
            defer { NSCursor.pop() }
            window.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: .greatestFiniteMagnitude, mode: .eventTracking) { nextEvent, stop in
                guard let nextEvent = nextEvent else { return }
                if nextEvent.type == .leftMouseDragged {
                    let dx = (nextEvent.locationInWindow.x - startInWindow.x) / scale
                    let dy = (nextEvent.locationInWindow.y - startInWindow.y) / scale
                    let proposed = NSRect(
                        origin: NSPoint(x: startOrigin.x - dx, y: startOrigin.y - dy),
                        size: self.contentView.bounds.size
                    )
                    let constrained = self.contentView.constrainBoundsRect(proposed)
                    self.contentView.setBoundsOrigin(constrained.origin)
                    self.reflectScrolledClipView(self.contentView)
                } else if nextEvent.type == .leftMouseUp {
                    stop.pointee = true
                }
            }
            return
        }

        var didDrag = false
        window.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: .greatestFiniteMagnitude, mode: .eventTracking) { nextEvent, stop in
            guard let nextEvent = nextEvent else { return }
            if nextEvent.type == .leftMouseDragged {
                let distance = hypot(nextEvent.locationInWindow.x - startInWindow.x, nextEvent.locationInWindow.y - startInWindow.y)
                if distance > 4 {
                    didDrag = true
                    stop.pointee = true
                }
            } else if nextEvent.type == .leftMouseUp {
                stop.pointee = true
            }
        }

        if didDrag {
            window.performDrag(with: event)
        } else if !hitImage {
            onBackdropClick?()
        }
    }
}

private final class PreviewImageView: NSImageView {
    var showsCheckerboard = false
    override var mouseDownCanMoveWindow: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        if showsCheckerboard {
            drawCheckerboard(in: dirtyRect)
        }
        super.draw(dirtyRect)
    }

    private func drawCheckerboard(in rect: NSRect) {
        let tile: CGFloat = 10
        let light = NSColor.labelColor.withAlphaComponent(0.04)
        let dark = NSColor.labelColor.withAlphaComponent(0.10)
        light.setFill()
        rect.fill()
        dark.setFill()
        let startCol = Int(floor(rect.minX / tile))
        let endCol = Int(ceil(rect.maxX / tile))
        let startRow = Int(floor(rect.minY / tile))
        let endRow = Int(ceil(rect.maxY / tile))
        for row in startRow..<endRow {
            for col in startCol..<endCol where (row + col) & 1 == 0 {
                NSRect(x: CGFloat(col) * tile, y: CGFloat(row) * tile, width: tile, height: tile).fill()
            }
        }
    }
}
