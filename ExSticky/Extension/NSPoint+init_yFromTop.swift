import AppKit
import Foundation

extension NSPoint {
    init(x: CGFloat, yFromTop: CGFloat, windowHeight: CGFloat) {
        let screenHeight = (NSScreen.main ?? NSScreen.screens.first)?.frame.height ?? 900
        self.init(x: x, y: screenHeight - yFromTop - windowHeight)
    }
}
