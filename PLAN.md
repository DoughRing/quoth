# Quoth 2.0 — Local-only TTS + Dictation plan

Status: implemented (2026-12-19). `Quoth.swift` compiles, `build-dmg.sh`
produces a signed DMG, `tests/test.sh` passes 1440/1440, and `stt_server.py`
passed a real end-to-end dictation test (Parakeet v3 live partials + final,
then Gemma 3 12B dictation cleanup resolving a self-correction). This file
stays as the reference for the change set. Design principles live in
`PRINCIPLES.md`; this is the implementation plan and interface contract.

## Goals

1. **Remove ElevenLabs entirely.** Quoth is local-only TTS: Kokoro via
   `mlx-audio` on Apple Silicon. No cloud, no API key, no Keychain, no backend
   selector, no credits. The TTS AI cleanup pass is also dropped (the owner
   never used it); dictation LLM cleanup stays.
2. **Add dictation (STT) to Quoth** so one app does both directions with
   selectable local models.
3. **Quality first.** Pick the most faithful models now; optimize speed and
   memory afterwards.
4. **Dictation UX**: a panel opened from the menu-bar icon (and by holding the
   dictation hotkey) with an **editable text box that fills in live as you
   speak**. Cleanup removes fillers ("um", "uh", stutters, false starts) as it
   goes, with an optional heavier LLM pass. Text is edited, then pasted into
   whichever app you were in.

## Decisions (locked)

| Decision | Choice |
|---|---|
| TTS backend | Local only: Kokoro (`mlx-audio`, pinned 0.4.4) |
| STT engine | Reuse `mlx-audio` STT in the existing venv (no new deps) |
| STT default model | `parakeet-v3` → `mlx-community/parakeet-tdt-0.6b-v3` |
| Other STT models | `parakeet-v2` (English), `whisper-large-v3`, `whisper-large-v3-turbo` (multilingual) |
| Dictation hotkey | Hold `⌥⇧'` (keycode 39): keyDown starts, keyUp stops; consumed by the tap |
| TTS hotkey / pause | Unchanged: `⌥⇧/` speak/stop, `⌥Space` pause/resume |
| Panel | `.nonactivatingPanel` with `canBecomeKey = true`; editable `NSTextView`; live confirmed + tentative text |
| Cleanup stage 1 | Deterministic filler removal (Handy-style lists), on by default, applied to live + final text |
| Cleanup stage 2 | Optional LLM post-pass on the final text, with a faithfulness guard that falls back to stage 1 / raw |
| Dictation LLM cleanup default | `mlx-community/gemma-3-12b-it-qat-4bit` (`STT_CLEANUP_MODEL`) — benchmark winner (10/10 with prompt tweak) |
| TTS LLM cleanup | Dropped: no TTS rewrite pass, no `AI Cleanup` toggle, no Ollama offload. Dictation AI Cleanup is the only LLM cleanup pass |
| Delivery | Pasteboard snapshot + promise + read receipt; synthesized `⌘V`; restore old clipboard only after read; unread → leave text on clipboard and say so |
| Paste target | Frontmost app captured when recording starts; re-activate before pasting if focus moved |
| New permission | Microphone (`NSMicrophoneUsageDescription`); Accessibility already granted |

## Architecture

```
Quoth.swift (AppDelegate + DictationPanelController + DictationRecorder)
  ├─ CGEventTap: ⌥⇧/ (TTS), ⌥⇧' (hold-to-dictate), ⌥Space (pause)
  ├─ AVAudioEngine input tap → mono float32 PCM chunks
  ├─ STTSocket (AF_UNIX to ~/.local/share/quoth/stt.sock)
  │     └─ start → audio… → partial… → stop → final → (optional) llm_clean → cleaned
  ├─ DictationPanel: editable NSTextView, live stable/tentative render, buttons
  ├─ PasteDelivery: NSPasteboard promise + ⌘V CGEvent + restore
  └─ Daemons (managed): tts_server.py, stt_server.py (lazy)
stt_server.py  (persistent, mlx-audio STT, flock, --managed, idle timeout)
stt_clean.py   (remove_fillers, DICTATION_SYSTEM_PROMPT, sanity_ok_dictation, clean_dictation)
```

`stt_server.py` uses a bidirectional Unix-socket session, a deliberate
exception to the old "Swift → script → daemon, no reverse communication" rule.
Audio chunks go in; `partial`/`final`/`cleaned` events come back on the same
connection.

### Socket protocol (newline-delimited JSON, one connection per dictation)

| Direction | Message | Meaning |
|---|---|---|
| client → server | `{"cmd":"start","model":"parakeet-v3","language":"en","clean_fillers":true}` | Load/switch model; reply `{"type":"ready","model":"<repo>"}` or `{"type":"error","message":"..."}` |
| client → server | `{"cmd":"audio","pcm":"<base64 little-endian float32 mono>","sample_rate":48000}` | Append PCM; no ack |
| server → client | `{"type":"partial","stable":"...","tentative":"..."}` | Every ~0.8 s of new audio; whole-buffer re-decode; stable = common word prefix of recent passes, tentative = newest remainder |
| client → server | `{"cmd":"stop"}` | Final batch decode; reply `{"type":"final","raw":"...","text":"<filler-cleaned>"}` |
| client → server | `{"cmd":"cancel"}` | Discard session; reply `{"type":"cancelled"}` |
| client → server | `{"cmd":"llm_clean","text":"..."}` | Optional LLM pass via `stt_clean.clean_dictation`; reply `{"type":"cleaned","text":"..."}` |
| client → server | `{"cmd":"clean","text":"..."}` | Deterministic only; reply `{"type":"cleaned","text":"..."}` |

## Config keys (all local)

```text
LOCAL_VOICE="bf_lily"
LOCAL_SPEED="1.0"
SENTENCE_PAUSE="400"
STT_MODEL="parakeet-v3"
STT_LANGUAGE="en"
STT_CLEANUP="on"           # deterministic filler removal
STT_AI_CLEANUP="off"       # optional dictation LLM pass
STT_CLEANUP_MODEL="mlx-community/gemma-3-12b-it-qat-4bit"
```

Defaults must match across `Quoth.swift`, `speak.sh`, `stt_server.py`,
`stt_clean.py`, `install-local.sh`, `install.command` (PRINCIPLES rule 1).

## Workstreams (file ownership)

| Owner | Files | Work |
|---|---|---|
| main | `Quoth.swift`, `build-dmg.sh`, `install.command` plist bits, integration | ElevenLabs removal in Swift; dictation panel, hotkey, recorder, socket client, paste, menu/config; bundle new scripts; mic usage description |
| subagent A | `speak.sh`, `install-local.sh`, `install.command`, `uninstall.command` | ElevenLabs removal; local-only config defaults |
| subagent B | `README.md`, `PRINCIPLES.md`, `docs/index.html`, `CHANGELOG.md`, `CARD.md`, `PLAN.md` | Docs for local-only + dictation, TTS LLM cleanup removal |
| subagent C | `stt_server.py`, `stt_clean.py` (new) | STT daemon, deterministic cleanup, dictation prompt + guard, optional LLM clean |
| subagent E | `tests/cleanup_bench_report.md` (new) | Cleanup-model head-to-head benchmark (TTS prompt + dictation prompt) |
| later | `tests/test.sh` | Strip ElevenLabs tests; add STT/config/packaging tests |

Note: the legacy `llm_clean.py` and `llm_server.py` files remain on disk
pending Daniel's delete, but are **not bundled or deployed** (not in
`build-dmg.sh`, `install.command`, `deployBundledScripts`, or the uninstall
list). Nothing in the app references them; `mlx-lm` stays in the shared venv
for `stt_clean.py` (Dictation AI Cleanup).

## ElevenLabs removal checklist

- `Quoth.swift`: Config fields/load/save, `CustomVoice`, `customVoicesPath`,
  `knownVoices`, `knownModels`, speed/stability/similarity/style step tables,
  Backend submenu, ElevenLabs menu section, credits/API-key menu items,
  Keychain helpers, `fetchCredits`, `validateAPIKey`, `showAPIKeyDialog`,
  `pickBackend`, custom-voice actions, `needsDaemon` simplification,
  `isLocalInstalled` (venv check instead of `TTS_BACKENDS_INSTALLED`),
  `runInstallLocal` without backend, menu item to install local TTS.
- `speak.sh`: backend modes, `ELEVENLABS_*`, `VOICE_ID/MODEL_ID/STABILITY/
  SIMILARITY_BOOST/STYLE/USE_SPEAKER_BOOST/SPEED`, auto resolution, API-key
  preflight, `run_elevenlabs_tts`, cloud pipeline branch, curl cleanup.
- `install.command`: backend dialog, API-key prompt/validation, Keychain
  storage, fallback messages, old config keys. Require Apple Silicon.
- `install-local.sh`: no `TTS_BACKEND`/`TTS_BACKENDS_INSTALLED`; local-only
  defaults; strip legacy ElevenLabs keys.
- `uninstall.command`: no Keychain API-key removal/bullet.
- Docs/marketing: README, PRINCIPLES, `docs/index.html`; CHANGELOG history
  stays, add removal entry under Unreleased.
- `tests/test.sh`: remove/adjust ElevenLabs tests (later workstream).

## Dictation implementation notes

### Swift (Quoth.swift)

- `Config`: add `sttModel`, `sttLanguage`, `sttCleanup`, `sttAICleanup`,
  `sttCleanupModel`; load/save `STT_*`.
- Event tap: mask includes `keyDown` and `keyUp`; `⌥⇧'` keyDown starts (ignore
  autorepeat), keyUp stops; track held state so a modifier released before the
  key still stops. Other keys' keyUp events pass through untouched.
- `DictationRecorder`: `AVAudioEngine` input tap; convert to mono float32;
  emit `(Data, sampleRate)` chunks; mic permission via `AVCaptureDevice`.
- `STTSocket`: POSIX AF_UNIX client; spawn `stt_server.py --managed` lazily if
  socket absent; send JSON lines; read events on a background queue; dispatch
  UI updates to main.
- `DictationPanelController` (`NSPanel` subclass with `canBecomeKey = true`,
  `.nonactivatingPanel`): status line, editable `NSTextView` (live text
  non-editable with stable normal + tentative dimmed; final text editable),
  buttons Record/Stop, Clean Up, Copy, Paste, Clear. `⏎` = paste, `⇧⏎` =
  newline, `⌥⏎` = copy only, `Esc` = discard while recording. Custom text view
  routes `⌘C/V/X/A/Z` via responder chain (no Edit menu in accessory app).
- Target app captured at recording start (`NSWorkspace.shared.frontmostApplication`);
  re-activate before paste if focus moved.
- Paste: snapshot all pasteboard items; write transcript as promise with
  `org.nspasteboard.TransientType`/`ConcealedType`/`AutoGeneratedType`;
  synthesize `⌘V` (3 ms pacing); restore saved clipboard after the provider is
  read (changeCount-guarded) or after timeout; if unread, leave transcript on
  clipboard as a plain string and say so in the status line.
- Dictation starts by stopping any current TTS playback (so the mic does not
  record Quoth's own voice).
- Menu: `Dictate…` item + `Dictation` submenu (Model, Language, Filler Cleanup,
  Dictation AI Cleanup); local TTS section shows `Install Local TTS…` when the
  venv is missing. Accessibility warning mentions `⌥⇧'`.
- `deployBundledScripts`: add `stt_server.py`, `stt_clean.py`.

### Python

- `stt_server.py`: mirrors `tts_server.py` (flock, socket, `--managed`, parent
  watchdog, idle timeout, log). Model registry, lazy load/switch, decode lock,
  per-session buffer, partial every ~0.8 s with word-agreement stable prefix,
  final batch decode, `llm_clean`/`clean` commands, `mx.clear_cache()`.
- `stt_clean.py`: `remove_fillers` (universal fillers always; English-gated
  `um/ah/eh`; repeated-word collapse; dash stutters; punctuation/space cleanup;
  capitalize after leading deletion; idempotent), `DICTATION_SYSTEM_PROMPT`,
  `sanity_ok_dictation` (non-empty, length bounds, refusal/meta rejection,
  duplicate rejection, numbers preserved, negation counts preserved, soft
  subsequence ≥ ~70%), `clean_dictation` (mlx-lm, temperature 0, `<transcript>`
  tags, `<vocab>` list, fallback to `remove_fillers` on guard/exception).

### Packaging

- `build-dmg.sh`: bundle `stt_server.py`, `stt_clean.py`; add
  `NSMicrophoneUsageDescription` to `Info.plist`.
- `install.command`: same plist key if it writes one; welcome text mentions
  dictation.
- `uninstall.command`: add `stt_server.py`, `stt_clean.py` to the `rm -rf` list
  (README/docs list updated too).
- `stt_server.py` managed process stopped in `applicationWillTerminate`.

## Testing plan

1. `xcrun swiftc Quoth.swift -o /tmp/quoth -O` compiles clean.
2. `bash -n` on all shell scripts; grep zero ElevenLabs/API-key/Keychain refs
   outside CHANGELOG history.
3. `tests/test.sh` updated: local-only speak.sh behavior (no cloud fallback,
   missing-venv dialog), Swift structure checks (config keys, no ElevenLabs
   symbols, dictation components present), install scripts, packaging list,
   `stt_clean` unit checks (fillers, guard), `stt_server` import/protocol
   checks (mocked decode).
4. Manual smoke on this Mac (M5): build app, launch, grant mic, hold `⌥⇧'`,
   speak a test sentence with fillers, verify live text, edit, paste into
   TextEdit/OpenCode TUI; verify clipboard restore and cancel; verify TTS still
   speaks selected text on `⌥⇧/`.
5. Cleanup-model benchmark report reviewed; update the default
   `STT_CLEANUP_MODEL` if a better model wins, matching across files. (TTS
   cleanup was dropped, so there is no TTS cleanup model default to update.)

## Follow-ups / not in this cut

- True streaming STT (Whisper AlignAtt / Nemotron via mlx-audio) if rolling
  Parakeet partials feel too coarse.
- Model download/install UI with progress and per-model sizes.
- Vocabulary / word-replacement editor and app-aware modes.
- History + Paste Last + undo on the delivered card.
- Secure-input detection warning and Carbon hotkey shadow registration.
- OpenCode bridge plugin for in-prompt live dictation (system-wide paste
  already works in the TUI/Desktop).
- Optional non-commercial Bark 2.0 (ASR+cleanup in one model) evaluation.
