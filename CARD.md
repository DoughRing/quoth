---
name: quoth
home: CODE
status: active
updated: 2026-12-19
summary: macOS menu-bar app for local-only Kokoro TTS and Parakeet/Whisper dictation (Apple Silicon), with PDF/LaTeX/Markdown text cleanup, filler removal, and optional dictation LLM cleanup.
uses: []
repository: github.com/DoughRing/quoth
---

# Quoth — menu-bar text-to-speech reader and dictation

## What it is

A macOS (13+) Apple Silicon menu-bar app: select text in any app, press a hotkey, and hear it read aloud via local Kokoro (mlx-audio); hold `⌥⇧'` to dictate locally with Parakeet/Whisper. Entirely local — no cloud TTS, no accounts, no stored credentials. Text copied from PDFs, LaTeX, and Markdown is normalized to natural spoken language before reading. Dictation includes deterministic filler removal plus optional **Dictation AI Cleanup** (a local-LLM pass with a faithfulness guard); TTS has no LLM rewrite pass. Ships as a self-signed DMG with a built-in self-updater.

## Where things are

- **Main app (Swift):** `Quoth.swift`
- **Audio playback helper:** `quoth-audio.swift`
- **Text normalization (Python):** `normalize.py`
- **Local TTS server:** `tts_server.py`
- **Dictation server and cleanup:** `stt_server.py` (persistent STT daemon over a Unix socket), `stt_clean.py` (deterministic filler cleanup, dictation prompt/guard, optional mlx-lm dictation cleanup)
- **Read-aloud orchestration script:** `speak.sh`
- **Local TTS/dictation environment installer:** `install-local.sh`
- **Build and release:** `build-dmg.sh`, `release.sh`, `install.command`, `uninstall.command`
- **Design principles and change history:** `PRINCIPLES.md`, `CHANGELOG.md`
- **Tests:** `tests/`
- **Landing page assets:** `docs/`

## Status

Active development. In the current Unreleased work (2026-12-19):

- **Cloud TTS and the TTS LLM rewrite pass are removed.** Quoth is local-only: Kokoro via mlx-audio on Apple Silicon, installed from the menu (**Install Local TTS…**) if missing; no engine selector, no credentials, no custom voices.
- **Dictation is landing.** The non-activating editable panel opens from the menu (**Dictate…**) or by holding `⌥⇧'` to talk and releasing to stop; words appear live (confirmed solid, tentative dimmed) and can be edited before Paste (⏎) into the app you were in, Copy (⌥⏎), Clear, or Esc to discard. Transcription is local-only via mlx-audio STT models — Parakeet TDT 0.6B v3 is the default (quality-first), with Whisper large-v3 / large-v3-turbo (multilingual) and Parakeet v2 (English) selectable in the Dictation → Model menu, downloading on demand. Cleanup is deterministic filler removal by default, plus optional Dictation AI Cleanup (local LLM via `mlx-lm`, default `mlx-community/gemma-3-12b-it-qat-4bit`, `STT_AI_CLEANUP` / `STT_CLEANUP_MODEL`) with a faithfulness guard that falls back to the deterministic/raw transcript. Dictation AI Cleanup is the only LLM cleanup pass.
- **New files:** `stt_server.py` (persistent STT daemon with a bidirectional Unix-socket session — start → audio chunks → partial events → stop → final — the deliberate exception to the one-way data-flow rule) and `stt_clean.py`.
- **New permission:** Microphone, alongside Accessibility; dictation does not work in secure-input fields.

Next: finish and verify the dictation implementation, then cut a release.
