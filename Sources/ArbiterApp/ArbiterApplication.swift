import AppKit
import UniformTypeIdentifiers

extension Notification.Name {
    /// Posted with userInfo["urls"]: [URL] when photos arrive via Continuity
    /// Camera (or any image service).
    static let arbiterDidReceivePhotos = Notification.Name("arbiterDidReceivePhotos")
}

/// NSApplication subclass (wired via NSPrincipalClass in Info.plist) that sits
/// at the end of the responder chain and accepts images from system services —
/// which is what makes Continuity Camera's "Import from iPhone or iPad" light
/// up in the Edit menu and context menus.
@objc(ArbiterApplication)
final class ArbiterApplication: NSApplication, NSServicesMenuRequestor {
    override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?,
                                 returnType: NSPasteboard.PasteboardType?) -> Any? {
        if let returnType, NSImage.imageTypes.contains(returnType.rawValue) {
            return self
        }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    func readSelection(from pboard: NSPasteboard) -> Bool {
        guard let images = pboard.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
              !images.isEmpty else { return false }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("arbiter-continuity-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        var urls: [URL] = []
        for (offset, image) in images.enumerated() {
            guard let tiff = image.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff),
                  let png = bitmap.representation(using: .png, properties: [:]) else { continue }
            let url = directory.appendingPathComponent("photo-\(offset + 1).png")
            if (try? png.write(to: url)) != nil {
                urls.append(url)
            }
        }
        guard !urls.isEmpty else { return false }
        NotificationCenter.default.post(name: .arbiterDidReceivePhotos, object: nil, userInfo: ["urls": urls])
        return true
    }
}
