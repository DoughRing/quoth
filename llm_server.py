#!/usr/bin/env python3
"""Persistent LLM-cleanup daemon for Speak11.

Keeps an MLX instruct model loaded in memory and serves text-cleanup requests
(the rewrite-for-speech pass in llm_clean.py) over a Unix socket, so the
per-request cost is just generation (~1s) rather than a multi-second model load.

Only the LOCAL (MLX) backend uses this daemon. The ollama backend is plain HTTP
and is called directly from speak.sh, so it needs no daemon.

Two modes (mirrors tts_server.py):
  Default:   started on-demand by speak.sh; auto-shuts down after idle timeout.
  --managed: started by the Settings app; no idle timeout, shuts down when the
             parent process exits (or on SIGTERM).

Protocol: one JSON request line  {"text": "..."}  ->  one JSON response line
  {"status": "ok", "text": "<cleaned>"}   or   {"status": "error", "message": ...}
"""

import fcntl
import json
import os
import signal
import socket
import sys
import threading
import time
import traceback

# Make the sibling llm_clean.py importable regardless of the working directory
# (speak.sh launches this daemon from an arbitrary cwd).
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import llm_clean  # noqa: E402

# ── Paths ────────────────────────────────────────────────────────────

DATA_DIR = os.path.expanduser("~/.local/share/speak11")
SOCKET_PATH = os.path.join(DATA_DIR, "llm.sock")
PID_FILE = os.path.join(DATA_DIR, "llm_server.pid")
LOCK_FILE = os.path.join(DATA_DIR, "llm_server.lock")
LOG_FILE = os.path.join(DATA_DIR, "llm.log")

# Idle timeout in seconds.  The LLM is larger than the TTS model, so default a
# little longer than tts_server.  Override with SPEAK11_LLM_IDLE_TIMEOUT.
IDLE_TIMEOUT = int(os.environ.get("SPEAK11_LLM_IDLE_TIMEOUT", "600"))

# ── Logging ──────────────────────────────────────────────────────────


def log(msg):
    """Append a timestamped line to the LLM daemon log file."""
    try:
        with open(LOG_FILE, "a") as f:
            f.write(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] llm_server: {msg}\n")
    except OSError:
        pass


# ── Globals ──────────────────────────────────────────────────────────

model = None
tokenizer = None
last_request_time = time.time()
server_socket = None
shutdown_event = threading.Event()
managed_mode = False
# MLX generation is not safe to run concurrently on one model — serialize.
generation_lock = threading.Lock()

# ── Model ────────────────────────────────────────────────────────────


def load_model():
    """Load the MLX instruct model into memory (slow — done once)."""
    global model, tokenizer
    model_id = os.environ.get("LLM_MODEL", llm_clean.DEFAULT_MODEL)
    log(f"loading LLM {model_id}")
    model, tokenizer = llm_clean.load_local_model(model_id)
    log("LLM loaded")


def warmup():
    """Run one tiny cleanup so the first real request doesn't pay kernel
    compilation latency."""
    try:
        log("warming up")
        llm_clean.clean("Warm up.", model=model, tokenizer=tokenizer)
        log("warm")
    except Exception as e:  # noqa: BLE001 — warmup is best-effort
        log(f"warmup failed (non-fatal): {e}")


# ── Client handler ───────────────────────────────────────────────────


def handle_client(conn):
    """Read one JSON request, clean the text, send one JSON response."""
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
        log(f"request: text_len={len(text)}")

        with generation_lock:
            cleaned = llm_clean.clean(text, model=model, tokenizer=tokenizer)

        response = json.dumps({"status": "ok", "text": cleaned})
        conn.sendall((response + "\n").encode("utf-8"))
        log(f"response: text_len={len(cleaned)}")

    except Exception as e:  # noqa: BLE001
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
        # Release MLX metal buffers after the response is sent so back-to-back
        # requests don't pay gc overhead mid-generation.
        try:
            import gc

            import mlx.core as mx

            gc.collect()
            mx.clear_cache()
        except Exception:  # noqa: BLE001
            pass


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
    """Background thread: shuts down if the parent (Settings app) dies."""
    parent_pid = os.getppid()
    if parent_pid <= 1:
        log("already orphaned at startup, shutting down")
        do_shutdown()
        return
    log(f"parent watchdog started (parent pid={parent_pid})")
    while not shutdown_event.is_set():
        if os.getppid() != parent_pid:
            log(f"parent died (was {parent_pid}), shutting down")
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

    # Acquire exclusive lock — guarantees at most one daemon runs.  Released
    # automatically on exit (even on crash or SIGKILL).
    lock_fd = open(LOCK_FILE, "w")
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        # Another daemon already holds the lock — exit cleanly.
        sys.exit(0)

    with open(PID_FILE, "w") as f:
        f.write(str(os.getpid()))

    # Remove stale socket
    try:
        os.unlink(SOCKET_PATH)
    except FileNotFoundError:
        pass

    # Signal handlers for clean shutdown
    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    # Load model (slow — speak.sh waits for the socket to appear)
    load_model()
    warmup()

    # Start watchdog
    if managed_mode:
        watchdog = threading.Thread(target=parent_watchdog, daemon=True)
    else:
        watchdog = threading.Thread(target=idle_watchdog, daemon=True)
    watchdog.start()

    # Create socket — its appearance signals readiness to speak.sh.
    server_socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server_socket.bind(SOCKET_PATH)
    server_socket.listen(2)
    server_socket.settimeout(5)

    mode_str = "managed" if managed_mode else f"idle timeout {IDLE_TIMEOUT}s"
    log(f"listening on {SOCKET_PATH} ({mode_str})")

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
