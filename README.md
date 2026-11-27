# Read Aloud

Native macOS menu bar app (no Xcode needed; Swift toolchain from Command Line Tools).

- Build: `scripts/build.sh`
- Run: `open build/ReadAloud.app`

## Permissions and hotkeys

- **Accessibility** (System Settings > Privacy & Security > Accessibility): needed to read selected text, read a window's text, and simulate Cmd+C as a fallback. The popover shows a "Permissions…" row until granted.
- **Screen Recording**: needed for OCR of windows that expose no text. Also shown in the popover until granted.
- After rebuilding, macOS may treat the app as new; re-grant if the toggle seems ignored.
- Global hotkeys: **Option+Escape** reads the selection (or the visible window text if nothing is selected); **Control+Option+Space** toggles play/pause.
- Debug: `ReadAloud --dump-selection` (waits 3 s, prints the frontmost app's selection), `ReadAloud --dump-ax "Safari"` (prints visible text chunks).
