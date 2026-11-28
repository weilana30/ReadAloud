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

    /// Word start fractions (of `pcm.count`) for one sentence's audio. Starts from character-count weights, then re-anchors at the
    /// pauses after punctuation (commas, dashes, ...) by snapping each to the best low-energy gap near its estimate, so errors in
    /// the weights cannot accumulate over a long sentence. Returns nil when there is nothing to improve (few words, no gaps).
    static func refineWords(_ pcm: [Float], sentence: String) -> [(range: NSRange, from: Double)]? {
        let toks = WordMapper.tokenize(sentence).filter { !$0.norm.isEmpty }
        guard toks.count >= 4, pcm.count > sr / 2 else { return nil }
        let e = rms(pcm)
        guard e.count > 20 else { return nil }
        let p90 = e.sorted()[min(e.count - 1, Int(Double(e.count) * 0.9))]
        let thr = max(0.003, 0.08 * p90)
        guard let f0 = e.firstIndex(where: { $0 >= thr }), let f1 = e.lastIndex(where: { $0 >= thr }), f1 - f0 > 30 else { return nil }
        var gaps: [(s: Int, e: Int)] = [], from = -1
        for f in f0...f1 {
            if e[f] < thr { if from < 0 { from = f } } else { if from >= 0, f - from >= 6 { gaps.append((from, f)) }; from = -1 }
        }
        guard !gaps.isEmpty else { return nil }
        func pause(_ t: String) -> Double {
            switch t.last {
            case ",": return 2.5
            case ";", ":": return 3.5
            case "\u{2014}", "\u{2013}": return 2
            default: return 0
            }
        }
        let wt = toks.map { Double($0.norm.count) }, ps = toks.map { pause($0.text) }
        let n = toks.count
        var cum = [0.0]                      // weight before word i (with the pauses of earlier words)
        for i in 0..<n { cum.append(cum[i] + wt[i] + ps[i]) }
        let total = cum[n] - ps[n - 1], span = Double(f1 - f0 + 1)
        // Anchors: word index after a pause, the frame where it starts, and the frame where the preceding speech ends.
        var anchors: [(w: Int, start: Double, speechEnd: Double)] = [(0, Double(f0), 0)]
        var lastGap = -1
        for i in 0..<(n - 1) where ps[i] > 0 {
            let est = Double(f0) + (cum[i + 1] - ps[i] / 2) / total * span
            let win = max(35.0, span * 0.12)
            var best = -1, bestScore = -Double.infinity
            for (gi, g) in gaps.enumerated() where gi > lastGap {
                let mid = Double(g.s + g.e) / 2, d = abs(mid - est)
                guard d <= win else { continue }
                let sc = Double(g.e - g.s) - 0.5 * d
                if sc > bestScore { bestScore = sc; best = gi }
            }
            guard best >= 0, Double(gaps[best].e) > anchors.last!.start + 3 else { continue }
            lastGap = best
            anchors.append((i + 1, Double(gaps[best].e), Double(gaps[best].s)))
        }
        guard anchors.count > 1 else { return nil }
        var starts = [Double](repeating: 0, count: n)
        for (k, a) in anchors.enumerated() {
            let last = k + 1 >= anchors.count
            let endW = last ? n : anchors[k + 1].w
            let endF = last ? Double(f1 + 1) : anchors[k + 1].speechEnd
            func w(_ i: Int) -> Double { wt[i] + (i == endW - 1 && !last ? 0 : ps[i]) }   // the anchored pause lives in the gap
            let segTot = (a.w..<endW).reduce(0.0) { $0 + w($1) }
            var acc = 0.0
            for i in a.w..<endW {
                starts[i] = segTot > 0 ? a.start + acc / segTot * max(0, endF - a.start) : a.start
                acc += w(i)
            }
        }
        let len = Double(e.count)
        return (0..<n).map { (toks[$0].range, min(1, max(0, starts[$0] / len))) }
    }
}
