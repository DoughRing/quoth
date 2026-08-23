#!/bin/bash
# speak.sh — Quoth for macOS
# Select text in any app, press your hotkey, hear it spoken.
#
# Supports three backend modes:
#   - elevenlabs  — cloud API (requires API key)
#   - local       — mlx-audio / Kokoro (runs on Apple Silicon)
#   - auto        — tries ElevenLabs first, falls back to local silently
#
# Requirements: afplay (built into macOS), curl (for ElevenLabs),
#   venv python at ~/.local/share/quoth/venv (installed by install.command)

# ── Configuration ──────────────────────────────────────────────────

# Save env vars before sourcing config (source overwrites same-named vars).
_ENV_TTS_BACKEND="${TTS_BACKEND:-}"
_ENV_TTS_BACKENDS_INSTALLED="${TTS_BACKENDS_INSTALLED:-}"
_ENV_LOCAL_VOICE="${LOCAL_VOICE:-}"
_ENV_LOCAL_SPEED="${LOCAL_SPEED:-}"
_ENV_SPEED="${SPEED:-}"
_ENV_SENTENCE_PAUSE="${SENTENCE_PAUSE:-}"
_ENV_LLM_CLEANUP="${LLM_CLEANUP:-}"
_ENV_LLM_BACKEND="${LLM_BACKEND:-}"

# Load settings written by the menu bar settings app.
_CONFIG="$HOME/.config/quoth/config"
[ -f "$_CONFIG" ] && source "$_CONFIG"

# Priority: environment variable > config file > hardcoded default.
TTS_BACKEND="${_ENV_TTS_BACKEND:-${TTS_BACKEND:-auto}}"
TTS_BACKENDS_INSTALLED="${_ENV_TTS_BACKENDS_INSTALLED:-${TTS_BACKENDS_INSTALLED:-elevenlabs}}"
LOCAL_VOICE="${_ENV_LOCAL_VOICE:-${LOCAL_VOICE:-bf_lily}}"

# ElevenLabs settings (loaded when needed — both "elevenlabs" and "auto" modes)
if [ "$TTS_BACKEND" = "elevenlabs" ] || [ "$TTS_BACKEND" = "auto" ]; then
    ELEVENLABS_API_KEY="${ELEVENLABS_API_KEY:-$(security find-generic-password -a "quoth" -s "quoth-api-key" -w 2>/dev/null)}"
    VOICE_ID="${ELEVENLABS_VOICE_ID:-${VOICE_ID:-pFZP5JQG7iQjIQuC4Bku}}"
    MODEL_ID="${ELEVENLABS_MODEL_ID:-${MODEL_ID:-eleven_flash_v2_5}}"
    STABILITY="${STABILITY:-0.5}"
    SIMILARITY_BOOST="${SIMILARITY_BOOST:-0.75}"
    STYLE="${STYLE:-0.0}"
    USE_SPEAKER_BOOST="${USE_SPEAKER_BOOST:-true}"
fi

SPEED="${_ENV_SPEED:-${SPEED:-1.0}}"
LOCAL_SPEED="${_ENV_LOCAL_SPEED:-${LOCAL_SPEED:-1.0}}"
SENTENCE_PAUSE="${_ENV_SENTENCE_PAUSE:-${SENTENCE_PAUSE:-400}}"

# LLM cleanup pass (optional second pass after normalize.py).
LLM_CLEANUP="${_ENV_LLM_CLEANUP:-${LLM_CLEANUP:-off}}"
LLM_BACKEND="${_ENV_LLM_BACKEND:-${LLM_BACKEND:-local}}"

# ── Validate numeric config values ───────────────────────────────
# Prevents malformed JSON if config is manually edited with bad values.
_validate_num() { [[ "$2" =~ ^[0-9]*\.?[0-9]+$ ]] && echo "$2" || echo "$3"; }
SPEED=$(_validate_num SPEED "$SPEED" "1.0")
LOCAL_SPEED=$(_validate_num LOCAL_SPEED "$LOCAL_SPEED" "1.0")
SENTENCE_PAUSE=$(_validate_num SENTENCE_PAUSE "$SENTENCE_PAUSE" "400")
if [ "$TTS_BACKEND" = "elevenlabs" ] || [ "$TTS_BACKEND" = "auto" ]; then
    STABILITY=$(_validate_num STABILITY "$STABILITY" "0.5")
    SIMILARITY_BOOST=$(_validate_num SIMILARITY_BOOST "$SIMILARITY_BOOST" "0.75")
    STYLE=$(_validate_num STYLE "$STYLE" "0.0")
    case "$USE_SPEAKER_BOOST" in true|false) ;; *) USE_SPEAKER_BOOST="true" ;; esac
fi

# ── Auto-mode resolution ──────────────────────────────────────────
# Must run before preflight checks so the python3 guard knows the
# resolved backend (auto → local when there is no API key).
if [ "$TTS_BACKEND" = "auto" ]; then
    TTS_BACKENDS_INSTALLED="both"  # auto always enables fallback
    if [ -z "$ELEVENLABS_API_KEY" ]; then
        # No API key available — go straight to local TTS
        TTS_BACKEND="local"
    fi
fi

# ── Toggle: stop playback if already running ───────────────────────
PID_FILE="${TMPDIR:-/tmp}/quoth_tts.pid"
# Voice Mixer previews speak a throwaway sample; keep them off the real resume
# state so a later position-aware respeak doesn't resume the preview sentence.
if [ -n "${QUOTH_PREVIEW:-}" ]; then
    TEXT_FILE="${TMPDIR:-/tmp}/quoth_preview_text"
    STATUS_FILE="${TMPDIR:-/tmp}/quoth_preview_status"
else
    TEXT_FILE="${TMPDIR:-/tmp}/quoth_text"
    STATUS_FILE="${TMPDIR:-/tmp}/quoth_status"
fi
# PID of the quoth-audio play-queue process, so the app can signal it (SIGUSR1)
# to pause/resume without going through this bash wrapper.
_PLAYER_PID_FILE="${TMPDIR:-/tmp}/quoth_player.pid"
if [ -f "$PID_FILE" ]; then
    OLD_PID=$(cat "$PID_FILE" 2>/dev/null)
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
        # Kill children first (curl, python, afplay) so bash can handle SIGTERM
        pkill -P "$OLD_PID" 2>/dev/null
        kill "$OLD_PID" 2>/dev/null
        # Wait for process to die (up to 0.5s, checking every 50ms)
        for _i in 1 2 3 4 5 6 7 8 9 10; do
            kill -0 "$OLD_PID" 2>/dev/null || break
            sleep 0.05
        done
        # Force-kill if still alive (e.g. stuck in subprocess)
        kill -0 "$OLD_PID" 2>/dev/null && kill -9 "$OLD_PID" 2>/dev/null
        # Only remove PID file if it still belongs to the process we killed
        # (a new instance may have started and written its PID while we waited)
        [ -f "$PID_FILE" ] && [ "$(cat "$PID_FILE" 2>/dev/null)" = "$OLD_PID" ] && rm -f "$PID_FILE"
        exit 0
    fi
    rm -f "$PID_FILE"  # stale PID, clean up and continue
fi

# ── Read selected text ─────────────────────────────────────────────
# Force a UTF-8 character type so pbpaste keeps non-ASCII text (ß, umlauts,
# accents, CJK).  GUI-launched apps often have no LANG, making pbpaste fall back
# to ASCII and drop them.  (The app also passes LC_CTYPE=UTF-8 to this process.)
export LC_CTYPE="${LC_CTYPE:-UTF-8}"

if [ -t 0 ]; then
    TEXT=$(pbpaste 2>/dev/null)
else
    TEXT=$(cat /dev/stdin)
    # Bash 3.2: ${TEXT//[[:space:]]/} is O(n^2) — use regex match instead
    if ! [[ "$TEXT" =~ [^[:space:]] ]]; then
        TEXT=$(pbpaste 2>/dev/null)
    fi
fi

if ! [[ "$TEXT" =~ [^[:space:]] ]]; then
    exit 0
fi

# Strip invalid Unicode (unpaired surrogates from PDFs, etc.)
TEXT=$(printf '%s' "$TEXT" | iconv -f UTF-8 -t UTF-8//IGNORE)

# ── Normalize clipboard/PDF text for TTS ──────────────────────────
# Cleans artifacts from PDF copy-paste so TTS engines read text naturally.
# Uses normalize.py (venv python + ftfy); falls back to bash sed if absent.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENV_PYTHON="${VENV_PYTHON:-$HOME/.local/share/quoth/venv/bin/python3}"
normalize_text() {
    local result
    if [ -x "$VENV_PYTHON" ] && \
       result=$(printf '%s' "$1" | "$VENV_PYTHON" "$SCRIPT_DIR/normalize.py" 2>/dev/null); then
        printf '%s' "$result"
    else
        # Python unavailable -- bash-only fallback: rejoin hyphenated line-end splits
        printf '%s' "$1" | sed -e '/-$/{' -e 'N' -e 's/-\n//' -e '}'
    fi
}

# ── LLM cleanup pass (optional, runs after normalize.py) ───────────
# A second, model-based pass that rewrites whatever still would not sound
# right when spoken (leftover symbols, math, citations) into natural speech.
# Gated by LLM_CLEANUP; on ANY failure it returns the normalize.py text so
# audio always plays.  Local backend uses a warm daemon (llm_server.py);
# the ollama backend calls its HTTP API directly (no daemon).
LLM_SOCK="${LLM_SOCK:-$HOME/.local/share/quoth/llm.sock}"
LLM_LOG="$HOME/.local/share/quoth/llm.log"

# Export only the LLM_* config that is actually set, so the python helpers see
# it without clobbering their built-in defaults with an empty string.
for _v in LLM_BACKEND LLM_MODEL OLLAMA_HOST OLLAMA_MODEL LLM_TEMP LLM_TIMEOUT \
          LLM_MAX_TOKENS LLM_MIN_RATIO LLM_MAX_RATIO; do
    [ -n "${!_v:-}" ] && export "$_v"
done

# Start the LLM daemon if not already running.  It uses flock internally, so a
# second daemon exits immediately and we wait for the first one's socket.
start_llm_daemon() {
    local PY="$1" pid i=0
    "$PY" "$SCRIPT_DIR/llm_server.py" </dev/null >> "$LLM_LOG" 2>&1 &
    pid=$!
    while [ $i -lt 120 ]; do
        [ -S "$LLM_SOCK" ] && return 0
        if ! kill -0 "$pid" 2>/dev/null; then
            wait "$pid" 2>/dev/null
            if [ $? -eq 0 ]; then
                while [ $i -lt 120 ]; do
                    [ -S "$LLM_SOCK" ] && return 0
                    sleep 0.5; i=$((i + 1))
                done
            fi
            return 1
        fi
        sleep 0.5; i=$((i + 1))
    done
    return 1
}

# Send text to the LLM daemon; prints cleaned text, or nothing on failure.
# The python client builds the JSON request itself (no bash json_encode dep).
llm_daemon_request() {
    "$VENV_PYTHON" -c '
import socket, sys, json
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(float(sys.argv[3]))
s.connect(sys.argv[1])
s.sendall(json.dumps({"text": sys.argv[2]}).encode() + b"\n")
d = b""
while True:
    c = s.recv(65536)
    if not c:
        break
    d += c
    if b"\n" in d:
        break
s.close()
r = json.loads(d.decode())
sys.stdout.write(r.get("text", "") if r.get("status") == "ok" else "")
' "$LLM_SOCK" "$1" "${LLM_REQUEST_TIMEOUT:-120}" 2>> "$LLM_LOG"
}

llm_clean_text() {
    # Disabled, no venv, or blank input → pass the text straight through.
    case "$LLM_CLEANUP" in on | 1 | true | yes) ;; *) printf '%s' "$1"; return 0 ;; esac
    [ -x "$VENV_PYTHON" ] || { printf '%s' "$1"; return 0; }
    [[ "$1" =~ [^[:space:]] ]] || { printf '%s' "$1"; return 0; }

    local cleaned=""
    if [ "$LLM_BACKEND" = "ollama" ]; then
        cleaned=$(printf '%s' "$1" | "$VENV_PYTHON" "$SCRIPT_DIR/llm_clean.py" 2>> "$LLM_LOG")
    else
        [ -S "$LLM_SOCK" ] || start_llm_daemon "$VENV_PYTHON" 2>> "$LLM_LOG"
        [ -S "$LLM_SOCK" ] && cleaned=$(llm_daemon_request "$1")
        # Daemon unavailable → cold one-shot fallback (loads the model directly).
        [[ "$cleaned" =~ [^[:space:]] ]] || \
            cleaned=$(printf '%s' "$1" | "$VENV_PYTHON" "$SCRIPT_DIR/llm_clean.py" 2>> "$LLM_LOG")
    fi
    # Any failure leaves cleaned blank → keep the normalized text.
    if [[ "$cleaned" =~ [^[:space:]] ]]; then printf '%s' "$cleaned"; else printf '%s' "$1"; fi
}

TEXT=$(normalize_text "$TEXT")
TEXT=$(llm_clean_text "$TEXT")
# ── Locate quoth-audio CLI ──────────────────────────────────────
# Used for both the mute check (below) and the audio queue player (later).
_AUDIO_TOOL="$SCRIPT_DIR/quoth-audio"
[ -x "$_AUDIO_TOOL" ] || _AUDIO_TOOL="$HOME/.local/bin/quoth-audio"

# ── Mute check ────────────────────────────────────────────────────
# When launched from Quoth.app, the mute check is done in-process via
# CoreAudio (microseconds). QUOTH_MUTE_CHECKED=1 signals this.
# Standalone: quoth-audio CLI (35ms) or osascript fallback (80-500ms).
if [ "${QUOTH_MUTE_CHECKED:-}" != "1" ]; then
    if [ -x "$_AUDIO_TOOL" ]; then
        _is_muted() { "$_AUDIO_TOOL" is-muted; }
        _unmute()   { "$_AUDIO_TOOL" unmute 2>/dev/null; }
    else
        _is_muted() { osascript -e 'output muted of (get volume settings)' 2>/dev/null | grep -q 'true'; }
        _unmute()   { osascript -e 'set volume without output muted' 2>/dev/null; }
    fi
    if _is_muted; then
        mute_result=$(osascript -e 'button returned of (display dialog "Your Mac is muted." with title "Quoth" buttons {"Cancel", "Unmute & Play"} default button "Unmute & Play" with icon caution)' 2>/dev/null) || exit 0
        if [ "$mute_result" = "Unmute & Play" ]; then
            _unmute
        fi
    fi
fi

# Save text for live settings preview (position-aware respeak)
printf '%s' "$TEXT" > "$TEXT_FILE"
# Clear any leftover progress/player state from a previous run so the menu-bar
# app shows 0% (not stale progress) until the first sentence actually plays.
rm -f "$STATUS_FILE" "$_PLAYER_PID_FILE"

# ── Preflight checks ───────────────────────────────────────────────
if [ "$TTS_BACKEND" = "elevenlabs" ]; then
    if [ -z "$ELEVENLABS_API_KEY" ]; then
        osascript -e 'display dialog "ElevenLabs API key not found." & return & return & "Run install.command to store your key, or set the ELEVENLABS_API_KEY environment variable." with title "Quoth" buttons {"OK"} default button "OK" with icon caution'
        exit 1
    fi
fi

# VENV_PYTHON is used for sentence splitting and normalization;
# split_sentences falls back to unsplit text if the venv is missing.

# ── Shared state ─────────────────────────────────────────────────
TMP_FILE=""
TMP_DIR=""
PLAY_PID=""
_CURL_PID=""
_DAEMON_PID=""
_PREV_TMP_FILE=""
_PREV_TMP_DIR=""
_AUDIO_PLAYER_PID=""
_AUDIO_PLAYING=false

# Write our PID so the toggle can kill the entire process (not just afplay).
echo "$$" > "$PID_FILE"

cleanup() {
    set +e  # bash 3.2: trap failures override exit code under set -e
    # Kill all child processes (afplay, curl, python subprocesses)
    [ -n "$_CURL_PID" ] && kill "$_CURL_PID" 2>/dev/null
    # Daemon request/direct fallback runs in a subshell — kill its children
    # (python3) first, then the subshell itself.
    [ -n "$_DAEMON_PID" ] && { pkill -P "$_DAEMON_PID" 2>/dev/null; kill "$_DAEMON_PID" 2>/dev/null; }
    [ -n "$PLAY_PID" ] && kill "$PLAY_PID" 2>/dev/null
    # Stop audio queue player (FIFOs already unlinked; close FDs to signal EOF)
    [ -n "$_AUDIO_PLAYER_PID" ] && kill "$_AUDIO_PLAYER_PID" 2>/dev/null
    exec 7>&- 2>/dev/null; exec 8<&- 2>/dev/null
    pkill -P $$ 2>/dev/null
    rm -f "$_PLAYER_PID_FILE"
    rm -f "$TMP_FILE" "$_PREV_TMP_FILE" "${TMP_FILE}.code"
    [ -n "$TMP_DIR" ] && rm -rf "$TMP_DIR"
    [ -n "$_PREV_TMP_DIR" ] && rm -rf "$_PREV_TMP_DIR"
    # Only remove PID file if it's ours (another instance may have overwritten it)
    [ -f "$PID_FILE" ] && [ "$(cat "$PID_FILE" 2>/dev/null)" = "$$" ] && rm -f "$PID_FILE"
}
# EXIT: clean up on normal exit. INT/TERM: clean up AND exit immediately
# (without `exit`, bash resumes after the trap handler → script keeps running).
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

# Trace helper: high-resolution timestamp to stderr when QUOTH_TRACE is set.
_trace() {
    [ -n "$QUOTH_TRACE" ] || return 0
    printf 'TRACE %-16s %s\n' "$1" \
        "$(/usr/bin/perl -MTime::HiRes=time -e 'printf "%.3f", time')" >&2
}

# ── Sentence splitter ────────────────────────────────────────────
# Split text into sentences for streaming playback.
split_sentences() {
    [ -x "$VENV_PYTHON" ] && "$VENV_PYTHON" -c "
import re, sys
text = sys.stdin.read().rstrip('\n')
try:
    import pysbd
    seg = pysbd.Segmenter(language='en', clean=False)
    parts = seg.segment(text)
except ImportError:
    # Protect common abbreviations: replace their period with a placeholder
    # so the sentence-boundary regex does not split on them.
    _ABR = re.compile(r'\b(Mr|Mrs|Ms|Dr|Prof|Sr|Jr|St|vs|etc)\. ')
    _p = _ABR.sub(lambda m: m.group(1) + '\x00 ', text)
    _p = re.sub(r'\b([A-Z])\. ', lambda m: m.group(1) + '\x00 ', _p)
    parts = [p.replace('\x00', '.') for p in re.split(r'(?<=[.!?])\s+', _p)]
pos = 0
for p in parts:
    p = p.strip()
    if not p:
        continue
    idx = text.find(p, pos)
    if idx == -1:
        idx = pos
    print(f'{idx}\t{len(p)}\t{p}')
    pos = idx + len(p)
" <<< "$1" 2>/dev/null || printf '0\t%d\t%s\n' "${#1}" "$1"
}

# ── Local TTS helper ────────────────────────────────────────────
# Generates audio using mlx-audio / Kokoro. Sets TMP_FILE on success.
# Returns 0 on success, 1 on failure.
#
# Uses a persistent TTS daemon (tts_server.py) that keeps the model in
# memory for near-instant response.  Falls back to direct invocation if
# the daemon is unavailable.

LOG_FILE="$HOME/.local/share/quoth/tts.log"
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null
TTS_SOCK="${TTS_SOCK:-$HOME/.local/share/quoth/tts.sock}"
# Written by tts_server.py when it refuses to start (e.g. its Kokoro patches
# no longer apply to the installed mlx-audio).  Lets the failure dialog name
# the real cause instead of guessing.
TTS_FATAL_FILE="${TTS_FATAL_FILE:-$HOME/.local/share/quoth/tts_fatal}"

# Start the TTS daemon if not already running.
# The daemon uses flock internally — if another daemon is already running,
# the new process exits immediately (code 0) and we wait for the existing
# daemon's socket instead.
start_tts_daemon() {
    local PY="$1"
    "$PY" "$SCRIPT_DIR/tts_server.py" </dev/null >> "$LOG_FILE" 2>&1 &
    local daemon_pid=$!
    # Wait for socket to appear (model loading can take 5-30s)
    local i=0
    while [ $i -lt 60 ]; do
        [ -S "$TTS_SOCK" ] && return 0
        if ! kill -0 "$daemon_pid" 2>/dev/null; then
            # Our daemon exited.  Two possibilities:
            #  a) Lock conflict — another daemon is running (exit 0).
            #     Its socket may not exist yet (still loading model).
            #  b) Real error (exit non-zero) — no daemon available.
            wait "$daemon_pid" 2>/dev/null
            local daemon_exit=$?
            if [ "$daemon_exit" -eq 0 ]; then
                # Lock conflict: wait for the other daemon's socket.
                while [ $i -lt 60 ]; do
                    [ -S "$TTS_SOCK" ] && return 0
                    sleep 0.5
                    i=$((i + 1))
                done
            fi
            return 1
        fi
        sleep 0.5
        i=$((i + 1))
    done
    return 1  # timed out
}

# Send a TTS request to the daemon.  Prints audio file path on stdout.
tts_daemon_request() {
    local text_json voice="${_VOICE:-bf_lily}" speed="${_SPEED:-1.00}" lang="${_LANG:-b}"
    text_json=$(json_encode "$TEXT")
    local req="{\"text\":${text_json},\"voice\":\"${voice}\",\"speed\":\"${speed}\",\"lang_code\":\"${lang}\"}"
    # nc -U on macOS silently drops responses from Unix sockets.
    # Use a python one-liner for reliable socket I/O (one fork, same as nc).
    local resp
    resp=$("$VENV_PYTHON" -c "
import socket,sys
s=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM)
s.settimeout(120)
s.connect(sys.argv[1])
s.sendall(sys.argv[2].encode()+b'\n')
d=b''
while True:
    c=s.recv(4096)
    if not c:break
    d+=c
    if b'\n' in d:break
s.close()
sys.stdout.write(d.decode().strip())
" "$_SOCK" "$req" 2>/dev/null) || return 1
    # Parse audio_file from JSON response with bash string ops.
    # Python json.dumps adds a space after ":", so strip it.
    local audio_file="${resp#*\"audio_file\":}"
    audio_file="${audio_file# }"
    audio_file="${audio_file#\"}"
    audio_file="${audio_file%%\"*}"
    if [ -n "$audio_file" ] && [ -f "$audio_file" ]; then
        printf '%s' "$audio_file"
    else
        local msg="${resp#*\"message\":}"
        msg="${msg# }"
        msg="${msg#\"}"
        msg="${msg%%\"*}"
        printf '%s\n' "${msg:-daemon error}" >&2
        return 1
    fi
}

run_local_tts() {
    local PY="${VENV_PYTHON}"
    if [ ! -x "$PY" ]; then
        echo "venv python not found at $PY" >> "$LOG_FILE" 2>/dev/null
        return 1
    fi
    {
        printf "\n[%s] run_local_tts\n" "$(date '+%Y-%m-%d %H:%M:%S')"
        echo "PY=$PY  VOICE=${LOCAL_VOICE:-bf_lily}  SPEED=$LOCAL_SPEED"
    } >> "$LOG_FILE" 2>/dev/null

    # Run a daemon request in background so `wait` is interruptible by SIGTERM
    # (same pattern as curl — bash 3.2 defers signals during foreground $()).
    # Sets caller's `audio_file` on success via dynamic scoping.
    _daemon_request_bg() {
        local _req_out
        _req_out=$(mktemp "${TMPDIR:-/tmp/}quoth_req_XXXXXXXXXX") || return 1
        _SOCK="$TTS_SOCK" _VOICE="${LOCAL_VOICE:-bf_lily}" \
            _SPEED="$LOCAL_SPEED" _LANG="${LOCAL_VOICE:0:1}" \
            tts_daemon_request > "$_req_out" 2>> "$LOG_FILE" &
        _DAEMON_PID=$!
        wait "$_DAEMON_PID" 2>/dev/null
        [ $? -eq 0 ] && audio_file=$(cat "$_req_out" 2>/dev/null)
        _DAEMON_PID=""
        rm -f "$_req_out"
    }

    local audio_file=""

    # Attempt 1: connect to existing daemon
    if [ -S "$TTS_SOCK" ]; then
        _daemon_request_bg
    fi

    # Attempt 2: start daemon and retry
    if [ -z "$audio_file" ] || [ ! -s "$audio_file" ]; then
        if start_tts_daemon "$PY" 2>> "$LOG_FILE"; then
            _daemon_request_bg
        fi
    fi

    # Success via daemon
    if [ -n "$audio_file" ] && [ -s "$audio_file" ]; then
        TMP_FILE="$audio_file"
        TMP_DIR="$(dirname "$audio_file")"
        echo "daemon: $audio_file" >> "$LOG_FILE" 2>/dev/null
        return 0
    fi

    # Fallback: one-shot invocation (cold start, slow but reliable).
    # Goes through tts_server.py --oneshot, NOT `python -m
    # mlx_audio.tts.generate`, so this path gets the same patched Kokoro as
    # the daemon: the SineGen crash fix and Voice Mixer blend support.  Raw
    # mlx-audio would run unpatched and could drop sentences in silence.
    echo "daemon unavailable, falling back to one-shot invocation" >> "$LOG_FILE" 2>/dev/null
    TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp/}quoth_tts_XXXXXXXXXX")
    TMP_FILE="$TMP_DIR/quoth.wav"
    printf '%s' "$TEXT" | "$PY" "$SCRIPT_DIR/tts_server.py" --oneshot \
        --voice "${LOCAL_VOICE:-bf_lily}" \
        --speed "$LOCAL_SPEED" \
        --lang_code "${LOCAL_VOICE:0:1}" \
        --out "$TMP_FILE" >> "$LOG_FILE" 2>&1 &
    _DAEMON_PID=$!
    wait "$_DAEMON_PID" 2>/dev/null
    _DAEMON_PID=""
    [ -s "$TMP_FILE" ]
}

# ── Play audio helper ──────────────────────────────────────────
# Starts playback in the background. Call wait_audio before the next play_audio.
# This overlap lets the next sentence generate while the current one plays.
play_audio() {
    local _epoch_int=$(( ${_BASE_EPOCH%%.*} + SECONDS - _BASE_SECONDS ))
    local _epoch="${_epoch_int}.${_BASE_EPOCH#*.}"
    if [ -n "$_AUDIO_PLAYER_PID" ]; then
        # Fast path: queue player (near-zero inter-sentence gap + configurable pause)
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$TMP_FILE" "$_epoch" "${1:-0}" "${2:-0}" "$STATUS_FILE" "${3:-0}" >&7
        read -r _duration <&8   # blocks ~1ms (duration line)
        _AUDIO_PLAYING=true
    else
        # Fallback: afplay (when quoth-audio is unavailable)
        local duration
        if [[ "$TMP_FILE" == *.wav ]]; then
            duration=$(wav_duration "$TMP_FILE" 2>/dev/null)
        fi
        [ -z "$duration" ] && duration=$(afinfo "$TMP_FILE" 2>/dev/null | awk '/estimated duration/{print $3}')
        printf '%s\n%s\n%s\n%s\n' "$_epoch" "${duration:-0}" "${1:-0}" "${2:-0}" > "$STATUS_FILE"
        afplay "$TMP_FILE" &
        PLAY_PID=$!
    fi
}

wait_audio() {
    if [ -n "$_AUDIO_PLAYER_PID" ]; then
        $_AUDIO_PLAYING || return 0
        read -r _done_signal <&8   # blocks until "DONE"
        _AUDIO_PLAYING=false
    elif [ -n "$PLAY_PID" ]; then
        wait "$PLAY_PID" 2>/dev/null || true
        PLAY_PID=""
    fi
}

# ── JSON encoding (pure bash — no fork) ──────────────────────────
json_encode() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '"%s"' "$s"
}

# ── WAV duration from file size (no afinfo/bc fork) ──────────────
# Kokoro outputs 24kHz mono 16-bit WAV: bytes_per_sec = 48000.
wav_duration() {
    local bytes
    bytes=$(stat -f%z "$1" 2>/dev/null) || return 1
    local ms=$(( (bytes - 44) * 1000 / 48000 ))
    printf '%d.%03d' "$((ms / 1000))" "$((ms % 1000))"
}

# ── ElevenLabs single-sentence helper ─────────────────────────────
# Sends one sentence to the ElevenLabs API. Sets TMP_FILE on success.
# Returns 0 on success, 1 on failure. Sets HTTP_CODE and CURL_EXIT.
#
# curl runs in the background so that SIGTERM can interrupt the `wait`
# immediately — bash 3.2 cannot handle signals while a foreground
# command substitution ($()) is running.
run_elevenlabs_tts() {
    local sentence="$1"
    JSON_TEXT=$(json_encode "$sentence")
    if [ -z "$JSON_TEXT" ]; then
        return 1
    fi

    TMP_FILE=$(mktemp "${TMPDIR:-/tmp/}quoth_tts_XXXXXXXXXX")
    [ -z "$TMP_FILE" ] || [ ! -f "$TMP_FILE" ] && return 1

    local code_file="${TMP_FILE}.code"
    curl -s -w "%{http_code}" \
        --max-time 30 \
        -o "$TMP_FILE" \
        -X POST \
        "https://api.elevenlabs.io/v1/text-to-speech/${VOICE_ID}/stream" \
        -H "xi-api-key: ${ELEVENLABS_API_KEY}" \
        -H "Content-Type: application/json" \
        -d "{
            \"text\": ${JSON_TEXT},
            \"model_id\": \"${MODEL_ID}\",
            \"voice_settings\": {
                \"stability\": ${STABILITY},
                \"similarity_boost\": ${SIMILARITY_BOOST},
                \"style\": ${STYLE},
                \"use_speaker_boost\": ${USE_SPEAKER_BOOST},
                \"speed\": ${SPEED}
            }
        }" > "$code_file" &
    _CURL_PID=$!
    wait "$_CURL_PID" 2>/dev/null
    CURL_EXIT=$?
    _CURL_PID=""
    HTTP_CODE=$(cat "$code_file" 2>/dev/null)
    rm -f "$code_file"
    [ $CURL_EXIT -eq 0 ] && [ "$HTTP_CODE" = "200" ] && [ -s "$TMP_FILE" ]
}

# ── Generate and play audio (sentence by sentence) ───────────────
# Split text into sentences so:
#   - Local: first sentence plays quickly (avoids long phonemization)
#   - Cloud: only played sentences are billed (cancel saves credits)
_SENTENCES=$(split_sentences "$TEXT")

# Cache epoch once so play_audio doesn't fork perl on every sentence.
# play_audio uses: _BASE_EPOCH + (SECONDS - _BASE_SECONDS)
_BASE_EPOCH=$(/usr/bin/perl -MTime::HiRes=time -e 'printf "%.3f", time')
_BASE_SECONDS=$SECONDS

# Start persistent audio queue player (eliminates ~1s afplay overhead per sentence).
# Falls back to afplay if quoth-audio is unavailable or QUOTH_NO_QUEUE_PLAYER is set.
if [ -x "$_AUDIO_TOOL" ] && [ -z "$QUOTH_NO_QUEUE_PLAYER" ]; then
    _AUDIO_IN="${TMPDIR:-/tmp}/quoth_ain_$$"
    _AUDIO_OUT="${TMPDIR:-/tmp}/quoth_aout_$$"
    mkfifo "$_AUDIO_IN" "$_AUDIO_OUT"
    "$_AUDIO_TOOL" play-queue < "$_AUDIO_IN" > "$_AUDIO_OUT" &
    _AUDIO_PLAYER_PID=$!
    echo "$_AUDIO_PLAYER_PID" > "$_PLAYER_PID_FILE"  # let the app signal pause/resume
    exec 7>"$_AUDIO_IN"   # write file paths here
    exec 8<"$_AUDIO_OUT"  # read duration + DONE here
    rm -f "$_AUDIO_IN" "$_AUDIO_OUT"  # safe: open FDs keep pipes alive after unlink
fi

# Compute effective inter-sentence pause (scales inversely with speed).
if [ "$TTS_BACKEND" = "local" ]; then
    _EFF_SPEED="$LOCAL_SPEED"
else
    _EFF_SPEED="$SPEED"
fi
_PAUSE_MS=$(/usr/bin/perl -e "printf '%d', $SENTENCE_PAUSE / $_EFF_SPEED")

if [ "$TTS_BACKEND" = "local" ]; then
    # ── Local TTS (mlx-audio / Kokoro) ───────────────────────────
    # Pipeline: generate next sentence while the current one plays,
    # so there is no audible gap between sentences.
    _SAVED_TEXT="$TEXT"
    _FIRST=true
    while IFS=$'\t' read -r _OFFSET _SENT_LEN _SENTENCE; do
        [ -z "$_SENTENCE" ] && continue
        TEXT="$_SENTENCE"
        _trace "gen_start"
        run_local_tts
        _ok=$?
        _trace "gen_done"
        if $_FIRST && [ $_ok -ne 0 ]; then
            # tts_server.py leaves a reason behind when it refuses to start;
            # show it rather than a generic "re-run the installer".
            _fatal=""
            if [ -s "$TTS_FATAL_FILE" ]; then
                _fatal=$(tr '"\\' "'/" < "$TTS_FATAL_FILE" | head -c 500)
            fi
            if [ -n "$_fatal" ]; then
                osascript -e "display dialog \"Local TTS could not start.\n\n${_fatal}\" with title \"Quoth\" buttons {\"OK\"} default button \"OK\" with icon stop" 2>/dev/null || true
            else
                osascript -e 'display dialog "Local TTS generation failed." & return & return & "Re-run the Quoth installer to repair the local TTS setup." with title "Quoth" buttons {"OK"} default button "OK" with icon caution'
            fi
            exit 1
        fi
        if [ $_ok -eq 0 ]; then
            _trace "wait_start"
            wait_audio
            _trace "wait_done"
            [ -n "$_PREV_TMP_FILE" ] && rm -f "$_PREV_TMP_FILE"
            [ -n "$_PREV_TMP_DIR" ] && rm -rf "$_PREV_TMP_DIR"
            if $_FIRST; then _THIS_PAUSE=0; else _THIS_PAUSE=$_PAUSE_MS; fi
            _FIRST=false
            _PREV_TMP_FILE="$TMP_FILE"
            _PREV_TMP_DIR="$TMP_DIR"
            _trace "play_start"
            play_audio "$_OFFSET" "$_SENT_LEN" "$_THIS_PAUSE"
            _trace "play_launched"
        fi
    done <<< "$_SENTENCES"
    wait_audio
    TEXT="$_SAVED_TEXT"
else
    # ── ElevenLabs (cloud API) ───────────────────────────────────
    # Pipeline: generate next sentence while the current one plays.
    _FIRST=true
    while IFS=$'\t' read -r _OFFSET _SENT_LEN _SENTENCE; do
        [ -z "$_SENTENCE" ] && continue
        _trace "gen_start"
        if ! run_elevenlabs_tts "$_SENTENCE"; then
            break  # first sentence → error handler below; later → exit silently
        fi
        _trace "gen_done"
        _trace "wait_start"
        wait_audio
        _trace "wait_done"
        [ -n "$_PREV_TMP_FILE" ] && rm -f "$_PREV_TMP_FILE"
        if $_FIRST; then _THIS_PAUSE=0; else _THIS_PAUSE=$_PAUSE_MS; fi
        _FIRST=false
        _PREV_TMP_FILE="$TMP_FILE"
        _trace "play_start"
        play_audio "$_OFFSET" "$_SENT_LEN" "$_THIS_PAUSE"
        _trace "play_launched"
    done <<< "$_SENTENCES"
    wait_audio

    # If the first sentence failed, handle the error (429, network, etc.)
    if $_FIRST; then
        # ── Network failure (offline, DNS, timeout) ──────────────
        if [ $CURL_EXIT -ne 0 ] || [ -z "$HTTP_CODE" ] || [ "$HTTP_CODE" = "000" ]; then
            if [ "$TTS_BACKENDS_INSTALLED" = "both" ]; then
                rm -f "$TMP_FILE"; TMP_FILE=""
                if run_local_tts; then
                    play_audio
                    wait_audio
                    exit 0
                fi
                osascript -e 'display dialog "Could not reach ElevenLabs, and local TTS also failed." & return & return & "The Kokoro model may need to download first — try again while online." with title "Quoth" buttons {"OK"} default button "OK" with icon caution'
                exit 1
            fi
            osascript -e 'display dialog "Could not reach ElevenLabs." & return & return & "Check your internet connection, or install local TTS for offline use." with title "Quoth" buttons {"OK"} default button "OK" with icon caution'
            exit 1
        fi

        # ── HTTP 429 (quota exceeded) ────────────────────────────
        if [ "$HTTP_CODE" = "429" ]; then
            if [ "$TTS_BACKENDS_INSTALLED" = "both" ]; then
                rm -f "$TMP_FILE"; TMP_FILE=""
                if run_local_tts; then
                    play_audio
                    wait_audio
                    exit 0
                fi
                osascript -e 'display dialog "ElevenLabs quota exceeded, and local TTS also failed." & return & return & "Re-run the Quoth installer to repair the local TTS setup." with title "Quoth" buttons {"OK"} default button "OK" with icon caution'
                exit 1
            fi
            if [ "$(uname -m)" = "arm64" ]; then
                QUOTA_RESULT=$(osascript -e 'button returned of (display dialog "You'\''ve hit your ElevenLabs quota." & return & return & "Install mlx-audio for free local TTS, or upgrade your ElevenLabs plan." with title "Quoth" buttons {"Not Now", "Install Local TTS"} default button "Install Local TTS" with icon caution)' 2>/dev/null || true)
                if [ "$QUOTA_RESULT" = "Install Local TTS" ]; then
                    if bash "$SCRIPT_DIR/install-local.sh" 2>/dev/null; then
                        osascript -e 'display dialog "Local TTS installed and ready." & return & return & "Future requests will fall back to local when ElevenLabs is unavailable." with title "Quoth" buttons {"OK"} default button "OK"' 2>/dev/null
                        rm -f "$TMP_FILE"; TMP_FILE=""
                        if run_local_tts; then
                            play_audio
                            wait_audio
                            exit 0
                        fi
                    else
                        osascript -e 'display dialog "Could not install local TTS." & return & return & "An internet connection is required for the first install.\nPlease check your connection and try again." with title "Quoth" buttons {"OK"} default button "OK" with icon caution' 2>/dev/null
                    fi
                fi
                exit 1
            fi
        fi

        # ── Handle other errors ──────────────────────────────────
        if [ "$HTTP_CODE" != "200" ]; then
            SAFE_ERROR=$(cat "$TMP_FILE" 2>/dev/null \
                | head -c 300 \
                | tr -d '\000-\037"\\')
            osascript -e "display dialog \"ElevenLabs API error (HTTP ${HTTP_CODE}):\" & return & return & \"${SAFE_ERROR:-Unknown error}\" with title \"Quoth\" buttons {\"OK\"} default button \"OK\" with icon caution"
            exit 1
        fi
    fi
fi
