import Cocoa

extension NSApplication {
    @objc
    func CopyToSystemPasteboard(_ sender: NSMenuItem) {
        let content = (sender.representedObject as? String) ?? sender.title

        let pasteboard = NSPasteboard.general
        pasteboard.declareTypes([NSPasteboard.PasteboardType.string], owner: nil)
        pasteboard.setString(content, forType: NSPasteboard.PasteboardType.string)
    }
}
