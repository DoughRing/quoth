<p align="center">
  <img src="icon.svg" width="96" height="96" alt="Quoth icon">
</p>

<h1 align="center">Quoth</h1>

<p align="center">
  Select text in any app, press <kbd>⌥</kbd><kbd>⇧</kbd><kbd>/</kbd>, hear it read aloud.<br>
  Local TTS via <a href="https://github.com/Blaizzy/mlx-audio">Kokoro</a> + local dictation via Parakeet/Whisper (Apple Silicon).<br>
  Runs in your menu bar.
</p>

<p align="center">
  <a href="https://unlicense.org"><img src="https://img.shields.io/badge/license-Unlicense-green" alt="License: Unlicense"></a>
  <img src="https://img.shields.io/badge/platform-macOS%2013%2B-lightgrey" alt="macOS 13+">
  <img src="https://img.shields.io/badge/Apple%20Silicon-M1%2B-lightgrey" alt="Apple Silicon">
</p>

---

## Requirements

- macOS Ventura (13) or later
- **Apple Silicon** (M1 or later) — Python is downloaded automatically if needed
- Entirely local — no accounts, no sign-up, nothing leaves your Mac

## Installation

1. **[Download the latest release](../../releases/latest/download/quoth.dmg)** (a DMG — a few hundred KB).
2. Open it and **drag Quoth to Applications**.
3. The first time, **right-click Quoth → Open** and click **Open** (it's self-signed rather than App-Store signed, so macOS asks once).
4. The **waveform icon** appears in your menu bar. On first launch macOS asks for **Accessibility** permission — click **Allow** so the `⌥⇧/` hotkey works.
5. Click the icon → **Install Local TTS…** to set up local TTS (and dictation) the first time. You only see this item if the local TTS environment is missing.

The download is tiny because local TTS and dictation are **opt-in** — the first time you use each, the app downloads only what it needs: the **Kokoro** voice model (~350 MB) for local TTS, dictation **STT** models on demand (Parakeet or Whisper) when you first record, and a local **LLM** (~7.5 GB) only if you turn on **Dictation AI Cleanup**.

> **Local TTS note:** Apple Silicon only. If no Python 3.10–3.12 is found, a standalone Python is downloaded automatically.

> **Build from source:** clone the repo and run `bash build-dmg.sh` (needs Xcode Command Line Tools) to produce the DMG yourself.

> **Updating:** Quoth updates itself. It checks for new releases (automatically once a day, or on demand via **Check for Updates…**), and when one is available it offers to download, verify, and install it in place, then relaunch — no re-dragging. The updater verifies the new build carries the same signing certificate before installing, so a tampered download is rejected and your Accessibility grant survives the update. Turn the automatic check off with **Check Automatically**.

### First use

Once installed, the **waveform icon** appears in your menu bar. On first launch the app will ask for Accessibility permission — click **Allow** so it can register the global hotkey.

- **Select any text** in any app → press `⌥⇧/` → audio plays
- **Press `⌥⇧/` again** while audio is playing → stops immediately
- **Press `⌥Space`** while audio is playing → pause; press again → resume (no need to reselect the text)
- **Hold `⌥⇧'`** → talk, release → stop; the dictation panel opens (or click the menu bar icon → **Dictate…**)

The waveform icon pulses while audio is being generated and played, and switches to a **pause** glyph while paused, so you always know its state. Open the menu bar dropdown to see an approximate **progress percentage** for the current reading. (`⌥Space` only intercepts the key while audio is playing or paused, so it still types a non-breaking space at all other times.)

Text copied from PDFs, LaTeX documents, and Markdown files is automatically cleaned up before reading -- math equations, SI units, Greek letters, citations, and formatting artifacts are converted to natural spoken language.

Nothing leaves your Mac: no accounts, no stored credentials, no network calls.

## Settings

Click the **waveform icon** in the menu bar. The menu adapts to your setup — you only see settings that apply. Quoth is local-only, so there is no Backend submenu: if local TTS isn't installed yet, the menu shows **Install Local TTS…**.

### Local (Kokoro) settings

| Setting | Options |
|---------|---------|
| **Voice Mixer** | Blend the 12 curated English voices (American and British) with one slider each. *Preview* hears the current mix; *Save* applies it. Drag a single voice to 100% for a pure voice, or mix several (e.g. 70% Eric · 30% Heart). |
| **Speed** | 0.5× to 2× |

### Playback settings

| Setting | Options |
|---------|---------|
| **Sentence Pause** | Milliseconds of silence between sentences (default 400ms). Scales inversely with speed -- at 2× speed, a 400ms pause becomes 200ms. Click the menu item and type any value; set to 0 for no pause. |

Settings take effect immediately — no restart needed.

### Dictation settings

| Setting | Options |
|---------|---------|
| **Dictation → Model** | **Parakeet TDT 0.6B v3** (default, quality-first) · **Parakeet v2** (English) · **Whisper large-v3** · **Whisper large-v3-turbo** (multilingual). Models download on demand the first time they are used. |
| **Dictation AI Cleanup** | On/off (default off). When on, a local LLM does a post-pass on the transcript: removes fillers and self-corrections, fixes punctuation and casing, and preserves meaning, numbers, and names (with support for a vocabulary list). A faithfulness guard falls back to the deterministic/raw transcript if the model changes content. |
| **Deterministic cleanup** | On by default (`STT_CLEANUP`). Removes fillers (um, uh), stutters, false starts, and repeated words before any LLM pass. |

**Dictation AI Cleanup** is the only LLM cleanup pass (TTS has no rewrite pass). The default dictation cleanup model is `mlx-community/gemma-3-12b-it-qat-4bit` (`STT_CLEANUP_MODEL`), downloaded (~7.5 GB) the first time you turn it on; it runs on-device via MLX using `mlx-lm` in the shared Python venv, with a prompt tuned to resolve self-corrections ("send it to Alex, sorry, Jordan" → "Send it to Jordan.") and always capitalize sentence starts. It scored 10/10 on Quoth's dictation cleanup benchmark; `Gemma-4-E4B-it-qat-4bit` is a faster alternative.

## Dictation

Quoth also does speech-to-text, entirely on your Mac.

- **Open the dictation panel** from the menu bar icon → **Dictate…**, or **hold `⌥⇧'`** to talk and release to stop.
- The panel is a **non-activating editable text box**: words appear live as you speak — confirmed text solid, tentative words dimmed — and you can edit the transcript before sending it. Live text is provisional until the final pass replaces it.
- **Buttons:** **Paste (⏎)** pastes into the app you were in before opening the panel, **Copy (⌥⏎)** copies the transcript, **Clear** empties it, **Record/Stop** starts and stops recording, and **Esc** discards the transcript and closes the panel.
- **Paste safety:** Paste uses a pasteboard promise plus a read receipt and restores your previous clipboard after the target app reads it. If the target app never reads it, the transcript stays on the clipboard and the panel tells you so.
- **Cleanup:** deterministic filler removal (um/uh, stutters, false starts, repeated words) is on by default. Optional **Dictation AI Cleanup** runs a local LLM post-pass with a faithfulness guard that falls back to the deterministic/raw transcript if the model changes content.
- **Models:** transcription uses mlx-audio STT models — Parakeet TDT 0.6B v3 is the default (quality-first), with Whisper large-v3 / large-v3-turbo (multilingual) and Parakeet v2 (English) selectable in the **Dictation → Model** menu. Models download on demand.
- **Permissions:** Dictation needs **Microphone** permission in addition to Accessibility. It does not work in secure-input fields (such as password prompts or terminals with secure keyboard entry).

## Kokoro voices

| Name | Style |
|------|-------|
| Lily | British, bright (default) |
| Heart | Warm |
| Bella | Soft |
| Nova | Confident |
| Sarah | Gentle |
| Sky | Bright |
| Adam | Deep |
| Echo | Clear |
| Eric | Steady |
| Michael | Warm |
| Emma | British, warm |
| George | British, deep |

Open **Voice → Voice Mixer…** to blend any of these: each voice gets a 0–100% slider, and Quoth speaks a normalized weighted sum of their style packs. A single voice at 100% is saved as a plain preset, so nothing changes if you don't open the mixer.

## Uninstall

1. Quit Quoth (menu bar icon → **Quit**), then drag **Quoth.app** from your Applications folder to the Trash.
2. To also remove its helper scripts, settings, the local Python environment, and the Accessibility/Microphone grants, paste this into Terminal:

   ```bash
   rm -rf ~/.local/bin/{speak.sh,normalize.py,tts_server.py,stt_server.py,stt_clean.py,install-local.sh,quoth-audio,.bundle-version} \
          ~/.config/quoth ~/.local/share/quoth
   tccutil reset Accessibility com.quoth.app
   tccutil reset Microphone com.quoth.app
   ```

> The Kokoro, dictation, and dictation-cleanup models live in the shared Hugging Face cache (`~/.cache/huggingface`) and are left in place — delete them there if nothing else uses them.
>
> If you built from source, the repo's **`uninstall.command`** does all of the above for you.

## Troubleshooting

| Symptom | Fix |
|---------|-----|
| `⌥⇧/` does nothing | Grant Accessibility permission when prompted, or check System Settings → Privacy & Security → Accessibility |
| Waveform icon not in menu bar | Open **Quoth** from your Applications folder (or Launchpad). If it still doesn't appear, re-download the DMG and replace the app |
| Local TTS won't start | Install it from the menu bar icon → **Install Local TTS…**. Quoth sets up a Python environment automatically (downloading a standalone Python if none is found). If it fails, check `~/.local/share/quoth/tts.log` |
| Local TTS is slow | Check `~/.local/share/quoth/tts.log` for errors. The TTS daemon keeps the model loaded and warmed up in memory so requests are near-instant |
| Dictation hotkey or microphone does nothing | Grant Microphone permission when prompted, or check System Settings → Privacy & Security → Microphone → enable **Quoth**. Dictation also relies on Accessibility, already used for the hotkeys |
| Dictation doesn't work in a field | Quoth cannot record or paste into secure-input fields (password prompts, some terminals with secure keyboard entry). Use **Copy (⌥⏎)** from the panel instead |
| Local dictation won't start | The STT model downloads on demand the first time you record (needs an internet connection once). If it still fails, re-run **Install Local TTS…** and check the logs in `~/.local/share/quoth/` |
| Dictation pasted nothing | If the target app never read the pasteboard, Quoth leaves the transcript on the clipboard and says so in the panel — press `⌘V` to paste it yourself |
| Audio playback issues | Set `QUOTH_NO_QUEUE_PLAYER=1` to fall back to afplay (slower but simpler) |

## Cost

**Free.** Quoth runs entirely on your Mac with no network calls, accounts, or usage limits. Requires Apple Silicon and one-time model downloads: ~350 MB for Kokoro, STT models on demand for dictation, and ~7.5 GB only if you turn on Dictation AI Cleanup.

## License

[Unlicense](LICENSE) — public domain.

Quoth is a fork of [**Speak11**](https://github.com/smcantab/speak11) by [Stefano Martiniani](https://github.com/smcantab), extended with local-only TTS and dictation, an optional local-LLM dictation cleanup pass, a Kokoro TTS crash fix, stable code signing, and DMG distribution.

---

<details>
<summary><strong>Advanced</strong></summary>

### Config file

Settings are saved to `~/.config/quoth/config`. You can edit this file directly:

```bash
LOCAL_VOICE="bf_lily"
LOCAL_SPEED="1.00"
SENTENCE_PAUSE="400"
STT_MODEL="parakeet-v3"
STT_LANGUAGE="en"
STT_CLEANUP="on"
STT_AI_CLEANUP="off"
STT_CLEANUP_MODEL="mlx-community/gemma-3-12b-it-qat-4bit"
```

### Environment variables

Environment variables take highest priority and override both the config file and the settings app:

```bash
export LOCAL_VOICE="am_adam"                   # Kokoro voice ID
export LOCAL_SPEED="1.25"                      # 0.5 to 2.0
export SENTENCE_PAUSE="400"                    # inter-sentence pause (ms at 1× speed, default 400)
export QUOTH_IDLE_TIMEOUT="600"                # daemon idle shutdown (seconds, default 300)
export STT_MODEL="parakeet-v3"                 # "parakeet-v3" (default), "parakeet-v2", "whisper-large-v3", "whisper-large-v3-turbo"
export STT_LANGUAGE="en"                       # dictation language hint (default "en")
export STT_CLEANUP="on"                        # deterministic filler removal: "on" or "off" (default on)
export STT_AI_CLEANUP="off"                    # dictation LLM post-pass: "on" or "off" (default off)
export STT_CLEANUP_MODEL="mlx-community/gemma-3-12b-it-qat-4bit"   # MLX model for Dictation AI Cleanup
```

Debug variables (not needed for normal use):

```bash
export QUOTH_TRACE=1                         # print timing trace to stderr
export QUOTH_NO_QUEUE_PLAYER=1               # fall back to afplay (one process per sentence)
export QUOTH_PREFETCH_STT_CLEANUP=1          # pre-fetch the ~7.5 GB Dictation AI Cleanup model during Install Local TTS
export VENV_PYTHON="/path/to/python3"          # override the default venv Python
```

### Accessibility permission

The global hotkey requires Accessibility access. The app prompts for this on first launch, but if you need to grant it manually:

**System Settings → Privacy & Security → Accessibility** → enable **Quoth**

The hotkey activates automatically once access is granted.

### Microphone permission

Dictation requires Microphone access (in addition to Accessibility). The app prompts for this the first time you record. To grant it manually:

**System Settings → Privacy & Security → Microphone** → enable **Quoth**

Dictation does not work in secure-input fields, and if a field won't accept the synthesized paste, use **Copy (⌥⏎)** in the dictation panel.

### Electron apps (Beeper, Slack, VS Code, etc.)

Electron apps intercept keyboard shortcuts before macOS Services sees them. The settings app solves this by registering `⌥⇧/` as a **global hotkey** via CoreGraphics — it works at the system level and cannot be blocked by any app.

The settings app simulates `⌘C` via CGEvent to copy the current selection before calling the TTS script, so the hotkey works everywhere — including apps that don't support macOS Services.

### TTS daemon

Local TTS uses a persistent daemon (`tts_server.py`) that keeps the Kokoro model loaded in memory. When the menu bar app is running, it manages the daemon directly -- the daemon stays alive as long as the app is open. If you run `speak.sh` from the terminal without the app, the daemon starts on first request and shuts down after 5 minutes of inactivity.

Logs are written to `~/.local/share/quoth/tts.log`.

### Dictation daemon

Dictation uses its own persistent daemon (`stt_server.py`) over a Unix socket. Unlike the one-way TTS pipeline, the app and daemon hold a bidirectional session — start → audio chunks → partial events → stop → final — so live partials can stream into the panel while you speak and a final batch pass replaces the provisional text. A companion script, `stt_clean.py`, handles deterministic filler cleanup and the dictation prompt/faithfulness guard for Dictation AI Cleanup.

### Updating

[Download the latest DMG](../../releases/latest/download/quoth.dmg) and drag the new **Quoth.app** into Applications, replacing the old one. On the next launch the app redeploys its bundled helper scripts automatically (it tracks the bundle version), so the scripts in `~/.local/bin` stay in sync.

</details>
