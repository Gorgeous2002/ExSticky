import Cocoa
import XCLog

class TextWindow: NSWindow {
    // MARK: - Window

    private var windowDelegate: TextWindowDelegate!

    convenience init() {
        XCLog(.trace)
        let styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        self.init(
            contentRect: .zero,
            styleMask: styleMask,
            backing: .buffered,
            defer: true
        )
        self.windowDelegate = TextWindowDelegate()
        self.delegate = windowDelegate

        let color_theme = UserSettings.appearence.color_theme
        switch color_theme {
        case .single:
            var color: UInt32
            if UserSettings.appearence.openCustomizedColor == true {
                color = UserSettings.appearence.customizedColor
            } else {
                color = UserSettings.appearence.color
            }

            let alpha = UserSettings.appearence.alpha
            let window_color = NSColor(hex: color, alpha: alpha)
            ConfigureWindow(color: window_color)
            AddMainView(color: window_color)
        case .random:
            let color = ExStickyPresetColor.allCases.randomElement()!.rawValue
            let alpha = UserSettings.appearence.alpha
            let window_color = NSColor(hex: color, alpha: alpha)
            ConfigureWindow(color: window_color)
            AddMainView(color: window_color)
        }
    }

    private var isClosing = false
    private var hasSavedHistory = false

    override func close() {
        guard !isClosing else { return }
        isClosing = true
        saveContentToHistory { [weak self] in self?.finishClosing() }
    }

    func saveContentToHistory(completion: @escaping () -> Void) {
        view.flushMarkdown {
            self.appendHistoryIfNeeded()
            completion()
        }
    }

    private func appendHistoryIfNeeded() {
        guard !hasSavedHistory else { return }
        let string = view.textView.string
        guard !string.isEmpty else { return }
        hasSavedHistory = true

        var history = UserData.history
        history.append(ExStickyHistoryItem(string))
        if history.count > C.HISTORY_MAX_COUNT {
            history.removeFirst(history.count - C.HISTORY_MAX_COUNT)
        }
        UserData.history = history
    }

    private func finishClosing() {
        XCLog(.trace)
        ImagePreviewController.shared.closeIfOwned(by: self)
        super.close()
    }

    private func ConfigureWindow(color: NSColor) {
        self.setContentSize(CGSize(
            width: CGFloat(UserSettings.appearence.width),
            height: CGFloat(UserSettings.appearence.height)
        )) // default window size

        self.titlebarAppearsTransparent = true
        self.backgroundColor = NSColor(red: color.redComponent,
                                       green: color.greenComponent,
                                       blue: color.blueComponent,
                                       alpha: color.alphaComponent) // default color

        if UserSettings.behavior.float == true {
            self.level = .floating
        }

        // 显式参与调度中心，避免悬浮窗口采用默认的 transient 行为。
        self.collectionBehavior = [.managed]

        if UserSettings.behavior.appearOnAllDesktop == true {
            self.collectionBehavior.formUnion([
                .canJoinAllSpaces,
                .fullScreenAuxiliary,
            ]) // appear on all desktops
        }

        self.minSize = .init(width: CGFloat(C.TEXT_WINDOW_WIDTH_MIN),
                             height: CGFloat(C.TEXT_WINDOW_HEIGHT_MIN)) // include title bar
    }

    // MARK: - Views

    /// main view
    public var view: TextView!
    private func AddMainView(color: NSColor) {
        view = TextView(color: color)
        self.contentView = view
    }

    public func setColor(_ color: NSColor) {
        self.backgroundColor = color
        self.view.updateSelectionAppearance(noteColor: color, isActive: isKeyWindow)
    }
}
