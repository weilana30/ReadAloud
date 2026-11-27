import Foundation
import CoreGraphics
import ScreenCaptureKit
import Vision

/// Speed-ups for page turns: a cached SCWindow (skips the shareable-content query), tiny fingerprint captures,
/// and a fast OCR pass over just the top band of the page.
extension OCRTextSource {
    private static let lock = NSLock()
    private static var cachedWindow: (id: CGWindowID, win: SCWindow, at: Date)?

    private static func cached() -> (id: CGWindowID, win: SCWindow, at: Date)? { lock.lock(); defer { lock.unlock() }; return cachedWindow }
    private static func setCached(_ v: (id: CGWindowID, win: SCWindow, at: Date)?) { lock.lock(); cachedWindow = v; lock.unlock() }

    private static func window(_ id: CGWindowID) async throws -> SCWindow {
        if let c = cached(), c.id == id, Date().timeIntervalSince(c.at) < 3 { return c.win }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let w = content.windows.first(where: { $0.windowID == id }) else { throw OCRError.windowNotFound("windowID \(id)") }
        setCached((id, w, Date()))
        return w
    }

    /// Full-size capture reusing a recently looked-up SCWindow.
    static func captureFast(windowID: CGWindowID) async throws -> CGImage {
        do { return try await capture(window: try await window(windowID)) }
        catch { setCached(nil); return try await capture(windowID: windowID) }
    }

    /// 32x32 grayscale fingerprint from a tiny (64 px) capture: cheap enough to poll every ~50 ms.
    static func thumbFast(windowID: CGWindowID) async -> [UInt8]? {
        do {
            let w = try await window(windowID)
            let config = SCStreamConfiguration()
            config.width = 64; config.height = 64; config.showsCursor = false
            let img = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: config)
            var px = [UInt8](repeating: 0, count: 1024)
            let ok = px.withUnsafeMutableBytes { buf -> Bool in
                guard let ctx = CGContext(data: buf.baseAddress, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 32,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
                ctx.interpolationQuality = .medium
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: 32, height: 32)); return true
            }
            return ok ? px : nil
        } catch { setCached(nil); return nil }
    }

    /// Accurate OCR of only the top `fraction` of the image. Boxes are mapped back to full-image normalized (top-left) coordinates,
    /// so the usual chrome filters (running header band etc.) apply unchanged. Lines touching the cut are dropped (their text is clipped).
    static func recognizeTop(_ image: CGImage, fraction: CGFloat = 0.25) throws -> [OCRLine] {
        let h = CGFloat(image.height)
        guard let crop = image.cropping(to: CGRect(x: 0, y: 0, width: CGFloat(image.width), height: (h * fraction).rounded())) else { return [] }
        func map(_ b: CGRect) -> CGRect { CGRect(x: b.minX, y: b.minY * fraction, width: b.width, height: b.height * fraction) }
        return try recognize(crop).filter { $0.boundingBox.maxY < 0.985 }.map { l in
            OCRLine(text: l.text, boundingBox: map(l.boundingBox), confidence: l.confidence,
                    words: l.words.map { OCRWord(text: $0.text, box: map($0.box)) })
        }
    }

    /// The first complete sentences of a top-band OCR result (cleaned like a full page); the band's last sentence may continue below, so it is dropped.
    static func earlySentences(_ lines: [OCRLine], max n: Int = 2) -> [String] {
        let paras = clean(lines).map(\.text)
        let sents = paras.flatMap { Speaker.split($0) }
        return Array(sents.dropLast().prefix(n))
    }
}
