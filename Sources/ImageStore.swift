// ImageStore — photos and screenshots inside notes.
//
// Images are saved next to the notes, encrypted with the same key (AES-GCM), one file per image:
// ~/Library/Application Support/Rebord/images/<id>.sealed. A note only holds a link to it
// (rebord-img://<id>), which the pages load through ImageSchemeHandler. Big images are scaled down to
// 2400 px on their longest side; screenshots stay PNG (sharp text), photos become JPEG.

import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import WebKit

enum ImageStore {
    static var dir: URL {
        let d = Vault.dir.appendingPathComponent("images", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static func file(_ id: String) -> URL { dir.appendingPathComponent("\(id).sealed") }
    static let maxSide = 2400

    struct Saved { let id: String; let width: Int; let height: Int }

    /// Normalises (scale down, PNG or JPEG), encrypts and writes an image. nil if the data isn't an image.
    static func save(_ data: Data) -> Saved? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(src) as String?,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              var w = props[kCGImagePropertyPixelWidth] as? Int, var h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let keepPNG = type == UTType.png.identifier || type == UTType.tiff.identifier || type == UTType.gif.identifier
        var out = data
        let needsScale = max(w, h) > maxSide
        if needsScale || !(type == UTType.png.identifier || type == UTType.jpeg.identifier) {
            let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                         kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceThumbnailMaxPixelSize: min(maxSide, max(w, h))]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
            w = cg.width; h = cg.height
            let m = NSMutableData()
            let utt = (keepPNG ? UTType.png : UTType.jpeg).identifier as CFString
            guard let dst = CGImageDestinationCreateWithData(m, utt, 1, nil) else { return nil }
            CGImageDestinationAddImage(dst, cg, (keepPNG ? [:] : [kCGImageDestinationLossyCompressionQuality: 0.85]) as CFDictionary)
            guard CGImageDestinationFinalize(dst) else { return nil }
            out = m as Data
        } else if let o = props[kCGImagePropertyOrientation] as? Int, o >= 5 {
            swap(&w, &h)   // rotated photo: report the size it's shown at
        }
        let id = UUID().uuidString.lowercased()
        guard let sealed = try? AES.GCM.seal(out, using: Vault.key()).combined,
              (try? sealed.write(to: file(id), options: .atomic)) != nil else { return nil }
        return Saved(id: id, width: w, height: h)
    }

    static func load(_ id: String) -> Data? {
        guard id.allSatisfy({ $0.isHexDigit || $0 == "-" }),
              let c = try? Data(contentsOf: file(id)),
              let box = try? AES.GCM.SealedBox(combined: c) else { return nil }
        return try? AES.GCM.open(box, using: Vault.key())
    }

    static func mime(of data: Data) -> String {
        data.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : data.starts(with: [0x47, 0x49, 0x46]) ? "image/gif" : "image/jpeg"
    }

    /// Images on the clipboard: a screenshot (⌃⇧⌘4), a copied image, or image files copied in Finder.
    static func fromPasteboard(_ pb: NSPasteboard = .general) -> [Data] {
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            let imgs = urls.compactMap { u -> Data? in
                guard let t = UTType(filenameExtension: u.pathExtension), t.conforms(to: .image) else { return nil }
                return try? Data(contentsOf: u)
            }
            if !imgs.isEmpty { return imgs }
        }
        for t in [NSPasteboard.PasteboardType.png, NSPasteboard.PasteboardType(UTType.jpeg.identifier), .tiff] {
            if let d = pb.data(forType: t) { return [d] }
        }
        if let img = NSImage(pasteboard: pb), let d = img.tiffRepresentation { return [d] }
        return []
    }

    /// Removes images no note links to any more (kept a day, in case a note is still being saved).
    static func collectGarbage(referencedIn state: String) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let dayAgo = Date().addingTimeInterval(-86400)
        for f in files where f.pathExtension == "sealed" {
            let id = f.deletingPathExtension().lastPathComponent
            let date = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            if !state.contains(id) && date < dayAgo { try? FileManager.default.removeItem(at: f) }
        }
    }
}

/// Serves rebord-img://<id> to the pages, decrypted in memory.
final class ImageSchemeHandler: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, let id = url.host, let data = ImageStore.load(id) else {
            task.didFailWithError(NSError(domain: "Rebord", code: 404)); return
        }
        let r = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                headerFields: ["Content-Type": ImageStore.mime(of: data), "Content-Length": "\(data.count)", "Cache-Control": "max-age=31536000"])!
        task.didReceive(r); task.didReceive(data); task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

/// The page asks for images and gets their ids back (a promise): paste, pick, or dropped files.
final class ImageReplyHandler: NSObject, WKScriptMessageHandlerWithReply {
    var beforePicker: () -> Void = {}
    var afterPicker: () -> Void = {}

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
        let body = m.body as? [String: Any] ?? [:]
        func reply(_ datas: [Data]) {
            DispatchQueue.global(qos: .userInitiated).async {
                let saved = datas.compactMap(ImageStore.save).map { ["id": $0.id, "w": $0.width, "h": $0.height] as [String: Any] }
                DispatchQueue.main.async { replyHandler(saved, nil) }
            }
        }
        switch body["action"] as? String {
        case "paste":
            reply(ImageStore.fromPasteboard())
        case "data":
            let list = (body["items"] as? [String] ?? []).compactMap { s -> Data? in
                guard let comma = s.firstIndex(of: ",") else { return nil }
                return Data(base64Encoded: String(s[s.index(after: comma)...]))
            }
            reply(list)
        case "pick":
            beforePicker()
            let p = NSOpenPanel()
            p.allowsMultipleSelection = true
            p.canChooseDirectories = false
            p.allowedContentTypes = [.image]
            p.message = L("Choose photos to add to the note")
            p.prompt = L("Add")
            let ok = p.runModal() == .OK
            afterPicker()
            reply(ok ? p.urls.compactMap { try? Data(contentsOf: $0) } : [])
        case "open":
            // double-click: open a decrypted copy in Preview (the copy is removed when the app quits)
            guard let id = body["id"] as? String, let d = ImageStore.load(id) else { replyHandler(nil, nil); return }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("Rebord-\(id.prefix(8)).\(ImageStore.mime(of: d) == "image/png" ? "png" : "jpg")")
            try? d.write(to: tmp)
            NSWorkspace.shared.open(tmp)
            replyHandler(nil, nil)
        default:
            replyHandler(nil, "unknown action")
        }
    }
}
