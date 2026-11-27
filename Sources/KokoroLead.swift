#if KOKORO
import Foundation

/// Pre-synthesized audio (main-thread only): pieces of upcoming sentences (lead fragments / remainders / short sentences),
/// keyed by the exact speakable text, so the player can start a new page without waiting for synthesis.
/// Filled speculatively (AX look-ahead, top-band OCR); a hit costs nothing, a miss is just wasted background work.
final class KokoroCache {
    static let shared = KokoroCache()
    private struct Key: Hashable { let text: String; let sid: Int }
    private var store: [Key: (samples: [Float], at: Date)] = [:]
    private var waiting: [Key: [([Float]?) -> Void]] = [:]     // speculative jobs in flight and who wants their result

    func has(_ text: String, sid: Int) -> Bool { prune(); return store[Key(text: text, sid: sid)] != nil || waiting[Key(text: text, sid: sid)] != nil }

    /// Delivers the audio for `text` (cache, a speculative job already running, or a fresh job) to `completion` on the main thread.
    /// Only speculative requests are cached.
    func get(_ text: String, sid: Int, urgent: Bool, speculative: Bool, completion: (([Float]?) -> Void)?) {
        let k = Key(text: text, sid: sid)
        prune()
        if let hit = store[k] {
            if let completion { let s = hit.samples; DispatchQueue.main.async { completion(s) } }
            return
        }
        if waiting[k] != nil { if let completion { waiting[k]!.append(completion) }; return }
        if speculative {
            waiting[k] = completion.map { [$0] } ?? []
            KokoroEngine.shared.synthesize(text: text, sid: sid, urgent: urgent, speculative: true) { [weak self] samples in
                guard let self else { return }
                let cbs = self.waiting.removeValue(forKey: k) ?? []
                if let samples { self.store[k] = (samples, Date()) }
                cbs.forEach { $0(samples) }
            }
        } else {
            KokoroEngine.shared.synthesize(text: text, sid: sid, urgent: urgent, speculative: false) { completion?($0) }
        }
    }

    /// New document / explicit stop: forget everything and abort speculative jobs.
    func reset() {
        KokoroEngine.shared.cancelSpeculative()
        store = [:]; waiting = [:]
    }

    private func prune() {
        let now = Date()
        store = store.filter { now.timeIntervalSince($0.value.at) < 120 }
        if store.count > 12, let oldest = store.min(by: { $0.value.at < $1.value.at }) { store.removeValue(forKey: oldest.key) }
    }
}
#endif
