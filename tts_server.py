#!/usr/bin/env python3
"""Persistent TTS daemon for Quoth.

Keeps the Kokoro model loaded in memory and serves TTS requests over a Unix
socket.

Two modes:
  Default:   started on-demand by speak.sh; auto-shuts down after idle timeout.
  --managed: started by the Settings app; no idle timeout, shuts down when
             the parent process exits (or on SIGTERM).
"""

import fcntl
import json
import os
import signal
import socket
import sys
import tempfile
import threading
import time
import traceback

# ── Paths ────────────────────────────────────────────────────────────

DATA_DIR = os.path.expanduser("~/.local/share/quoth")
SOCKET_PATH = os.path.join(DATA_DIR, "tts.sock")
PID_FILE = os.path.join(DATA_DIR, "tts_server.pid")
LOCK_FILE = os.path.join(DATA_DIR, "tts_server.lock")
LOG_FILE = os.path.join(DATA_DIR, "tts.log")

# Idle timeout in seconds.  Override with QUOTH_IDLE_TIMEOUT env var.
IDLE_TIMEOUT = int(os.environ.get("QUOTH_IDLE_TIMEOUT", "300"))

# Why the daemon refused to start, so speak.sh can show the real reason
# instead of a generic "local TTS failed" dialog.  Cleared on every
# successful startup.
FATAL_FILE = os.path.join(DATA_DIR, "tts_fatal")

MODEL_ID = "mlx-community/Kokoro-82M-bf16"

# The mlx-audio release this daemon's monkeypatches were written against.
# install-local.sh pins pip to exactly this version and tests/test.sh asserts
# the two stay in sync -- see _patch_kokoro / _patch_voice_blend for why the
# pin exists.
REQUIRED_MLX_AUDIO = "0.4.4"

# ── Logging ──────────────────────────────────────────────────────────


def log(msg):
    """Append a timestamped line to the shared log file."""
    try:
        with open(LOG_FILE, "a") as f:
            f.write(
                f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] tts_server: {msg}\n"
            )
    except OSError:
        pass


# ── Globals ──────────────────────────────────────────────────────────

model = None
last_request_time = time.time()
server_socket = None
shutdown_event = threading.Event()
managed_mode = False
generation_lock = threading.Lock()

# ── Model ────────────────────────────────────────────────────────────


class PatchError(RuntimeError):
    """A required mlx-audio monkeypatch could not be applied or verified.

    Fatal on purpose.  Without the SineGen fix Kokoro crashes partway through
    some text, and speak.sh only raises a dialog when the FIRST sentence
    fails -- every later failure is skipped in silence, so the user hears a
    truncated reading and is never told.  Silently losing part of what they
    asked to hear is worse than refusing to start, so the daemon exits with a
    message naming the cause instead of serving degraded audio.
    """


def _mlx_audio_version():
    """Installed mlx-audio version, or "unknown" if it cannot be determined."""
    try:
        from importlib.metadata import version

        return version("mlx-audio")
    except Exception:  # noqa: BLE001 -- diagnostics only, never fatal itself
        return "unknown"


def _patch_failure(detail):
    """Build a PatchError carrying the version context and the actual fix."""
    return PatchError(
        f"{detail}\n"
        f"  installed mlx-audio: {_mlx_audio_version()}\n"
        f"  patches written for: {REQUIRED_MLX_AUDIO}\n"
        f"  fix: re-run the Quoth installer, or\n"
        f"       {sys.executable} -m pip install "
        f"'mlx-audio=={REQUIRED_MLX_AUDIO}'"
    )


def _check_mlx_audio_version():
    """Warn when running against an unvalidated mlx-audio.

    A version bump is not fatal by itself -- the patches may still apply
    cleanly -- but it is the one situation where they are unvalidated, so it
    belongs in the log even when everything then verifies.
    """
    found = _mlx_audio_version()
    if found != REQUIRED_MLX_AUDIO:
        log(
            f"WARNING: mlx-audio {found} is installed but the Kokoro patches "
            f"were written for {REQUIRED_MLX_AUDIO}; internals may have "
            f"moved.  Re-run the Quoth installer to restore the pinned "
            f"version."
        )


def _patch_kokoro():
    """Work around an mlx-audio (0.4.4) Kokoro bug: the iSTFTNet SineGen builds
    `sine_waves` (via the resampling in _f02sine) and `uv` at slightly different
    lengths due to rounding, then crashes with a broadcast_shapes error on
    certain sentences (e.g. Shapes (1,75600,1) and (1,75900,9)).  Re-implement
    SineGen.__call__ to truncate both to their common length before combining,
    so generation never crashes.  A few trimmed samples (~ms) are inaudible.

    REQUIRED, not best-effort: raises PatchError rather than returning, because
    an unpatched Kokoro drops sentences without telling anyone.
    """
    import mlx.core as mx

    try:
        from mlx_audio.tts.models.kokoro import istftnet
    except Exception as e:  # noqa: BLE001 -- surfaced as PatchError below
        raise _patch_failure(
            f"cannot import mlx_audio.tts.models.kokoro.istftnet: {e}"
        ) from e

    if getattr(istftnet.SineGen, "_quoth_len_fix", False):
        return

    # The reimplementation below calls these; if upstream renamed or removed
    # them, patching would install a method that raises on first use.
    for attr in ("_f02sine", "_f02uv"):
        if not hasattr(istftnet.SineGen, attr):
            raise _patch_failure(
                f"SineGen.{attr} no longer exists, so the length-mismatch "
                f"fix cannot be applied."
            )

    def _call(self, f0):
        fn = f0 * mx.arange(1, self.harmonic_num + 2)[None, None, :]
        sine_waves = self._f02sine(fn) * self.sine_amp
        uv = self._f02uv(f0)
        n = min(sine_waves.shape[1], uv.shape[1])
        sine_waves = sine_waves[:, :n, :]
        uv = uv[:, :n, :]
        noise_amp = uv * self.noise_std + (1 - uv) * self.sine_amp / 3
        noise = noise_amp * mx.random.normal(sine_waves.shape)
        sine_waves = sine_waves * uv + noise
        return sine_waves, uv, noise

    istftnet.SineGen.__call__ = _call
    istftnet.SineGen._quoth_len_fix = True
    log("applied Kokoro SineGen length-mismatch fix")


def _patch_voice_blend():
    """Extend Kokoro voice loading to support WEIGHTED blends: a spec like
    "am_eric:0.6,bf_lily:0.4" loads each voice's style pack and returns the
    normalized weighted sum.  mlx-audio only averages equally; this adds weights
    for Quoth's voice mixer.  Plain names and equal "a,b" specs are unaffected.

    REQUIRED, not best-effort: without it a Voice Mixer blend spec is passed
    through as a literal voice name and generation fails outright.
    """
    try:
        from mlx_audio.tts.models.kokoro.pipeline import KokoroPipeline
    except Exception as e:  # noqa: BLE001 -- surfaced as PatchError below
        raise _patch_failure(
            f"cannot import mlx_audio.tts.models.kokoro.pipeline: {e}"
        ) from e

    if getattr(KokoroPipeline, "_quoth_blend", False):
        return

    for attr in ("load_voice", "load_single_voice"):
        if not hasattr(KokoroPipeline, attr):
            raise _patch_failure(
                f"KokoroPipeline.{attr} no longer exists, so weighted voice "
                f"blending cannot be applied."
            )

    def load_voice(self, voice, delimiter=","):
        voice = str(voice)
        if voice in self.voices:
            return self.voices[voice]
        names, weights = [], []
        for part in voice.split(delimiter):
            part = part.strip()
            if ":" in part:
                name, _, w = part.rpartition(":")
                try:
                    weights.append(float(w))
                    names.append(name.strip())
                    continue
                except ValueError:
                    pass
            names.append(part)
            weights.append(1.0)
        packs = [self.load_single_voice(n) for n in names]
        if len(packs) == 1:
            return packs[0]
        total = sum(weights) or float(len(weights))
        blended = packs[0] * (weights[0] / total)
        for i in range(1, len(packs)):
            blended = blended + packs[i] * (weights[i] / total)
        self.voices[voice] = blended
        return blended

    KokoroPipeline.load_voice = load_voice
    KokoroPipeline._quoth_blend = True
    log("applied Kokoro weighted-voice-blend patch")


def _verify_patches():
    """Confirm both patches are actually live on the classes we patched.

    The sentinel flags alone are not enough: this also checks the installed
    methods are OURS, so a patch landing on top of ours (or a sentinel left
    behind by a partial apply) cannot masquerade as success.
    """
    from mlx_audio.tts.models.kokoro import istftnet
    from mlx_audio.tts.models.kokoro.pipeline import KokoroPipeline

    problems = []
    if not getattr(istftnet.SineGen, "_quoth_len_fix", False):
        problems.append("SineGen length-mismatch fix did not apply")
    elif getattr(istftnet.SineGen.__call__, "__module__", None) != __name__:
        problems.append(
            "SineGen.__call__ was replaced after patching (not ours)"
        )

    if not getattr(KokoroPipeline, "_quoth_blend", False):
        problems.append("weighted voice-blend patch did not apply")
    elif getattr(KokoroPipeline.load_voice, "__module__", None) != __name__:
        problems.append(
            "KokoroPipeline.load_voice was replaced after patching (not ours)"
        )

    if problems:
        raise _patch_failure("; ".join(problems))
    log("Kokoro patches verified")


def _write_fatal(msg):
    """Record why startup failed so speak.sh can show the real reason."""
    try:
        os.makedirs(DATA_DIR, exist_ok=True)
        with open(FATAL_FILE, "w") as f:
            f.write(msg.strip() + "\n")
    except OSError:
        pass


def _clear_fatal():
    """Drop a stale fatal reason once the daemon is healthy again."""
    try:
        os.unlink(FATAL_FILE)
    except OSError:
        pass


def apply_patches():
    """Apply and verify every Kokoro patch.  Raises PatchError on any failure.

    Every path that generates audio must call this -- the daemon AND the
    one-shot fallback -- so Kokoro is never run unpatched.
    """
    _check_mlx_audio_version()
    _patch_kokoro()
    _patch_voice_blend()
    _verify_patches()


def load_tts_model():
    """Load Kokoro model into memory."""
    global model
    from mlx_audio.tts.utils import load_model

    apply_patches()
    log(f"loading model {MODEL_ID}")
    model = load_model(MODEL_ID)
    log("model loaded")


def warmup_pipeline():
    """Run a short generation to pre-cache the language pipeline.

    The first generation for each language initializes a KokoroPipeline
    (phonemizer, espeak-ng).  This adds ~400ms overhead.  Running a short
    warmup after model load eliminates that penalty for real requests.
    """
    try:
        log("warming up pipeline")
        for _ in model.generate(text=".", voice="bf_lily", speed=1.0, lang_code="b"):
            pass
        log("pipeline warm")
    except Exception as e:
        log(f"warmup failed (non-fatal): {e}")


class CancelledError(Exception):
    """Raised when a generation is cancelled (client disconnected)."""
    pass


def generate_audio(text, voice, speed, lang_code, cancel_check=None):
    """Generate a WAV file from text.  Returns the file path.

    cancel_check: optional callable that returns True if the client has
    disconnected and generation should be aborted early.
    """
    import gc

    import mlx.core as mx
    import numpy as np
    from mlx_audio.audio_io import write as audio_write

    tmp_dir = tempfile.mkdtemp(prefix="quoth_tts_")
    out_path = os.path.join(tmp_dir, "quoth.wav")

    try:
        results = model.generate(
            text=text,
            voice=voice,
            speed=float(speed),
            lang_code=lang_code,
        )

        segments = []
        sample_rate = None
        for result in results:
            if cancel_check and cancel_check():
                raise CancelledError("client disconnected")
            segments.append(np.array(result.audio))
            sample_rate = result.sample_rate

        if not segments or sample_rate is None:
            raise RuntimeError("model produced no audio")

        audio = np.concatenate(segments) if len(segments) > 1 else segments[0]
        audio_write(out_path, audio, sample_rate, format="wav")

        if not os.path.isfile(out_path) or os.path.getsize(out_path) == 0:
            raise RuntimeError("audio file empty after write")

        del segments, audio
        return out_path

    except Exception:
        # Clean up temp dir on failure
        import shutil

        shutil.rmtree(tmp_dir, ignore_errors=True)
        raise


# ── Client handler ───────────────────────────────────────────────────


def _client_gone(conn):
    """Non-blocking check: has the client closed the connection?"""
    import select
    try:
        readable, _, _ = select.select([conn], [], [], 0)
        if readable:
            # If the socket is readable, either data arrived (unexpected)
            # or the client closed the connection (recv returns b"").
            data = conn.recv(1, socket.MSG_PEEK)
            return len(data) == 0
        return False
    except OSError:
        return True


def handle_client(conn):
    """Read one JSON request, generate audio, send JSON response."""
    global last_request_time
    last_request_time = time.time()

    try:
        data = b""
        conn.settimeout(10)
        while True:
            chunk = conn.recv(65536)
            if not chunk:
                break
            data += chunk
            if b"\n" in data:
                break

        if not data.strip():
            return

        request = json.loads(data.decode("utf-8").strip())
        text = request.get("text", "")
        voice = request.get("voice", "bf_lily")
        speed = request.get("speed", "1.00")
        lang_code = request.get("lang_code", "b")

        log(f"request: text_len={len(text)} voice={voice} speed={speed} lang={lang_code}")

        with generation_lock:
            audio_file = generate_audio(
                text, voice, speed, lang_code,
                cancel_check=lambda: _client_gone(conn),
            )

        response = json.dumps({"status": "ok", "audio_file": audio_file})
        conn.sendall((response + "\n").encode("utf-8"))
        log(f"response: {audio_file}")

    except CancelledError:
        log("generation cancelled (client disconnected)")
    except Exception as e:
        log(f"error: {e}\n{traceback.format_exc()}")
        try:
            response = json.dumps({"status": "error", "message": str(e)})
            conn.sendall((response + "\n").encode("utf-8"))
        except OSError:
            pass
    finally:
        try:
            conn.close()
        except OSError:
            pass
        # Release MLX metal buffers after response is sent (not between
        # sentences) so back-to-back requests don't pay gc overhead.
        import gc

        import mlx.core as mx

        gc.collect()
        mx.metal.clear_cache()


# ── Idle watchdog ────────────────────────────────────────────────────


def idle_watchdog():
    """Background thread: shuts down after IDLE_TIMEOUT of inactivity."""
    while not shutdown_event.is_set():
        remaining = IDLE_TIMEOUT - (time.time() - last_request_time)
        if remaining <= 0:
            log(f"idle for {IDLE_TIMEOUT}s, shutting down")
            do_shutdown()
            return
        shutdown_event.wait(min(remaining + 0.5, 10))


# ── Parent watchdog (managed mode) ───────────────────────────────────


def parent_watchdog():
    """Background thread: shuts down if the parent process dies.

    In managed mode the daemon is a child of the Settings app.  Normal quit
    sends SIGTERM, but if the app crashes the daemon becomes an orphan
    (reparented to PID 1 / launchd).  This watchdog detects that.
    """
    parent_pid = os.getppid()
    if parent_pid <= 1:
        log("already orphaned at startup, shutting down")
        do_shutdown()
        return
    log(f"parent watchdog started (parent pid={parent_pid})")
    while not shutdown_event.is_set():
        if os.getppid() != parent_pid:
            log(f"parent died (was {parent_pid}, now {os.getppid()}), shutting down")
            do_shutdown()
            return
        shutdown_event.wait(2)


# ── Shutdown ─────────────────────────────────────────────────────────


def do_shutdown():
    """Clean shutdown: close socket, remove files, exit."""
    shutdown_event.set()
    if server_socket is not None:
        try:
            server_socket.close()
        except OSError:
            pass
    for path in (SOCKET_PATH, PID_FILE):
        try:
            os.unlink(path)
        except FileNotFoundError:
            pass
    log("shutdown complete")
    os._exit(0)


def handle_signal(signum, _frame):
    log(f"received signal {signum}")
    do_shutdown()


# ── One-shot mode ────────────────────────────────────────────────────


def oneshot(argv):
    """Generate one WAV to --out without the daemon.  Returns an exit code.

    This exists so speak.sh's cold-start fallback runs the SAME patched Kokoro
    as the daemon.  It used to call `python -m mlx_audio.tts.generate`, which
    runs Kokoro UNPATCHED -- reintroducing the mid-text crash and failing
    outright on Voice Mixer blend specs, on the one path where nothing was
    watching.  Reads the text from stdin so long selections cannot hit an
    argv length limit.

    The result goes to --out rather than being printed: mlx-audio itself
    writes progress chatter ("Creating new KokoroPipeline...") to STDOUT, so a
    caller parsing our stdout would capture that instead of the path.
    """
    import shutil

    global model
    from mlx_audio.tts.utils import load_model

    opts, it = {}, iter(argv)
    for arg in it:
        if arg.startswith("--") and arg != "--oneshot":
            opts[arg[2:]] = next(it, "")

    text = sys.stdin.read()
    if not text.strip():
        print("quoth: --oneshot got no text on stdin", file=sys.stderr)
        return 2

    out = opts.get("out")
    if not out:
        print("quoth: --oneshot requires --out PATH", file=sys.stderr)
        return 2

    try:
        apply_patches()
    except PatchError as e:
        log(f"FATAL (oneshot): {e}")
        _write_fatal(str(e))
        print(f"quoth: {e}", file=sys.stderr)
        return 3

    model = load_model(MODEL_ID)
    path = generate_audio(
        text,
        opts.get("voice") or "bf_lily",
        opts.get("speed") or "1.00",
        opts.get("lang_code") or "b",
    )
    # Move into place, then drop the temp dir generate_audio made for it.
    shutil.move(path, out)
    shutil.rmtree(os.path.dirname(path), ignore_errors=True)
    log(f"oneshot: wrote {out}")
    return 0


# ── Main ─────────────────────────────────────────────────────────────


def main():
    global server_socket, managed_mode

    managed_mode = "--managed" in sys.argv[1:]

    os.makedirs(DATA_DIR, exist_ok=True)

    # Acquire exclusive lock — guarantees at most one daemon runs.
    # The lock is held for the lifetime of the process and released
    # automatically on exit (even on crash or SIGKILL).
    lock_fd = open(LOCK_FILE, "w")
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        # Another daemon already holds the lock — exit cleanly.
        sys.exit(0)

    # Write PID file (safe — we hold the lock)
    with open(PID_FILE, "w") as f:
        f.write(str(os.getpid()))

    # Remove stale socket
    try:
        os.unlink(SOCKET_PATH)
    except FileNotFoundError:
        pass

    # Clean up orphaned temp dirs from previous interrupted generations
    import glob
    import shutil

    for d in glob.glob(os.path.join(tempfile.gettempdir(), "quoth_tts_*")):
        try:
            shutil.rmtree(d, ignore_errors=True)
        except OSError:
            pass

    # Signal handlers for clean shutdown
    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    # Load model (slow — speak.sh waits for the socket to appear).
    # A PatchError here is fatal: serving unpatched Kokoro would drop
    # sentences mid-reading without telling the user.  Exit non-zero so
    # speak.sh knows the daemon is unavailable, and leave the reason in
    # FATAL_FILE so it can show the actual cause.
    try:
        load_tts_model()
    except PatchError as e:
        log(f"FATAL: {e}")
        _write_fatal(str(e))
        print(f"quoth: {e}", file=sys.stderr)
        sys.exit(3)
    _clear_fatal()

    # Warm up the pipeline so the first real request is fast
    warmup_pipeline()

    # Start watchdog
    if managed_mode:
        watchdog = threading.Thread(target=parent_watchdog, daemon=True)
    else:
        watchdog = threading.Thread(target=idle_watchdog, daemon=True)
    watchdog.start()

    # Create socket — this signals readiness to speak.sh (it polls for the
    # socket file to appear).
    server_socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server_socket.bind(SOCKET_PATH)
    server_socket.listen(2)
    server_socket.settimeout(5)

    mode_str = "managed" if managed_mode else f"idle timeout {IDLE_TIMEOUT}s"
    log(f"listening on {SOCKET_PATH} ({mode_str})")

    # Accept loop — each client runs in a thread so a new request can
    # cancel a long-running generation (the hotkey toggle kills the old
    # speak.sh, whose connection drops, and the new request proceeds).
    while not shutdown_event.is_set():
        try:
            conn, _ = server_socket.accept()
            t = threading.Thread(target=handle_client, args=(conn,), daemon=True)
            t.start()
        except socket.timeout:
            continue
        except OSError:
            if not shutdown_event.is_set():
                log("socket error in accept loop")
            break

    do_shutdown()


if __name__ == "__main__":
    if "--oneshot" in sys.argv[1:]:
        sys.exit(oneshot(sys.argv[1:]))
    main()
