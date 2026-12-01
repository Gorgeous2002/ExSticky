import Cocoa
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import WebKit

/// Stores pasted/dropped note images inside the app's Application Support container
/// and serves them to WKWebView via a dedicated custom URL scheme.
final class ImageAttachmentStore {
    static let shared = ImageAttachmentStore()

    static let scheme = "exsticky-asset"
    static let host = "attachments"
    static let urlPrefix = "\(scheme)://\(host)/"
    private static let maxPixelDimension = 1600
    private static let maxGifBytes = 8 * 1024 * 1024
    private static let maxPngBytes = 1_200_000
    private static let allowedExtensions: [String: String] = [
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "webp": "image/webp",
        "gif": "image/gif",
    ]

    let directory: URL
    private let sessionLock = NSLock()
    private var sessionTouched = Set<String>()

    init(directory: URL? = nil) {
        if let directory = directory {
            self.directory = directory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let folderName = Bundle.main.bundleIdentifier ?? "ExSticky"
            self.directory = appSupport
                .appendingPathComponent(folderName, isDirectory: true)
                .appendingPathComponent("Attachments", isDirectory: true)
        }
    }

    static func isValidFilename(_ filename: String) -> Bool {
        let lower = filename.lowercased()
        let parts = lower.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let stem = parts[0]
        let ext = String(parts[1])
        guard stem.count >= 16, stem.count <= 64,
              stem.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }),
              allowedExtensions[ext] != nil else {
            return false
        }
        return true
    }

    static func mimeType(for filename: String) -> String? {
        guard isValidFilename(filename) else { return nil }
        let ext = (filename as NSString).pathExtension.lowercased()
        return allowedExtensions[ext]
    }

    func assetURL(forFilename filename: String) -> String {
        Self.urlPrefix + filename
    }

    func fileURL(forFilename filename: String) -> URL? {
        guard Self.isValidFilename(filename) else { return nil }
        return directory.appendingPathComponent(filename, isDirectory: false)
    }

    static func filename(fromAssetURL rawURL: String) -> String? {
        guard let url = URL(string: rawURL),
              url.scheme?.lowercased() == Self.scheme,
              url.host?.lowercased() == Self.host else {
            return nil
        }
        let filename = url.lastPathComponent
        guard Self.isValidFilename(filename) else { return nil }
        return filename
    }

    func assetExists(forAssetURL rawURL: String) -> Bool {
        guard let filename = Self.filename(fromAssetURL: rawURL),
              let url = fileURL(forFilename: filename) else {
            return false
        }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func loadAsset(named filename: String) -> (data: Data, mimeType: String)? {
        guard let mime = Self.mimeType(for: filename),
              let url = fileURL(forFilename: filename),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        markSessionTouched(filename)
        return (data, mime)
    }

    func loadAsset(fromAssetURL rawURL: String) -> (data: Data, mimeType: String, filename: String)? {
        guard let filename = Self.filename(fromAssetURL: rawURL),
              let asset = loadAsset(named: filename) else {
            return nil
        }
        return (asset.data, asset.mimeType, filename)
    }

    private func markSessionTouched(_ filename: String) {
        sessionLock.lock()
        sessionTouched.insert(filename.lowercased())
        sessionLock.unlock()
    }

    private func currentSessionTouched() -> Set<String> {
        sessionLock.lock()
        let copy = sessionTouched
        sessionLock.unlock()
        return copy
    }

    func saveImages(fromPasteboard pasteboard: NSPasteboard = .general) -> [String] {
        // 1. Check file URLs first (e.g. Finder Cmd+C or drag-and-drop image files).
        //    Finder also puts the filename as plain text and a tiny icon TIFF on the pasteboard,
        //    so file URLs conforming to UTType.image must take precedence.
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            let imageURLs = urls.filter { isImageFileURL($0) }
            if !imageURLs.isEmpty {
                return imageURLs.compactMap { saveImage(fromFileURL: $0) }
            }
        }

        // 2. If non-empty plain text is present (and not an image file copy), let text paste win
        //    (e.g. Excel/Keynote/rich text often attach both text and a TIFF preview).
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            return []
        }

        // 3. Direct clipboard image data (screenshots, Safari/Chrome/Preview "Copy Image").
        let preferredTypes: [(NSPasteboard.PasteboardType, Bool)] = [
            (.png, true),
            (NSPasteboard.PasteboardType(UTType.gif.identifier), false),
            (NSPasteboard.PasteboardType(UTType.jpeg.identifier), false),
            (NSPasteboard.PasteboardType(UTType.heic.identifier), false),
            (NSPasteboard.PasteboardType(UTType.webP.identifier), false),
            (.tiff, true),
        ]
        for (type, preferPNG) in preferredTypes {
            if let data = pasteboard.data(forType: type),
               let saved = saveImage(data: data, preferPNG: preferPNG) {
                return [saved]
            }
        }

        if let image = NSImage(pasteboard: pasteboard),
           let saved = saveImage(image) {
            return [saved]
        }
        return []
    }

    func pasteboardHasImages(_ pasteboard: NSPasteboard = .general) -> Bool {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           urls.contains(where: { isImageFileURL($0) }) {
            return true
        }
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            return false
        }
        let imageTypes: [NSPasteboard.PasteboardType] = [
            .png,
            .tiff,
            NSPasteboard.PasteboardType(UTType.jpeg.identifier),
            NSPasteboard.PasteboardType(UTType.heic.identifier),
            NSPasteboard.PasteboardType(UTType.gif.identifier),
            NSPasteboard.PasteboardType(UTType.webP.identifier),
        ]
        return pasteboard.availableType(from: imageTypes) != nil
    }

    func saveImage(fromFileURL url: URL) -> String? {
        guard isImageFileURL(url), let data = try? Data(contentsOf: url) else { return nil }
        let ext = url.pathExtension.lowercased()
        return saveImage(data: data, preferPNG: ext == "png")
    }

    func saveImage(_ image: NSImage) -> String? {
        guard let tiff = image.tiffRepresentation else { return nil }
        return saveImage(data: tiff, preferPNG: true)
    }

    func saveImage(data: Data, preferPNG: Bool = true) -> String? {
        guard !data.isEmpty else { return nil }

        // Preserve valid animated GIFs directly if within size budget.
        if isGIF(data), data.count <= Self.maxGifBytes {
            guard let gifSource = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetCount(gifSource) > 0,
                  CGImageSourceCreateImageAtIndex(gifSource, 0, nil) != nil else {
                return nil
            }
            return writeAsset(data: data, ext: "gif")
        }

        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else {
            return nil
        }

        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (properties?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let height = (properties?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let maxDim = max(width, height)

        let cgImage: CGImage
        if maxDim > 0 {
            let targetMax = min(Self.maxPixelDimension, maxDim)
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: targetMax,
            ]
            guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return nil
            }
            cgImage = thumb
        } else {
            guard let fallback = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                return nil
            }
            cgImage = fallback
        }

        let alpha = cgImage.alphaInfo
        let hasAlpha = alpha == .first || alpha == .last || alpha == .premultipliedFirst || alpha == .premultipliedLast || alpha == .alphaOnly

        if preferPNG || hasAlpha, let png = encode(cgImage: cgImage, utType: UTType.png.identifier, quality: nil) {
            if hasAlpha || png.count <= Self.maxPngBytes {
                return writeAsset(data: png, ext: "png")
            }
        }
        if let jpeg = encode(cgImage: cgImage, utType: UTType.jpeg.identifier, quality: 0.86) {
            return writeAsset(data: jpeg, ext: "jpg")
        }
        if let png = encode(cgImage: cgImage, utType: UTType.png.identifier, quality: nil) {
            return writeAsset(data: png, ext: "png")
        }
        return nil
    }

    static func referencedAssetNames(in texts: [String]) -> Set<String> {
        let pattern = #"exsticky-asset://attachments/([a-fA-F0-9]{16,64}\.(?:png|jpe?g|webp|gif))"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var names = Set<String>()
        for text in texts {
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches where match.numberOfRanges > 1 {
                names.insert(ns.substring(with: match.range(at: 1)).lowercased())
            }
        }
        return names
    }

    func pruneUnused(referencedIn texts: [String], gracePeriod: TimeInterval = 24 * 3600) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else {
            return
        }
        let keep = Self.referencedAssetNames(in: texts).union(currentSessionTouched())
        let cutoff = Date().addingTimeInterval(-gracePeriod)
        for url in entries {
            let name = url.lastPathComponent.lowercased()
            guard Self.isValidFilename(name), !keep.contains(name) else { continue }
            if gracePeriod > 0,
               let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
               let modified = values.contentModificationDate,
               modified > cutoff {
                continue
            }
            try? fm.removeItem(at: url)
        }
    }

    private func isImageFileURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        if let values = try? url.resourceValues(forKeys: [.contentTypeKey]),
           let type = values.contentType {
            return type.conforms(to: .image)
        }
        if let type = UTType(filenameExtension: url.pathExtension) {
            return type.conforms(to: .image)
        }
        return false
    }

    private func isGIF(_ data: Data) -> Bool {
        guard data.count >= 6 else { return false }
        let header = String(decoding: data.prefix(6), as: UTF8.self)
        return header == "GIF87a" || header == "GIF89a"
    }

    private func encode(cgImage: CGImage, utType: String, quality: Double?) -> Data? {
        let mutable = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(mutable, utType as CFString, 1, nil) else {
            return nil
        }
        if let quality = quality {
            let options = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
            CGImageDestinationAddImage(destination, cgImage, options)
        } else {
            CGImageDestinationAddImage(destination, cgImage, nil)
        }
        guard CGImageDestinationFinalize(destination) else { return nil }
        return mutable as Data
    }

    private func writeAsset(data: Data, ext: String) -> String? {
        let digest = SHA256.hash(data: data)
        let hashHex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        let filename = "\(hashHex).\(ext)"
        guard let destination = fileURL(forFilename: filename) else { return nil }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: destination.path) {
                try data.write(to: destination, options: .atomic)
            }
            markSessionTouched(filename)
            return assetURL(forFilename: filename)
        } catch {
            return nil
        }
    }
}

final class AssetSchemeHandler: NSObject, WKURLSchemeHandler {
    private let store: ImageAttachmentStore

    init(store: ImageAttachmentStore = .shared) {
        self.store = store
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              url.scheme?.lowercased() == ImageAttachmentStore.scheme,
              url.host?.lowercased() == ImageAttachmentStore.host,
              let asset = store.loadAsset(named: url.lastPathComponent) else {
            urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
            return
        }
        let response = URLResponse(
            url: url,
            mimeType: asset.mimeType,
            expectedContentLength: asset.data.count,
            textEncodingName: nil
        )
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(asset.data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}
