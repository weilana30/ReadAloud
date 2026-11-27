import Foundation

/// Per-page-turn timeline (instrumentation): marks are ms after the turn request (t0 = last word starts being spoken).
/// One summary line `TL#n ...` is logged when the first audio of the new page actually starts.
enum TL {
    private static let lock = NSLock()
    private static var t0 = Date.distantPast
    private static var marks: [(name: String, at: Date)] = []
    private static var notes: [String] = []
    private static var active = false
    private static var firstIdx = -1
    private static var turnNo = 0
    private static var frozen = false
    private static var speechEnd: Date?        // when the previous speech (before the new page) ends / ended

    static func begin(_ why: String) {
        lock.lock(); defer { lock.unlock() }
        turnNo += 1; frozen = false; t0 = Date(); marks = []; notes = []; active = true; firstIdx = -1
    }

    static func mark(_ name: String, at: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        guard active, !marks.contains(where: { $0.name == name }) else { return }
        marks.append((name, at))
    }

    static func note(_ s: String) { lock.lock(); if active { notes.append(s) }; lock.unlock() }

    /// The new page's first queued sentence index (known when its text is appended).
    static func expect(_ idx: Int) { lock.lock(); firstIdx = idx; lock.unlock() }

    /// Player: wall-clock time at which the speech scheduled so far ends (updated whenever audio is scheduled / ends).
    static func speechEnds(at: Date) { lock.lock(); if !frozen { speechEnd = at }; lock.unlock() }

    /// Player: first audio buffer of sentence `idx` has been handed to the node.
    static func audioReady(_ idx: Int) {
        lock.lock(); let hit = active && idx == firstIdx; if hit { frozen = true }; lock.unlock()
        if hit { mark("synth") }
    }

    /// Player: sentence `idx` audibly starts at `at`.
    static func audioStart(_ idx: Int, at: Date) {
        lock.lock()
        guard active, idx == firstIdx else { lock.unlock(); return }
        active = false
        let base = t0, ms: (Date) -> Int = { Int($0.timeIntervalSince(base) * 1000) }
        var parts = marks.map { "\($0.name)=\(ms($0.at))" }
        parts.append("audio=\(ms(at))")
        var tail = ""
        if let e = speechEnd {
            let gap = max(0, Int(at.timeIntervalSince(e) * 1000))
            tail = " | oldSpeechEnd=\(ms(e)) GAP=\(gap)ms"
        }
        let line = "TL#\(turnNo) t0=0 " + parts.joined(separator: " ") + tail + (notes.isEmpty ? "" : " | " + notes.joined(separator: " "))
        lock.unlock()
        appLog(line)
    }
}

/// READALOUD_NO_FAST=1 restores the pre-optimisation behaviour (no lead split, look-ahead, top-band OCR; 150 ms polling) for before/after timing.
enum Fast { static let on = ProcessInfo.processInfo.environment["READALOUD_NO_FAST"] == nil }
