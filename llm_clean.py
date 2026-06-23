#!/usr/bin/env python3
"""LLM text-cleanup pass for Speak11.

Runs AFTER normalize.py: takes text the rule-based normalizer has already
cleaned and rewrites whatever still would not sound right read aloud --
leftover symbols, math, units, abbreviations, citation markers, formatting
noise -- into natural spoken English, WITHOUT summarizing, paraphrasing for
style, or changing meaning.

Backends (env LLM_BACKEND):
  local   on-device MLX model via mlx_lm   (default; stays warm in
          llm_server.py, or loaded cold here for the CLI fallback)
  ollama  a local/LAN Ollama HTTP endpoint (set OLLAMA_HOST)

Safety: every path falls back to returning the INPUT unchanged if the model
errors, times out, refuses, or returns text whose length is implausibly
different from the input. speak.sh therefore always receives speakable text.

Used two ways:
  - imported by llm_server.py:    clean(text, model=..., tokenizer=...)
  - CLI oneshot (cold fallback):  printf '%s' "$TEXT" | python3 llm_clean.py

Config (environment, written by speak.sh from ~/.config/speak11/config):
  LLM_BACKEND     local | ollama                (default: local)
  LLM_MODEL       MLX model id                  (default: Qwen2.5-1.5B-Instruct-4bit)
  LLM_TEMP        sampling temperature          (default: 0.2)
  LLM_MAX_TOKENS  hard cap on generated tokens  (default: auto from input length)
  LLM_MIN_RATIO   min cleaned/orig char ratio   (default: 0.4)
  LLM_MAX_RATIO   max cleaned/orig char ratio   (default: 2.5)
  OLLAMA_HOST     e.g. http://localhost:11434
  OLLAMA_MODEL    e.g. qwen2.5:3b-instruct      (default: qwen2.5:3b-instruct)
  LLM_TIMEOUT     ollama HTTP timeout, seconds  (default: 60)
  LLM_DEBUG       1 = log decisions to stderr
"""

import os
import re
import sys

# Chosen by a June-2026 head-to-head on Speak11's own cleanup cases: Google's
# QAT 4-bit Gemma 3 4B was the most FAITHFUL non-thinking instruct model —
# stripped citations, spelled units/math/currency/dates correctly, preserved
# plain text verbatim, never summarized, all sub-2s warm on Apple Silicon.
# (The newest small models — Qwen3.5-4B, Gemma-4-e4b — are reasoning models
# that emit chain-of-thought and are unsuitable here.)  Override with LLM_MODEL;
# mlx-community/gemma-3-12b-it-qat-4bit is a drop-in upgrade for more fidelity.
DEFAULT_MODEL = "mlx-community/gemma-3-4b-it-qat-4bit"
DEFAULT_OLLAMA_MODEL = "gemma3:4b"

SYSTEM_PROMPT = (
    "You are a text pre-processor for a text-to-speech engine. The input has "
    "already been partially cleaned. Rewrite it so it sounds completely "
    "natural when read ALOUD, and output ONLY the rewritten text.\n"
    "Rules:\n"
    "- Preserve all meaning and information. Never summarize, shorten, "
    "translate, explain, comment on, answer, or add anything.\n"
    "- Spell out whatever a voice cannot say cleanly: math, symbols, units, "
    "and abbreviations become spoken words (for example, '≈' becomes "
    "'approximately', '10 kg' becomes 'ten kilograms', 'x = 2' becomes "
    "'x equals two').\n"
    "- Keep numbers and their precision exactly as given; only say "
    "'approximately' where the text already contains ≈ or ~.\n"
    "- Delete pure non-speech noise: citation markers such as [12] or "
    "superscript numbers, stray markup, and page headers or footers.\n"
    "- Keep the original words and order wherever they already read well. Do "
    "not paraphrase for style.\n"
    "- Do not wrap the output in quotes and do not write any preamble."
)


def _dbg(msg):
    if os.environ.get("LLM_DEBUG"):
        sys.stderr.write(f"llm_clean: {msg}\n")


# ── Output post-processing ───────────────────────────────────────────

_META_PREFIX = re.compile(
    r"^(here(?:\s+is|'s)\b[^\n:]{0,60}:)\s*", re.IGNORECASE
)
# Defensive: if someone points LLM_MODEL at a reasoning model, drop a complete
# <think>…</think> block.  (Non-thinking instruct models remain the right choice
# — a truncated, never-closed think block is caught by the sanity guard instead.)
_THINK = re.compile(r"<think>.*?</think>\s*", re.DOTALL | re.IGNORECASE)
_QUOTES = "\"'“”‘’"


def _strip_wrapping(text):
    """Remove a leading 'Here is ...:' line, a <think> block, and one pair of
    surrounding quotes that a small model sometimes adds despite instructions."""
    t = _THINK.sub("", text).strip()
    t = _META_PREFIX.sub("", t).strip()
    if len(t) >= 2 and t[0] in _QUOTES and t[-1] in _QUOTES:
        t = t[1:-1].strip()
    return t


_REFUSAL = re.compile(
    r"\b(i (?:can'?t|cannot|am unable|won'?t)|i'?m sorry|as an ai|"
    r"i (?:do not|don'?t) (?:have|feel))\b",
    re.IGNORECASE,
)


def sanity_ok(original, cleaned):
    """Guard against summarizing, refusals, truncation, or hallucination.

    Returns True only if the cleaned text is a plausible rewrite of the
    original. speak.sh keeps the normalize.py output when this returns False.
    """
    o = original.strip()
    c = cleaned.strip()
    if not c:
        _dbg("reject: empty output")
        return False
    if not o:
        return False
    try:
        lo_min = float(os.environ.get("LLM_MIN_RATIO", "0.4"))
        lo_max = float(os.environ.get("LLM_MAX_RATIO", "2.5"))
    except ValueError:
        lo_min, lo_max = 0.4, 2.5
    ratio = len(c) / len(o)
    if ratio < lo_min or ratio > lo_max:
        _dbg(f"reject: length ratio {ratio:.2f} outside [{lo_min}, {lo_max}]")
        return False
    # Refusal heuristic — only when the input itself didn't contain such
    # phrases (otherwise we'd wrongly reject text that legitimately quotes them).
    if _REFUSAL.search(c) and not _REFUSAL.search(o):
        _dbg("reject: output looks like a refusal / meta reply")
        return False
    return True


# ── Local MLX backend ────────────────────────────────────────────────


def load_local_model(model_id=None):
    """Load an MLX LLM. Returns (model, tokenizer). Slow — call once and reuse."""
    from mlx_lm import load

    model_id = model_id or os.environ.get("LLM_MODEL") or DEFAULT_MODEL
    _dbg(f"loading MLX model {model_id}")
    return load(model_id)


def _render_prompt(tokenizer, text):
    try:
        return tokenizer.apply_chat_template(
            [
                {"role": "system", "content": SYSTEM_PROMPT},
                {"role": "user", "content": text},
            ],
            add_generation_prompt=True,
            tokenize=False,
        )
    except Exception:
        # Some chat templates (e.g. Gemma) reject a "system" role — fold the
        # instructions into the user turn instead.
        return tokenizer.apply_chat_template(
            [
                {
                    "role": "user",
                    "content": SYSTEM_PROMPT
                    + "\n\n---\nText to rewrite:\n"
                    + text,
                }
            ],
            add_generation_prompt=True,
            tokenize=False,
        )


def _auto_max_tokens(tokenizer, text):
    """A generous cap so cleanup is never truncated, sized to the input."""
    env = os.environ.get("LLM_MAX_TOKENS")
    if env:
        try:
            return max(16, int(env))
        except ValueError:
            pass
    try:
        n = len(tokenizer.encode(text))
    except Exception:
        n = len(text) // 3
    return min(4096, int(n * 1.6) + 128)


def clean_local(text, model=None, tokenizer=None):
    from mlx_lm import generate
    from mlx_lm.sample_utils import make_sampler

    if model is None or tokenizer is None:
        model, tokenizer = load_local_model()
    prompt = _render_prompt(tokenizer, text)
    try:
        temp = float(os.environ.get("LLM_TEMP", "0.2"))
    except ValueError:
        temp = 0.2
    out = generate(
        model,
        tokenizer,
        prompt=prompt,
        max_tokens=_auto_max_tokens(tokenizer, text),
        sampler=make_sampler(temp=temp),
        verbose=False,
    )
    return _strip_wrapping(out)


# ── Ollama backend (local / LAN HTTP) ────────────────────────────────


def clean_ollama(text):
    import json
    import urllib.request

    host = os.environ.get("OLLAMA_HOST", "http://localhost:11434").rstrip("/")
    model = os.environ.get("OLLAMA_MODEL", DEFAULT_OLLAMA_MODEL)
    try:
        timeout = float(os.environ.get("LLM_TIMEOUT", "60"))
        temp = float(os.environ.get("LLM_TEMP", "0.2"))
    except ValueError:
        timeout, temp = 60.0, 0.2
    payload = {
        "model": model,
        "messages": [
            {"role": "system", "content": SYSTEM_PROMPT},
            {"role": "user", "content": text},
        ],
        "stream": False,
        "options": {"temperature": temp},
    }
    req = urllib.request.Request(
        f"{host}/api/chat",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
    )
    _dbg(f"ollama POST {host}/api/chat model={model}")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        body = json.loads(resp.read().decode("utf-8"))
    return _strip_wrapping(body.get("message", {}).get("content", ""))


# ── Top-level entry point ────────────────────────────────────────────


def clean(text, model=None, tokenizer=None):
    """Rewrite text for speech, or return the ORIGINAL text on any failure.

    model/tokenizer: an optional pre-loaded MLX pair (used by the warm daemon);
    ignored for the ollama backend.
    """
    if not text or not text.strip():
        return text
    backend = os.environ.get("LLM_BACKEND", "local").lower()
    try:
        cleaned = clean_ollama(text) if backend == "ollama" else clean_local(
            text, model, tokenizer
        )
    except Exception as e:  # noqa: BLE001 — never let the pipeline lose text
        _dbg(f"backend {backend} failed: {e}; passing text through unchanged")
        return text
    if not sanity_ok(text, cleaned):
        return text
    return cleaned


def main():
    text = sys.stdin.read()
    try:
        sys.stdout.write(clean(text))
    except Exception as e:  # noqa: BLE001
        _dbg(f"fatal: {e}; passing text through unchanged")
        sys.stdout.write(text)


if __name__ == "__main__":
    main()
