import Foundation
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import Vision

struct OCRWord {
    let text: String
    let box: CGRect           // normalized, top-left origin
}

struct OCRLine {
    let text: String
    let boundingBox: CGRect   // normalized, top-left origin
    let confidence: Float
    var words: [OCRWord] = []
}

struct OCRParagraph {
    let text: String
    let boundingBox: CGRect   // union of line boxes (normalized, top-left origin)
    let lineBoxes: [CGRect]
    var words: [OCRWord] = []
}

enum OCRError: Error, LocalizedError {
    case noPermission, windowNotFound(String), captureFailed(String), imageLoadFailed(String)
    var errorDescription: String? {
        switch self {
        case .noPermission: return "Screen Recording permission not granted"
        case .windowNotFound(let n): return "No on-screen window found for \(n)"
        case .captureFailed(let m): return "Capture failed: \(m)"
        case .imageLoadFailed(let p): return "Could not load image \(p)"
        }
    }
}

enum OCRTextSource {
    // MARK: Capture

    static func capture(windowID: CGWindowID) async throws -> CGImage {
        let content = try await OCRTextSource.timed(4) { try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) }
        guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
            throw OCRError.windowNotFound("windowID \(windowID)")
        }
        return try await capture(window: window)
    }

    /// Runs `op`, giving up after `secs`: ScreenCaptureKit can wait forever on a window that is not being composited (other Space, minimized).
    private final class Once { let l = NSLock(); var done = false; func first() -> Bool { l.lock(); defer { l.unlock() }; if done { return false }; done = true; return true } }
    static func timed<T>(_ secs: Double, _ op: @escaping () async throws -> T) async throws -> T {
        let once = Once()
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
            Task { do { let v = try await op(); if once.first() { c.resume(returning: v) } } catch { if once.first() { c.resume(throwing: error) } } }
            Task { try? await Task.sleep(nanoseconds: UInt64(secs * 1e9)); if once.first() { c.resume(throwing: OCRError.captureFailed("timed out (window not visible?)")) } }
        }
    }

    static func capture(window: SCWindow) async throws -> CGImage {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let scale = max(1, CGFloat(filter.pointPixelScale))   // backing scale factor (2 on Retina)
        config.width = Int(window.frame.width * scale)
        config.height = Int(window.frame.height * scale)
        config.showsCursor = false
        do {
            return try await timed(8) { try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) }
        } catch {
            throw OCRError.captureFailed(error.localizedDescription)
        }
    }

    /// True if the image is fully transparent or (near) pure black, judged on a downscaled sample grid.
    static func isBlank(_ image: CGImage) -> Bool {
        let n = 32
        var buf = [UInt8](repeating: 0, count: n * n * 4)
        let ok: Bool = buf.withUnsafeMutableBytes { p in
            guard let ctx = CGContext(data: p.baseAddress, width: n, height: n, bitsPerComponent: 8,
                                      bytesPerRow: n * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        if !ok { return true }
        var maxChannel: UInt8 = 0
        for i in 0..<(n * n) { maxChannel = max(maxChannel, buf[i*4], buf[i*4+1], buf[i*4+2]) }
        return maxChannel <= 6
    }

    static func readWindow(windowID: CGWindowID) async throws -> [OCRParagraph] {
        let image = try await capture(windowID: windowID)
        return clean(try recognize(image))
    }

    // MARK: Recognition

    static func recognize(_ image: CGImage) throws -> [OCRLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["en-US"]
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        var lines: [OCRLine] = []
        for obs in request.results ?? [] {
            guard let cand = obs.topCandidates(1).first else { continue }
            let b = obs.boundingBox
            let box = CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
            lines.append(OCRLine(text: cand.string.trimmingCharacters(in: .whitespaces), boundingBox: box, confidence: cand.confidence, words: words(of: cand)))
        }
        return lines.filter { !$0.text.isEmpty }
    }

    /// Per-word boxes (whitespace-separated) via VNRecognizedText.boundingBox(for:); Vision's origin is bottom-left, flipped here to top-left.
    private static func words(of cand: VNRecognizedText) -> [OCRWord] {
        let s = cand.string
        var out: [OCRWord] = []
        var i = s.startIndex
        while i < s.endIndex {
            if s[i].isWhitespace { i = s.index(after: i); continue }
            var j = i
            while j < s.endIndex, !s[j].isWhitespace { j = s.index(after: j) }
            if let b = (try? cand.boundingBox(for: i..<j))?.boundingBox {
                out.append(OCRWord(text: String(s[i..<j]), box: CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)))
            }
            i = j
        }
        return out
    }

    // MARK: Cleanup

    private static let chromePatterns = [
        #"Location\s+\d+\s+of\s+\d+"#, #"\d+\s*mins?\s+left\s+in\s+(chapter|book)"#,
        #"^Page\s+\d+(\s+of\s+\d+)?$"#, #"^\d{1,3}\s*%$"#, #"Learning\s+reading\s+speed"#,
        #"^\d{1,4}$"#,
    ]

    private static func isChrome(_ l: OCRLine) -> Bool {
        let t = l.text
        if chromePatterns.contains(where: { t.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }) { return true }
        // Running header/footer: short line in the top/bottom band.
        let inBand = l.boundingBox.midY < 0.06 || l.boundingBox.midY > 0.94
        return inBand && t.count <= 70
    }

    private static func median(_ xs: [CGFloat]) -> CGFloat {
        let s = xs.sorted()
        return s.isEmpty ? 0 : s[s.count / 2]
    }

    static func clean(_ input: [OCRLine]) -> [OCRParagraph] {
        let lines = input.filter { !isChrome($0) }.sorted {
            abs($0.boundingBox.minY - $1.boundingBox.minY) > 0.004 ? $0.boundingBox.minY < $1.boundingBox.minY : $0.boundingBox.minX < $1.boundingBox.minX
        }
        guard !lines.isEmpty else { return [] }

        // Column detection.
        func isFull(_ l: OCRLine) -> Bool {
            let b = l.boundingBox
            return b.width >= 0.55 || (b.minX < 0.45 && b.maxX > 0.55)
        }
        let narrow = lines.filter { !isFull($0) }
        let leftN = narrow.filter { $0.boundingBox.minX < 0.45 }
        let rightN = narrow.filter { $0.boundingBox.minX >= 0.45 }
        let twoCol = lines.count >= 6 && Double(narrow.count) >= 0.6 * Double(lines.count)
            && Double(leftN.count) >= 0.2 * Double(narrow.count) && Double(rightN.count) >= 0.2 * Double(narrow.count)
            && median(leftN.map { $0.boundingBox.maxX }) < median(rightN.map { $0.boundingBox.minX })

        // Ordered lines tagged with a group id; paragraphs never span groups.
        var ordered: [(OCRLine, Int)] = []
        if twoCol {
            var group = 0, buf: [OCRLine] = []
            func flush() {
                guard !buf.isEmpty else { return }
                for side in [buf.filter { $0.boundingBox.minX < 0.45 }, buf.filter { $0.boundingBox.minX >= 0.45 }] where !side.isEmpty {
                    group += 1
                    side.forEach { ordered.append(($0, group)) }
                }
                buf = []
            }
            var prevFull = false
            for l in lines {
                if isFull(l) {
                    flush()
                    if !prevFull { group += 1 }
                    ordered.append((l, group)); prevFull = true
                } else { buf.append(l); prevFull = false }
            }
            flush()
        } else {
            ordered = lines.map { ($0, 0) }
        }

        // Typical pitch (top-to-top) and left edge per group.
        var pitches: [CGFloat] = []
        for i in 1..<max(1, ordered.count) where ordered[i].1 == ordered[i-1].1 {
            let p = ordered[i].0.boundingBox.midY - ordered[i-1].0.boundingBox.midY
            if p > 0 { pitches.append(p) }
        }
        let pitch = median(pitches)
        var leftEdge: [Int: CGFloat] = [:], rightEdge: [Int: CGFloat] = [:]
        for g in Set(ordered.map { $0.1 }) {
            let boxes = ordered.filter { $0.1 == g }.map { $0.0.boundingBox }
            leftEdge[g] = median(boxes.map { $0.minX })
            rightEdge[g] = boxes.map { $0.maxX }.sorted()[Int(Double(boxes.count - 1) * 0.85)]
        }

        var paras: [[OCRLine]] = []
        for (i, (l, g)) in ordered.enumerated() {
            var newPara = i == 0
            if i > 0 {
                let prev = ordered[i-1].0, b = l.boundingBox, pb = prev.boundingBox
                let bigGap = pitch > 0 ? (b.midY - pb.midY) > 1.3 * pitch : false
                // short previous line followed by a capitalized line = paragraph end
                let shortPrev = pb.maxX < (rightEdge[g] ?? 1) - 0.12 && l.text.first?.isUppercase == true
                let heightChange = max(b.height, pb.height) / max(0.0001, min(b.height, pb.height)) > 1.8
                let indented = b.minX - (leftEdge[g] ?? b.minX) > 0.012 && (pb.minX - (leftEdge[g] ?? pb.minX)) <= 0.012
                newPara = ordered[i-1].1 != g || bigGap || shortPrev || heightChange || indented
            }
            if newPara { paras.append([l]) } else { paras[paras.count - 1].append(l) }
        }

        return paras.map { ls in
            var text = ""
            for l in ls {
                if text.isEmpty { text = l.text; continue }
                if text.hasSuffix("-"), text.dropLast().last?.isLetter == true, l.text.first?.isLowercase == true {
                    text.removeLast(); text += l.text
                } else { text += " " + l.text }
            }
            let boxes = ls.map { $0.boundingBox }
            return OCRParagraph(text: text, boundingBox: boxes.dropFirst().reduce(boxes[0]) { $0.union($1) }, lineBoxes: boxes, words: ls.flatMap { $0.words })
        }
    }

    static func text(of paragraphs: [OCRParagraph]) -> String {
        paragraphs.map { $0.text }.joined(separator: "\n\n")
    }

    // MARK: Debug entry

    /// Handles `--dump-ocr "<app>"` and `--dump-ocr-image <path>`; exits the process if one is present.
    static func runDebugIfRequested() -> Bool {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--dump-ocr-image"), i + 1 < args.count {
            let path = args[i + 1]
            guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                FileHandle.standardError.write(Data("\(OCRError.imageLoadFailed(path).localizedDescription)\n".utf8)); exit(1)
            }
            do { print(text(of: clean(try recognize(img)))); exit(0) }
            catch { FileHandle.standardError.write(Data("OCR failed: \(error)\n".utf8)); exit(1) }
        }
        if let i = args.firstIndex(of: "--dump-ocr"), i + 1 < args.count {
            let name = args[i + 1]
            guard CGPreflightScreenCaptureAccess() else {
                print("ERROR: Screen Recording permission not granted (System Settings > Privacy & Security > Screen Recording)")
                exit(3)
            }
            let sem = DispatchSemaphore(value: 0)   // main thread parks; the Task calls exit()
            Task.detached {
                do {
                    let content = try await OCRTextSource.timed(4) { try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) }
                    let match = content.windows.filter {
                        $0.isOnScreen && $0.windowLayer == 0 &&
                        ($0.owningApplication?.applicationName.localizedCaseInsensitiveContains(name) ?? false)
                    }.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
                    guard let w = match else { print("ERROR: \(OCRError.windowNotFound(name).localizedDescription)"); exit(4) }
                    let img = try await capture(window: w)
                    if isBlank(img) { print("CAPTURE_BLACK"); exit(2) }
                    else { print(text(of: clean(try recognize(img)))) }
                } catch {
                    print("ERROR: \(error.localizedDescription)"); exit(3)
                }
                exit(0)
            }
            sem.wait()
        }
        return false
    }
}
