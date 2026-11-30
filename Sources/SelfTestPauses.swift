import AppKit

#if KOKORO
/// `--selftest-pauses`: synthesizes the join cases with Kokoro and logs the silence at each join (old separate sentences vs merged).
enum SelfTestPauses {
    /// Leading, trailing and longest internal silence (ms) of 24 kHz samples.
    static func silences(_ s: [Float]) -> (lead: Double, trail: Double, longest: Double) {
        let thr: Float = 0.01, sr = 24000.0
        var lead = 0, run = 0, longest = 0
        while lead < s.count, abs(s[lead]) < thr { lead += 1 }
        for i in lead..<max(lead, s.count) {
            if abs(s[i]) < thr { run += 1 } else { longest = max(longest, run); run = 0 }
        }
        var trail = 0, k = s.count - 1
        while k >= 0, abs(s[k]) < thr { trail += 1; k -= 1 }
        return (Double(lead) / sr * 1000, Double(trail) / sr * 1000, Double(longest) / sr * 1000)
    }

    static func run() {
        DispatchQueue.global().async {
            let sid = 3
            func synth(_ t: String) -> [Float] {
                let sem = DispatchSemaphore(value: 0)
                var r: [Float] = []
                KokoroEngine.shared.synthesize(text: t, sid: sid) { r = $0 ?? []; sem.signal() }
                sem.wait()
                return r
            }
            let joins: [(String, [String])] = [
                ("\"Because someone is always out there,\" he said, \"and they're counting on me.\"", ["\"Because someone is always out there,\"", "he said, \"and they're counting on me.\""]),
                ("\"Is it a question?\" I say.", ["\"Is it a question?\"", "I say."]),
                ("\"Wait!\" she shouted.", ["\"Wait!\"", "she shouted."])]
            for (merged, parts) in joins {
                let a = parts.map(synth)
                let m = synth(Speaker.speakable(merged))
                let gap = silences(a[0]).trail + silences(a[1]).lead
                appLog(String(format: "pauses: \"%@\" old-separate-join=%.0f ms; new-merged longest-internal=%.0f ms", String(merged.prefix(30)), gap, silences(m).longest))
            }
            for t in ["He waited... and then left.", "He waited \u{2026} and then left."] {
                let r = synth(t), n = synth(Speaker.speakable(t))
                appLog(String(format: "pauses: ellipsis \"%@\" raw-longest=%.0f ms speakable-longest=%.0f ms", t, silences(r).longest, silences(n).longest))
            }
            DispatchQueue.main.async { exit(0) }
        }
    }
}
#endif
