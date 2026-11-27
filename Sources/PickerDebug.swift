import AppKit
import SwiftUI

extension WindowPicker {
    // MARK: Debug hooks

    /// Handles `--list-windows` and `--render-picker <path.png>`; never returns when a flag is present.
    static func runDebugIfRequested() -> Bool {
        let args = CommandLine.arguments
        let list = args.contains("--list-windows")
        guard list || args.contains("--render-picker") else { return false }
        _ = NSApplication.shared
        var outPath = ""
        if let i = args.firstIndex(of: "--render-picker"), i + 1 < args.count { outPath = args[i + 1] }
        let out = outPath
        Task {
            let items = await loadItems()
            if list {
                for it in items {
                    let p = it.picked
                    print("\(p.windowID)\t\(p.appName)\t\(p.title ?? "-")\t\(NSStringFromRect(p.frame))")
                }
                exit(0)
            }
            var got: [CGWindowID: CGImage] = [:]
            await withTaskGroup(of: (CGWindowID, CGImage?).self) { g in
                for it in items.prefix(6) { if let sc = it.sc { g.addTask { (it.id, await captureThumb(sc)) } } }
                for await (id, img) in g { got[id] = img }
            }
            let thumbs = got
            await MainActor.run {
                let model = PickerModel(); model.items = items; model.thumbs = thumbs
                let n = min(items.count, 6)
                let h = panelHeight(items: n)
                let r = ImageRenderer(content: PickerView(model: model, solidBackdrop: true, maxItems: 6).frame(width: gridWidth, height: h))
                r.scale = 2
                guard let cg = r.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]),
                      (try? png.write(to: URL(fileURLWithPath: out))) != nil else {
                    FileHandle.standardError.write(Data("render failed\n".utf8)); exit(1)
                }
                print("wrote \(out)")
                exit(0)
            }
        }
        RunLoop.main.run()
        return true
    }
}
