<p align="center">
  <img src="icon.svg" width="96" height="96" alt="Quoth icon">
</p>

<h1 align="center">Quoth</h1>

<p align="center">
  Select text in any app, press <kbd>⌥</kbd><kbd>⇧</kbd><kbd>/</kbd>, hear it read aloud.<br>
  Cloud TTS via <a href="https://elevenlabs.io">ElevenLabs</a>, or local TTS via <a href="https://github.com/Blaizzy/mlx-audio">Kokoro</a> (Apple Silicon).<br>
  Runs in your menu bar.
</p>

<p align="center">
  <a href="https://unlicense.org"><img src="https://img.shields.io/badge/license-Unlicense-green" alt="License: Unlicense"></a>
  <img src="https://img.shields.io/badge/platform-macOS%2013%2B-lightgrey" alt="macOS 13+">
</p>

---

## Requirements

- macOS Ventura (13) or later
- **Cloud TTS:** a free [ElevenLabs account](https://elevenlabs.io) and API key
- **Local TTS:** Apple Silicon (M1 or later) — Python is downloaded automatically if needed

## Installation

1. **[Download the latest release](../../releases/latest/download/quoth.dmg)** (a DMG — a few hundred KB).
2. Open it and **drag Quoth to Applications**.
3. The first time, **right-click Quoth → Open** and click **Open** (it's self-signed rather than App-Store signed, so macOS asks once).
4. The **waveform icon** appears in your menu bar. On first launch macOS asks for **Accessibility** permission — click **Allow** so the `⌥⇧/` hotkey works.
5. Click the icon → paste your ElevenLabs **API Key** for cloud TTS, or open the **Backend** submenu and switch to **Local** to set up free offline TTS.

The download is tiny because local TTS and AI cleanup are **opt-in** — the first time you enable each, the app downloads only what it needs: the **Kokoro** voice model (~350 MB) for local TTS, and a local **LLM** (~2.8 GB) only if you turn on **AI Cleanup**. Cloud (ElevenLabs) needs no download.

> **Getting your API key:** sign in at [elevenlabs.io](https://elevenlabs.io) → click your profile icon → **Profile + API Key** → create or copy a key. The key needs the **Text-to-Speech** and **User Read** permissions enabled (User Read lets the menu bar show your remaining credits).

> **Local TTS note:** Apple Silicon only. If no Python 3.10–3.12 is found, a standalone Python is downloaded automatically.

> **Build from source:** clone the repo and run `bash build-dmg.sh` (needs Xcode Command Line Tools) to produce the DMG yourself.

> **Updating:** Quoth updates itself. It checks for new releases (automatically once a day, or on demand via **Check for Updates…**), and when one is available it offers to download, verify, and install it in place, then relaunch — no re-dragging. The updater verifies the new build carries the same signing certificate before installing, so a tampered download is rejected and your Accessibility grant survives the update. Turn the automatic check off with **Check Automatically**.

### First use

Once installed, the **waveform icon** appears in your menu bar. On first launch the app will ask for Accessibility permission — click **Allow** so it can register the global hotkey.

- **Select any text** in any app → press `⌥⇧/` → audio plays
- **Press `⌥⇧/` again** while audio is playing → stops immediately
- **Press `⌥Space`** while audio is playing → pause; press again → resume (no need to reselect the text)

The waveform icon pulses while audio is being generated and played, and switches to a **pause** glyph while paused, so you always know its state. Open the menu bar dropdown to see an approximate **progress percentage** for the current reading. (`⌥Space` only intercepts the key while audio is playing or paused, so it still types a non-breaking space at all other times.)

Text copied from PDFs, LaTeX documents, and Markdown files is automatically cleaned up before reading -- math equations, SI units, Greek letters, citations, and formatting artifacts are converted to natural spoken language.

Your API key is stored in your macOS Keychain — never written to a file.

## Settings

Click the **waveform icon** in the menu bar. The menu adapts to your setup — you only see settings that apply. Use the **Backend** submenu to switch between **Auto** (cloud + local fallback), **ElevenLabs** (cloud only), and **Local** (offline only).

### ElevenLabs settings

| Setting | Options |
|---------|---------|
| **Voice** | Popular presets, plus any number of named custom voices (a name + voice ID each) |
| **Model** | v3 · Flash v2.5 · Turbo v2.5 · Multilingual v2 |
| **Speed** | 0.7× to 1.2× |
| **Stability** | 0.0 (expressive) to 1.0 (steady) — controls pitch and pacing variation |
| **Similarity** | 0.0 (low) to 1.0 (high) — how closely output matches the original voice |
| **Style** | 0.0 (none) to 1.0 (max) — amplifies the voice's characteristic delivery; adds latency |
| **Speaker Boost** | On / Off — subtle enhancement to voice similarity |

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

### AI cleanup (local LLM)

| Setting | Options |
|---------|---------|
| **AI Cleanup** | On/off. When on, a local LLM rewrites the text *after* normalization so it reads more naturally aloud — expanding leftover symbols, math, and units, and dropping citation markers — without summarizing or changing meaning. Shown only when local TTS is installed (it shares the same Python venv). |

By default this runs **on-device** via MLX using `gemma-3-4b-it-qat-4bit` (downloaded the first time you turn on AI Cleanup, ~2.8 GB; sub-2s per request on Apple Silicon once warm). It is **off by default**, and if the model errors or returns something implausible, Quoth falls back to the normalized text so audio always plays.

To offload to an [Ollama](https://ollama.com) server instead (e.g. a workstation on your LAN), set `LLM_BACKEND="ollama"` and `OLLAMA_HOST` (see [Environment variables](#environment-variables)).

### ElevenLabs voices

| Name | Style |
|------|-------|
| Lily | British, raspy |
| Alice | British, confident |
| Rachel | Calm |
| Adam | Deep |
| Domi | Strong |
| Josh | Young, deep |
| Sam | Raspy |

You can also add any voice from the [ElevenLabs Voice Library](https://elevenlabs.io/voice-library) via **Voice → Add Custom Voice…** — give it a name and paste its voice ID. Added voices are saved and appear in the **Voice** menu alongside the presets; remove them under **Voice → Remove Custom Voice**.

### Kokoro voices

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
2. To also remove its helper scripts, settings, the local Python environment, the stored API key, and the Accessibility grant, paste this into Terminal:

   ```bash
   rm -rf ~/.local/bin/{speak.sh,normalize.py,tts_server.py,llm_clean.py,llm_server.py,install-local.sh,quoth-audio,.bundle-version} \
          ~/.config/quoth ~/.local/share/quoth
   security delete-generic-password -a quoth -s quoth-api-key 2>/dev/null
   tccutil reset Accessibility com.quoth.app
   ```

> The Kokoro and AI-cleanup models live in the shared Hugging Face cache (`~/.cache/huggingface`) and are left in place — delete them there if nothing else uses them.
>
> If you built from source, the repo's **`uninstall.command`** does all of the above for you.

## Troubleshooting

| Symptom | Fix |
|---------|-----|
| `⌥⇧/` does nothing | Grant Accessibility permission when prompted, or check System Settings → Privacy & Security → Accessibility |
| Waveform icon not in menu bar | Open **Quoth** from your Applications folder (or Launchpad). If it still doesn't appear, re-download the DMG and replace the app |
| HTTP 401 | API key is wrong or expired — click the menu bar icon → **API Key…** and paste a new one |
| HTTP 429 | Monthly character quota exceeded — if both backends are installed, the app automatically falls back to local TTS. On Apple Silicon with ElevenLabs only, it will offer to install local TTS as a free alternative |
| Local TTS won't start | The first time you switch to **Local**, Quoth sets up a Python environment automatically (downloading a standalone Python if none is found). If it fails, check `~/.local/share/quoth/tts.log` |
| Local TTS is slow | Check `~/.local/share/quoth/tts.log` for errors. The TTS daemon keeps the model loaded and warmed up in memory so requests are near-instant |
| Audio playback issues | Set `QUOTH_NO_QUEUE_PLAYER=1` to fall back to afplay (slower but simpler) |

## Cost

**ElevenLabs:** the free tier includes a monthly character allowance — usually sufficient for casual read-aloud use. Paid plans start at $5/month. See [elevenlabs.io/pricing](https://elevenlabs.io/pricing).

**Local (Kokoro):** completely free. Runs on your Mac with no API calls or credits. Requires Apple Silicon and a one-time ~350 MB model download.

## License

[Unlicense](LICENSE) — public domain.

Quoth is a fork of [**Speak11**](https://github.com/smcantab/speak11) by [Stefano Martiniani](https://github.com/smcantab), extended with an optional local-LLM cleanup pass, a Kokoro TTS crash fix, stable code signing, and DMG distribution.

---

<details>
<summary><strong>Advanced</strong></summary>

### Config file

Settings are saved to `~/.config/quoth/config`. You can edit this file directly:

```bash
TTS_BACKEND="auto"
TTS_BACKENDS_INSTALLED="both"
VOICE_ID="pFZP5JQG7iQjIQuC4Bku"
MODEL_ID="eleven_flash_v2_5"
STABILITY="0.50"
SIMILARITY_BOOST="0.75"
STYLE="0.00"
USE_SPEAKER_BOOST="true"
SPEED="1.00"
LOCAL_VOICE="bf_lily"
LOCAL_SPEED="1.00"
SENTENCE_PAUSE="400"
LLM_CLEANUP="off"
LLM_BACKEND="local"
```

### Environment variables

Environment variables take highest priority and override both the config file and the settings app:

```bash
export ELEVENLABS_API_KEY="your-api-key"       # overrides Keychain
export ELEVENLABS_VOICE_ID="your-voice-id"
export ELEVENLABS_MODEL_ID="eleven_multilingual_v2"
export TTS_BACKEND="local"                     # "auto" (default), "elevenlabs", or "local"
export SPEED="1.10"                            # ElevenLabs speed (0.7 to 1.2)
export STABILITY="0.50"                        # 0.0 (expressive) to 1.0 (steady)
export SIMILARITY_BOOST="0.75"                 # 0.0 to 1.0
export STYLE="0.00"                            # 0.0 to 1.0 (adds latency)
export USE_SPEAKER_BOOST="true"                # "true" or "false"
export LOCAL_VOICE="am_adam"                   # Kokoro voice ID
export LOCAL_SPEED="1.25"                      # 0.5 to 2.0
export SENTENCE_PAUSE="400"                    # inter-sentence pause (ms at 1× speed, default 400)
export QUOTH_IDLE_TIMEOUT="600"              # daemon idle shutdown (seconds, default 300)
export LLM_CLEANUP="on"                        # AI cleanup pass: "on" or "off" (default off)
export LLM_BACKEND="local"                     # "local" (on-device MLX) or "ollama"
export LLM_MODEL="mlx-community/gemma-3-4b-it-qat-4bit"   # MLX model id (local backend)
export OLLAMA_HOST="http://workstation.local:11434"      # ollama endpoint (ollama backend)
export OLLAMA_MODEL="gemma3:4b"                # ollama model tag (ollama backend)
```

Debug variables (not needed for normal use):

```bash
export QUOTH_TRACE=1                         # print timing trace to stderr
export QUOTH_NO_QUEUE_PLAYER=1               # fall back to afplay (one process per sentence)
export VENV_PYTHON="/path/to/python3"          # override the default venv Python
```

### Voice IDs

| Name | ID |
|------|----|
| Lily | `pFZP5JQG7iQjIQuC4Bku` |
| Alice | `Xb7hH8MSUJpSbSDYk0k2` |
| Rachel | `21m00Tcm4TlvDq8ikWAM` |
| Adam | `pNInz6obpgDQGcFmaJgB` |
| Domi | `AZnzlk1XvdvUeBnXmlld` |
| Josh | `TxGEqnHWrfWFTfGW9XjX` |
| Sam | `yoZ06aMxZJJ28mfd3POQ` |

### Accessibility permission

The global hotkey requires Accessibility access. The app prompts for this on first launch, but if you need to grant it manually:

**System Settings → Privacy & Security → Accessibility** → enable **Quoth**

The hotkey activates automatically once access is granted.

### Electron apps (Beeper, Slack, VS Code, etc.)

Electron apps intercept keyboard shortcuts before macOS Services sees them. The settings app solves this by registering `⌥⇧/` as a **global hotkey** via CoreGraphics — it works at the system level and cannot be blocked by any app.

The settings app simulates `⌘C` via CGEvent to copy the current selection before calling the TTS script, so the hotkey works everywhere — including apps that don't support macOS Services.

### TTS daemon

Local TTS uses a persistent daemon (`tts_server.py`) that keeps the Kokoro model loaded in memory. When the menu bar app is running, it manages the daemon directly -- the daemon stays alive as long as the app is open. If you run `speak.sh` from the terminal without the app, the daemon starts on first request and shuts down after 5 minutes of inactivity.

Logs are written to `~/.local/share/quoth/tts.log` (and `llm.log` when AI Cleanup is on).

### Updating

[Download the latest DMG](../../releases/latest/download/quoth.dmg) and drag the new **Quoth.app** into Applications, replacing the old one. On the next launch the app redeploys its bundled helper scripts automatically (it tracks the bundle version), so the scripts in `~/.local/bin` stay in sync.

To change your API key, click the menu bar icon → **API Key…**. Or set it directly via Keychain:

```bash
security add-generic-password \
  -a "quoth" \
  -s "quoth-api-key" \
  -w "your-new-key" \
  -U
```

</details>
