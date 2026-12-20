#!/bin/bash
# install-local.sh — Install mlx-audio for local TTS in Quoth
#
# Creates a Python venv at ~/.local/share/quoth/venv with mlx-audio and
# all dependencies.  Requires Python 3.10+ — if none is found on the system,
# a standalone build is downloaded automatically.
#
# Called by install.command (during setup) or the Quoth menu bar app
# (Install Local TTS…).
# Updates ~/.config/quoth/config for local TTS.

set -eo pipefail

VENV_DIR="${VENV_DIR:-$HOME/.local/share/quoth/venv}"

# ── Pinned mlx-audio version ─────────────────────────────────────
# tts_server.py monkeypatches mlx-audio INTERNALS: the iSTFTNet SineGen
# length-mismatch crash fix (without it Kokoro dies partway through some text
# and speak.sh drops the rest of the sentences in silence) and weighted voice
# blending for the Voice Mixer.  Both target private classes upstream is free
# to refactor, so this is PINNED -- an unpinned `pip install mlx-audio` would
# let a future release no-op them.  Keep in sync with REQUIRED_MLX_AUDIO in
# tts_server.py; tests/test.sh asserts the two match.
MLX_AUDIO_VERSION="0.4.4"

# ── Apple Silicon check ──────────────────────────────────────────
if [ "$(uname -m)" != "arm64" ]; then
    echo "Local TTS requires Apple Silicon (M1 or later)." >&2
    exit 1
fi

# ── Find Python 3.10+ ───────────────────────────────────────────
find_python() {
    # Check common locations for Python 3.10+
    for py in python3.13 python3.12 python3.11 python3.10 \
              /opt/homebrew/bin/python3.13 /opt/homebrew/bin/python3.12 \
              /opt/homebrew/bin/python3.11 /opt/homebrew/bin/python3.10 \
              /opt/homebrew/bin/python3 \
              /usr/local/bin/python3.13 /usr/local/bin/python3.12 \
              /usr/local/bin/python3.11 /usr/local/bin/python3.10 \
              /usr/local/bin/python3 \
              /Library/Frameworks/Python.framework/Versions/3.13/bin/python3 \
              /Library/Frameworks/Python.framework/Versions/3.12/bin/python3 \
              /Library/Frameworks/Python.framework/Versions/3.11/bin/python3 \
              /Library/Frameworks/Python.framework/Versions/3.10/bin/python3 \
              "$HOME/.pyenv/versions"/3.*/bin/python3 \
              "$HOME/miniconda3/bin/python3" \
              "$HOME/anaconda3/bin/python3"; do
        local p
        p=$(command -v "$py" 2>/dev/null || echo "$py")
        [ -x "$p" ] || continue
        local ver
        ver=$("$p" -c "import sys; print((3,10) <= sys.version_info[:2] < (3,13))" 2>/dev/null) || continue
        if [ "$ver" = "True" ]; then
            echo "$p"
            return 0
        fi
    done
    return 1
}

# ── Download standalone Python ────────────────────────────────────
# If no system Python 3.10+ exists, fetch a standalone build from
# python-build-standalone (Astral).  ~17 MB download, ~80 MB extracted.
STANDALONE_DIR="$HOME/.local/share/quoth/python"
STANDALONE_URL="https://github.com/astral-sh/python-build-standalone/releases/download/20260211/cpython-3.12.12+20260211-aarch64-apple-darwin-install_only.tar.gz"
STANDALONE_SHA256="20d98bd10cf59e3c16dc4e44b57be351b250fc1089e95b2839f440f79413ed47"

download_python() {
    # Return cached standalone if already downloaded
    if [ -x "$STANDALONE_DIR/bin/python3" ]; then
        local ver
        ver=$("$STANDALONE_DIR/bin/python3" -c "import sys; print((3,10) <= sys.version_info[:2] < (3,13))" 2>/dev/null) || true
        if [ "$ver" = "True" ]; then
            echo "$STANDALONE_DIR/bin/python3"
            return 0
        fi
    fi

    echo "Downloading standalone Python 3.12…" >&2
    local tmp_tar
    tmp_tar=$(mktemp /tmp/quoth-python-XXXXXX)

    if ! curl -fSL --progress-bar -o "$tmp_tar" "$STANDALONE_URL"; then
        rm -f "$tmp_tar"
        echo "Failed to download standalone Python. Check your internet connection and try again." >&2
        return 1
    fi

    # Verify SHA256
    local actual_sha
    actual_sha=$(shasum -a 256 "$tmp_tar" | awk '{print $1}')
    if [ "$actual_sha" != "$STANDALONE_SHA256" ]; then
        rm -f "$tmp_tar"
        echo "SHA256 mismatch for standalone Python download." >&2
        echo "  Expected: $STANDALONE_SHA256" >&2
        echo "  Got:      $actual_sha" >&2
        return 1
    fi

    # Extract — archive contains python/ directory
    mkdir -p "$STANDALONE_DIR"
    if ! tar -xzf "$tmp_tar" -C "$STANDALONE_DIR" --strip-components=1; then
        rm -f "$tmp_tar"
        echo "Failed to extract standalone Python." >&2
        return 1
    fi
    rm -f "$tmp_tar"

    if [ -x "$STANDALONE_DIR/bin/python3" ]; then
        echo "$STANDALONE_DIR/bin/python3"
        return 0
    else
        echo "Failed to extract standalone Python." >&2
        return 1
    fi
}

PYTHON=$(find_python) || true

if [ -z "$PYTHON" ]; then
    echo "No Python 3.10+ found on system. Downloading standalone Python…"
    PYTHON=$(download_python) || true
    if [ -z "$PYTHON" ]; then
        echo "Failed to set up Python." >&2
        exit 1
    fi
fi

echo "Using $("$PYTHON" --version 2>&1) at $PYTHON"

# ── Create / update venv ─────────────────────────────────────────
if [ -d "$VENV_DIR" ] && "$VENV_DIR/bin/python3" -c "import mlx_audio" 2>/dev/null; then
    echo "mlx-audio venv already exists."
    # Ensure phonemizer-fork replaces upstream phonemizer (espeak OOV fallback)
    if "$VENV_DIR/bin/pip" show phonemizer >/dev/null 2>&1 && \
       ! "$VENV_DIR/bin/pip" show phonemizer-fork >/dev/null 2>&1; then
        echo "Upgrading phonemizer to phonemizer-fork (fixes missing word pronunciation)…"
        "$VENV_DIR/bin/pip" uninstall -y phonemizer 2>&1
        "$VENV_DIR/bin/pip" install phonemizer-fork 2>&1
    fi
    # Ensure the pinned mlx-audio is installed.  An existing venv predating
    # the pin (or upgraded by hand) can hold a version whose internals the
    # tts_server.py patches no longer match.
    _have_mlx=$("$VENV_DIR/bin/python3" -c \
        "from importlib.metadata import version; print(version('mlx-audio'))" \
        2>/dev/null || echo "unknown")
    if [ "$_have_mlx" != "$MLX_AUDIO_VERSION" ]; then
        echo "Repinning mlx-audio $_have_mlx → $MLX_AUDIO_VERSION…"
        if ! "$VENV_DIR/bin/pip" install "mlx-audio==$MLX_AUDIO_VERSION" 2>&1; then
            echo "ERROR: failed to install mlx-audio==$MLX_AUDIO_VERSION (have $_have_mlx). Local TTS may refuse to start." >&2
        fi
    fi
else
    echo "Creating Python venv at $VENV_DIR…"
    rm -rf "$VENV_DIR"
    "$PYTHON" -m venv "$VENV_DIR"

    echo "Installing mlx-audio and dependencies…"
    set +e
    "$VENV_DIR/bin/pip" install --upgrade pip 2>&1
    "$VENV_DIR/bin/pip" install "mlx-audio==$MLX_AUDIO_VERSION" \
        soundfile sounddevice scipy loguru \
        "misaki==0.8.4" num2words spacy phonemizer-fork espeakng_loader pysbd ftfy pylatexenc 2>&1
    pip_exit=$?
    set -e
    if [ $pip_exit -ne 0 ]; then
        echo "Failed to install mlx-audio." >&2
        rm -rf "$VENV_DIR"
        exit 1
    fi
    echo "mlx-audio installed."
fi

# ── Ensure mlx-lm (optional Dictation AI Cleanup) is installed ────
# Idempotent: covers both a fresh venv and an upgrade of an existing one.
if ! "$VENV_DIR/bin/python3" -c "import mlx_lm" 2>/dev/null; then
    echo "Installing mlx-lm for optional Dictation AI Cleanup…"
    "$VENV_DIR/bin/pip" install mlx-lm 2>&1 || \
        echo "Warning: mlx-lm install failed; Dictation AI Cleanup will be unavailable until reinstall." >&2
fi

# ── Download Kokoro model ──────────────────────────────────────
# Pre-download the model so first use is instant and works offline.
if ! "$VENV_DIR/bin/python3" -c "from huggingface_hub import try_to_load_from_cache; assert try_to_load_from_cache('mlx-community/Kokoro-82M-bf16', 'config.json') is not None" 2>/dev/null; then
    echo "Downloading Kokoro voice model (~350 MB)…"
    set +e
    "$VENV_DIR/bin/python3" -c "from huggingface_hub import snapshot_download; snapshot_download('mlx-community/Kokoro-82M-bf16')" 2>&1
    dl_exit=$?
    set -e
    if [ $dl_exit -ne 0 ]; then
        echo "Warning: model download failed. It will download on first use." >&2
    else
        echo "Kokoro model downloaded."
    fi
else
    echo "Kokoro model already cached."
fi

# ── Download dictation cleanup model (opt-in) ────────────────────
# The ~7.5 GB dictation cleanup model is OPT-IN: it is NOT pulled when you
# install local TTS.  It downloads lazily the first time Dictation AI Cleanup
# is enabled (the stt_server daemon fetches it).  Set
# QUOTH_PREFETCH_STT_CLEANUP=1 to pre-fetch it here instead.  Gated to the real
# install dir so the test dev venv never pulls it.
if [ "${QUOTH_PREFETCH_STT_CLEANUP:-0}" = "1" ] && [ "$VENV_DIR" = "$HOME/.local/share/quoth/venv" ]; then
    STT_CLEANUP_MODEL_ID="${STT_CLEANUP_MODEL:-mlx-community/gemma-3-12b-it-qat-4bit}"
    if ! "$VENV_DIR/bin/python3" -c "from huggingface_hub import try_to_load_from_cache; assert try_to_load_from_cache('$STT_CLEANUP_MODEL_ID', 'config.json') is not None" 2>/dev/null; then
        echo "Downloading dictation cleanup model ($STT_CLEANUP_MODEL_ID, ~7.5 GB)…"
        set +e
        "$VENV_DIR/bin/python3" -c "from huggingface_hub import snapshot_download; snapshot_download('$STT_CLEANUP_MODEL_ID')" 2>&1
        stt_dl_exit=$?
        set -e
        if [ $stt_dl_exit -ne 0 ]; then
            echo "Warning: dictation cleanup model download failed. It will download on first use." >&2
        else
            echo "dictation cleanup model downloaded."
        fi
    else
        echo "dictation cleanup model already cached."
    fi
fi

# ── Update config (skip for dev/test venvs) ──────────────────────
if [ "$VENV_DIR" = "$HOME/.local/share/quoth/venv" ]; then
    _CONFIG="$HOME/.config/quoth/config"
    mkdir -p "$(dirname "$_CONFIG")"

    if [ -f "$_CONFIG" ]; then
        # Existing config: leave user settings intact, stripping only the
        # legacy cloud-backend and unused TTS cleanup-model keys (no longer read by speak.sh).
        _TMPCONF=$(mktemp)
        while IFS= read -r line; do
            case "$line" in
                TTS_BACKEND=*|TTS_BACKENDS_INSTALLED=*|VOICE_ID=*|MODEL_ID=*|STABILITY=*|SIMILARITY_BOOST=*|STYLE=*|USE_SPEAKER_BOOST=*|SPEED=*|LLM_CLEANUP=*|LLM_BACKEND=*|LLM_MODEL=*|OLLAMA_HOST=*|OLLAMA_MODEL=*)
                    ;;
                *)
                    printf '%s\n' "$line"
                    ;;
            esac
        done < "$_CONFIG" > "$_TMPCONF"
        mv "$_TMPCONF" "$_CONFIG"
    else
        # Create local-only config
        cat > "$_CONFIG" << 'EOF'
LOCAL_VOICE="bf_lily"
LOCAL_SPEED="1.0"
SENTENCE_PAUSE="400"
STT_MODEL="parakeet-v3"
STT_LANGUAGE="en"
STT_CLEANUP="on"
STT_AI_CLEANUP="off"
STT_CLEANUP_MODEL="mlx-community/gemma-3-12b-it-qat-4bit"
EOF
    fi

    echo "Config updated: local TTS available."
fi
