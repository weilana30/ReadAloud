# Read Aloud

Native macOS menu bar app that reads text aloud: a selection, a window's text (Accessibility), or any window via OCR (Kindle, PDFs, images). Follows light/dark mode. No Xcode needed; builds with the Swift toolchain from Command Line Tools.

## Build and run

- Build: `scripts/build.sh` (outputs `build/ReadAloud.app`)
- Run: `open build/ReadAloud.app`, then use the waveform icon in the menu bar.

## Permissions

- **Screen Recording**: OCR and window thumbnails.
- **Accessibility** (also covers posting key events): reading selections and window text, and turning pages. Without it, the current page is still read; the popover shows a "Permissions…" row.
- Both are listed in System Settings > Privacy & Security. The popover only shows the rows that are still missing.

### Stable signing (keeps permissions across rebuilds)

Ad-hoc signing makes macOS treat every rebuild as a new app. Create a local certificate once:

1. Keychain Access > Certificate Assistant > Create a Certificate…
2. Name: `ReadAloud Local Signing`; Identity Type: Self Signed Root; Certificate Type: Code Signing.
3. Rebuild; `scripts/build.sh` picks the certificate up automatically, then re-grant the permissions once.

Launch at login (popover toggle) may fail with ad-hoc signing; the popover shows a short message if so.

## Hotkeys

- **⌥⎋** read selection (or the frontmost window if nothing is selected)
- **⌃⌥Space** play / pause
- Control bar: ◀ previous sentence (hold: previous paragraph), ▶ next; Space, ←, → and ↑/↓ (speed) when the bar is active.

## Debug flags

Pass to `build/ReadAloud.app/Contents/MacOS/ReadAloud`:

- `--debug-speak`: read a sample text and show the bar; `--show-bar`: show the bar
- `--read-app "Name"` or `"Name:title"`: read an app's window
- `--dump-ax "App"`, `--dump-selection`: print Accessibility text / the selection
- `--dump-ocr "App"`, `--dump-ocr-image <png>`: OCR an app window / an image
- `--list-windows`, `--render-picker <png>`: window picker data / offscreen render
- `--render-bar <prefix>`, `--render-popover <prefix>`: offscreen renders (`-light`/`-dark` PNGs)
- `READALOUD_FAKE_PAGES=<dir>`: serve `1.txt`, `2.txt`, … (`last.txt` after) as pages, to test page-turn ordering and dedup without real key events

Log: `~/Library/Logs/ReadAloud.log`.

## Known limitations

- Highlight (off by default) tints the source paragraph/line frame, not individual words, and does not follow scrolling.
- Page turns send PageDown (Kindle: Right arrow); apps that ignore background key events are briefly activated.
- "Page N" in the status is the count of pages read this session, not the book's page number.
- Apps that block screen capture (DRM video, some readers) give a blank capture and cannot be read.
- Enhanced/Premium voices must be downloaded in System Settings > Accessibility > Spoken Content.
