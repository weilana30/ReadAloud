import AppKit
import SwiftUI

/// State of the optional "magic cleanup" during pick-start mode: the request, its cache, the result to apply when reading starts, and the UI flags.
final class MagicCleaner: ObservableObject {
    static let shared = MagicCleaner()
    enum State: Equatable { case idle, loading, done }
    @Published var state = State.idle
    @Published var hover = false
    @Published var notice: String?
    @Published var buttonRect = CGRect.zero   // in the pick outline panel's coordinates (top-left origin)
    static let failText = "Couldn't clean up — using standard text"

    private let lock = NSLock()
    private var run: MagicClean.Run?
    private var gen = 0
    private var windowID: CGWindowID = 0
    private var origNorms: [String] = [], keep: [Int]?, armed = false
    private var cache: [String: MagicResult] = [:]
    private var noticeGen = 0

    /// Called when pick-start mode begins: forget any previous request.
    func reset(for t: ReadTarget) {
        cancelRequest(quiet: true)
        lock.lock(); windowID = t.windowID; origNorms = []; keep = nil; armed = false; lock.unlock()
        let r = { self.state = .idle; self.hover = false; self.notice = nil; self.buttonRect = .zero }
        if Thread.isMainThread { r() } else { DispatchQueue.main.async(execute: r) }
    }

    /// Books (Kindle, Apple Books) are never cleaned up.
    static func available(for t: ReadTarget) -> Bool { !Reader.bookIDs.contains(t.bundleID ?? "") }

    var canClick: Bool { state == .idle && buttonRect.width > 0 }

    /// The explicit click: fetch the page's blocks, ask the AI which are the main text.
    func start(_ t: ReadTarget) {
        guard state == .idle else { return }
        gen += 1; let g = gen
        state = .loading; notice = nil
        appLog("magic: request for \(t.appName) '\(t.title ?? "")'")
        let began = Date()
        Task.detached {
            guard let t2 = Reader.currentWindow(t), let c = await Reader.fetchChunk(t2, words: false) else {
                DispatchQueue.main.async { if g == self.gen { self.fail("no text to send: \(Reader.fetchIssue)") } }
                return
            }
            let blocks = MagicClean.blocks(from: c, window: t2.frame)
            let norms = c.paras.map { Reader.norm($0) }
            let key = (t2.title ?? "") + "|" + String(norms.joined(separator: "\n").hashValue)
            DispatchQueue.main.async {
                guard g == self.gen else { return }
                self.lock.lock(); self.origNorms = norms; self.lock.unlock()
                if let r = self.cache[key] { appLog("magic: cache hit, keep=\(r.keep)"); self.succeed(r); return }
                let prompt = MagicClean.prompt(blocks: blocks, pageTitle: t2.title)
                guard prompt.count <= MagicClean.maxPromptChars else { self.fail("page too large (\(prompt.count) chars)"); return }
                appLog("magic: sending \(blocks.count) blocks, \(prompt.count) chars to \(MagicClean.model)")
                let r = MagicClean.Run(); self.run = r
                r.start(prompt: prompt) { res in
                    guard g == self.gen else { return }
                    self.run = nil
                    let ms = Int(Date().timeIntervalSince(began) * 1000)
                    switch res.flatMap({ out in Result { try MagicClean.parse(out, count: blocks.count) }.mapError { ($0 as? MagicError) ?? .badJSON("\($0)") } }) {
                    case .success(let m):
                        appLog("magic: ok in \(ms) ms keep=\(m.keep) title='\(m.title)' notes='\(m.notes)'")
                        self.cache[key] = m; self.succeed(m)
                    case .failure(let e): appLog("magic: failed after \(ms) ms: \(e)"); self.fail("\(e)")
                    }
                }
            }
        }
    }

    private func succeed(_ m: MagicResult) {
        lock.lock(); keep = m.keep; lock.unlock()
        state = .done; hover = false
    }

    private func fail(_ why: String) {
        appLog("magic: fallback to standard text (\(why))")
        run = nil; state = .idle
        noticeGen += 1; let n = noticeGen
        notice = Self.failText
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { if n == self.noticeGen { self.notice = nil } }
    }

    /// Esc while loading: terminate the request. Returns true if there was one.
    @discardableResult func cancelRequest(quiet: Bool = false) -> Bool {
        guard state == .loading || run != nil else { return false }
        gen += 1; run?.cancel(); run = nil
        if Thread.isMainThread { state = .idle } else { DispatchQueue.main.async { self.state = .idle } }
        if !quiet { appLog("magic: request cancelled") }
        return true
    }

    /// Pick-start is ending by a read: arm the result for the window about to be read.
    func armForRead(windowID: CGWindowID) {
        if state == .loading { cancelRequest() }   // a click before the answer arrived: start with the current text
        lock.lock(); armed = (windowID == self.windowID && keep != nil); lock.unlock()
    }
    func clearCache() { cache = [:] }
    func disarm() { lock.lock(); armed = false; lock.unlock() }

    /// Thread-safe. Replaces the first chunk's paragraphs by the kept blocks when a cleanup result is armed for this window.
    func apply(_ c: Chunk, target t: ReadTarget) -> Chunk {
        lock.lock()
        let ok = armed && t.windowID == windowID && c.source != "axbook" && !Reader.bookIDs.contains(t.bundleID ?? ""), norms = origNorms, k = keep ?? []
        if ok { armed = false }
        lock.unlock()
        guard ok else { return c }
        guard let out = MagicClean.apply(c, origNorms: norms, keep: k) else { appLog("magic: page changed since cleanup, using standard text"); return c }
        appLog("magic: reading \(out.paras.count) of \(c.paras.count) blocks (ids \(k))")
        return out
    }

    // MARK: Hover / hit testing (pointer in pick-panel coordinates)

    func updateHover(_ p: CGPoint) {
        let h = canClick && (buttonRect.insetBy(dx: -4, dy: -4).contains(p) || ProcessInfo.processInfo.environment["READALOUD_MAGIC_FORCEHOVER"] != nil)   // env: render-test hook
        if h != hover { hover = h }
    }
    func hits(_ p: CGPoint) -> Bool { canClick && buttonRect.insetBy(dx: -4, dy: -4).contains(p) }
}

// MARK: Views

private struct MagicRectKey: PreferenceKey {
    static var defaultValue = CGRect.zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

/// The sparkles button (or the "Cleaned up" badge / spinner state) that sits at the end of the pick-start chip.
struct MagicChipControl: View {
    @ObservedObject var magic: MagicCleaner
    var body: some View {
        Group {
            switch magic.state {
            case .done:
                HStack(spacing: 4) { Image(systemName: "sparkles"); Text("Cleaned up") }
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.accentColor)
            case .loading:
                Image(systemName: "sparkles").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.accentColor.opacity(0.6))
            case .idle:
                Image(systemName: "sparkles").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.accentColor)
                    .frame(width: 24, height: 20)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.accentColor.opacity(magic.hover ? 0.25 : 0)))
                    .background(GeometryReader { g in Color.clear.preference(key: MagicRectKey.self, value: g.frame(in: .named("pickPanel"))) })
                    .onPreferenceChange(MagicRectKey.self) { r in if magic.buttonRect != r { magic.buttonRect = r } }
            }
        }
    }
}

/// Tooltip bubble shown above the chip after a short hover (the panel is click-through, so `.help` cannot be used).
struct MagicTooltip: View {
    var body: some View {
        Text("Clean up with AI — finds the main text (sends page text to OpenAI)")
            .font(.system(size: 11)).multilineTextAlignment(.center)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: 250)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.2), radius: 5, y: 1)
    }
}

/// Loading card: orbiting dots around a pulsing sparkles symbol, a label and shimmering placeholder lines. Static sparkle + label with Reduce Motion.
struct MagicLoadingCard: View {
    let reduceMotion: Bool
    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                ZStack {
                    if !reduceMotion { MagicOrbit() }
                    if reduceMotion {
                        Image(systemName: "sparkles").font(.system(size: 20, weight: .semibold)).foregroundStyle(Color.accentColor)
                    } else {
                        Image(systemName: "sparkles").font(.system(size: 20, weight: .semibold)).foregroundStyle(Color.accentColor).symbolEffect(.pulse)
                    }
                }.frame(width: 50, height: 50)
                Text("Finding the real text…").font(.system(size: 13, weight: .medium))
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach([1.0, 0.86, 0.94, 0.55], id: \.self) { w in
                    MagicShimmerLine(reduceMotion: reduceMotion).frame(height: 7).frame(maxWidth: .infinity, alignment: .leading)
                        .scaleEffect(x: w, anchor: .leading)
                }
            }.frame(width: 220)
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.25), radius: 10, y: 3)
        .fixedSize()
    }
}

private struct MagicOrbit: View {
    var body: some View {
        TimelineView(.animation) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            ZStack {
                ForEach(0..<3, id: \.self) { i in
                    let a = t * 2.4 + Double(i) * 2 * .pi / 3
                    Circle().fill(Color.accentColor.opacity(0.35 + 0.65 * Double(i + 1) / 3))
                        .frame(width: 5.5 - CGFloat(i) * 0.8, height: 5.5 - CGFloat(i) * 0.8)
                        .offset(x: cos(a) * 21, y: sin(a) * 21)
                }
            }
        }
    }
}

private struct MagicShimmerLine: View {
    let reduceMotion: Bool
    var body: some View {
        GeometryReader { g in
            if reduceMotion {
                Capsule().fill(Color.primary.opacity(0.12))
            } else {
                TimelineView(.animation) { tl in
                    let t = tl.date.timeIntervalSinceReferenceDate
                    let p = CGFloat((t * 0.9).truncatingRemainder(dividingBy: 1.6)) - 0.3   // sweeps from left of the line to right of it
                    Capsule().fill(Color.primary.opacity(0.12))
                        .overlay(
                            LinearGradient(colors: [.clear, Color.accentColor.opacity(0.75), .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: g.size.width * 0.4).offset(x: (p * 1.25 - 0.2) * g.size.width - g.size.width * 0.3)
                                .frame(width: g.size.width, alignment: .leading)
                                .mask(Capsule())
                        )
                        .clipShape(Capsule())
                }
            }
        }
    }
}

/// Small notice shown after a failed cleanup.
struct MagicNoticeView: View {
    let text: String
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(.orange)
            Text(text).font(.system(size: 11, weight: .medium))
        }
        .padding(.horizontal, 11).padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.2), radius: 5, y: 1)
    }
}
