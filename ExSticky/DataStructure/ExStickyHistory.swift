import Cocoa

struct ExStickyHistoryItem: Codable {
    var content: String
    var createdTime = Date()

    init(_ text: String) {
        self.content = text
    }
}

func historyMenuTitle(for content: String, maxLength: Int = 60) -> String {
    let imageLabel = String(localized: "[Image]")
    let readable: String
    if let regex = try? NSRegularExpression(pattern: #"!\[([^\]]*)\]\(exsticky-asset://attachments/[a-fA-F0-9]{16,64}\.(?:png|jpe?g|webp|gif)\)"#) {
        let ns = content as NSString
        var replaced = content
        for match in regex.matches(in: content, range: NSRange(location: 0, length: ns.length)).reversed() {
            let alt = match.numberOfRanges > 1 ? ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let label = alt.isEmpty ? imageLabel : "[\(alt)]"
            if let range = Range(match.range, in: replaced) {
                replaced.replaceSubrange(range, with: label)
            }
        }
        readable = replaced
    } else {
        readable = content
    }
    let singleLine = readable
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
        .joined(separator: " ")
    let base = singleLine.isEmpty ? readable.trimmingCharacters(in: .whitespacesAndNewlines) : singleLine
    if base.count <= maxLength {
        return base
    }
    return String(base.prefix(maxLength)) + "…"
}

// pass history in instead of using `UserData.history` directly, which will cause simultaneous access
func SetupHistoryMenuItems(history: [ExStickyHistoryItem]) {
    guard let submenu = NSApp.mainMenu?.item(withTitle: C.MENU_TITLE_HISTORY)?.submenu else { return }
    // remove all history in menu bar, leave aside `Clear All` and `Separator`
    while submenu.items.count >= 3 {
        submenu.removeItem(at: 2)
    }
    if !history.isEmpty {
        submenu.items.first?.isEnabled = true
        let sortedHistory = history.sorted { h1, h2 in
            h1.createdTime > h2.createdTime
        }
        // add all history in `UserData.history`
        for entry in sortedHistory {
            let item = NSMenuItem(
                title: historyMenuTitle(for: entry.content),
                action: #selector(NSApp.CopyToSystemPasteboard(_:)),
                keyEquivalent: ""
            )
            item.representedObject = entry.content
            item.toolTip = String(entry.content.prefix(500))
            submenu.addItem(item)
        }
    } else {
        submenu.item(at: 0)?.isEnabled = false // `Clear All` button
    }
}
