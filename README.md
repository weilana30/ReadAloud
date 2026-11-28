# Read Aloud

A native macOS menu bar app that reads any window aloud: a paper in Safari or Preview, or a book in the Kindle app. It follows along with a gliding word highlight, turns pages by itself, and runs fully on your Mac. No account, no cloud and no paid APIs.

- **Start reading** from the menu bar, pick a window, and it works out whether to use the app's own text (Accessibility) or read the screen with OCR (Kindle, image PDFs).
- **Natural on-device voices**: Kokoro-82M, Qwen3-TTS 0.6B and Phonon 31M, plus Apple's built-in voices as a fallback.
- **Hands-free**: turns the page after the last word, follows you when you scroll or turn pages yourself, and remembers your place in each document.
- **Everything in the menu bar popover**: current sentence (spoken word highlighted), progress, previous/next paragraph, play/pause, Stop, voice, speed, a page-turn toggle for books and web pages, and a Click-to-jump toggle. The menu bar icon pulses while reading. A tiny floating orb (on by default; gear menu → **Show orb**) shows a live waveform while something is loaded and expands on hover into back, play/pause, forward and a click-to-jump toggle.
- **⌥-click** any word to continue from there (or turn on **Click to jump** and plain-click). **⌥⎋** reads the current selection.

Built with Swift, SwiftUI and AppKit, using ScreenCaptureKit and Vision for OCR. It builds with the Command Line Tools alone; Xcode isn't needed.

## Requirements

- Apple silicon Mac, macOS 14 (Sonoma) or later
- Xcode Command Line Tools (`xcode-select --install`), Swift 5.9+
- About 400 MB for the Kokoro voice. The optional Qwen3/Phonon voices need Python 3.10–3.12 and about 4 GB of disk.

## Build and run

```bash
scripts/fetch-kokoro.sh   # optional: downloads the Kokoro voice into Vendor/ (not committed)
scripts/setup-mlx.sh      # optional: Python venv + Qwen3-TTS and Phonon models
scripts/build.sh          # builds build/ReadAloud.app
open build/ReadAloud.app
```

Without the optional steps the app builds and uses Apple's built-in voices.

## Permissions

The app asks for two permissions in System Settings → Privacy & Security:

- **Screen Recording**: OCR of windows (Kindle) and the window picker thumbnails.
- **Accessibility**: reading selections and window text, turning pages, and ⌥-click.

### Keep permissions across rebuilds

With ad-hoc signing, macOS treats every rebuild as a new app and forgets the permissions. Create a local signing certificate once and `scripts/build.sh` uses it automatically:

1. Keychain Access → Certificate Assistant → Create a Certificate…
2. Name `ReadAloud Local Signing`, Identity Type **Self Signed Root**, Certificate Type **Code Signing**.
3. Rebuild, then grant both permissions once.

## Using it

| Action | How |
|---|---|
| Read a window | Menu bar icon → **Start reading** → pick a window |
| Read a selection | Select text anywhere, press **⌥⎋** |
| Play / pause | **⌃⌥Space**, or the popover |
| Next / previous paragraph | **⌃⌥→ / ⌃⌥←** anywhere, or the popover buttons (tap back twice for the previous paragraph) |
| Jump to a word | **⌥-click** it in the window being read, or toggle **Click to jump** (cursor icon in the popover) and plain-click; the click is not passed to the app. The mode turns off when reading stops |
| Stop | **Stop** button in the popover (full reset) |
| Speed | Slider in the popover |
| Auto page turns | 📖 toggle in the popover (books and web pages) |
| Floating orb | Gear menu → **Show orb** (on by default); hover to expand, click to play/pause, drag to move; **×** stops reading and resets the menu to **Start reading** |

## How it works

1. **Text**: Accessibility text when the app exposes it (Safari, Preview); otherwise a ScreenCaptureKit capture of just that window, OCR'd with Vision. The OCR is cleaned up: two-column order, headers, page numbers and Kindle chrome removed, hyphenated words rejoined.
2. **Speech**: text is split into sentences and spoken a paragraph at a time. Kokoro runs in-process via [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx). Qwen3-TTS and Phonon run in a small local Python helper ([mlx-audio](https://github.com/Blaizzy/mlx-audio)) that the app starts on demand and stops when idle.
3. **Highlight**: a click-through overlay draws a pill over the current word, using Accessibility word bounds or Vision word boxes.
4. **Page turns**: Page Down or the right arrow is sent to the app after the last word; the next page is read ahead where possible to keep the pause short.

## Development

- Logs: `~/Library/Logs/ReadAloud.log`
- Self-test (every sentence spoken exactly once across simulated pages): `open -n build/ReadAloud.app --args --selftest-pages <dir>`
- Other debug flags (`--dump-ocr`, `--dump-ax`, `--read-app`, `--render-bar`, `--demo-highlight`, …) are listed in `Sources/App.swift`.

## Limitations

- Apps that block screen capture can't be read by OCR.
- Word highlighting for the neural voices is estimated within each sentence; Apple voices report exact word timing.
- "Page N" in the status counts pages read this session, not the book's page number.

## License

MIT; see [LICENSE](LICENSE). The voice models and runtimes are downloaded separately, under their own licenses: Kokoro-82M and Qwen3-TTS (Apache 2.0), sherpa-onnx (Apache 2.0), ONNX Runtime (MIT) and espeak-ng (GPL-3.0). Check those before redistributing a build that bundles them.
