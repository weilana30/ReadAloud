import Foundation

/// Audio-side helpers for MLXPlayer (24 kHz mono float PCM): leading-silence detection, resampling, and snapping estimated sentence
/// boundaries inside a paragraph's audio to the nearest low-energy gaps.
enum MLXTiming {
    static let sr = 24000, hop = 240          // 10 ms frames

    static func rms(_ x: [Float]) -> [Float] {
        let n = x.count / hop
        var out = [Float](repeating: 0, count: n)
        x.withUnsafeBufferPointer { p in
            for f in 0..<n {
                var s: Float = 0
                for i in f * hop..<(f + 1) * hop { s += p[i] * p[i] }
                out[f] = (s / Float(hop)).squareRoot()
            }
        }
        return out
    }

    /// Samples before the first frame that is clearly speech (rms >= 0.01).
    static func leadingSilence(_ x: [Float]) -> Int {
        let e = rms(x)
        return (e.firstIndex { $0 >= 0.01 } ?? 0) * hop
    }

    /// Linear-interpolation resampler (only used if the helper ever reports a rate other than 24 kHz).
    static func resample(_ x: [Float], from: Int, to: Int) -> [Float] {
        guard from != to, from > 0, x.count > 1 else { return x }
        let n = Int(Double(x.count) * Double(to) / Double(from))
        return (0..<n).map { i in
            let p = Double(i) * Double(from) / Double(to), j = min(x.count - 2, Int(p)), f = Float(p - Double(j))
            return x[j] * (1 - f) + x[j + 1] * f
        }
    }

    /// Sentence start/end offsets (samples) for a finished run. `cum[k]` is the text weight before sentence k (count + 1 entries),
    /// `pauses[k]` the weight of the punctuation pause after sentence k. Boundaries are estimated proportionally (re-anchored after
    /// every refined boundary) and then moved to the best low-energy gap near the estimate: score = gap length - 0.5 x distance.
    static func refine(_ pcm: [Float], cum: [Double], pauses: [Double], secPerUnit: Double) -> (starts: [Int], ends: [Int], speechEnd: Int) {
        let n = cum.count - 1
        var starts = [Int](repeating: 0, count: n), ends = starts
        let e = rms(pcm)
        guard !e.isEmpty else { return (starts, ends, pcm.count) }
        let p90 = e.sorted()[min(e.count - 1, Int(Double(e.count) * 0.9))]
        let thr = max(0.003, 0.08 * p90)
        let speechEnd = min(pcm.count, ((e.lastIndex { $0 >= thr } ?? e.count - 1) + 1) * hop)
        guard n > 0 else { return (starts, ends, speechEnd) }
        ends[n - 1] = speechEnd
        guard n > 1, cum[n] > 0 else { return (starts, ends, speechEnd) }
        // Low-energy runs (>= 80 ms) in sample units.
        var gaps: [(s: Int, e: Int)] = [], from = -1
        for (f, v) in e.enumerated() {
            if v < thr { if from < 0 { from = f } } else { if from >= 0, f - from >= 8 { gaps.append((from * hop, f * hop)) }; from = -1 }
        }
        var a = 0
        let minSent = Int(0.2 * Double(sr))
        for k in 1..<n {
            if cum[k] == cum[k - 1] { starts[k] = a; ends[k - 1] = a; continue }   // sentence without speakable text
            let est = a + Int((cum[k] - cum[k - 1]) / (cum[n] - cum[k - 1]) * Double(max(0, speechEnd - a)))
            let pause = Int(pauses[k - 1] * secPerUnit * Double(sr))
            let center = est - pause / 2, win = max(Int(0.4 * Double(sr)), min(Int(1.5 * Double(sr)), (est - a) * 3 / 10))
            var best: (s: Int, e: Int)?, bestScore = -Double.infinity
            for g in gaps where g.e > a + minSent && g.s < speechEnd {
                let dist = abs((g.s + g.e) / 2 - center)
                guard dist <= win else { continue }
                let score = Double(g.e - g.s) / Double(sr) - 0.5 * Double(dist) / Double(sr)
                if score > bestScore { bestScore = score; best = g }
            }
            if let g = best {
                starts[k] = max(a + 1, g.e - Int(0.02 * Double(sr)))
                ends[k - 1] = min(max(a, g.s), starts[k])
            } else {
                starts[k] = max(a + 1, est)
                ends[k - 1] = max(a, min(starts[k], est - pause))
            }
            a = starts[k]
        }
        return (starts, ends, speechEnd)
    }
}
