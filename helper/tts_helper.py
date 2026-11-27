#!/usr/bin/env python3
"""Long-running local TTS helper for Read Aloud (Qwen3-TTS 0.6B and Phonon 31M via mlx-audio).

Protocol (stdin/stdout, one process per app):
  stdin : newline-delimited JSON requests.
  stdout: JSON header line (UTF-8, '\n'-terminated); when the header has "bytes" > 0 it is followed by
          exactly that many bytes of raw little-endian float32 mono PCM. Nothing else is written to stdout.
  stderr: human-readable log lines.

Requests                                   Responses
  {"cmd":"load","engine":"qwen3"|"phonon"}   {"ok":true,"cmd":"load","engine":..,"ms":..,"sample_rate":24000,"rss_mb":..}
  {"cmd":"speak","id":N,"engine":..,         {"id":N,"chunk":k,"bytes":B,"samples":S,"offset":O,"sample_rate":SR}  + PCM
    "voice":"ryan","text":"...","speed":1.0}   ... then {"id":N,"done":true,"ms":..,"first_ms":..,"samples":total,"sample_rate":SR}
                                             (or {"id":N,"cancelled":true,...} / {"id":N,"error":"..."})
  {"cmd":"cancel","id":N}                    {"ok":true,"cmd":"cancel","id":N}   (the speak then ends with "cancelled")
  {"cmd":"unload","engine":..}               {"ok":true,"cmd":"unload","engine":..,"rss_mb":..}
  {"cmd":"ping"}                             {"ok":true,"cmd":"ping","loaded":[..],"rss_mb":..,"mlx_active_mb":..}
  {"cmd":"quit"}                             {"ok":true,"cmd":"quit"} and exit
"offset" is the cumulative sample count of audio sent before this chunk for that id (word-timing estimates).
"speed" is accepted but currently ignored by both engines (the app should time-stretch if it wants it).
Engines are loaded lazily on first use and unloaded after --idle-seconds (default 300) without use.
The helper exits when stdin closes.
"""
import argparse
import gc
import json
import os
import queue
import subprocess
import sys
import threading
import time

# Keep protocol bytes on the real stdout; anything else printing to stdout goes to stderr.
OUT = sys.stdout.buffer
sys.stdout = sys.stderr
# Do not import from the current directory.
sys.path[:] = [p for p in sys.path if p not in ("", ".")]
os.environ.setdefault("TOKENIZERS_PARALLELISM", "false")
os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")

MODELS = {
    "qwen3": "mlx-community/Qwen3-TTS-12Hz-0.6B-CustomVoice-8bit",
    "phonon": "gradium/phonon-31m-en",
}
DEFAULT_VOICE = {"qwen3": "ryan", "phonon": "easton"}
PHONON_VOICES_REPO = "gradium/phonon-voices"  # ~100 Apache-2.0 voice embeddings; resolved by (lower-case) name
# Streaming granularity in seconds of audio (smaller = lower time-to-first-audio, slightly more overhead).
STREAM_INTERVAL = {"qwen3": 0.8, "phonon": 0.4}

out_lock = threading.Lock()
t_start = time.time()


def log(*a):
    print("[tts_helper %.1fs]" % (time.time() - t_start), *a, file=sys.stderr, flush=True)


def send(header, pcm=None):
    line = (json.dumps(header, separators=(",", ":")) + "\n").encode()
    with out_lock:
        OUT.write(line)
        if pcm:
            OUT.write(pcm)
        OUT.flush()


def rss_mb():
    try:
        r = subprocess.run(["ps", "-o", "rss=", "-p", str(os.getpid())], capture_output=True, text=True, timeout=2)
        return round(int(r.stdout.strip()) / 1024, 1)
    except Exception:
        return None


class Engines:
    def __init__(self, idle_seconds):
        self.models = {}
        self.last_used = {}
        self.idle_seconds = idle_seconds

    def load(self, engine):
        if engine in self.models:
            self.last_used[engine] = time.time()
            return self.models[engine], 0
        if engine not in MODELS:
            raise ValueError("unknown engine %r" % engine)
        t0 = time.time()
        import mlx.core as mx  # noqa: F401  (imported lazily so startup is instant)
        from mlx_audio.tts.utils import load_model

        model = load_model(MODELS[engine])
        # Warm up (compiles kernels) so the first real request is fast.
        try:
            voice = DEFAULT_VOICE[engine] if engine == "qwen3" else phonon_voice_path(DEFAULT_VOICE[engine])
            gen = model.generate(text="Hello.", voice=voice, **self.kwargs(engine, True))
            next(gen, None)
            gen.close()
            del gen
        except Exception as e:  # warm-up failure is not fatal
            log("warmup failed:", e)
        self.models[engine] = model
        self.last_used[engine] = time.time()
        ms = int((time.time() - t0) * 1000)
        log("loaded", engine, "in", ms, "ms; rss", rss_mb(), "MB")
        return model, ms

    @staticmethod
    def kwargs(engine, warm=False):
        kw = {"stream": True, "streaming_interval": STREAM_INTERVAL[engine]}
        if engine == "qwen3":
            kw["lang_code"] = "english"
            if warm:
                kw["max_tokens"] = 8
        return kw

    def unload(self, engine):
        if self.models.pop(engine, None) is None:
            return False
        self.last_used.pop(engine, None)
        gc.collect()
        try:
            import mlx.core as mx
            (getattr(mx, "clear_cache", None) or mx.metal.clear_cache)()
        except Exception as e:
            log("clear_cache failed:", e)
        gc.collect()
        log("unloaded", engine, "; rss", rss_mb(), "MB")
        return True

    def unload_idle(self):
        now = time.time()
        for e in [e for e, t in self.last_used.items() if now - t > self.idle_seconds]:
            log("idle unload", e)
            self.unload(e)


_phonon_index = {}


def phonon_voice_path(name):
    """Map a Phonon voice name (e.g. "easton", "bryony") to a local embedding file; "default" uses the model's own voice."""
    key = name.lower().replace(" ", "-")
    if key == "default":
        return "default"
    from huggingface_hub import hf_hub_download
    if not _phonon_index:
        with open(hf_hub_download(PHONON_VOICES_REPO, "voices.jsonl")) as f:
            for line in f:
                d = json.loads(line)
                _phonon_index[d["name"].lower().replace(" ", "-")] = d["filename"]
    if key not in _phonon_index:
        raise ValueError("unknown phonon voice %r" % name)
    return hf_hub_download(PHONON_VOICES_REPO, _phonon_index[key])


class Job:
    def __init__(self, req):
        self.req = req
        self.id = req.get("id")


def to_pcm(audio):
    import numpy as np
    a = np.asarray(audio, dtype="<f4").reshape(-1)
    return a.tobytes(), a.shape[0]


def speak(engines, job, cancelled):
    req = job.req
    engine = req.get("engine", "qwen3")
    t0 = time.time()
    model, _ = engines.load(engine)
    voice = (req.get("voice") or DEFAULT_VOICE[engine])
    text = req.get("text", "").strip()
    if not text:
        send({"id": job.id, "done": True, "ms": 0, "first_ms": 0, "samples": 0, "sample_rate": model.sample_rate})
        return
    kw = engines.kwargs(engine)
    if engine == "qwen3":
        voice = voice.lower()
    else:
        voice = phonon_voice_path(voice)
    chunk = 0
    offset = 0
    first_ms = None
    sr = model.sample_rate
    was_cancelled = False
    gen = model.generate(text=text, voice=voice, **kw)
    try:
        for r in gen:
            if job.id in cancelled:
                was_cancelled = True
                break
            pcm, n = to_pcm(r.audio)
            sr = r.sample_rate or sr
            if n == 0:
                continue
            if first_ms is None:
                first_ms = int((time.time() - t0) * 1000)
            send({"id": job.id, "chunk": chunk, "bytes": len(pcm), "samples": n, "offset": offset, "sample_rate": sr}, pcm)
            chunk += 1
            offset += n
    finally:
        gen.close()  # always release the generator (and the KV caches / model references it holds)
        del gen
        r = None
    engines.last_used[engine] = time.time()
    ms = int((time.time() - t0) * 1000)
    if was_cancelled or job.id in cancelled:
        cancelled.discard(job.id)
        send({"id": job.id, "cancelled": True, "ms": ms, "samples": offset, "sample_rate": sr})
        return
    send({"id": job.id, "done": True, "ms": ms, "first_ms": first_ms or 0, "samples": offset, "sample_rate": sr})
    log("speak", job.id, engine, voice, "%d words" % len(text.split()), "first %s ms total %d ms audio %.2fs rtf %.2f"
        % (first_ms, ms, offset / sr, (ms / 1000) / max(offset / sr, 1e-9)))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--idle-seconds", type=float, default=300)
    args = ap.parse_args()
    log("started pid", os.getpid(), "python", sys.version.split()[0])

    inbox = queue.Queue()
    cancelled = set()  # ids cancelled (checked between chunks)

    def reader():
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            try:
                req = json.loads(line)
            except Exception as e:
                send({"error": "bad json: %s" % e})
                continue
            cmd = req.get("cmd")
            if cmd == "cancel":
                cancelled.add(req.get("id"))
                send({"ok": True, "cmd": "cancel", "id": req.get("id")})
            else:
                inbox.put(req)
        inbox.put({"cmd": "quit", "_eof": True})

    threading.Thread(target=reader, daemon=True).start()
    engines = Engines(args.idle_seconds)

    while True:
        try:
            req = inbox.get(timeout=5)
        except queue.Empty:
            engines.unload_idle()
            continue
        cmd = req.get("cmd")
        try:
            if cmd == "speak":
                job = Job(req)
                if job.id in cancelled:  # cancelled before it started
                    cancelled.discard(job.id)
                    send({"id": job.id, "cancelled": True, "ms": 0, "samples": 0})
                else:
                    speak(engines, job, cancelled)
            elif cmd == "load":
                e = req.get("engine", "qwen3")
                ms = engines.load(e)[1]
                send({"ok": True, "cmd": "load", "engine": e, "ms": ms, "sample_rate": engines.models[e].sample_rate, "rss_mb": rss_mb()})
            elif cmd == "unload":
                e = req.get("engine")
                for name in ([e] if e else list(engines.models)):
                    engines.unload(name)
                send({"ok": True, "cmd": "unload", "engine": e, "rss_mb": rss_mb()})
            elif cmd == "ping":
                active = None
                try:
                    import mlx.core as mx
                    active = round((getattr(mx, "get_active_memory", None) or mx.metal.get_active_memory)() / 1e6, 1)
                except Exception:
                    pass
                send({"ok": True, "cmd": "ping", "loaded": sorted(engines.models), "rss_mb": rss_mb(), "mlx_active_mb": active})
            elif cmd == "quit":
                send({"ok": True, "cmd": "quit"})
                break
            else:
                send({"error": "unknown cmd %r" % cmd})
        except Exception as e:
            import traceback
            log("error handling", cmd, traceback.format_exc())
            if cmd == "speak":
                send({"id": req.get("id"), "error": str(e)})
            else:
                send({"cmd": cmd, "ok": False, "error": str(e)})
        engines.unload_idle()
    log("exiting")
    os._exit(0)


if __name__ == "__main__":
    main()
