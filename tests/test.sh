#!/bin/bash
# test.sh — Test suite for Quoth
#
# Usage:
#   bash tests/test.sh                    # all tests (Swift compile included)
#   bash tests/test.sh --fast             # skip slow Swift compile test
#   bash tests/test.sh "normalize"        # run sections matching "normalize"
#   bash tests/test.sh --fast "STATUS"    # fast + filter by "STATUS"
#   bash tests/test.sh --list             # list all section names

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SPEAK_SH="$SCRIPT_DIR/speak.sh"
SETTINGS_SWIFT="$SCRIPT_DIR/Quoth.swift"
FAST=false
FILTER=""

for arg in "$@"; do
    case "$arg" in
        --fast) FAST=true ;;
        --list)
            grep -oP '(?<=^section ").*(?=")' "$0" 2>/dev/null || \
                grep '^section "' "$0" | sed 's/^section "//;s/"$//'
            exit 0 ;;
        *) FILTER="$arg" ;;
    esac
done

PASS=0
FAIL=0
_SKIP_SECTION=false

# Isolate tests from any real running TTS daemon
export TTS_SOCK="/tmp/quoth_test_nosock_$$"

# ── Dev venv (repo-local, gitignored, survives uninstall) ─────
# Mirrors a full install: runs install-local.sh + adds pylatexenc.
# Re-runs only when install-local.sh or install.command change.
# If install-local.sh fails (not ARM64, no internet), falls back to
# a lightweight venv with just ftfy + pylatexenc for normalization tests.
DEV_VENV="$SCRIPT_DIR/.venv"
_STAMP="$DEV_VENV/.dep-stamp"
_DEP_HASH=$(cat "$SCRIPT_DIR/install-local.sh" "$SCRIPT_DIR/install.command" | shasum | cut -d' ' -f1)
_bootstrap_venv() {
    if VENV_DIR="$DEV_VENV" bash "$SCRIPT_DIR/install-local.sh" 2>&1; then
        true
    else
        printf "  Full install failed, creating lightweight venv ...\n"
        rm -rf "$DEV_VENV"
        python3 -m venv "$DEV_VENV"
        "$DEV_VENV/bin/pip" install --quiet ftfy pylatexenc
    fi
    echo "$_DEP_HASH" > "$_STAMP"
}
if [ ! -x "$DEV_VENV/bin/python3" ]; then
    printf "Bootstrapping dev venv (full install) ...\n"
    _bootstrap_venv
elif [ "$_DEP_HASH" != "$(cat "$_STAMP" 2>/dev/null)" ]; then
    printf "Dev venv out of date, re-running install ...\n"
    _bootstrap_venv
fi
export VENV_PYTHON="$DEV_VENV/bin/python3"

# ── Helpers ──────────────────────────────────────────────────────

check() {
    $_SKIP_SECTION && return 0
    local desc="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        printf "  PASS  %s\n" "$desc"
        PASS=$((PASS + 1))
    else
        printf "  FAIL  %s\n" "$desc"
        printf "        expected: %s\n" "$(printf '%s' "$expected" | cat -v)"
        printf "        actual:   %s\n" "$(printf '%s' "$actual"   | cat -v)"
        FAIL=$((FAIL + 1))
    fi
}

check_exit() {
    $_SKIP_SECTION && return 0
    local desc="$1" expected_exit="$2"
    shift 2
    local actual_exit=0
    "$@" 2>/dev/null || actual_exit=$?
    check "$desc" "$expected_exit" "$actual_exit"
}

section() {
    if [ -n "$FILTER" ]; then
        case "$1" in
            *"$FILTER"*|*"$(echo "$FILTER" | tr '[:upper:]' '[:lower:]')"*) _SKIP_SECTION=false ;;
            *) _SKIP_SECTION=true; return 0 ;;
        esac
    fi
    printf "\n── %s\n" "$1"
}
# ── 1. Config variable priority ──────────────────────────────────

section "Config variable priority"

# Inline the sourcing logic from speak.sh so we can test it in isolation.
resolve_config() {
    local conf="$1" env_voice="${2:-}" env_speed="${3:-}" env_pause="${4:-}"
    (
        unset LOCAL_VOICE LOCAL_SPEED SENTENCE_PAUSE
        [ -n "$env_voice" ] && export LOCAL_VOICE="$env_voice"
        [ -n "$env_speed" ] && export LOCAL_SPEED="$env_speed"
        [ -n "$env_pause" ] && export SENTENCE_PAUSE="$env_pause"
        _ENV_LOCAL_VOICE="${LOCAL_VOICE:-}"
        _ENV_LOCAL_SPEED="${LOCAL_SPEED:-}"
        _ENV_SENTENCE_PAUSE="${SENTENCE_PAUSE:-}"
        _CONFIG="$conf"
        [ -f "$_CONFIG" ] && source "$_CONFIG"
        LOCAL_VOICE="${_ENV_LOCAL_VOICE:-${LOCAL_VOICE:-bf_lily}}"
        LOCAL_SPEED="${_ENV_LOCAL_SPEED:-${LOCAL_SPEED:-1.0}}"
        SENTENCE_PAUSE="${_ENV_SENTENCE_PAUSE:-${SENTENCE_PAUSE:-400}}"
        echo "${LOCAL_VOICE}|${LOCAL_SPEED}|${SENTENCE_PAUSE}"
    )
}

TMPCONF=$(mktemp)
printf 'LOCAL_VOICE="am_adam"\nLOCAL_SPEED="1.25"\nSENTENCE_PAUSE="250"\n' > "$TMPCONF"

check "no config → LOCAL_VOICE defaults to bf_lily" \
    "bf_lily" "$(resolve_config /nonexistent | cut -d'|' -f1)"
check "no config → LOCAL_SPEED defaults to 1.0" \
    "1.0" "$(resolve_config /nonexistent | cut -d'|' -f2)"
check "no config → SENTENCE_PAUSE defaults to 400" \
    "400" "$(resolve_config /nonexistent | cut -d'|' -f3)"

check "config sets LOCAL_VOICE" \
    "am_adam" "$(resolve_config "$TMPCONF" | cut -d'|' -f1)"
check "config sets LOCAL_SPEED" \
    "1.25" "$(resolve_config "$TMPCONF" | cut -d'|' -f2)"
check "config sets SENTENCE_PAUSE" \
    "250" "$(resolve_config "$TMPCONF" | cut -d'|' -f3)"

check "env overrides config LOCAL_VOICE" \
    "af_sky" "$(resolve_config "$TMPCONF" "af_sky" | cut -d'|' -f1)"
check "env overrides config LOCAL_SPEED" \
    "1.50" "$(resolve_config "$TMPCONF" "" "1.50" | cut -d'|' -f2)"
check "env overrides config SENTENCE_PAUSE" \
    "100" "$(resolve_config "$TMPCONF" "" "" "100" | cut -d'|' -f3)"

# Legacy cloud + TTS LLM keys are ignored (both removed)
TMPCONF2=$(mktemp)
printf 'TTS_BACKEND="elevenlabs"\nVOICE_ID="legacy"\nMODEL_ID="legacy"\nSPEED="9.9"\nSTABILITY="0.1"\nLLM_CLEANUP="on"\nLLM_BACKEND="ollama"\nLLM_MODEL="legacy"\nOLLAMA_HOST="http://legacy"\n' > "$TMPCONF2"
check "legacy cloud + LLM keys ignored → local defaults" \
    "bf_lily|1.0|400" "$(resolve_config "$TMPCONF2")"

rm -f "$TMPCONF" "$TMPCONF2"

# ── 2. Config file parsing edge cases ────────────────────────────

section "Config file parsing"

TMPCONF=$(mktemp)
printf '# comment\n\nLOCAL_VOICE="real-voice"\n# another comment\n' > "$TMPCONF"
check "comment lines and blank lines ignored" \
    "real-voice" "$(resolve_config "$TMPCONF" | cut -d'|' -f1)"

TMPCONF2=$(mktemp)
printf "LOCAL_VOICE='single-quoted'\n" > "$TMPCONF2"
check "single-quoted values parsed (bash)" \
    "single-quoted" "$(resolve_config "$TMPCONF2" | cut -d'|' -f1)"
rm -f "$TMPCONF" "$TMPCONF2"
# ── 2b. Config numeric validation ────────────────────────────────

section "Config numeric validation"

# Structural: speak.sh validates the local numeric config values
check "speak.sh validates LOCAL_SPEED is numeric" \
    "yes" "$(grep -q '_validate_num.*LOCAL_SPEED' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh validates SENTENCE_PAUSE is numeric" \
    "yes" "$(grep -q '_validate_num.*SENTENCE_PAUSE' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh does not validate legacy SPEED/STABILITY" \
    "no" "$(grep -q '_validate_num SPEED\|_validate_num STABILITY\|_validate_num.*USE_SPEAKER_BOOST' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh has no _ENV_SPEED legacy env capture" \
    "no" "$(grep -q '_ENV_SPEED=' "$SPEAK_SH" && echo "yes" || echo "no")"

# Functional: invalid LOCAL_SPEED falls back to default
_TMPCONF=$(mktemp)
printf 'LOCAL_SPEED="fast"\n' > "$_TMPCONF"
_result=$(
    _ENV_LOCAL_SPEED=""
    source "$_TMPCONF"
    LOCAL_SPEED="${_ENV_LOCAL_SPEED:-${LOCAL_SPEED:-1.0}}"
    if [[ "$LOCAL_SPEED" =~ ^[0-9]*\.?[0-9]+$ ]]; then echo "$LOCAL_SPEED"; else echo "1.0"; fi
)
check "invalid LOCAL_SPEED falls back to 1.0" "1.0" "$_result"

# Functional: valid LOCAL_SPEED passes through
_result=$(
    LOCAL_SPEED="1.25"
    if [[ "$LOCAL_SPEED" =~ ^[0-9]*\.?[0-9]+$ ]]; then echo "$LOCAL_SPEED"; else echo "1.0"; fi
)
check "valid LOCAL_SPEED passes through" "1.25" "$_result"

# Functional: invalid SENTENCE_PAUSE falls back to 400
printf 'SENTENCE_PAUSE="soon"\n' > "$_TMPCONF"
_result=$(
    _ENV_SENTENCE_PAUSE=""
    source "$_TMPCONF"
    SENTENCE_PAUSE="${_ENV_SENTENCE_PAUSE:-${SENTENCE_PAUSE:-400}}"
    if [[ "$SENTENCE_PAUSE" =~ ^[0-9]*\.?[0-9]+$ ]]; then echo "$SENTENCE_PAUSE"; else echo "400"; fi
)
check "invalid SENTENCE_PAUSE falls back to 400" "400" "$_result"

_result=$(
    SENTENCE_PAUSE="250"
    if [[ "$SENTENCE_PAUSE" =~ ^[0-9]*\.?[0-9]+$ ]]; then echo "$SENTENCE_PAUSE"; else echo "400"; fi
)
check "valid SENTENCE_PAUSE passes through" "250" "$_result"
rm -f "$_TMPCONF"


# ── 3. Empty / whitespace text detection ─────────────────────────

section "Empty / whitespace text detection"

is_blank() { local t="$1"; [ -z "${t//[[:space:]]/}" ] && echo "blank" || echo "nonempty"; }

check "empty string     → blank"    "blank"    "$(is_blank "")"
check "spaces only      → blank"    "blank"    "$(is_blank "   ")"
check "tab only         → blank"    "blank"    "$(is_blank $'\t')"
check "newline only     → blank"    "blank"    "$(is_blank $'\n')"
check "mixed whitespace → blank"    "blank"    "$(is_blank $' \t\n ')"
check "normal text      → nonempty" "nonempty" "$(is_blank "hello")"
check "text with spaces → nonempty" "nonempty" "$(is_blank "hello world")"
check "text with tabs   → nonempty" "nonempty" "$(is_blank $'hello\tworld')"

# ── 4. JSON encoding ─────────────────────────────────────────────
# Verify round-trip: encode then decode should return the original text.
# Note: <<< appends a newline, so we strip it from the round-trip output.

section "JSON encoding (round-trip)"

json_roundtrip() {
    local text="$1"
    local encoded
    encoded=$(python3 -c "import json,sys; print(json.dumps(sys.stdin.read()))" <<< "$text")
    # Decode and strip the trailing newline that <<< added
    python3 -c "import json,sys; s=json.loads(sys.stdin.read()); print(s[:-1] if s.endswith('\n') else s, end='')" <<< "$encoded"
}

check "plain text"      "hello world"   "$(json_roundtrip 'hello world')"
check "double quotes"   'say "hello"'   "$(json_roundtrip 'say "hello"')"
check "backslash"       'path\file'     "$(json_roundtrip 'path\file')"
check "newline"         $'line1\nline2' "$(json_roundtrip $'line1\nline2')"
check "tab"             $'col1\tcol2'   "$(json_roundtrip $'col1\tcol2')"
check "unicode"         "café résumé"   "$(json_roundtrip 'café résumé')"
check "emoji"           "hello 🎙"      "$(json_roundtrip 'hello 🎙')"
# Null bytes: bash truncates strings at \x00 (C-string limitation),
# so $'a\x00b' is already just "a" by the time python3 sees it.
check "null byte truncated by bash (not a crash)" "a" "$(json_roundtrip $'a\x00b')"

# Verify the output is actually valid JSON (python can load it)
check "output is valid JSON" "0" "$(
    python3 -c "
import json, sys
text = 'complex: \"quotes\" and \\\\backslash and \ttabs'
encoded = json.dumps(text)
decoded = json.loads(encoded)
sys.exit(0 if decoded == text else 1)
" 2>/dev/null; echo $?)"

# ── 5. PID file toggle logic ─────────────────────────────────────

section "PID file toggle logic"

simulate_toggle() {
    local pid_file="$1" fake_pid="$2"
    [ -n "$fake_pid" ] && echo "$fake_pid" > "$pid_file"
    local result="continued"
    if [ -f "$pid_file" ]; then
        local OLD_PID
        OLD_PID=$(cat "$pid_file" 2>/dev/null)
        if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
            result="stopped"
        fi
        rm -f "$pid_file"
    fi
    echo "$result"
}

TMPDIR_T=$(mktemp -d)

check "no PID file → continues" \
    "continued" "$(simulate_toggle "$TMPDIR_T/no.pid" "")"

check "stale PID (process gone) → cleans up and continues" \
    "continued" "$(simulate_toggle "$TMPDIR_T/stale.pid" "99999999")"

check "stale PID file removed after cleanup" \
    "gone" "$(
        f="$TMPDIR_T/stale2.pid"
        simulate_toggle "$f" "99999999" > /dev/null
        [ -f "$f" ] && echo "exists" || echo "gone"
    )"

# Live PID: use a real background process to test the "stop" path
check "live PID → stops playback" \
    "stopped" "$(
        sleep 60 &
        LIVE_PID=$!
        f="$TMPDIR_T/live.pid"
        echo "$LIVE_PID" > "$f"
        result=$(simulate_toggle "$f" "")
        kill "$LIVE_PID" 2>/dev/null || true
        echo "$result"
    )"

rm -rf "$TMPDIR_T"
# ── 6. Local TTS preflight (missing install → dialog + exit 1) ──

section "Local TTS preflight"

_STUBS=$(mktemp -d)
_LOG="$_STUBS/osascript.log"
printf '#!/bin/bash\nexit 0\n' > "$_STUBS/afplay"
printf '#!/bin/bash\nexit 0\n' > "$_STUBS/python3"
printf '#!/bin/bash\nexit 0\n' > "$_STUBS/pbpaste"
cat > "$_STUBS/osascript" << STUB
#!/bin/bash
case "\$*" in *"volume settings"*) echo "false"; exit 0;; esac
echo "\$*" >> "$_LOG"
echo "OK"
STUB
chmod +x "$_STUBS"/*

# Missing venv python → dialog + exit 1 (preflight happens after text read/mute)
check_exit "missing venv python → exits 1" 1 \
    bash -c 'echo "hello world" | env PATH="'"$_STUBS"':$PATH" VENV_PYTHON="'"$_STUBS"'/missing-python" QUOTH_MUTE_CHECKED=1 QUOTH_NO_QUEUE_PLAYER=1 bash "'"$SPEAK_SH"'"'
check "missing venv python → Local TTS is not installed dialog" \
    "yes" "$(grep -q 'Local TTS is not installed' "$_LOG" 2>/dev/null && echo "yes" || echo "no")"
check "missing venv python → dialog points to Install Local TTS" \
    "yes" "$(grep -q 'Install Local TTS' "$_LOG" 2>/dev/null && echo "yes" || echo "no")"

# Blank text exits 0 before preflight (no dialog)
> "$_LOG"
check_exit "blank text → exits 0 before preflight" 0 \
    bash -c 'printf "   " | env PATH="'"$_STUBS"':$PATH" VENV_PYTHON="'"$_STUBS"'/missing-python" QUOTH_MUTE_CHECKED=1 QUOTH_NO_QUEUE_PLAYER=1 bash "'"$SPEAK_SH"'"'
check "blank text → no preflight dialog" \
    "no" "$([ -s "$_LOG" ] && echo "yes" || echo "no")"

# Mute check runs before local-TTS preflight
> "$_LOG"
cat > "$_STUBS/osascript" << STUB
#!/bin/bash
case "\$*" in *"volume settings"*) echo "true"; exit 0;; esac
case "\$*" in *"Your Mac is muted"*) echo "\$*" >> "$_LOG"; echo "Cancel"; exit 1;; esac
echo "\$*" >> "$_LOG"
echo "OK"
STUB
chmod +x "$_STUBS/osascript"
check_exit "muted + missing TTS → mute dialog first, Cancel exits 0" 0 \
    bash -c 'echo "hello" | env PATH="'"$_STUBS"':$PATH" VENV_PYTHON="'"$_STUBS"'/missing-python" QUOTH_NO_QUEUE_PLAYER=1 bash "'"$SPEAK_SH"'"'
check "mute check runs before local-TTS preflight" \
    "yes" "$(grep -q 'Your Mac is muted' "$_LOG" 2>/dev/null && echo "yes" || echo "no")"

# Missing tts_server.py next to speak.sh → dialog + exit 1
_TMPDIR_S=$(mktemp -d)
cp "$SPEAK_SH" "$_TMPDIR_S/speak.sh"
chmod +x "$_TMPDIR_S/speak.sh"
> "$_LOG"
cat > "$_STUBS/osascript" << STUB
#!/bin/bash
case "\$*" in *"volume settings"*) echo "false"; exit 0;; esac
echo "\$*" >> "$_LOG"
echo "OK"
STUB
chmod +x "$_STUBS/osascript"
check_exit "missing tts_server.py → exits 1" 1 \
    bash -c 'echo "hello" | env PATH="'"$_STUBS"':$PATH" VENV_PYTHON="'"$_STUBS"'/python3" QUOTH_MUTE_CHECKED=1 QUOTH_NO_QUEUE_PLAYER=1 bash "'"$_TMPDIR_S/speak.sh"'"'
check "missing tts_server.py → Local TTS is not installed dialog" \
    "yes" "$(grep -q 'Local TTS is not installed' "$_LOG" 2>/dev/null && echo "yes" || echo "no")"

rm -rf "$_STUBS" "$_TMPDIR_S"


# ── 7. speak.sh shellcheck / syntax ──────────────────────────────

section "speak.sh syntax"

check "bash syntax valid" "0" "$(bash -n "$SPEAK_SH" 2>/dev/null; echo $?)"

if command -v shellcheck &>/dev/null; then
    check "shellcheck passes" "0" "$(shellcheck -S warning "$SPEAK_SH" 2>/dev/null; echo $?)"
else
    printf "  SKIP  shellcheck not installed\n"
fi
# ── 8. install.command syntax + structure ─────────────────────────

section "install.command syntax + structure"

check "bash syntax valid" "0" "$(bash -n "$SCRIPT_DIR/install.command" 2>/dev/null; echo $?)"

# Config write must be top-level, not nested inside the settings app block.
check "config write is not nested inside settings if block" \
    "yes" "$(grep -m1 '^_EXISTING_CONFIG=' "$SCRIPT_DIR/install.command" >/dev/null && echo "yes" || echo "no")"

# Done dialog must condition the local TTS message on mlx_ok.
check "done dialog conditions local TTS message on mlx_ok" \
    "yes" "$(grep -B3 'Local TTS is ready\|Kokoro voice' "$SCRIPT_DIR/install.command" | grep -q 'mlx_ok' && echo "yes" || echo "no")"

check "requires Apple Silicon (arm64)" \
    "yes" "$(grep -q 'uname -m.*arm64' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "arm64 failure shows dialog and exits 1" \
    "yes" "$(awk '/IS_ARM64/,/^fi/' "$SCRIPT_DIR/install.command" | grep -q 'display dialog' && awk '/IS_ARM64/,/^fi/' "$SCRIPT_DIR/install.command" | grep -q 'exit 1' && echo "yes" || echo "no")"

check "arm64 dialog says local TTS only / no cloud fallback" \
    "yes" "$(grep -q 'Apple Silicon Mac' "$SCRIPT_DIR/install.command" && grep -q 'no cloud fallback' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "no backend choice dialog / mapping" \
    "no" "$(grep -q '_CFG_BACKEND\|ElevenLabs Only\|ElevenLabs will be used' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "no API key prompt/validation/Keychain storage" \
    "no" "$(grep -q 'validate_api_key\|prompt_api_key\|ELEVENLABS_API_KEY\|v1/user/subscription\|add-generic-password' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "installs local TTS unconditionally" \
    "yes" "$(grep -q 'bash "\$SCRIPT_DIR/install-local.sh"' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "copies stt_server.py" \
    "yes" "$(grep -q 'cp -f.*stt_server.py' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "copies stt_clean.py" \
    "yes" "$(grep -q 'cp -f.*stt_clean.py' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "Info.plist has NSMicrophoneUsageDescription" \
    "yes" "$(grep -q 'NSMicrophoneUsageDescription' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "Info.plist mic description mentions dictation" \
    "yes" "$(grep -A1 'NSMicrophoneUsageDescription' "$SCRIPT_DIR/install.command" | grep -q 'transcribe dictation' && echo "yes" || echo "no")"
# ── 9. uninstall.command syntax ──────────────────────────────

section "uninstall.command syntax"

check "bash syntax valid" "0" "$(bash -n "$SCRIPT_DIR/uninstall.command" 2>/dev/null; echo $?)"

check "uninstall.command: no Keychain API key removal" \
    "no" "$(grep -qi 'Keychain\|generic-password\|ELEVENLABS_API_KEY\|api key' "$SCRIPT_DIR/uninstall.command" && echo "yes" || echo "no")"

for _f in speak.sh tts_server.py stt_server.py stt_clean.py normalize.py install-local.sh uninstall.command quoth-audio; do
    check "uninstall.command removes $_f" \
        "yes" "$(grep -q "rm -f.*$_f" "$SCRIPT_DIR/uninstall.command" && echo "yes" || echo "no")"
done
check "uninstall.command: does not remove llm_clean.py" \
    "no" "$(grep -q 'llm_clean\.py' "$SCRIPT_DIR/uninstall.command" && echo "yes" || echo "no")"
check "uninstall.command: does not remove llm_server.py" \
    "no" "$(grep -q 'llm_server\.py' "$SCRIPT_DIR/uninstall.command" && echo "yes" || echo "no")"
# ── 10. Swift source structure ────────────────────────────────────

section "Quoth.swift structure"

# Respeak support methods
check "Swift: handleHotkey method exists" \
    "yes" "$(grep -q 'func handleHotkey' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
check "Swift: runSpeak method exists" \
    "yes" "$(grep -q 'func runSpeak' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
check "Swift: killCurrentProcess method exists" \
    "yes" "$(grep -q 'func killCurrentProcess' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
check "Swift: calculateRemainingText method exists" \
    "yes" "$(grep -q 'func calculateRemainingText' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

# calculateRemainingText uses per-sentence offset from STATUS_FILE
check "Swift: calculateRemainingText uses sentence offset for position" \
    "yes" "$(grep -q 'charOffset + Int' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

check "Swift: respeak method exists" \
    "yes" "$(grep -q 'func respeak' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
check "Swift: scheduleRespeak method exists" \
    "yes" "$(grep -q 'func scheduleRespeak' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
check "Swift: speakGeneration property exists" \
    "yes" "$(grep -q 'speakGeneration' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
check "Swift: speakLock property exists" \
    "yes" "$(grep -q 'speakLock' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

# ElevenLabs / cloud symbols are gone
for _sym in ELEVENLABS ElevenLabs elevenlabs readAPIKey saveAPIKey manageAPIKey \
            fetchCredits cachedCredits validateAPIKey showAPIKeyDialog \
            ttsBackend TTS_BACKEND TTS_BACKENDS_INSTALLED VOICE_ID MODEL_ID \
            STABILITY SIMILARITY_BOOST USE_SPEAKER_BOOST CustomVoice \
            custom_voices.json pickBackend buildBackendItems showEl showLocal \
            pickSpeed pickVoice; do
    if grep -q "$_sym" "$SETTINGS_SWIFT"; then _found="yes"; else _found="no"; fi
    check "Swift: no $_sym symbol" "no" "$_found"
done

# Respeak wired into local settings actions (scheduleRespeak called after config.save)
check "Swift: pickLocalSpeed calls scheduleRespeak" \
    "yes" "$(awk '/func pickLocalSpeed/,/^    \}/' "$SETTINGS_SWIFT" | grep -q 'scheduleRespeak' && echo "yes" || echo "no")"
check "Swift: editSentencePause calls scheduleRespeak" \
    "yes" "$(awk '/func editSentencePause/,/^    \}/' "$SETTINGS_SWIFT" | grep -q 'scheduleRespeak' && echo "yes" || echo "no")"


# ── 11. Swift compile (slow ~15s) ────────────────────────────────

section "Quoth.swift compile"

if $FAST; then
    printf "  SKIP  (--fast mode)\n"
elif ! xcrun swiftc --version &>/dev/null; then
    printf "  SKIP  swiftc not found\n"
else
    TMPBIN=$(mktemp)
    rm -f "$TMPBIN"
    printf "        compiling… (this takes ~15s)\n"
    if xcrun swiftc "$SETTINGS_SWIFT" -o "$TMPBIN" -O 2>/dev/null; then
        check "compiles without errors" "yes" "yes"
        check "binary is executable"    "yes" "$( [ -x "$TMPBIN" ] && echo yes || echo no )"
        rm -f "$TMPBIN"
    else
        check "compiles without errors" "yes" "no"
    fi
fi
# ── 12. speak.sh local-only config wiring ────────────────────────

section "speak.sh local-only config wiring"

for _v in LOCAL_VOICE LOCAL_SPEED SENTENCE_PAUSE; do
    check "speak.sh: saves _ENV_$_v before config sourcing" \
        "yes" "$(grep -q "_ENV_$_v=" "$SPEAK_SH" && echo "yes" || echo "no")"
done

check "speak.sh: LOCAL_VOICE env overrides config" \
    "yes" "$(grep -q '_ENV_LOCAL_VOICE:-' "$SPEAK_SH" && echo "yes" || echo "no")"
check "speak.sh: LOCAL_SPEED env overrides config" \
    "yes" "$(grep -q '_ENV_LOCAL_SPEED:-' "$SPEAK_SH" && echo "yes" || echo "no")"
check "speak.sh: SENTENCE_PAUSE env overrides config" \
    "yes" "$(grep -q '_ENV_SENTENCE_PAUSE:-' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: no TTS_BACKEND" \
    "no" "$(grep -q 'TTS_BACKEND' "$SPEAK_SH" && echo "yes" || echo "no")"
check "speak.sh: no ELEVENLABS / ElevenLabs" \
    "no" "$(grep -qi 'elevenlabs' "$SPEAK_SH" && echo "yes" || echo "no")"
check "speak.sh: no run_elevenlabs_tts" \
    "no" "$(grep -q 'run_elevenlabs_tts' "$SPEAK_SH" && echo "yes" || echo "no")"
check "speak.sh: no legacy VOICE_ID/MODEL_ID/STABILITY/SIMILARITY_BOOST/STYLE/USE_SPEAKER_BOOST" \
    "no" "$(grep -qE '\b(VOICE_ID|MODEL_ID|STABILITY|SIMILARITY_BOOST|USE_SPEAKER_BOOST|STYLE)\b' "$SPEAK_SH" && echo "yes" || echo "no")"
check "speak.sh: no curl / cloud API calls" \
    "no" "$(grep -q '\bcurl\b' "$SPEAK_SH" && echo "yes" || echo "no")"

# TTS AI cleanup removed from speak.sh
for _sym in LLM_CLEANUP LLM_BACKEND LLM_MODEL OLLAMA_HOST OLLAMA_MODEL \
            LLM_SOCK LLM_LOG llm_clean_text llm_daemon_request start_llm_daemon \
            llm_clean.py llm_server.py _ENV_LLM; do
    if grep -q "$_sym" "$SPEAK_SH"; then _found="yes"; else _found="no"; fi
    check "speak.sh: no $_sym (TTS AI cleanup removed)" "no" "$_found"
done



# ── 12. PID file uses quoth_tts prefix ─────────────────────────

section "PID file prefix"

check "speak.sh uses quoth_tts.pid" \
    "yes" "$(grep -q 'quoth_tts\.pid' "$SPEAK_SH" && echo "yes" || echo "no")"
check "speak.sh does not use elevenlabs_tts.pid" \
    "yes" "$(! grep -q 'elevenlabs_tts\.pid' "$SPEAK_SH" && echo "yes" || echo "no")"
check "speak.sh uses quoth_tts_ temp file prefix" \
    "yes" "$(grep -q 'quoth_tts_' "$SPEAK_SH" && echo "yes" || echo "no")"
# ── 13. Local-only pipeline (no cloud calls, cloud env vars ignored) ──

section "Local-only pipeline (no cloud fallback)"

_STUBS=$(mktemp -d)
_MARKERS="$_STUBS/markers"
mkdir -p "$_MARKERS"
_LOG="$_STUBS/osascript.log"

# curl stub: mark if ever called
cat > "$_STUBS/curl" << STUB
#!/bin/bash
touch "$_MARKERS/curl_called"
printf "200"
STUB
printf '#!/bin/bash\nexit 0\n' > "$_STUBS/osascript"
printf '#!/bin/bash\nexit 0\n' > "$_STUBS/afplay"
printf '#!/bin/bash\necho "estimated duration: 1.000000 sec"\n' > "$_STUBS/afinfo"
# python3 stub: fake tts_server.py --oneshot, fail daemon start, pass through otherwise
cat > "$_STUBS/python3" << STUB
#!/bin/bash
_oneshot=false; _out=""; _prev=""
for arg in "\$@"; do
    [ "\$arg" = "--oneshot" ] && _oneshot=true
    [ "\$_prev" = "--out" ] && _out="\$arg"
    _prev="\$arg"
done
if \$_oneshot; then
    touch "$_MARKERS/mlx_called"
    printf "RIFF" > "\${_out:-quoth.wav}"
    exit 0
fi
for arg in "\$@"; do
    case "\$arg" in *tts_server.py) exit 1;; esac
done
/usr/bin/python3 "\$@"
STUB
chmod +x "$_STUBS"/*

# Cloud env vars are ignored; local pipeline runs and curl is never called
rm -f "$_MARKERS/curl_called" "$_MARKERS/mlx_called"
check_exit "local pipeline exits 0 with cloud env vars set" 0 \
    bash -c 'echo "hello" | env PATH="'"$_STUBS"':$PATH" VENV_PYTHON="'"$_STUBS"'/python3" TTS_BACKEND=elevenlabs TTS_BACKENDS_INSTALLED=elevenlabs ELEVENLABS_API_KEY=fake QUOTH_MUTE_CHECKED=1 QUOTH_NO_QUEUE_PLAYER=1 bash "'"$SPEAK_SH"'"'
check "local pipeline → mlx_audio called" \
    "yes" "$([ -f "$_MARKERS/mlx_called" ] && echo "yes" || echo "no")"
check "local pipeline → curl NOT called" \
    "no" "$([ -f "$_MARKERS/curl_called" ] && echo "yes" || echo "no")"

# Default (no backend env at all) also routes local
rm -f "$_MARKERS/curl_called" "$_MARKERS/mlx_called"
check_exit "default invocation exits 0 (local)" 0 \
    bash -c 'echo "hello" | env PATH="'"$_STUBS"':$PATH" VENV_PYTHON="'"$_STUBS"'/python3" QUOTH_MUTE_CHECKED=1 QUOTH_NO_QUEUE_PLAYER=1 bash "'"$SPEAK_SH"'"'
check "default invocation → mlx_audio called" \
    "yes" "$([ -f "$_MARKERS/mlx_called" ] && echo "yes" || echo "no")"
check "default invocation → curl NOT called" \
    "no" "$([ -f "$_MARKERS/curl_called" ] && echo "yes" || echo "no")"

rm -rf "$_STUBS"
# ── 14. Local TTS generation failure ─────────────────────────────

section "Local TTS generation failure"

_STUBS=$(mktemp -d)
_LOG="$_STUBS/osascript.log"
printf '#!/bin/bash\nexit 0\n' > "$_STUBS/afplay"

# osascript: log dialog calls (ignore volume queries from mute check)
cat > "$_STUBS/osascript" << STUB
#!/bin/bash
case "\$*" in *"volume settings"*) echo "false"; exit 0;; esac
echo "\$*" >> "$_LOG"
echo "OK"
STUB

# python3: mlx_audio call fails with exit 1
cat > "$_STUBS/python3" << 'PYSTUB'
#!/bin/bash
for arg in "$@"; do
    [ "$arg" = "--oneshot" ] && exit 1   # one-shot local TTS fails
done
exit 1  # fail everything else (e.g. daemon start) too
PYSTUB
chmod +x "$_STUBS"/*

check_exit "local TTS generation failure → exits 1" 1 \
    bash -c 'echo "hello" | env PATH="'"$_STUBS"':$PATH" VENV_PYTHON="'"$_STUBS"'/python3" QUOTH_MUTE_CHECKED=1 QUOTH_NO_QUEUE_PLAYER=1 bash "'"$SPEAK_SH"'"'

# Check that the dialog specifically mentions local/generation failure, not just any dialog
check "local TTS failure → error dialog mentions generation" \
    "yes" "$(grep -qi 'generat' "$_LOG" 2>/dev/null && echo "yes" || echo "no")"

# Failure dialog mentions repairing local TTS, not a cloud fallback
check "local TTS failure → no cloud fallback language" \
    "no" "$(grep -qi 'elevenlabs\|cloud\|API key' "$_LOG" 2>/dev/null && echo "yes" || echo "no")"

rm -rf "$_STUBS"
# ── 15. install-local.sh syntax ──────────────────────────────────

section "install-local.sh syntax"

check "bash syntax valid" "0" "$(bash -n "$SCRIPT_DIR/install-local.sh" 2>/dev/null; echo $?)"

check "install-local.sh requires arm64" \
    "yes" "$(grep -q 'uname -m.*arm64' "$SCRIPT_DIR/install-local.sh" && echo "yes" || echo "no")"

check "install-local.sh fails on non-Apple-Silicon" \
    "yes" "$(awk '/uname -m.*arm64/,/^fi/' "$SCRIPT_DIR/install-local.sh" | grep -q 'exit 1' && echo "yes" || echo "no")"

check "install-local.sh installs phonemizer-fork (not upstream phonemizer)" \
    "yes" "$(grep -q 'phonemizer-fork' "$SCRIPT_DIR/install-local.sh" && echo "yes" || echo "no")"

check "install-local.sh does not install upstream phonemizer (only -fork)" \
    "0" "$(grep 'pip install' "$SCRIPT_DIR/install-local.sh" | grep -oE 'phonemizer[^ ]*' | grep -cxv 'phonemizer-fork')"

check "install-local.sh upgrades existing venvs from phonemizer to phonemizer-fork" \
    "yes" "$(grep -q 'pip.*uninstall.*phonemizer' "$SCRIPT_DIR/install-local.sh" && \
             grep -q 'pip.*install phonemizer-fork' "$SCRIPT_DIR/install-local.sh" && echo "yes" || echo "no")"

# Local-only config handling
_STRIP_BLOCK=$(awk '/while IFS= read -r line; do/{f=1} f{print} f&&/done < "\$_CONFIG"/{exit}' "$SCRIPT_DIR/install-local.sh")
check "install-local.sh strips legacy cloud keys from existing config" \
    "yes" "$(echo "$_STRIP_BLOCK" | grep -q 'TTS_BACKEND=\*|TTS_BACKENDS_INSTALLED=\*|VOICE_ID=\*|MODEL_ID=\*|STABILITY=\*|SIMILARITY_BOOST=\*|STYLE=\*|USE_SPEAKER_BOOST=\*|SPEED=\*' && echo "yes" || echo "no")"

check "install-local.sh strips legacy LLM_*/OLLAMA_* keys from existing config" \
    "yes" "$(echo "$_STRIP_BLOCK" | grep -q 'LLM_' && echo "$_STRIP_BLOCK" | grep -q 'OLLAMA_' && echo "yes" || echo "no")"

check "install-local.sh never writes TTS_BACKEND/TTS_BACKENDS_INSTALLED" \
    "no" "$(grep -qE '^[[:space:]]*(TTS_BACKEND|TTS_BACKENDS_INSTALLED)="' "$SCRIPT_DIR/install-local.sh" && echo "yes" || echo "no")"

_LOCAL_CFG=$(awk "/cat > \"\\\$_CONFIG\" << 'EOF'/{f=1;next} f&&/^EOF\$/{exit} f{print}" "$SCRIPT_DIR/install-local.sh")
check "install-local.sh new config has exactly 8 keys" \
    "8" "$(printf '%s\n' "$_LOCAL_CFG" | grep -c '^[A-Z_]*=')"
check "install-local.sh default LOCAL_VOICE bf_lily" \
    "yes" "$(printf '%s\n' "$_LOCAL_CFG" | grep -q '^LOCAL_VOICE="bf_lily"$' && echo "yes" || echo "no")"
check "install-local.sh default LOCAL_SPEED 1.0" \
    "yes" "$(printf '%s\n' "$_LOCAL_CFG" | grep -q '^LOCAL_SPEED="1.0"$' && echo "yes" || echo "no")"
check "install-local.sh default SENTENCE_PAUSE 400" \
    "yes" "$(printf '%s\n' "$_LOCAL_CFG" | grep -q '^SENTENCE_PAUSE="400"$' && echo "yes" || echo "no")"
check "install-local.sh default STT_MODEL parakeet-v3" \
    "yes" "$(printf '%s\n' "$_LOCAL_CFG" | grep -q '^STT_MODEL="parakeet-v3"$' && echo "yes" || echo "no")"
check "install-local.sh default STT_LANGUAGE en" \
    "yes" "$(printf '%s\n' "$_LOCAL_CFG" | grep -q '^STT_LANGUAGE="en"$' && echo "yes" || echo "no")"
check "install-local.sh default STT_CLEANUP on" \
    "yes" "$(printf '%s\n' "$_LOCAL_CFG" | grep -q '^STT_CLEANUP="on"$' && echo "yes" || echo "no")"
check "install-local.sh default STT_AI_CLEANUP off" \
    "yes" "$(printf '%s\n' "$_LOCAL_CFG" | grep -q '^STT_AI_CLEANUP="off"$' && echo "yes" || echo "no")"
check "install-local.sh default STT_CLEANUP_MODEL gemma-3-12b-it-qat-4bit" \
    "yes" "$(printf '%s\n' "$_LOCAL_CFG" | grep -q '^STT_CLEANUP_MODEL="mlx-community/gemma-3-12b-it-qat-4bit"$' && echo "yes" || echo "no")"
check "install-local.sh new config has no LLM_CLEANUP/LLM_BACKEND" \
    "no" "$(printf '%s\n' "$_LOCAL_CFG" | grep -qE '^(LLM_CLEANUP|LLM_BACKEND|LLM_MODEL|OLLAMA_HOST|OLLAMA_MODEL)=' && echo "yes" || echo "no")"

# Simulation: existing config keeps local+STT settings, legacy cloud + LLM keys stripped
_SIM_CONFIG=$(mktemp)
cat > "$_SIM_CONFIG" << 'SIMCFG'
TTS_BACKEND="elevenlabs"
TTS_BACKENDS_INSTALLED="both"
VOICE_ID="legacy-voice"
MODEL_ID="eleven_multilingual_v2"
STABILITY="0.80"
SIMILARITY_BOOST="0.30"
STYLE="0.60"
USE_SPEAKER_BOOST="false"
SPEED="1.3"
LLM_CLEANUP="on"
LLM_BACKEND="ollama"
LLM_MODEL="mlx-community/legacy"
OLLAMA_HOST="http://localhost:11434"
OLLAMA_MODEL="gemma3:4b"
LOCAL_VOICE="am_adam"
LOCAL_SPEED="1.2"
SENTENCE_PAUSE="250"
STT_MODEL="parakeet-v2"
STT_LANGUAGE="en"
STT_CLEANUP="on"
STT_AI_CLEANUP="off"
STT_CLEANUP_MODEL="mlx-community/gemma-3-12b-it-qat-4bit"
SIMCFG
_SIM_OUT=$(mktemp)
while IFS= read -r line; do
    case "$line" in
        TTS_BACKEND=*|TTS_BACKENDS_INSTALLED=*|VOICE_ID=*|MODEL_ID=*|STABILITY=*|SIMILARITY_BOOST=*|STYLE=*|USE_SPEAKER_BOOST=*|SPEED=*|LLM_*=*|OLLAMA_*=*)
            ;;
        *)
            printf '%s\n' "$line" ;;
    esac
done < "$_SIM_CONFIG" > "$_SIM_OUT"
check "strip sim: legacy cloud keys removed" \
    "0" "$(grep -cE '^(TTS_BACKEND|TTS_BACKENDS_INSTALLED|VOICE_ID|MODEL_ID|STABILITY|SIMILARITY_BOOST|STYLE|USE_SPEAKER_BOOST|SPEED)=' "$_SIM_OUT" || true)"
check "strip sim: legacy LLM_*/OLLAMA_* keys removed" \
    "0" "$(grep -cE '^(LLM_|OLLAMA_)' "$_SIM_OUT" || true)"
check "strip sim: LOCAL_VOICE preserved" \
    "am_adam" "$(grep '^LOCAL_VOICE=' "$_SIM_OUT" | cut -d'"' -f2)"
check "strip sim: LOCAL_SPEED preserved" \
    "1.2" "$(grep '^LOCAL_SPEED=' "$_SIM_OUT" | cut -d'"' -f2)"
check "strip sim: SENTENCE_PAUSE preserved" \
    "250" "$(grep '^SENTENCE_PAUSE=' "$_SIM_OUT" | cut -d'"' -f2)"
check "strip sim: STT_MODEL preserved" \
    "parakeet-v2" "$(grep '^STT_MODEL=' "$_SIM_OUT" | cut -d'"' -f2)"
check "strip sim: STT_CLEANUP_MODEL preserved" \
    "mlx-community/gemma-3-12b-it-qat-4bit" "$(grep '^STT_CLEANUP_MODEL=' "$_SIM_OUT" | cut -d'"' -f2)"
rm -f "$_SIM_CONFIG" "$_SIM_OUT"

# ── 16. Respeak support: play_audio, TEXT_FILE, STATUS_FILE ──────

section "Respeak support (play_audio, TEXT_FILE, STATUS_FILE)"

check "speak.sh defines play_audio function" \
    "yes" "$(grep -q '^play_audio()' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh defines TEXT_FILE path" \
    "yes" "$(grep -q 'TEXT_FILE=.*quoth_text' "$SPEAK_SH" && echo "yes" || echo "no")"
check "speak.sh defines STATUS_FILE path" \
    "yes" "$(grep -q 'STATUS_FILE=.*quoth_status' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh writes TEXT_FILE" \
    "yes" "$(grep -q 'printf.*TEXT.*TEXT_FILE\|> "$TEXT_FILE"\|>"$TEXT_FILE"' "$SPEAK_SH" && echo "yes" || echo "no")"

check "play_audio writes STATUS_FILE with afinfo duration fallback" \
    "yes" "$(grep -q 'afinfo.*STATUS_FILE\|STATUS_FILE.*afinfo\|STATUS_FILE' "$SPEAK_SH" && grep -q 'afinfo' "$SPEAK_SH" && echo "yes" || echo "no")"

check "play_audio: writes offset and len to STATUS_FILE" \
    "yes" "$(awk '/^play_audio\(\)/,/^}/' "$SPEAK_SH" | grep -q '${1:-0}.*${2:-0}' && echo "yes" || echo "no")"

# Functional test: local pipeline creates TEXT_FILE + STATUS_FILE
_STUBS=$(mktemp -d)
_TESTTMP=$(mktemp -d)
printf '#!/bin/bash\nexit 0\n' > "$_STUBS/osascript"
printf '#!/bin/bash\nexit 0\n' > "$_STUBS/afplay"
cat > "$_STUBS/afinfo" << 'STUB'
#!/bin/bash
echo "estimated duration: 5.000000 sec"
STUB
cat > "$_STUBS/python3" << PYSTUB
#!/bin/bash
_oneshot=false; _out=""; _prev=""
for arg in "\$@"; do
    [ "\$arg" = "--oneshot" ] && _oneshot=true
    [ "\$_prev" = "--out" ] && _out="\$arg"
    _prev="\$arg"
done
if \$_oneshot; then
    printf "RIFF" > "\${_out:-quoth.wav}"
    dd if=/dev/zero bs=48 count=5000 >> "\${_out:-quoth.wav}" 2>/dev/null
    exit 0
fi
for arg in "\$@"; do
    case "\$arg" in *tts_server.py) exit 1;; esac
done
/usr/bin/python3 "\$@"
PYSTUB
chmod +x "$_STUBS"/*

echo "Hello world. This is a test sentence." | \
    env PATH="$_STUBS:$PATH" VENV_PYTHON="$_STUBS/python3" TMPDIR="$_TESTTMP" QUOTH_MUTE_CHECKED=1 QUOTH_NO_QUEUE_PLAYER=1 \
    bash "$SPEAK_SH" >/dev/null 2>&1 || true

check "TEXT_FILE created with piped text" \
    "Hello world. This is a test sentence." "$(cat "$_TESTTMP/quoth_text" 2>/dev/null)"

check "STATUS_FILE created" \
    "yes" "$([ -f "$_TESTTMP/quoth_status" ] && echo "yes" || echo "no")"

check "STATUS_FILE has four lines (epoch, duration, offset, len)" \
    "4" "$([ -f "$_TESTTMP/quoth_status" ] && wc -l < "$_TESTTMP/quoth_status" | tr -d ' ' || echo "0")"

_STATUS_EPOCH=$(head -1 "$_TESTTMP/quoth_status" 2>/dev/null || echo "0")
_STATUS_EPOCH=${_STATUS_EPOCH%%.*}
_NOW_EPOCH=$(date +%s)
_EPOCH_DIFF=$(( ${_NOW_EPOCH:-0} - ${_STATUS_EPOCH:-0} ))
check "STATUS_FILE epoch is recent (within 60s)" \
    "yes" "$([ "$_EPOCH_DIFF" -ge 0 ] && [ "$_EPOCH_DIFF" -le 60 ] && echo "yes" || echo "no")"

_STATUS_DUR=$(sed -n '2p' "$_TESTTMP/quoth_status" 2>/dev/null || echo "0")
check "STATUS_FILE contains WAV-derived audio duration (~5s)" \
    "yes" "$(echo "$_STATUS_DUR" | awk '{if ($1 >= 4.5 && $1 <= 5.1) print "yes"; else print "no"}')"

rm -rf "$_STUBS" "$_TESTTMP"
# ── 17. Derive lang_code from voice ──────────────────────────────

section "Derive lang_code from voice"

check "speak.sh derives lang_code from LOCAL_VOICE" \
    "yes" "$(grep -q 'LOCAL_VOICE:0:1' "$SPEAK_SH" && echo "yes" || echo "no")"

_STUBS=$(mktemp -d)
_TESTTMP=$(mktemp -d)
printf '#!/bin/bash\nexit 0\n' > "$_STUBS/osascript"
printf '#!/bin/bash\nexit 0\n' > "$_STUBS/afplay"
cat > "$_STUBS/afinfo" << 'STUB'
#!/bin/bash
echo "estimated duration: 2.000000 sec"
STUB

cat > "$_STUBS/python3" << PYSTUB
#!/bin/bash
_out=""; _prev=""
for arg in "\$@"; do
    [ "\$_prev" = "--out" ] && _out="\$arg"
    _prev="\$arg"
done
for arg in "\$@"; do
    if [ "\$arg" = "--oneshot" ]; then
        prev=""
        for a in "\$@"; do
            if [ "\$prev" = "--lang_code" ]; then
                printf "%s" "\$a" > "$_TESTTMP/captured_lang"
            fi
            prev="\$a"
        done
        printf "RIFF" > "\${_out:-quoth.wav}"
        exit 0
    fi
done
exit 1
PYSTUB
chmod +x "$_STUBS"/*

echo "test" | env PATH="$_STUBS:$PATH" VENV_PYTHON="$_STUBS/python3" TMPDIR="$_TESTTMP" LOCAL_VOICE=af_heart QUOTH_MUTE_CHECKED=1 QUOTH_NO_QUEUE_PLAYER=1 \
    bash "$SPEAK_SH" >/dev/null 2>&1 || true
check "af_heart → lang_code 'a'" \
    "a" "$(cat "$_TESTTMP/captured_lang" 2>/dev/null)"

rm -f "$_TESTTMP/captured_lang"
echo "test" | env PATH="$_STUBS:$PATH" VENV_PYTHON="$_STUBS/python3" TMPDIR="$_TESTTMP" LOCAL_VOICE=bf_emma QUOTH_MUTE_CHECKED=1 QUOTH_NO_QUEUE_PLAYER=1 \
    bash "$SPEAK_SH" >/dev/null 2>&1 || true
check "bf_emma → lang_code 'b'" \
    "b" "$(cat "$_TESTTMP/captured_lang" 2>/dev/null)"

rm -rf "$_STUBS" "$_TESTTMP"
# ── 18. Swift local-only config + dictation keys ─────────────────

section "Swift local-only + dictation config"

check "Swift: pickLanguage removed" \
    "yes" "$(! grep -q 'func pickLanguage' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

# Local TTS config keys and defaults
check "Swift: localVoice default bf_lily" \
    "yes" "$(grep -q 'var localVoice.*= "bf_lily"' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
check "Swift: localSpeed default 1.0" \
    "yes" "$(grep -q 'var localSpeed.*= 1.0' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
check "Swift: sentencePause default 400" \
    "yes" "$(grep -q 'var sentencePause.*= 400' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

for _k in LOCAL_VOICE LOCAL_SPEED SENTENCE_PAUSE; do
    check "Swift: Config load handles $_k" \
        "yes" "$(grep -q "case \"$_k\"" "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
    check "Swift: Config save writes $_k" \
        "yes" "$(grep -q "$_k=" "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
done

# TTS AI cleanup config/lifecycle is gone
for _sym in llmCleanup llmBackend llmDaemonProcess startLLMDaemon stopLLMDaemon \
            updateLLMDaemon needsLLMDaemon llmServerPath toggleLLMCleanup \
            LLM_CLEANUP LLM_BACKEND LLM_MODEL OLLAMA_HOST OLLAMA_MODEL \
            llm_clean.py llm_server.py; do
    if grep -q "$_sym" "$SETTINGS_SWIFT"; then _found="yes"; else _found="no"; fi
    check "Swift: no $_sym (TTS AI cleanup removed)" "no" "$_found"
done

# Dictation config keys and defaults
check "Swift: sttModel default parakeet-v3" \
    "yes" "$(grep -q 'var sttModel.*= "parakeet-v3"' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
check "Swift: sttLanguage default en" \
    "yes" "$(grep -q 'var sttLanguage.*= "en"' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
check "Swift: sttCleanup default true" \
    "yes" "$(grep -q 'var sttCleanup.*= true' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
check "Swift: sttAICleanup default false" \
    "yes" "$(grep -q 'var sttAICleanup.*= false' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
check "Swift: sttCleanupModel default gemma-3-12b-it-qat-4bit" \
    "yes" "$(grep -q 'var sttCleanupModel.*= "mlx-community/gemma-3-12b-it-qat-4bit"' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

for _k in STT_MODEL STT_LANGUAGE STT_CLEANUP STT_AI_CLEANUP STT_CLEANUP_MODEL; do
    check "Swift: Config load handles $_k" \
        "yes" "$(grep -q "case \"$_k\"" "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
    check "Swift: Config save writes $_k" \
        "yes" "$(grep -q "$_k=" "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
done

check "Swift: sttModels registry has parakeet-v3" \
    "yes" "$(grep -q '"parakeet-v3"' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
check "Swift: sttModels registry has parakeet-v2" \
    "yes" "$(grep -q '"parakeet-v2"' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
check "Swift: sttModels registry has whisper-large-v3" \
    "yes" "$(grep -q '"whisper-large-v3"' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"
check "Swift: sttModels registry has whisper-large-v3-turbo" \
    "yes" "$(grep -q '"whisper-large-v3-turbo"' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"



# ── 24. isSpeakingFlag state machine invariants ──────────────────
#
# These tests verify the speaking-state lifecycle so that
# scheduleRespeak() only fires while actually speaking.
# A violation of any invariant = phantom respeaks or stuck state.

section "isSpeakingFlag state machine"

# ── Invariant 1: every exit path from runSpeak clears the flag ──
#
# runSpeak's async block has exactly 2 exit paths:
#   a) task.run() throws → early return
#   b) task.waitUntilExit() → normal completion
# Both MUST set isSpeakingFlag = false (guarded by generation).

# Count how many times isSpeakingFlag is set to true inside runSpeak.
_TRUE_IN_RUNSPEAK=$(awk '/func runSpeak/,/^    \}/' "$SETTINGS_SWIFT" \
    | grep -c 'isSpeakingFlag = true')

# Count how many times it's set to false inside runSpeak.
_FALSE_IN_RUNSPEAK=$(awk '/func runSpeak/,/^    \}/' "$SETTINGS_SWIFT" \
    | grep -c 'isSpeakingFlag = false')

check "runSpeak: flag-clear count >= flag-set count" \
    "yes" "$([ "$_FALSE_IN_RUNSPEAK" -ge "$_TRUE_IN_RUNSPEAK" ] && echo "yes" || echo "no")"

check "runSpeak: sets flag true exactly once (at entry)" \
    "1" "$_TRUE_IN_RUNSPEAK"

check "runSpeak: clears flag in both exit paths (count=2)" \
    "2" "$_FALSE_IN_RUNSPEAK"

# ── Invariant 2: error path clears the flag ─────────────────────
# The catch block (task.run() throws) must clear isSpeakingFlag
# before its early return.
check "runSpeak: error path (catch) clears flag" \
    "yes" "$(awk '/func runSpeak/,/^    \}/' "$SETTINGS_SWIFT" \
        | awk '/} catch/,/return/' \
        | grep -q 'isSpeakingFlag = false' && echo "yes" || echo "no")"

# ── Invariant 3: normal completion clears the flag ──────────────
# After task.waitUntilExit(), isSpeakingFlag must be set to false.
check "runSpeak: normal completion (waitUntilExit) clears flag" \
    "yes" "$(awk '/func runSpeak/,/^    \}/' "$SETTINGS_SWIFT" \
        | awk '/waitUntilExit/,0' \
        | grep -q 'isSpeakingFlag = false' && echo "yes" || echo "no")"

# ── Invariant 4: flag always cleared under lock ─────────────────
# Every assignment to isSpeakingFlag must be between
# speakLock.lock() and speakLock.unlock().
# Extract lines that write to the flag and verify each has a
# preceding lock and subsequent unlock.
_UNGUARDED=$(awk '
    /speakLock\.lock/   { locked=1 }
    /speakLock\.unlock/ { locked=0 }
    /isSpeakingFlag =/ && !/var isSpeakingFlag/ && !locked { count++ }
    END { print count+0 }
' "$SETTINGS_SWIFT")

check "isSpeakingFlag: all writes are under speakLock (0 unguarded)" \
    "0" "$_UNGUARDED"

# ── Invariant 5: flag always READ under lock ────────────────────
# Reading isSpeakingFlag outside the lock is a race. Check that
# every read (let x = isSpeakingFlag) is also guarded.
_UNGUARDED_READ=$(awk '
    /speakLock\.lock/   { locked=1 }
    /speakLock\.unlock/ { locked=0 }
    /= isSpeakingFlag/ && !locked { count++ }
    END { print count+0 }
' "$SETTINGS_SWIFT")

check "isSpeakingFlag: all reads are under speakLock (0 unguarded)" \
    "0" "$_UNGUARDED_READ"

# ── Invariant 6: generation guard on clears in runSpeak ─────────
# Inside runSpeak, isSpeakingFlag = false must always be guarded by
# a generation check (to avoid clobbering a newer runSpeak call).
_UNGUARDED_CLEAR=$(awk '/func runSpeak/,/^    \}/' "$SETTINGS_SWIFT" | awk '
    /== gen/ { gen_check=1 }
    /isSpeakingFlag = false/ {
        if (!gen_check) unguarded++
        gen_check=0
    }
    END { print unguarded+0 }
')

check "runSpeak: every flag-clear is generation-guarded (0 unguarded)" \
    "0" "$_UNGUARDED_CLEAR"

# ── Invariant 7: stopSpeaking unconditionally clears ────────────
# stopSpeaking is the manual-stop path; it must always clear.
check "stopSpeaking: clears isSpeakingFlag" \
    "yes" "$(awk '/func stopSpeaking/,/^    \}/' "$SETTINGS_SWIFT" \
        | grep -q 'isSpeakingFlag = false' && echo "yes" || echo "no")"

# ── Invariant 8: scheduleRespeak guards on the flag ─────────────
# scheduleRespeak must read isSpeakingFlag and return early if false.
check "scheduleRespeak: reads isSpeakingFlag" \
    "yes" "$(awk '/func scheduleRespeak/,/^    \}/' "$SETTINGS_SWIFT" \
        | grep -q 'isSpeakingFlag' && echo "yes" || echo "no")"

check "scheduleRespeak: returns early when not speaking" \
    "yes" "$(awk '/func scheduleRespeak/,/^    \}/' "$SETTINGS_SWIFT" \
        | grep -q 'guard speaking else.*return\|guard.*isSpeakingFlag.*return' \
        && echo "yes" || echo "no")"

# ── Invariant 9: handleHotkey reads flag to decide ──────────────
# handleHotkey must check speaking state before deciding stop vs start.
check "handleHotkey: reads isSpeakingFlag before branching" \
    "yes" "$(awk '/func handleHotkey/,/^    \}/' "$SETTINGS_SWIFT" \
        | grep -q 'isSpeakingFlag' && echo "yes" || echo "no")"

# ── Invariant 10: no direct isSpeakingFlag access outside lock ──
# Global check — total writes to isSpeakingFlag must equal the
# number of writes found inside lock regions.
# Exclude the property declaration (var isSpeakingFlag = false) — that's
# an initializer, not a runtime mutation.
_TOTAL_WRITES=$(grep 'isSpeakingFlag =' "$SETTINGS_SWIFT" \
    | grep -vc 'var isSpeakingFlag')
_LOCKED_WRITES=$(awk '
    /speakLock\.lock/   { locked=1 }
    /speakLock\.unlock/ { locked=0 }
    /isSpeakingFlag =/ && !/var isSpeakingFlag/ && locked { count++ }
    END { print count+0 }
' "$SETTINGS_SWIFT")

check "isSpeakingFlag: total runtime writes == locked writes ($_TOTAL_WRITES)" \
    "$_TOTAL_WRITES" "$_LOCKED_WRITES"
# ── 23. install.command local-only behavior ───────────────────────

section "install.command local-only behavior"

check "install.command requires Apple Silicon (arm64) and exits 1 otherwise" \
    "yes" "$(grep -q 'uname -m.*arm64' "$SCRIPT_DIR/install.command" && \
             awk '/IS_ARM64/,/^fi/' "$SCRIPT_DIR/install.command" | grep -q 'exit 1' && echo "yes" || echo "no")"

check "install.command arm64 dialog says no cloud fallback" \
    "yes" "$(grep -q 'Quoth requires an Apple Silicon Mac' "$SCRIPT_DIR/install.command" && \
             grep -q 'no cloud fallback' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "install.command has no 3-way backend choice dialog" \
    "no" "$(grep -q 'ElevenLabs Only.*Both.*Local Only\|_CFG_BACKEND\|BACKEND_CHOICE' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "install.command has no API key validation/prompt" \
    "no" "$(grep -q 'validate_api_key\|prompt_api_key\|v1/user/subscription\|ELEVENLABS_API_KEY' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "install.command has no API-key Keychain storage" \
    "no" "$(grep -q 'add-generic-password\|delete-generic-password' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "install.command installs local TTS unconditionally" \
    "yes" "$(grep -q 'bash "\$SCRIPT_DIR/install-local.sh"' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "install.command local TTS install failure exits 1" \
    "yes" "$(awk '/mlx_ok -eq 0/,/exit 1/' "$SCRIPT_DIR/install.command" | grep -q 'exit 1' && echo "yes" || echo "no")"

check "install.command welcome says local TTS ~350 MB" \
    "yes" "$(grep -q 'Install local TTS (Kokoro, ~350 MB)' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "install.command no ~3 GB download claim" \
    "no" "$(grep -q '~3 GB' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "install.command spin says Local TTS (Kokoro) ~350 MB" \
    "yes" "$(grep -q 'Installing local TTS (Kokoro).*~350 MB' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "install.command step says Local TTS installed" \
    "yes" "$(grep -q 'step "Local TTS installed"' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "install.command welcome says models download on demand" \
    "yes" "$(grep -q 'download on demand' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

for _f in speak.sh normalize.py tts_server.py stt_server.py stt_clean.py install-local.sh uninstall.command; do
    check "install.command copies $_f" \
        "yes" "$(grep -q "cp -f.*$_f" "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"
done

check "install.command does not copy llm_clean.py" \
    "no" "$(grep -q 'cp -f.*llm_clean\.py' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"
check "install.command does not copy llm_server.py" \
    "no" "$(grep -q 'cp -f.*llm_server\.py' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

_INSTALL_CFG=$(awk "/cat > \"\\\$_EXISTING_CONFIG\" << CFGEOF/{f=1;next} f&&/^CFGEOF\$/{exit} f{print}" "$SCRIPT_DIR/install.command")
check "install.command default config has 8 keys" \
    "8" "$(printf '%s\n' "$_INSTALL_CFG" | grep -c '^[A-Z_]*=')"
check "install.command default config LOCAL_VOICE bf_lily" \
    "yes" "$(printf '%s\n' "$_INSTALL_CFG" | grep -q '^LOCAL_VOICE="bf_lily"$' && echo "yes" || echo "no")"
check "install.command default config LOCAL_SPEED 1.0" \
    "yes" "$(printf '%s\n' "$_INSTALL_CFG" | grep -q '^LOCAL_SPEED="1.0"$' && echo "yes" || echo "no")"
check "install.command default config SENTENCE_PAUSE 400" \
    "yes" "$(printf '%s\n' "$_INSTALL_CFG" | grep -q '^SENTENCE_PAUSE="400"$' && echo "yes" || echo "no")"
check "install.command default config STT_MODEL parakeet-v3" \
    "yes" "$(printf '%s\n' "$_INSTALL_CFG" | grep -q '^STT_MODEL="parakeet-v3"$' && echo "yes" || echo "no")"
check "install.command default config STT_LANGUAGE en" \
    "yes" "$(printf '%s\n' "$_INSTALL_CFG" | grep -q '^STT_LANGUAGE="en"$' && echo "yes" || echo "no")"
check "install.command default config STT_CLEANUP on" \
    "yes" "$(printf '%s\n' "$_INSTALL_CFG" | grep -q '^STT_CLEANUP="on"$' && echo "yes" || echo "no")"
check "install.command default config STT_AI_CLEANUP off" \
    "yes" "$(printf '%s\n' "$_INSTALL_CFG" | grep -q '^STT_AI_CLEANUP="off"$' && echo "yes" || echo "no")"
check "install.command default config STT_CLEANUP_MODEL gemma-3-12b-it-qat-4bit" \
    "yes" "$(printf '%s\n' "$_INSTALL_CFG" | grep -q '^STT_CLEANUP_MODEL="mlx-community/gemma-3-12b-it-qat-4bit"$' && echo "yes" || echo "no")"
check "install.command default config has no LLM_CLEANUP/LLM_BACKEND" \
    "no" "$(printf '%s\n' "$_INSTALL_CFG" | grep -qE '^(LLM_CLEANUP|LLM_BACKEND|LLM_MODEL|OLLAMA_HOST|OLLAMA_MODEL)=' && echo "yes" || echo "no")"
check "install.command config has no LLM_CLEANUP/LLM_BACKEND values" \
    "no" "$(grep -q 'LLM_CLEANUP="off"\|LLM_BACKEND="local"' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

_STRIP_BLOCK=$(awk '/while IFS= read -r line; do/{f=1} f{print} f&&/done < "\$_EXISTING_CONFIG"/{exit}' "$SCRIPT_DIR/install.command")
check "install.command reinstall strips all legacy cloud keys" \
    "yes" "$(echo "$_STRIP_BLOCK" | grep -q 'TTS_BACKEND=\*|TTS_BACKENDS_INSTALLED=\*|VOICE_ID=\*|MODEL_ID=\*|STABILITY=\*|SIMILARITY_BOOST=\*|STYLE=\*|USE_SPEAKER_BOOST=\*|SPEED=\*' && echo "yes" || echo "no")"

check "install.command reinstall strips legacy LLM_*/OLLAMA_* keys" \
    "yes" "$(echo "$_STRIP_BLOCK" | grep -q 'LLM_' && echo "$_STRIP_BLOCK" | grep -q 'OLLAMA_' && echo "yes" || echo "no")"

check "install.command reinstall backfills LOCAL_VOICE default" \
    "yes" "$(grep -q 'LOCAL_VOICE="bf_lily"' "$SCRIPT_DIR/install.command" && [ "$(grep -c 'LOCAL_VOICE="bf_lily"' "$SCRIPT_DIR/install.command")" -ge 2 ] && echo "yes" || echo "no")"
check "install.command reinstall backfills LOCAL_SPEED default" \
    "yes" "$(grep -q 'LOCAL_SPEED="1.0"' "$SCRIPT_DIR/install.command" && [ "$(grep -c 'LOCAL_SPEED="1.0"' "$SCRIPT_DIR/install.command")" -ge 2 ] && echo "yes" || echo "no")"
check "install.command reinstall backfills SENTENCE_PAUSE default" \
    "yes" "$(grep -q 'SENTENCE_PAUSE="400"' "$SCRIPT_DIR/install.command" && [ "$(grep -c 'SENTENCE_PAUSE="400"' "$SCRIPT_DIR/install.command")" -ge 2 ] && echo "yes" || echo "no")"
check "install.command reinstall backfills STT_MODEL default" \
    "yes" "$(grep -q 'STT_MODEL="parakeet-v3"' "$SCRIPT_DIR/install.command" && [ "$(grep -c 'STT_MODEL="parakeet-v3"' "$SCRIPT_DIR/install.command")" -ge 2 ] && echo "yes" || echo "no")"
check "install.command reinstall backfills STT_LANGUAGE default" \
    "yes" "$(grep -q 'STT_LANGUAGE="en"' "$SCRIPT_DIR/install.command" && [ "$(grep -c 'STT_LANGUAGE="en"' "$SCRIPT_DIR/install.command")" -ge 2 ] && echo "yes" || echo "no")"
check "install.command reinstall backfills STT_CLEANUP default" \
    "yes" "$(grep -q 'STT_CLEANUP="on"' "$SCRIPT_DIR/install.command" && [ "$(grep -c 'STT_CLEANUP="on"' "$SCRIPT_DIR/install.command")" -ge 2 ] && echo "yes" || echo "no")"
check "install.command reinstall backfills STT_AI_CLEANUP default" \
    "yes" "$(grep -q 'STT_AI_CLEANUP="off"' "$SCRIPT_DIR/install.command" && [ "$(grep -c 'STT_AI_CLEANUP="off"' "$SCRIPT_DIR/install.command")" -ge 2 ] && echo "yes" || echo "no")"
check "install.command reinstall backfills STT_CLEANUP_MODEL default" \
    "yes" "$(grep -q 'STT_CLEANUP_MODEL="mlx-community/gemma-3-12b-it-qat-4bit"' "$SCRIPT_DIR/install.command" && [ "$(grep -c 'STT_CLEANUP_MODEL="mlx-community/gemma-3-12b-it-qat-4bit"' "$SCRIPT_DIR/install.command")" -ge 2 ] && echo "yes" || echo "no")"



# ── 25b. Quarantine stripping ─────────────────────────────────────

section "Quarantine stripping"

# Structural: install.command strips quarantine from source directory
check "strips quarantine from source directory before compilation" \
    "yes" "$(grep -q 'xattr.*quarantine.*SCRIPT_DIR' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

# ── 25c. CLT auto-update logic ────────────────────────────────────

section "CLT auto-update logic"

# Structural: install.command checks CLT version against macOS version
check "compares CLT major version to macOS major version" \
    "yes" "$(grep -q 'sw_vers.*productVersion' "$SCRIPT_DIR/install.command" && \
             grep -q 'pkgutil.*CLTools_Executables' "$SCRIPT_DIR/install.command" && \
             grep -q '_clt_major.*_os_major' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

# Structural: uses softwareupdate --install for the update
check "uses softwareupdate --install to update CLT" \
    "yes" "$(grep -q 'softwareupdate --install' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

# Structural: uses xcrun swiftc (not bare swiftc) for compilation
check "uses xcrun swiftc for compilation" \
    "yes" "$(grep -q 'xcrun swiftc.*Quoth.swift' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

# Structural: logs errors to install.log instead of /dev/null
check "swiftc stderr goes to log file" \
    "yes" "$(grep -q 'xcrun swiftc.*>>.*LOG_FILE' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "install-local.sh output goes to log file" \
    "yes" "$(grep -q 'install-local.sh.*>>.*LOG_FILE' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

# Simulation: test the version comparison logic with mocked commands
_CLT_SIM_DIR=$(mktemp -d)

# Mock sw_vers returning macOS 26
cat > "$_CLT_SIM_DIR/sw_vers" << 'MOCKSW'
#!/bin/bash
echo "26.3"
MOCKSW
chmod +x "$_CLT_SIM_DIR/sw_vers"

# Mock pkgutil returning old CLT version 15
cat > "$_CLT_SIM_DIR/pkgutil" << 'MOCKPKG'
#!/bin/bash
echo "package-id: com.apple.pkg.CLTools_Executables"
echo "version: 15.0.0.0.1.1234567890"
MOCKPKG
chmod +x "$_CLT_SIM_DIR/pkgutil"

# Extract and test the version comparison
_clt_os_major=$("$_CLT_SIM_DIR/sw_vers" -productVersion | cut -d. -f1)
_clt_clt_major=$("$_CLT_SIM_DIR/pkgutil" --pkg-info=com.apple.pkg.CLTools_Executables 2>/dev/null \
    | awk '/version:/{print $2}' | cut -d. -f1)

check "sim: detects version mismatch (os=26, clt=15)" \
    "mismatch" "$( [ "$_clt_clt_major" != "$_clt_os_major" ] && echo "mismatch" || echo "match")"

# Mock pkgutil returning matching version
cat > "$_CLT_SIM_DIR/pkgutil" << 'MOCKPKG2'
#!/bin/bash
echo "package-id: com.apple.pkg.CLTools_Executables"
echo "version: 26.2.0.0.1.1764812424"
MOCKPKG2
chmod +x "$_CLT_SIM_DIR/pkgutil"

_clt_clt_major2=$("$_CLT_SIM_DIR/pkgutil" --pkg-info=com.apple.pkg.CLTools_Executables 2>/dev/null \
    | awk '/version:/{print $2}' | cut -d. -f1)

check "sim: accepts matching version (os=26, clt=26)" \
    "match" "$( [ "$_clt_clt_major2" != "$_clt_os_major" ] && echo "mismatch" || echo "match")"

# Mock pkgutil returning nothing (CLT not installed)
cat > "$_CLT_SIM_DIR/pkgutil" << 'MOCKPKG3'
#!/bin/bash
echo "No receipt for 'com.apple.pkg.CLTools_Executables' found at '/'." >&2
exit 1
MOCKPKG3
chmod +x "$_CLT_SIM_DIR/pkgutil"

_clt_clt_major3=$("$_CLT_SIM_DIR/pkgutil" --pkg-info=com.apple.pkg.CLTools_Executables 2>/dev/null \
    | awk '/version:/{print $2}' | cut -d. -f1 || true)

check "sim: triggers update when CLT missing" \
    "update" "$( [ -z "$_clt_clt_major3" ] && echo "update" || echo "skip")"

rm -rf "$_CLT_SIM_DIR"

# Structural: installer fixes xcrun when xcode-select points to wrong path
check "fixes xcrun by switching xcode-select to CLT path" \
    "yes" "$(grep -q 'xcrun swiftc --version' "$SCRIPT_DIR/install.command" && \
             grep -q 'xcode-select --switch.*CommandLineTools' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

# ── 25d. install.command failure handling ─────────────────────────

section "install.command failure handling"

# Every osascript $(...) call must have || true to prevent set -e abort
_osa_calls=$(grep -c '=$(osascript' "$SCRIPT_DIR/install.command")
_osa_guarded=$(grep '=$(osascript' "$SCRIPT_DIR/install.command" | grep -c '|| true)')
check "all osascript \$() calls have || true" \
    "$_osa_calls" "$_osa_guarded"

# Error messages interpolated into osascript must be sanitized (tr '"\\')
check "mlx error sanitized before osascript" \
    "yes" "$(grep '_mlx_err=.*| tr ' "$SCRIPT_DIR/install.command" | grep -q '"' && echo "yes" || echo "no")"

check "swift error sanitized before osascript" \
    "yes" "$(grep '_swift_err=.*| tr ' "$SCRIPT_DIR/install.command" | grep -q '"' && echo "yes" || echo "no")"

# API-key Keychain storage is gone (signing keychain remains for code signing only)
check "no API-key Keychain storage" \
    "no" "$(grep -q 'add-generic-password\|delete-generic-password\|ELEVENLABS_API_KEY' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

# open $APP_BUNDLE must have || true
check "open app bundle has || true" \
    "yes" "$(grep -q 'open "\$APP_BUNDLE" || true' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

# Error dialog osascripts (display dialog with icon stop/caution) must have || true
_err_dialogs=$(grep -c 'icon \(stop\|caution\)' "$SCRIPT_DIR/install.command")
_err_guarded=$(grep 'icon \(stop\|caution\)' "$SCRIPT_DIR/install.command" | grep -c '|| true')
check "all error dialogs have || true" \
    "$_err_dialogs" "$_err_guarded"

# Error messages reference the log file
check "mlx error dialog references log file" \
    "yes" "$(grep -A1 'Could not install local TTS' "$SCRIPT_DIR/install.command" | grep -q 'install.log' && echo "yes" || echo "no")"

check "swift error dialog references log file" \
    "yes" "$(grep -A1 'Could not compile' "$SCRIPT_DIR/install.command" | grep -q 'install.log' && echo "yes" || echo "no")"

# Simulation: error message sanitization strips quotes
_test_err='ERROR: Could not find "libfoo.dylib" in C:\path'
_sanitized=$(echo "$_test_err" | tr '"\\' "'/")
check "sim: quotes removed from error message" \
    "no" "$(echo "$_sanitized" | grep -q '"' && echo "yes" || echo "no")"
check "sim: backslashes removed from error message" \
    "no" "$(echo "$_sanitized" | grep -q '\\\\' && echo "yes" || echo "no")"

# ── 25e. install.command robustness ──────────────────────────────

section "install.command robustness"

# §1: Config must be written BEFORE the app is opened (race condition)
# The config write block (_EXISTING_CONFIG) must appear before open "$APP_BUNDLE"
_cfg_line=$(grep -n '^_EXISTING_CONFIG=' "$SCRIPT_DIR/install.command" | head -1 | cut -d: -f1)
_open_line=$(grep -n 'open "\$APP_BUNDLE"' "$SCRIPT_DIR/install.command" | head -1 | cut -d: -f1)
check "§1: config written before app launch" \
    "yes" "$( [ -n "$_cfg_line" ] && [ -n "$_open_line" ] && [ "$_cfg_line" -lt "$_open_line" ] && echo "yes" || echo "no")"

# §2: CLT update failure produces a warning when compilation was requested
check "§2: CLT failure warning when settings_result=Install" \
    "yes" "$(grep -A5 '_clt_major.*_os_major' "$SCRIPT_DIR/install.command" | grep -q 'could not be updated\|Command Line Tools.*warning\|settings_result' && echo "yes" || echo "no")"

# §3: softwareupdate admin prompt includes 'with prompt' for context
check "§3: admin password prompt has 'with prompt'" \
    "yes" "$(grep 'softwareupdate --install' "$SCRIPT_DIR/install.command" | grep -q 'with prompt' && echo "yes" || echo "no")"

# §4: Single-instance guard using mkdir lock
check "§4: single-instance lock directory created" \
    "yes" "$(grep -q 'mkdir.*\$_LOCKDIR\|mkdir.*quoth_install' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "§4: lock directory cleaned up in cleanup/trap" \
    "yes" "$(grep -q 'rm.*\$_LOCKDIR\|rm.*quoth_install' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "§4: stale lock detected via PID check" \
    "yes" "$(grep -q 'kill -0.*holder\|cat.*lock.*pid' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

# §5: Log file is appended, not truncated (preserves previous run errors)
check "§5: log file not truncated (no : > \$_LOG_FILE)" \
    "no" "$(grep -q '^: > "\$_LOG_FILE"' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "§5: log file has run separator" \
    "yes" "$(grep -q 'Install run:' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

# §6: Error extraction uses grep for actual errors, not just tail
check "§6: mlx error extraction uses grep for error patterns" \
    "yes" "$(grep '_mlx_err=' "$SCRIPT_DIR/install.command" | grep -q 'grep' && echo "yes" || echo "no")"

# §7: Cleanup closes the installer's specific Terminal window, not front window
check "§7: Terminal window ID captured at startup" \
    "yes" "$(grep -q '_TERM_WINDOW_ID' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "§7: cleanup closes specific window by ID" \
    "yes" "$(grep -q 'whose id is' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

# §8: Fallback done dialog (no settings app) acknowledges partial install
check "§8: fallback done mentions missing menu bar app on compile failure" \
    "yes" "$(awk '/compile_ok.*ne 0/,/fi/' "$SCRIPT_DIR/install.command" \
        | grep -q 'menu bar app\|could not be compiled\|without settings app' \
        && echo "yes" || echo "no")"

# §9: Re-install preserves user-customized config values
check "§9: existing config preserved on re-install" \
    "yes" "$(grep -q 'if.*-f.*config.*existing\|Existing.*config\|existing settings preserved\|preserve.*config\|read.*line.*config' "$SCRIPT_DIR/install.command" \
        && echo "yes" || echo "no")"

# §9 simulation: legacy cloud + LLM keys stripped, local/STT settings preserved, missing keys backfilled
_SIM_CONFIG=$(mktemp)
cat > "$_SIM_CONFIG" << 'SIMCFG'
TTS_BACKEND="elevenlabs"
TTS_BACKENDS_INSTALLED="both"
VOICE_ID="custom-voice-id"
MODEL_ID="eleven_multilingual_v2"
STABILITY="0.80"
SIMILARITY_BOOST="0.30"
STYLE="0.60"
USE_SPEAKER_BOOST="false"
SPEED="1.3"
LLM_CLEANUP="on"
LLM_BACKEND="ollama"
LLM_MODEL="mlx-community/legacy"
OLLAMA_HOST="http://localhost:11434"
OLLAMA_MODEL="gemma3:4b"
LOCAL_VOICE="am_adam"
LOCAL_SPEED="1.2"
SENTENCE_PAUSE="250"
STT_MODEL="parakeet-v2"
SIMCFG

_SIM_OUT=$(mktemp)
_has_local_voice=false
_has_local_speed=false
_has_sentence_pause=false
_has_stt_model=false
_has_stt_language=false
_has_stt_cleanup=false
_has_stt_ai_cleanup=false
_has_stt_cleanup_model=false
while IFS= read -r line; do
    case "$line" in
        TTS_BACKEND=*|TTS_BACKENDS_INSTALLED=*|VOICE_ID=*|MODEL_ID=*|STABILITY=*|SIMILARITY_BOOST=*|STYLE=*|USE_SPEAKER_BOOST=*|SPEED=*|LLM_*=*|OLLAMA_*=*)
            ;;
        LOCAL_VOICE=*)        _has_local_voice=true;        printf '%s\n' "$line" ;;
        LOCAL_SPEED=*)        _has_local_speed=true;        printf '%s\n' "$line" ;;
        SENTENCE_PAUSE=*)     _has_sentence_pause=true;     printf '%s\n' "$line" ;;
        STT_MODEL=*)          _has_stt_model=true;          printf '%s\n' "$line" ;;
        STT_LANGUAGE=*)       _has_stt_language=true;       printf '%s\n' "$line" ;;
        STT_CLEANUP=*)        _has_stt_cleanup=true;        printf '%s\n' "$line" ;;
        STT_AI_CLEANUP=*)     _has_stt_ai_cleanup=true;     printf '%s\n' "$line" ;;
        STT_CLEANUP_MODEL=*)  _has_stt_cleanup_model=true;  printf '%s\n' "$line" ;;
        *)                    printf '%s\n' "$line" ;;
    esac
done < "$_SIM_CONFIG" > "$_SIM_OUT"
$_has_local_voice        || printf 'LOCAL_VOICE="bf_lily"\n' >> "$_SIM_OUT"
$_has_local_speed        || printf 'LOCAL_SPEED="1.0"\n' >> "$_SIM_OUT"
$_has_sentence_pause     || printf 'SENTENCE_PAUSE="400"\n' >> "$_SIM_OUT"
$_has_stt_model          || printf 'STT_MODEL="parakeet-v3"\n' >> "$_SIM_OUT"
$_has_stt_language       || printf 'STT_LANGUAGE="en"\n' >> "$_SIM_OUT"
$_has_stt_cleanup        || printf 'STT_CLEANUP="on"\n' >> "$_SIM_OUT"
$_has_stt_ai_cleanup     || printf 'STT_AI_CLEANUP="off"\n' >> "$_SIM_OUT"
$_has_stt_cleanup_model  || printf 'STT_CLEANUP_MODEL="mlx-community/gemma-3-12b-it-qat-4bit"\n' >> "$_SIM_OUT"
check "§9 sim: legacy cloud keys stripped" \
    "0" "$(grep -cE '^(TTS_BACKEND|TTS_BACKENDS_INSTALLED|VOICE_ID|MODEL_ID|STABILITY|SIMILARITY_BOOST|STYLE|USE_SPEAKER_BOOST|SPEED)=' "$_SIM_OUT" || true)"
check "§9 sim: legacy LLM_*/OLLAMA_* keys stripped" \
    "0" "$(grep -cE '^(LLM_|OLLAMA_)' "$_SIM_OUT" || true)"
check "§9 sim: local_voice preserved" \
    "am_adam" "$(grep '^LOCAL_VOICE=' "$_SIM_OUT" | cut -d'"' -f2)"
check "§9 sim: local_speed preserved" \
    "1.2" "$(grep '^LOCAL_SPEED=' "$_SIM_OUT" | cut -d'"' -f2)"
check "§9 sim: sentence_pause preserved" \
    "250" "$(grep '^SENTENCE_PAUSE=' "$_SIM_OUT" | cut -d'"' -f2)"
check "§9 sim: STT_MODEL preserved" \
    "parakeet-v2" "$(grep '^STT_MODEL=' "$_SIM_OUT" | cut -d'"' -f2)"
check "§9 sim: missing STT_LANGUAGE backfilled to en" \
    "en" "$(grep '^STT_LANGUAGE=' "$_SIM_OUT" | cut -d'"' -f2)"
check "§9 sim: missing STT_AI_CLEANUP backfilled to off" \
    "off" "$(grep '^STT_AI_CLEANUP=' "$_SIM_OUT" | cut -d'"' -f2)"
check "§9 sim: missing STT_CLEANUP_MODEL backfilled to gemma" \
    "mlx-community/gemma-3-12b-it-qat-4bit" "$(grep '^STT_CLEANUP_MODEL=' "$_SIM_OUT" | cut -d'"' -f2)"
rm -f "$_SIM_CONFIG" "$_SIM_OUT"

# §12: No set +e / set -e toggles — uses if/else for error handling
check "§12: no set +e toggles in install.command" \
    "0" "$(grep -c 'set +e' "$SCRIPT_DIR/install.command")"

# §13: Terminal window is NOT minimized during install (stays visible)
check "§13: Terminal not minimized during install" \
    "yes" "$(grep -q 'miniaturized.*true' "$SCRIPT_DIR/install.command" && echo "no" || echo "yes")"

# §14: Uninstaller copied to install directory
check "§14: uninstall.command copied to install dir" \
    "yes" "$(grep -q 'cp.*uninstall.command' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

# §16: Login item check before adding (no duplicates)
check "§16: login item checked before adding" \
    "yes" "$(grep -q 'login item.*Quoth\|every login item' "$SCRIPT_DIR/install.command" \
        && grep 'login item' "$SCRIPT_DIR/install.command" | grep -q 'get\|name of\|count\|exists' && echo "yes" || echo "no")"

# §4 simulation: mkdir lock atomicity
_LOCKDIR=$(mktemp -d)/quoth_install.lock
mkdir "$_LOCKDIR" 2>/dev/null
echo "$$" > "$_LOCKDIR/pid"
# Second attempt should fail
check "§4 sim: mkdir lock rejects second instance" \
    "no" "$(mkdir "$_LOCKDIR" 2>/dev/null && echo "yes" || echo "no")"
# Stale lock with dead PID should be claimable
echo "99999" > "$_LOCKDIR/pid"
_stale_claimable="no"
if ! mkdir "$_LOCKDIR" 2>/dev/null; then
    _holder_pid=$(cat "$_LOCKDIR/pid" 2>/dev/null)
    if [ -n "$_holder_pid" ] && ! kill -0 "$_holder_pid" 2>/dev/null; then
        rm -rf "$_LOCKDIR"
        mkdir "$_LOCKDIR" 2>/dev/null && _stale_claimable="yes"
    fi
fi
check "§4 sim: stale lock (dead PID) can be reclaimed" \
    "yes" "$_stale_claimable"
rm -rf "$(dirname "$_LOCKDIR")"

# §5 simulation: log append preserves previous content
_SIM_LOG=$(mktemp)
echo "PREVIOUS RUN ERROR: something failed" > "$_SIM_LOG"
# Simulate the append logic
if [ -f "$_SIM_LOG" ] && [ "$(stat -f%z "$_SIM_LOG" 2>/dev/null || echo 0)" -gt 1048576 ]; then
    tail -500 "$_SIM_LOG" > "$_SIM_LOG.tmp" && mv "$_SIM_LOG.tmp" "$_SIM_LOG"
fi
printf '\n══ Install run: %s ══\n\n' "$(date)" >> "$_SIM_LOG"
echo "NEW RUN OUTPUT" >> "$_SIM_LOG"
check "§5 sim: previous log content preserved" \
    "yes" "$(grep -q 'PREVIOUS RUN ERROR' "$_SIM_LOG" && echo "yes" || echo "no")"
check "§5 sim: run separator present" \
    "yes" "$(grep -q 'Install run:' "$_SIM_LOG" && echo "yes" || echo "no")"
rm -f "$_SIM_LOG"

# §6 simulation: error grep extracts actual errors
_SIM_LOG2=$(mktemp)
cat > "$_SIM_LOG2" << 'SIMLOG'
Collecting mlx-audio
  Downloading mlx-audio-0.1.0.tar.gz (1.2 MB)
Building wheels for collected packages: mlx-audio
  Building wheel for mlx-audio (setup.py): started
ERROR: Could not find a version of scipy that satisfies the requirement
ERROR: No matching distribution found for scipy>=1.10
SIMLOG
_grep_err=$(grep -iE '(^ERROR|^fatal|exception|failed|not found|no matching)' "$_SIM_LOG2" \
    | tail -3 | tr '"\\' "'/" | head -c 500)
check "§6 sim: grep extracts ERROR lines, not download progress" \
    "yes" "$(echo "$_grep_err" | grep -q 'scipy' && echo "yes" || echo "no")"
check "§6 sim: grep skips non-error lines" \
    "no" "$(echo "$_grep_err" | grep -q 'Downloading' && echo "yes" || echo "no")"
rm -f "$_SIM_LOG2"


# ── 25. Local TTS setup (Swift) ──────────────────────────────────

section "Local TTS setup (Swift)"

check "Swift: Apple Silicon check exists" \
    "yes" "$(grep -q 'arm64\|isAppleSilicon\|utsname' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

check "Swift: runInstallLocal method exists" \
    "yes" "$(grep -q 'installLocal\|install-local\|runInstallLocal' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

check "Swift: local install runs async (background queue)" \
    "yes" "$(awk '/func runInstallLocal/,/^    \}/' "$SETTINGS_SWIFT" | grep -q 'DispatchQueue.*global' && echo "yes" || echo "no")"

check "Swift: install result dialog exists" \
    "yes" "$(grep -q 'showInstallResult\|Installation Failed\|Local TTS Installed\|installed.*successfully' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

check "Swift: isLocalInstalled checks mlx_audio in venv" \
    "yes" "$(awk '/var isLocalInstalled/,/^    \}/' "$SETTINGS_SWIFT" | grep -q 'mlx_audio' && echo "yes" || echo "no")"

check "Swift: offerLocalInstall checks Apple Silicon" \
    "yes" "$(awk '/func offerLocalInstall/,/^    \}/' "$SETTINGS_SWIFT" | grep -q 'isAppleSilicon' && echo "yes" || echo "no")"

check "Swift: menu has Install Local TTS item" \
    "yes" "$(grep -q 'Install Local TTS' "$SETTINGS_SWIFT" && grep -q 'installLocalTTS' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

check "Swift: no Backend submenu" \
    "no" "$(grep -q 'buildBackendItems\|ttsBackend\|TTS_BACKEND\|Backend submenu\|"Backend"' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"



# ── 31. Standalone Python download fallback ────────────────────────

section "Standalone Python download fallback"

INSTALL_LOCAL="$SCRIPT_DIR/install-local.sh"

check "install-local.sh: download_python function exists" \
    "yes" "$(grep -q 'download_python' "$INSTALL_LOCAL" && echo "yes" || echo "no")"

check "install-local.sh: SHA256 verification exists" \
    "yes" "$(grep -q 'shasum.*256\|sha256' "$INSTALL_LOCAL" && echo "yes" || echo "no")"

check "install-local.sh: standalone Python URL present" \
    "yes" "$(grep -q 'python-build-standalone' "$INSTALL_LOCAL" && echo "yes" || echo "no")"

check "install-local.sh: falls back to download when find_python fails" \
    "yes" "$(grep -A5 'find_python.*||' "$INSTALL_LOCAL" \
        | grep -q 'download_python' && echo "yes" || echo "no")"

# ── 32. mktemp patterns (macOS requires XXXXXX at end) ─────────
section "mktemp patterns"

# macOS mktemp requires the X template at the very end of the string.
# Suffixes like .tar.gz or .swift after XXXXXX silently fail.
_mktemp_ok="yes"
while IFS= read -r line; do
    if echo "$line" | grep -qE 'mktemp[^)]*X{4,}\.[a-zA-Z]'; then
        _mktemp_ok="no"
        break
    fi
done < <(grep -rn 'mktemp' "$SCRIPT_DIR"/*.sh "$SCRIPT_DIR"/*.command 2>/dev/null)

check "no mktemp templates with suffix after XXXXXX" \
    "yes" "$_mktemp_ok"

# ── 33. Local TTS integration (skipped with --fast) ────────────
section "Local TTS integration"

VENV_PY="$DEV_VENV/bin/python3"
if [ "${1:-}" = "--fast" ] || [ ! -x "$VENV_PY" ]; then
    printf "  %s  %s\n" "SKIP" "local TTS: venv not installed or --fast mode"
else
    _TTS_TMPD=$(mktemp -d /tmp/quoth_test_tts_XXXXXXXXXX)
    _tts_ok="no"
    # Exercise the real cold-start path (tts_server.py --oneshot), so this
    # covers the Kokoro patches and arg plumbing, not just mlx-audio itself.
    if printf 'test' | "$VENV_PY" "$SCRIPT_DIR/tts_server.py" --oneshot \
            --voice af_heart \
            --speed 1.00 \
            --lang_code a \
            --out "$_TTS_TMPD/quoth.wav" >/dev/null 2>&1 \
            && [ -s "$_TTS_TMPD/quoth.wav" ]; then
        _tts_ok="yes"
    fi
    rm -rf "$_TTS_TMPD"
    check "local TTS generates quoth.wav" "yes" "$_tts_ok"

    # EspeakFallback must be active (phonemizer-fork + espeakng_loader).
    # Without it, out-of-vocabulary words like proper nouns are silently dropped.
    _espeak_ok="no"
    if "$VENV_PY" -c "
from misaki.espeak import EspeakFallback
fb = EspeakFallback(british=True)
" 2>/dev/null; then
        _espeak_ok="yes"
    fi
    check "EspeakFallback initializes (OOV words handled)" "yes" "$_espeak_ok"

    # Verify proper nouns that are NOT in misaki's dictionary get phonemized
    # (not dropped). "Frum" is the canonical test case.
    _oov_ok="no"
    _oov_result=$("$VENV_PY" -c "
from misaki.en import G2P
from misaki.espeak import EspeakFallback
fb = EspeakFallback(british=True)
g2p = G2P(trf=False, british=True, fallback=fb)
_, tokens = g2p('David Frum said hello.')
dropped = [t.text for t in tokens if t.phonemes is None and t.text.strip() not in '.,;:!?']
print('dropped:' + ','.join(dropped) if dropped else 'ok')
" 2>/dev/null) || true
    [ "$_oov_result" = "ok" ] && _oov_ok="yes"
    check "OOV proper nouns phonemized (not dropped)" "yes" "$_oov_ok"
fi

# ── 34. TTS daemon (tts_server.py) ────────────────────────────
section "TTS daemon"

TTS_SERVER="$SCRIPT_DIR/tts_server.py"

check "tts_server.py exists" \
    "yes" "$([ -f "$TTS_SERVER" ] && echo "yes" || echo "no")"

check "tts_server.py: valid Python syntax" \
    "yes" "$(python3 -c "import ast; ast.parse(open('$TTS_SERVER').read())" 2>/dev/null && echo "yes" || echo "no")"

check "tts_server.py: Unix socket (AF_UNIX)" \
    "yes" "$(grep -q 'AF_UNIX' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: idle timeout logic" \
    "yes" "$(grep -q 'IDLE_TIMEOUT' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: SIGTERM signal handling" \
    "yes" "$(grep -q 'SIGTERM' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: PID file management" \
    "yes" "$(grep -q 'tts_server.pid' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: socket cleanup on shutdown" \
    "yes" "$(grep -q 'os.unlink(SOCKET_PATH)' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: flock prevents multiple daemons" \
    "yes" "$(grep -q 'fcntl.flock' "$TTS_SERVER" && echo "yes" || echo "no")"

check "speak.sh: run_local_tts references daemon socket" \
    "yes" "$(grep -q 'TTS_SOCK' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: daemon fallback to one-shot invocation" \
    "yes" "$(grep -q 'falling back to one-shot invocation' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: start_tts_daemon function exists" \
    "yes" "$(grep -q 'start_tts_daemon' "$SPEAK_SH" && echo "yes" || echo "no")"

check "uninstall.command: kills TTS daemon" \
    "yes" "$(grep -q 'tts_server.pid' "$SCRIPT_DIR/uninstall.command" && echo "yes" || echo "no")"

check "tts_server.py: --managed mode support" \
    "yes" "$(grep -q '\-\-managed' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: parent watchdog for orphan detection" \
    "yes" "$(grep -q 'parent_watchdog' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: pipeline warmup" \
    "yes" "$(grep -q 'warmup_pipeline' "$TTS_SERVER" && echo "yes" || echo "no")"

check "install.command: copies speak.sh" \
    "yes" "$(grep -q 'cp -f.*speak.sh' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "install.command: copies tts_server.py" \
    "yes" "$(grep -q 'cp -f.*tts_server.py' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "install.command: copies install-local.sh" \
    "yes" "$(grep -q 'cp -f.*install-local.sh' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "install.command: no symlinks (uses cp not ln)" \
    "yes" "$(grep -q 'ln -s' "$SCRIPT_DIR/install.command" && echo "no" || echo "yes")"

check "uninstall.command: removes tts_server.py" \
    "yes" "$(grep -q 'tts_server.py' "$SCRIPT_DIR/uninstall.command" && echo "yes" || echo "no")"

check "uninstall.command: removes install-local.sh" \
    "yes" "$(grep -q 'install-local.sh' "$SCRIPT_DIR/uninstall.command" && echo "yes" || echo "no")"

check "Quoth.swift: startTTSDaemon method" \
    "yes" "$(grep -q 'startTTSDaemon' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

check "Quoth.swift: stopTTSDaemon method" \
    "yes" "$(grep -q 'stopTTSDaemon' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

check "Quoth.swift: applicationWillTerminate stops daemon" \
    "yes" "$(grep -q 'applicationWillTerminate' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

check "Quoth.swift: applicationWillTerminate kills current process" \
    "yes" "$(awk '/applicationWillTerminate/,/^    }/' "$SETTINGS_SWIFT" | grep -q 'killCurrentProcess' && echo "yes" || echo "no")"
# ── 26. Local speed settings ─────────────────────────────────────

section "Local speed settings"

check "speak.sh: LOCAL_SPEED variable defined" \
    "yes" "$(grep -q 'LOCAL_SPEED=' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: LOCAL_SPEED env var saved before config sourcing" \
    "yes" "$(grep -q '_ENV_LOCAL_SPEED=' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: LOCAL_SPEED restored with env var priority" \
    "yes" "$(grep -q '_ENV_LOCAL_SPEED:-' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: no legacy SPEED env capture" \
    "no" "$(grep -q '_ENV_SPEED=' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: local TTS uses LOCAL_SPEED" \
    "yes" "$(grep -q '_SPEED=\"\$LOCAL_SPEED\"' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: no hard exit for missing python3" \
    "0" "$(grep -c 'command -v python3.*exit 1' "$SPEAK_SH" || true)"

check "Quoth.swift: localSpeed config field" \
    "yes" "$(grep -q 'localSpeed' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

check "Quoth.swift: pickLocalSpeed handler" \
    "yes" "$(grep -q 'pickLocalSpeed' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

check "Quoth.swift: LOCAL_SPEED in config save" \
    "yes" "$(grep -q 'LOCAL_SPEED' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

check "Quoth.swift: default local voice is bf_lily" \
    "yes" "$(grep -q 'bf_lily' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

check "speak.sh: default local voice is bf_lily" \
    "yes" "$(grep -q 'bf_lily' "$SPEAK_SH" && echo "yes" || echo "no")"

check "install.command: default local voice is bf_lily" \
    "yes" "$(grep -q 'bf_lily' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "install.command: LOCAL_SPEED in default config" \
    "yes" "$(grep -q 'LOCAL_SPEED' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

check "tts_server.py: warmup uses bf_lily" \
    "yes" "$(grep -q 'bf_lily' "$TTS_SERVER" && echo "yes" || echo "no")"


# ── 33. MLX memory management ───────────────────────────────────

section "MLX memory management"

# gc/cache cleanup moved from generate_audio to handle_client (idle time)
check "tts_server.py: gc.collect in handle_client (after response)" \
    "yes" "$(grep -q 'gc.collect()' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: mx.metal.clear_cache in handle_client" \
    "yes" "$(grep -q 'mx.metal.clear_cache()' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: deletes segments and audio arrays" \
    "yes" "$(grep -q 'del segments, audio' "$TTS_SERVER" && echo "yes" || echo "no")"

# ── 33b. mlx-audio pin + Kokoro patch strictness ─────────────────
# tts_server.py monkeypatches mlx-audio internals.  If a version bump moves
# those internals the patches must FAIL LOUDLY, not silently no-op: without
# the SineGen fix Kokoro dies mid-text and speak.sh drops the remaining
# sentences without telling anyone.

section "mlx-audio pin and patch strictness"

_INSTALL_LOCAL="$SCRIPT_DIR/install-local.sh"

check "install-local.sh: pins mlx-audio to an exact version" \
    "yes" "$(grep -q 'mlx-audio==\$MLX_AUDIO_VERSION' "$_INSTALL_LOCAL" && echo "yes" || echo "no")"

check "install-local.sh: no unpinned 'pip install mlx-audio'" \
    "yes" "$(grep -qE 'pip" install mlx-audio( |$)' "$_INSTALL_LOCAL" && echo "no" || echo "yes")"

check "install-local.sh: repins an existing venv that drifted" \
    "yes" "$(grep -q 'Repinning mlx-audio' "$_INSTALL_LOCAL" && echo "yes" || echo "no")"

# The pin lives in two files; a mismatch would defeat the whole point.
_PIN_SH=$(grep -m1 '^MLX_AUDIO_VERSION=' "$_INSTALL_LOCAL" | cut -d'"' -f2)
_PIN_PY=$(grep -m1 '^REQUIRED_MLX_AUDIO = ' "$TTS_SERVER" | cut -d'"' -f2)
check "pin matches between install-local.sh and tts_server.py" "$_PIN_SH" "$_PIN_PY"
check "pin is a non-empty version string" \
    "yes" "$(echo "$_PIN_SH" | grep -qE '^[0-9]+\.[0-9]+' && echo "yes" || echo "no")"

check "tts_server.py: PatchError exists" \
    "yes" "$(grep -q 'class PatchError' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: patches no longer swallowed as non-fatal" \
    "yes" "$(grep -q 'patch skipped (non-fatal)' "$TTS_SERVER" && echo "no" || echo "yes")"

check "tts_server.py: _verify_patches asserts patches took effect" \
    "yes" "$(grep -q 'def _verify_patches' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: verify checks the methods are ours, not just sentinels" \
    "yes" "$(grep -q '__module__.*!= __name__' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: apply_patches shared by daemon and one-shot" \
    "yes" "$(grep -q 'def apply_patches' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: warns when mlx-audio version drifts off the pin" \
    "yes" "$(grep -q 'def _check_mlx_audio_version' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: startup failure recorded in FATAL_FILE" \
    "yes" "$(grep -q 'def _write_fatal' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: stale fatal reason cleared on healthy start" \
    "yes" "$(grep -q '_clear_fatal()' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: PatchError exits non-zero (not a lock-conflict 0)" \
    "yes" "$(grep -q 'sys.exit(3)' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: --oneshot mode exists" \
    "yes" "$(grep -q '"--oneshot" in sys.argv' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: --oneshot writes to --out, not parsed stdout" \
    "yes" "$(grep -q 'requires --out PATH' "$TTS_SERVER" && echo "yes" || echo "no")"

# speak.sh's cold-start fallback must run PATCHED Kokoro.  Calling
# `python -m mlx_audio.tts.generate` runs it unpatched: the SineGen crash
# returns and Voice Mixer blend specs fail outright.
check "speak.sh: fallback goes through tts_server.py --oneshot" \
    "yes" "$(grep -q 'tts_server.py" --oneshot' "$SPEAK_SH" && echo "yes" || echo "no")"

# Comments may still mention it (they explain why it is gone) -- only real
# code lines matter here.
check "speak.sh: fallback no longer calls mlx_audio.tts.generate directly" \
    "yes" "$(grep -vE '^[[:space:]]*#' "$SPEAK_SH" | grep -q 'mlx_audio.tts.generate' && echo "no" || echo "yes")"

check "speak.sh: failure dialog shows the daemon's fatal reason" \
    "yes" "$(grep -q 'TTS_FATAL_FILE' "$SPEAK_SH" && echo "yes" || echo "no")"

# Functional checks — need the real mlx-audio in the dev venv.
if "$VENV_PYTHON" -c "import mlx_audio" 2>/dev/null; then
    _PATCH_PROBE=$("$VENV_PYTHON" - "$TTS_SERVER" <<'PYEOF' 2>/dev/null
import importlib.util, sys
spec = importlib.util.spec_from_file_location("tts_server", sys.argv[1])
ts = importlib.util.module_from_spec(spec); sys.modules["tts_server"] = ts
spec.loader.exec_module(ts)
from mlx_audio.tts.models.kokoro import istftnet
from mlx_audio.tts.models.kokoro.pipeline import KokoroPipeline

out = []
# 1. patches apply and verify against the pinned version
try:
    ts.apply_patches()
    out.append("applied" if (getattr(istftnet.SineGen, "_quoth_len_fix", False)
                             and getattr(KokoroPipeline, "_quoth_blend", False)) else "sentinel-missing")
except Exception as e:
    out.append(f"raised:{e.__class__.__name__}")
# 2. a moved internal is fatal, not a silent skip
saved = istftnet.SineGen._f02sine
del istftnet.SineGen._f02sine
del istftnet.SineGen._quoth_len_fix
try:
    ts._patch_kokoro()
    out.append("no-error")
except ts.PatchError:
    out.append("PatchError")
except Exception as e:
    out.append(f"wrong:{e.__class__.__name__}")
istftnet.SineGen._f02sine = saved
# 3. a foreign override after patching is caught
ts._patch_kokoro()
istftnet.SineGen.__call__ = lambda self, f0: None
try:
    ts._verify_patches()
    out.append("no-error")
except ts.PatchError:
    out.append("PatchError")
except Exception as e:
    out.append(f"wrong:{e.__class__.__name__}")
print("|".join(out))
PYEOF
)
    check "patches apply and verify on the pinned mlx-audio" \
        "applied" "$(echo "$_PATCH_PROBE" | cut -d'|' -f1)"
    check "a moved mlx-audio internal raises PatchError" \
        "PatchError" "$(echo "$_PATCH_PROBE" | cut -d'|' -f2)"
    check "a foreign override after patching raises PatchError" \
        "PatchError" "$(echo "$_PATCH_PROBE" | cut -d'|' -f3)"
else
    printf "  SKIP  patch strictness functional checks (mlx_audio unavailable)\n"
fi


# ── 34. Generation cancellation on client disconnect ─────────────

section "Generation cancellation"

check "tts_server.py: CancelledError exception class" \
    "yes" "$(grep -q 'class CancelledError' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: generate_audio accepts cancel_check parameter" \
    "yes" "$(grep -q 'def generate_audio.*cancel_check' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: cancel_check called between segments" \
    "yes" "$(awk '/for result in results/,/segments.append/' "$TTS_SERVER" | grep -q 'cancel_check' && echo "yes" || echo "no")"

check "tts_server.py: raises CancelledError on disconnect" \
    "yes" "$(grep -q 'raise CancelledError' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: _client_gone helper uses select" \
    "yes" "$(grep -q 'def _client_gone' "$TTS_SERVER" && grep -q 'select.select' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: handle_client passes cancel_check lambda" \
    "yes" "$(grep -q 'cancel_check=lambda' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: CancelledError caught in handle_client" \
    "yes" "$(grep -q 'except CancelledError' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: cancelled generation is logged" \
    "yes" "$(grep -q 'generation cancelled' "$TTS_SERVER" && echo "yes" || echo "no")"

# ── 35. Threaded client handling ─────────────────────────────────

section "Threaded client handling"

check "tts_server.py: clients handled in threads" \
    "yes" "$(grep -q 'threading.Thread(target=handle_client' "$TTS_SERVER" && echo "yes" || echo "no")"

check "tts_server.py: client threads are daemon threads" \
    "yes" "$(grep -q 'daemon=True' "$TTS_SERVER" && echo "yes" || echo "no")"

# ── 36. Orphaned temp dir cleanup ────────────────────────────────

section "Orphaned temp dir cleanup"

check "tts_server.py: cleans up quoth_tts_ temp dirs on startup" \
    "yes" "$(grep -q 'quoth_tts_' "$TTS_SERVER" && grep -q 'shutil.rmtree' "$TTS_SERVER" && echo "yes" || echo "no")"

# ── 37. Unicode sanitization ────────────────────────────────────

section "Unicode sanitization"

check "speak.sh: sanitizes text with iconv before TTS" \
    "yes" "$(grep -q 'iconv -f UTF-8 -t UTF-8//IGNORE' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: iconv runs after reading text, before save" \
    "yes" "$(awk '/Strip invalid Unicode/,/Save text for live/' "$SPEAK_SH" | grep 'iconv' >/dev/null 2>&1 && echo "yes" || echo "no")"

check "iconv: preserves normal ASCII" \
    "Hello world" "$(printf 'Hello world' | iconv -f UTF-8 -t UTF-8//IGNORE)"

check "iconv: preserves accented characters" \
    "café résumé" "$(printf 'caf\xc3\xa9 r\xc3\xa9sum\xc3\xa9' | iconv -f UTF-8 -t UTF-8//IGNORE)"

check "iconv: preserves CJK characters" \
    "$(printf '\xe4\xb8\xad\xe6\x96\x87')" "$(printf '\xe4\xb8\xad\xe6\x96\x87' | iconv -f UTF-8 -t UTF-8//IGNORE)"

check "iconv: strips unpaired surrogates" \
    "ab" "$(printf 'a\xed\xb3\x95b' | iconv -f UTF-8 -t UTF-8//IGNORE)"

check "iconv: strips invalid bytes" \
    "ab" "$(printf 'a\xfe\xffb' | iconv -f UTF-8 -t UTF-8//IGNORE)"

check "iconv: empty string passes through" \
    "" "$(printf '' | iconv -f UTF-8 -t UTF-8//IGNORE)"

# ── 38. Mute check ──────────────────────────────────────────────

section "Mute check"

check "speak.sh: checks mute status before TTS" \
    "yes" "$(grep -q 'output muted of (get volume settings)' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: mute dialog offers Unmute & Play" \
    "yes" "$(grep -q 'Unmute & Play' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: unmutes system audio on confirmation" \
    "yes" "$(grep -q 'set volume without output muted' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: mute check exits on Cancel" \
    "yes" "$(awk '/MUTE_CHECKED/,/exit 0/' "$SPEAK_SH" | grep -q 'exit 0' && echo "yes" || echo "no")"
# ── 27. Sentence-by-sentence generation ──────────────────────────

section "Sentence-by-sentence generation"

check "speak.sh: split_sentences function exists" \
    "yes" "$(grep -q 'split_sentences()' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: split_sentences uses regex on sentence boundaries" \
    "yes" "$(grep -q 're.split' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: no run_elevenlabs_tts function" \
    "no" "$(grep -q 'run_elevenlabs_tts' "$SPEAK_SH" && echo "yes" || echo "no")"

# Pipeline loop parses offset/len from split_sentences and passes to play_audio
_PIPE_LOOP=$(awk '/^while IFS=.*read -r _OFFSET _SENT_LEN _SENTENCE/,/^done <<< "\$_SENTENCES"/' "$SPEAK_SH")
check "speak.sh: pipeline loop passes sentence offset to play_audio" \
    "yes" "$(echo "$_PIPE_LOOP" | grep -q 'play_audio.*_OFFSET.*_SENT_LEN' && echo "yes" || echo "no")"

check "speak.sh: single local pipeline loop only" \
    "1" "$(grep -c '^while IFS=.*read -r _OFFSET _SENT_LEN _SENTENCE' "$SPEAK_SH")"

# Functional tests for sentence splitting
_SPLIT_PY="${VENV_PYTHON:-python3}"
[ -x "$_SPLIT_PY" ] || _SPLIT_PY=python3

_split_count() {
    "$_SPLIT_PY" -c "
import re, sys
text = sys.stdin.read().rstrip('\n')
parts = re.split(r'(?<=[.!?])\s+', text)
c=0
for p in parts:
    if p.strip(): c+=1
print(c)
" <<< "$1" 2>/dev/null
}

check "split: single sentence unchanged" \
    "Hello world." "$("$_SPLIT_PY" -c "
import re, sys
text = sys.stdin.read().rstrip('\n')
parts = re.split(r'(?<=[.!?])\s+', text)
for p in parts:
    p = p.strip()
    if p: print(p)
" <<< "Hello world.")"

check "split: two sentences produce two lines" \
    "2" "$(_split_count "First sentence. Second sentence.")"

check "split: preserves text within sentences" \
    "First sentence." "$("$_SPLIT_PY" -c "
import re, sys
text = sys.stdin.read().rstrip('\n')
parts = re.split(r'(?<=[.!?])\s+', text)
for p in parts:
    p = p.strip()
    if p: print(p); break
" <<< "First sentence. Second sentence.")"

check "split: handles question marks" \
    "2" "$(_split_count "What time is it? It is noon.")"

check "split: handles exclamation marks" \
    "2" "$(_split_count "Wow! That is great.")"

check "split: no split mid-sentence" \
    "1" "$(_split_count "Hello world without punctuation")"


# ── 40. PID and toggle mechanism ─────────────────────────────────

section "PID and toggle mechanism"

check "speak.sh: stores own PID in PID file" \
    "yes" "$(grep -q 'echo "\$\$" > "\$PID_FILE"' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: cleanup kills PLAY_PID" \
    "yes" "$(grep -q 'kill "\$PLAY_PID"' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: play_audio does NOT write to PID file" \
    "no" "$(awk '/^play_audio\(\)/,/^}/' "$SPEAK_SH" | grep -q 'PID_FILE' && echo "yes" || echo "no")"

check "speak.sh: toggle reads PID file and kills process" \
    "yes" "$(grep -q 'kill "\$OLD_PID"' "$SPEAK_SH" && echo "yes" || echo "no")"
# ── 28. Audio pipeline (overlapping generation and playback) ──────

section "Audio pipeline (overlapping generation and playback)"

# play_audio must be non-blocking (start afplay, don't wait)
check "play_audio is non-blocking (no wait inside)" \
    "0" "$(awk '/^play_audio\(\)/,/^}/' "$SPEAK_SH" | grep -c 'wait')"

check "wait_audio() defined" \
    "yes" "$(grep -q '^wait_audio()' "$SPEAK_SH" && echo "yes" || echo "no")"

check "wait_audio waits for PLAY_PID" \
    "yes" "$(awk '/^wait_audio\(\)/,/^}/' "$SPEAK_SH" | grep -q 'wait.*PLAY_PID' && echo "yes" || echo "no")"

check "_PREV_TMP_FILE initialized" \
    "yes" "$(grep -q '_PREV_TMP_FILE=""' "$SPEAK_SH" && echo "yes" || echo "no")"

check "_PREV_TMP_DIR initialized" \
    "yes" "$(grep -q '_PREV_TMP_DIR=""' "$SPEAK_SH" && echo "yes" || echo "no")"

check "cleanup removes _PREV_TMP_FILE" \
    "yes" "$(awk '/^cleanup\(\)/,/^}/' "$SPEAK_SH" | grep -q '_PREV_TMP_FILE' && echo "yes" || echo "no")"

check "cleanup removes _PREV_TMP_DIR" \
    "yes" "$(awk '/^cleanup\(\)/,/^}/' "$SPEAK_SH" | grep -q '_PREV_TMP_DIR' && echo "yes" || echo "no")"

# Local sentence loop: wait_audio before play_audio (pipeline pattern)
_LOCAL_LOOP=$(awk '/^while IFS=.*read -r _OFFSET _SENT_LEN _SENTENCE/,/^done <<< "\$_SENTENCES"/' "$SPEAK_SH")
check "local loop: calls wait_audio" \
    "yes" "$(echo "$_LOCAL_LOOP" | grep -q 'wait_audio' && echo "yes" || echo "no")"

check "local loop: wait_audio before play_audio" \
    "yes" "$(echo "$_LOCAL_LOOP" | awk '/wait_audio/{found=1} /play_audio/{if(found) {print "yes"; exit}}' | head -1)"

check "local loop: final wait_audio after loop" \
    "yes" "$(awk '/done <<< "\$_SENTENCES"/,/TEXT="\$_SAVED_TEXT"/' "$SPEAK_SH" | grep -q 'wait_audio' && echo "yes" || echo "no")"

check "local loop: cleans up _PREV_TMP_FILE" \
    "yes" "$(echo "$_LOCAL_LOOP" | grep -q '_PREV_TMP_FILE' && echo "yes" || echo "no")"

check "speak.sh: no cloud sentence loop" \
    "no" "$(grep -q 'ElevenLabs.*cloud\|TTS_BACKEND.*=.*local' "$SPEAK_SH" && echo "yes" || echo "no")"


# ── 42. Daemon generation lock (thread safety) ──────────────────

section "Daemon generation lock"

TTS_SERVER="$SCRIPT_DIR/tts_server.py"

check "daemon defines generation_lock" \
    "yes" "$(grep -q 'generation_lock' "$TTS_SERVER" && echo "yes" || echo "no")"

check "daemon uses threading.Lock for generation" \
    "yes" "$(grep -q 'threading.Lock' "$TTS_SERVER" && echo "yes" || echo "no")"

check "daemon wraps generate_audio with lock" \
    "yes" "$(grep -q 'with generation_lock' "$TTS_SERVER" && echo "yes" || echo "no")"

# ── 43. Signal handling and cleanup robustness ───────────────────

section "Signal handling and cleanup robustness"

# cleanup() must disable set -e (bash 3.2 trap quirk)
check "cleanup disables set -e" \
    "yes" "$(awk '/^cleanup\(\)/,/^}/' "$SPEAK_SH" | grep -q 'set +e' && echo "yes" || echo "no")"

# cleanup handles empty PLAY_PID (guarded by -n)
check "cleanup guards PLAY_PID with -n" \
    "yes" "$(awk '/^cleanup\(\)/,/^}/' "$SPEAK_SH" | grep -q '\[ -n "\$PLAY_PID" \]' && echo "yes" || echo "no")"

# Separate traps: EXIT for normal cleanup, INT/TERM for signal cleanup + explicit exit
# (bash resumes execution after a trap handler unless the handler calls exit)
check "trap cleanup EXIT" \
    "yes" "$(grep -q 'trap cleanup EXIT$' "$SPEAK_SH" && echo "yes" || echo "no")"
check "trap INT exits 130" \
    "yes" "$(grep -q "trap 'cleanup; exit 130' INT" "$SPEAK_SH" && echo "yes" || echo "no")"
check "trap TERM exits 143" \
    "yes" "$(grep -q "trap 'cleanup; exit 143' TERM" "$SPEAK_SH" && echo "yes" || echo "no")"

# cleanup only removes PID_FILE if it's ours (prevents clobbering a new instance)
check "cleanup conditionally removes own PID_FILE" \
    "yes" "$(awk '/^cleanup\(\)/,/^}/' "$SPEAK_SH" | grep -q 'cat "\$PID_FILE".*\$\$' && echo "yes" || echo "no")"
# ── 29. set -e containment ──────────────────────────────────────

section "set -e containment"

# run_local_tts must NOT leak set -e to the global scope.
check "run_local_tts: does not contain set -e (no leak)" \
    "0" "$(awk '/^run_local_tts\(\)/,/^}/' "$SPEAK_SH" | grep -c 'set -e' || true)"

check "speak.sh: cleanup defensively uses set +e" \
    "yes" "$(awk '/^cleanup\(\)/,/^}/' "$SPEAK_SH" | grep -q 'set +e' && echo "yes" || echo "no")"

check "speak.sh: no run_elevenlabs_tts function" \
    "no" "$(grep -q 'run_elevenlabs_tts' "$SPEAK_SH" && echo "yes" || echo "no")"


# ── 45. PID file safety ──────────────────────────────────────────

section "PID file safety"

# Toggle checks if process exists (kill -0) before killing
check "toggle does kill -0 before kill" \
    "yes" "$(grep -q 'kill -0 "\$OLD_PID"' "$SPEAK_SH" && echo "yes" || echo "no")"

# Toggle kills children first (curl, python, afplay) so bash can handle SIGTERM
check "toggle uses pkill -P to kill children first" \
    "yes" "$(grep -q 'pkill -P "\$OLD_PID"' "$SPEAK_SH" && echo "yes" || echo "no")"

# Toggle only kills if process is alive (kill follows kill -0 check)
check "toggle kill is inside if kill -0 block" \
    "yes" "$(grep -A 5 'kill -0.*OLD_PID.*then' "$SPEAK_SH" | grep -q 'kill "\$OLD_PID"' && echo "yes" || echo "no")"

# Toggle waits for old process to die before proceeding
check "toggle waits for old process to die" \
    "yes" "$(grep -A 8 'pkill -P "\$OLD_PID"' "$SPEAK_SH" | grep -q 'sleep 0.0[1-9]\|sleep 0.1' && echo "yes" || echo "no")"

# Toggle force-kills if process still alive after grace period
check "toggle force-kills (kill -9) as fallback" \
    "yes" "$(grep -q 'kill -9 "\$OLD_PID"' "$SPEAK_SH" && echo "yes" || echo "no")"

# Toggle only removes PID file if it still belongs to the killed process
# (prevents race: new instance writes PID while toggle waits for old to die)
check "toggle conditionally removes PID (checks OLD_PID)" \
    "yes" "$(awk '/pkill -P.*OLD_PID/,/exit 0/' "$SPEAK_SH" | grep -q 'cat "\$PID_FILE".*OLD_PID' && echo "yes" || echo "no")"

# PID file stores $$ (speak.sh PID, not afplay PID)
check "PID file stores \$\$ (shell PID)" \
    "yes" "$(grep -q 'echo "\$\$" > "\$PID_FILE"' "$SPEAK_SH" && echo "yes" || echo "no")"

# Stale PID file is cleaned up (process not running)
check "stale PID file cleaned on dead process" \
    "yes" "$(awk '/kill -0.*OLD_PID/,/fi/{next} /rm -f.*PID_FILE/' "$SPEAK_SH" | head -1 | grep -q 'rm' && echo "yes" || echo "no")"

# Cleanup uses pkill -P to kill all children
check "cleanup uses pkill -P \$\$ to kill all children" \
    "yes" "$(awk '/^cleanup\(\)/,/^}/' "$SPEAK_SH" | grep -q 'pkill -P \$\$' && echo "yes" || echo "no")"

# _DAEMON_PID tracked in shared state (local TTS daemon requests)
check "_DAEMON_PID initialized in shared state" \
    "yes" "$(grep -q '^_DAEMON_PID=""' "$SPEAK_SH" && echo "yes" || echo "no")"

# cleanup kills _DAEMON_PID's children (python3 inside subshell) then the subshell
check "cleanup kills _DAEMON_PID children (pkill -P + kill)" \
    "yes" "$(awk '/^cleanup\(\)/,/^}/' "$SPEAK_SH" | grep -q 'pkill -P "\$_DAEMON_PID"' && echo "yes" || echo "no")"

# No cloud curl path remains in speak.sh
check "speak.sh: no curl background path" \
    "no" "$(grep -q 'curl' "$SPEAK_SH" && echo "yes" || echo "no")"

# Daemon request runs in background + wait (interruptible by SIGTERM)
check "daemon request runs in background (& + wait)" \
    "yes" "$(awk '/^run_local_tts\(\)/,/^}/' "$SPEAK_SH" | grep -q '_DAEMON_PID=\$!' && echo "yes" || echo "no")"

# Direct fallback runs in background + wait
check "one-shot fallback runs in background (& + wait)" \
    "yes" "$(awk '/^run_local_tts\(\)/,/^}/' "$SPEAK_SH" | grep -q -- '--out "\$TMP_FILE" >> "\$LOG_FILE" 2>&1 &' && echo "yes" || echo "no")"

# Log directory is created if missing
check "log dir created with mkdir -p" \
    "yes" "$(grep -q 'mkdir -p.*dirname.*LOG_FILE' "$SPEAK_SH" && echo "yes" || echo "no")"

# ── 46. Sentence splitting edge cases ────────────────────────────

section "Sentence splitting edge cases"

_SPLIT_PY="${VENV_PYTHON:-python3}"
[ -x "$_SPLIT_PY" ] || _SPLIT_PY=python3

_run_split() {
    "$_SPLIT_PY" -c "
import re, sys
text = sys.stdin.read().rstrip('\n')
try:
    import pysbd
    seg = pysbd.Segmenter(language='en', clean=False)
    parts = seg.segment(text)
except ImportError:
    _ABR = re.compile(r'\b(Mr|Mrs|Ms|Dr|Prof|Sr|Jr|St|vs|etc)\. ')
    _p = _ABR.sub(lambda m: m.group(1) + '\x00 ', text)
    _p = re.sub(r'\b([A-Z])\. ', lambda m: m.group(1) + '\x00 ', _p)
    parts = [p.replace('\x00', '.') for p in re.split(r'(?<=[.!?])\s+', _p)]
for p in parts:
    p = p.strip()
    if p: print(p)
" <<< "$1" 2>/dev/null || printf '%s\n' "$1"
}

# Single word, no punctuation → one line
check "split: single word" \
    "1" "$(echo "$(_run_split "Hello")" | wc -l | tr -d ' ')"

# Embedded newlines → split respects them
check "split: embedded newlines" \
    "2" "$(echo "$(_run_split "Line one.
Line two.")" | wc -l | tr -d ' ')"

# Glob characters preserved (no expansion)
check "split: glob chars preserved" \
    "What*" "$(echo "$(_run_split "What*")" | head -1)"

# Text with only punctuation
check "split: punctuation-only text" \
    "1" "$(echo "$(_run_split "...")" | wc -l | tr -d ' ')"

# Unicode text (no ASCII punctuation) → one sentence
check "split: CJK without ASCII punctuation stays together" \
    "1" "$(echo "$(_run_split "这是一个测试")" | wc -l | tr -d ' ')"

# Abbreviations should stay with the following text (not split)
check "split: abbreviation Mr. stays with name" \
    "1" "$(echo "$(_run_split "Mr. Smith went home.")" | wc -l | tr -d ' ')"

# Semicolons and colons are not sentence enders
check "split: semicolons stay in sentence" \
    "1" "$(echo "$(_run_split "First part; second part.")" | wc -l | tr -d ' ')"

# Multiple whitespace between sentences
check "split: double space between sentences" \
    "2" "$(echo "$(_run_split "First.  Second.")" | wc -l | tr -d ' ')"

# split_sentences has a fallback if python fails
check "split_sentences has fallback on python failure" \
    "yes" "$(grep -q '|| printf' "$SPEAK_SH" && echo "yes" || echo "no")"

# ── 46a2. Sentence splitting: quality ───────────────────────────

section "Sentence splitting quality"

# Abbreviations must not trigger sentence splits
check "split: Dr. stays with name" \
    "2" "$(echo "$(_run_split "Dr. Smith said hello. He was tired.")" | wc -l | tr -d ' ')"

check "split: Mrs. stays with name" \
    "1" "$(echo "$(_run_split "Mrs. Jones went to the store.")" | wc -l | tr -d ' ')"

check "split: Prof. stays with name" \
    "1" "$(echo "$(_run_split "Prof. Brown teaches history.")" | wc -l | tr -d ' ')"

# Spaced initials must not split
check "split: J. K. Rowling stays together" \
    "2" "$(echo "$(_run_split "J. K. Rowling wrote Harry Potter. It sold millions.")" | wc -l | tr -d ' ')"

# Colons in prose are not sentence enders
check "split: colon kept in sentence" \
    "2" "$(echo "$(_run_split "He had one goal: win the race. And he did.")" | wc -l | tr -d ' ')"

# Normal two-sentence text still splits
check "split: two sentences split correctly" \
    "2" "$(echo "$(_run_split "Hello world. Goodbye world.")" | wc -l | tr -d ' ')"

# Structural: speak.sh tries pySBD before regex fallback
check "speak.sh: split_sentences tries pySBD" \
    "yes" "$(grep -q 'import pysbd' "$SPEAK_SH" && echo "yes" || echo "no")"

# Structural: regex fallback does not split on colons/semicolons
check "speak.sh: regex fallback has no colon/semicolon" \
    "no" "$(awk '/^split_sentences/,/^}/' "$SPEAK_SH" | grep -qF '[.!?;:]' && echo "yes" || echo "no")"

# Structural: regex fallback protects abbreviations
check "speak.sh: regex fallback protects abbreviations" \
    "yes" "$(awk '/^split_sentences/,/^}/' "$SPEAK_SH" | grep -q 'Mr|Mrs' && echo "yes" || echo "no")"

# Functional: test the regex fallback explicitly (force pySBD import to fail)
_run_split_regex() {
    "$_SPLIT_PY" -c "
import re, sys
text = sys.stdin.read().rstrip('\n')
_ABR = re.compile(r'\b(Mr|Mrs|Ms|Dr|Prof|Sr|Jr|St|vs|etc)\. ')
_p = _ABR.sub(lambda m: m.group(1) + '\x00 ', text)
_p = re.sub(r'\b([A-Z])\. ', lambda m: m.group(1) + '\x00 ', _p)
parts = [p.replace('\x00', '.') for p in re.split(r'(?<=[.!?])\s+', _p)]
for p in parts:
    p = p.strip()
    if p: print(p)
" <<< "$1" 2>/dev/null || printf '%s\n' "$1"
}

check "regex fallback: Dr. stays with name" \
    "2" "$(echo "$(_run_split_regex "Dr. Smith said hello. He was tired.")" | wc -l | tr -d ' ')"

check "regex fallback: Mr. stays with name" \
    "1" "$(echo "$(_run_split_regex "Mr. Smith went home.")" | wc -l | tr -d ' ')"

check "regex fallback: J. K. stays together" \
    "2" "$(echo "$(_run_split_regex "J. K. Rowling wrote Harry Potter. It sold millions.")" | wc -l | tr -d ' ')"

check "regex fallback: colon kept in sentence" \
    "2" "$(echo "$(_run_split_regex "He had one goal: win the race. And he did.")" | wc -l | tr -d ' ')"

check "regex fallback: semicolons kept in sentence" \
    "1" "$(echo "$(_run_split_regex "First part; second part.")" | wc -l | tr -d ' ')"

check "regex fallback: basic two sentences" \
    "2" "$(echo "$(_run_split_regex "Hello world. Goodbye world.")" | wc -l | tr -d ' ')"

# ── 46b. Sentence splitting: offset format ─────────────────────

section "Sentence splitting: offset format"

# The new split_sentences outputs offset<TAB>len<TAB>sentence per line.
_test_split_offsets() {
    local py="${VENV_PYTHON:-python3}"
    [ -x "$py" ] || py=python3
    "$py" -c "
import re, sys
text = sys.stdin.read().rstrip('\n')
try:
    import pysbd
    seg = pysbd.Segmenter(language='en', clean=False)
    parts = seg.segment(text)
except ImportError:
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
" <<< "$1" 2>/dev/null
}

# Verify speak.sh split_sentences uses offset format
check "split_sentences outputs offset format" \
    "yes" "$(grep -q "print(f'" "$SPEAK_SH" && grep -q 'idx.*len(p)' "$SPEAK_SH" && echo "yes" || echo "no")"

# Two sentences: verify format and offset computation
_OFF_RESULT=$(_test_split_offsets "Hello. World.")
check "offset: format is offset<TAB>len<TAB>sentence" \
    "0	6	Hello." "$(echo "$_OFF_RESULT" | head -1)"
check "offset: second sentence offset accounts for gap" \
    "7	6	World." "$(echo "$_OFF_RESULT" | sed -n '2p')"

# Repeated sentences: offsets advance (not all 0)
_OFF_RESULT=$(_test_split_offsets "Yes. Yes. Yes.")
check "offset: repeated sentences advance correctly" \
    "0|5|10" "$(echo "$_OFF_RESULT" | cut -f1 | tr '\n' '|' | sed 's/|$//')"

# David Frum: colon stays in sentence, only period splits
_OFF_RESULT=$(_test_split_offsets "David Frum: Hello, and welcome to The David Frum Show. I'm David Frum, a staff writer at The Atlantic.")
check "offset: David Frum second sentence at 55" \
    "55" "$(echo "$_OFF_RESULT" | sed -n '2p' | cut -f1)"

# ── 47. Temp file lifecycle ──────────────────────────────────────

section "Temp file lifecycle"

# run_local_tts must NOT delete TMP_FILE (the pipeline loop handles cleanup
# via _PREV_TMP_FILE — deleting here races with afplay opening the file)
check "run_local_tts does NOT delete TMP_FILE at start" \
    "no" "$(awk '/^run_local_tts\(\)/,/^}/' "$SPEAK_SH" | head -5 | grep -q 'rm -f "\$TMP_FILE"' && echo "yes" || echo "no")"

# No cloud TTS function remains
check "speak.sh: no run_elevenlabs_tts" \
    "no" "$(grep -q 'run_elevenlabs_tts' "$SPEAK_SH" && echo "yes" || echo "no")"

# Daemon generate_audio: tmp_dir is assigned BEFORE the try block
# (so it's in scope in the except handler)
check "daemon generate_audio: tmp_dir assigned before try" \
    "yes" "$(python3 -c "
import ast
with open('$TTS_SERVER') as f:
    tree = ast.parse(f.read())
for node in ast.walk(tree):
    if isinstance(node, ast.FunctionDef) and node.name == 'generate_audio':
        body = node.body
        # Find tmp_dir assignment and try block positions
        tmp_dir_line = None
        try_line = None
        for stmt in body:
            if isinstance(stmt, ast.Assign):
                for t in stmt.targets:
                    if isinstance(t, ast.Name) and t.id == 'tmp_dir':
                        tmp_dir_line = stmt.lineno
            if isinstance(stmt, ast.Try) and try_line is None:
                try_line = stmt.lineno
        if tmp_dir_line and try_line and tmp_dir_line < try_line:
            print('yes')
        else:
            print('no')
        break
else:
    print('no')
" 2>/dev/null || echo "no")"

# Daemon: CancelledError caught by except Exception in generate_audio
check "daemon: CancelledError inherits from Exception" \
    "yes" "$(grep -q 'class CancelledError(Exception)' "$TTS_SERVER" && echo "yes" || echo "no")"

# Daemon: handle_client closes connection in finally block
check "daemon: connection closed in finally" \
    "yes" "$(grep -A 3 'finally:' "$TTS_SERVER" | grep -q 'conn.close' && echo "yes" || echo "no")"

# STATUS_FILE is NOT removed in cleanup — it persists for the Swift app
# to read the last playback timestamp. Stale data is benign (the app checks age).
check "cleanup does NOT remove STATUS_FILE (persists for app)" \
    "no" "$(awk '/^cleanup\(\)/,/^}/' "$SPEAK_SH" | grep -q 'STATUS_FILE' && echo "yes" || echo "no")"
# ── 30. Pipeline state edge cases ────────────────────────────────

section "Pipeline state edge cases"

check "wait_audio guards empty PLAY_PID" \
    "yes" "$(awk '/^wait_audio\(\)/,/^}/' "$SPEAK_SH" | grep -q '\[ -n "\$PLAY_PID" \]' && echo "yes" || echo "no")"

check "wait_audio clears PLAY_PID" \
    "yes" "$(awk '/^wait_audio\(\)/,/^}/' "$SPEAK_SH" | grep -q 'PLAY_PID=""' && echo "yes" || echo "no")"

check "wait_audio tolerates afplay failure (|| true)" \
    "yes" "$(awk '/^wait_audio\(\)/,/^}/' "$SPEAK_SH" | grep -q '|| true' && echo "yes" || echo "no")"

# _FIRST flag: error dialog only on first sentence failure
_PIPE_LOOP=$(awk '/^while IFS=.*read -r _OFFSET _SENT_LEN _SENTENCE/,/^done <<< "\$_SENTENCES"/' "$SPEAK_SH")
check "local loop: error dialog only on first sentence" \
    "yes" "$(echo "$_PIPE_LOOP" | grep -q '\$_FIRST.*_ok.*-ne 0' && echo "yes" || echo "no")"

check "pipeline handles single sentence (wait_audio after loop)" \
    "yes" "$(awk '/done <<< "\$_SENTENCES"/{found++} found==1 && /wait_audio/{print "yes"; exit}' "$SPEAK_SH" | head -1)"



# ── 50. Local TTS failure modes ──────────────────────────────────

section "Local TTS failure modes"

# Daemon client socket read timeout
check "daemon client socket timeout" \
    "yes" "$(grep -q 'conn.settimeout' "$TTS_SERVER" && echo "yes" || echo "no")"

# run_local_tts: fallback to one-shot invocation when daemon unavailable.
# Must be tts_server.py --oneshot (patched Kokoro), not raw mlx-audio.
check "run_local_tts: fallback to patched one-shot invocation" \
    "yes" "$(awk '/^run_local_tts/,/^}/' "$SPEAK_SH" | grep -q 'tts_server.py" --oneshot' && echo "yes" || echo "no")"


# ── 51. Functional: toggle kills entire process tree ──────────────

section "Functional: toggle and rapid invocation"

_TESTTMP=$(mktemp -d "${TMPDIR:-/tmp}/quoth_test_XXXXXXXXXX")

# Simulate toggle: PID file with running process → kills children + parent
(
    set +e  # match speak.sh behavior (no set -e)
    # Start a background sleep to simulate speak.sh
    sleep 30 &
    _SIM_PID=$!

    _PID_FILE="$_TESTTMP/quoth_tts.pid"
    echo "$_SIM_PID" > "$_PID_FILE"

    # New invocation: read PID, kill children first, then parent
    OLD_PID=$(cat "$_PID_FILE" 2>/dev/null)
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
        pkill -P "$OLD_PID" 2>/dev/null
        kill "$OLD_PID" 2>/dev/null
        for _i in 1 2 3 4 5; do
            kill -0 "$OLD_PID" 2>/dev/null || break
            sleep 0.1
        done
        kill -0 "$OLD_PID" 2>/dev/null && kill -9 "$OLD_PID" 2>/dev/null
        rm -f "$_PID_FILE"
    fi
    # Verify the process is dead
    sleep 0.1
    kill -0 "$_SIM_PID" 2>/dev/null && echo "alive" || echo "dead"
) > "$_TESTTMP/toggle_result" 2>/dev/null
check "toggle kills previous process" \
    "dead" "$(cat "$_TESTTMP/toggle_result")"

# Simulate stale PID (process not running) → clean up and proceed
(
    _PID_FILE="$_TESTTMP/quoth_tts2.pid"
    echo "99999999" > "$_PID_FILE"  # PID that doesn't exist
    if [ -f "$_PID_FILE" ]; then
        OLD_PID=$(cat "$_PID_FILE" 2>/dev/null)
        if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
            echo "would_kill"
        else
            rm -f "$_PID_FILE"
            echo "cleaned_stale"
        fi
    fi
) > "$_TESTTMP/stale_result" 2>/dev/null
check "stale PID file: cleaned up, no kill sent" \
    "cleaned_stale" "$(cat "$_TESTTMP/stale_result")"

# Rapid triple-invoke: B kills A (with pkill+wait), C sees no PID file
(
    set +e  # match speak.sh behavior (no set -e)
    _PID_FILE="$_TESTTMP/quoth_tts3.pid"

    # Instance A: starts running
    sleep 30 &
    A_PID=$!
    echo "$A_PID" > "$_PID_FILE"

    # Instance B: toggle-kills A with new robust mechanism
    OLD_PID=$(cat "$_PID_FILE" 2>/dev/null)
    pkill -P "$OLD_PID" 2>/dev/null
    kill "$OLD_PID" 2>/dev/null
    for _i in 1 2 3 4 5; do
        kill -0 "$OLD_PID" 2>/dev/null || break
        sleep 0.1
    done
    kill -0 "$OLD_PID" 2>/dev/null && kill -9 "$OLD_PID" 2>/dev/null
    rm -f "$_PID_FILE"

    # Instance C: no PID file → proceeds normally
    if [ -f "$_PID_FILE" ]; then
        echo "found_pid"
    else
        echo "no_pid_proceeds"
    fi

    wait "$A_PID" 2>/dev/null || true
) > "$_TESTTMP/rapid_result" 2>/dev/null
check "rapid triple-invoke: third instance proceeds cleanly" \
    "no_pid_proceeds" "$(cat "$_TESTTMP/rapid_result")"

rm -rf "$_TESTTMP"

# ── 52. Functional: cleanup on signal ────────────────────────────

section "Functional: cleanup on signal"

_TESTTMP=$(mktemp -d "${TMPDIR:-/tmp}/quoth_test_XXXXXXXXXX")

# Simulate cleanup behavior: SIGTERM kills PLAY_PID and removes files
(
    TMP_FILE="$_TESTTMP/audio.wav"
    PID_FILE="$_TESTTMP/tts.pid"
    _PREV_TMP_FILE="$_TESTTMP/prev_audio.wav"
    _PREV_TMP_DIR="$_TESTTMP/prev_dir"
    TMP_DIR=""
    STATUS_FILE="$_TESTTMP/status"

    touch "$TMP_FILE" "$PID_FILE" "$_PREV_TMP_FILE" "$STATUS_FILE"
    mkdir -p "$_PREV_TMP_DIR"

    # Simulate afplay running in background
    sleep 30 &
    PLAY_PID=$!

    # Write our own PID into the PID file (simulating a different instance's PID)
    echo "999" > "$PID_FILE"

    # Run cleanup (simulating trap — skip pkill -P in test to avoid killing
    # test runner children; the pkill behavior is verified by structural checks)
    set +e
    [ -n "$PLAY_PID" ] && kill "$PLAY_PID" 2>/dev/null
    rm -f "$TMP_FILE" "$_PREV_TMP_FILE"
    [ -n "$TMP_DIR" ] && rm -rf "$TMP_DIR"
    [ -n "$_PREV_TMP_DIR" ] && rm -rf "$_PREV_TMP_DIR"
    # Only remove PID file if it's ours ($$=test runner, PID file says "999")
    [ -f "$PID_FILE" ] && [ "$(cat "$PID_FILE" 2>/dev/null)" = "$$" ] && rm -f "$PID_FILE"

    # Check what was cleaned
    [ ! -f "$TMP_FILE" ] && echo "tmp_ok"
    [ ! -f "$_PREV_TMP_FILE" ] && echo "prev_ok"
    [ ! -d "$_PREV_TMP_DIR" ] && echo "prev_dir_ok"
    kill -0 "$PLAY_PID" 2>/dev/null || echo "play_killed"
    # PID file should NOT be removed (it contains "999", not $$)
    [ -f "$PID_FILE" ] && echo "pid_preserved"

    wait "$PLAY_PID" 2>/dev/null || true
) > "$_TESTTMP/cleanup_result" 2>/dev/null

check "cleanup: removes TMP_FILE" \
    "yes" "$(grep -q 'tmp_ok' "$_TESTTMP/cleanup_result" && echo "yes" || echo "no")"
check "cleanup: preserves PID_FILE owned by other instance" \
    "yes" "$(grep -q 'pid_preserved' "$_TESTTMP/cleanup_result" && echo "yes" || echo "no")"
check "cleanup: removes _PREV_TMP_FILE" \
    "yes" "$(grep -q 'prev_ok' "$_TESTTMP/cleanup_result" && echo "yes" || echo "no")"
check "cleanup: removes _PREV_TMP_DIR" \
    "yes" "$(grep -q 'prev_dir_ok' "$_TESTTMP/cleanup_result" && echo "yes" || echo "no")"
check "cleanup: kills PLAY_PID" \
    "yes" "$(grep -q 'play_killed' "$_TESTTMP/cleanup_result" && echo "yes" || echo "no")"

rm -rf "$_TESTTMP"

# ── 53. Functional: pipeline ordering ─────────────────────────────

section "Functional: pipeline overlap simulation"

_TESTTMP=$(mktemp -d "${TMPDIR:-/tmp}/quoth_test_XXXXXXXXXX")

# Simulate pipeline: generate, play, generate overlapping, wait, play
(
    PLAY_PID=""
    _PREV_TMP_FILE=""
    _TIMELINE=""

    wait_audio() {
        if [ -n "$PLAY_PID" ]; then
            wait "$PLAY_PID" 2>/dev/null || true
            PLAY_PID=""
        fi
    }
    play_audio() {
        sleep 0.05 &
        PLAY_PID=$!
    }
    generate() {
        _TIMELINE="${_TIMELINE}gen$1 "
    }

    # Sentence 1
    generate 1
    wait_audio  # no-op (first)
    _PREV_TMP_FILE="file1"
    play_audio
    _TIMELINE="${_TIMELINE}play1 "

    # Sentence 2 (generated while 1 plays)
    generate 2
    wait_audio  # waits for play1
    _TIMELINE="${_TIMELINE}wait1 "
    _PREV_TMP_FILE="file2"
    play_audio
    _TIMELINE="${_TIMELINE}play2 "

    # Final wait
    wait_audio
    _TIMELINE="${_TIMELINE}wait2"

    echo "$_TIMELINE"
) > "$_TESTTMP/pipeline_result" 2>/dev/null

check "pipeline ordering: gen1 play1 gen2 wait1 play2 wait2" \
    "gen1 play1 gen2 wait1 play2 wait2" \
    "$(cat "$_TESTTMP/pipeline_result" | tr -s ' ' | sed 's/ $//')"

rm -rf "$_TESTTMP"


# ── 55. Daemon robustness ────────────────────────────────────────

section "Daemon robustness"

# Server listen backlog
check "daemon: listen backlog >= 2" \
    "yes" "$(grep -q 'server_socket.listen(2)' "$TTS_SERVER" && echo "yes" || echo "no")"

# Daemon writes PID file after acquiring lock
check "daemon: PID file written after lock" \
    "yes" "$(awk '/fcntl.flock/,/PID_FILE/' "$TTS_SERVER" | grep -q 'PID_FILE' && echo "yes" || echo "no")"

# Daemon removes stale socket before binding
check "daemon: removes stale socket" \
    "yes" "$(awk '/Remove stale socket/,/pass/' "$TTS_SERVER" | grep -q 'os.unlink(SOCKET_PATH)' && echo "yes" || echo "no")"

# Daemon socket has timeout (prevents blocking forever on accept)
check "daemon: server_socket.settimeout" \
    "yes" "$(grep -q 'server_socket.settimeout' "$TTS_SERVER" && echo "yes" || echo "no")"

# Daemon shutdown cleans up socket and PID file
check "daemon: shutdown removes socket and PID" \
    "yes" "$(grep -A 15 'def do_shutdown' "$TTS_SERVER" | grep -q 'os.unlink' && echo "yes" || echo "no")"

# Daemon: signal handlers for clean shutdown
check "daemon: SIGTERM handler" \
    "yes" "$(grep -q 'signal.SIGTERM' "$TTS_SERVER" && echo "yes" || echo "no")"

check "daemon: SIGINT handler" \
    "yes" "$(grep -q 'signal.SIGINT' "$TTS_SERVER" && echo "yes" || echo "no")"

# Daemon: managed mode has parent watchdog
check "daemon: parent_watchdog for managed mode" \
    "yes" "$(grep -q 'def parent_watchdog' "$TTS_SERVER" && echo "yes" || echo "no")"

# Daemon: idle mode has idle watchdog
check "daemon: idle_watchdog for standalone mode" \
    "yes" "$(grep -q 'def idle_watchdog' "$TTS_SERVER" && echo "yes" || echo "no")"

# Daemon: handle_client sends error response on exception
check "daemon: error response sent to client on failure" \
    "yes" "$(grep -q '"status": "error"' "$TTS_SERVER" && echo "yes" || echo "no")"

# ── 56. Simulation: local pipeline with fake TTS ──────────────────

section "Simulation: local pipeline with fake TTS"

_SIMDIR=$(mktemp -d "${TMPDIR:-/tmp}/quoth_sim_XXXXXXXXXX")
_SIM_LOG="$_SIMDIR/play.log"
_SIM_STATUS="$_SIMDIR/status"
_SIM_PIDFILE="$_SIMDIR/tts.pid"

# Create a fake TTS driver script that uses the actual pipeline logic from
# speak.sh but replaces afplay/daemon with stubs that log what they do.
cat > "$_SIMDIR/sim_local.sh" << 'SIMEOF'
#!/bin/bash
# Simulation: runs the local pipeline with fake TTS and fake afplay.
# Receives TEXT via env, logs which sentences are played and in what order.
_SIMDIR="$1"
_SIM_LOG="$_SIMDIR/play.log"
STATUS_FILE="$_SIMDIR/status"
PID_FILE="$_SIMDIR/tts.pid"
TMP_FILE=""
TMP_DIR=""
PLAY_PID=""
_PREV_TMP_FILE=""
_PREV_TMP_DIR=""
_GEN_COUNT=0

echo "$$" > "$PID_FILE"

cleanup() {
    set +e
    pkill -P $$ 2>/dev/null
    [ -n "$PLAY_PID" ] && kill "$PLAY_PID" 2>/dev/null
    rm -f "$TMP_FILE" "$_PREV_TMP_FILE"
    [ -n "$TMP_DIR" ] && rm -rf "$TMP_DIR"
    [ -n "$_PREV_TMP_DIR" ] && rm -rf "$_PREV_TMP_DIR"
    [ -f "$PID_FILE" ] && [ "$(cat "$PID_FILE" 2>/dev/null)" = "$$" ] && rm -f "$PID_FILE"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

split_sentences() {
    python3 -c "
import re, sys
text = sys.stdin.read().rstrip('\n')
parts = re.split(r'(?<=[.!?])\s+', text)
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

# Fake run_local_tts: creates a WAV file (just text content for verification)
run_local_tts() {
    _GEN_COUNT=$((_GEN_COUNT + 1))
    TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/quoth_sim_gen_XXXXXXXXXX")
    TMP_FILE="$TMP_DIR/quoth.wav"
    printf '%s' "$TEXT" > "$TMP_FILE"
    # Simulate generation time (10ms)
    sleep 0.01
    [ -s "$TMP_FILE" ]
}

# Fake play_audio: logs the sentence content, starts a brief background sleep
play_audio() {
    # Verify the file exists and is readable at play time
    if [ ! -s "$TMP_FILE" ]; then
        echo "ERROR:file_missing_at_play:$TMP_FILE" >> "$_SIM_LOG"
        return
    fi
    local content
    content=$(cat "$TMP_FILE")
    echo "PLAY:$content" >> "$_SIM_LOG"
    # Simulate playback (30ms)
    sleep 0.03 &
    PLAY_PID=$!
}

wait_audio() {
    if [ -n "$PLAY_PID" ]; then
        wait "$PLAY_PID" 2>/dev/null || true
        PLAY_PID=""
    fi
}

# ── Run the pipeline (mirrors speak.sh local loop) ──
_SENTENCES=$(split_sentences "$TEXT")

_SAVED_TEXT="$TEXT"
_FIRST=true
while IFS=$'\t' read -r _OFFSET _SENT_LEN _SENTENCE; do
    [ -z "$_SENTENCE" ] && continue
    TEXT="$_SENTENCE"
    run_local_tts
    _ok=$?
    if $_FIRST && [ $_ok -ne 0 ]; then
        echo "ERROR:first_gen_failed" >> "$_SIM_LOG"
        exit 1
    fi
    if [ $_ok -eq 0 ]; then
        wait_audio
        [ -n "$_PREV_TMP_FILE" ] && rm -f "$_PREV_TMP_FILE"
        [ -n "$_PREV_TMP_DIR" ] && rm -rf "$_PREV_TMP_DIR"
        _FIRST=false
        _PREV_TMP_FILE="$TMP_FILE"
        _PREV_TMP_DIR="$TMP_DIR"
        play_audio
    fi
done <<< "$_SENTENCES"
wait_audio
TEXT="$_SAVED_TEXT"

echo "DONE:$_GEN_COUNT" >> "$_SIM_LOG"
SIMEOF
chmod +x "$_SIMDIR/sim_local.sh"

# Test: multi-sentence text plays all sentences in order
_SIM_TEXT="First sentence. Second sentence. Third sentence. Fourth sentence."
TEXT="$_SIM_TEXT" bash "$_SIMDIR/sim_local.sh" "$_SIMDIR" 2>/dev/null

check "sim-local: all 4 sentences played" \
    "4" "$(grep -c '^PLAY:' "$_SIM_LOG" 2>/dev/null || true)"

check "sim-local: sentence 1 played first" \
    "yes" "$(sed -n '1p' "$_SIM_LOG" | grep -q 'PLAY:First sentence\.' && echo "yes" || echo "no")"

check "sim-local: sentence 2 played second" \
    "yes" "$(sed -n '2p' "$_SIM_LOG" | grep -q 'PLAY:Second sentence\.' && echo "yes" || echo "no")"

check "sim-local: sentence 3 played third" \
    "yes" "$(sed -n '3p' "$_SIM_LOG" | grep -q 'PLAY:Third sentence\.' && echo "yes" || echo "no")"

check "sim-local: sentence 4 played fourth" \
    "yes" "$(sed -n '4p' "$_SIM_LOG" | grep -q 'PLAY:Fourth sentence\.' && echo "yes" || echo "no")"

check "sim-local: no file-missing errors" \
    "0" "$(grep -c 'ERROR:file_missing' "$_SIM_LOG" 2>/dev/null || true)"

check "sim-local: generation count matches sentence count" \
    "yes" "$(grep -q 'DONE:4' "$_SIM_LOG" && echo "yes" || echo "no")"

# Test: PID file cleaned up after normal completion
check "sim-local: PID file removed after normal exit" \
    "no" "$([ -f "$_SIM_PIDFILE" ] && echo "yes" || echo "no")"

# Test with the user's real-world text that was failing
rm -f "$_SIM_LOG"
_SIM_TEXT='On this week'\''s episode of The David Frum Show, Atlantic staff writer David Frum opens with his take on President Trump'\''s reaction to a recent Supreme Court defeat on tariffs, arguing that the real issue is not just economics but the president'\''s drive for unchecked power.

Then David is joined by Tim Miller of The Bulwark to unpack Tim'\''s recent trip to Minneapolis and what he saw on the ground amid ongoing ICE enforcement operations in the Twin Cities. They explore why younger Americans find "Resist libs" cringe and how that cynicism has helped fuel Trump'\''s politics. David and Tim also debate whether Never Trump conservatives are losing the core values that once defined them and whether that evolution is necessary in order to actually take on Trump.'

TEXT="$_SIM_TEXT" bash "$_SIMDIR/sim_local.sh" "$_SIMDIR" 2>/dev/null

_PLAY_COUNT=$(grep -c '^PLAY:' "$_SIM_LOG" 2>/dev/null || true)
check "sim-local: real-world text plays all sentences (>=3)" \
    "yes" "$([ "$_PLAY_COUNT" -ge 3 ] && echo "yes" || echo "no")"

check "sim-local: real-world first sentence starts with 'On this'" \
    "yes" "$(head -1 "$_SIM_LOG" | grep -q 'PLAY:On this' && echo "yes" || echo "no")"

check "sim-local: real-world no errors" \
    "0" "$(grep -c 'ERROR:' "$_SIM_LOG" 2>/dev/null || true)"

rm -rf "$_SIMDIR"
# ── Simulation: per-sentence generation and interruption ─────────
#
# The local (Kokoro) pipeline generates one sentence at a time with
# one-sentence lookahead.  Interrupting stops further generation (GPU time),
# and at most played + 1 generations occur.

section "Simulation: per-sentence generation and interruption"

_make_local_sim() {
    local path="$1" play_sleep="$2"
    cat > "$path" << SIMEOF
#!/bin/bash
_SIMDIR="\$1"
_SIM_LOG="\$_SIMDIR/play.log"
_GEN_LOG="\$_SIMDIR/gen.log"
PID_FILE="\$_SIMDIR/tts.pid"
TMP_FILE=""
TMP_DIR=""
PLAY_PID=""
_PREV_TMP_FILE=""
_PREV_TMP_DIR=""

echo "\$\$" > "\$PID_FILE"

cleanup() {
    set +e
    pkill -P \$\$ 2>/dev/null
    [ -n "\$PLAY_PID" ] && kill "\$PLAY_PID" 2>/dev/null
    rm -f "\$TMP_FILE" "\$_PREV_TMP_FILE"
    [ -n "\$TMP_DIR" ] && rm -rf "\$TMP_DIR"
    [ -n "\$_PREV_TMP_DIR" ] && rm -rf "\$_PREV_TMP_DIR"
    [ -f "\$PID_FILE" ] && [ "\$(cat "\$PID_FILE" 2>/dev/null)" = "\$\$" ] && rm -f "\$PID_FILE"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

split_sentences() {
    python3 -c "
import re, sys
text = sys.stdin.read().rstrip('\n')
parts = re.split(r'(?<=[.!?])\s+', text)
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
" <<< "\$1" 2>/dev/null || printf '0\t%d\t%s\n' "\${#1}" "\$1"
}

run_tts() {
    echo "GEN:\$1" >> "\$_GEN_LOG"
    TMP_DIR=\$(mktemp -d "\${TMPDIR:-/tmp}/quoth_sim_gen_XXXXXXXXXX")
    TMP_FILE="\$TMP_DIR/quoth.wav"
    printf '%s' "\$1" > "\$TMP_FILE"
    sleep 0.01
    [ -s "\$TMP_FILE" ]
}

play_audio() {
    if [ ! -s "\$TMP_FILE" ]; then
        echo "ERROR:file_missing" >> "\$_SIM_LOG"
        return
    fi
    echo "PLAY:\$(cat "\$TMP_FILE")" >> "\$_SIM_LOG"
    sleep $play_sleep &
    PLAY_PID=\$!
}

wait_audio() {
    [ -n "\$PLAY_PID" ] && { wait "\$PLAY_PID" 2>/dev/null || true; PLAY_PID=""; }
}

_SENTENCES=\$(split_sentences "\$TEXT")
_SAVED_TEXT="\$TEXT"
_FIRST=true
while IFS=\$'\t' read -r _OFFSET _SENT_LEN _SENTENCE; do
    [ -z "\$_SENTENCE" ] && continue
    TEXT="\$_SENTENCE"
    run_tts "\$_SENTENCE"
    _ok=\$?
    if \$_FIRST && [ \$_ok -ne 0 ]; then exit 1; fi
    if [ \$_ok -eq 0 ]; then
        wait_audio
        [ -n "\$_PREV_TMP_FILE" ] && rm -f "\$_PREV_TMP_FILE"
        [ -n "\$_PREV_TMP_DIR" ] && rm -rf "\$_PREV_TMP_DIR"
        _FIRST=false
        _PREV_TMP_FILE="\$TMP_FILE"
        _PREV_TMP_DIR="\$TMP_DIR"
        play_audio
    fi
done <<< "\$_SENTENCES"
wait_audio
TEXT="\$_SAVED_TEXT"
echo "DONE" >> "\$_SIM_LOG"
SIMEOF
    chmod +x "$path"
}

_run_interrupt_test() {
    local sim_path="$1" simdir="$2" text="$3" wait_for="$4"
    rm -f "$simdir/play.log" "$simdir/gen.log"
    TEXT="$text" bash "$sim_path" "$simdir" 2>/dev/null &
    local sim_pid=$!
    local _i
    for _i in $(seq 1 80); do
        [ "$(grep -c '^PLAY:' "$simdir/play.log" 2>/dev/null)" -ge "$wait_for" ] 2>/dev/null && break
        sleep 0.05
    done
    kill "$sim_pid" 2>/dev/null
    wait "$sim_pid" 2>/dev/null || true
    _GEN_COUNT=$(grep -c '^GEN:' "$simdir/gen.log" 2>/dev/null || echo 0)
    _PLAY_COUNT=$(grep -c '^PLAY:' "$simdir/play.log" 2>/dev/null || echo 0)
}

_SIMDIR=$(mktemp -d "${TMPDIR:-/tmp}/quoth_sim_XXXXXXXXXX")
_make_local_sim "$_SIMDIR/sim_local.sh" "0.1"
_make_local_sim "$_SIMDIR/sim_local_slow.sh" "0.5"

# Full run
rm -f "$_SIMDIR/play.log" "$_SIMDIR/gen.log"
TEXT="One. Two. Three. Four. Five." bash "$_SIMDIR/sim_local.sh" "$_SIMDIR" 2>/dev/null

check "local-billing: 5 generations for 5 sentences" \
    "5" "$(grep -c '^GEN:' "$_SIMDIR/gen.log" 2>/dev/null || echo 0)"

check "local-billing: each generation is one sentence" \
    "GEN:One.|GEN:Two.|GEN:Three.|GEN:Four.|GEN:Five." \
    "$(cat "$_SIMDIR/gen.log" | tr '\n' '|' | sed 's/|$//')"

check "local-billing: all 5 played" \
    "5" "$(grep -c '^PLAY:' "$_SIMDIR/play.log" 2>/dev/null || echo 0)"

# Single sentence
rm -f "$_SIMDIR/play.log" "$_SIMDIR/gen.log"
TEXT="Just one sentence." bash "$_SIMDIR/sim_local.sh" "$_SIMDIR" 2>/dev/null

check "local-billing: single sentence = 1 generation" \
    "1" "$(grep -c '^GEN:' "$_SIMDIR/gen.log" 2>/dev/null || echo 0)"

# Interrupted: kill after 2 plays of 10 sentences → skips remaining
_run_interrupt_test "$_SIMDIR/sim_local_slow.sh" "$_SIMDIR" \
    "S1. S2. S3. S4. S5. S6. S7. S8. S9. S10." 2

check "local-interrupt: skipped generations (< 10)" \
    "yes" "$([ "$_GEN_COUNT" -lt 10 ] && echo "yes" || echo "no")"

check "local-interrupt: generations <= played + 1 (lookahead)" \
    "yes" "$([ "$_GEN_COUNT" -le $((_PLAY_COUNT + 1)) ] && echo "yes" || echo "no")"

# Pipeline overlap: next sentence pre-generated during playback
rm -f "$_SIMDIR/play.log" "$_SIMDIR/gen.log"
TEXT="A. B. C." bash "$_SIMDIR/sim_local_slow.sh" "$_SIMDIR" 2>/dev/null

check "pipeline-overlap: all 3 sentences played" \
    "3" "$(grep -c '^PLAY:' "$_SIMDIR/play.log" 2>/dev/null || echo 0)"

check "pipeline-overlap: completed successfully" \
    "yes" "$(grep -q '^DONE' "$_SIMDIR/play.log" && echo "yes" || echo "no")"

rm -rf "$_SIMDIR"
unset -f _make_local_sim _run_interrupt_test


# ── 57c. Regression: combined trap pattern continues after SIGTERM ──
#
# The OLD broken pattern: `trap cleanup EXIT INT TERM`
# On SIGTERM, bash runs cleanup but does NOT exit — the loop continues.
# The CORRECT pattern: separate traps with explicit `exit`.
# This test proves the bug exists and our fix prevents it.

section "Regression: combined trap bug"

_SIMDIR=$(mktemp -d "${TMPDIR:-/tmp}/quoth_sim_XXXXXXXXXX")

# Script with BROKEN trap pattern (combined)
cat > "$_SIMDIR/broken_trap.sh" << 'SIMEOF'
#!/bin/bash
_LOG="$1"
cleanup() { set +e; echo "CLEANUP" >> "$_LOG"; }
trap cleanup EXIT INT TERM
for i in 1 2 3 4 5; do
    echo "ITER:$i" >> "$_LOG"
    sleep 0.5 &
    wait $! 2>/dev/null || true
done
echo "FINISHED" >> "$_LOG"
SIMEOF
chmod +x "$_SIMDIR/broken_trap.sh"

# Script with CORRECT trap pattern (separate)
cat > "$_SIMDIR/correct_trap.sh" << 'SIMEOF'
#!/bin/bash
_LOG="$1"
cleanup() { set +e; echo "CLEANUP" >> "$_LOG"; }
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
for i in 1 2 3 4 5; do
    echo "ITER:$i" >> "$_LOG"
    sleep 0.5 &
    wait $! 2>/dev/null || true
done
echo "FINISHED" >> "$_LOG"
SIMEOF
chmod +x "$_SIMDIR/correct_trap.sh"

# Run broken script, kill after first iteration
rm -f "$_SIMDIR/broken.log"
bash "$_SIMDIR/broken_trap.sh" "$_SIMDIR/broken.log" &
_PID=$!
for _i in $(seq 1 40); do
    grep -q 'ITER:1' "$_SIMDIR/broken.log" 2>/dev/null && break
    sleep 0.05
done
kill "$_PID" 2>/dev/null
wait "$_PID" 2>/dev/null || true
sleep 0.2

_BROKEN_ITERS=$(grep -c '^ITER:' "$_SIMDIR/broken.log" 2>/dev/null || echo 0)
check "broken trap: script continues after SIGTERM (iterations > 1)" \
    "yes" "$([ "$_BROKEN_ITERS" -gt 1 ] && echo "yes" || echo "no")"

# Run correct script, kill after first iteration
rm -f "$_SIMDIR/correct.log"
bash "$_SIMDIR/correct_trap.sh" "$_SIMDIR/correct.log" &
_PID=$!
for _i in $(seq 1 40); do
    grep -q 'ITER:1' "$_SIMDIR/correct.log" 2>/dev/null && break
    sleep 0.05
done
kill "$_PID" 2>/dev/null
wait "$_PID" 2>/dev/null || true
sleep 0.2

_CORRECT_ITERS=$(grep -c '^ITER:' "$_SIMDIR/correct.log" 2>/dev/null || echo 0)
check "correct trap: script stops on SIGTERM (iterations <= 2)" \
    "yes" "$([ "$_CORRECT_ITERS" -le 2 ] && echo "yes" || echo "no")"

check "correct trap: did not reach FINISHED" \
    "no" "$(grep -q 'FINISHED' "$_SIMDIR/correct.log" 2>/dev/null && echo "yes" || echo "no")"

check "correct trap: cleanup handler ran" \
    "yes" "$(grep -q 'CLEANUP' "$_SIMDIR/correct.log" 2>/dev/null && echo "yes" || echo "no")"

rm -rf "$_SIMDIR"

# ── 57d. Regression: cleanup idempotency ─────────────────────────
#
# cleanup() may run twice on INT/TERM (once in the trap, once via EXIT).
# All operations must be safe to repeat without errors.

section "Regression: cleanup idempotency"

_SIMDIR=$(mktemp -d "${TMPDIR:-/tmp}/quoth_sim_XXXXXXXXXX")

(
    set +e
    TMP_FILE="$_SIMDIR/audio.wav"
    TMP_DIR="$_SIMDIR/tmpdir"
    _PREV_TMP_FILE="$_SIMDIR/prev.wav"
    _PREV_TMP_DIR="$_SIMDIR/prevdir"
    PID_FILE="$_SIMDIR/tts.pid"
    STATUS_FILE="$_SIMDIR/status"
    PLAY_PID=""
    _DAEMON_PID=""

    touch "$TMP_FILE" "$_PREV_TMP_FILE"
    mkdir -p "$TMP_DIR" "$_PREV_TMP_DIR"
    echo "$$" > "$PID_FILE"

    # Define cleanup matching speak.sh
    cleanup() {
        set +e
        [ -n "$_DAEMON_PID" ] && { pkill -P "$_DAEMON_PID" 2>/dev/null; kill "$_DAEMON_PID" 2>/dev/null; }
        [ -n "$PLAY_PID" ] && kill "$PLAY_PID" 2>/dev/null
        rm -f "$TMP_FILE" "$_PREV_TMP_FILE" "${TMP_FILE}.code"
        [ -n "$TMP_DIR" ] && rm -rf "$TMP_DIR"
        [ -n "$_PREV_TMP_DIR" ] && rm -rf "$_PREV_TMP_DIR"
        [ -f "$PID_FILE" ] && [ "$(cat "$PID_FILE" 2>/dev/null)" = "$$" ] && rm -f "$PID_FILE"
    }

    # Call cleanup TWICE — simulating INT/TERM + EXIT
    cleanup
    cleanup

    echo "ok"
) > "$_SIMDIR/result" 2>"$_SIMDIR/stderr"

check "double cleanup: no crash" \
    "ok" "$(cat "$_SIMDIR/result" 2>/dev/null)"

check "double cleanup: no errors on stderr" \
    "0" "$(wc -l < "$_SIMDIR/stderr" 2>/dev/null | tr -d ' ')"

rm -rf "$_SIMDIR"
# ── Regression: STATUS_FILE sentence offsets ──
#
# The respeak position bug: without correct offsets in STATUS_FILE,
# Swift maps progress through current sentence to the full text length.
# Verify that for multi-sentence text, the last STATUS_FILE contains
# the offset of the LAST sentence, not 0 or a full-text value.

section "Regression: STATUS_FILE sentence offsets"

_STUBS=$(mktemp -d)
_TESTTMP=$(mktemp -d)
printf '#!/bin/bash\nexit 0\n' > "$_STUBS/osascript"
printf '#!/bin/bash\nexit 0\n' > "$_STUBS/afplay"
printf '#!/bin/bash\necho "estimated duration: 2.000000 sec"\n' > "$_STUBS/afinfo"
cat > "$_STUBS/python3" << 'PYSTUB'
#!/bin/bash
_oneshot=false; _out=""; _prev=""
for arg in "$@"; do
    [ "$arg" = "--oneshot" ] && _oneshot=true
    [ "$_prev" = "--out" ] && _out="$arg"
    _prev="$arg"
done
if $_oneshot; then
    printf "RIFF" > "${_out:-quoth.wav}"
    exit 0
fi
for arg in "$@"; do
    case "$arg" in *tts_server.py) exit 1;; esac
done
/usr/bin/python3 "$@"
PYSTUB
chmod +x "$_STUBS"/*

# 3 sentences: "Alpha. Beta. Gamma." → offsets 0, 7, 13
echo "Alpha. Beta. Gamma." | \
    env PATH="$_STUBS:$PATH" VENV_PYTHON="$_STUBS/python3" TMPDIR="$_TESTTMP" QUOTH_MUTE_CHECKED=1 QUOTH_NO_QUEUE_PLAYER=1 \
    bash "$SPEAK_SH" >/dev/null 2>&1 || true

_STATUS_OFFSET=$(sed -n '3p' "$_TESTTMP/quoth_status" 2>/dev/null)
_STATUS_LEN=$(sed -n '4p' "$_TESTTMP/quoth_status" 2>/dev/null)

check "STATUS_FILE offset is last sentence (13, not 0)" \
    "13" "$_STATUS_OFFSET"

check "STATUS_FILE length is last sentence (6)" \
    "6" "$_STATUS_LEN"

check "STATUS_FILE offset is not zero (regression guard)" \
    "yes" "$([ "${_STATUS_OFFSET:-0}" -gt 0 ] 2>/dev/null && echo "yes" || echo "no")"

rm -rf "$_STUBS" "$_TESTTMP"


# ── 58. Simulation: toggle kills process and cleans up ────────────

section "Simulation: toggle kills all processes"

# Run the entire toggle simulation in a separate bash process to isolate
# signal handling and job control from the test runner.
_SIMDIR=$(mktemp -d "${TMPDIR:-/tmp}/quoth_sim_XXXXXXXXXX")

bash -c '
set +e
_SIMDIR="$1"
_LOG="$_SIMDIR/play.log"
_PID="$_SIMDIR/tts.pid"

# Create a slow fake TTS script
cat > "$_SIMDIR/sim_slow.sh" << '\''INNER'\''
#!/bin/bash
_SIMDIR="$1"
echo "$$" > "$_SIMDIR/tts.pid"
cleanup() {
    set +e
    pkill -P $$ 2>/dev/null
    echo "CLEANUP" >> "$_SIMDIR/play.log"
    [ -f "$_SIMDIR/tts.pid" ] && [ "$(cat "$_SIMDIR/tts.pid" 2>/dev/null)" = "$$" ] && rm -f "$_SIMDIR/tts.pid"
}
trap cleanup EXIT INT TERM
echo "PLAY" >> "$_SIMDIR/play.log"
sleep 30 &
_BG=$!
sleep 30   # simulate blocking API call
wait "$_BG" 2>/dev/null || true
INNER
chmod +x "$_SIMDIR/sim_slow.sh"

# Start it
bash "$_SIMDIR/sim_slow.sh" "$_SIMDIR" &
_SLOW=$!
disown $_SLOW 2>/dev/null

# Wait for it to be ready
for i in $(seq 1 30); do
    [ -f "$_PID" ] && grep -q PLAY "$_LOG" 2>/dev/null && break
    sleep 0.1
done

# Toggle: kill children then parent
_TARGET=$(cat "$_PID" 2>/dev/null)
[ -n "$_TARGET" ] && {
    pkill -P "$_TARGET" 2>/dev/null
    kill "$_TARGET" 2>/dev/null
    for i in 1 2 3 4 5; do
        kill -0 "$_TARGET" 2>/dev/null || break
        sleep 0.1
    done
    kill -0 "$_TARGET" 2>/dev/null && kill -9 "$_TARGET" 2>/dev/null
}
sleep 0.3

# Report results
kill -0 "$_TARGET" 2>/dev/null && echo "target:alive" || echo "target:dead"
grep -q CLEANUP "$_LOG" 2>/dev/null && echo "cleanup:yes" || echo "cleanup:no"
[ -f "$_PID" ] && echo "pidfile:exists" || echo "pidfile:gone"

wait "$_SLOW" 2>/dev/null
' _ "$_SIMDIR" > "$_SIMDIR/result" 2>/dev/null

check "sim-toggle: target process is dead" \
    "yes" "$(grep -q 'target:dead' "$_SIMDIR/result" && echo "yes" || echo "no")"

check "sim-toggle: cleanup handler ran" \
    "yes" "$(grep -q 'cleanup:yes' "$_SIMDIR/result" && echo "yes" || echo "no")"

check "sim-toggle: PID file was removed by cleanup" \
    "yes" "$(grep -q 'pidfile:gone' "$_SIMDIR/result" && echo "yes" || echo "no")"

rm -rf "$_SIMDIR"

# ── 59. Simulation: rapid re-invocation doesn't overlap ──────────

section "Simulation: no overlapping voices on rapid re-invoke"

_SIMDIR=$(mktemp -d "${TMPDIR:-/tmp}/quoth_sim_XXXXXXXXXX")

bash -c '
set +e
_SIMDIR="$1"
_LOG="$_SIMDIR/play.log"
_PID="$_SIMDIR/tts.pid"

cat > "$_SIMDIR/sim_voice.sh" << '\''INNER'\''
#!/bin/bash
_SIMDIR="$1"
echo "$$" > "$_SIMDIR/tts.pid"
cleanup() {
    set +e
    pkill -P $$ 2>/dev/null
    [ -f "$_SIMDIR/tts.pid" ] && [ "$(cat "$_SIMDIR/tts.pid" 2>/dev/null)" = "$$" ] && rm -f "$_SIMDIR/tts.pid"
}
trap cleanup EXIT INT TERM
echo "START:$$" >> "$_SIMDIR/play.log"
sleep 30 &
wait $! 2>/dev/null || true
echo "END:$$" >> "$_SIMDIR/play.log"
INNER
chmod +x "$_SIMDIR/sim_voice.sh"

# Instance A
bash "$_SIMDIR/sim_voice.sh" "$_SIMDIR" &
A=$!
disown $A 2>/dev/null
for i in $(seq 1 30); do [ -f "$_PID" ] && break; sleep 0.1; done

# Instance B: toggle-kills A
OLD=$(cat "$_PID" 2>/dev/null)
[ -n "$OLD" ] && {
    pkill -P "$OLD" 2>/dev/null
    kill "$OLD" 2>/dev/null
    for i in 1 2 3 4 5; do kill -0 "$OLD" 2>/dev/null || break; sleep 0.1; done
    kill -0 "$OLD" 2>/dev/null && kill -9 "$OLD" 2>/dev/null
    rm -f "$_PID"
}
sleep 0.1

# Instance C
bash "$_SIMDIR/sim_voice.sh" "$_SIMDIR" &
C=$!
disown $C 2>/dev/null
for i in $(seq 1 30); do [ -f "$_PID" ] && break; sleep 0.1; done
sleep 0.1

# Report
kill -0 "$A" 2>/dev/null && echo "a:alive" || echo "a:dead"
kill -0 "$C" 2>/dev/null && echo "c:alive" || echo "c:dead"
STARTS=$(grep -c "^START:" "$_LOG" 2>/dev/null || true)
echo "starts:$STARTS"
PIDVAL=$(cat "$_PID" 2>/dev/null)
[ "$PIDVAL" = "$C" ] && echo "pidowner:c" || echo "pidowner:other"

# Cleanup
kill "$C" 2>/dev/null; wait "$C" 2>/dev/null; wait "$A" 2>/dev/null
' _ "$_SIMDIR" > "$_SIMDIR/result" 2>/dev/null

check "sim-overlap: instance A is dead" \
    "yes" "$(grep -q 'a:dead' "$_SIMDIR/result" && echo "yes" || echo "no")"

check "sim-overlap: instance C is alive" \
    "yes" "$(grep -q 'c:alive' "$_SIMDIR/result" && echo "yes" || echo "no")"

check "sim-overlap: exactly 2 instances started" \
    "yes" "$(grep -q 'starts:2' "$_SIMDIR/result" && echo "yes" || echo "no")"

check "sim-overlap: PID file contains C's PID" \
    "yes" "$(grep -q 'pidowner:c' "$_SIMDIR/result" && echo "yes" || echo "no")"

rm -rf "$_SIMDIR"



# ── 52. Empty text check performance ─────────────────────────────

section "Empty text check (no O(n^2) bash substitution)"

# speak.sh must NOT use ${TEXT//[[:space:]]/} which is O(n^2) in bash 3.2
# for large texts.  Use [[ =~ ]] instead.  (A comment mentioning the pattern is OK.)
check "speak.sh: no \${TEXT//[[:space:]]/} pattern in code" \
    "0" "$(grep -v '^ *#' "$SPEAK_SH" | grep -c 'TEXT//\[' || true)"

# speak.sh uses [[ =~ ]] regex match (builtin, no fork, short-circuits)
check "speak.sh: uses [[ =~ ]] for whitespace check" \
    "yes" "$(grep -q '\[\[ "\$TEXT" =~ \[^' "$SPEAK_SH" && echo "yes" || echo "no")"

# Functional: large text (6KB) with pipe completes in under 5 seconds
_STUBS=$(mktemp -d)
_TESTTMP=$(mktemp -d)
printf '#!/bin/bash\nexit 1\n' > "$_STUBS/security"
printf '#!/bin/bash\nexit 0\n' > "$_STUBS/osascript"
printf '#!/bin/bash\nexit 0\n' > "$_STUBS/afplay"
printf '#!/bin/bash\necho "estimated duration: 2.000000 sec"\n' > "$_STUBS/afinfo"
cat > "$_STUBS/python3" << PYSTUB
#!/bin/bash
# Local TTS runs through tts_server.py --oneshot (patched Kokoro), so fake
# THAT, not `python -m mlx_audio.tts.generate`.
_oneshot=false; _out=""; _prev=""
for arg in "\$@"; do
    [ "\$arg" = "--oneshot" ] && _oneshot=true
    [ "\$_prev" = "--out" ] && _out="\$arg"
    _prev="\$arg"
done
if \$_oneshot; then
        printf "RIFF" > "\${_out:-quoth.wav}"
        exit 0
    fi
# Daemon start (no --oneshot): fail so speak.sh falls back to one-shot.
for arg in "\$@"; do
    case "\$arg" in *tts_server.py) exit 1;; esac
done
exit 1
PYSTUB
chmod +x "$_STUBS"/*

# Generate 6KB of text
_BIGTEXT=""
for _i in $(seq 1 100); do
    _BIGTEXT="${_BIGTEXT}This is sentence number ${_i} in a big text. "
done

_T0=$(date +%s)
printf '%s' "$_BIGTEXT" | env PATH="$_STUBS:$PATH" VENV_PYTHON="$_STUBS/python3" \
    TMPDIR="$_TESTTMP" LOCAL_VOICE=af_heart QUOTH_NO_QUEUE_PLAYER=1 \
    timeout 5 /bin/bash "$SPEAK_SH" >/dev/null 2>&1 || true
_T1=$(date +%s)
_ELAPSED=$(( ${_T1:-0} - ${_T0:-0} ))

check "large text (6KB) piped: completes within 5s (was 25s)" \
    "yes" "$([ "$_ELAPSED" -le 5 ] && echo "yes" || echo "no ($_ELAPSED s)")"

rm -rf "$_STUBS" "$_TESTTMP"
# ── STATUS_FILE fractional epoch ─────────────────────────────────

section "STATUS_FILE fractional epoch"

check "speak.sh: _BASE_EPOCH set with perl Time::HiRes" \
    "yes" "$(grep -q '_BASE_EPOCH=.*perl.*Time::HiRes' "$SPEAK_SH" && echo "yes" || echo "no")"

_STUBS=$(mktemp -d)
_TESTTMP=$(mktemp -d)
printf '#!/bin/bash\nexit 0\n' > "$_STUBS/osascript"
printf '#!/bin/bash\nexit 0\n' > "$_STUBS/afplay"
printf '#!/bin/bash\necho "estimated duration: 5.000000 sec"\n' > "$_STUBS/afinfo"
cat > "$_STUBS/python3" << 'PYSTUB'
#!/bin/bash
_oneshot=false; _out=""; _prev=""
for arg in "$@"; do
    [ "$arg" = "--oneshot" ] && _oneshot=true
    [ "$_prev" = "--out" ] && _out="$arg"
    _prev="$arg"
done
if $_oneshot; then
    printf "RIFF" > "${_out:-quoth.wav}"
    exit 0
fi
for arg in "$@"; do
    case "$arg" in *tts_server.py) exit 1;; esac
done
/usr/bin/python3 "$@"
PYSTUB
chmod +x "$_STUBS"/*

echo "Hello world." | \
    env PATH="$_STUBS:$PATH" VENV_PYTHON="$_STUBS/python3" TMPDIR="$_TESTTMP" QUOTH_MUTE_CHECKED=1 QUOTH_NO_QUEUE_PLAYER=1 \
    bash "$SPEAK_SH" >/dev/null 2>&1 || true

_STATUS_EPOCH=$(head -1 "$_TESTTMP/quoth_status" 2>/dev/null || echo "0")
check "STATUS_FILE epoch has fractional part" \
    "yes" "$(echo "$_STATUS_EPOCH" | grep -q '\.' && echo "yes" || echo "no (got: $_STATUS_EPOCH)")"

rm -rf "$_STUBS" "$_TESTTMP"


# ── 54. Respeak: ratio > 0.95 must check end of text ────────────

section "Respeak: ratio > 0.95 end-of-text check"

# Swift must NOT return full text just because ratio > 0.95 for the current sentence.
# It should only restart from beginning if approxCharPos is near end of full text.
check "Swift: no early return on ratio > 0.95 alone" \
    "no" "$(grep -q 'ratio > 0.95 { return text }' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

# The ratio check should be AFTER computing approxCharPos, checking against text.count
check "Swift: end-of-text check uses approxCharPos" \
    "yes" "$(grep -q 'approxCharPos.*text.count\|resumePos.*text.count' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

# ── 55. gc/cache-clear moved to idle time ────────────────────────

section "Daemon: gc/cache-clear after full text"

TTS_SERVER="$SCRIPT_DIR/tts_server.py"

# generate_audio try block (success path) should NOT have gc.collect or clear_cache
_GEN_TRY=$(awk '/^def generate_audio/{f=1} f{print} f && /^def [a-z_]/ && !/^def generate_audio/{f=0}' "$TTS_SERVER" | \
    awk '/^    try:/{f=1} f{print} f && /^    except/{f=0}')
check "generate_audio: no gc.collect in success path" \
    "0" "$(echo "$_GEN_TRY" | grep -c 'gc.collect' || true)"
check "generate_audio: no clear_cache in success path" \
    "0" "$(echo "$_GEN_TRY" | grep -c 'clear_cache' || true)"

# gc/cache cleanup should happen in handle_client (after response is sent)
_HC_BODY=$(awk '/^def handle_client/{f=1} f{print} f && /^def [a-z_]/ && !/^def handle_client/{f=0}' "$TTS_SERVER")
check "handle_client: gc.collect after response" \
    "yes" "$(echo "$_HC_BODY" | grep -q 'gc.collect' && echo "yes" || echo "no")"
check "handle_client: clear_cache after response" \
    "yes" "$(echo "$_HC_BODY" | grep -q 'clear_cache' && echo "yes" || echo "no")"

# ── 56. Bash JSON encoding (no Python fork per sentence) ──────────

section "Bash JSON encoding (no Python fork per sentence)"

# speak.sh must define a json_encode function (pure bash, no fork)
check "speak.sh: json_encode function defined" \
    "yes" "$(grep -q '^json_encode()' "$SPEAK_SH" && echo "yes" || echo "no")"

# speak.sh has no cloud TTS path left
check "speak.sh: no run_elevenlabs_tts (no cloud JSON path)" \
    "no" "$(grep -q 'run_elevenlabs_tts' "$SPEAK_SH" && echo "yes" || echo "no")"

# json_encode must handle quotes, backslashes, newlines, tabs
# Source the function from speak.sh (it's pure bash, safe to source this snippet)
eval "$(awk '/^json_encode\(\)/,/^}/' "$SPEAK_SH")" 2>/dev/null || true

if type json_encode &>/dev/null; then
    check "json_encode: plain text" \
        '"Hello world"' "$(json_encode "Hello world")"

    check "json_encode: quotes escaped" \
        '"He said \"hi\""' "$(json_encode 'He said "hi"')"

    check "json_encode: backslash escaped" \
        '"path\\to\\file"' "$(json_encode 'path\to\file')"

    check "json_encode: newline escaped" \
        '"line1\nline2"' "$(json_encode $'line1\nline2')"

    check "json_encode: tab escaped" \
        '"col1\tcol2"' "$(json_encode $'col1\tcol2')"

    check "json_encode: carriage return escaped" \
        '"a\rb"' "$(json_encode $'a\rb')"

    # Verify output is valid JSON by round-tripping through python
    _TEST_INPUT=$'She said "hello" and walked away.\nThen she turned back.'
    _JSON_OUT=$(json_encode "$_TEST_INPUT")
    check "json_encode: valid JSON (python round-trip)" \
        "yes" "$(echo "$_JSON_OUT" | python3 -c "import json,sys; json.loads(sys.stdin.read().strip())" 2>/dev/null && echo "yes" || echo "no")"
else
    check "json_encode: plain text" '"Hello world"' "function not found"
    check "json_encode: quotes escaped" '"He said \"hi\""' "function not found"
    check "json_encode: backslash escaped" '"path\\to\\file"' "function not found"
    check "json_encode: newline escaped" '"line1\nline2"' "function not found"
    check "json_encode: tab escaped" '"col1\tcol2"' "function not found"
    check "json_encode: carriage return escaped" '"a\rb"' "function not found"
    check "json_encode: valid JSON (python round-trip)" "yes" "function not found"
fi

# ── 57. Daemon request via Unix socket ────────────────────────────

section "Daemon request via Unix socket"

_TDR_BODY=$(sed -n '/^tts_daemon_request() *{/,/^[a-z_]*() *{/p' "$SPEAK_SH")

# Must use python socket (nc -U on macOS drops responses from Unix sockets)
check "speak.sh: tts_daemon_request uses python socket" \
    "yes" "$(echo "$_TDR_BODY" | grep -q 'socket.AF_UNIX\|SOCK_STREAM' && echo "yes" || echo "no")"

# JSON request built with json_encode (bash, no extra fork)
check "speak.sh: tts_daemon_request uses json_encode for request" \
    "yes" "$(echo "$_TDR_BODY" | grep -q 'json_encode' && echo "yes" || echo "no")"

# Response parsing uses bash string ops
check "speak.sh: tts_daemon_request parses response without jq" \
    "yes" "$(echo "$_TDR_BODY" | grep -q 'audio_file.*%%\|audio_file.*##' && echo "yes" || echo "no")"

# ── 58. WAV duration without afinfo (local mode) ─────────────────

section "WAV duration without afinfo (local mode)"

# play_audio should compute duration from WAV header for local files
# instead of forking afinfo + awk
check "speak.sh: play_audio uses stat for WAV duration" \
    "yes" "$(sed -n '/^play_audio() *{/,/^[a-z_]*() *{/p' "$SPEAK_SH" | grep -q 'wav_duration\|stat -f' && echo "yes" || echo "no")"

# Functional: create a real WAV file and verify duration calculation
_WAV_TMP=$(mktemp "${TMPDIR:-/tmp/}quoth_test_XXXXXXXXXX.wav")
# Create a minimal WAV file: 24kHz, 16-bit, mono, 2.4 seconds = 115200 samples
# Header: 44 bytes + data: 230400 bytes (115200 samples * 2 bytes) = 230444 total
python3 -c "
import struct, sys
sr = 24000; ch = 1; bps = 16; n = 115200
data_size = n * ch * (bps // 8)
with open(sys.argv[1], 'wb') as f:
    f.write(b'RIFF')
    f.write(struct.pack('<I', 36 + data_size))
    f.write(b'WAVEfmt ')
    f.write(struct.pack('<IHHIIHH', 16, 1, ch, sr, sr*ch*(bps//8), ch*(bps//8), bps))
    f.write(b'data')
    f.write(struct.pack('<I', data_size))
    f.write(b'\x00' * data_size)
" "$_WAV_TMP"

# Extract the WAV duration function and test it
eval "$(awk '/^wav_duration\(\)/,/^}/' "$SPEAK_SH")" 2>/dev/null || true
_CALC_DUR=$(type wav_duration &>/dev/null && wav_duration "$_WAV_TMP" 2>/dev/null || echo "fail")
# Should be close to 4.8 (230400 bytes of data / 48000 bytes per second)
# Actually: data_size=230400, bytes_per_sec=24000*1*2=48000, dur=230400/48000=4.800
check "wav_duration: calculates correct duration for 24kHz WAV" \
    "yes" "$(echo "$_CALC_DUR" | awk '{if ($1 >= 4.5 && $1 <= 5.1) print "yes"; else print "no"}')"
rm -f "$_WAV_TMP"

# ── 59. Tighter kill-wait loop ───────────────────────────────────

section "Toggle: tighter kill-wait loop"

# The kill-wait loop should use sleep 0.05 (not 0.1) for faster toggle response
check "speak.sh: kill-wait uses sleep 0.05" \
    "yes" "$(grep -q 'sleep 0.05' "$SPEAK_SH" && echo "yes" || echo "no")"

# Loop should check more times (10 iterations at 0.05s = 500ms budget)
check "speak.sh: kill-wait has 10 iterations" \
    "yes" "$(grep -q 'for _i in 1 2 3 4 5 6 7 8 9 10' "$SPEAK_SH" && echo "yes" || echo "no")"

# ── 60. Zero-fork epoch in play_audio ─────────────────────────────

section "Zero-fork epoch in play_audio (no per-sentence perl)"

# play_audio must NOT fork perl on every call — use cached epoch + $SECONDS
check "speak.sh: no perl fork in play_audio" \
    "0" "$(sed -n '/^play_audio() *{/,/^[a-z_]*() *{/p' "$SPEAK_SH" | grep -c 'perl' || true)"

# _BASE_EPOCH must be computed once before the pipeline loop
check "speak.sh: _BASE_EPOCH set before pipeline" \
    "yes" "$(grep -q '_BASE_EPOCH=' "$SPEAK_SH" && echo "yes" || echo "no")"

# play_audio should use SECONDS-based epoch (no fork)
check "speak.sh: play_audio uses SECONDS-based epoch" \
    "yes" "$(sed -n '/^play_audio() *{/,/^[a-z_]*() *{/p' "$SPEAK_SH" | grep -q 'SECONDS\|_BASE_EPOCH' && echo "yes" || echo "no")"

# ── 61. Zero-fork wav_duration ───────────────────────────────────

section "Zero-fork wav_duration (bash arithmetic, no bc)"

# wav_duration must NOT fork bc — use bash $(( )) arithmetic
check "speak.sh: wav_duration uses bash arithmetic (no bc)" \
    "0" "$(sed -n '/^wav_duration() *{/,/^}/p' "$SPEAK_SH" | grep -c '| *bc' || true)"

# Functional: verify wav_duration still calculates correct duration
eval "$(sed -n '/^wav_duration() *{/,/^}/p' "$SPEAK_SH")" 2>/dev/null || true
_WAV_TMP=$(mktemp "${TMPDIR:-/tmp/}quoth_test_XXXXXXXXXX.wav")
python3 -c "
import struct, sys
sr = 24000; ch = 1; bps = 16; n = 115200  # 4.8 seconds
data_size = n * ch * (bps // 8)
with open(sys.argv[1], 'wb') as f:
    f.write(b'RIFF')
    f.write(struct.pack('<I', 36 + data_size))
    f.write(b'WAVEfmt ')
    f.write(struct.pack('<IHHIIHH', 16, 1, ch, sr, sr*ch*(bps//8), ch*(bps//8), bps))
    f.write(b'data')
    f.write(struct.pack('<I', data_size))
    f.write(b'\x00' * data_size)
" "$_WAV_TMP"
if type wav_duration &>/dev/null; then
    _CALC_DUR=$(wav_duration "$_WAV_TMP" 2>/dev/null || echo "fail")
    # 230400 data bytes / 48000 bytes_per_sec = 4.800 seconds
    check "wav_duration: correct for 24kHz WAV (expect ~4.800)" \
        "yes" "$(echo "$_CALC_DUR" | awk '{if ($1 >= 4.5 && $1 <= 5.1) print "yes"; else print "no"}')"
else
    check "wav_duration: correct for 24kHz WAV (expect ~4.800)" "yes" "function not found"
fi
rm -f "$_WAV_TMP"

# ── 62. Respeak simulation ──────────────────────────────────────

section "Respeak: position-aware resumption (end-to-end simulation)"

# Simulate the full respeak pipeline:
# 1. speak.sh writes STATUS_FILE with per-sentence offset/len
# 2. Swift reads STATUS_FILE + TEXT_FILE, computes remaining text
# 3. Remaining text should start at roughly the correct sentence

_RESP_TMP=$(mktemp -d)
_RESP_TEXT="The morning light filtered through the kitchen window as she poured her first cup of coffee. Outside, the garden was coming alive with the first signs of spring and the birds were singing. She sat down at the table and opened her notebook to write. There were lists to make, plans to finalize, and a letter she had been meaning to write for weeks."

# Write TEXT_FILE
printf '%s' "$_RESP_TEXT" > "$_RESP_TMP/text"

# Simulate STATUS_FILE as if we're 50% through sentence 2
# Sentence 2: "Outside, the garden..." starts at offset 93, length 95
# ratio = 0.5 → approxCharPos = 93 + 95*0.5 ≈ 140
_now_epoch=$(/usr/bin/perl -MTime::HiRes=time -e 'printf "%.3f", time')
_duration="4.000"
# elapsed = 2.0s → ratio = 2.0/4.0 = 0.5
_start_epoch=$(echo "$_now_epoch" | awk '{printf "%.3f", $1 - 2.0}')
printf '%s\n%s\n%s\n%s\n' "$_start_epoch" "$_duration" "93" "95" > "$_RESP_TMP/status"

# Run the Swift calculateRemainingText logic in a bash simulation
_sim_remaining() {
    local text="$1" status_file="$2"
    local lines start_time duration elapsed ratio
    IFS=$'\n' read -d '' -ra lines < "$status_file" || true
    start_time="${lines[0]}"
    duration="${lines[1]}"
    local char_offset="${lines[2]}"
    local sent_len="${lines[3]}"

    elapsed=$(echo "$(/usr/bin/perl -MTime::HiRes=time -e 'printf "%.3f", time') $start_time" | awk '{printf "%.3f", $1 - $2}')
    ratio=$(echo "$elapsed $duration" | awk '{r=$1/$2; if(r<0)r=0; if(r>1)r=1; printf "%.3f", r}')

    local text_len=${#text}
    [ "$text_len" -lt 100 ] && { echo "$text"; return; }

    local approx_pos
    if [ -n "$char_offset" ] && [ -n "$sent_len" ] && [ "$sent_len" -gt 0 ]; then
        approx_pos=$(echo "$char_offset $sent_len $ratio" | awk '{printf "%d", $1 + $2 * $3}')
    else
        approx_pos=$(echo "$text_len $ratio" | awk '{printf "%d", $1 * $2}')
    fi

    [ "$approx_pos" -ge $((text_len - 50)) ] && { echo "$text"; return; }

    # Find nearest sentence boundary at or after approx_pos
    local search_start=$((approx_pos > 20 ? approx_pos - 20 : 0))
    local tail="${text:$search_start}"
    local i best_pos=""
    for (( i=0; i<${#tail}; i++ )); do
        local abs_pos=$((search_start + i))
        [ "$abs_pos" -lt "$approx_pos" ] && continue
        local prev_char="${tail:$((i-1)):1}"
        local cur_char="${tail:$i:1}"
        if [ "$i" -gt 0 ] && [[ "$prev_char" == [.!?] ]] && [[ "$cur_char" == [[:space:]] ]]; then
            best_pos=$abs_pos
            break
        fi
        [ $((abs_pos - approx_pos)) -gt 200 ] && { best_pos=$approx_pos; break; }
    done
    [ -z "$best_pos" ] && best_pos=$approx_pos
    echo "${text:$best_pos}"
}

_REMAINING=$(_sim_remaining "$_RESP_TEXT" "$_RESP_TMP/status")

# The remaining text should NOT be the full text (that would mean restart)
check "respeak: remaining text is not full text (no restart)" \
    "yes" "$([ "$_REMAINING" != "$_RESP_TEXT" ] && echo "yes" || echo "no")"

# The remaining text should contain sentence 3+ ("She sat down" or "There were")
check "respeak: remaining text contains later sentences" \
    "yes" "$(echo "$_REMAINING" | grep -q 'She sat down\|There were' && echo "yes" || echo "no")"

# The remaining text should NOT start with sentence 1
check "respeak: remaining text does not contain first sentence" \
    "no" "$(echo "$_REMAINING" | grep -q 'morning light' && echo "yes" || echo "no")"

# Simulate near end of last sentence: offset=249, len=98, 90% through
_start_epoch2=$(echo "$_now_epoch" | awk '{printf "%.3f", $1 - 3.6}')
printf '%s\n%s\n%s\n%s\n' "$_start_epoch2" "$_duration" "249" "98" > "$_RESP_TMP/status"
_REMAINING2=$(_sim_remaining "$_RESP_TEXT" "$_RESP_TMP/status")

# Near end of last sentence should return full text (restart from beginning)
check "respeak: near end of text restarts from beginning" \
    "yes" "$([ "$_REMAINING2" = "$_RESP_TEXT" ] && echo "yes" || echo "no")"

# Simulate with 2-line STATUS_FILE (fallback, no offset/len)
printf '%s\n%s\n' "$_start_epoch" "$_duration" > "$_RESP_TMP/status"
_REMAINING3=$(_sim_remaining "$_RESP_TEXT" "$_RESP_TMP/status")

# Fallback should still work (uses text.count * ratio)
check "respeak: 2-line STATUS_FILE fallback works" \
    "yes" "$([ -n "$_REMAINING3" ] && echo "yes" || echo "no")"

rm -rf "$_RESP_TMP"

# ── 63. Fast mute check (CoreAudio CLI tool) ─────────────────────

section "Fast mute check (CoreAudio CLI tool)"

_AUDIO_SWIFT="$SCRIPT_DIR/quoth-audio.swift"

check "quoth-audio.swift exists" \
    "yes" "$([ -f "$_AUDIO_SWIFT" ] && echo "yes" || echo "no")"

check "quoth-audio.swift imports CoreAudio" \
    "yes" "$(grep -q 'import CoreAudio' "$_AUDIO_SWIFT" 2>/dev/null && echo "yes" || echo "no")"

check "quoth-audio.swift uses kAudioDevicePropertyMute" \
    "yes" "$(grep -q 'kAudioDevicePropertyMute' "$_AUDIO_SWIFT" 2>/dev/null && echo "yes" || echo "no")"

check "quoth-audio.swift handles is-muted subcommand" \
    "yes" "$(grep -q 'is-muted' "$_AUDIO_SWIFT" 2>/dev/null && echo "yes" || echo "no")"

check "quoth-audio.swift handles unmute subcommand" \
    "yes" "$(grep -q '"unmute"' "$_AUDIO_SWIFT" 2>/dev/null && echo "yes" || echo "no")"

check "speak.sh: mute check uses quoth-audio" \
    "yes" "$(grep -q 'quoth-audio' "$SPEAK_SH" && grep -q '_AUDIO_TOOL.*is-muted' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: unmute uses quoth-audio" \
    "yes" "$(grep -q 'quoth-audio' "$SPEAK_SH" && grep -q '_AUDIO_TOOL.*unmute' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: osascript mute fallback for missing binary" \
    "yes" "$(grep -q 'output muted of (get volume settings)' "$SPEAK_SH" && echo "yes" || echo "no")"

check "install.command: compiles quoth-audio.swift" \
    "yes" "$(grep -q 'quoth-audio.swift' "$SCRIPT_DIR/install.command" && echo "yes" || echo "no")"

# In-process mute check in Quoth.swift (no fork when launched from app)
check "Quoth.swift: imports CoreAudio" \
    "yes" "$(grep -q 'import CoreAudio' "$SCRIPT_DIR/Quoth.swift" && echo "yes" || echo "no")"

check "Quoth.swift: has isOutputMuted function" \
    "yes" "$(grep -q 'func isOutputMuted' "$SCRIPT_DIR/Quoth.swift" && echo "yes" || echo "no")"

check "Quoth.swift: has unmuteOutput function" \
    "yes" "$(grep -q 'func unmuteOutput' "$SCRIPT_DIR/Quoth.swift" && echo "yes" || echo "no")"

check "Quoth.swift: checks mute in runSpeak" \
    "yes" "$(grep -q 'isOutputMuted' "$SCRIPT_DIR/Quoth.swift" && echo "yes" || echo "no")"

check "Quoth.swift: passes QUOTH_MUTE_CHECKED to speak.sh" \
    "yes" "$(grep -q 'QUOTH_MUTE_CHECKED' "$SCRIPT_DIR/Quoth.swift" && echo "yes" || echo "no")"

check "speak.sh: skips mute check when QUOTH_MUTE_CHECKED=1" \
    "yes" "$(grep -q 'QUOTH_MUTE_CHECKED' "$SPEAK_SH" && echo "yes" || echo "no")"

# Cmd+V paste support: dialogs with text fields must use .regular activation policy
check "Quoth.swift: EditableTextField enables cmd-V in dialogs" "yes" \
    "$(grep -q 'final class EditableTextField' "$SCRIPT_DIR/Quoth.swift" && grep -q 'NSText.paste' "$SCRIPT_DIR/Quoth.swift" && echo yes || echo no)"
check "speak.sh: forces UTF-8 LC_CTYPE for non-ASCII pbpaste" "yes" \
    "$(grep -q 'LC_CTYPE=\"\${LC_CTYPE:-UTF-8}\"' "$SPEAK_SH" && echo yes || echo no)"
check "Quoth.swift: dialogs restore accessory policy via defer" "yes" \
    "$(grep -q 'defer { NSApp.setActivationPolicy(.accessory) }' "$SCRIPT_DIR/Quoth.swift" && echo yes || echo no)"
check "Quoth.swift: no API key validation dialog" \
    "no" "$(grep -q 'validateAPIKey\|showAPIKeyDialog\|v1/user/subscription' "$SCRIPT_DIR/Quoth.swift" && echo yes || echo no)"
check "install.command: no validate_api_key / prompt_api_key" \
    "no" "$(grep -q 'validate_api_key\|prompt_api_key\|v1/user/subscription' "$SCRIPT_DIR/install.command" && echo yes || echo no)"

# ── Audio queue player ────────────────────────────────────────────

section "Audio queue player (quoth-audio play-queue)"

# Shell-portable timeout: run command in background, kill after N seconds.
# Usage: _run_with_timeout SECONDS command [args...]
# Sets _TIMEOUT_OUT (stdout) and _TIMEOUT_EXIT.
_run_with_timeout() {
    local _secs="$1"; shift
    local _tout_file
    _tout_file=$(mktemp "${TMPDIR:-/tmp}/quoth_tout_XXXXXXXXXX")
    "$@" > "$_tout_file" 2>/dev/null &
    local _bg=$!
    ( sleep "$_secs"; kill "$_bg" 2>/dev/null ) &
    local _wdog=$!
    _TIMEOUT_EXIT=0
    wait "$_bg" 2>/dev/null || _TIMEOUT_EXIT=$?
    kill "$_wdog" 2>/dev/null; wait "$_wdog" 2>/dev/null || true
    _TIMEOUT_OUT=$(cat "$_tout_file" 2>/dev/null)
    rm -f "$_tout_file"
}

# Generate a tiny test WAV (~50ms, 24kHz mono 16-bit) for fast tests.
_TEST_WAV="${TMPDIR:-/tmp}/quoth_test_$$.wav"
python3 -c "
import wave, struct, math
with wave.open('$_TEST_WAV', 'w') as f:
    f.setnchannels(1); f.setsampwidth(2); f.setframerate(24000)
    n = 1200  # 50ms at 24kHz
    f.writeframes(b''.join(struct.pack('<h', int(16000 * math.sin(2*math.pi*440*i/24000))) for i in range(n)))
" 2>/dev/null

# Compile quoth-audio (reuse for queue player tests)
_QP_BIN="${TMPDIR:-/tmp}/quoth_audio_test_$$"
_QP_COMPILED=false
if ! $FAST; then
    if xcrun swiftc "$SCRIPT_DIR/quoth-audio.swift" -o "$_QP_BIN" -O 2>/dev/null; then
        _QP_COMPILED=true
        check "quoth-audio compiles with play-queue support" "true" "$_QP_COMPILED"
    else
        check "quoth-audio compiles with play-queue support" "true" "false"
    fi
else
    # Fast mode: use pre-compiled binary if available
    if [ -x "$HOME/.local/bin/quoth-audio" ]; then
        _QP_BIN="$HOME/.local/bin/quoth-audio"
        _QP_COMPILED=true
    fi
fi

if $_QP_COMPILED; then
    # Existing commands still work
    _mute_exit=0
    "$_QP_BIN" is-muted >/dev/null 2>&1 || _mute_exit=$?
    check "quoth-audio: is-muted exits 0 or 1" \
        "yes" "$([ $_mute_exit -eq 0 ] || [ $_mute_exit -eq 1 ] && echo "yes" || echo "no")"

    check "quoth-audio: unknown command exits 2" \
        "2" "$("$_QP_BIN" bogus 2>/dev/null; echo $?)"

    # play-queue: single file → outputs duration then DONE
    _QP_STATUS="${TMPDIR:-/tmp}/quoth_qpstatus_$$"
    _run_with_timeout 5 bash -c \
        "printf '%s\t%s\t%s\t%s\t%s\n' \"$_TEST_WAV\" '1700000000.000' '0' '100' \"$_QP_STATUS\" | \"$_QP_BIN\" play-queue"
    _QP_LINE1=$(echo "$_TIMEOUT_OUT" | head -1)
    _QP_LINE2=$(echo "$_TIMEOUT_OUT" | sed -n '2p')

    check "play-queue: outputs duration as first line" \
        "yes" "$(echo "$_QP_LINE1" | grep -qE '^[0-9]+\.[0-9]+$' && echo "yes" || echo "no")"

    check "play-queue: outputs DONE as second line" \
        "DONE" "$_QP_LINE2"

    # play-queue: STATUS_FILE is written with correct format (4 lines)
    if [ -f "$_QP_STATUS" ]; then
        _QP_SLINES=$(wc -l < "$_QP_STATUS" | tr -d ' ')
        check "play-queue: STATUS_FILE has 4 non-empty lines" \
            "yes" "$([ "$_QP_SLINES" -ge 4 ] && echo "yes" || echo "no")"

        _QP_S1=$(sed -n '1p' "$_QP_STATUS")
        _QP_S2=$(sed -n '2p' "$_QP_STATUS")
        _QP_S3=$(sed -n '3p' "$_QP_STATUS")
        _QP_S4=$(sed -n '4p' "$_QP_STATUS")

        check "play-queue: STATUS_FILE line 1 is epoch" \
            "yes" "$(echo "$_QP_S1" | grep -qE '^[0-9]+\.[0-9]+$' && echo "yes" || echo "no")"
        check "play-queue: STATUS_FILE line 2 is duration" \
            "yes" "$(echo "$_QP_S2" | grep -qE '^[0-9]+\.[0-9]+$' && echo "yes" || echo "no")"
        check "play-queue: STATUS_FILE line 3 is offset" \
            "0" "$_QP_S3"
        check "play-queue: STATUS_FILE line 4 is sent_len" \
            "100" "$_QP_S4"
    else
        check "play-queue: STATUS_FILE exists" "yes" "no"
    fi
    rm -f "$_QP_STATUS"

    # play-queue: multiple files → 2 durations + 2 DONEs
    _QP_STATUS2="${TMPDIR:-/tmp}/quoth_qpstatus2_$$"
    _run_with_timeout 5 bash -c \
        "printf '%s\t%s\t%s\t%s\t%s\n%s\t%s\t%s\t%s\t%s\n' \"$_TEST_WAV\" '1700000000.000' '0' '50' \"$_QP_STATUS2\" \"$_TEST_WAV\" '1700000001.000' '50' '60' \"$_QP_STATUS2\" | \"$_QP_BIN\" play-queue"
    _QP_NDUR=$(echo "$_TIMEOUT_OUT" | grep -cE '^[0-9]+\.[0-9]+$' || true)
    _QP_NDONE=$(echo "$_TIMEOUT_OUT" | grep -c '^DONE$' || true)

    check "play-queue: 2 files → 2 duration lines" \
        "2" "$_QP_NDUR"
    check "play-queue: 2 files → 2 DONE lines" \
        "2" "$_QP_NDONE"
    rm -f "$_QP_STATUS2"

    # play-queue: exits cleanly on stdin close
    _run_with_timeout 3 bash -c "echo '' | \"$_QP_BIN\" play-queue"
    check "play-queue: exits on stdin close" \
        "yes" "$([ $_TIMEOUT_EXIT -eq 0 ] && echo "yes" || echo "no")"
fi

rm -f "$_TEST_WAV"
[ "$_QP_BIN" != "$HOME/.local/bin/quoth-audio" ] && rm -f "$_QP_BIN"

# ── Sentence pause config ────────────────────────────────────────

section "Sentence pause config"

# speak.sh: SENTENCE_PAUSE variable with env > config > default priority
check "speak.sh: SENTENCE_PAUSE default is 400" \
    "yes" "$(grep -q 'SENTENCE_PAUSE:-400' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: SENTENCE_PAUSE validated as numeric" \
    "yes" "$(grep -q '_validate_num SENTENCE_PAUSE' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: _PAUSE_MS computed with perl" \
    "yes" "$(grep -q '_PAUSE_MS=.*perl.*SENTENCE_PAUSE' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: play_audio passes pause to queue player (6 fields)" \
    "yes" "$(grep -q 'STATUS_FILE.*{3:-0}.*>&7' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: first sentence gets zero pause" \
    "yes" "$(grep -q '_FIRST.*_THIS_PAUSE=0' "$SPEAK_SH" && echo "yes" || echo "no")"

# Quoth.swift: sentencePause config field
check "Quoth.swift: sentencePause config field" \
    "yes" "$(grep -q 'var sentencePause.*Int.*= 400' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

check "Quoth.swift: SENTENCE_PAUSE in config load" \
    "yes" "$(grep -q 'case "SENTENCE_PAUSE"' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

check "Quoth.swift: SENTENCE_PAUSE in config save" \
    "yes" "$(grep -q 'SENTENCE_PAUSE=.*sentencePause' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

check "Quoth.swift: editSentencePause handler" \
    "yes" "$(grep -q 'func editSentencePause' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

check "Quoth.swift: Sentence Pause menu item shows current value" \
    "yes" "$(grep -q 'Sentence Pause.*sentencePause' "$SETTINGS_SWIFT" && echo "yes" || echo "no")"

check "Quoth.swift: Sentence Pause uses text input dialog" \
    "yes" "$(awk '/func editSentencePause/,/^    \}/' "$SETTINGS_SWIFT" | grep -q 'NSTextField' && echo "yes" || echo "no")"

# quoth-audio.swift: pause_ms field in protocol
check "quoth-audio.swift: maxSplits is 5 (6 fields)" \
    "yes" "$(grep -q 'maxSplits: 5' "$SCRIPT_DIR/quoth-audio.swift" && echo "yes" || echo "no")"

check "quoth-audio.swift: pauseMs in PlayItem" \
    "yes" "$(grep -q 'pauseMs.*Int' "$SCRIPT_DIR/quoth-audio.swift" && echo "yes" || echo "no")"

check "quoth-audio.swift: asyncAfter for pause delay" \
    "yes" "$(grep -q 'asyncAfter.*delay' "$SCRIPT_DIR/quoth-audio.swift" && echo "yes" || echo "no")"

check "quoth-audio.swift: STATUS_FILE written after pause (inside startPlaying)" \
    "yes" "$(grep -q 'let startPlaying' "$SCRIPT_DIR/quoth-audio.swift" && echo "yes" || echo "no")"

# ── Release notes consistency ────────────────────────────────────

section "Release notes consistency"

# Verify CHANGELOG.md matches GitHub release notes (minus the footer).
# This ensures the CHANGELOG stays the single source of truth.
_CHANGELOG="$SCRIPT_DIR/CHANGELOG.md"

check "CHANGELOG.md exists" \
    "yes" "$([ -f "$_CHANGELOG" ] && echo "yes" || echo "no")"

check "CHANGELOG.md has v1.1.0 section" \
    "yes" "$(grep -q '^## v1.1.0' "$_CHANGELOG" && echo "yes" || echo "no")"

check "release.sh exists" \
    "yes" "$([ -f "$SCRIPT_DIR/release.sh" ] && echo "yes" || echo "no")"

check "release.sh extracts notes from CHANGELOG.md" \
    "yes" "$(grep -q 'CHANGELOG' "$SCRIPT_DIR/release.sh" && echo "yes" || echo "no")"

# If gh is available and the release exists, verify content matches
if command -v gh &>/dev/null && gh release view v1.1.0 &>/dev/null 2>&1; then
    # Extract CHANGELOG body for v1.1.0 (between ## v1.1.0 and next ## v heading)
    # Trim leading/trailing blank lines with awk
    _CL_BODY=$(awk '/^## v1.1.0/{found=1;next} found&&/^## v/{exit} found{print}' "$_CHANGELOG" \
        | awk 'NF{p=1} p{lines[++n]=$0} END{while(n>0&&lines[n]=="")n--;for(i=1;i<=n;i++)print lines[i]}')
    # Extract GitHub release body, strip the footer (everything from last --- onward)
    _GH_BODY=$(gh release view v1.1.0 --json body --jq '.body' \
        | awk '/^---$/{skip=1} skip==0{print}' \
        | awk 'NF{p=1} p{lines[++n]=$0} END{while(n>0&&lines[n]=="")n--;for(i=1;i<=n;i++)print lines[i]}')

    check "CHANGELOG v1.1.0 matches GitHub release (minus footer)" \
        "yes" "$([ "$_CL_BODY" = "$_GH_BODY" ] && echo "yes" || echo "no")"
fi

# ── Text normalization (PDF cleanup) ─────────────────────────────

section "Text normalization (PDF cleanup)"

# Source normalize_text from speak.sh; use venv python for ftfy support
# VENV_PYTHON set at top of script (dev venv)
eval "$(awk '/^normalize_text\(\)/,/^}/' "$SPEAK_SH")" 2>/dev/null || true

if type normalize_text &>/dev/null; then
    # Hyphenation
    check "normalize: rejoin hyphenated word split" \
        "information" "$(normalize_text $'infor-\nmation')"

    check "normalize: hyphenation mid-sentence" \
        "end-of-line hyphenation works" "$(normalize_text $'end-of-line hy-\nphenation works')"

    check "normalize: compound hyphen year-to-year" \
        "year-to-year growth" "$(normalize_text $'year-to-\nyear growth')"

    check "normalize: compound hyphen self-consistent" \
        "self-consistent model" "$(normalize_text $'self-\nconsistent model')"

    check "normalize: compound hyphen state-of-the-art" \
        "state-of-the-art design" "$(normalize_text $'state-of-the-\nart design')"

    check "normalize: non-linear preserved" \
        "non-linear model" "$(normalize_text $'non-\nlinear model')"

    check "normalize: co-authored joins without pyphen" \
        "coauthored paper" "$(normalize_text $'co-\nauthored paper')"

    check "normalize: forests joins (inflected form)" \
        "forests" "$(normalize_text $'for-\nests')"

    # Line break rejoining
    check "normalize: rejoin mid-sentence line break" \
        "The quick brown fox jumped." "$(normalize_text $'The quick brown\nfox jumped.')"

    check "normalize: preserve break after period" \
        $'First sentence.\nSecond sentence.' "$(normalize_text $'First sentence.\nSecond sentence.')"

    check "normalize: preserve paragraph breaks (double newline)" \
        $'Paragraph one.\n\nParagraph two.' "$(normalize_text $'Paragraph one.\n\nParagraph two.')"

    check "normalize: preserve break after question mark" \
        $'He asked a question?\nThen left.' "$(normalize_text $'He asked a question?\nThen left.')"

    check "normalize: preserve break after exclamation" \
        $'Stop!\nDon'"'"'t move.' "$(normalize_text $'Stop!\nDon\'t move.')"

    check "normalize: preserve break after colon" \
        $'Note:\nThis is important.' "$(normalize_text $'Note:\nThis is important.')"

    # Roman numerals
    check "normalize: Section I -> Section 1" \
        "Section 1" "$(normalize_text "Section I")"

    check "normalize: Chapter IV -> Chapter 4" \
        "Chapter 4" "$(normalize_text "Chapter IV")"

    check "normalize: Part III of -> Part 3 of" \
        "Part 3 of" "$(normalize_text "Part III of")"

    check "normalize: standalone I unchanged (no label)" \
        "I went home" "$(normalize_text "I went home")"

    check "normalize: Section XIV -> Section 14" \
        "Section 14" "$(normalize_text "Section XIV")"

    check "normalize: Figure VII -> Figure 7" \
        "Figure 7" "$(normalize_text "Figure VII")"

    # Whitespace normalization
    check "normalize: collapse multiple spaces" \
        "Hello world." "$(normalize_text "Hello    world.")"

    check "normalize: strip zero-width spaces (U+200B)" \
        "Helloworld" "$(normalize_text $'Hello\xe2\x80\x8bworld')"

    check "normalize: non-breaking space to regular space" \
        "Hello world" "$(normalize_text $'Hello\xc2\xa0world')"

    check "normalize: strip trailing whitespace on lines" \
        $'Hello.\nWorld.' "$(normalize_text $'Hello.   \nWorld.')"

    # Punctuation collapse
    check "normalize: collapse ellipsis (many dots)" \
        "Wait... what" "$(normalize_text "Wait...... what")"

    check "normalize: three-dot ellipsis preserved" \
        "Wait... what" "$(normalize_text "Wait... what")"

    check "normalize: collapse repeated question marks" \
        "Really?" "$(normalize_text "Really???")"

    check "normalize: collapse repeated exclamation" \
        "Wow!" "$(normalize_text "Wow!!!")"

    check "normalize: em dash from triple hyphen" \
        "word -- word" "$(normalize_text "word --- word")"

    check "normalize: em dash from double hyphen" \
        "word -- word" "$(normalize_text "word -- word")"

    # Superscript exponents (footnote markers now read as exponents)
    check "normalize: superscript after word" \
        "the study to the 1 found" "$(normalize_text $'the study\xc2\xb9 found')"

    check "normalize: strip bracketed reference numbers" \
        "the study found" "$(normalize_text "the study [1] found")"

    check "normalize: strip bracketed multi-ref" \
        "as shown previously" "$(normalize_text "as shown [2,3] previously")"

    # Scientific citation references (PDF copy flattens superscripts to plain digits)
    check "normalize: bare citation range with en-dash" \
        "meteorite impacts." "$(normalize_text "meteorite impacts1–8.")"

    check "normalize: bare citation range with hyphen" \
        "meteorite impacts." "$(normalize_text "meteorite impacts1-8.")"

    check "normalize: bare single citation" \
        "was shown previously1" "$(normalize_text "was shown previously1")"

    check "normalize: PDF superscript citation with space" \
        "according to current estimates." "$(normalize_text "according to current estimates 2 .")"

    check "normalize: PDF superscript citation preserves 25,000" \
        "can exceed 25,000, according to current estimates." \
        "$(normalize_text "can exceed 25,000, according to current estimates 2 .")"

    check "normalize: PDF superscript multi-citation with space" \
        "observed rates." "$(normalize_text "observed rates 1,3,5 .")"

    check "normalize: no false positive on chapter 3" \
        "chapter 3." "$(normalize_text "chapter 3.")"

    check "normalize: mid-sentence citation stripped (study 4 that)" \
        "the study that examined" "$(normalize_text "the study 4 that examined")"

    check "normalize: mid-sentence citation stripped (results 8 showed)" \
        "the results showed improvement" "$(normalize_text "the results 8 showed improvement")"

    check "normalize: keep real number (about 5 meters)" \
        "about 5 meters" "$(normalize_text "about 5 meters")"

    check "normalize: keep real number (type 2 diabetes)" \
        "type 2 diabetes" "$(normalize_text "type 2 diabetes")"

    check "normalize: keep labeled number (Chapter 3 is)" \
        "Chapter 3 is about" "$(normalize_text "Chapter 3 is about")"

    check "normalize: keep range number (between 2 and 4)" \
        "between 2 and 4 is normal" "$(normalize_text "between 2 and 4 is normal")"

    check "normalize: bare citation comma list" \
        "the results were" "$(normalize_text "the results1,2,3 were")"

    check "normalize: bare citation comma+range" \
        "the results were" "$(normalize_text "the results1,3-5 were")"

    # Glued superscript citations (PDF artifact: digits stuck to word end)
    check "normalize: glued citation forests11." \
        "forests." "$(normalize_text 'forests11.')"
    check "normalize: glued citation preserved sqlite3" \
        "sqlite3" "$(normalize_text 'sqlite3')"
    check "normalize: glued citation preserved omega3" \
        "omega3 fatty" "$(normalize_text 'omega3 fatty')"

    # Post-period glued citations (PDF artifact: digits after sentence-ending period)
    check "normalize: post-period citation automation.1,2 The" \
        "automation. The next" "$(normalize_text 'automation.1,2 The next')"
    check "normalize: post-period citation forests.11 This" \
        "forests. This is" "$(normalize_text 'forests.11 This is')"
    check "normalize: post-period safe lowercase (data.5 meters)" \
        "data.5 meters" "$(normalize_text 'data.5 meters')"
    check "normalize: post-period safe abbreviation (Sect.7 The)" \
        "Section7 The results" "$(normalize_text 'Sect.7 The results')"
    check "normalize: for-ests11. end-to-end" \
        "forests." "$(normalize_text $'for-\nests11.')"

    check "normalize: bracketed range with en-dash" \
        "the results were" "$(normalize_text "the results [1–8] were")"

    check "normalize: bracketed range with hyphen" \
        "the results were" "$(normalize_text "the results [1-8] were")"

    check "normalize: parenthetical author-year" \
        "the results were significant." "$(normalize_text "the results (Smith et al., 2020) were significant.")"

    check "normalize: parenthetical multi author-year" \
        "as shown before." "$(normalize_text "as shown (Smith 2020; Jones 2021) before.")"

    check "normalize: bare citation does not eat real numbers" \
        "measured 42 samples" "$(normalize_text "measured 42 samples")"

    check "normalize: year in text not stripped" \
        "In 2020 we found" "$(normalize_text "In 2020 we found")"

    check "normalize: real-world scientific sentence" \
        "Known as the 'ultimate semiconductor', cubic diamond has gained substantial interest both scientifically and industrially. Its polymorph, hexagonal diamond, is even more intriguing because of its fascinating properties associated with the meteorite impacts." \
        "$(normalize_text "Known as the 'ultimate semiconductor', cubic diamond has gained substantial interest both scientifically and industrially. Its polymorph, hexagonal diamond, is even more intriguing because of its fascinating properties associated with the meteorite impacts1–8.")"

    # Scientific symbols and units
    check "normalize: angstrom symbol" \
        "2.5 angstroms" "$(normalize_text $'2.5 \xc3\x85')"

    check "normalize: angstrom in context" \
        "bond length of 1.54 angstroms was" "$(normalize_text $'bond length of 1.54 \xc3\x85 was')"

    check "normalize: degree celsius" \
        "heated to 500 degrees Celsius" "$(normalize_text $'heated to 500 \xc2\xb0C')"

    check "normalize: degree fahrenheit" \
        "at 72 degrees Fahrenheit" "$(normalize_text $'at 72 \xc2\xb0F')"

    check "normalize: bare degree symbol" \
        "rotated 90 degrees" "$(normalize_text $'rotated 90\xc2\xb0')"

    check "normalize: plus-minus" \
        "3.5 plus or minus 0.2" "$(normalize_text $'3.5 \xc2\xb1 0.2')"

    check "normalize: multiplication sign" \
        "2 times 10" "$(normalize_text $'2 \xc3\x97 10')"

    check "normalize: approximately equal" \
        "approximately 3.14" "$(normalize_text $'\xe2\x89\x88 3.14')"

    check "normalize: less than or equal" \
        "x less than or equal to 5" "$(normalize_text $'x \xe2\x89\xa4 5')"

    check "normalize: greater than or equal" \
        "x greater than or equal to 5" "$(normalize_text $'x \xe2\x89\xa5 5')"

    check "normalize: micro prefix" \
        "50 micrometers" "$(normalize_text $'50 \xc2\xb5m')"

    check "normalize: micro alone" \
        "50 microseconds" "$(normalize_text $'50 \xc2\xb5s')"

    # Greek letters
    check "normalize: alpha" \
        "the alpha phase" "$(normalize_text $'the \xce\xb1 phase')"

    check "normalize: beta" \
        "beta decay" "$(normalize_text $'\xce\xb2 decay')"

    check "normalize: gamma" \
        "gamma rays" "$(normalize_text $'\xce\xb3 rays')"

    check "normalize: delta" \
        "delta function" "$(normalize_text $'\xce\xb4 function')"

    check "normalize: theta" \
        "angle theta" "$(normalize_text $'angle \xce\xb8')"

    check "normalize: lambda" \
        "wavelength lambda" "$(normalize_text $'wavelength \xce\xbb')"

    check "normalize: pi" \
        "pi radians" "$(normalize_text $'\xcf\x80 radians')"

    check "normalize: sigma" \
        "sigma bond" "$(normalize_text $'\xcf\x83 bond')"

    check "normalize: uppercase sigma" \
        "sigma notation" "$(normalize_text $'\xce\xa3 notation')"

    check "normalize: infinity" \
        "to infinity" "$(normalize_text $'to \xe2\x88\x9e')"

    check "normalize: rightward arrow" \
        "A to B" "$(normalize_text $'A \xe2\x86\x92 B')"

    check "normalize: leftward arrow" \
        "A from B" "$(normalize_text $'A \xe2\x86\x90 B')"

    check "normalize: bidirectional arrow" \
        "A to and from B" "$(normalize_text $'A \xe2\x86\x94 B')"

    # Common unit abbreviations that TTS may mangle
    check "normalize: micro-liter" \
        "50 microliters" "$(normalize_text $'50 \xc2\xb5L')"

    check "normalize: angstrom-1 (inverse)" \
        "5 angstroms inverse" "$(normalize_text $'5 \xc3\x85\xe2\x81\xbb\xc2\xb9')"

    # Unicode single-character unit symbols
    check "normalize: single-char degree celsius" \
        "at 500 degrees Celsius" "$(normalize_text $'at 500 \xe2\x84\x83')"

    check "normalize: single-char degree fahrenheit" \
        "at 72 degrees Fahrenheit" "$(normalize_text $'at 72 \xe2\x84\x89')"

    check "normalize: ohm sign" \
        "50 ohms" "$(normalize_text $'50 \xe2\x84\xa6')"

    check "normalize: h-bar" \
        "h-bar over 2" "$(normalize_text $'\xe2\x84\x8f over 2')"

    check "normalize: script l (liter)" \
        "5 liters" "$(normalize_text $'5 \xe2\x84\x93')"

    check "normalize: per mille" \
        "0.5 per mille" "$(normalize_text $'0.5 \xe2\x80\xb0')"

    check "normalize: angle sign" \
        "angle ABC" "$(normalize_text $'\xe2\x88\xa0 ABC')"

    check "normalize: parallel to" \
        "AB parallel to CD" "$(normalize_text $'AB \xe2\x88\xa5 CD')"

    check "normalize: perpendicular to" \
        "AB perpendicular to CD" "$(normalize_text $'AB \xe2\x8a\xa5 CD')"

    check "normalize: prime to apostrophe then DNA prime" \
        "5 prime" "$(normalize_text $'5\xe2\x80\xb2')"

    check "normalize: double prime to quote" \
        "5\"" "$(normalize_text $'5\xe2\x80\xb3')"

    # Ligatures (PDF copy artifacts)
    check "normalize: fi ligature" \
        "find" "$(normalize_text $'\xef\xac\x81nd')"

    check "normalize: fl ligature" \
        "flow" "$(normalize_text $'\xef\xac\x82ow')"

    check "normalize: ffi ligature" \
        "office" "$(normalize_text $'o\xef\xac\x83ce')"

    check "normalize: ffl ligature" \
        "waffle" "$(normalize_text $'wa\xef\xac\x84e')"

    check "normalize: ff ligature" \
        "effect" "$(normalize_text $'e\xef\xac\x80ect')"

    # Soft hyphen (invisible, causes TTS pause)
    check "normalize: soft hyphen stripped" \
        "information" "$(normalize_text $'infor\xc2\xadmation')"

    # Unicode minus sign
    check "normalize: unicode minus to hyphen" \
        "temperature was -5 degrees" "$(normalize_text $'temperature was \xe2\x88\x925 degrees')"

    # Thin/hair/figure spaces
    check "normalize: thin space to regular" \
        "25 kilograms" "$(normalize_text $'25\xe2\x80\x89kg')"

    check "normalize: hair space to regular" \
        "25 kilograms" "$(normalize_text $'25\xe2\x80\x8akg')"

    check "normalize: figure space to regular" \
        "25 kilograms" "$(normalize_text $'25\xe2\x80\x87kg')"

    # URLs and DOIs
    check "normalize: strip https URL" \
        "as shown." "$(normalize_text "as shown. https://doi.org/10.1038/s41586-021-03213-y")"

    check "normalize: strip http URL" \
        "visit for details." "$(normalize_text "visit http://example.com/path for details.")"

    check "normalize: strip doi prefix" \
        "published in Nature." "$(normalize_text "published in Nature. doi:10.1038/nature12345")"

    check "normalize: strip DOI prefix" \
        "published in Nature." "$(normalize_text "published in Nature. DOI: 10.1038/nature12345")"

    check "normalize: URL not eating surrounding text" \
        "See for more." "$(normalize_text "See https://example.com for more.")"

    check "normalize: bare URL verbalized" \
        "visit go dot nature dot com slash 4rzrnyx for details." \
        "$(normalize_text "visit go.nature.com/4rzrnyx for details.")"

    check "normalize: bare domain verbalized" \
        "see example dot com" \
        "$(normalize_text "see example.com")"

    check "normalize: bare URL with trailing period preserved" \
        "go dot nature dot com slash 4rzrnyx." \
        "$(normalize_text "go.nature.com/4rzrnyx.")"

    check "normalize: bare URL with path" \
        "docs dot python dot org slash 3 slash library" \
        "$(normalize_text "docs.python.org/3/library")"

    check "normalize: email address not verbalized as URL" \
        "contact user@example.com" \
        "$(normalize_text "contact user@example.com")"

    # Private Use Area characters (math font garbage)
    check "normalize: strip PUA characters" \
        "the result is clear" "$(normalize_text $'the result \xee\x80\x80is clear')"

    # Ellipsis character
    check "normalize: ellipsis to three dots" \
        "wait..." "$(normalize_text $'wait\xe2\x80\xa6')"

    # Mojibake (UTF-8 misread as Latin-1)
    check "normalize: mojibake em dash" \
        "word -- word" "$(normalize_text $'word \xe2\x80\x94 word')"

    check "normalize: mojibake left double quote" \
        "the \"result\" here" "$(normalize_text $'the \xe2\x80\x9cresult\xe2\x80\x9d here')"

    # ftfy integration (real mojibake: UTF-8 bytes misread as Windows-1252)
    check "normalize: ftfy fixes curly quote mojibake" \
        "the \"result\" here" "$(normalize_text $'the \xc3\xa2\xc2\x80\xc2\x9cresult\xc3\xa2\xc2\x80\xc2\x9d here')"

    # Bullet/list markers
    check "normalize: strip bullet character" \
        "First item" "$(normalize_text $'\xe2\x80\xa2 First item')"

    check "normalize: strip dash list marker" \
        "First item" "$(normalize_text "- First item")"

    check "normalize: strip numbered list marker" \
        "First item" "$(normalize_text "1. First item")"

    check "normalize: strip numbered list with paren" \
        "First item" "$(normalize_text "1) First item")"

    # Passthrough
    check "normalize: plain text unchanged" \
        "Hello world." "$(normalize_text "Hello world.")"

    # Windows line endings (CRLF)
    check "normalize: CRLF converted to LF then joined" \
        "Hello world" "$(normalize_text $'Hello\r\nworld')"

    check "normalize: stray CR converted to LF" \
        "Hello world" "$(normalize_text $'Hello\rworld')"

    # Closing quote after period preserves break
    check "normalize: break after closing-quote+period" \
        $'She said "hello."\nThen left.' "$(normalize_text $'She said "hello."\nThen left.')"

    # Semicolon does NOT preserve break (not sentence-ending)
    check "normalize: semicolon line joined" \
        "first clause; second clause" "$(normalize_text $'first clause;\nsecond clause')"

    # Hyphenated compound words mid-line are NOT altered
    check "normalize: compound hyphen mid-line preserved" \
        "state-of-the-art method" "$(normalize_text "state-of-the-art method")"

    # Negative number not stripped as list marker
    check "normalize: negative number preserved" \
        "temperature was -5 degrees" "$(normalize_text "temperature was -5 degrees")"

    # Decimal number not stripped as list marker
    check "normalize: decimal number preserved" \
        "measured 3.5 kilograms" "$(normalize_text "measured 3.5 kg")"

    # Realistic PDF paragraph (combined artifacts)
    _PDF_INPUT=$'The infor-\nmation was presented in\nSection III of the docu-\nment. The results were\nstatistically significant.\n\nDr. Smith noted that the\ndata supports the hypothesis.'
    _PDF_EXPECT=$'The information was presented in Section 3 of the document. The results were statistically significant.\n\nDoctor Smith noted that the data supports the hypothesis.'
    check "normalize: realistic PDF paragraph" \
        "$_PDF_EXPECT" "$(normalize_text "$_PDF_INPUT")"

    # Subscript digits (chemistry: H₂O, CO₂)
    check "normalize: subscript digits H2O" \
        "water" "$(normalize_text $'H\xe2\x82\x82O')"

    check "normalize: subscript digits CO2" \
        "carbon dioxide" "$(normalize_text $'CO\xe2\x82\x82')"

    check "normalize: subscript digit range" \
        "glucose" "$(normalize_text $'C\xe2\x82\x86H\xe2\x82\x81\xe2\x82\x82O\xe2\x82\x86')"

    # Middle dot (interpunct)
    check "normalize: middle dot to space" \
        "kg m" "$(normalize_text $'kg\xc2\xb7m')"

    # Equilibrium arrow
    check "normalize: equilibrium arrow" \
        "A is in equilibrium with B" "$(normalize_text $'A \xe2\x87\x8c B')"

    # Angle brackets (Dirac notation)
    check "normalize: angle brackets stripped" \
        "psi phi" "$(normalize_text $'\xe2\x9f\xa8psi|phi\xe2\x9f\xa9')"

    # et al. bare citation (et al. period removed by _ABBR, then citations stripped)
    check "normalize: et al. bare citation stripped" \
        "Smith et al showed" "$(normalize_text "Smith et al.1-8 showed")"

    check "normalize: et al. bare citation en-dash" \
        "Smith et al showed" "$(normalize_text $'Smith et al.1\xe2\x80\x938 showed')"

    # Micro-prefix units
    check "normalize: micromolar" \
        "5 micromolar" "$(normalize_text $'5 \xc2\xb5M')"

    check "normalize: micrometer" \
        "5 micrometers" "$(normalize_text $'5 \xc2\xb5m')"

    check "normalize: micrograms" \
        "5 micrograms" "$(normalize_text $'5 \xc2\xb5g')"

    check "normalize: microseconds" \
        "5 microseconds" "$(normalize_text $'5 \xc2\xb5s')"

    check "normalize: micro standalone" \
        "5 micro-X" "$(normalize_text $'5 \xc2\xb5X')"

    # Greek letter spacing
    check "normalize: Greek alpha with spacing" \
        "the alpha phase" "$(normalize_text $'the \xce\xb1 phase')"

    check "normalize: Greek beta with spacing" \
        "the beta decay" "$(normalize_text $'the \xce\xb2 decay')"

    check "normalize: Greek lambda spelling" \
        "the lambda function" "$(normalize_text $'the \xce\xbb function')"

    # Ohm symbol after number
    check "normalize: ohm after number" \
        "50 ohms resistor" "$(normalize_text $'50 \xce\xa9 resistor')"

    # Superscript inverse (e.g., cm⁻¹)
    check "normalize: superscript inverse" \
        "cm inverse" "$(normalize_text $'cm\xe2\x81\xbb\xc2\xb9')"

    # Superscript digits expanded (not stripped)
    check "normalize: superscript squared" \
        "x squared" "$(normalize_text $'x\xc2\xb2')"

    # Space before punctuation cleanup
    check "normalize: no space before period" \
        "2.5 angstroms." "$(normalize_text $'2.5 \xc3\x85.')"

    # Space after opening bracket cleanup
    check "normalize: no space after opening paren" \
        "(see above)" "$(normalize_text "( see above)")"

    check "normalize: no space after opening bracket" \
        "[see above]" "$(normalize_text "[ see above]")"

    # SI prefix+unit abbreviations
    check "normalize: mm to millimeters" \
        "5 millimeters thick" "$(normalize_text "5 mm thick")"

    check "normalize: mm glued to number" \
        "5 millimeters thick" "$(normalize_text "5mm thick")"

    check "normalize: GPa to gigapascals" \
        "100 gigapascals pressure" "$(normalize_text "100 GPa pressure")"

    check "normalize: nm to nanometers" \
        "450 nanometers wavelength" "$(normalize_text "450 nm wavelength")"

    check "normalize: kHz to kilohertz" \
        "44 kilohertz sample rate" "$(normalize_text "44 kHz sample rate")"

    check "normalize: mg to milligrams" \
        "500 milligrams dose" "$(normalize_text "500 mg dose")"

    check "normalize: kDa to kilodaltons" \
        "70 kilodaltons protein" "$(normalize_text "70 kDa protein")"

    check "normalize: mM to millimolar" \
        "10 millimolar concentration" "$(normalize_text "10 mM concentration")"

    check "normalize: fs to femtoseconds" \
        "100 femtoseconds pulse" "$(normalize_text "100 fs pulse")"

    check "normalize: keV to kiloelectronvolts" \
        "5 kiloelectronvolts beam" "$(normalize_text "5 keV beam")"

    check "normalize: SI unit not in plain word" \
        "the mm is ambiguous" "$(normalize_text "the mm is ambiguous")"

    # Uncertainty notation (standard deviation in parentheses)
    check "normalize: uncertainty stripped" \
        "2.5179 angstroms" "$(normalize_text $'2.5179(4) \xc3\x85')"

    check "normalize: uncertainty multiple" \
        "a equals 2.518, c equals 4.183" \
        "$(normalize_text "a = 2.518(4), c = 4.183(2)")"

    # Miller indices
    check "normalize: Miller leading zero" \
        "the (0 0 2) peak" "$(normalize_text "the (002) peak")"

    check "normalize: Miller context word after" \
        "the (1 0 0) plane" "$(normalize_text "the (100) plane")"

    check "normalize: Miller context word before" \
        "plane (1 0 0) was observed" "$(normalize_text "plane (100) was observed")"

    check "normalize: Miller series" \
        "the (1 0 0), (0 0 2), (1 0 1)" \
        "$(normalize_text "the (100), (002), (101)")"

    check "normalize: Miller single no context" \
        "approximately (100) people" \
        "$(normalize_text "approximately (100) people")"

    # Academic abbreviations
    check "normalize: Fig to Figure" \
        "Figure 3 shows" "$(normalize_text "Fig. 3 shows")"

    check "normalize: Eq to Equation" \
        "see Equation 5" "$(normalize_text "see Eq. 5")"

    check "normalize: Ref to Reference" \
        "see Reference 12" "$(normalize_text "see Ref. 12")"

    check "normalize: eg expansion" \
        "metals (for example iron)" "$(normalize_text "metals (e.g. iron)")"

    check "normalize: ie expansion" \
        "that is ferromagnetic" "$(normalize_text "i.e. ferromagnetic")"

    # Equals sign
    check "normalize: equals sign spoken" \
        "x equals 10" "$(normalize_text "x = 10")"

    check "normalize: chained equals" \
        "a equals b equals 2.5" "$(normalize_text "a = b = 2.5")"

    # Math operators
    check "normalize: much less than" \
        "x much less than 10" "$(normalize_text "x << 10")"

    check "normalize: much greater than" \
        "x much greater than 10" "$(normalize_text "x >> 10")"

    check "normalize: tilde approximately" \
        "approximately 10 nanometers" "$(normalize_text "~10 nm")"

    # Set theory symbols
    check "normalize: element of" \
        "A in S" "$(normalize_text $'A \xe2\x88\x88 S')"

    check "normalize: subset" \
        "A subset of B" "$(normalize_text $'A \xe2\x8a\x82 B')"

    check "normalize: intersection" \
        "A intersection B" "$(normalize_text $'A \xe2\x88\xa9 B')"

    check "normalize: union" \
        "A union B" "$(normalize_text $'A \xe2\x88\xaa B')"

    check "normalize: therefore" \
        "therefore x" "$(normalize_text $'\xe2\x88\xb4 x')"

    # ── Abbreviation false positives (word-boundary safety) ──────
    check "normalize: which. not corrupted" \
        "which. is correct" "$(normalize_text "which. is correct")"

    check "normalize: each. not corrupted" \
        "each. of them" "$(normalize_text "each. of them")"

    check "normalize: search. not corrupted" \
        "search. found it" "$(normalize_text "search. found it")"

    check "normalize: approach. not corrupted" \
        "approach. was novel" "$(normalize_text "approach. was novel")"

    check "normalize: piano. not corrupted" \
        "the piano. was old" "$(normalize_text "the piano. was old")"

    check "normalize: insect. not corrupted" \
        "the insect. was tiny" "$(normalize_text "the insect. was tiny")"

    check "normalize: She said no. preserved" \
        "She said no. He agreed." "$(normalize_text "She said no. He agreed.")"

    check "normalize: freq. not corrupted by eq." \
        "freq. response" "$(normalize_text "freq. response")"

    # ── Fig.1-8 / Ref.2-5 citation ranges ───────────────────────
    check "normalize: Fig. 1-8 with range" \
        "Figures 1 through 8" "$(normalize_text "Fig. 1-8")"

    check "normalize: Figs.1-8 glued" \
        "Figures 1 through 8" "$(normalize_text "Figs.1-8")"

    check "normalize: Ref. 2-5" \
        "References 2 through 5" "$(normalize_text "Ref. 2-5")"

    check "normalize: Fig. 2 single" \
        "Figure 2" "$(normalize_text "Fig. 2")"

    check "normalize: Eq. 3 single" \
        "Equation 3" "$(normalize_text "Eq. 3")"

    # ── Bare citation false positives ────────────────────────────
    check "normalize: log2 preserved" \
        "log2 of the value" "$(normalize_text "log2 of the value")"

    check "normalize: mp3 preserved" \
        "mp3 file" "$(normalize_text "mp3 file")"

    check "normalize: sha256 preserved" \
        "sha256 algorithm" "$(normalize_text "sha256 algorithm")"

    check "normalize: ipv4 preserved" \
        "ipv4 addresses" "$(normalize_text "ipv4 addresses")"

    # ── Tilde edge case ──────────────────────────────────────────
    check "normalize: tilde before number is approximately" \
        "approximately 10" "$(normalize_text "~10")"

    check "normalize: tilde home path not mangled" \
        "~/Documents" "$(normalize_text "~/Documents")"

    # ── Superscript expansion (#1) ──────────────────────────────
    check "normalize: superscript cubed" \
        "x cubed" "$(normalize_text $'x\xc2\xb3')"

    check "normalize: superscript to the N" \
        "x to the 4" "$(normalize_text $'x\xe2\x81\xb4')"

    check "normalize: E=mc2" \
        "E equals mc squared" "$(normalize_text $'E = mc\xc2\xb2')"

    check "normalize: nm squared" \
        "5 nanometers squared" "$(normalize_text $'5 nm\xc2\xb2')"

    # ── Scientific notation (#2) ────────────────────────────────
    check "normalize: sci notation positive exponent" \
        "6.02 times 10 to the 23" \
        "$(normalize_text $'6.02 \xc3\x97 10\xc2\xb2\xc2\xb3')"

    check "normalize: sci notation negative exponent" \
        "1.5 times 10 to the negative 3" \
        "$(normalize_text $'1.5 \xc3\x97 10\xe2\x81\xbb\xc2\xb3')"

    check "normalize: sci notation bare" \
        "10 to the 6 cells" \
        "$(normalize_text $'10\xe2\x81\xb6 cells')"

    check "normalize: sci notation caret" \
        "2 times 10 to the negative 4" \
        "$(normalize_text $'2 \xc3\x97 10^-4')"

    check "normalize: superscript negative 2 (not just inverse)" \
        "cm to the negative 2" \
        "$(normalize_text $'cm\xe2\x81\xbb\xc2\xb2')"

    # ── Isotope notation (#10) ──────────────────────────────────
    check "normalize: uranium-238" \
        "uranium-238" "$(normalize_text $'\xc2\xb2\xc2\xb3\xe2\x81\xb8U')"

    check "normalize: carbon-12" \
        "carbon-12" "$(normalize_text $'\xc2\xb9\xc2\xb2C')"

    check "normalize: isotope not after word char" \
        "x squared C" "$(normalize_text $'x\xc2\xb2C')"

    # ── Greek mu micro-unit (#3) ────────────────────────────────
    check "normalize: Greek mu micrometers" \
        "5 micrometers" "$(normalize_text $'5 \xce\xbcm')"

    check "normalize: Greek mu micrograms" \
        "100 micrograms" "$(normalize_text $'100 \xce\xbcg')"

    # ── Oxidation states (#11) ──────────────────────────────────
    check "normalize: oxidation Fe(III)" \
        "Fe(3)" "$(normalize_text 'Fe(III)')"

    check "normalize: oxidation Cu(II)" \
        "Cu(2)" "$(normalize_text 'Cu(II)')"

    check "normalize: Complex IV" \
        "Complex 4" "$(normalize_text 'Complex IV')"

    # ── Numeric ranges (#12) ────────────────────────────────────
    check "normalize: en-dash range" \
        "5 to 10 nanometers" "$(normalize_text $'5\xe2\x80\x9310 nm')"

    check "normalize: year range" \
        "1990 to 2020" "$(normalize_text $'1990\xe2\x80\x932020')"

    check "normalize: hyphen range digits" \
        "pages 5-10" "$(normalize_text 'pages 5-10')"

    # ── Unicode fractions (#14) ─────────────────────────────────
    check "normalize: fraction half" \
        "one half dose" "$(normalize_text $'\xc2\xbd dose')"

    check "normalize: fraction three quarters" \
        "three quarters of" "$(normalize_text $'\xc2\xbe of')"

    # ── Abbreviations: et al., etc., Dr., Prof. (#8, #15) ──────
    check "normalize: et al period removed" \
        "Smith et al found" "$(normalize_text 'Smith et al. found')"

    check "normalize: etc expansion" \
        "iron, copper, et cetera" "$(normalize_text 'iron, copper, etc.')"

    check "normalize: Dr expansion" \
        "Doctor Smith" "$(normalize_text 'Dr. Smith')"

    check "normalize: Prof expansion" \
        "Professor Jones" "$(normalize_text 'Prof. Jones')"

    check "normalize: Mr expansion" \
        "Mister Brown" "$(normalize_text 'Mr. Brown')"

    # ── Additional operators ────────────────────────────────────
    check "normalize: less than or equal" \
        "p less than or equal to 0.05" "$(normalize_text 'p <= 0.05')"

    check "normalize: greater than or equal" \
        "x greater than or equal to 10" "$(normalize_text 'x >= 10')"

    check "normalize: not equal" \
        "x not equal to 0" "$(normalize_text 'x != 0')"

    # ── Logical/quantum symbols (#16, #17) ──────────────────────
    check "normalize: for all" \
        "for all x" "$(normalize_text $'\xe2\x88\x80x')"

    check "normalize: there exists" \
        "there exists y" "$(normalize_text $'\xe2\x88\x83y')"

    check "normalize: implies arrow" \
        "P implies Q" "$(normalize_text $'P \xe2\x87\x92 Q')"

    check "normalize: iff arrow" \
        "P if and only if Q" "$(normalize_text $'P \xe2\x87\x94 Q')"

    check "normalize: dagger" \
        "A dagger" "$(normalize_text $'A\xe2\x80\xa0')"

    check "normalize: up arrow" \
        "gene up" "$(normalize_text $'gene \xe2\x86\x91')"

    check "normalize: down arrow" \
        "expression down" "$(normalize_text $'expression \xe2\x86\x93')"

    check "normalize: logical not" \
        "not P" "$(normalize_text $'\xc2\xacP')"

    check "normalize: logical and" \
        "P and Q" "$(normalize_text $'P \xe2\x88\xa7 Q')"

    check "normalize: logical or" \
        "P or Q" "$(normalize_text $'P \xe2\x88\xa8 Q')"

    check "normalize: direct sum" \
        "A direct sum B" "$(normalize_text $'A \xe2\x8a\x95 B')"

    check "normalize: tensor product" \
        "A tensor product B" "$(normalize_text $'A \xe2\x8a\x97 B')"

    check "normalize: maps to" \
        "x maps to y" "$(normalize_text $'x \xe2\x86\xa6 y')"

    check "normalize: dot product" \
        "a dot b" "$(normalize_text $'a \xe2\x8b\x85 b')"

    # ── ppm/ppb/ppt (#18) ──────────────────────────────────────
    check "normalize: ppm" \
        "10 parts per million" "$(normalize_text '10 ppm')"

    check "normalize: ppb" \
        "5 parts per billion" "$(normalize_text '5 ppb')"

    # ── Base SI units (#13) ────────────────────────────────────
    check "normalize: eV" \
        "5 electron volts" "$(normalize_text '5 eV')"

    check "normalize: Hz" \
        "60 hertz" "$(normalize_text '60 Hz')"

    check "normalize: bare Pa" \
        "100 pascals" "$(normalize_text '100 Pa')"

    check "normalize: dB" \
        "20 decibels" "$(normalize_text '20 dB')"

    check "normalize: K kelvins" \
        "300 kelvins" "$(normalize_text '300 K')"

    check "normalize: V volts" \
        "1.5 volts" "$(normalize_text '1.5 V')"

    check "normalize: W watts" \
        "100 watts" "$(normalize_text '100 W')"

    check "normalize: J joules" \
        "4.2 joules" "$(normalize_text '4.2 J')"

    check "normalize: mol" \
        "2 moles" "$(normalize_text '2 mol')"

    # ── Domain units (#25-27) ──────────────────────────────────
    check "normalize: AU" \
        "5 astronomical units" "$(normalize_text '5 AU')"

    check "normalize: bp" \
        "500 base pairs" "$(normalize_text '500 bp')"

    check "normalize: atm" \
        "1 atmospheres" "$(normalize_text '1 atm')"

    check "normalize: kcal" \
        "200 kilocalories" "$(normalize_text '200 kcal')"

    check "normalize: rpm" \
        "3000 revolutions per minute" "$(normalize_text '3000 rpm')"

    check "normalize: Torr" \
        "760 torr" "$(normalize_text '760 Torr')"

    check "normalize: Da" \
        "150 daltons" "$(normalize_text '150 Da')"

    # ── Percentage (#24) ────────────────────────────────────────
    check "normalize: percentage" \
        "95 percent" "$(normalize_text '95%')"

    check "normalize: percentage decimal" \
        "99.9 percent" "$(normalize_text '99.9%')"

    # ── Greek compound spacing (#21) ────────────────────────────
    check "normalize: alpha-helix" \
        "alpha-helix" "$(normalize_text $'\xce\xb1-helix')"

    check "normalize: beta-sheet" \
        "beta-sheet" "$(normalize_text $'\xce\xb2-sheet')"

    # ── DNA prime (#30) ─────────────────────────────────────────
    check "normalize: 5 prime end" \
        "5 prime end" "$(normalize_text "5' end")"

    check "normalize: 3 prime end" \
        "3 prime end" "$(normalize_text "3' end")"

    # ── Remaining tilde to space (#22) ──────────────────────────
    check "normalize: tilde non-numeric becomes space" \
        "Smith (2020)" "$(normalize_text 'Smith~(2020)')"

    # ── Citation regex: tech terms with 4+ lowercase (#4 residual) ──
    check "normalize: sqlite3 preserved" \
        "sqlite3 database" "$(normalize_text 'sqlite3 database')"

    check "normalize: numpy2 preserved" \
        "numpy2 release" "$(normalize_text 'numpy2 release')"

    check "normalize: llama3 preserved" \
        "llama3 model" "$(normalize_text 'llama3 model')"

    check "normalize: bare citation still stripped" \
        "results showed" "$(normalize_text 'results1,2,3 showed')"

    check "normalize: month-year not stripped as citation" \
        "In the meeting (March 2024), we discussed results." \
        "$(normalize_text 'In the meeting (March 2024), we discussed results.')"

    # ── Chemical formula lookup table (#5) ──────────────────────
    check "normalize: H2O to water" \
        "water" "$(normalize_text 'H2O')"

    check "normalize: CO2 to carbon dioxide" \
        "carbon dioxide emissions" "$(normalize_text 'CO2 emissions')"

    check "normalize: NaCl to sodium chloride" \
        "sodium chloride" "$(normalize_text 'NaCl')"

    check "normalize: CH4 to methane" \
        "methane" "$(normalize_text 'CH4')"

    check "normalize: Fe2O3 to iron oxide" \
        "iron oxide" "$(normalize_text 'Fe2O3')"

    check "normalize: unknown formula untouched" \
        "CaMKII" "$(normalize_text 'CaMKII')"

    # ── Pipe character to space (#19) ────────────────────────────
    check "normalize: pipe to space" \
        "psi H phi" "$(normalize_text $'\xe2\x9f\xa8\xcf\x88|H|\xcf\x86\xe2\x9f\xa9')"

    # ── Journal abbreviations (#28 insurance) ───────────────────
    check "normalize: Nat. period removed" \
        "Nat Commun" "$(normalize_text 'Nat. Commun.')"

    check "normalize: Phys. Rev. Lett." \
        "Phys Rev Lett" "$(normalize_text 'Phys. Rev. Lett.')"

    check "normalize: Proc. Natl. Acad. Sci." \
        "Proc Natl Acad Sci" "$(normalize_text 'Proc. Natl. Acad. Sci.')"

    # ── Unit separator: slash to per ────────────────────────────
    check "normalize: mg/mL to per" \
        "5 milligrams per milliliter" "$(normalize_text '5 mg/mL')"

    check "normalize: m/s to per" \
        "10 m per s" "$(normalize_text '10 m/s')"

    check "normalize: km/h" \
        "100 kilometers per h" "$(normalize_text '100 km/h')"

    check "normalize: URL slash not affected" \
        "see" "$(normalize_text 'see https://example.com/path')"

    # ── R1: CAS numbers preserved ────────────────────────────────
    check "normalize: CAS water preserved" \
        "CAS 7732-18-5" "$(normalize_text 'CAS 7732-18-5')"

    check "normalize: CAS ethanol preserved" \
        "CAS 64-17-5" "$(normalize_text 'CAS 64-17-5')"

    # ── R2: Math subtraction not converted to range ──────────────
    check "normalize: subtraction 5-3" \
        "5-3 equals 2" "$(normalize_text '5-3 = 2')"

    check "normalize: negative inline math" \
        "n equals 10-5 equals 5" "$(normalize_text 'n = 10-5 = 5')"

    # ── R3: Tilde does not swallow adjacent chars ────────────────
    check "normalize: T~300K spacing" \
        "T approximately 300 kelvins" "$(normalize_text 'T~300K')"

    check "normalize: pH~7.4 spacing" \
        "pH approximately 7.4" "$(normalize_text 'pH~7.4')"

    # ── R4: wt%/vol%/at%/mol% expanded ──────────────────────────
    check "normalize: wt% expanded" \
        "20 percent by weight" "$(normalize_text '20 wt%')"

    check "normalize: vol% expanded" \
        "5 percent by volume" "$(normalize_text '5 vol%')"

    check "normalize: at% expanded" \
        "10 atomic percent" "$(normalize_text '10 at%')"

    check "normalize: mol% expanded" \
        "15 mole percent" "$(normalize_text '15 mol%')"

    # ── G3: Scientific notation variants ───────────────────
    check "normalize: uppercase X sci notation" \
        "1.5 times 10 to the 6" "$(normalize_text $'1.5 X 10\xe2\x81\xb6')"

    check "normalize: 3x10^5 no-space ASCII" \
        "3 times 10 to the 5" "$(normalize_text '3x10^5')"

    # ── G4: Superscript trailing space ───────────────────────────
    check "normalize: electron config spacing" \
        "1s squared 2s squared 2p to the 6" "$(normalize_text $'1s\xc2\xb22s\xc2\xb22p\xe2\x81\xb6')"

    check "normalize: x squared y spacing" \
        "x squared y" "$(normalize_text $'x\xc2\xb2y')"

    # ── G6: au removed from SI (ambiguous) ───────────────────────
    check "normalize: au not expanded" \
        "5 au" "$(normalize_text '5 au')"

    # ── G8: Arc-minutes and arc-seconds (DMS context) ──────────
    check "normalize: arc min+sec pair" \
        "15 arc minutes 42 arc seconds" "$(normalize_text $'15\xe2\x80\xb2 42\xe2\x80\xb3')"

    check "normalize: degrees minutes seconds" \
        "30 degrees 15 arc minutes 42 arc seconds" \
        "$(normalize_text $'30\xc2\xb0 15\xe2\x80\xb2 42\xe2\x80\xb3')"

    check "normalize: standalone prime unchanged" \
        "5 prime" "$(normalize_text $'5\xe2\x80\xb2')"

    # ── Cross-field robustness ───────────────────────────────────
    check "normalize: plain English passthrough" \
        "The quick brown fox jumped over the lazy dog." \
        "$(normalize_text 'The quick brown fox jumped over the lazy dog.')"

    check "normalize: filesystem path preserved" \
        "/usr/local/bin is in PATH" \
        "$(normalize_text '/usr/local/bin is in PATH')"

    check "normalize: shell pipe preserved" \
        "ls -la | grep foo" \
        "$(normalize_text 'ls -la | grep foo')"

    check "normalize: finance percent" \
        "The index fell 2.3 percent." \
        "$(normalize_text 'The index fell 2.3%.')"

    # Currency normalization
    check "normalize: US\$10-million" \
        "10 million US dollars" "$(normalize_text 'US$10-million')"
    check "normalize: \$500-billion" \
        "500 billion dollars" "$(normalize_text '$500-billion')"
    check "normalize: €2.5 million" \
        "2.5 million euros" "$(normalize_text '€2.5 million')"
    check "normalize: £100" \
        "100 pounds" "$(normalize_text '£100')"
    check "normalize: US\$10" \
        "10 US dollars" "$(normalize_text 'US$10')"
    check "normalize: A\$3.5-billion" \
        "3.5 billion Australian dollars" "$(normalize_text 'A$3.5-billion')"
    check "normalize: ¥500 million" \
        "500 million yen" "$(normalize_text '¥500 million')"
    check "normalize: HK\$2-million" \
        "2 million Hong Kong dollars" "$(normalize_text 'HK$2-million')"
    check "normalize: \$10.50" \
        "10.50 dollars" "$(normalize_text '$10.50')"
    check "normalize: \$1,000,000" \
        "1,000,000 dollars" "$(normalize_text '$1,000,000')"
    check "normalize: \$1 singular" \
        "1 dollar" "$(normalize_text '$1')"
    check "normalize: €1 singular" \
        "1 euro" "$(normalize_text '€1')"
    check "normalize: ¥1 uncountable" \
        "1 yen" "$(normalize_text '¥1')"

    check "normalize: tech terms preserved" \
        "Install sqlite3 and numpy2 via pip." \
        "$(normalize_text 'Install sqlite3 and numpy2 via pip.')"

    check "normalize: CAS number preserved" \
        "CAS 7732-18-5" "$(normalize_text 'CAS 7732-18-5')"

    check "normalize: math subtraction preserved" \
        "10-5 equals 5" "$(normalize_text '10-5 = 5')"

    check "normalize: music notation passthrough" \
        "Op. 13 in C major" "$(normalize_text 'Op. 13 in C major')"
else
    check "normalize: function not found" "yes" "no"
fi

# Bash-only fallback: sed handles hyphen-newline when python3 is unavailable
# Source the function first, then call it with python3 removed from PATH
_NORM_FUNC=$(awk '/^normalize_text\(\)/,/^}/' "$SPEAK_SH")
_FSTUBS=$(mktemp -d)
ln -s /usr/bin/sed "$_FSTUBS/sed" 2>/dev/null || true
ln -s /usr/bin/printf "$_FSTUBS/printf" 2>/dev/null || true
_FALLBACK_RESULT=$(
    eval "$_NORM_FUNC" 2>/dev/null || true
    VENV_PYTHON=/dev/null/no_python
    PATH="$_FSTUBS"
    normalize_text $'infor-\nmation'
)
rm -rf "$_FSTUBS"
check "normalize: bash sed fallback rejoins hyphenated words" \
    "information" "$_FALLBACK_RESULT"

# Structural checks
check "speak.sh: normalize_text function defined" \
    "yes" "$(grep -q '^normalize_text()' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: normalize_text called after iconv" \
    "yes" "$(grep -q 'normalize_text' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: sed fallback for missing python" \
    "yes" "$(grep -q 'sed.*/-\$/' "$SPEAK_SH" && echo "yes" || echo "no")"

check "speak.sh: VENV_PYTHON set before normalize_text" \
    "yes" "$(awk '/^VENV_PYTHON=/{v=NR} /^normalize_text\(\)/{n=NR} END{print (v<n?"yes":"no")}' "$SPEAK_SH")"

check "speak.sh: no system python3 fallback in normalize_text" \
    "yes" "$(awk '/^normalize_text\(\)/,/^}/{if(/:-python3/) found=1} END{print found?"no":"yes"}' "$SPEAK_SH")"

check "speak.sh: no system python3 fallback in split_sentences" \
    "yes" "$(awk '/^split_sentences\(\)/,/^}/{if(/:-python3/) found=1} END{print found?"no":"yes"}' "$SPEAK_SH")"

check "speak.sh: no system python3 fallback in run_local_tts" \
    "yes" "$(awk '/^run_local_tts\(\)/,/^}/{if(/fallback.*python3|PY=python3/) found=1} END{print found?"no":"yes"}' "$SPEAK_SH")"

check "normalize.py: ftfy is required import (not try/except)" \
    "yes" "$(grep -q '^import.*ftfy' "$SCRIPT_DIR/normalize.py" && echo "yes" || echo "no")"

check "speak.sh: calls normalize.py" \
    "yes" "$(grep -q 'normalize\.py' "$SPEAK_SH" && echo "yes" || echo "no")"

check "normalize.py: exists and is executable-compatible" \
    "yes" "$([ -f "$SCRIPT_DIR/normalize.py" ] && head -1 "$SCRIPT_DIR/normalize.py" | grep -q 'python' && echo "yes" || echo "no")"

# ── LaTeX mode ───────────────────────────────────────────────────

section "LaTeX mode"

if type normalize_text &>/dev/null; then

    # ── Detection: LaTeX vs plain text ──
    # LaTeX input should be detected and processed through the LaTeX pipeline.
    # Plain text should pass through unchanged (no false positives).

    check "latex: detect \\begin{equation}" \
        "The equation: E equals m c squared." \
        "$(normalize_text '\begin{equation} E = mc^2 \end{equation}')"

    check "latex: detect inline math \$...\$" \
        "where alpha equals 5" \
        "$(normalize_text 'where $\alpha = 5$')"

    check "latex: plain text not detected as LaTeX" \
        "The quick brown fox jumped." \
        "$(normalize_text 'The quick brown fox jumped.')"

    check "latex: Windows path not detected as LaTeX" \
        "See C:\Users\smith\data.csv for details." \
        "$(normalize_text 'See C:\Users\smith\data.csv for details.')"

    # ── L1: Comment and preamble stripping ──

    check "latex: strip comments" \
        "Section: Hello. world." \
        "$(normalize_text '\section{Hello} % this is a comment
world.')"

    check "latex: preserve escaped percent" \
        "Section: Results. Achieved 100 percent accuracy." \
        "$(normalize_text '\section{Results}
Achieved 100\% accuracy.')"

    check "latex: strip preamble before \\begin{document}" \
        "Hello world." \
        "$(normalize_text '\documentclass{article}
\usepackage{amsmath}
\begin{document}
Hello world.
\end{document}')"

    # ── L2: Custom macro expansion ──

    check "latex: expand \\newcommand (0 args)" \
        "The the reals are nice." \
        "$(normalize_text '\newcommand{\R}{\mathbb{R}}
The $\R$ are nice.')"

    check "latex: expand \\newcommand (1 arg)" \
        "the vector x is small" \
        "$(normalize_text '\newcommand{\vect}[1]{\vec{#1}}
the $\vect{x}$ is small')"

    # ── L3: Environment handling ──

    check "latex: equation environment with label" \
        "Equation schrodinger: i h-bar partial over partial t psi equals H hat psi." \
        "$(normalize_text '\begin{equation}\label{eq:schrodinger}
i\hbar \frac{\partial}{\partial t} \psi = \hat{H} \psi
\end{equation}')"

    check "latex: align environment" \
        "The aligned equations: a equals b plus c; d equals e minus f." \
        "$(normalize_text '\begin{align}
a &= b + c \\
d &= e - f
\end{align}')"

    check "latex: itemize list" \
        "First item. Second item." \
        "$(normalize_text '\begin{itemize}
\item First item.
\item Second item.
\end{itemize}')"

    check "latex: enumerate list" \
        "1. First. 2. Second." \
        "$(normalize_text '\begin{enumerate}
\item First.
\item Second.
\end{enumerate}')"

    check "latex: figure with caption" \
        "Figure results: The main results." \
        "$(normalize_text '\begin{figure}
\includegraphics{plot.png}
\caption{The main results.}
\label{fig:results}
\end{figure}')"

    check "latex: table with caption" \
        "Table data: Summary of experiments." \
        "$(normalize_text '\begin{table}
\caption{Summary of experiments.}
\label{tab:data}
\begin{tabular}{cc}
a & b \\
c & d
\end{tabular}
\end{table}')"

    check "latex: theorem environment" \
        "Theorem. For all x in the reals, f of x is continuous." \
        "$(normalize_text '\begin{theorem}
For all $x \in \mathbb{R}$, $f(x)$ is continuous.
\end{theorem}')"

    check "latex: escaped dollar in env not treated as math" \
        'Theorem. The price is 5 dollars to 10 dollars per unit.' \
        "$(normalize_text '\begin{theorem}
The price is \$5 to \$10 per unit.
\end{theorem}')"

    check "latex: tikzpicture skipped" \
        "Before. Diagram omitted. After." \
        "$(normalize_text 'Before.
\begin{tikzpicture}
\draw (0,0) -- (1,1);
\end{tikzpicture}
After.')"

    check "latex: abstract environment" \
        "Abstract. We study the problem of X." \
        "$(normalize_text '\begin{abstract}
We study the problem of X.
\end{abstract}')"

    check "latex: proof environment" \
        "Proof. By contradiction. End of proof." \
        "$(normalize_text '\begin{proof}
By contradiction.
\end{proof}')"

    check "latex: bibliography skipped" \
        "Conclusion here. References omitted." \
        "$(normalize_text 'Conclusion here.
\begin{thebibliography}{99}
\bibitem{ref1} Author, Title, 2020.
\end{thebibliography}')"

    # ── L4: Text macro expansion ──

    check "latex: section headings" \
        "Section: Introduction. We begin here." \
        "$(normalize_text '\section{Introduction}
We begin here.')"

    check "latex: subsection" \
        "Subsection: Methods. We used X." \
        "$(normalize_text '\subsection{Methods}
We used X.')"

    check "latex: citations silenced" \
        "As shown previously, the result holds." \
        "$(normalize_text 'As shown previously~\cite{Smith2020}, the result holds.')"

    check "latex: cross-references expanded" \
        "See figure results for details." \
        "$(normalize_text 'See~\ref{fig:results} for details.')"

    check "latex: text formatting unwrapped" \
        "This is important text here." \
        "$(normalize_text 'This is \textbf{important} text \emph{here}.')"

    check "latex: footnote announced" \
        "Main text (footnote: extra detail) continues." \
        "$(normalize_text 'Main text\footnote{extra detail} continues.')"

    check "latex: special characters" \
        "Section: Test. AT&T costs 5 dollars and 100 percent done." \
        "$(normalize_text '\section{Test}
AT\&T costs \$5 and 100\% done.')"

    check "latex: tilde as non-breaking space" \
        "Section: Test. Doctor Smith et al" \
        "$(normalize_text '\section{Test}
Dr.~Smith et~al.')"

    check "latex: em-dash and en-dash" \
        "Section: Test. He said -- hello -- and left. Pages 5 to 10." \
        "$(normalize_text '\section{Test}
He said --- hello --- and left. Pages 5--10.')"

    check "latex: URLs removed" \
        "See for details." \
        "$(normalize_text 'See \url{https://example.com} for details.')"

    # ── L5: Math to spoken English ──

    check "latex: simple fraction" \
        "a over b" \
        "$(normalize_text '$\frac{a}{b}$')"

    check "latex: nested fraction" \
        "1 over 1 plus x over y" \
        "$(normalize_text '$\frac{1}{1 + \frac{x}{y}}$')"

    check "latex: cfrac continued fraction" \
        "a plus b over c plus d" \
        "$(normalize_text '$\cfrac{a+b}{c+d}$')"

    check "latex: left langle right rangle delimiters" \
        "psi | phi" \
        "$(normalize_text '$\left\langle \psi | \phi \right\rangle$')"

    check "latex: chained equals" \
        "Section: Test. a equals b equals c" \
        "$(normalize_text '\section{Test}
$a=b=c$')"

    check "latex: square root" \
        "square root of x plus 1" \
        "$(normalize_text '$\sqrt{x + 1}$')"

    check "latex: nth root" \
        "3-th root of 8" \
        "$(normalize_text '$\sqrt[3]{8}$')"

    check "latex: integral with limits" \
        "integral from 0 to infinity of e to the -x squared dx" \
        "$(normalize_text '$\int_0^{\infty} e^{-x^2} dx$')"

    check "latex: integral without limits" \
        "integral of f of x dx" \
        "$(normalize_text '$\int f(x) dx$')"

    check "latex: sum with limits" \
        "sum from n equals 1 to N of a sub n" \
        "$(normalize_text '$\sum_{n=1}^{N} a_n$')"

    check "latex: product" \
        "product from i equals 1 to n of x sub i" \
        "$(normalize_text '$\prod_{i=1}^{n} x_i$')"

    check "latex: limit" \
        "limit as x to 0 of sin x over x" \
        "$(normalize_text '$\lim_{x \to 0} \frac{\sin x}{x}$')"

    check "latex: superscripts" \
        "Section: Test. x squared plus y cubed plus z to the n" \
        "$(normalize_text '\section{Test}
$x^2 + y^3 + z^n$')"

    check "latex: subscripts" \
        "Section: Test. a sub i plus b sub jk" \
        "$(normalize_text '\section{Test}
$a_i + b_{jk}$')"

    check "latex: Greek letters" \
        "alpha plus beta equals gamma" \
        "$(normalize_text '$\alpha + \beta = \gamma$')"

    check "latex: decorated symbols" \
        "x hat plus y bar plus vector z" \
        "$(normalize_text '$\hat{x} + \bar{y} + \vec{z}$')"

    check "latex: matrix" \
        "the matrix with rows: a, b; c, d" \
        "$(normalize_text '$\begin{pmatrix} a & b \\ c & d \end{pmatrix}$')"

    check "latex: matrix inside equation environment" \
        "The equation: A equals the matrix with rows: 1, 0; 0, 1." \
        "$(normalize_text '\begin{equation} A = \begin{pmatrix} 1 & 0 \\ 0 & 1 \end{pmatrix} \end{equation}')"

    check "latex: cases" \
        "cases: x, if x greater than or equal to 0; -x, otherwise" \
        "$(normalize_text '$\begin{cases} x & \text{if } x \geq 0 \\ -x & \text{otherwise} \end{cases}$')"

    check "latex: display equation announced" \
        "Section: Test. The equation: E equals m c squared." \
        "$(normalize_text '\section{Test}
\[ E = mc^2 \]')"

    check "latex: inline math not announced" \
        "Section: Test. where x squared plus 1 equals 0" \
        "$(normalize_text '\section{Test}
where $x^2 + 1 = 0$')"

    check "latex: relation operators" \
        "a less than or equal to b, c not equal to d" \
        "$(normalize_text '$a \leq b$, $c \neq d$')"

    check "latex: set notation" \
        "x in the reals" \
        "$(normalize_text '$x \in \mathbb{R}$')"

    check "latex: arrows" \
        "f: X to Y implies A" \
        "$(normalize_text '$f: X \to Y \Rightarrow A$')"

    check "latex: trig functions" \
        "sin squared x plus cos squared x equals 1" \
        "$(normalize_text '$\sin^2 x + \cos^2 x = 1$')"

    check "latex: binomial coefficient" \
        "n choose k" \
        "$(normalize_text '$\binom{n}{k}$')"

    check "latex: operatorname" \
        "div F equals 0" \
        "$(normalize_text '$\operatorname{div} F = 0$')"

    check "latex: dot notation (derivatives)" \
        "x dot plus y double dot" \
        "$(normalize_text '$\dot{x} + \ddot{y}$')"

    check "latex: underbrace" \
        "a plus b, that is c," \
        "$(normalize_text '$\underbrace{a + b}_{c}$')"

    check "latex: inverse and transpose" \
        "Section: Test. A inverse B transpose" \
        "$(normalize_text '\section{Test}
$A^{-1} B^{T}$')"

    # ── L4.5: Chemistry (mhchem) ──

    check "latex: \\ce{} simple formula" \
        "water" \
        "$(normalize_text '$\ce{H2O}$')"

    check "latex: \\ce{} reaction" \
        "carbon dioxide plus water to H2CO3" \
        "$(normalize_text '$\ce{CO2 + H2O -> H2CO3}$')"

    # ── L6: Residual cleanup ──

    check "latex: unknown commands stripped silently" \
        "The value x is large." \
        "$(normalize_text 'The \someunknowncommand{value} $x$ is \anothercmd large.')"

    check "latex: residual braces removed" \
        "Section: Test. hello world" \
        "$(normalize_text '\section{Test}
{hello} {world}')"

    check "latex: spacing commands removed from math" \
        "Section: Test. a plus b" \
        "$(normalize_text '\section{Test}
$a \, + \; b$')"

    check "latex: sizing commands removed from math" \
        "Section: Test. a over b" \
        "$(normalize_text '\section{Test}
$\left( \frac{a}{b} \right)$')"

    # ── Integration: partial selection (most common case) ──

    check "latex: paragraph with inline math" \
        "Section: Physics. We define the energy E equals m c squared where m is the mass and c is the speed of light." \
        "$(normalize_text '\section{Physics}
We define the energy $E = mc^2$ where $m$ is the mass and $c$ is the speed of light.')"

    check "latex: multi-paragraph with display math" \
        "Section: Math. Consider the integral. The equation: integral from 0 to 1 of x squared dx. This equals 1 over 3." \
        "$(normalize_text '\section{Math}
Consider the integral.
\[
\int_0^1 x^2 \, dx
\]
This equals $\frac{1}{3}$.')"

    # ── siunitx ──

    check "latex: SI plural (5 meters)" \
        "Section: Test. 5 meters" \
        "$(normalize_text '\section{Test}
\SI{5}{\meter}')"

    check "latex: SI singular (1 meter)" \
        "Section: Test. 1 meter" \
        "$(normalize_text '\section{Test}
\SI{1}{\meter}')"

    check "latex: SI compound (joules per mole per kelvin)" \
        "Section: Test. 8.314 joules per mole per kelvin" \
        "$(normalize_text '\section{Test}
\SI{8.314}{\joule\per\mole\per\kelvin}')"

    check "latex: SI multi-unit numerator (kilo gram meter)" \
        "Section: Test. 5 kilograms meters" \
        "$(normalize_text '\section{Test}
\SI{5}{\kilo\gram\meter}')"

    # ── Structural checks ──

    check "normalize.py: _is_latex function defined" \
        "yes" "$(grep -q '_is_latex' "$SCRIPT_DIR/normalize.py" && echo "yes" || echo "no")"

    check "normalize.py: _frontend_latex function defined" \
        "yes" "$(grep -q '_frontend_latex' "$SCRIPT_DIR/normalize.py" && echo "yes" || echo "no")"

else
    check "latex: normalize_text function not found" "yes" "no"
fi

# ── Markdown mode ────────────────────────────────────────────────

section "Markdown mode"

if type normalize_text &>/dev/null; then

    # ── Detection: Markdown vs plain text ──

    check "markdown: detect fenced code block" \
        "Code block omitted. Hello." \
        "$(normalize_text '```python
print("hi")
```
Hello.')"

    check "markdown: detect ATX heading + bold" \
        "Title: Introduction. This is important." \
        "$(normalize_text '# Introduction
This is **important**.')"

    check "markdown: plain text not detected as Markdown" \
        "Just a normal sentence." \
        "$(normalize_text 'Just a normal sentence.')"

    check "markdown: plain URL not misdetected as Markdown" \
        "See for details." \
        "$(normalize_text 'See https://example.com for details.')"

    # ── M1: YAML frontmatter + Obsidian comments ──

    check "markdown: YAML frontmatter stripped" \
        "Title: Introduction. Hello world." \
        "$(normalize_text '---
title: Introduction
date: 2024-01-01
tags: [test, demo]
---

# Introduction
Hello world.')"

    check "markdown: Obsidian comments stripped" \
        "Title: Test. Before. After." \
        "$(normalize_text '---
title: t
---

# Test
Before. %% This is a private comment %% After.')"

    # ── M2: Code blocks ──

    check "markdown: fenced code block omitted" \
        "Title: Test. Before. Code block omitted. After." \
        "$(normalize_text '---
title: t
---

# Test
Before.
```javascript
const x = 1;
console.log(x);
```
After.')"

    # ── M3: Headings ──

    check "markdown: H1 heading" \
        "Title: Introduction." \
        "$(normalize_text '---
title: t
---

# Introduction')"

    check "markdown: H2 heading" \
        "Section: Methods. We used X." \
        "$(normalize_text '---
title: t
---

## Methods
We used X.')"

    check "markdown: H3 heading" \
        "Subsection: Results. Data here." \
        "$(normalize_text '---
title: t
---

### Results
Data here.')"

    check "markdown: H4-H6 headings" \
        "Details. More info." \
        "$(normalize_text '---
title: t
---

#### Details
More info.')"

    # ── M4: Images ──

    check "markdown: image with alt text" \
        "Title: Test. Image: A nice plot." \
        "$(normalize_text '# Test
![A nice plot](image.png)')"

    check "markdown: image without alt text" \
        "Title: Test. Image." \
        "$(normalize_text '# Test
![](image.png)')"

    check "markdown: Obsidian image wikilink" \
        "Title: Test. Image." \
        "$(normalize_text '# Test
![[results.png]]')"

    # ── M5: Links + wikilinks ──

    check "markdown: markdown link" \
        "Title: Test. See the documentation for details." \
        "$(normalize_text '# Test
See the [documentation](https://example.com) for details.')"

    check "markdown: bare URL removed" \
        "Title: Test. See for details." \
        "$(normalize_text '---
title: t
---

# Test
See https://example.com for details.')"

    check "markdown: Obsidian wikilink" \
        "Title: Test. See My Note for details." \
        "$(normalize_text '# Test
See [[My Note]] for details.')"

    check "markdown: Obsidian wikilink with alias" \
        "Title: Test. See the note for details." \
        "$(normalize_text '# Test
See [[My Note|the note]] for details.')"

    # ── M6: Text formatting ──

    check "markdown: bold text" \
        "Title: Test. This is important." \
        "$(normalize_text '# Test
This is **important**.')"

    check "markdown: italic text (asterisks)" \
        "Title: Test. This is emphasized." \
        "$(normalize_text '---
title: t
---

# Test
This is *emphasized*.')"

    check "markdown: italic text (underscores)" \
        "Title: Test. This is emphasized." \
        "$(normalize_text '---
title: t
---

# Test
This is _emphasized_.')"

    check "markdown: italic does not corrupt star-lists" \
        "Title: Test. First item Second item" \
        "$(normalize_text '---
title: t
---

# Test
* First item
* Second item')"

    check "markdown: italic inside star-list preserved" \
        "Title: Test. Something emphasized here" \
        "$(normalize_text '---
title: t
---

# Test
* Something *emphasized* here')"

    check "markdown: underscores in technical identifiers preserved" \
        "Title: Test. The signal_to_noise_ratio and p_value are important." \
        "$(normalize_text '---
title: t
---

# Test
The signal_to_noise_ratio and p_value are important.')"

    check "markdown: strikethrough removed" \
        "Title: Test. This is old text." \
        "$(normalize_text '---
title: t
---

# Test
This is ~~old~~ text.')"

    check "markdown: inline code" \
        "Title: Test. Use the print function." \
        "$(normalize_text "# Test
Use the "'`'"print"'`'" function.")"

    check "markdown: inline code with dollar sign not treated as math" \
        "Title: Test. Compare x and y variables." \
        "$(normalize_text "# Test
Compare "'`$x$`'" and "'`$y$`'" variables.")"

    # ── M6b: Footnotes and tags ──

    check "markdown: inline footnote ref stripped" \
        "Title: Test. This is a claim." \
        "$(normalize_text '---
title: t
---

# Test
This is a claim[^1].')"

    check "markdown: footnote definition" \
        "Title: Test. (footnote: See Smith 2020 for details.)" \
        "$(normalize_text '---
title: t
---

# Test
[^1]: See Smith 2020 for details.')"

    check "markdown: Obsidian tag stripped" \
        "Title: Test. Important finding." \
        "$(normalize_text '---
title: t
---

# Test
Important finding. #research')"

    # ── M7: Math (reuse _math_to_speech) ──

    check "markdown: inline math dollar" \
        "Title: Test. The value x squared plus 1." \
        "$(normalize_text '---
title: t
---

# Test
The value $x^2 + 1$.')"

    check "markdown: display math" \
        "Title: Test. The equation: E equals m c squared." \
        "$(normalize_text '---
title: t
---

# Test
$$E = mc^2$$')"

    # ── M8: Block elements ──

    check "markdown: GFM table omitted" \
        "Title: Test. Before. Table omitted. After." \
        "$(normalize_text '---
title: t
---

# Test
Before.
| Name | Value |
|------|-------|
| a    | 1     |
| b    | 2     |
After.')"

    check "markdown: Obsidian callout" \
        "Title: Test. Note: Important. Pay attention to this." \
        "$(normalize_text '---
title: t
---

# Test
> [!note] Important
> Pay attention to this.')"

    check "markdown: blockquote" \
        "Title: Test. Quote: To be or not to be." \
        "$(normalize_text '# Test
> To be or not to be.')"

    check "markdown: unordered list" \
        "Title: Test. First item. Second item." \
        "$(normalize_text '# Test
- First item.
- Second item.')"

    check "markdown: ordered list" \
        "Title: Test. 1. First. 2. Second." \
        "$(normalize_text '# Test
1. First.
2. Second.')"

    check "markdown: horizontal rule" \
        $'Title: Test. Above.\n\nBelow.' \
        "$(normalize_text '---
title: t
---

# Test
Above.

---

Below.')"

    # ── M9: HTML tags stripped ──

    check "markdown: HTML tags stripped" \
        "Title: Test. Hello world." \
        "$(normalize_text '---
title: t
---

# Test
<div class="note">Hello</div> <em>world</em>.')"

    # ── M10: Cleanup ──

    check "markdown: paragraph breaks preserved" \
        $'Title: Test. First paragraph.\n\nSecond paragraph.' \
        "$(normalize_text '---
title: t
---

# Test
First paragraph.

Second paragraph.')"

    # ── Integration ──

    check "markdown: full Obsidian note" \
        $'Title: My Research Note.\n\nSection: Background.\n\nThe energy E equals m c squared is fundamental.\n\nSection: Results.\n\nOur data shows alpha equals 0.05.\n\nImage: Results plot.\n\nSee Methods for the full procedure.' \
        "$(normalize_text '---
title: My Research Note
tags: [physics, research]
---

# My Research Note

## Background

The energy $E = mc^2$ is fundamental.

## Results

Our data shows $\alpha = 0.05$.

![Results plot](results.png)

See [[Methods|Methods]] for the full procedure.')"

    # ── Structural checks ──

    check "normalize.py: _is_markdown function defined" \
        "yes" "$(grep -q '_is_markdown' "$SCRIPT_DIR/normalize.py" && echo "yes" || echo "no")"

    check "normalize.py: _frontend_markdown function defined" \
        "yes" "$(grep -q '_frontend_markdown' "$SCRIPT_DIR/normalize.py" && echo "yes" || echo "no")"

else
    check "markdown: normalize_text function not found" "yes" "no"
fi

# ── Back-end (cross-frontend) ────────────────────────────────────

section "Back-end (cross-frontend)"

if type normalize_text &>/dev/null; then

    # Wrappers that force detection to a specific front-end.
    latex_wrap() { printf '\\usepackage{amsmath}\n\\newcommand{\\z}{x}\n%s' "$1"; }
    md_wrap()    { printf -- '---\ntitle: t\n---\n\n# X\n%s' "$1"; }

    # Parametric back-end test: same input through PDF and Markdown front-ends.
    # LaTeX front-end skipped: it garbles Unicode characters that weren't in the
    # original LaTeX source. Only use for inputs without PDF-only artifacts.
    check_backend() {
        local desc="$1" expected="$2" input="$3"
        check "backend: $desc (PDF)"    "$expected" "$(normalize_text "$input")"
        local md_result
        md_result="$(normalize_text "$(md_wrap "$input")")"
        # Strip wrapper prefix "Title: X. " from MD result.
        md_result="${md_result#Title: X. }"
        check "backend: $desc (MD)"     "$expected" "$md_result"
    }

    # ── Wrapper validation: empty input ──

    check "backend: empty PDF"    "" "$(normalize_text '')"
    check "backend: empty LaTeX"  "" "$(normalize_text "$(latex_wrap '')")"
    check "backend: empty MD"     "Title: X." "$(normalize_text "$(md_wrap '')")"

    # Helper to produce Unicode strings (bash 3.2 lacks $'\u...' support).
    _u() { "$VENV_PYTHON" -c "import sys; sys.stdout.write('$1')"; }

    # ── Phase 0: Typographic normalization ──

    check_backend "smart double quotes" \
        '"hello"' \
        "$(_u '\u201chello\u201d')"

    check_backend "smart single quotes" \
        "'world'" \
        "$(_u '\u2018world\u2019')"

    check_backend "ellipsis" \
        "and then..." \
        "$(_u 'and then\u2026')"

    check_backend "Unicode minus to hyphen" \
        "x - y" \
        "$(_u 'x \u2212 y')"

    # ── Phase A: Chemicals ──

    check_backend "water formula" \
        "water" \
        "H2O"

    check_backend "carbon dioxide" \
        "carbon dioxide" \
        "CO2"

    check_backend "sodium chloride" \
        "sodium chloride" \
        "NaCl"

    # ── Phase B: Abbreviations ──

    check_backend "Figure abbreviation" \
        "Figure 1 shows the data." \
        "Fig. 1 shows the data."

    check_backend "Equation abbreviation" \
        "Equation 2 gives the result." \
        "Eq. 2 gives the result."

    check_backend "e.g. expansion" \
        "for example, X" \
        "e.g., X"

    check_backend "i.e. expansion" \
        "that is, Y" \
        "i.e., Y"

    check_backend "et al expansion" \
        "Smith et al found" \
        "Smith et al. found"

    # ── Phase B: Math operators ──

    check_backend "equals sign" \
        "x equals 5" \
        "x = 5"

    check_backend "percentage" \
        "95 percent" \
        "95%"

    # ── Phase B: Numeric ranges ──

    check_backend "en-dash range" \
        "5 to 10" \
        "$(_u '5\u201310')"

    # ── Phase C: Units ──

    check_backend "kilopascals" \
        "100 kilopascals" \
        "100 kPa"

    check_backend "nanometers" \
        "500 nanometers" \
        "500 nm"

    check_backend "degrees Celsius" \
        "25 degrees Celsius" \
        "$(_u '25\u00b0C')"

    check_backend "kilocalories" \
        "2000 kilocalories" \
        "2000 kcal"

    check_backend "denominator singular (per mole)" \
        "5 joules per mole" \
        "5 J/mol"

    check_backend "unit slash no false positive on s/he" \
        "s/he is here" \
        "s/he is here"

    # ── Phase C: Greek letters ──

    check_backend "alpha letter" \
        "The alpha value." \
        "$(_u 'The \u03b1 value.')"

    check_backend "alpha with tonos diacritic" \
        "The alpha value." \
        "$(_u 'The \u03ac value.')"

    check_backend "final sigma spoken as sigma" \
        "The sigma value." \
        "$(_u 'The \u03c2 value.')"

    check_backend "beta letter" \
        "The beta value." \
        "$(_u 'The \u03b2 value.')"

    # ── Phase C: Symbols ──

    check_backend "plus or minus" \
        "5 plus or minus 1" \
        "$(_u '5 \u00b1 1')"

    check_backend "times symbol" \
        "3 times 4" \
        "$(_u '3 \u00d7 4')"

    check_backend "infinity" \
        "to infinity" \
        "$(_u 'to \u221e')"

    # ── Edge cases: no false positives in detection ──

    check "detection: plain English" \
        "The quick brown fox jumped over the lazy dog." \
        "$(normalize_text 'The quick brown fox jumped over the lazy dog.')"

    check "detection: web page text" \
        "Welcome to our website. Click here to learn more." \
        "$(normalize_text 'Welcome to our website. Click here to learn more.')"

    check "detection: number with hash not expanded" \
        "Issue #42 is important." \
        "$(normalize_text 'Issue #42 is important.')"

    # ── Regression: = double-expansion through LaTeX ──
    # Both inline math = and prose = should each produce exactly one "equals".
    check "latex: no double-expansion of equals" \
        "Section: Test. The value x equals 5. where a equals b" \
        "$(normalize_text '\section{Test}
The value $x = 5$.
where a = b')"

    # ── LaTeX special chars survive L4-L6 pipeline ──
    check "latex: ampersand survives pipeline" \
        "Section: Test. AT&T costs 5 dollars." \
        "$(normalize_text '\section{Test}
AT\&T costs \$5.')"

    # ── Python normalization path actually works (not just sed fallback) ──
    # The sed fallback only does hyphen-rejoining; it cannot expand abbreviations.
    # If Fig. -> Figure, the Python path is working.
    check "normalize: Python path active (not sed fallback)" \
        "Figure 1 shows results." \
        "$(normalize_text 'Fig. 1 shows results.')"

else
    check "backend: normalize_text function not found" "yes" "no"
fi

# ── TTS AI cleanup removed ───────────────────────────────────────

section "TTS AI cleanup removed"

# Quoth.swift: no TTS LLM config/lifecycle/menu wiring
for _sym in LLM_CLEANUP LLM_BACKEND LLM_MODEL OLLAMA_HOST OLLAMA_MODEL \
            llmCleanup llmBackend llmDaemonProcess startLLMDaemon stopLLMDaemon \
            updateLLMDaemon needsLLMDaemon llmServerPath toggleLLMCleanup \
            llm_clean.py llm_server.py; do
    if grep -q "$_sym" "$SETTINGS_SWIFT"; then _found="yes"; else _found="no"; fi
    check "Swift: no $_sym (TTS AI cleanup removed)" "no" "$_found"
done
check "Swift: no TTS AI Cleanup menu title" \
    "no" "$(grep -q 'title:  "AI Cleanup"\|title: "AI Cleanup"' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: Dictation AI Cleanup remains" \
    "yes" "$(grep -q 'Dictation AI Cleanup' "$SETTINGS_SWIFT" && grep -q 'toggleSTTLLMCleanup' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: STT_AI_CLEANUP config remains" \
    "yes" "$(grep -q 'case "STT_AI_CLEANUP"' "$SETTINGS_SWIFT" && grep -q 'STT_AI_CLEANUP=' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: STT_CLEANUP_MODEL config remains" \
    "yes" "$(grep -q 'STT_CLEANUP_MODEL' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: stt_server llm_clean command wiring remains" \
    "yes" "$(grep -q '"cmd": "llm_clean"' "$SETTINGS_SWIFT" && echo yes || echo no)"

# speak.sh: no TTS LLM block
for _sym in LLM_CLEANUP LLM_BACKEND LLM_MODEL OLLAMA_HOST OLLAMA_MODEL \
            LLM_SOCK LLM_LOG llm_clean_text llm_daemon_request start_llm_daemon \
            llm_clean.py llm_server.py _ENV_LLM; do
    if grep -q "$_sym" "$SPEAK_SH"; then _found="yes"; else _found="no"; fi
    check "speak.sh: no $_sym (TTS AI cleanup removed)" "no" "$_found"
done

# install-local.sh: no TTS LLM config; still installs mlx-lm + optional STT cleanup prefetch
check "install-local.sh: no LLM_CLEANUP config default" \
    "no" "$(grep -qE '^LLM_CLEANUP=' "$SCRIPT_DIR/install-local.sh" && echo yes || echo no)"
check "install-local.sh: no LLM_BACKEND config default" \
    "no" "$(grep -qE '^LLM_BACKEND=' "$SCRIPT_DIR/install-local.sh" && echo yes || echo no)"
check "install-local.sh: no LLM_CLEANUP/LLM_BACKEND config values" \
    "no" "$(grep -q 'LLM_CLEANUP="off"\|LLM_BACKEND="local"' "$SCRIPT_DIR/install-local.sh" && echo yes || echo no)"
check "install-local.sh: still installs mlx-lm" \
    "yes" "$(grep -q 'install mlx-lm' "$SCRIPT_DIR/install-local.sh" && echo yes || echo no)"
check "install-local.sh: no OLLAMA_HOST/OLLAMA_MODEL wiring" \
    "no" "$(grep -v 'TTS_BACKEND=\*' "$SCRIPT_DIR/install-local.sh" | grep -q 'OLLAMA_HOST\|OLLAMA_MODEL' && echo yes || echo no)"
check "install-local.sh: no llm_clean.py/llm_server.py reference" \
    "no" "$(grep -q 'llm_clean\.py\|llm_server\.py' "$SCRIPT_DIR/install-local.sh" && echo yes || echo no)"

# install.command: no llm copies/config wiring
check "install.command: does not copy llm_clean.py" \
    "no" "$(grep -q 'cp -f.*llm_clean\.py' "$SCRIPT_DIR/install.command" && echo yes || echo no)"
check "install.command: does not copy llm_server.py" \
    "no" "$(grep -q 'cp -f.*llm_server\.py' "$SCRIPT_DIR/install.command" && echo yes || echo no)"
check "install.command: no LLM_CLEANUP/LLM_BACKEND default values" \
    "no" "$(grep -q 'LLM_CLEANUP="off"\|LLM_BACKEND="local"' "$SCRIPT_DIR/install.command" && echo yes || echo no)"
check "install.command: no llm_server daemon wiring" \
    "no" "$(grep -q 'llm_server\.py\|llm_clean\.py' "$SCRIPT_DIR/install.command" && echo yes || echo no)"

# build-dmg.sh / uninstall.command: no llm file wiring
check "build-dmg.sh: does not bundle llm_clean.py/llm_server.py" \
    "no" "$(grep -q 'llm_clean\.py\|llm_server\.py' "$SCRIPT_DIR/build-dmg.sh" && echo yes || echo no)"
check "build-dmg.sh: still bundles stt_server.py/stt_clean.py" \
    "yes" "$(grep -q 'stt_server\.py' "$SCRIPT_DIR/build-dmg.sh" && grep -q 'stt_clean\.py' "$SCRIPT_DIR/build-dmg.sh" && echo yes || echo no)"
check "uninstall.command: does not remove llm_clean.py/llm_server.py" \
    "no" "$(grep -q 'llm_clean\.py\|llm_server\.py' "$SCRIPT_DIR/uninstall.command" && echo yes || echo no)"
check "uninstall.command: still removes stt_server.py/stt_clean.py" \
    "yes" "$(grep -q 'rm -f.*stt_server\.py' "$SCRIPT_DIR/uninstall.command" && grep -q 'rm -f.*stt_clean\.py' "$SCRIPT_DIR/uninstall.command" && echo yes || echo no)"

# ── Hotkey + UI fixes ────────────────────────────────────────────
section "hotkey and ui"

check "ui: local speeds include 1.1x" "yes" \
    "$(grep -A1 'localSpeedSteps' "$SETTINGS_SWIFT" | grep -q '1.1×' && echo yes || echo no)"
check "ui: local speeds include 0.9x" "yes" \
    "$(grep -A1 'localSpeedSteps' "$SETTINGS_SWIFT" | grep -q '0.9×' && echo yes || echo no)"
check "tts: Kokoro SineGen broadcast-crash fix present" "yes" \
    "$(grep -q '_quoth_len_fix' "$SCRIPT_DIR/tts_server.py" && echo yes || echo no)"
check "ui: menu has a Stop Speaking item" "yes" \
    "$(grep -q 'Stop Speaking' "$SETTINGS_SWIFT" && grep -q 'stopSpeakingFromMenu' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "dist: build-dmg.sh builds a signed DMG" "yes" \
    "$(grep -q 'hdiutil create' "$SCRIPT_DIR/build-dmg.sh" && grep -q 'codesign' "$SCRIPT_DIR/build-dmg.sh" && echo yes || echo no)"
check "dist: app self-deploys bundled scripts on first run" "yes" \
    "$(grep -q 'deployBundledScripts' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "dist: optional dictation cleanup model prefetch is opt-in" "yes" \
    "$(grep -q 'QUOTH_PREFETCH_STT_CLEANUP' "$SCRIPT_DIR/install-local.sh" && echo yes || echo no)"
check "install: resets Accessibility on (re)install" "yes" \
    "$(grep -q 'tccutil reset Accessibility com.quoth.app' "$SCRIPT_DIR/install.command" && echo yes || echo no)"
check "install: mentions models download on demand" "yes" \
    "$(grep -q 'download on demand' "$SCRIPT_DIR/install.command" && echo yes || echo no)"
check "install: welcome/spin says ~350 MB local TTS (not ~3 GB)" "yes" \
    "$(grep -q '~350 MB' "$SCRIPT_DIR/install.command" && ! grep -q '~3 GB' "$SCRIPT_DIR/install.command" && echo yes || echo no)"
check "install: signs with a stable self-signed identity" "yes" \
    "$(grep -q 'add-trusted-cert' "$SCRIPT_DIR/install.command" && grep -q 'Quoth Code Signing' "$SCRIPT_DIR/install.command" && echo yes || echo no)"
check "install: Accessibility reset is conditional on cert creation" "yes" \
    "$(grep -q '_cert_created' "$SCRIPT_DIR/install.command" && echo yes || echo no)"

section "voice mixer"

check "mixer: daemon has weighted-blend patch" "yes" \
    "$(grep -q '_patch_voice_blend' "$SCRIPT_DIR/tts_server.py" && echo yes || echo no)"
check "mixer: blend patch applied at model load" "yes" \
    "$(grep -A8 'def load_tts_model' "$SCRIPT_DIR/tts_server.py" | grep -q 'apply_patches()' && echo yes || echo no)"
check "mixer: apply_patches includes the blend patch" "yes" \
    "$(grep -A12 'def apply_patches' "$SCRIPT_DIR/tts_server.py" | grep -q '_patch_voice_blend()' && echo yes || echo no)"
check "mixer: Swift has the Voice Mixer panel" "yes" \
    "$(grep -q 'class VoiceMixerController' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "mixer: menu opens the mixer" "yes" \
    "$(grep -q 'Voice Mixer' "$SETTINGS_SWIFT" && grep -q 'openVoiceMixer' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "mixer: blend spec parse/summary helpers present" "yes" \
    "$(grep -q 'func parseBlendSpec' "$SETTINGS_SWIFT" && grep -q 'func blendSummary' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "mixer: preview drives local voice override" "yes" \
    "$(grep -A6 'onPreview:' "$SETTINGS_SWIFT" | grep -q '"LOCAL_VOICE": spec' \
       && grep -A6 'onPreview:' "$SETTINGS_SWIFT" | grep -q '"QUOTH_PREVIEW": "1"' && echo yes || echo no)"
check "mixer: runSpeak accepts an env override" "yes" \
    "$(grep -q 'runSpeak(withText.*extraEnv' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "mixer: speak.sh honors a LOCAL_VOICE blend override" "yes" \
    "$(grep -q '_ENV_LOCAL_VOICE' "$SCRIPT_DIR/speak.sh" && echo yes || echo no)"
check "mixer: preview keeps off the real resume state" "yes" \
    "$(grep -q 'QUOTH_PREVIEW' "$SCRIPT_DIR/speak.sh" && grep -q 'quoth_preview_text' "$SCRIPT_DIR/speak.sh" && echo yes || echo no)"

# ── STT cleanup (stt_clean.py) ───────────────────────────────────

section "stt_clean functional"

STT_CLEAN_PY="$SCRIPT_DIR/stt_clean.py"

check "stt_clean.py exists" "yes" "$([ -f "$STT_CLEAN_PY" ] && echo yes || echo no)"
check "stt_clean.py compiles" "0" "$("$VENV_PYTHON" -m py_compile "$STT_CLEAN_PY" 2>/dev/null; echo $?)"
check "stt_clean.py defines remove_fillers" "yes" "$(grep -q '^def remove_fillers' "$STT_CLEAN_PY" && echo yes || echo no)"
check "stt_clean.py defines DICTATION_SYSTEM_PROMPT" "yes" "$(grep -q '^DICTATION_SYSTEM_PROMPT' "$STT_CLEAN_PY" && echo yes || echo no)"
check "stt_clean.py defines sanity_ok_dictation" "yes" "$(grep -q '^def sanity_ok_dictation' "$STT_CLEAN_PY" && echo yes || echo no)"
check "stt_clean.py defines clean_dictation" "yes" "$(grep -q '^def clean_dictation' "$STT_CLEAN_PY" && echo yes || echo no)"
check "stt_clean.py default cleanup model gemma-3-12b-it-qat-4bit" "yes" \
    "$(grep -qE '(DEFAULT_MODEL|DEFAULT_CLEANUP_MODEL|STT_CLEANUP_MODEL)[[:space:]]*=[[:space:]]*"mlx-community/gemma-3-12b-it-qat-4bit"' "$STT_CLEAN_PY" && echo yes || echo no)"
check "stt_clean.py DICTATION_SYSTEM_PROMPT mentions <transcript>" "yes" "$(grep -q '<transcript>' "$STT_CLEAN_PY" && echo yes || echo no)"
check "stt_clean.py DICTATION_SYSTEM_PROMPT mentions <vocab>" "yes" "$(grep -q '<vocab>' "$STT_CLEAN_PY" && echo yes || echo no)"
check "stt_clean.py DICTATION_SYSTEM_PROMPT has sentence-capitalization rule" "yes" "$(grep -qi 'capitaliz' "$STT_CLEAN_PY" && echo yes || echo no)"
check "stt_clean.py DICTATION_SYSTEM_PROMPT has Alex/Jordan correction example" "yes" \
    "$(grep -q 'Alex' "$STT_CLEAN_PY" && grep -q 'Jordan' "$STT_CLEAN_PY" && echo yes || echo no)"

_STT_DRIVER=$(mktemp "${TMPDIR:-/tmp}/quoth_stt_clean_XXXXXXXXXX")
cat > "$_STT_DRIVER" << 'PYEOF'
import re, sys
try:
    import stt_clean as S
except Exception as e:
    print("IMPORT_ERROR:" + type(e).__name__)
    sys.exit(0)
case = sys.argv[1]
def ok(b): return "yes" if b else "no"
try:
    if case == "filler_heavy":
        out = S.remove_fillers("Um, I think, uh, we should go.")
        print(ok(not re.search(r"\bum\b", out, re.I) and not re.search(r"\buh\b", out, re.I)
                 and "i think" in out.lower() and "we should go" in out.lower()))
    elif case == "leading_capitalized":
        out = S.remove_fillers("Um, hello there.")
        print(ok(out == "Hello there."))
    elif case == "stutter_repeated":
        out = S.remove_fillers("the the cat sat on the mat")
        print(ok(out == "the cat sat on the mat"))
    elif case == "repeated_i":
        out = S.remove_fillers("I I need to go.")
        print(ok(out == "I need to go."))
    elif case == "dash_stutter":
        out = S.remove_fillers("I—I don't know.")
        print(ok(not re.search(r"i\s*[—-]\s*i", out, re.I) and "don't know" in out.lower()))
    elif case == "empty":
        print(ok(S.remove_fillers("") == ""))
    elif case == "whitespace":
        print(ok(S.remove_fillers("   \n\t ").strip() == ""))
    elif case == "clean_unchanged":
        s = "The quick brown fox jumps over the lazy dog."
        print(ok(S.remove_fillers(s) == s))
    elif case == "numbers_negations":
        out = S.remove_fillers("I have 3 apples and I don't want 5.")
        print(ok("3" in out and "5" in out and re.search(r"don'?t|do not", out, re.I) and "apples" in out))
    elif case == "idempotent":
        x = "Um, the the cat, uh, sat down."
        r1 = S.remove_fillers(x)
        r2 = S.remove_fillers(r1)
        print(ok(r1 == r2))
    elif case == "sanity_accept_faithful":
        print(str(S.sanity_ok_dictation("Um, the meeting is at three, uh, on Thursday.", "The meeting is at three on Thursday.")))
    elif case == "sanity_accept_faithful2":
        print(str(S.sanity_ok_dictation("Do not send 5 files to Jordan.", "Do not send 5 files to Jordan.")))
    elif case == "sanity_reject_empty":
        print(str(S.sanity_ok_dictation("The meeting is at three.", "")))
    elif case == "sanity_reject_grown":
        orig = "Hello world."
        grown = "Hello world. " + ("This adds a lot of extra content that was never spoken. " * 20)
        print(str(S.sanity_ok_dictation(orig, grown)))
    elif case == "sanity_reject_refusal":
        print(str(S.sanity_ok_dictation("Tell me about cats and dogs.", "I'm sorry, I can't help with that request.")))
    elif case == "sanity_reject_duplicated":
        print(str(S.sanity_ok_dictation("Send the report to Jordan.", "Send the report to Jordan. Send the report to Jordan.")))
    elif case == "sanity_reject_dropped_number":
        print(str(S.sanity_ok_dictation("The budget is 24000 dollars.", "The budget is dollars.")))
    elif case == "sanity_reject_dropped_negation":
        print(str(S.sanity_ok_dictation("Do not send the report to Jordan.", "Send the report to Jordan.")))
    else:
        print("UNKNOWN_CASE")
except Exception as e:
    print("ERROR:" + type(e).__name__)
PYEOF

_stt_run() {
    PYTHONPATH="$SCRIPT_DIR" "$VENV_PYTHON" "$_STT_DRIVER" "$1" 2>/dev/null || echo "__PY_FAILED__"
}

check "remove_fillers: removes filler-heavy um/uh" "yes" "$(_stt_run filler_heavy)"
check "remove_fillers: capitalizes after leading filler" "yes" "$(_stt_run leading_capitalized)"
check "remove_fillers: collapses repeated word (the the)" "yes" "$(_stt_run stutter_repeated)"
check "remove_fillers: collapses stutter (I I)" "yes" "$(_stt_run repeated_i)"
check "remove_fillers: collapses dash stutter" "yes" "$(_stt_run dash_stutter)"
check "remove_fillers: empty string" "yes" "$(_stt_run empty)"
check "remove_fillers: whitespace-only" "yes" "$(_stt_run whitespace)"
check "remove_fillers: clean text unchanged" "yes" "$(_stt_run clean_unchanged)"
check "remove_fillers: numbers and negations preserved" "yes" "$(_stt_run numbers_negations)"
check "remove_fillers: idempotent" "yes" "$(_stt_run idempotent)"

check "sanity_ok_dictation accepts faithful clean" "True" "$(_stt_run sanity_accept_faithful)"
check "sanity_ok_dictation accepts faithful clean (numbers/negation)" "True" "$(_stt_run sanity_accept_faithful2)"
check "sanity_ok_dictation rejects empty" "False" "$(_stt_run sanity_reject_empty)"
check "sanity_ok_dictation rejects grown output" "False" "$(_stt_run sanity_reject_grown)"
check "sanity_ok_dictation rejects refusal/meta" "False" "$(_stt_run sanity_reject_refusal)"
check "sanity_ok_dictation rejects duplicated output" "False" "$(_stt_run sanity_reject_duplicated)"
check "sanity_ok_dictation rejects dropped number" "False" "$(_stt_run sanity_reject_dropped_number)"
check "sanity_ok_dictation rejects dropped negation" "False" "$(_stt_run sanity_reject_dropped_negation)"

rm -f "$_STT_DRIVER"

# ── STT server (stt_server.py) ───────────────────────────────────

section "stt_server structure"

STT_SERVER_PY="$SCRIPT_DIR/stt_server.py"

check "stt_server.py exists" "yes" "$([ -f "$STT_SERVER_PY" ] && echo yes || echo no)"
check "stt_server.py compiles" "0" "$("$VENV_PYTHON" -m py_compile "$STT_SERVER_PY" 2>/dev/null; echo $?)"
check "stt_server.py: flock prevents multiple daemons" "yes" "$(grep -q 'fcntl.flock' "$STT_SERVER_PY" && echo yes || echo no)"
check "stt_server.py: Unix socket (AF_UNIX)" "yes" "$(grep -q 'AF_UNIX' "$STT_SERVER_PY" && echo yes || echo no)"
check "stt_server.py: --managed mode support" "yes" "$(grep -q '\-\-managed' "$STT_SERVER_PY" && echo yes || echo no)"
check "stt_server.py: parent watchdog" "yes" "$(grep -q 'parent_watchdog' "$STT_SERVER_PY" && echo yes || echo no)"
check "stt_server.py: idle timeout" "yes" "$(grep -q 'IDLE_TIMEOUT' "$STT_SERVER_PY" && echo yes || echo no)"
check "stt_server.py: SIGTERM handling" "yes" "$(grep -q 'SIGTERM' "$STT_SERVER_PY" && echo yes || echo no)"
check "stt_server.py: threaded clients" "yes" "$(grep -q 'threading.Thread' "$STT_SERVER_PY" && echo yes || echo no)"
check "stt_server.py: decode lock" "yes" "$(grep -q 'threading.Lock' "$STT_SERVER_PY" && echo yes || echo no)"

for _cmd in start audio partial stop cancel llm_clean clean; do
    check "stt_server.py: protocol command $_cmd" \
        "yes" "$(grep -q "\"$_cmd\"" "$STT_SERVER_PY" && echo yes || echo no)"
done

for _model in parakeet-v3 parakeet-v2 whisper-large-v3 whisper-large-v3-turbo; do
    check "stt_server.py: model registry has $_model" \
        "yes" "$(grep -q "\"$_model\"" "$STT_SERVER_PY" && echo yes || echo no)"
done

_STT_REG_OK=$(PYTHONPATH="$SCRIPT_DIR" "$VENV_PYTHON" - "$STT_SERVER_PY" << 'PYEOF' 2>/dev/null
import re, sys
try:
    src = open(sys.argv[1]).read()
except Exception:
    print("no"); sys.exit(0)
keys = ["parakeet-v3", "parakeet-v2", "whisper-large-v3", "whisper-large-v3-turbo"]
ok = True
for k in keys:
    if not re.search(rf'"{re.escape(k)}"\s*:\s*"[^"]*mlx-community/[^"]+"', src):
        ok = False
print("yes" if ok else "no")
PYEOF
)
check "stt_server.py: model registry maps keys to mlx-community repos" "yes" "$_STT_REG_OK"
check "stt_server.py: parakeet-v3 maps to mlx-community/parakeet-tdt-0.6b-v3" \
    "yes" "$(grep -q 'mlx-community/parakeet-tdt-0\.6b-v3' "$STT_SERVER_PY" && echo yes || echo no)"

check "stt_server.py: socket path stt.sock" "yes" "$(grep -q 'stt\.sock' "$STT_SERVER_PY" && echo yes || echo no)"
check "stt_server.py: PID path stt_server.pid" "yes" "$(grep -q 'stt_server\.pid' "$STT_SERVER_PY" && echo yes || echo no)"
check "stt_server.py: lock path stt_server.lock" "yes" "$(grep -q 'stt_server\.lock' "$STT_SERVER_PY" && echo yes || echo no)"
check "stt_server.py: log path stt.log" "yes" "$(grep -q 'stt\.log' "$STT_SERVER_PY" && echo yes || echo no)"

# ── Dictation (Quoth.swift + packaging) ──────────────────────────

section "Dictation (Quoth.swift)"

check "Swift: DictationPanel class exists" \
    "yes" "$(grep -q 'final class DictationPanel' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: DictationPanel canBecomeKey = true" \
    "yes" "$(awk '/^final class DictationPanel:/,/^}/' "$SETTINGS_SWIFT" | grep -q 'override var canBecomeKey: Bool { true }' && echo yes || echo no)"
check "Swift: DictationPanelController uses .nonactivatingPanel" \
    "yes" "$(grep -q '\.nonactivatingPanel' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: DictationTextView class exists" \
    "yes" "$(grep -q 'final class DictationTextView' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: DictationTextView handles Return (keyCode 36)" \
    "yes" "$(awk '/final class DictationTextView/,/^}/' "$SETTINGS_SWIFT" | grep -q 'event.keyCode == 36' && echo yes || echo no)"
check "Swift: DictationTextView Option+Return -> copy only" \
    "yes" "$(awk '/final class DictationTextView/,/^}/' "$SETTINGS_SWIFT" | grep -q 'mods == \.option.*onReturn?(true)' && echo yes || echo no)"
check "Swift: DictationTextView Return -> paste" \
    "yes" "$(awk '/final class DictationTextView/,/^}/' "$SETTINGS_SWIFT" | grep -q 'mods.isEmpty.*onReturn?(false)' && echo yes || echo no)"
check "Swift: DictationTextView Esc (keyCode 53) -> onEscape" \
    "yes" "$(awk '/final class DictationTextView/,/^}/' "$SETTINGS_SWIFT" | grep -q 'event.keyCode == 53' && awk '/final class DictationTextView/,/^}/' "$SETTINGS_SWIFT" | grep -q 'onEscape?()' && echo yes || echo no)"
check "Swift: PasteboardPromise conforms to NSPasteboardItemDataProvider" \
    "yes" "$(grep -q 'final class PasteboardPromise: NSObject, NSPasteboardItemDataProvider' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: PasteboardPromise provides string and fires onRead" \
    "yes" "$(awk '/final class PasteboardPromise/,/^}/' "$SETTINGS_SWIFT" | grep -q 'setString(text, forType: type)' && awk '/final class PasteboardPromise/,/^}/' "$SETTINGS_SWIFT" | grep -q 'onRead?()' && echo yes || echo no)"
check "Swift: DictationRecorder uses AVAudioEngine" \
    "yes" "$(grep -q 'final class DictationRecorder' "$SETTINGS_SWIFT" && grep -q 'AVAudioEngine' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: DictationRecorder installs input tap and emits mono float32" \
    "yes" "$(awk '/final class DictationRecorder/,/^}/' "$SETTINGS_SWIFT" | grep -q 'installTap' && awk '/final class DictationRecorder/,/^}/' "$SETTINGS_SWIFT" | grep -q 'monoFloat32' && echo yes || echo no)"
check "Swift: DictationRecorder requests mic permission via AVCaptureDevice" \
    "yes" "$(grep -q 'AVCaptureDevice.requestAccess(for: .audio)' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: STTSocket class exists" \
    "yes" "$(grep -q 'final class STTSocket' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: STTSocket path ~/.local/share/quoth/stt.sock" \
    "yes" "$(grep -q '\.local/share/quoth/stt.sock' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: STTSocket uses AF_UNIX socket" \
    "yes" "$(grep -q 'socket(AF_UNIX, SOCK_STREAM, 0)' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: DictationPanelController spawns stt_server.py --managed" \
    "yes" "$(awk '/func spawnDaemonIfNeeded/,/^    }/' "$SETTINGS_SWIFT" | grep -q '\"--managed\"' && echo yes || echo no)"
check "Swift: DictationPanelController captures frontmost app as target" \
    "yes" "$(grep -q 'NSWorkspace.shared.frontmostApplication' "$SETTINGS_SWIFT" && grep -q 'targetApp = front' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: paste re-activates target app" \
    "yes" "$(grep -q 'target.activate' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: paste snapshots pasteboard before writing" \
    "yes" "$(grep -q 'savedPasteboard = pb.pasteboardItems' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: paste restores saved clipboard after read receipt" \
    "yes" "$(grep -q 'pb.writeObjects(saved)' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: paste has unread timeout fallback" \
    "yes" "$(grep -q 'deadline: .now() + 1.5' "$SETTINGS_SWIFT" && grep -q 'transcript left on the clipboard' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: paste writes transient/concealed/autogenerated markers" \
    "yes" "$(grep -q 'org.nspasteboard.TransientType' "$SETTINGS_SWIFT" && grep -q 'org.nspasteboard.ConcealedType' "$SETTINGS_SWIFT" && grep -q 'org.nspasteboard.AutoGeneratedType' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: paste synthesizes Cmd+V" \
    "yes" "$(grep -q 'virtualKey: 9' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: dictation stops TTS before recording" \
    "yes" "$(awk '/func showDictationPanel/,/^    }/' "$SETTINGS_SWIFT" | grep -q 'stopSpeaking' && awk '/func showDictationPanel/,/^    }/' "$SETTINGS_SWIFT" | grep -q 'startRecording' && echo yes || echo no)"
check "Swift: dictation hotkey keycode 39" \
    "yes" "$(grep -q 'kDictateKeyCode: Int64 = 39' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: event tap mask includes keyDown and keyUp" \
    "yes" "$(grep -q 'CGEventMask(1 << CGEventType.keyDown.rawValue)' "$SETTINGS_SWIFT" && grep -q 'CGEventMask(1 << CGEventType.keyUp.rawValue)' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: event tap handles keyUp events" \
    "yes" "$(grep -q 'guard type == .keyDown || type == .keyUp' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: dictate keyDown ignores autorepeat" \
    "yes" "$(grep -q 'keyboardEventAutorepeat.*== 0' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: dictate keyUp stops recording" \
    "yes" "$(grep -q 'handleDictateKeyUp' "$SETTINGS_SWIFT" && grep -q 'finishRecording' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: menu has Dictate item" \
    "yes" "$(grep -q 'Dictate\\u{2026}' "$SETTINGS_SWIFT" && grep -q 'openDictationPanel' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: menu has Dictation submenu" \
    "yes" "$(grep -q 'submenuItem("Dictation"' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: dictation menu has model/language/cleanup handlers" \
    "yes" "$(grep -q 'pickSTTModel' "$SETTINGS_SWIFT" && grep -q 'pickSTTLanguage' "$SETTINGS_SWIFT" && grep -q 'toggleSTTCleanup' "$SETTINGS_SWIFT" && grep -q 'toggleSTTLLMCleanup' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Swift: applicationWillTerminate shuts down dictation" \
    "yes" "$(awk '/applicationWillTerminate/,/^    }/' "$SETTINGS_SWIFT" | grep -q 'dictationController?.shutdown' && echo yes || echo no)"
check "Swift: deployBundledScripts lists stt_server.py and stt_clean.py" \
    "yes" "$(awk '/func deployBundledScripts/,/^    }/' "$SETTINGS_SWIFT" | grep -q 'stt_server.py' && awk '/func deployBundledScripts/,/^    }/' "$SETTINGS_SWIFT" | grep -q 'stt_clean.py' && echo yes || echo no)"
check "Swift: accessibility warning mentions dictation hotkey" \
    "yes" "$(grep -q 'Enable Accessibility for' "$SETTINGS_SWIFT" && grep -q "⌥⇧'" "$SETTINGS_SWIFT" && echo yes || echo no)"
# ── Packaging + docs ─────────────────────────────────────────────

section "Packaging and docs (local-only + dictation)"

check "build-dmg.sh bundles stt_server.py and stt_clean.py" \
    "yes" "$(grep -q 'stt_server.py' "$SCRIPT_DIR/build-dmg.sh" && grep -q 'stt_clean.py' "$SCRIPT_DIR/build-dmg.sh" && echo yes || echo no)"
check "build-dmg.sh does not bundle llm_clean.py or llm_server.py" \
    "no" "$(grep -q 'llm_clean\.py\|llm_server\.py' "$SCRIPT_DIR/build-dmg.sh" && echo yes || echo no)"
check "build-dmg.sh Info.plist has NSMicrophoneUsageDescription" \
    "yes" "$(grep -q 'NSMicrophoneUsageDescription' "$SCRIPT_DIR/build-dmg.sh" && echo yes || echo no)"
check "build-dmg.sh mic description mentions dictation" \
    "yes" "$(grep -q 'transcribe dictation' "$SCRIPT_DIR/build-dmg.sh" && echo yes || echo no)"
check "install.command Info.plist has NSMicrophoneUsageDescription" \
    "yes" "$(grep -q 'NSMicrophoneUsageDescription' "$SCRIPT_DIR/install.command" && echo yes || echo no)"

check "install-local.sh prefetch default model is gemma-3-12b-it-qat-4bit" \
    "yes" "$(grep -q 'gemma-3-12b-it-qat-4bit' "$SCRIPT_DIR/install-local.sh" && echo yes || echo no)"
check "install-local.sh prefetch message says ~7.5 GB" \
    "yes" "$(grep -q '~7.5 GB' "$SCRIPT_DIR/install-local.sh" && echo yes || echo no)"
check "install-local.sh still installs mlx-lm for dictation cleanup" \
    "yes" "$(grep -q 'install mlx-lm' "$SCRIPT_DIR/install-local.sh" && echo yes || echo no)"
check "install-local.sh prefetch is opt-in via QUOTH_PREFETCH_STT_CLEANUP" \
    "yes" "$(grep -q 'QUOTH_PREFETCH_STT_CLEANUP' "$SCRIPT_DIR/install-local.sh" && echo yes || echo no)"
check "install-local.sh prefetch uses STT_CLEANUP_MODEL default gemma" \
    "yes" "$(grep -q 'STT_CLEANUP_MODEL_ID="${STT_CLEANUP_MODEL:-mlx-community/gemma-3-12b-it-qat-4bit}"' "$SCRIPT_DIR/install-local.sh" && echo yes || echo no)"

for _doc in README.md PRINCIPLES.md docs/index.html CARD.md; do
    check "docs: $_doc has no ElevenLabs mention" \
        "no" "$(grep -qi 'elevenlabs' "$SCRIPT_DIR/$_doc" && echo yes || echo no)"
done
check "CHANGELOG Unreleased records ElevenLabs removal" \
    "yes" "$(awk '/^## Unreleased/,/^## v1.2.0/' "$SCRIPT_DIR/CHANGELOG.md" | grep -qi 'ElevenLabs' && echo yes || echo no)"
check "README uninstall list includes stt_server.py and stt_clean.py" \
    "yes" "$(grep -q 'stt_server.py' "$SCRIPT_DIR/README.md" && grep -q 'stt_clean.py' "$SCRIPT_DIR/README.md" && echo yes || echo no)"
check "README uninstall list excludes llm_clean.py/llm_server.py" \
    "no" "$(grep -q 'llm_clean\.py\|llm_server\.py' "$SCRIPT_DIR/README.md" && echo yes || echo no)"
check "README documents Microphone permission" \
    "yes" "$(grep -qi 'Microphone' "$SCRIPT_DIR/README.md" && echo yes || echo no)"

# TTS AI cleanup removed from docs (Dictation AI Cleanup remains)
for _doc in README.md PRINCIPLES.md docs/index.html; do
    for _tok in LLM_CLEANUP LLM_BACKEND LLM_MODEL OLLAMA_HOST OLLAMA_MODEL llm_clean.py llm_server.py QUOTH_PREFETCH_LLM; do
        check "docs: $_doc has no $_tok" \
            "no" "$(grep -q "$_tok" "$SCRIPT_DIR/$_doc" && echo yes || echo no)"
    done
done
# ── Config defaults consistency ──────────────────────────────────

section "Config defaults consistency (STT + cleanup models)"

check "Quoth.swift sttModel default parakeet-v3" \
    "yes" "$(grep -q 'var sttModel.*= "parakeet-v3"' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Quoth.swift sttCleanupModel default gemma-3-12b-it-qat-4bit" \
    "yes" "$(grep -q 'var sttCleanupModel.*= "mlx-community/gemma-3-12b-it-qat-4bit"' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Quoth.swift sttLanguage default en" \
    "yes" "$(grep -q 'var sttLanguage.*= "en"' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Quoth.swift sttCleanup default on/true" \
    "yes" "$(grep -q 'var sttCleanup.*= true' "$SETTINGS_SWIFT" && echo yes || echo no)"
check "Quoth.swift sttAICleanup default off/false" \
    "yes" "$(grep -q 'var sttAICleanup.*= false' "$SETTINGS_SWIFT" && echo yes || echo no)"

check "stt_server.py default STT model parakeet-v3" \
    "yes" "$(grep -qE 'DEFAULT[A-Z_]*[[:space:]]*=[[:space:]]*"parakeet-v3"' "$STT_SERVER_PY" && echo yes || echo no)"
check "stt_server.py parakeet-v3 -> mlx-community/parakeet-tdt-0.6b-v3" \
    "yes" "$(grep -q 'mlx-community/parakeet-tdt-0\.6b-v3' "$STT_SERVER_PY" && echo yes || echo no)"

check "stt_clean.py default cleanup model gemma-3-12b-it-qat-4bit" \
    "yes" "$(grep -qE '(DEFAULT_MODEL|DEFAULT_CLEANUP_MODEL|STT_CLEANUP_MODEL)[[:space:]]*=[[:space:]]*"mlx-community/gemma-3-12b-it-qat-4bit"' "$STT_CLEAN_PY" && echo yes || echo no)"

check "README config sample STT_MODEL parakeet-v3" \
    "yes" "$(grep -q '^STT_MODEL="parakeet-v3"' "$SCRIPT_DIR/README.md" && echo yes || echo no)"
check "README config sample STT_LANGUAGE en" \
    "yes" "$(grep -q '^STT_LANGUAGE="en"' "$SCRIPT_DIR/README.md" && echo yes || echo no)"
check "README config sample STT_CLEANUP on" \
    "yes" "$(grep -q '^STT_CLEANUP="on"' "$SCRIPT_DIR/README.md" && echo yes || echo no)"
check "README config sample STT_AI_CLEANUP off" \
    "yes" "$(grep -q '^STT_AI_CLEANUP="off"' "$SCRIPT_DIR/README.md" && echo yes || echo no)"
check "README config sample STT_CLEANUP_MODEL matches" \
    "yes" "$(grep -q '^STT_CLEANUP_MODEL="mlx-community/gemma-3-12b-it-qat-4bit"' "$SCRIPT_DIR/README.md" && echo yes || echo no)"
check "PRINCIPLES STT model default parakeet-v3" \
    "yes" "$(grep -q '| STT model | STT_MODEL | parakeet-v3 |' "$SCRIPT_DIR/PRINCIPLES.md" && echo yes || echo no)"
check "PRINCIPLES STT cleanup model default matches" \
    "yes" "$(grep -q '| STT cleanup model | STT_CLEANUP_MODEL | mlx-community/gemma-3-12b-it-qat-4bit |' "$SCRIPT_DIR/PRINCIPLES.md" && echo yes || echo no)"
check "PRINCIPLES STT AI cleanup default off" \
    "yes" "$(grep -q '| STT AI cleanup | STT_AI_CLEANUP | off |' "$SCRIPT_DIR/PRINCIPLES.md" && echo yes || echo no)"

# ── Summary ──────────────────────────────────────────────────────

printf "\n────────────────────────────────────────────\n"
printf "  %d passed, %d failed\n\n" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]

