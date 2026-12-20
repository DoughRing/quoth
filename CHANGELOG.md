# Changelog

## Unreleased

### New features

- **Dictation (speech-to-text)** — local, on-device dictation alongside read-aloud.
  - Open the dictation panel from the menu bar icon (**Dictate…**) or **hold `⌥⇧'`** to talk and release to stop. Read-aloud stays on `⌥⇧/` and pause on `⌥Space`.
  - **Non-activating editable panel:** words appear live as you speak (confirmed text solid, tentative words dimmed), and you can edit before sending. Buttons: **Paste (⏎)** pastes into the app you were in, **Copy (⌥⏎)**, **Clear**, **Record/Stop**; **Esc** discards. Live text is provisional until the final pass replaces it.
  - **Paste safety:** Paste uses a pasteboard promise plus a read receipt and restores the previous clipboard after the target app reads it; if the transcript goes unread it stays on the clipboard and the panel says so.
  - **Cleanup:** deterministic filler removal (um/uh, stutters, false starts, repeated words) is on by default. Optional **Dictation AI Cleanup** runs a local LLM post-pass — removes fillers and self-corrections, fixes punctuation/casing, preserves meaning/numbers/names, and supports a vocabulary list — with a faithfulness guard that falls back to the deterministic/raw transcript if the model changes content. Default cleanup model: `mlx-community/gemma-3-12b-it-qat-4bit` (the December 2026 cleanup benchmark winner, 10/10 with the tuned prompt; see `tests/cleanup_bench_report.md`). **Dictation AI Cleanup** is the only LLM cleanup pass in the app.
  - **Local-only transcription** via mlx-audio STT models: **Parakeet TDT 0.6B v3** is the default (quality-first), with **Whisper large-v3 / large-v3-turbo** (multilingual) and **Parakeet v2** (English) selectable in the **Dictation → Model** menu. Models download on demand.
  - **New permission:** Microphone, in addition to Accessibility (which already covers the hotkey and the synthesized `⌘V` paste). Dictation does not work in secure-input fields.
  - **New helper scripts:** `stt_server.py` (persistent STT daemon over a Unix socket, bidirectional session — start → audio chunks → partial events → stop → final — with live partials plus a final batch pass; a deliberate exception to the old "no reverse communication" architecture rule) and `stt_clean.py` (deterministic filler cleanup, dictation prompt and faithfulness guard).

### Removed

- **ElevenLabs (local-only TTS)** — cloud TTS is removed entirely. Quoth is now local-only: Kokoro via mlx-audio on Apple Silicon (macOS 13+, no account, no stored credentials, no cloud, no backend selector). Removed the **Backend** submenu and `TTS_BACKEND` / `TTS_BACKENDS_INSTALLED`, all ElevenLabs settings (voice, model, speed, stability, similarity, style, speaker boost), API key entry and Keychain storage, the remaining-usage display, named custom voices (`custom_voices.json`), cloud pricing/credits and HTTP 401/429 fallback paths, and the `ELEVENLABS_*` environment variables. Local TTS is installed from the menu (**Install Local TTS…**) if missing.
- **TTS AI cleanup pass** — the optional LLM rewrite pass for read-aloud is removed: the menu **AI Cleanup** toggle, the `LLM_CLEANUP` / `LLM_BACKEND` / `LLM_MODEL` / `OLLAMA_*` config keys and environment variables, the Ollama offload option, and `llm.log`. `llm_clean.py` and `llm_server.py` are no longer bundled or deployed. `mlx-lm` remains in the shared venv for dictation cleanup, which stays available via `stt_clean.py` / `stt_server.py` (**Dictation AI Cleanup**).

### Configuration

- New dictation config keys: `STT_MODEL="parakeet-v3"`, `STT_LANGUAGE="en"`, `STT_CLEANUP="on"`, `STT_AI_CLEANUP="off"`, `STT_CLEANUP_MODEL="mlx-community/gemma-3-12b-it-qat-4bit"`.
- Removed config keys: `TTS_BACKEND`, `TTS_BACKENDS_INSTALLED`, `VOICE_ID`, `MODEL_ID`, `SPEED`, `STABILITY`, `SIMILARITY_BOOST`, `STYLE`, `USE_SPEAKER_BOOST`, `LLM_CLEANUP`, `LLM_BACKEND`, `LLM_MODEL`, `OLLAMA_HOST`, `OLLAMA_MODEL` (and the other TTS `LLM_*` tuning keys).

### Bug fixes

- **Cold-start local TTS no longer runs Kokoro unpatched.** When the TTS daemon was unavailable, `speak.sh` fell back to `python -m mlx_audio.tts.generate`, which bypassed both of the daemon's Kokoro patches. On that path the iSTFTNet `SineGen` crash was live again (and because only a *first*-sentence failure raises a dialog, every later sentence was dropped in silence), and **Voice Mixer blend specs failed outright** — mlx-audio tried to load a voice file literally named `am_eric:0.6.safetensors`. The fallback now goes through a new `tts_server.py --oneshot` mode, so it applies exactly the same patches as the daemon.

### Infrastructure

- **`mlx-audio` is pinned** to `0.4.4` in `install-local.sh`. The daemon monkeypatches mlx-audio internals (the `SineGen` length-mismatch crash fix and weighted voice blending); an unpinned `pip install mlx-audio` let a future release silently no-op them. An existing venv that has drifted off the pin is repinned on the next install.
- **Patch failures are now fatal instead of a log line.** Both patches previously swallowed any exception and logged "skipped (non-fatal)", so a refactor upstream would silently reinstate the dropped-sentence bug. They now raise `PatchError`, a new `_verify_patches()` confirms the patched methods are actually ours (not just that a sentinel flag is set), and the daemon exits non-zero rather than serving audio that can lose sentences without telling anyone. The reason is written to `~/.local/share/quoth/tts_fatal` so the failure dialog names the actual cause and the fix. A version mismatch that still verifies cleanly warns in the log rather than blocking.
- Test suite: added a `mlx-audio pin and patch strictness` section (22 checks, including a cross-file assert that the pin in `install-local.sh` matches `REQUIRED_MLX_AUDIO` in `tts_server.py`, and functional checks that a moved mlx-audio internal or a foreign override raises `PatchError`). Existing local-TTS mocks now fake `--oneshot` instead of `mlx_audio.tts.generate`.
- `stt_server.py` and `stt_clean.py` are installed alongside the TTS helper scripts and included in the uninstall command; the uninstaller resets the Microphone grant as well as Accessibility. `llm_clean.py` and `llm_server.py` are no longer deployed or included in the DMG/uninstall list; `mlx-lm` is still installed for dictation cleanup.

## v1.2.0

### New features

- **Self-update** — Quoth now checks GitHub for new releases and can update itself in place. **Check for Updates…** in the menu (or an automatic once-a-day check, toggleable via **Check Automatically**) compares the running version against the latest release; when a newer one exists you get a prompt with the release notes and **Install Update** / **Later** / **Skip This Version**. Installing downloads the release DMG, **verifies it satisfies the running app's designated requirement** (pins the exact signing certificate — a tampered or differently-signed build is rejected), swaps the app bundle in place, strips quarantine, and relaunches. Because the update carries the same stable signing identity, the Accessibility grant persists across updates.
- **Pause / resume hotkey (`⌥Space`)** — pause playback and pick up where you left off without reselecting the text. The menu-bar icon switches to a pause glyph while paused, and the dropdown shows an approximate progress percentage (live while playing, frozen while paused). Playback pauses cleanly via `AVAudioPlayer` in the queue player — no audio glitches — and `⌥Space` is only intercepted while audio is playing or paused, so it still inserts a non-breaking space the rest of the time.
- **AI cleanup pass** — an optional second pass that runs *after* the rule-based normalizer and rewrites whatever still would not sound right read aloud (leftover symbols, math, units, citation markers, formatting noise) into natural spoken English, without summarizing or changing meaning. Toggle it from the menu bar under **AI Cleanup**.
  - **Local, on-device** by default via MLX (`mlx-lm`), using `mlx-community/gemma-3-4b-it-qat-4bit` — chosen by a head-to-head benchmark as the most faithful *non-thinking* small model (correct currency/units/citations, verbatim passthrough on clean text, sub-2s on Apple Silicon). Override with `LLM_MODEL`.
  - **Optional Ollama backend** — set `LLM_BACKEND=ollama` and `OLLAMA_HOST` (e.g. a workstation on your LAN) to offload cleanup to a local Ollama server.
  - A persistent daemon (`llm_server.py`) keeps the model warm for ~1s responses; the settings app starts it in managed mode while the toggle is on.
  - **Fail-safe:** on any model error, timeout, refusal, or implausible length change, the original normalized text is spoken instead — audio always plays.
- **Named custom voices** — add, select, and remove multiple custom ElevenLabs voices (a name + voice ID each) right from the **Voice** menu, persisted to `~/.config/quoth/custom_voices.json` (replaces the single overwritable slot). *Ported from upstream Speak11 PR #5 by @iOSonntag.*
- **Voice Mixer** — blend the local Kokoro voices with a slider per voice (**Voice Mixer…** in the menu). *Preview* speaks a sample with the current mix; *Save* stores it as a normalized blend spec (e.g. `am_eric:0.70,af_heart:0.30`) in `LOCAL_VOICE`. The TTS daemon loads each voice's style pack and returns the weighted sum, so a single setting can sit between any two (or more) voices. Because the mixer can also set a pure voice (one slider at 100%, saved as a plain preset), it **replaces the per-voice picker** for Kokoro — the menu shows the current voice and a single Voice Mixer entry.

### Bug fixes

- **Non-ASCII selections** (German ß/ä/ö/ü, accents, CJK) now read correctly — `speak.sh` and the app force a UTF-8 `LC_CTYPE`, so a GUI-launched `pbpaste` no longer falls back to ASCII and drops them. *(upstream PR #5)*
- **Paste in dialogs** — `⌘V`/`⌘C`/`⌘X`/`⌘A` work in the Add Custom Voice dialog via a new `EditableTextField`. *(upstream PR #5)*

### Configuration

- New config keys: `LLM_CLEANUP` (`on`/`off`, default `off`) and `LLM_BACKEND` (`local`/`ollama`), plus optional `LLM_MODEL`, `OLLAMA_HOST`, `OLLAMA_MODEL`, `LLM_TEMP`, `LLM_TIMEOUT`, `LLM_MIN_RATIO`, `LLM_MAX_RATIO`.

### Infrastructure

- `install-local.sh` now installs `mlx-lm` alongside `mlx-audio` and restricts the Python search to 3.10–3.12 (mlx is incompatible with 3.13+). The AI-cleanup model is **opt-in** — it downloads the first time you enable AI Cleanup, not during install (set `QUOTH_PREFETCH_LLM=1` to pre-fetch).
- Test suite: added an `llm cleanup` section (file/compile, sanity-guard, disabled-passthrough, wiring, and installer checks).

## v1.1.0

### Highlights

**Gapless playback.** A native Swift audio queue player replaces per-sentence `afplay` calls, cutting the gap between sentences from ~970ms to ~30ms. A configurable pause (default 400ms at 1× speed) restores natural speech rhythm and scales automatically with your speed setting. Adjustable from the menu bar -- click "Sentence Pause" and type any value in milliseconds.

**Text normalizer.** A new 6-phase Python preprocessor turns PDFs, LaTeX, and Markdown into clean, speakable text. It combines general-purpose normalization (currency, abbreviations, Unicode cleanup) with domain-specific handling for technical and scientific content (LaTeX math, SI units, Greek letters). Separate front-ends for PDF, LaTeX, and Markdown input clean up format-specific artifacts before the text reaches the TTS engine.

### New features

- **Audio queue player** (`quoth-audio.swift`): gapless sentence playback via `AVAudioPlayer` queue with `CoreAudio` mute detection, replacing the old afplay-per-sentence approach
- **Sentence pause**: configurable inter-sentence silence (0--1000+ ms) that scales inversely with playback speed; free-form input from the menu bar
- **Text normalizer** (`normalize.py`): 1200-line preprocessor with general and domain-specific rules:
  - *General*: currency (`$1.5M` reads as "1.5 million dollars"), abbreviations (`e.g.`, `i.e.`, `et al.`), math symbols (`±`, `×`, `∞`), Unicode cleanup via ftfy
  - *Scientific*: LaTeX math environments (`equation`, `align`, `matrix`, `cases`, fractions, superscripts, subscripts), SI units and compound units (`kg/m³`, `kPa`, `nm`, `°C`, `kcal/mol`), Greek letters (`\alpha`, `\beta`, including diacritics and final sigma), Miller crystallographic indices (`(111)`, `[110]`), set theory symbols (`∈`, `⊂`, `∪`)
  - *PDF front-end*: rejoins mid-word line breaks, strips superscript citations, removes page headers
  - *LaTeX front-end*: converts math environments, commands, and macros into spoken text
  - *Markdown front-end*: strips YAML front matter, wikilinks, callout syntax, inline code, HTML tags

### Performance

- Audio queue player eliminates ~970ms inter-sentence overhead (down to ~30ms hardware latency)
- Test suite runs in ~36s, down from ~2min, with section filtering (`--fast`, `--section`)
- ftfy is now a required dependency for reliable Unicode normalization

### Bug fixes

- Bare URLs (`go.nature.com/4rzrnyx`) verbalized as "go dot nature dot com slash 4rzrnyx" so local TTS reads dots and slashes correctly
- PDF mid-word newlines: text copied from PDFs no longer has spurious line breaks inside words and sentences
- Compound hyphen rejoining across PDF line breaks
- Superscript citations glued to sentence-ending periods (e.g., `result.²³` now strips cleanly)
- Nested LaTeX environments (`\begin{equation}\begin{cases}...\end{cases}\end{equation}`)
- Nested bold/italic in Markdown (`***bold italic***`)
- `\left\langle` / `\right\rangle` bracket commands
- Chained equals signs in equations (`a = b = c`)
- Dollar signs inside math environments (`\$`)
- Scientific notation (`3\times10^{5}`, negative exponents)
- `\cfrac` (continuous fractions)
- Unit slash not triggering false positives on `s/he`
- Greek final sigma (`ς`) spoken as "sigma"
- Greek letters with tonos diacritics
- Star-prefixed lists not breaking italic regex
- siunitx edge cases and unit joining
- Denominator singular vs plural (`per mole` not `per moles`)
- Matrix environments inside equation wrappers
- `SCRIPT_DIR` ordering bug in speak.sh
- Terminal no longer minimizes during install/uninstall

### Infrastructure

- Repo-local dev venv for the test suite
- Always uses the venv Python interpreter, never falls back to system python3
- `VENV_PYTHON` guards on `split_sentences` and `run_local_tts`
- Test suite expanded from ~200 to 1066 tests
- Profiling script (`tests/profile.sh`) for end-to-end pipeline timing

## v1.0.0

Initial release.
