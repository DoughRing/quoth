#!/usr/bin/env python3
"""Persistent local speech-to-text daemon for Quoth.

Keeps one MLX STT model warm in memory and serves dictation sessions over a
Unix socket: streaming partial transcripts while the user speaks, one final
verbatim + filler-cleaned transcript on stop, and optional LLM cleanup of a
finished transcript.

Two modes (mirrors tts_server.py / llm_server.py):
  Default:   started on-demand; auto-shuts down after idle timeout (600 s,
             override with QUOTH_STT_IDLE_TIMEOUT).
  --managed: started by the Quoth app; no idle timeout, shuts down when the
             parent process exits (or on SIGTERM).

The socket is bound immediately at startup; the STT model loads lazily on
the first `start` (or the cleanup LLM on the first `llm_clean`) and then
stays warm.  This keeps daemon spawn -> connect fast (the app connects with
a 1 s timeout) and avoids loading an STT model at all when only the cleanup
button is used.

Model registry (friendly key -> verified Hugging Face repo id; set STT_MODEL
to a friendly key or any HF repo id / local path to change the default):
  parakeet-v3             mlx-community/parakeet-tdt-0.6b-v3   (DEFAULT)
  parakeet-v2             mlx-community/parakeet-tdt-0.6b-v2
  whisper-large-v3        mlx-community/whisper-large-v3-mlx
  whisper-large-v3-turbo  mlx-community/whisper-large-v3-turbo

Verified against mlx-audio 0.4.4 (see comments on WHISPER_PROCESSOR_FALLBACKS
for the whisper tokenizer shim).

Protocol: newline-delimited JSON, one persistent connection per dictation
session.  Requests carry "cmd"; replies carry "type".

  {"cmd":"start","model":"parakeet-v3","language":"en","clean_fillers":true}
      -> {"type":"ready","model":"<repo>","sample_rate":16000,
          "partial_interval":0.8}
      (loads/switches the model first; "language" may be "auto"/null; "model"
      may be omitted to use STT_MODEL / the default)
      -> {"type":"error","message":"..."} if loading fails
  {"cmd":"audio","pcm":"<base64 little-endian float32 mono PCM>",
   "sample_rate":48000}                      (many per second, no reply)
      Every ~QUOTH_STT_PARTIAL_INTERVAL seconds (default 0.8) of new audio
      the server decodes the whole buffer so far and sends:
      -> {"type":"partial","stable":"<confirmed text>",
          "tentative":"<dimmed text>"}
  {"cmd":"stop"}
      -> {"type":"final","raw":"<verbatim transcript>",
          "text":"<filler-cleaned transcript>"}   (text == raw when
          clean_fillers is false; session buffer is reset)
  {"cmd":"cancel"}
      -> {"type":"cancelled"}
  {"cmd":"clean","text":"..."}
      -> {"type":"cleaned","text":"<stt_clean.remove_fillers(text)>"}
  {"cmd":"llm_clean","text":"...", "vocab":[...]?}
      -> {"type":"cleaned","text":"<stt_clean.clean_dictation(text)>",
          "error":"<fallback reason>"?}
  anything invalid
      -> {"type":"error","message":"..."}   (daemon stays alive)

Locks:
  decode_lock  serializes ALL STT model operations (load/switch/warmup,
               partial decode, final decode).  MLX generation is not safe to
               run concurrently on one model.
  llm_lock     serializes LLM cleanup calls only, deliberately separate from
               decode_lock so a multi-second LLM cleanup never blocks partial
               decodes of a new dictation session (MLX handles the two
               models' eval streams independently, same as tts_server and
               llm_server running as separate processes).
"""

import base64
import fcntl
import gc
import inspect
import json
import os
import select
import signal
import socket
import sys
import threading
import time
import traceback
import types
from collections import deque

import numpy as np

# Make the sibling stt_clean.py importable regardless of the working directory.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import stt_clean  # noqa: E402

# ── Paths ────────────────────────────────────────────────────────────

DATA_DIR = os.path.expanduser("~/.local/share/quoth")
SOCKET_PATH = os.path.join(DATA_DIR, "stt.sock")
PID_FILE = os.path.join(DATA_DIR, "stt_server.pid")
LOCK_FILE = os.path.join(DATA_DIR, "stt_server.lock")
LOG_FILE = os.path.join(DATA_DIR, "stt.log")

# ── Configuration ────────────────────────────────────────────────────

try:
    IDLE_TIMEOUT = int(os.environ.get("QUOTH_STT_IDLE_TIMEOUT", "600"))
except ValueError:
    IDLE_TIMEOUT = 600

try:
    PARTIAL_INTERVAL = float(os.environ.get("QUOTH_STT_PARTIAL_INTERVAL", "0.8"))
except ValueError:
    PARTIAL_INTERVAL = 0.8
if PARTIAL_INTERVAL < 0.2:
    PARTIAL_INTERVAL = 0.2

# Don't bother decoding buffers shorter than these (seconds of audio).
MIN_PARTIAL_SECONDS = 0.4
MIN_FINAL_SECONDS = 0.1

DEFAULT_MODEL_KEY = "parakeet-v3"

# Friendly key -> Hugging Face repo id.
MODEL_REGISTRY = {
    "parakeet-v3": "mlx-community/parakeet-tdt-0.6b-v3",
    "parakeet-v2": "mlx-community/parakeet-tdt-0.6b-v2",
    "whisper-large-v3": "mlx-community/whisper-large-v3-mlx",
    "whisper-large-v3-turbo": "mlx-community/whisper-large-v3-turbo",
}

# mlx-audio 0.4.4's Whisper implementation needs a Hugging Face WhisperProcessor
# (tokenizer) attached to the model, built by its post_load_hook from files
# next to the weights.  The two mlx-community Whisper repos above ship only
# config.json + weights (no tokenizer files), so post_load_hook leaves
# _processor = None and generate() raises "Processor not found".  For those
# repos we attach a WhisperProcessor from the matching "-asr-fp16" repo, which
# carries the same large-v3 tokenizer vocabulary (51866 tokens); only the small
# json/txt tokenizer files are downloaded.  Verified with transformers 5.12.1.
WHISPER_PROCESSOR_FALLBACKS = {
    "mlx-community/whisper-large-v3-mlx": "mlx-community/whisper-large-v3-asr-fp16",
    "mlx-community/whisper-large-v3-turbo": "mlx-community/whisper-large-v3-turbo-asr-fp16",
}

# ── Logging ──────────────────────────────────────────────────────────


def log(msg):
    """Append a timestamped line to the STT daemon log file."""
    try:
        with open(LOG_FILE, "a") as f:
            f.write(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] stt_server: {msg}\n")
    except OSError:
        pass


# ── Globals ──────────────────────────────────────────────────────────

model = None
model_repo = None
last_request_time = time.time()
server_socket = None
shutdown_event = threading.Event()
managed_mode = False

# STT model operations (load/switch/warmup/decode) are serialized on this lock.
decode_lock = threading.Lock()
# LLM cleanup calls are serialized separately so they never block partials.
llm_lock = threading.Lock()

sessions_lock = threading.Lock()
active_sessions = 0

# ── Model registry / loading ─────────────────────────────────────────


def resolve_model(spec=None):
    """Friendly key -> HF repo id.  Unknown specs pass through unchanged
    (HF repo id or local path).  Empty spec -> env STT_MODEL -> default."""
    spec = (spec or "").strip()
    if not spec:
        spec = (os.environ.get("STT_MODEL") or DEFAULT_MODEL_KEY).strip() or DEFAULT_MODEL_KEY
    key = spec.lower().replace("_", "-")
    if key in MODEL_REGISTRY:
        return MODEL_REGISTRY[key]
    return spec


def model_sample_rate(m):
    """Sample rate the model expects (16000 for all registry models)."""
    cfg = getattr(m, "preprocessor_config", None)
    sr = getattr(cfg, "sample_rate", None) if cfg is not None else None
    if not sr:
        sr = getattr(m, "sample_rate", None)
        if callable(sr):
            sr = sr()
    if not sr:
        sr = getattr(getattr(m, "dims", None), "sample_rate", None)
    return int(sr) if sr else 16000


def _clear_mlx_cache():
    try:
        import mlx.core as mx

        mx.clear_cache()
    except Exception:  # noqa: BLE001 -- best-effort memory release
        pass


def _attach_whisper_processor(m, repo):
    """Attach a WhisperProcessor to tokenizer-less mlx-community Whisper repos.

    See WHISPER_PROCESSOR_FALLBACKS above.  No-op for non-Whisper models and
    for Whisper models whose post_load_hook already found a processor.
    """
    if not hasattr(m, "_processor"):
        return  # not a Whisper model
    if getattr(m, "_processor", None) is not None:
        return
    fallback = WHISPER_PROCESSOR_FALLBACKS.get(repo)
    if not fallback:
        return
    try:
        from transformers import WhisperProcessor

        m._processor = WhisperProcessor.from_pretrained(fallback)
        log(f"attached WhisperProcessor from {fallback} (repo {repo} ships no tokenizer files)")
    except Exception as e:  # noqa: BLE001 -- generate() will report the real failure
        log(f"WARNING: could not attach WhisperProcessor from {fallback} for {repo}: {e}")


def ensure_model(repo):
    """Load `repo` unless it is already the warm model.  Caller holds decode_lock.

    When switching, the old model is freed BEFORE the new one is loaded so two
    models never sit in RAM together.  Loads the model and runs a best-effort
    warmup decode.
    """
    global model, model_repo
    if model is not None and model_repo == repo:
        return
    if model is not None:
        log(f"switching model: freeing {model_repo} before loading {repo}")
        model = None
        model_repo = None
        gc.collect()
        _clear_mlx_cache()
    log(f"loading STT model {repo}")
    t0 = time.time()
    from mlx_audio.stt.utils import load_model as stt_load_model

    new_model = stt_load_model(repo)
    _attach_whisper_processor(new_model, repo)
    model = new_model
    model_repo = repo
    log(
        f"model loaded in {time.time() - t0:.2f}s: {repo} "
        f"(sample_rate={model_sample_rate(model)})"
    )
    warmup()


def warmup():
    """Best-effort: decode 0.5 s of silence so the first real partial doesn't
    pay Metal kernel compilation latency.  Caller holds decode_lock."""
    try:
        sr = model_sample_rate(model)
        silence = np.zeros(int(sr * 0.5), dtype=np.float32)
        t0 = time.time()
        transcribe(silence, language=None)
        _clear_mlx_cache()
        log(f"warmup done in {time.time() - t0:.2f}s")
    except Exception as e:  # noqa: BLE001 -- warmup is best-effort
        log(f"warmup failed (non-fatal): {e}")


# ── Audio / decoding ─────────────────────────────────────────────────


def to_model_audio(chunks, in_sr, target_sr):
    """Concatenate the session's raw chunks and resample the WHOLE buffer once
    to the model's sample rate.

    Resampling the full buffer (not each 100 ms chunk) avoids resampler edge
    artifacts at every chunk boundary.  Input is float32 mono at ``in_sr``;
    output is contiguous float32 mono at ``target_sr``.
    """
    if not chunks:
        return np.zeros(0, dtype=np.float32)
    audio = chunks[0] if len(chunks) == 1 else np.concatenate(chunks)
    audio = np.ascontiguousarray(audio, dtype=np.float32)
    if in_sr != target_sr:
        from mlx_audio.stt.utils import resample_audio

        audio = np.ascontiguousarray(
            np.asarray(resample_audio(audio, in_sr, target_sr), dtype=np.float32)
        )
    return audio


def _join_segments(segments):
    parts = []
    for s in segments:
        if isinstance(s, dict):
            parts.append(str(s.get("text", "")))
        else:
            parts.append(str(getattr(s, "text", "")))
    return "".join(parts).strip()


def extract_text(result):
    """Pull plain transcript text out of whatever a model's generate() returned.

    - Parakeet: AlignedResult(text, sentences) -- .text is already the joined
      sentence text.
    - Whisper: STTOutput(text, segments, language).
    - qwen3_asr / other STT models: STTOutput-like .text, or a list of results.
    """
    if result is None:
        return ""
    if isinstance(result, str):
        return result.strip()
    if isinstance(result, (list, tuple)):
        parts = [extract_text(r) for r in result]
        return " ".join(p for p in parts if p).strip()
    text = getattr(result, "text", None)
    if isinstance(text, str):
        return text.strip()
    if isinstance(result, dict):
        t = result.get("text")
        if isinstance(t, str):
            return t.strip()
        segs = result.get("segments")
        if segs:
            return _join_segments(segs)
        return ""
    segs = getattr(result, "segments", None)
    if segs:
        return _join_segments(segs)
    sentences = getattr(result, "sentences", None)
    if sentences:
        return "".join(str(getattr(s, "text", "")) for s in sentences).strip()
    return str(result).strip()


def transcribe(audio_np, language=None):
    """Decode float32 mono audio already resampled to the model's rate.
    Caller MUST hold decode_lock.  Returns transcript text."""
    import mlx.core as mx

    m = model
    if m is None:
        raise RuntimeError("no STT model loaded")
    x = mx.array(audio_np, dtype=mx.float32)
    kwargs = {}
    try:
        params = inspect.signature(m.generate).parameters
    except (TypeError, ValueError):
        params = {}
    if "verbose" in params:
        kwargs["verbose"] = False
    # Only pass language to models that accept it (Whisper); Parakeet v3
    # auto-detects language and its generate() has no language parameter.
    if language and "language" in params:
        kwargs["language"] = language
    result = m.generate(x, **kwargs)
    if isinstance(result, types.GeneratorType):
        result = list(result)
    return extract_text(result)


def _normalize_language(lang):
    """'auto'/''/None -> None (let multilingual Whisper detect); 'en-US' -> 'en'."""
    if lang is None:
        return None
    s = str(lang).strip().lower()
    if not s or s in ("auto", "auto-detect", "detect", "none", "default"):
        return None
    if len(s) > 2 and s[2] in ("-", "_"):
        s = s[:2]
    return s


def compute_stable_tentative(history):
    """Word-agreement split of streaming partial transcripts.

    history: the last up to 3 cleaned partial transcripts, oldest -> newest.
    stable: longest common word prefix of ALL of them (i.e. the last 2-3
            transcripts), joined with single spaces.  Word-level comparison
            naturally cuts back to a word boundary, so a half-recognized
            trailing word ("wor" vs "world") stays tentative.
    tentative: the remainder of the newest transcript (its original wording
            and punctuation preserved).

    With only one transcript so far everything is tentative.
    """
    if not history:
        return "", ""
    newest = history[-1].strip()
    if not newest:
        return "", ""
    if len(history) < 2:
        return "", newest
    new_words = newest.split()
    k = len(new_words)
    for prev in history[:-1]:
        pw = prev.split()
        limit = min(k, len(pw))
        j = 0
        while j < limit and pw[j] == new_words[j]:
            j += 1
        k = j
        if k == 0:
            break
    if k == 0:
        return "", newest
    stable = " ".join(new_words[:k])
    if newest.startswith(stable):
        tentative = newest[len(stable):].lstrip()
    else:
        tentative = " ".join(new_words[k:])
    return stable, tentative


# ── Session ──────────────────────────────────────────────────────────


class Session:
    """Audio buffer + partial history for one dictation session."""

    def __init__(self, repo, clean_fillers=True, language=None):
        self.repo = repo
        self.clean_fillers = bool(clean_fillers)
        self.language = language
        self.lock = threading.Lock()
        self.chunks = []          # float32 mono arrays at self.in_sr
        self.in_sr = None         # client's sample rate (first audio message)
        self.total_samples = 0    # in samples at self.in_sr
        self.new_seconds = 0.0    # audio accumulated since last partial attempt
        self.transcripts = deque(maxlen=3)  # last <=3 cleaned partials
        self.started_at = time.time()
        self.partials_sent = 0

    def duration(self):
        with self.lock:
            if not self.in_sr or not self.total_samples:
                return 0.0
            return self.total_samples / float(self.in_sr)

    def append_audio(self, pcm_b64, sample_rate):
        """Decode one base64 float32 LE mono chunk and append it to the buffer.

        Chunks are stored at the session's incoming sample rate; if a chunk
        arrives at a different rate it is resampled to the session rate first.
        Returns the chunk duration in seconds.
        """
        if not isinstance(pcm_b64, str) or not pcm_b64:
            raise ValueError("missing pcm data")
        try:
            sr = int(sample_rate)
        except (TypeError, ValueError):
            raise ValueError(f"invalid sample_rate {sample_rate!r}") from None
        if sr <= 0:
            raise ValueError(f"invalid sample_rate {sample_rate!r}")
        raw = base64.b64decode(pcm_b64)
        if len(raw) % 4 != 0:
            raise ValueError("pcm byte length is not a multiple of 4 (float32)")
        arr = np.frombuffer(raw, dtype="<f4").astype(np.float32, copy=True)
        if arr.size == 0:
            return 0.0
        if not np.isfinite(arr).all():
            arr = np.nan_to_num(arr, copy=False, nan=0.0, posinf=0.0, neginf=0.0)
        with self.lock:
            if self.in_sr is None:
                self.in_sr = sr
            elif self.in_sr != sr:
                from mlx_audio.stt.utils import resample_audio

                arr = np.ascontiguousarray(
                    np.asarray(resample_audio(arr, sr, self.in_sr), dtype=np.float32)
                )
            self.chunks.append(arr)
            self.total_samples += int(arr.size)
            dur = arr.size / float(self.in_sr)
            self.new_seconds += dur
        return dur

    def snapshot(self):
        """(chunks, in_sr, total_samples) copy under the buffer lock."""
        with self.lock:
            return list(self.chunks), self.in_sr, self.total_samples

    def partial_due(self):
        with self.lock:
            if self.new_seconds < PARTIAL_INTERVAL or not self.in_sr:
                return False
            return (self.total_samples / float(self.in_sr)) >= MIN_PARTIAL_SECONDS

    def take_partial_snapshot(self):
        """Snapshot for a partial decode and reset the partial timer."""
        with self.lock:
            chunks = list(self.chunks)
            in_sr = self.in_sr
            total = self.total_samples
            self.new_seconds = 0.0
            return chunks, in_sr, total

    def update_partials(self, newest):
        """Record a cleaned partial transcript; return (stable, tentative)."""
        with self.lock:
            self.transcripts.append(newest)
            history = list(self.transcripts)
            self.partials_sent += 1
        return compute_stable_tentative(history)


def run_partial(session, conn):
    """Decode the whole buffer so far and send a partial update.

    Partial failures are logged and swallowed: sending {"type":"error"} here
    would make the app abort an otherwise healthy recording session.
    """
    chunks, in_sr, total = session.take_partial_snapshot()
    if not chunks or not in_sr or total <= 0:
        return
    dur = total / float(in_sr)
    if dur < MIN_PARTIAL_SECONDS:
        return
    try:
        t0 = time.time()
        with decode_lock:
            target_sr = model_sample_rate(model)
            audio = to_model_audio(chunks, in_sr, target_sr)
            raw = transcribe(audio, language=session.language).strip()
            _clear_mlx_cache()
        cleaned = stt_clean.remove_fillers(raw) if session.clean_fillers else raw
        if not cleaned:
            return  # silence / no speech yet: don't clear the app's preview
        stable, tentative = session.update_partials(cleaned)
        send_json(conn, {"type": "partial", "stable": stable, "tentative": tentative})
        log(
            f"partial: audio={dur:.2f}s decode={time.time() - t0:.2f}s "
            f"chars={len(cleaned)} stable_words={len(stable.split())} "
            f"tentative_words={len(tentative.split())}"
        )
    except OSError:
        pass  # client went away; the read loop will notice EOF
    except Exception as e:  # noqa: BLE001 -- keep the recording alive
        log(f"error: partial decode failed (non-fatal): {e}")


def finalize_session(session):
    """Run the final batch decode over the full buffer.

    Returns (raw, text, error).  error is None on success; on decode failure
    raw/text are "" and error describes the failure.
    """
    chunks, in_sr, total = session.snapshot()
    raw = ""
    if chunks and in_sr and total > 0:
        dur = total / float(in_sr)
        if dur >= MIN_FINAL_SECONDS:
            try:
                with decode_lock:
                    target_sr = model_sample_rate(model)
                    audio = to_model_audio(chunks, in_sr, target_sr)
                    raw = transcribe(audio, language=session.language).strip()
                    _clear_mlx_cache()
            except Exception as e:  # noqa: BLE001 -- reported to the client
                log(f"error: final decode failed: {e}\n{traceback.format_exc()}")
                return "", "", f"final decode failed: {e}"
    text = stt_clean.remove_fillers(raw) if session.clean_fillers else raw
    return raw, text, None


# ── Socket I/O ───────────────────────────────────────────────────────


def send_json(conn, obj):
    """Send one newline-terminated JSON object.  Returns False if the socket
    is gone."""
    try:
        conn.sendall((json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8"))
        return True
    except OSError:
        return False


def _parse_message(line):
    """Parse one JSON line.  Returns a dict; parse failures become
    {"_error": "..."} so the caller can reply with a protocol error."""
    try:
        msg = json.loads(line.decode("utf-8"))
    except Exception as e:  # noqa: BLE001 -- invalid client JSON
        return {"_error": f"invalid JSON: {e}"}
    if not isinstance(msg, dict):
        return {"_error": "message must be a JSON object"}
    return msg


class LineReader:
    """Buffered newline reader over a blocking socket.

    readline() blocks until the next complete line or EOF.  drain() pulls
    whatever is already queued in the socket without blocking, so the audio
    path can consume already-arrived chunks before spending time on a partial
    decode (the app writes chunks on a separate queue and must not pile up).
    """

    def __init__(self, conn):
        self.conn = conn
        self.buf = bytearray()
        self.lines = deque()
        self.eof = False

    def _extract(self):
        while True:
            i = self.buf.find(b"\n")
            if i < 0:
                break
            line = bytes(self.buf[:i])
            del self.buf[: i + 1]
            if line.strip():
                self.lines.append(line)

    def readline(self):
        while True:
            if self.lines:
                return self.lines.popleft()
            if self.eof:
                return None
            try:
                chunk = self.conn.recv(65536)
            except OSError:
                self.eof = True
                return None
            if not chunk:
                self.eof = True
                return None
            self.buf += chunk
            self._extract()

    def drain(self, max_recv=256):
        """Non-blocking: return complete lines already readable (and buffered)."""
        for _ in range(max_recv):
            try:
                readable, _, _ = select.select([self.conn], [], [], 0)
            except (OSError, ValueError):
                self.eof = True
                break
            if not readable:
                break
            try:
                chunk = self.conn.recv(65536)
            except (BlockingIOError, InterruptedError):
                break
            except OSError:
                self.eof = True
                break
            if not chunk:
                self.eof = True
                break
            self.buf += chunk
            self._extract()
        out = []
        while self.lines:
            out.append(self.lines.popleft())
        return out


# ── Session accounting ───────────────────────────────────────────────


def _session_started():
    global active_sessions
    with sessions_lock:
        active_sessions += 1


def _session_ended():
    global active_sessions
    with sessions_lock:
        active_sessions = max(0, active_sessions - 1)


# ── Client handler ───────────────────────────────────────────────────


def handle_client(conn):
    """Serve one persistent dictation connection (protocol in module docstring)."""
    global last_request_time, model_repo

    reader = LineReader(conn)
    pending = deque()
    session = None
    log("client connected")

    try:
        while not shutdown_event.is_set():
            if pending:
                msg = pending.popleft()
            else:
                line = reader.readline()
                if line is None:
                    break
                msg = _parse_message(line)
            last_request_time = time.time()

            if "_error" in msg:
                send_json(conn, {"type": "error", "message": msg["_error"]})
                continue

            cmd = msg.get("cmd")

            if cmd == "audio":
                if session is None:
                    send_json(conn, {"type": "error", "message": "audio received with no active session"})
                    continue
                try:
                    session.append_audio(msg.get("pcm"), msg.get("sample_rate"))
                except Exception as e:  # noqa: BLE001 -- report and keep going
                    log(f"error: bad audio chunk: {e}")
                    send_json(conn, {"type": "error", "message": f"bad audio chunk: {e}"})
                    continue
                if session.partial_due():
                    # Pull already-queued messages first so audio intake keeps up.
                    for raw_line in reader.drain():
                        d = _parse_message(raw_line)
                        if "_error" not in d:
                            pending.append(d)
                    # Consume consecutive queued audio chunks into the buffer.
                    while pending and pending[0].get("cmd") == "audio":
                        m = pending.popleft()
                        try:
                            session.append_audio(m.get("pcm"), m.get("sample_rate"))
                        except Exception as e:  # noqa: BLE001
                            log(f"error: bad queued audio chunk: {e}")
                    # A stop/cancel already queued makes a partial pointless.
                    if not (pending and pending[0].get("cmd") in ("stop", "cancel")):
                        run_partial(session, conn)
                continue

            if cmd == "start":
                if session is not None:
                    log(f"session replaced by new start: audio={session.duration():.1f}s")
                    _session_ended()
                    session = None
                repo = resolve_model(msg.get("model"))
                clean_fillers = msg.get("clean_fillers", True)
                if clean_fillers is None:
                    clean_fillers = True
                language = _normalize_language(msg.get("language"))
                t0 = time.time()
                try:
                    with decode_lock:
                        ensure_model(repo)
                        loaded_repo = model_repo or repo
                        sr = model_sample_rate(model)
                except Exception as e:  # noqa: BLE001 -- reply error, stay alive
                    log(f"error: model load failed for {repo}: {e}\n{traceback.format_exc()}")
                    send_json(conn, {"type": "error", "message": f"model load failed for {repo}: {e}"})
                    continue
                session = Session(loaded_repo, clean_fillers=bool(clean_fillers), language=language)
                _session_started()
                log(
                    f"session start: model={loaded_repo} language={language or 'auto'} "
                    f"clean_fillers={bool(clean_fillers)} (ready in {time.time() - t0:.2f}s)"
                )
                send_json(conn, {
                    "type": "ready",
                    "model": loaded_repo,
                    "sample_rate": sr,
                    "partial_interval": PARTIAL_INTERVAL,
                })
                continue

            if cmd == "stop":
                if session is None:
                    send_json(conn, {"type": "error", "message": "stop received with no active session"})
                    continue
                dur = session.duration()
                raw, text, err = finalize_session(session)
                _session_ended()
                session = None
                if err is not None:
                    log(f"session stop: audio={dur:.1f}s FAILED: {err}")
                    send_json(conn, {"type": "error", "message": err})
                else:
                    log(f"session stop: audio={dur:.1f}s raw_len={len(raw)} text_len={len(text)}")
                    send_json(conn, {"type": "final", "raw": raw, "text": text})
                continue

            if cmd == "cancel":
                if session is not None:
                    log(f"session cancelled: audio={session.duration():.1f}s")
                    _session_ended()
                    session = None
                send_json(conn, {"type": "cancelled"})
                continue

            if cmd == "clean":
                text = msg.get("text")
                if not isinstance(text, str):
                    text = "" if text is None else str(text)
                cleaned = stt_clean.remove_fillers(text)
                log(f"clean: text_len={len(text)} -> {len(cleaned)}")
                send_json(conn, {"type": "cleaned", "text": cleaned})
                continue

            if cmd == "llm_clean":
                text = msg.get("text")
                if not isinstance(text, str):
                    text = "" if text is None else str(text)
                vocab = msg.get("vocab")
                if not isinstance(vocab, list):
                    vocab = None
                t0 = time.time()
                # Dedicated llm_lock (not decode_lock): a multi-second LLM
                # cleanup never blocks partial decodes of another session.
                with llm_lock:
                    try:
                        cleaned = stt_clean.clean_dictation(text, vocab=vocab)
                        err = stt_clean.last_error
                    except Exception as e:  # noqa: BLE001 -- always reply with text
                        log(f"error: llm_clean raised: {e}\n{traceback.format_exc()}")
                        cleaned = stt_clean.remove_fillers(text)
                        err = f"{type(e).__name__}: {e}"
                reply = {"type": "cleaned", "text": cleaned}
                if err:
                    reply["error"] = err
                last_request_time = time.time()
                log(
                    f"llm_clean: text_len={len(text)} -> {len(cleaned)} "
                    f"in {time.time() - t0:.2f}s"
                    + (f" (fallback: {err})" if err else "")
                )
                send_json(conn, reply)
                continue

            send_json(conn, {"type": "error", "message": f"unknown command: {cmd!r}"})

    except Exception as e:  # noqa: BLE001 -- never kill the daemon from one client
        log(f"error: client handler crashed: {e}\n{traceback.format_exc()}")
    finally:
        if session is not None:
            log(f"client disconnected mid-session: audio={session.duration():.1f}s discarded")
            _session_ended()
            session = None
        try:
            conn.close()
        except OSError:
            pass
        log("client disconnected")
        _clear_mlx_cache()


# ── Idle watchdog ────────────────────────────────────────────────────


def idle_watchdog():
    """Background thread (default mode): shut down after IDLE_TIMEOUT seconds
    with no requests and no active dictation session."""
    while not shutdown_event.is_set():
        with sessions_lock:
            active = active_sessions
        if active == 0:
            remaining = IDLE_TIMEOUT - (time.time() - last_request_time)
            if remaining <= 0:
                log(f"idle for {IDLE_TIMEOUT}s, shutting down")
                do_shutdown()
                return
            wait = min(remaining + 0.5, 10)
        else:
            wait = 5
        shutdown_event.wait(wait)


# ── Parent watchdog (managed mode) ───────────────────────────────────


def parent_watchdog():
    """Background thread: shuts down if the parent (Quoth app) dies.

    Mirrors tts_server.py / llm_server.py: in managed mode the daemon is a
    child of the app; if the app crashes we are reparented to launchd and
    shut ourselves down.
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


# ── Main ─────────────────────────────────────────────────────────────


def main():
    global server_socket, managed_mode

    managed_mode = "--managed" in sys.argv[1:]

    os.makedirs(DATA_DIR, exist_ok=True)

    # Exclusive lock -- guarantees at most one daemon runs.  Released
    # automatically on exit (even on crash or SIGKILL).
    lock_fd = open(LOCK_FILE, "w")
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        # Another daemon already holds the lock -- exit cleanly.
        sys.exit(0)

    with open(PID_FILE, "w") as f:
        f.write(str(os.getpid()))

    # Remove stale socket
    try:
        os.unlink(SOCKET_PATH)
    except FileNotFoundError:
        pass

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    # Bind the socket BEFORE loading any model: the app connects immediately
    # after spawning the daemon and waits for "ready" after sending "start".
    # Models load lazily in the start / llm_clean handlers and stay warm.
    server_socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server_socket.bind(SOCKET_PATH)
    server_socket.listen(4)
    server_socket.settimeout(5)

    # Start watchdog
    if managed_mode:
        watchdog = threading.Thread(target=parent_watchdog, daemon=True)
    else:
        watchdog = threading.Thread(target=idle_watchdog, daemon=True)
    watchdog.start()

    mode_str = "managed" if managed_mode else f"idle timeout {IDLE_TIMEOUT}s"
    log(
        f"listening on {SOCKET_PATH} ({mode_str}); default model "
        f"{resolve_model()}; partial interval {PARTIAL_INTERVAL}s"
    )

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
    main()
