import AppKit
import ScreenCaptureKit

/// Helpers for the "read trail": a soft veil in the page's background colour over already-read words so they look faded.
enum ReadTrail {
    /// Dominant colour of a window's content (mode of 4-bit-quantised pixels over a coarse grid, title bar skipped).
    /// Runs synchronously; call off the main thread. nil if the capture fails.
    static func pageBackground(windowID: CGWindowID) async -> NSColor? {
        guard windowID != 0 else { return nil }
        let img: CGImage
        do {
            let win = try await OCRTextSource.window(windowID)
            let cfg = SCStreamConfiguration()
            cfg.width = 128; cfg.height = 128; cfg.showsCursor = false
            img = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: win), configuration: cfg)
        } catch {
            appLog("hl bg sample error: \(error)")
            guard let fb = legacyWindowImage(windowID) else { return nil }
            return dominant(fb)
        }
        return dominant(img)
    }

    /// Fallback when ScreenCaptureKit is slow or unavailable: the older CoreGraphics window capture, looked up dynamically.
    private static func legacyWindowImage(_ id: CGWindowID) -> CGImage? {
        typealias Fn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        let f = unsafeBitCast(sym, to: Fn.self)
        // .optionIncludingWindow = 1<<3, .boundsIgnoreFraming = 1<<0, .nominalResolution = 1<<4
        return f(.null, 1 << 3, id, (1 << 0) | (1 << 4))?.takeRetainedValue()
    }

    private static func dominant(_ img: CGImage) -> NSColor? {
        let w = 128, h = 128
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = buf.withUnsafeMutableBytes { p in
            guard let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        var count = [Int: Int](), sum = [Int: (Int, Int, Int)]()
        let skipTop = img.height > 300 ? Int(Double(h) * 0.08) : 0   // the bitmap is top-row-first; skip the title bar
        for y in skipTop..<h {
            for x in 0..<w {
                let o = (y * w + x) * 4
                let r = Int(buf[o]), g = Int(buf[o + 1]), b = Int(buf[o + 2])
                let k = (r >> 4) << 8 | (g >> 4) << 4 | (b >> 4)
                count[k, default: 0] += 1
                let s = sum[k] ?? (0, 0, 0); sum[k] = (s.0 + r, s.1 + g, s.2 + b)
            }
        }
        guard let best = count.max(by: { $0.value < $1.value }), let s = sum[best.key] else { return nil }
        let n = Double(best.value) * 255
        return NSColor(srgbRed: Double(s.0) / n, green: Double(s.1) / n, blue: Double(s.2) / n, alpha: 1)
    }

    /// Merges word boxes into one rect per contiguous run on a line (no seams between words).
    static func mergeRuns(_ rects: [CGRect]) -> [CGRect] {
        let rs = rects.filter { $0.width > 0 && $0.height > 0 }.sorted { $0.minY < $1.minY }
        var lines: [[CGRect]] = []
        for r in rs {
            if let i = lines.firstIndex(where: { l in let m = l[0]; return abs(m.midY - r.midY) < min(m.height, r.height) * 0.5 }) { lines[i].append(r) }
            else { lines.append([r]) }
        }
        var out: [CGRect] = []
        for l in lines {
            var cur: CGRect?
            for r in l.sorted(by: { $0.minX < $1.minX }) {
                if let c = cur, r.minX - c.maxX < max(c.height, r.height) * 0.9 {
                    let top = min(c.minY, r.minY), bot = max(c.maxY, r.maxY)
                    cur = CGRect(x: c.minX, y: top, width: max(c.maxX, r.maxX) - c.minX, height: bot - top)
                } else { if let c = cur { out.append(c) }; cur = r }
            }
            if let c = cur { out.append(c) }
        }
        return out.sorted { ($0.minY, $0.minX) < ($1.minY, $1.minX) }
    }
}
