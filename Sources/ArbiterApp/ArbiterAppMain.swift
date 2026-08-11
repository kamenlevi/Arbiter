import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct ArbiterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 1000, minHeight: 640)
        }
        .defaultSize(width: 1200, height: 760)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Attach Rulebook PDF…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [UTType.pdf]
                    panel.allowsMultipleSelection = false
                    if panel.runModal() == .OK, let url = panel.url {
                        model.attachPDF(at: url)
                    }
                }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(model.selectedSession == nil)

                Button("Attach Photos of Rules…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [UTType.image]
                    panel.allowsMultipleSelection = true
                    panel.message = "Pick photos of rulebook pages, in page order."
                    if panel.runModal() == .OK {
                        model.attachPhotos(at: panel.urls)
                    }
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                .disabled(model.selectedSession == nil)

                Button("Find Rulebook Online") {
                    model.fetchRulebookForSelectedSession()
                }
                .disabled(model.selectedSession == nil || model.isFetchingRulebook)
            }
        }
    }
}

/// Supports `--capture <path>[,<seconds>]`: renders the window to a PNG and
/// exits, without activating the app (screencapture needs permissions this
/// machine doesn't grant to CLI tools — same trick as OjoX).
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = CommandLine.arguments
        guard let flagIndex = arguments.firstIndex(of: "--capture"), arguments.count > flagIndex + 1 else { return }
        let spec = arguments[flagIndex + 1].split(separator: ",")
        let path = String(spec[0])
        let delay = spec.count > 1 ? Double(spec[1]) ?? 3 : 3

        NSApp.setActivationPolicy(.accessory) // don't steal focus for a screenshot
        // Offscreen capture can't render vibrancy materials (they come out
        // black); force a plain appearance so the layout is legible.
        NSApp.appearance = NSAppearance(named: .aqua)

        // Note: this only captures AppKit-backed content (PDF pane, text
        // fields); SwiftUI layers composite black offscreen. Good enough as a
        // smoke check that the window exists and the PDF pane renders.
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            defer { NSApp.terminate(nil) }
            guard let window = NSApp.windows.first(where: { $0.contentView != nil }),
                  let view = window.contentView,
                  let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            if let data = bitmap.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
    }
}
