import Cocoa

extension NSTextView {
    private func currentLineBounds() -> (nsString: NSString, cursor: Int, start: Int, contentsEnd: Int, end: Int)? {
        guard let selection = self.selectedRanges.first?.rangeValue else { return nil }
        let nsString = self.string as NSString
        let cursor = min(selection.location, nsString.length)
        var start = 0
        var end = 0
        var contentsEnd = 0
        nsString.getLineStart(&start, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: cursor, length: 0))
        return (nsString, cursor, start, contentsEnd, end)
    }

    func moveLineUp() {
        guard let line = currentLineBounds(), line.start > 0 else { return }
        var prevStart = 0
        var prevEnd = 0
        var prevContentsEnd = 0
        line.nsString.getLineStart(&prevStart, end: &prevEnd, contentsEnd: &prevContentsEnd,
                                   for: NSRange(location: line.start - 1, length: 0))

        let prevContent = line.nsString.substring(with: NSRange(location: prevStart, length: prevContentsEnd - prevStart))
        let lineBreak = line.nsString.substring(with: NSRange(location: prevContentsEnd, length: prevEnd - prevContentsEnd))
        let currContent = line.nsString.substring(with: NSRange(location: line.start, length: line.contentsEnd - line.start))

        self.insertText(currContent + lineBreak + prevContent,
                        replacementRange: NSRange(location: prevStart, length: line.contentsEnd - prevStart))
        let offset = line.cursor - line.start
        self.setSelectedRange(NSRange(location: prevStart + offset, length: 0))
    }

    func moveLineDown() {
        guard let line = currentLineBounds(), line.end > line.contentsEnd else { return }
        var nextStart = 0
        var nextEnd = 0
        var nextContentsEnd = 0
        line.nsString.getLineStart(&nextStart, end: &nextEnd, contentsEnd: &nextContentsEnd,
                                   for: NSRange(location: line.end, length: 0))

        let currContent = line.nsString.substring(with: NSRange(location: line.start, length: line.contentsEnd - line.start))
        let lineBreak = line.nsString.substring(with: NSRange(location: line.contentsEnd, length: line.end - line.contentsEnd))
        let nextContent = line.nsString.substring(with: NSRange(location: nextStart, length: nextContentsEnd - nextStart))

        self.insertText(nextContent + lineBreak + currContent,
                        replacementRange: NSRange(location: line.start, length: nextContentsEnd - line.start))
        let offset = line.cursor - line.start
        self.setSelectedRange(NSRange(
            location: line.start + (nextContentsEnd - nextStart) + (line.end - line.contentsEnd) + offset,
            length: 0
        ))
    }

    func indentLine() {
        guard let line = currentLineBounds() else { return }
        // insert 4 spaces at start of line
        self.insertText("    ", replacementRange: NSRange(location: line.start, length: 0))
    }

    func outdentLine() {
        guard let line = currentLineBounds() else { return }
        let lineContent = line.nsString.substring(with: NSRange(location: line.start, length: line.contentsEnd - line.start))
        if lineContent.hasPrefix("    ") {
            self.insertText("", replacementRange: NSRange(location: line.start, length: 4))
        }
    }

    func toggleUnorderedList() {
        guard let line = currentLineBounds() else { return }
        let lineContent = line.nsString.substring(with: NSRange(location: line.start, length: line.contentsEnd - line.start))
        if lineContent.hasPrefix("- ") || lineContent.hasPrefix("* ") {
            // delete unordered list
            self.insertText("", replacementRange: NSRange(location: line.start, length: 2))
        } else {
            // add unordered list
            self.insertText("- ", replacementRange: NSRange(location: line.start, length: 0))
        }
    }
}
