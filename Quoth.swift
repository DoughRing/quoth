import Cocoa
import ApplicationServices
import CoreAudio
import AVFoundation

// MARK: - Editable text field
//
// Quoth runs as an accessory (LSUIElement) with no main menu, so there is no
// Edit menu to provide the standard ⌘X/⌘C/⌘V/⌘A key equivalents. Without them,
// text fields in our NSAlert dialogs only support paste via right-click.
// Routing the editing actions through the responder chain restores the
// expected keyboard shortcuts regardless of activation policy.
final class EditableTextField: NSTextField {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch event.charactersIgnoringModifiers {
            case "x": if NSApp.sendAction(#selector(NSText.cut(_:)),    to: nil, from: self) { return true }
            case "c": if NSApp.sendAction(#selector(NSText.copy(_:)),   to: nil, from: self) { return true }
            case "v": if NSApp.sendAction(#selector(NSText.paste(_:)),  to: nil, from: self) { return true }
            case "a": if NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: self) { return true }
            case "z": if NSApp.sendAction(Selector(("undo:")),          to: nil, from: self) { return true }
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Config paths

private let configDir  = (NSHomeDirectory() as NSString).appendingPathComponent(".config/quoth")
private let configPath = (configDir as NSString).appendingPathComponent("config")
private let speakPath  = (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/speak.sh")

// MARK: - Config model

struct Config {
    // Local TTS settings
    var localVoice:      String = "bf_lily"
    var localSpeed:      Double = 1.0

    // Inter-sentence pause (milliseconds at 1.0x speed, scales with speed)
    var sentencePause:   Int    = 400

    // Dictation (STT) settings
    var sttModel:        String = "parakeet-v3"
    var sttLanguage:     String = "en"
    var sttCleanup:      Bool   = true            // deterministic filler removal
    var sttAICleanup:    Bool   = false           // optional LLM cleanup pass
    var sttCleanupModel: String = "mlx-community/gemma-3-12b-it-qat-4bit"

    static func load() -> Config {
        var c = Config()
        guard let raw = try? String(contentsOfFile: configPath, encoding: .utf8) else { return c }
        for line in raw.components(separatedBy: .newlines) {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"),
                  let eqRange = line.range(of: "=") else { continue }
            let key = String(line[line.startIndex..<eqRange.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            var value = String(line[eqRange.upperBound...])
                .trimmingCharacters(in: .whitespaces)
            if value.count >= 2,
               (value.hasPrefix("\"") && value.hasSuffix("\"")) ||
               (value.hasPrefix("'")  && value.hasSuffix("'")) {
                value = String(value.dropFirst().dropLast())
            }
            switch key {
            case "LOCAL_VOICE":          c.localVoice         = value
            case "LOCAL_SPEED":          c.localSpeed         = Double(value) ?? c.localSpeed
            case "SENTENCE_PAUSE":       c.sentencePause      = Int(value) ?? c.sentencePause
            case "STT_MODEL":            c.sttModel           = value
            case "STT_LANGUAGE":         c.sttLanguage        = value
            case "STT_CLEANUP":          c.sttCleanup         = value == "on" || value == "true" || value == "1"
            case "STT_AI_CLEANUP":       c.sttAICleanup       = value == "on" || value == "true" || value == "1"
            case "STT_CLEANUP_MODEL":     c.sttCleanupModel    = value
            default: break
            }
        }
        return c
    }

    func save() {
        try? FileManager.default.createDirectory(
            atPath: configDir, withIntermediateDirectories: true, attributes: nil)
        let lines = [
            "LOCAL_VOICE=\"\(localVoice)\"",
            "LOCAL_SPEED=\"\(String(format: "%.2f", localSpeed))\"",
            "SENTENCE_PAUSE=\"\(sentencePause)\"",
            "STT_MODEL=\"\(sttModel)\"",
            "STT_LANGUAGE=\"\(sttLanguage)\"",
            "STT_CLEANUP=\"\(sttCleanup ? "on" : "off")\"",
            "STT_AI_CLEANUP=\"\(sttAICleanup ? "on" : "off")\"",
            "STT_CLEANUP_MODEL=\"\(sttCleanupModel)\"",
        ]
        try? (lines.joined(separator: "\n") + "\n")
            .write(toFile: configPath, atomically: true, encoding: .utf8)
    }
}

// MARK: - Static data

// Kokoro voices (curated English subset)
private let kokoroVoices: [(name: String, id: String)] = [
    ("Lily — British, bright", "bf_lily"),
    ("Heart — warm",           "af_heart"),
    ("Bella — soft",           "af_bella"),
    ("Nova — confident",       "af_nova"),
    ("Sarah — gentle",         "af_sarah"),
    ("Sky — bright",           "af_sky"),
    ("Adam — deep",            "am_adam"),
    ("Echo — clear",           "am_echo"),
    ("Eric — steady",          "am_eric"),
    ("Michael — warm",         "am_michael"),
    ("Emma — British, warm",   "bf_emma"),
    ("George — British, deep", "bm_george"),
]

// ── Kokoro voice-blend helpers ──
// A blend spec is "id:weight,id:weight" (the daemon normalizes the weights to a
// weighted sum of style packs). A plain single id like "bf_lily" is not a blend.
private func isBlendSpec(_ s: String) -> Bool { s.contains(",") || s.contains(":") }

private func kokoroShortName(_ id: String) -> String {
    if let full = kokoroVoices.first(where: { $0.id == id })?.name {
        return full.components(separatedBy: " \u{2014} ").first ?? full
    }
    return id
}

// Parse a blend spec into normalized (id, fraction) pairs summing to ~1.
private func parseBlendSpec(_ spec: String) -> [(id: String, frac: Double)] {
    var raw: [(String, Double)] = []
    for p in spec.split(separator: ",") {
        let seg = p.trimmingCharacters(in: .whitespaces)
        guard !seg.isEmpty else { continue }
        if let colon = seg.lastIndex(of: ":") {
            let name = String(seg[..<colon]).trimmingCharacters(in: .whitespaces)
            let w = Double(seg[seg.index(after: colon)...]) ?? 1.0
            raw.append((name, w))
        } else {
            raw.append((seg, 1.0))
        }
    }
    let total = raw.reduce(0) { $0 + $1.1 }
    guard total > 0 else { return [] }
    return raw.map { (id: $0.0, frac: $0.1 / total) }
}

// Human-readable summary, e.g. "Eric 70% · Heart 30%".
private func blendSummary(_ spec: String) -> String {
    let parts = parseBlendSpec(spec)
    if parts.isEmpty { return spec }
    return parts.map { "\(kokoroShortName($0.id)) \(Int(($0.frac * 100).rounded()))%" }
        .joined(separator: " \u{00B7} ")
}

// Kokoro accepts a wider speed range
private let localSpeedSteps: [(label: String, value: Double)] = [
    ("0.5×", 0.5), ("0.75×", 0.75), ("0.9×", 0.9), ("1×", 1.0), ("1.1×", 1.1), ("1.25×", 1.25), ("1.5×", 1.5), ("2×", 2.0),
]

// Dictation models. Keys must match the registry in stt_server.py.
private let sttModels: [(name: String, id: String)] = [
    ("Parakeet v3 — best English/EU",          "parakeet-v3"),
    ("Parakeet v2 — English only",             "parakeet-v2"),
    ("Whisper large-v3 — multilingual",        "whisper-large-v3"),
    ("Whisper large-v3-turbo — multilingual",  "whisper-large-v3-turbo"),
]

private let sttLanguages: [(name: String, id: String)] = [
    ("English", "en"),
    ("Auto-detect (Whisper)", "auto"),
]

private func sttCleanupModelShortName() -> String {
    let cfg = Config.load()
    return cfg.sttCleanupModel.split(separator: "/").last.map(String.init) ?? cfg.sttCleanupModel
}

// MARK: - CoreAudio mute check (in-process, microseconds)

private func getDefaultOutputDevice() -> AudioDeviceID? {
    var deviceID: AudioDeviceID = kAudioObjectUnknown
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    guard AudioObjectHasProperty(AudioObjectID(kAudioObjectSystemObject), &address) else { return nil }
    let err = AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
    )
    return (err == noErr && deviceID != kAudioObjectUnknown) ? deviceID : nil
}

func isOutputMuted() -> Bool {
    guard let deviceID = getDefaultOutputDevice() else { return false }
    var muted: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute,
        mScope: kAudioDevicePropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain
    )
    guard AudioObjectHasProperty(deviceID, &address) else { return false }
    let err = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &muted)
    return err == noErr && muted == 1
}

func unmuteOutput() {
    guard let deviceID = getDefaultOutputDevice() else { return }
    var muted: UInt32 = 0
    let size = UInt32(MemoryLayout<UInt32>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute,
        mScope: kAudioDevicePropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain
    )
    guard AudioObjectHasProperty(deviceID, &address) else { return }
    AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &muted)
}

// MARK: - Global hotkey ⌥⇧/ → speak.sh
//
// Keycode 44 = forward slash on ANSI/ISO keyboards (US and most layouts).
// Option+Shift must be set — no Control or Command.

private let kHotkeyCode: Int64 = 44

// Pause/resume hotkey: ⌥Space (keycode 49 = spacebar).  ⌥Space normally types a
// non-breaking space, so we only *consume* it while audio is playing or paused
// (see pauseHotkeyArmed) — nbsp still works normally whenever Quoth is idle.
private let kPauseKeyCode: Int64 = 49

// Dictation hotkey: hold ⌥⇧' (keycode 39 = apostrophe on ANSI).  keyDown starts
// recording, keyUp stops and transcribes.  Tracked across the tap so releasing
// the modifiers before the key still ends the recording.
private let kDictateKeyCode: Int64 = 39
private var dictateHotkeyHeld = false

// Module-level tap reference so the C callback can re-enable it after a timeout.
private var globalTap: CFMachPort?
// Weak ref so the C callback can update the menu bar icon.
private weak var appDelegateRef: AppDelegate?
// True while playback is active (playing or paused).  Read locklessly by the
// event-tap callback to decide whether to swallow ⌥Space; a benign race at the
// exact start/stop instant only mis-handles a single keystroke.
private var pauseHotkeyArmed = false

// MARK: - Self-update constants
private let updateRepo   = "DoughRing/quoth"
private let updateAPIURL = "https://api.github.com/repos/DoughRing/quoth/releases/latest"
// Stable per-release asset — release.sh uploads a version-agnostic quoth.dmg
// alongside the versioned one, so /latest/download/quoth.dmg always resolves.
private let updateDMGURL = "https://github.com/DoughRing/quoth/releases/latest/download/quoth.dmg"

// Compare dotted numeric versions; true when `remote` is strictly newer than
// `local`.  Non-numeric suffixes are ignored per component ("1.2.0-dev3" →
// [1,2,0]); when the numeric parts tie, a local pre-release (contains "-") is
// treated as older than the same-numbered final release.
func versionIsNewer(_ remote: String, than local: String) -> Bool {
    func nums(_ s: String) -> [Int] {
        s.drop(while: { $0 == "v" || $0 == "V" })
            .split(separator: ".")
            .map { Int(String($0.prefix(while: { $0.isNumber }))) ?? 0 }
    }
    let r = nums(remote), l = nums(local)
    for i in 0..<max(r.count, l.count) {
        let rv = i < r.count ? r[i] : 0
        let lv = i < l.count ? l[i] : 0
        if rv != lv { return rv > lv }
    }
    // Numeric tie: a final release beats a local pre-release of the same number.
    return local.contains("-") && !remote.contains("-")
}

private let hotkeyCallback: CGEventTapCallBack = { _, type, event, _ in
    // If the tap was disabled (e.g. callback was too slow), re-enable it.
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = globalTap { CGEvent.tapEnable(tap: tap, enable: true) }
        return Unmanaged.passRetained(event)
    }

    guard type == .keyDown || type == .keyUp else { return Unmanaged.passRetained(event) }

    let isDown = (type == .keyDown)
    let code  = event.getIntegerValueField(.keyboardEventKeycode)
    let flags = event.flags.intersection([.maskAlternate, .maskShift, .maskControl, .maskCommand])

    // ⌥⇧/ — speak the selection / stop (keyDown only).
    if isDown, code == kHotkeyCode, flags == [.maskAlternate, .maskShift] {
        // Fire on a background thread — never block the event tap.
        DispatchQueue.global(qos: .userInitiated).async {
            appDelegateRef?.handleHotkey()
        }
        return nil  // consume the keystroke
    }

    // ⌥⇧' — hold to dictate.  keyDown with the chord starts; keyUp of the key
    // stops (even if the modifiers were released first).
    if code == kDictateKeyCode {
        if isDown, flags == [.maskAlternate, .maskShift] {
            dictateHotkeyHeld = true
            // Ignore auto-repeat so holding the key doesn't restart recording.
            if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                DispatchQueue.global(qos: .userInitiated).async {
                    appDelegateRef?.handleDictateKeyDown()
                }
            }
            return nil  // consume the keystroke
        }
        if !isDown, dictateHotkeyHeld {
            dictateHotkeyHeld = false
            DispatchQueue.global(qos: .userInitiated).async {
                appDelegateRef?.handleDictateKeyUp()
            }
            return nil  // consume the key-up too
        }
    }

    // ⌥Space — pause/resume.  Only swallowed while playback is active so it
    // still inserts a non-breaking space at all other times.
    if isDown, code == kPauseKeyCode, flags == [.maskAlternate], pauseHotkeyArmed {
        // Ignore auto-repeat so holding the key doesn't rapidly flip pause state.
        if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            DispatchQueue.global(qos: .userInitiated).async {
                appDelegateRef?.togglePause()
            }
        }
        return nil  // consume the keystroke
    }

    return Unmanaged.passRetained(event)
}

// MARK: - App delegate

@objc final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var config         = Config.load()
    private var accessTimer: Timer?
    private var animTimer:   Timer?
    private var animPhase:   Double = 0

    // Pause state (main-thread only).  isPaused mirrors the play-queue process's
    // AVAudioPlayer, kept in sync because every SIGUSR1 we send toggles both.
    private var isPaused = false
    private var isPreviewing = false      // suppress progress for throwaway previews
    private var progressTimer: Timer?     // live-updates the progress menu item

    // Self-update state (main-thread only).
    private var availableVersion: String?     // set once a newer release is seen
    private var updateInProgress = false      // guards against re-entrant installs
    private var updaterHUD: NSWindow?
    private var updaterHUDLabel: NSTextField?

    // Respeak state — synchronized via speakLock
    private var speakGeneration = 0
    private var currentSpeakProcess: Process?
    private var isSpeakingFlag = false
    private var respeakTimer: Timer?
    private let speakLock = NSLock()

    // TTS daemon process (managed mode — started by this app)
    private var ttsDaemonProcess: Process?

    // Voice Mixer panel (retained while open)
    private var mixerController: VoiceMixerController?

    // Dictation panel + STT daemon/socket (retained for the app's lifetime)
    private var dictationController: DictationPanelController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(
            systemSymbolName: "waveform", accessibilityDescription: "Quoth")
        appDelegateRef = self
        deployBundledScripts()
        installHotkey()
        rebuildMenu()
        if !AXIsProcessTrusted() {
            requestAccessibility()
        }
        updateTTSDaemon()

        // Background update check shortly after launch (throttled to once/day;
        // silent unless a newer, non-skipped release is found).
        if autoUpdateEnabled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                self?.checkForUpdates(userInitiated: false)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        killCurrentProcess()
        stopTTSDaemon()
        dictationController?.shutdown()
    }

    // On first launch (and after an app update) copy the bundled helper scripts
    // into ~/.local/bin — replacing what install.command used to do, so the DMG
    // app is fully self-contained (no separate installer, no on-device compile).
    private func deployBundledScripts() {
        guard let res = Bundle.main.resourcePath else { return }
        let binDir = (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin")
        let version = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "dev"
        let stamp = (binDir as NSString).appendingPathComponent(".bundle-version")
        let speakSh = (binDir as NSString).appendingPathComponent("speak.sh")
        let current = (try? String(contentsOfFile: stamp, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Redeploy when the version changed or the scripts are missing.
        guard current != version || !FileManager.default.fileExists(atPath: speakSh) else { return }

        try? FileManager.default.createDirectory(
            atPath: binDir, withIntermediateDirectories: true, attributes: nil)
        let scripts = ["speak.sh", "normalize.py", "tts_server.py",
                       "stt_server.py", "stt_clean.py",
                       "install-local.sh", "quoth-audio"]
        for name in scripts {
            let src = (res as NSString).appendingPathComponent(name)
            let dst = (binDir as NSString).appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: src) else { continue }
            try? FileManager.default.removeItem(atPath: dst)
            try? FileManager.default.copyItem(atPath: src, toPath: dst)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: dst)
        }
        try? version.write(toFile: stamp, atomically: true, encoding: .utf8)

        // Seed a default config so the app has settings before the user
        // installs local TTS.  Models download on demand.
        if !FileManager.default.fileExists(atPath: configPath) {
            Config().save()
        }
    }

    // Re-read config every time the menu opens so we pick up external edits.
    func menuWillOpen(_ menu: NSMenu) {
        let fresh = Config.load()
        if fresh.localVoice != config.localVoice ||
           fresh.localSpeed != config.localSpeed ||
           fresh.sentencePause != config.sentencePause {
            config = fresh
            rebuildMenu()
            updateTTSDaemon()
        }

        // Refresh progress now and keep it live while the menu stays open.
        // .common mode is required so the timer fires during menu event-tracking
        // (a default-mode timer would be starved until the menu closes).
        updateProgressMenuItem()
        updatePauseMenuItem()
        progressTimer?.invalidate()
        let t = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.updateProgressMenuItem()
        }
        RunLoop.main.add(t, forMode: .common)
        progressTimer = t
    }

    func menuDidClose(_ menu: NSMenu) {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    func setSpeaking(_ active: Bool) {
        // Always stop any existing animation first (prevents leaked timers
        // when the hotkey fires while a previous speak.sh is still running).
        animTimer?.invalidate()
        animTimer = nil
        isPaused = false
        pauseHotkeyArmed = active

        if active {
            startWaveformAnimation()
        } else {
            statusItem.button?.image = NSImage(
                systemSymbolName: "waveform", accessibilityDescription: "Quoth")
            updateProgressMenuItem()   // hide progress once stopped
            updatePauseMenuItem()
        }
    }

    private func startWaveformAnimation() {
        animTimer?.invalidate()
        animPhase = 0
        statusItem.button?.image = waveformFrame(phase: 0)
        animTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.animPhase += 0.5
            self.statusItem.button?.image = self.waveformFrame(phase: self.animPhase)
        }
    }

    // Reflect a pause/resume in the menu-bar icon: a static pause glyph while
    // paused, the animated waveform while playing.
    private func setPaused(_ paused: Bool) {
        isPaused = paused
        if paused {
            animTimer?.invalidate()
            animTimer = nil
            let img = NSImage(systemSymbolName: "pause.fill",
                              accessibilityDescription: "Quoth (paused)")
            img?.isTemplate = true
            statusItem.button?.image = img
        } else {
            startWaveformAnimation()
        }
        updateProgressMenuItem()
        updatePauseMenuItem()
    }

    private func waveformFrame(phase: Double) -> NSImage {
        let w: CGFloat = 18, h: CGFloat = 18
        let barCount   = 5
        let barWidth:  CGFloat = 2
        let gap:       CGFloat = 1.5
        let totalW     = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * gap
        let startX     = (w - totalW) / 2

        let img = NSImage(size: NSSize(width: w, height: h))
        img.lockFocus()
        for i in 0..<barCount {
            let t = phase + Double(i) * 0.8
            let norm = (sin(t) + 1) / 2          // 0…1
            let minH: CGFloat = 3
            let maxH: CGFloat = 14
            let barH = minH + CGFloat(norm) * (maxH - minH)
            let x = startX + CGFloat(i) * (barWidth + gap)
            let y = (h - barH) / 2
            let rect = NSRect(x: x, y: y, width: barWidth, height: barH)
            NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1).fill()
        }
        img.unlockFocus()
        img.isTemplate = true
        return img
    }

    // MARK: - Hotkey

    func handleHotkey() {
        speakLock.lock()
        let speaking = isSpeakingFlag
        speakLock.unlock()

        if speaking {
            stopSpeaking()
        } else {
            // Simulate ⌘C directly via CGEvent so the settings app's own
            // Accessibility grant is used.
            let src = CGEventSource(stateID: .hidSystemState)
            let cDown = CGEvent(keyboardEventSource: src, virtualKey: 8, keyDown: true)
            cDown?.flags = .maskCommand
            let cUp   = CGEvent(keyboardEventSource: src, virtualKey: 8, keyDown: false)
            cUp?.flags = .maskCommand
            cDown?.post(tap: .cgAnnotatedSessionEventTap)
            cUp?.post(tap: .cgAnnotatedSessionEventTap)
            // Wait for the clipboard to be updated before speak.sh reads it.
            Thread.sleep(forTimeInterval: 0.2)

            runSpeak()
        }
    }

    // Pause/resume the current reading (⌥Space).  Signals the play-queue process
    // directly — it flips its AVAudioPlayer and we mirror the state locally.  A
    // no-op when nothing is playing or the queue player isn't in use (afplay
    // fallback, which can't pause cleanly).
    func togglePause() {
        speakLock.lock()
        let speaking = isSpeakingFlag
        speakLock.unlock()
        guard speaking, let pid = readPlayerPID() else { return }
        guard kill(pid, SIGUSR1) == 0 else { return }
        DispatchQueue.main.async { [self] in
            setPaused(!isPaused)
        }
    }

    // PID of the quoth-audio play-queue process (written by speak.sh), verified
    // alive.  Returns nil when there is no live queue player to signal.
    private func readPlayerPID() -> pid_t? {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("quoth_player.pid")
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8),
              let pid = pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 0, kill(pid, 0) == 0 else { return nil }
        return pid
    }

    private func installHotkey() {
        guard AXIsProcessTrusted() else { return }
        guard globalTap == nil else { return }  // already installed

        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue) |
                   CGEventMask(1 << CGEventType.keyUp.rawValue)
        let tap  = CGEvent.tapCreate(
            tap:              .cgSessionEventTap,
            place:            .headInsertEventTap,
            options:          .defaultTap,
            eventsOfInterest: mask,
            callback:         hotkeyCallback,
            userInfo:         nil)
        guard let tap = tap else { return }

        globalTap = tap
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    // Poll until Accessibility is granted (e.g. after user clicks Allow).
    private func startAccessibilityPolling() {
        accessTimer?.invalidate()
        accessTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
            guard AXIsProcessTrusted() else { return }
            t.invalidate()
            self?.installHotkey()
            self?.rebuildMenu()
        }
    }

    @objc private func requestAccessibility() {
        let key  = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let opts = [key: true] as CFDictionary
        AXIsProcessTrustedWithOptions(opts)
        startAccessibilityPolling()
    }

    // MARK: - Speak process management

    func runSpeak(withText text: String? = nil, extraEnv: [String: String] = [:]) {
        // In-process mute check via CoreAudio (microseconds, no fork).
        if isOutputMuted() {
            let alert = NSAlert()
            alert.messageText = "Your Mac is muted."
            alert.addButton(withTitle: "Unmute & Play")
            alert.addButton(withTitle: "Cancel")
            alert.alertStyle = .warning
            if alert.runModal() == .alertFirstButtonReturn {
                unmuteOutput()
            } else {
                return
            }
        }

        speakLock.lock()
        speakGeneration += 1
        let gen = speakGeneration
        isSpeakingFlag = true
        speakLock.unlock()

        let previewing = extraEnv["QUOTH_PREVIEW"] != nil
        DispatchQueue.main.async {
            self.isPreviewing = previewing
            self.setSpeaking(true)
        }

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/bash")
            task.arguments    = [speakPath]
            task.environment  = ProcessInfo.processInfo.environment
                .merging(["QUOTH_MUTE_CHECKED": "1", "LC_CTYPE": "UTF-8"]) { _, new in new }
                .merging(extraEnv) { _, new in new }

            if let text = text {
                let pipe = Pipe()
                pipe.fileHandleForWriting.write(text.data(using: .utf8) ?? Data())
                pipe.fileHandleForWriting.closeFile()
                task.standardInput = pipe
            } else {
                task.standardInput = FileHandle.nullDevice
            }

            speakLock.lock()
            currentSpeakProcess = task
            speakLock.unlock()

            do { try task.run() } catch {
                speakLock.lock()
                currentSpeakProcess = nil
                if speakGeneration == gen { isSpeakingFlag = false }
                speakLock.unlock()
                DispatchQueue.main.async {
                    self.speakLock.lock()
                    let current = self.speakGeneration
                    self.speakLock.unlock()
                    if current == gen { self.setSpeaking(false) }
                }
                return
            }

            task.waitUntilExit()

            speakLock.lock()
            currentSpeakProcess = nil
            let currentGen = speakGeneration
            if currentGen == gen { isSpeakingFlag = false }
            speakLock.unlock()

            DispatchQueue.main.async {
                if currentGen == gen { self.setSpeaking(false) }
            }
        }
    }

    func killCurrentProcess() {
        speakLock.lock()
        speakGeneration += 1
        let process = currentSpeakProcess
        currentSpeakProcess = nil  // prevent duplicate kill attempts
        speakLock.unlock()

        guard let process = process, process.isRunning else { return }
        let pid = process.processIdentifier

        // Kill child processes first (afplay, curl, python3).
        // bash 3.2 defers SIGTERM while a foreground child is running,
        // so we kill children first to let bash process the signal.
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-P", String(pid)]
        try? pkill.run()
        pkill.waitUntilExit()

        process.terminate()
    }

    // MARK: - TTS daemon lifecycle

    private var needsDaemon: Bool {
        isLocalInstalled
    }

    private var venvPythonPath: String {
        (NSHomeDirectory() as NSString)
            .appendingPathComponent(".local/share/quoth/venv/bin/python3")
    }

    private var ttsServerPath: String {
        ((speakPath as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("tts_server.py")
    }

    private func startTTSDaemon() {
        guard needsDaemon else { return }
        if let existing = ttsDaemonProcess, existing.isRunning { return }

        let python = venvPythonPath
        let server = ttsServerPath

        guard FileManager.default.isExecutableFile(atPath: python),
              FileManager.default.fileExists(atPath: server) else { return }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: python)
        task.arguments = [server, "--managed"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            ttsDaemonProcess = task
        } catch {
            // Daemon failed to start — speak.sh will fall back to direct invocation
        }
    }

    private func stopTTSDaemon() {
        guard let process = ttsDaemonProcess, process.isRunning else {
            ttsDaemonProcess = nil
            return
        }
        process.terminate()  // sends SIGTERM → daemon cleans up and exits
        ttsDaemonProcess = nil
    }

    private func updateTTSDaemon() {
        if needsDaemon {
            startTTSDaemon()
        } else {
            stopTTSDaemon()
        }
    }

    private func stopSpeaking() {
        killCurrentProcess()
        speakLock.lock()
        isSpeakingFlag = false
        speakLock.unlock()
        DispatchQueue.main.async { self.setSpeaking(false) }
    }

    @objc private func stopSpeakingFromMenu() {
        stopSpeaking()
    }

    @objc private func togglePauseFromMenu() {
        togglePause()
    }

    // Enable "Stop Speaking" and "Pause/Resume" only while audio is playing.
    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(stopSpeakingFromMenu) ||
           item.action == #selector(togglePauseFromMenu) {
            speakLock.lock()
            let speaking = isSpeakingFlag
            speakLock.unlock()
            return speaking
        }
        return true
    }

    func calculateRemainingText() -> String? {
        let tmpDir = NSTemporaryDirectory()
        let textPath = (tmpDir as NSString).appendingPathComponent("quoth_text")
        let statusPath = (tmpDir as NSString).appendingPathComponent("quoth_status")

        guard let text = try? String(contentsOfFile: textPath, encoding: .utf8),
              !text.isEmpty else {
            return nil
        }

        guard let statusStr = try? String(contentsOfFile: statusPath, encoding: .utf8) else {
            return text  // no status file (still generating) → restart from beginning
        }

        let lines = statusStr.components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
        guard lines.count >= 2,
              let startTime = TimeInterval(lines[0]),
              let duration = TimeInterval(lines[1]),
              duration > 0 else {
            return text  // invalid status → restart from beginning
        }

        // Honor a frozen paused position (5th line) so resuming after a settings
        // change while paused doesn't skip ahead by the paused wall-clock time.
        let ratio: Double
        if lines.count >= 5, let pausedTime = TimeInterval(lines[4]), pausedTime >= 0 {
            ratio = min(max(pausedTime / duration, 0), 1)
        } else {
            let elapsed = Date().timeIntervalSince1970 - startTime
            ratio = min(max(elapsed / duration, 0), 1)
        }

        // For short texts, restart from beginning
        if text.count < 100 { return text }

        // Use per-sentence offset from 4-line STATUS_FILE when available
        let approxCharPos: Int
        if lines.count >= 4,
           let charOffset = Int(lines[2]),
           let sentenceLen = Int(lines[3]),
           sentenceLen > 0 {
            approxCharPos = charOffset + Int(Double(sentenceLen) * ratio)
        } else {
            approxCharPos = Int(Double(text.count) * ratio)
        }

        // Near the end of the full text — restart from beginning
        if approxCharPos >= text.count - 50 { return text }

        // Find the nearest sentence boundary at or after approxCharPos
        let searchStart = max(0, approxCharPos - 20)
        let startIdx = text.index(text.startIndex, offsetBy: min(searchStart, text.count))
        let searchStr = String(text[startIdx...])

        // Look for sentence boundaries: .!? followed by whitespace, or newline
        var bestOffset: Int? = nil
        let chars = Array(searchStr.unicodeScalars)
        for i in 0..<chars.count {
            let absPos = searchStart + i
            guard absPos >= approxCharPos else { continue }
            if i > 0 && (chars[i-1] == "." || chars[i-1] == "!" || chars[i-1] == "?") &&
               (chars[i] == " " || chars[i] == "\n" || chars[i] == "\t") {
                bestOffset = absPos
                break
            }
            if chars[i] == "\n" && i + 1 < chars.count {
                bestOffset = absPos + 1
                break
            }
            // Don't search too far — 200 chars max
            if absPos - approxCharPos > 200 {
                bestOffset = approxCharPos
                break
            }
        }

        let resumePos = bestOffset ?? approxCharPos
        guard resumePos < text.count else { return text }
        let resumeIdx = text.index(text.startIndex, offsetBy: resumePos)
        let remaining = String(text[resumeIdx...]).trimmingCharacters(in: .whitespaces)
        return remaining.isEmpty ? text : remaining
    }

    // Approximate fraction (0…1) of the full text read so far: the current
    // sentence's char offset plus an intra-sentence ratio — frozen at the paused
    // position when paused, else interpolated from wall-clock.  nil when there's
    // nothing to report; 0 while the first sentence is still generating.
    func currentProgressFraction() -> Double? {
        let tmp = NSTemporaryDirectory() as NSString
        let textPath = tmp.appendingPathComponent("quoth_text")
        let statusPath = tmp.appendingPathComponent("quoth_status")

        guard let text = try? String(contentsOfFile: textPath, encoding: .utf8),
              !text.isEmpty else { return nil }
        let total = text.count
        guard total > 0 else { return nil }

        guard let statusStr = try? String(contentsOfFile: statusPath, encoding: .utf8) else {
            return 0  // no status yet → 0%
        }
        let lines = statusStr.components(separatedBy: .newlines).filter { !$0.isEmpty }
        guard lines.count >= 4,
              let epoch = TimeInterval(lines[0]),
              let duration = TimeInterval(lines[1]),
              let offset = Int(lines[2]),
              let sentLen = Int(lines[3]),
              duration > 0 else { return 0 }

        let ratio: Double
        if lines.count >= 5, let pausedTime = Double(lines[4]), pausedTime >= 0 {
            ratio = min(max(pausedTime / duration, 0), 1)   // frozen while paused
        } else {
            let elapsed = Date().timeIntervalSince1970 - epoch
            ratio = min(max(elapsed / duration, 0), 1)
        }

        let pos = Double(offset) + Double(max(sentLen, 0)) * ratio
        return min(max(pos / Double(total), 0), 1)
    }

    func respeak() {
        let remainingText = calculateRemainingText()
        killCurrentProcess()
        // Brief delay to let the old process clean up
        Thread.sleep(forTimeInterval: 0.05)
        runSpeak(withText: remainingText)
    }

    func scheduleRespeak() {
        speakLock.lock()
        let speaking = isSpeakingFlag
        speakLock.unlock()
        guard speaking else { return }

        DispatchQueue.main.async { [self] in
            respeakTimer?.invalidate()
            respeakTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
                DispatchQueue.global(qos: .userInitiated).async {
                    self?.respeak()
                }
            }
        }
    }

    // MARK: - Menu

    private func rebuildMenu() {
        let menu = NSMenu()
        menu.delegate = self

        // Playback progress — hidden while idle; shown and live-updated while the
        // menu is open during playback/pause (see updateProgressMenuItem).
        let progressItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        progressItem.tag = 998
        progressItem.isEnabled = false
        progressItem.isHidden = true
        menu.addItem(progressItem)

        // Pause / Resume — ⌥Space toggles this too.  Enabled only while speaking.
        let pauseToggle = NSMenuItem(
            title:  "Pause  (⌥Space)",
            action: #selector(togglePauseFromMenu),
            keyEquivalent: "")
        pauseToggle.target = self
        pauseToggle.tag = 997
        menu.addItem(pauseToggle)

        // Stop — cut off the current reading.  Enabled only while speaking
        // (see validateMenuItem); ⌥⇧/ still toggles stop as well.
        let stopItem = NSMenuItem(
            title:  "Stop Speaking",
            action: #selector(stopSpeakingFromMenu),
            keyEquivalent: "")
        stopItem.target = self
        menu.addItem(stopItem)
        menu.addItem(.separator())

        // ── Dictation ──
        let dictateItem = NSMenuItem(
            title:  "Dictate\u{2026}   (hold ⌥⇧')",
            action: #selector(openDictationPanel),
            keyEquivalent: "")
        dictateItem.target = self
        menu.addItem(dictateItem)
        menu.addItem(submenuItem("Dictation", items: buildDictationItems()))
        menu.addItem(.separator())

        // ── Local (Kokoro) ──
        if isLocalInstalled {
            // The mixer sets any single voice (a slider at 100%) or a blend, so
            // it replaces the per-voice picker entirely for Kokoro.
            menu.addItem(hintItem("Voice: \(localVoiceLabel())"))
            let mixItem = NSMenuItem(title: "Voice Mixer\u{2026}",
                                     action: #selector(openVoiceMixer), keyEquivalent: "")
            mixItem.target = self
            menu.addItem(mixItem)
            menu.addItem(submenuItem("Speed", items: buildLocalSpeedItems()))
            menu.addItem(.separator())

            // Sentence Pause — playback-level setting
            let pauseItem = NSMenuItem(
                title:  "Sentence Pause: \(config.sentencePause) ms",
                action: #selector(editSentencePause),
                keyEquivalent: "")
            pauseItem.target = self
            menu.addItem(pauseItem)
            menu.addItem(.separator())
        } else {
            let installItem = NSMenuItem(
                title:  "Install Local TTS\u{2026}",
                action: #selector(installLocalTTS),
                keyEquivalent: "")
            installItem.target = self
            menu.addItem(installItem)
            menu.addItem(.separator())
        }

        // ── Updates ──
        menu.addItem(hintItem("Quoth \(currentVersion)"))
        let updateItem = NSMenuItem(
            title:  "Check for Updates\u{2026}",
            action: #selector(checkForUpdatesFromMenu),
            keyEquivalent: "")
        updateItem.target = self
        updateItem.tag = 996
        menu.addItem(updateItem)
        let autoUpdItem = NSMenuItem(
            title:  "Check Automatically",
            action: #selector(toggleAutoUpdate),
            keyEquivalent: "")
        autoUpdItem.target = self
        autoUpdItem.state = autoUpdateEnabled ? .on : .off
        menu.addItem(autoUpdItem)
        menu.addItem(.separator())

        if !AXIsProcessTrusted() {
            let warn = NSMenuItem(
                title:          "⚠️  Enable Accessibility for ⌥⇧/ & ⌥⇧'",
                action:         #selector(requestAccessibility),
                keyEquivalent:  "")
            warn.target = self
            menu.addItem(warn)
            menu.addItem(.separator())
        }

        let quit = NSMenuItem(title: "Quit",
                              action: #selector(NSApplication.terminate(_:)),
                              keyEquivalent: "q")
        menu.addItem(quit)
        statusItem.menu = menu
        updateProgressMenuItem()   // reflect current state if rebuilt mid-playback
        updatePauseMenuItem()
        updateUpdateMenuItem()
    }

    private func buildDictationItems() -> [NSMenuItem] {
        let models = sttModels.map { m in
            item(m.name, #selector(pickSTTModel(_:)), repr: m.id, on: m.id == config.sttModel)
        }
        let languages = sttLanguages.map { l in
            item(l.name, #selector(pickSTTLanguage(_:)), repr: l.id, on: l.id == config.sttLanguage)
        }
        return [
            submenuItem("Model", items: models),
            submenuItem("Language", items: languages),
            .separator(),
            item("Filler Cleanup", #selector(toggleSTTCleanup), repr: "", on: config.sttCleanup),
            item("Dictation AI Cleanup", #selector(toggleSTTLLMCleanup), repr: "", on: config.sttAICleanup),
            hintItem("AI model: \(sttCleanupModelShortName())"),
        ]
    }

    private func buildLocalSpeedItems() -> [NSMenuItem] {
        localSpeedSteps.map { s in
            item(s.label, #selector(pickLocalSpeed(_:)),
                 repr: String(s.value), on: abs(s.value - config.localSpeed) < 0.01)
        }
    }

    // Friendly current-voice label for the menu: a single voice's short name
    // ("Eric") or a blend summary ("Eric 70% · Heart 30%").
    private func localVoiceLabel() -> String {
        isBlendSpec(config.localVoice)
            ? blendSummary(config.localVoice)
            : kokoroShortName(config.localVoice)
    }

    // MARK: Helpers

    private func hintItem(_ text: String) -> NSMenuItem {
        let i = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private func item(_ title: String, _ action: Selector,
                      repr: String, on: Bool) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        i.representedObject = repr
        i.state = on ? .on : .off
        return i
    }

    private func submenuItem(_ title: String, items: [NSMenuItem]) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu()
        items.forEach { sub.addItem($0) }
        parent.submenu = sub
        return parent
    }

    // MARK: Local TTS setup helpers

    private var isAppleSilicon: Bool {
        var sysinfo = utsname()
        uname(&sysinfo)
        return withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }.hasPrefix("arm64")
    }

    /// Local TTS/STT is installed when the shared venv exists and actually
    /// contains mlx_audio (an interrupted pip install can leave a bare venv).
    private var isLocalInstalled: Bool {
        let venv = (NSHomeDirectory() as NSString).appendingPathComponent(".local/share/quoth/venv")
        guard FileManager.default.isExecutableFile(atPath: venv + "/bin/python3") else { return false }
        let lib = venv + "/lib"
        guard let dirs = try? FileManager.default.contentsOfDirectory(atPath: lib) else { return false }
        for d in dirs where d.hasPrefix("python") {
            if FileManager.default.fileExists(atPath: lib + "/" + d + "/site-packages/mlx_audio") {
                return true
            }
        }
        return false
    }

    private var installLocalPath: String {
        ((speakPath as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("install-local.sh")
    }

    /// Show "Install Local TTS" dialog. Returns true if user clicked Install.
    private func offerLocalInstall(skipLabel: String = "Cancel") -> Bool {
        guard isAppleSilicon else {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "Apple Silicon Required"
            a.informativeText = "Quoth's local TTS and dictation require an Apple Silicon Mac (M1 or later)."
            a.alertStyle = .warning
            a.addButton(withTitle: "OK")
            a.runModal()
            return false
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Install Local TTS"
        alert.informativeText = "This will install mlx-audio (Kokoro TTS and dictation engines) and download the Kokoro voice model (~350 MB). Dictation models download on first use."
        alert.addButton(withTitle: "Install")
        alert.addButton(withTitle: skipLabel)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Run install-local.sh in background. On success, reload config and rebuild
    /// the menu.
    private func runInstallLocal(completion: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/bash")
            task.arguments = [installLocalPath]
            task.standardOutput = FileHandle.nullDevice
            task.standardError  = FileHandle.nullDevice
            do { try task.run() } catch {
                DispatchQueue.main.async { completion(false) }
                return
            }
            task.waitUntilExit()
            let success = task.terminationStatus == 0
            DispatchQueue.main.async { [self] in
                if success {
                    config = Config.load()
                    rebuildMenu()
                }
                completion(success)
            }
        }
    }

    private func showInstallResult(success: Bool) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        if success {
            a.messageText = "Local TTS Installed"
            a.informativeText = "mlx-audio and the Kokoro model are ready."
        } else {
            a.messageText = "Installation Failed"
            a.informativeText = "Could not install local TTS.\n\nAn internet connection is required for the first install.\nPlease check your connection and try again."
            a.alertStyle = .warning
        }
        a.addButton(withTitle: "OK")
        a.runModal()
    }

    // MARK: Actions

    @objc private func installLocalTTS() {
        guard offerLocalInstall() else { return }
        runInstallLocal { [weak self] ok in
            self?.showInstallResult(success: ok)
            self?.updateTTSDaemon()
        }
    }

    @objc private func openVoiceMixer() {
        // Pre-fill sliders from the current voice/blend.
        var initial: [String: Double] = [:]
        for p in parseBlendSpec(config.localVoice) { initial[p.id] = p.frac }

        NSApp.setActivationPolicy(.regular)
        let mixer = VoiceMixerController(
            initial: initial,
            onPreview: { [weak self] spec in
                self?.runSpeak(
                    withText: "The quick brown fox jumps over the lazy dog. "
                        + "How does this blend sound to you?",
                    extraEnv: ["LOCAL_VOICE": spec,
                               "QUOTH_PREVIEW": "1"])
            },
            onSave: { [weak self] spec in
                // A config panel: persist the blend; it applies on the next
                // utterance.  (No auto-respeak — Preview already lets you hear
                // it, and respeak would chase the throwaway preview sample.)
                guard let self = self else { return }
                self.config.localVoice = spec
                self.config.save()
                self.rebuildMenu()
            },
            onClose: { [weak self] in
                self?.killCurrentProcess()          // stop any preview still playing
                self?.mixerController = nil
                NSApp.setActivationPolicy(.accessory)
            })
        mixerController = mixer
        mixer.show()
    }

    @objc private func pickLocalSpeed(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String,
              let val = Double(str) else { return }
        config.localSpeed = val
        config.save()
        rebuildMenu()
        scheduleRespeak()
    }

    @objc private func editSentencePause() {
        NSApp.setActivationPolicy(.regular)
        defer { NSApp.setActivationPolicy(.accessory) }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Sentence Pause"
        alert.informativeText = "Milliseconds of silence between sentences (at 1\u{00D7} speed). Set to 0 for no pause."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 22))
        field.stringValue = String(config.sentencePause)
        field.placeholderString = "e.g. 400"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard let val = Int(text), val >= 0 else { return }
        config.sentencePause = val
        config.save()
        rebuildMenu()
        scheduleRespeak()
    }

    // MARK: Dictation actions

    @objc private func pickSTTModel(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        config.sttModel = id
        config.save()
        rebuildMenu()
    }

    @objc private func pickSTTLanguage(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        config.sttLanguage = id
        config.save()
        rebuildMenu()
    }

    @objc private func toggleSTTCleanup() {
        config.sttCleanup.toggle()
        config.save()
        rebuildMenu()
    }

    @objc private func toggleSTTLLMCleanup() {
        config.sttAICleanup.toggle()
        config.save()
        rebuildMenu()
    }

    @objc private func openDictationPanel() {
        showDictationPanel(startRecording: false)
    }

    /// ⌥⇧' pressed — open the panel and start listening.
    func handleDictateKeyDown() {
        showDictationPanel(startRecording: true)
    }

    /// ⌥⇧' released — stop listening and transcribe.
    func handleDictateKeyUp() {
        DispatchQueue.main.async { [weak self] in
            self?.dictationController?.finishRecording()
        }
    }

    private func showDictationPanel(startRecording: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.dictationController == nil {
                self.dictationController = DictationPanelController(
                    configProvider: { [weak self] in self?.config ?? Config() })
            }
            self.dictationController?.show()
            if startRecording {
                // Stop any reading first so the microphone does not pick up Quoth.
                self.speakLock.lock()
                let speaking = self.isSpeakingFlag
                self.speakLock.unlock()
                if speaking { self.stopSpeaking() }
                self.dictationController?.startRecording()
            }
        }
    }

    // MARK: - Playback progress / pause menu items

    private func updateProgressMenuItem() {
        guard let item = statusItem.menu?.item(withTag: 998) else { return }
        speakLock.lock()
        let speaking = isSpeakingFlag
        speakLock.unlock()
        guard speaking, !isPreviewing, let frac = currentProgressFraction() else {
            item.isHidden = true
            return
        }
        let pct = Int((frac * 100).rounded())
        item.title = "\(isPaused ? "Paused" : "Playing")  \(progressBar(frac))  \(pct)%"
        item.isHidden = false
    }

    private func updatePauseMenuItem() {
        guard let item = statusItem.menu?.item(withTag: 997) else { return }
        item.title = isPaused ? "Resume  (⌥Space)" : "Pause  (⌥Space)"
    }

    // A tiny 10-cell text bar, e.g. "▰▰▰▰▱▱▱▱▱▱", to visualise the percentage.
    private func progressBar(_ frac: Double) -> String {
        let cells = 10
        let filled = min(max(Int((frac * Double(cells)).rounded()), 0), cells)
        return String(repeating: "▰", count: filled)
            + String(repeating: "▱", count: cells - filled)
    }

    // MARK: - Self-update

    private var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
    }

    private var autoUpdateEnabled: Bool {
        get { (UserDefaults.standard.object(forKey: "AutoUpdateCheck") as? Bool) ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "AutoUpdateCheck") }
    }

    @objc private func checkForUpdatesFromMenu() {
        checkForUpdates(userInitiated: true)
    }

    @objc private func toggleAutoUpdate() {
        autoUpdateEnabled.toggle()
        rebuildMenu()
    }

    private func updateUpdateMenuItem() {
        guard let item = statusItem.menu?.item(withTag: 996) else { return }
        item.title = availableVersion.map { "Install Update \($0)\u{2026}" } ?? "Check for Updates\u{2026}"
    }

    // Query GitHub for the latest release.  Manual checks always report the
    // result; automatic checks are throttled to once/day and stay silent unless
    // a newer, non-skipped release exists.
    private func checkForUpdates(userInitiated: Bool) {
        if updateInProgress { return }
        if !userInitiated {
            let last = UserDefaults.standard.double(forKey: "LastUpdateCheck")
            if last > 0, Date().timeIntervalSince1970 - last < 24 * 3600 { return }
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "LastUpdateCheck")

        guard let url = URL(string: updateAPIURL) else { return }
        var req = URLRequest(url: url)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Quoth/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 15

        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard let self = self else { return }
            guard let data = data, err == nil,
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String else {
                if userInitiated {
                    DispatchQueue.main.async {
                        self.showUpdateAlert(title: "Couldn’t check for updates",
                                             text: "Please check your connection and try again.",
                                             warning: true)
                    }
                }
                return
            }
            let notes   = (json["body"] as? String) ?? ""
            let htmlURL = (json["html_url"] as? String)
                ?? "https://github.com/\(updateRepo)/releases/latest"
            DispatchQueue.main.async {
                self.handleLatest(tag: tag, notes: notes, htmlURL: htmlURL,
                                  userInitiated: userInitiated)
            }
        }.resume()
    }

    private func handleLatest(tag: String, notes: String, htmlURL: String, userInitiated: Bool) {
        let newer = versionIsNewer(tag, than: currentVersion)
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        availableVersion = newer ? version : nil
        updateUpdateMenuItem()

        guard newer else {
            if userInitiated {
                showUpdateAlert(title: "You’re up to date",
                                text: "Quoth \(currentVersion) is the latest version.",
                                warning: false)
            }
            return
        }
        // Honor "Skip This Version" for automatic checks only.
        if !userInitiated,
           UserDefaults.standard.string(forKey: "SkippedVersion") == version { return }

        presentUpdatePrompt(version: version, notes: notes, htmlURL: htmlURL)
    }

    private func presentUpdatePrompt(version: String, notes: String, htmlURL: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Quoth \(version) is available"
        var info = "You have \(currentVersion)."
        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let snippet = trimmed.count > 700 ? String(trimmed.prefix(700)) + "…" : trimmed
            info += "\n\n\(snippet)"
        }
        info += "\n\nRelease notes: \(htmlURL)"
        alert.informativeText = info
        alert.addButton(withTitle: "Install Update")
        alert.addButton(withTitle: "Later")
        alert.addButton(withTitle: "Skip This Version")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            startUpdate(version: version)
        case .alertThirdButtonReturn:
            UserDefaults.standard.set(version, forKey: "SkippedVersion")
            availableVersion = nil
            updateUpdateMenuItem()
        default:
            break  // Later — keep the menu item nudging.
        }
    }

    private func showUpdateAlert(title: String, text: String, warning: Bool) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.alertStyle = warning ? .warning : .informational
        a.addButton(withTitle: "OK")
        a.runModal()
    }

    // Download → verify → stage → hand off to a detached swap helper → quit.
    private func startUpdate(version: String) {
        guard !updateInProgress else { return }
        // Only self-update a real .app bundle (no-op for the dev binary).
        guard Bundle.main.bundlePath.hasSuffix(".app") else {
            showUpdateAlert(title: "Can’t self-update",
                            text: "Quoth isn’t running from an app bundle. Download the latest DMG from GitHub.",
                            warning: true)
            return
        }
        updateInProgress = true
        stopSpeaking()                     // don't leave audio running through a restart
        showUpdaterHUD("Downloading Quoth \(version)…")

        guard let url = URL(string: updateDMGURL) else { finishFailure("Invalid update URL."); return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 120
        req.setValue("Quoth/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        URLSession.shared.downloadTask(with: req) { [weak self] tmp, resp, err in
            guard let self = self else { return }
            guard let tmp = tmp, err == nil,
                  let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                self.finishFailure("Download failed. Please try again later.")
                return
            }
            do {
                let work = self.updateWorkDir
                try? FileManager.default.removeItem(atPath: work)
                try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
                let dmg = (work as NSString).appendingPathComponent("quoth.dmg")
                try FileManager.default.moveItem(atPath: tmp.path, toPath: dmg)
                self.performInstall(dmgPath: dmg, version: version)
            } catch {
                self.finishFailure("Couldn’t save the update.")
            }
        }.resume()
    }

    private var updateWorkDir: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".local/share/quoth/.update")
    }

    // Runs on a background queue (URLSession completion).  Mounts the DMG,
    // verifies the new app is signed by the same identity as the running one,
    // stages a copy, then launches the swap helper.
    private func performInstall(dmgPath: String, version: String) {
        DispatchQueue.main.async { self.setUpdaterHUD("Verifying…") }
        let work = updateWorkDir
        let mount = (work as NSString).appendingPathComponent("mnt")
        try? FileManager.default.createDirectory(atPath: mount, withIntermediateDirectories: true)

        guard runTool("/usr/bin/hdiutil",
                      ["attach", "-nobrowse", "-quiet", "-mountpoint", mount, dmgPath]).status == 0 else {
            finishFailure("Couldn’t open the update image."); return
        }
        let newApp = (mount as NSString).appendingPathComponent("Quoth.app")
        defer { _ = runTool("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mount]) }

        guard FileManager.default.fileExists(atPath: newApp) else {
            finishFailure("The update image is missing Quoth.app."); return
        }
        guard verifyUpdateSignature(newApp: newApp) else {
            finishFailure("The update’s code signature couldn’t be verified. Installation was cancelled for safety.")
            return
        }
        // Stage a copy so the DMG can be detached before the swap.
        let staged = (work as NSString).appendingPathComponent("Quoth.app")
        try? FileManager.default.removeItem(atPath: staged)
        guard runTool("/usr/bin/ditto", [newApp, staged]).status == 0 else {
            finishFailure("Couldn’t stage the update."); return
        }
        _ = runTool("/usr/bin/xattr", ["-dr", "com.apple.quarantine", staged])

        DispatchQueue.main.async {
            self.setUpdaterHUD("Installing…")
            self.launchSwapHelperAndQuit(staged: staged, dmgPath: dmgPath)
        }
    }

    // Verify the downloaded update before installing it.  First a structural
    // integrity check, then — crucially — the update must satisfy the *running*
    // app's designated requirement, which pins the exact signing certificate by
    // hash.  A tampered or differently-signed image (even a look-alike cert with
    // the same name) fails and the install is aborted.
    private func verifyUpdateSignature(newApp: String) -> Bool {
        guard runTool("/usr/bin/codesign", ["--verify", "--deep", "--strict", newApp]).status == 0
        else { return false }
        guard let req = designatedRequirement(Bundle.main.bundlePath) else {
            return true   // running app has no requirement (ad-hoc/dev) → don't block
        }
        return runTool("/usr/bin/codesign", ["--verify", "-R=\(req)", newApp]).status == 0
    }

    // The bundle's designated requirement, e.g.
    //   identifier "com.quoth.app" and certificate leaf = H"…"
    private func designatedRequirement(_ path: String) -> String? {
        let out = runTool("/usr/bin/codesign", ["-d", "-r-", path]).output   // prints to stderr
        for line in out.components(separatedBy: .newlines) {
            if let r = line.range(of: "designated => ") {
                let req = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                return req.isEmpty ? nil : req
            }
        }
        return nil
    }

    @discardableResult
    private func runTool(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = args
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do { try task.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return (task.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    // Write a small helper that waits for this process to exit, swaps the staged
    // bundle into place, relaunches, and cleans up — then quit so it can proceed.
    private func launchSwapHelperAndQuit(staged: String, dmgPath: String) {
        let dest = Bundle.main.bundlePath
        let pid  = ProcessInfo.processInfo.processIdentifier
        let parent = (dest as NSString).deletingLastPathComponent
        let script = (updateWorkDir as NSString).appendingPathComponent("swap.sh")

        // Swap command; escalate via osascript only if the destination isn't
        // directly writable (e.g. Quoth lives in a protected /Applications).
        let swap: String
        if FileManager.default.isWritableFile(atPath: parent) {
            swap = "rm -rf \(shq(dest)) && ditto \(shq(staged)) \(shq(dest))"
        } else {
            let inner = "rm -rf \(shqd(dest)) && /usr/bin/ditto \(shqd(staged)) \(shqd(dest))"
            swap = "osascript -e 'do shell script \"\(inner)\" with administrator privileges'"
        }

        let body = """
        #!/bin/bash
        # Quoth self-update helper (auto-generated; safe to delete).
        for _ in $(seq 1 200); do kill -0 \(pid) 2>/dev/null || break; sleep 0.1; done
        if \(swap); then
            /usr/bin/xattr -dr com.apple.quarantine \(shq(dest)) 2>/dev/null
            /usr/bin/open \(shq(dest))
        else
            /usr/bin/open \(shq(dest)) 2>/dev/null   # fall back to relaunching the old app
        fi
        rm -rf \(shq(staged)) \(shq(dmgPath)) \(shq((updateWorkDir as NSString).appendingPathComponent("mnt")))
        rm -f \(shq(script))
        """
        do { try body.write(toFile: script, atomically: true, encoding: .utf8) }
        catch { finishFailure("Couldn’t prepare the installer."); return }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = [script]
        task.standardInput  = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError  = FileHandle.nullDevice
        do { try task.run() } catch { finishFailure("Couldn’t start the installer."); return }

        closeUpdaterHUD()
        NSApp.terminate(nil)   // helper is waiting on our PID — swaps once we're gone
    }

    private func finishFailure(_ message: String) {
        DispatchQueue.main.async {
            self.closeUpdaterHUD()
            self.updateInProgress = false
            self.showUpdateAlert(title: "Update", text: message, warning: true)
        }
    }

    // Single-quote a string for bash.
    private func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    // Escape a path for the inner double-quoted string of an AppleScript
    // `do shell script` (backslash then double-quote).
    private func shqd(_ s: String) -> String {
        "\\\"" + s.replacingOccurrences(of: "\\", with: "\\\\")
                  .replacingOccurrences(of: "\"", with: "\\\\\\\"") + "\\\""
    }

    // ── Update progress HUD ──
    private func showUpdaterHUD(_ message: String) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 96),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.title = "Quoth Update"
        w.isReleasedWhenClosed = false
        w.level = .floating
        w.center()
        let spinner = NSProgressIndicator(frame: NSRect(x: 20, y: 36, width: 24, height: 24))
        spinner.style = .spinning
        spinner.startAnimation(nil)
        let label = NSTextField(labelWithString: message)
        label.frame = NSRect(x: 56, y: 38, width: 244, height: 20)
        w.contentView?.addSubview(spinner)
        w.contentView?.addSubview(label)
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        updaterHUD = w
        updaterHUDLabel = label
    }

    private func setUpdaterHUD(_ message: String) { updaterHUDLabel?.stringValue = message }

    private func closeUpdaterHUD() {
        updaterHUD?.close()
        updaterHUD = nil
        updaterHUDLabel = nil
    }

}

// MARK: - Dictation panel

/// A non-activating panel that can still become key, so its text box accepts
/// typing/editing without activating Quoth — the app you were in stays the
/// paste target.
final class DictationPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Editable text view for the dictation panel.  Routes editing shortcuts
/// through the responder chain (Quoth is an accessory app with no Edit menu),
/// and maps ⏎ to Paste, ⌥⏎ to Copy, ⇧⏎ to a newline, Esc to cancel/dismiss.
final class DictationTextView: NSTextView {
    var onReturn: ((_ copyOnly: Bool) -> Void)?
    var onEscape: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch event.charactersIgnoringModifiers {
            case "x": if NSApp.sendAction(#selector(NSText.cut(_:)),    to: nil, from: self) { return true }
            case "c": if NSApp.sendAction(#selector(NSText.copy(_:)),   to: nil, from: self) { return true }
            case "v": if NSApp.sendAction(#selector(NSText.paste(_:)),  to: nil, from: self) { return true }
            case "a": if NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: self) { return true }
            case "z": if NSApp.sendAction(Selector(("undo:")),          to: nil, from: self) { return true }
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 36 {                    // Return
            if mods == .option { onReturn?(true); return }   // ⌥⏎ — copy only
            if mods.isEmpty { onReturn?(false); return }     // ⏎  — paste
            // ⇧⏎ falls through to NSTextView (inserts a newline)
        }
        if event.keyCode == 53 {                    // Esc
            onEscape?()
            return
        }
        super.keyDown(with: event)
    }
}

/// Pasteboard data provider: fires `onRead` when the target app actually pulls
/// the string off the pasteboard (our paste read receipt).
final class PasteboardPromise: NSObject, NSPasteboardItemDataProvider {
    let text: String
    var onRead: (() -> Void)?

    init(text: String) {
        self.text = text
        super.init()
    }

    func pasteboard(_ pasteboard: NSPasteboard?,
                    item: NSPasteboardItem,
                    provideDataForType type: NSPasteboard.PasteboardType) {
        pasteboard?.setString(text, forType: type)
        onRead?()
    }
}

/// Microphone capture via AVAudioEngine.  Emits mono float32 PCM chunks.
final class DictationRecorder {
    private let engine = AVAudioEngine()
    private var running = false
    var onChunk: ((Data, Double) -> Void)?
    var onError: ((String) -> Void)?

    static func requestPermission(completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                DispatchQueue.main.async { completion(ok) }
            }
        default:
            completion(false)
        }
    }

    func start() -> Bool {
        guard !running else { return true }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            onError?("No microphone input available.")
            return false
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            guard let self = self, let pcm = Self.monoFloat32(from: buffer) else { return }
            self.onChunk?(pcm, format.sampleRate)
        }
        engine.prepare()
        do {
            try engine.start()
            running = true
            return true
        } catch {
            input.removeTap(onBus: 0)
            onError?("Could not start the microphone: \(error.localizedDescription)")
            return false
        }
    }

    func stop() {
        guard running else { return }
        running = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    private static func monoFloat32(from buffer: AVAudioPCMBuffer) -> Data? {
        let frames = Int(buffer.frameLength)
        guard frames > 0, let channels = buffer.floatChannelData else { return nil }
        let count = Int(buffer.format.channelCount)
        var mono = [Float](repeating: 0, count: frames)
        if count == 1 {
            let src = channels[0]
            for i in 0..<frames { mono[i] = src[i] }
        } else {
            let inv = 1.0 / Float(count)
            for c in 0..<count {
                let src = channels[c]
                for i in 0..<frames { mono[i] += src[i] * inv }
            }
        }
        return mono.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}

/// Newline-delimited JSON client for `stt_server.py` over a Unix socket.
final class STTSocket {
    private var fd: Int32 = -1
    private let queue = DispatchQueue(label: "com.quoth.stt.socket")
    private var readSource: DispatchSourceRead?
    private var readBuffer = Data()
    var onEvent: (([String: Any]) -> Void)?
    var onDisconnect: ((String?) -> Void)?

    var isConnected: Bool { fd >= 0 }

    static var socketPath: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".local/share/quoth/stt.sock")
    }

    /// Blocking connect (call from a background queue).  Retries until timeout.
    func connect(timeout: TimeInterval) -> Bool {
        guard fd < 0 else { return true }
        let path = STTSocket.socketPath
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let s = socket(AF_UNIX, SOCK_STREAM, 0)
            if s >= 0 {
                var addr = sockaddr_un()
                addr.sun_family = sa_family_t(AF_UNIX)
                let pathBytes = Array(path.utf8)
                let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
                if pathBytes.count < maxLen {
                    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                        for (i, b) in pathBytes.enumerated() { raw[i] = b }
                        raw[pathBytes.count] = 0
                    }
                    let len = socklen_t(MemoryLayout<sockaddr_un>.size)
                    let rc = withUnsafePointer(to: &addr) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.connect(s, $0, len)
                        }
                    }
                    if rc == 0 {
                        fd = s
                        readBuffer = Data()
                        startReading()
                        return true
                    }
                }
                close(s)
            }
            usleep(100_000)
        }
        return false
    }

    private func startReading() {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.drainReads() }
        source.setCancelHandler { [weak self] in
            guard let self = self else { return }
            if self.fd >= 0 {
                close(self.fd)
                self.fd = -1
            }
        }
        readSource = source
        source.resume()
    }

    private func drainReads() {
        guard fd >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 65536)
        let n = read(fd, &buf, buf.count)
        if n > 0 {
            readBuffer.append(contentsOf: buf[0..<n])
            while let nl = readBuffer.firstIndex(of: 0x0A) {
                let lineData = readBuffer.subdata(in: readBuffer.startIndex..<nl)
                readBuffer.removeSubrange(readBuffer.startIndex...nl)
                if let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] {
                    DispatchQueue.main.async { [weak self] in self?.onEvent?(obj) }
                }
            }
        } else if n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR) {
            let src = readSource
            readSource = nil
            src?.cancel()
            DispatchQueue.main.async { [weak self] in
                self?.onDisconnect?("Transcription daemon closed the connection.")
            }
        }
    }

    func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        var line = data
        line.append(0x0A)
        queue.async { [weak self] in
            guard let self = self, self.fd >= 0 else { return }
            line.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let n = write(self.fd, base.advanced(by: offset), raw.count - offset)
                    if n > 0 {
                        offset += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
            }
        }
    }

    func disconnect() {
        queue.async { [weak self] in
            guard let self = self else { return }
            if let src = self.readSource {
                self.readSource = nil
                src.cancel()
            } else if self.fd >= 0 {
                close(self.fd)
                self.fd = -1
            }
        }
    }
}

/// Owns the dictation panel, microphone capture, STT socket, the managed
/// `stt_server.py` process, live text rendering and paste delivery.
final class DictationPanelController: NSWindowController, NSWindowDelegate {
    private let configProvider: () -> Config
    private let panel: DictationPanel
    private let statusLabel = NSTextField(labelWithString: "")
    private var textView: DictationTextView!
    private let recordButton = NSButton(title: "Record", target: nil, action: nil)
    private let cleanButton  = NSButton(title: "Clean Up", target: nil, action: nil)
    private let copyButton   = NSButton(title: "Copy", target: nil, action: nil)
    private let pasteButton  = NSButton(title: "Paste", target: nil, action: nil)
    private let clearButton  = NSButton(title: "Clear", target: nil, action: nil)

    private let recorder = DictationRecorder()
    private var socket: STTSocket?
    private var daemonProcess: Process?
    private var targetApp: NSRunningApplication?
    private var isRecording = false
    private var awaitingFinal = false
    private var pendingAction: PendingAction = .none
    private var pasteGeneration = 0
    private var savedPasteboard: [NSPasteboardItem]?
    private var promise: PasteboardPromise?

    private enum PendingAction { case none, afterFinal, manualClean }

    private var venvPython: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".local/share/quoth/venv/bin/python3")
    }

    private var serverPath: String {
        ((NSHomeDirectory() as NSString).appendingPathComponent(".local/bin") as NSString)
            .appendingPathComponent("stt_server.py")
    }

    init(configProvider: @escaping () -> Config) {
        self.configProvider = configProvider
        let w: CGFloat = 560
        let h: CGFloat = 300
        panel = DictationPanel(
            contentRect: NSRect(x: 0, y: 0, width: w, height: h),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.title = "Dictation"
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        super.init(window: panel)
        panel.delegate = self
        buildUI(width: w, height: h)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    private func buildUI(width w: CGFloat, height h: CGFloat) {
        guard let content = panel.contentView else { return }

        statusLabel.frame = NSRect(x: 16, y: h - 30, width: w - 32, height: 18)
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.autoresizingMask = [.width, .minYMargin]
        statusLabel.stringValue = "Hold ⌥⇧' to talk, or press Record."
        content.addSubview(statusLabel)

        let scroll = NSScrollView(frame: NSRect(x: 16, y: 50, width: w - 32, height: h - 88))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.autoresizingMask = [.width, .height]
        content.addSubview(scroll)

        textView = DictationTextView(frame: NSRect(x: 0, y: 0, width: w - 32, height: h - 88))
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: 14)
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: w - 32,
                                                       height: CGFloat.greatestFiniteMagnitude)
        textView.onReturn = { [weak self] copyOnly in
            if copyOnly { self?.copyOnly() } else { self?.pasteNow() }
        }
        textView.onEscape = { [weak self] in self?.escapePressed() }
        scroll.documentView = textView

        recordButton.frame = NSRect(x: 16, y: 12, width: 90, height: 28)
        recordButton.bezelStyle = .rounded
        recordButton.target = self
        recordButton.action = #selector(recordPressed)
        content.addSubview(recordButton)

        cleanButton.frame = NSRect(x: 114, y: 12, width: 90, height: 28)
        cleanButton.bezelStyle = .rounded
        cleanButton.target = self
        cleanButton.action = #selector(cleanUpPressed)
        content.addSubview(cleanButton)

        clearButton.frame = NSRect(x: 212, y: 12, width: 70, height: 28)
        clearButton.bezelStyle = .rounded
        clearButton.target = self
        clearButton.action = #selector(clearPressed)
        content.addSubview(clearButton)

        copyButton.frame = NSRect(x: w - 190, y: 12, width: 80, height: 28)
        copyButton.bezelStyle = .rounded
        copyButton.target = self
        copyButton.action = #selector(copyPressed)
        copyButton.autoresizingMask = [.minXMargin]
        content.addSubview(copyButton)

        pasteButton.frame = NSRect(x: w - 104, y: 12, width: 88, height: 28)
        pasteButton.bezelStyle = .rounded
        pasteButton.target = self
        pasteButton.action = #selector(pastePressed)
        pasteButton.autoresizingMask = [.minXMargin]
        content.addSubview(pasteButton)

        refreshButtons()
    }

    func show() {
        if panel.isVisible == false { panel.center() }
        panel.orderFrontRegardless()
        panel.makeKey()
        if textView.isEditable { panel.makeFirstResponder(textView) }
        refreshButtons()
    }

    func shutdown() {
        if isRecording { recorder.stop() }
        isRecording = false
        awaitingFinal = false
        socket?.disconnect()
        socket = nil
        daemonProcess?.terminate()
        daemonProcess = nil
    }

    // MARK: Recording lifecycle

    func startRecording() {
        guard !isRecording, !awaitingFinal, pendingAction == .none else { return }
        guard FileManager.default.isExecutableFile(atPath: venvPython) else {
            setStatus("Local TTS/STT is not installed. Choose Install Local TTS… from the menu.")
            return
        }
        // Remember the app we're dictating into (the panel never activates Quoth).
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            targetApp = front
        }
        pendingAction = .none
        isRecording = true
        awaitingFinal = false
        textView.isEditable = false
        textView.textStorage?.setAttributedString(NSAttributedString())
        setStatus("Requesting microphone…")
        refreshButtons()
        DictationRecorder.requestPermission { [weak self] ok in
            guard let self = self else { return }
            guard ok else {
                self.isRecording = false
                self.setStatus("Microphone access is denied. Enable Quoth in System Settings → Privacy & Security → Microphone.")
                self.refreshButtons()
                return
            }
            self.beginCapture()
        }
    }

    private func beginCapture() {
        setStatus("Starting…")
        ensureConnected { [weak self] ok in
            guard let self = self else { return }
            guard ok, let sock = self.socket else {
                self.isRecording = false
                self.setStatus("Could not start the transcription daemon. Check ~/.local/share/quoth/stt.log.")
                self.refreshButtons()
                return
            }
            let cfg = self.configProvider()
            sock.send(["cmd": "start",
                       "model": cfg.sttModel,
                       "language": cfg.sttLanguage,
                       "clean_fillers": cfg.sttCleanup])
            self.recorder.onChunk = { [weak self] data, sampleRate in
                guard let self = self, self.isRecording else { return }
                self.socket?.send(["cmd": "audio",
                                   "pcm": data.base64EncodedString(),
                                   "sample_rate": sampleRate])
            }
            self.recorder.onError = { [weak self] msg in
                DispatchQueue.main.async { self?.setStatus(msg) }
            }
            guard self.recorder.start() else {
                self.isRecording = false
                self.refreshButtons()
                return
            }
            self.setStatus("Listening… release ⌥⇧' to finish.")
            self.refreshButtons()
        }
    }

    /// Called on key-up (or Stop).  Stops the mic and asks for the final pass.
    func finishRecording() {
        guard isRecording else { return }
        isRecording = false
        recorder.stop()
        if let sock = socket, sock.isConnected {
            awaitingFinal = true
            pendingAction = .none
            setStatus("Transcribing…")
            refreshButtons()
            sock.send(["cmd": "stop"])
        } else {
            awaitingFinal = false
            setStatus("Nothing recorded.")
            refreshButtons()
        }
    }

    private func cancelRecording() {
        if isRecording {
            isRecording = false
            recorder.stop()
            socket?.send(["cmd": "cancel"])
        }
        awaitingFinal = false
        pendingAction = .none
        textView.isEditable = true
        textView.textStorage?.setAttributedString(NSAttributedString())
        setStatus("Cancelled.")
        refreshButtons()
    }

    // MARK: STT daemon / socket

    private func ensureConnected(completion: @escaping (Bool) -> Void) {
        if let s = socket, s.isConnected {
            completion(true)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let s = STTSocket()
            s.onEvent = { [weak self] event in self?.handleEvent(event) }
            s.onDisconnect = { [weak self] msg in self?.handleDisconnect(msg) }
            if s.connect(timeout: 1.0) {
                DispatchQueue.main.async {
                    self.socket = s
                    completion(true)
                }
                return
            }
            self.spawnDaemonIfNeeded()
            let ok = s.connect(timeout: 20.0)
            DispatchQueue.main.async {
                if ok {
                    self.socket = s
                    completion(true)
                } else {
                    completion(false)
                }
            }
        }
    }

    /// Called on a background queue.
    private func spawnDaemonIfNeeded() {
        if let p = daemonProcess, p.isRunning { return }
        guard FileManager.default.isExecutableFile(atPath: venvPython),
              FileManager.default.fileExists(atPath: serverPath) else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: venvPython)
        task.arguments = [serverPath, "--managed"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            daemonProcess = task
        } catch {
            daemonProcess = nil
        }
    }

    private func handleDisconnect(_ message: String?) {
        socket = nil
        if isRecording {
            isRecording = false
            recorder.stop()
            setStatus(message ?? "Transcription daemon disconnected.")
            refreshButtons()
        } else if awaitingFinal {
            awaitingFinal = false
            pendingAction = .none
            setStatus(message ?? "Transcription daemon disconnected.")
            refreshButtons()
        }
    }

    private func handleEvent(_ event: [String: Any]) {
        let type = event["type"] as? String ?? ""
        switch type {
        case "ready":
            if isRecording { setStatus("Listening… release ⌥⇧' to finish.") }

        case "partial":
            guard isRecording else { return }
            renderLive(stable: event["stable"] as? String ?? "",
                       tentative: event["tentative"] as? String ?? "")

        case "final":
            guard awaitingFinal else { return }
            awaitingFinal = false
            let text = event["text"] as? String ?? ""
            setFinalText(text)
            let cfg = configProvider()
            if cfg.sttAICleanup && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                pendingAction = .afterFinal
                setStatus("Cleaning up with AI…")
                refreshButtons()
                socket?.send(["cmd": "llm_clean", "text": text])
            } else {
                pendingAction = .none
                setStatusReady()
                refreshButtons()
            }

        case "cleaned":
            guard !isRecording, !awaitingFinal else { return }
            let text = event["text"] as? String ?? ""
            if pendingAction == .afterFinal || pendingAction == .manualClean {
                pendingAction = .none
                setFinalText(text)
                setStatusReady()
                refreshButtons()
            }

        case "cancelled":
            isRecording = false
            awaitingFinal = false
            pendingAction = .none
            setStatus("Cancelled.")
            refreshButtons()

        case "error":
            isRecording = false
            awaitingFinal = false
            pendingAction = .none
            setStatus("Error: \(event["message"] as? String ?? "unknown")")
            refreshButtons()

        default:
            break
        }
    }

    // MARK: Text rendering

    private func renderLive(stable: String, tentative: String) {
        guard !textView.isEditable else { return }
        let font = NSFont.systemFont(ofSize: 14)
        let out = NSMutableAttributedString()
        if !stable.isEmpty {
            out.append(NSAttributedString(string: stable, attributes: [
                .font: font, .foregroundColor: NSColor.labelColor,
            ]))
            if !tentative.isEmpty {
                out.append(NSAttributedString(string: " ", attributes: [.font: font]))
            }
        }
        if !tentative.isEmpty {
            out.append(NSAttributedString(string: tentative, attributes: [
                .font: font, .foregroundColor: NSColor.secondaryLabelColor,
            ]))
        }
        textView.textStorage?.setAttributedString(out)
    }

    private func setFinalText(_ text: String) {
        textView.isEditable = true
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14),
            .foregroundColor: NSColor.labelColor,
        ]
        textView.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attrs))
        textView.typingAttributes = attrs
        panel.makeFirstResponder(textView)
        refreshButtons()
    }

    private func currentText() -> String { textView.string }

    private func setStatus(_ text: String) {
        statusLabel.stringValue = text
    }

    private func setStatusReady() {
        if let name = targetApp?.localizedName {
            setStatus("Ready. Edit, then ⏎ pastes into \(name) · ⇧⏎ newline · ⌥⏎ copy")
        } else {
            setStatus("Ready. Edit, then ⏎ to paste · ⇧⏎ newline · ⌥⏎ copy")
        }
    }

    private func refreshButtons() {
        let hasText = !currentText().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        recordButton.title = isRecording ? "Stop" : "Record"
        recordButton.isEnabled = !awaitingFinal && pendingAction == .none
        let canActOnText = !isRecording && !awaitingFinal && hasText
        cleanButton.isEnabled = canActOnText && pendingAction == .none
        copyButton.isEnabled = canActOnText && pendingAction == .none
        pasteButton.isEnabled = canActOnText && pendingAction == .none
        clearButton.isEnabled = !isRecording && !awaitingFinal && hasText && pendingAction == .none
    }

    // MARK: Button actions

    @objc private func recordPressed() {
        if isRecording { finishRecording() } else { startRecording() }
    }

    @objc private func cleanUpPressed() {
        let text = currentText()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if isRecording {
            finishRecording()
            return
        }
        pendingAction = .manualClean
        setStatus("Cleaning up with AI…")
        refreshButtons()
        ensureConnected { [weak self] ok in
            guard let self = self else { return }
            if ok {
                self.socket?.send(["cmd": "llm_clean", "text": text])
            } else {
                self.pendingAction = .none
                self.setStatus("Could not reach the cleanup daemon.")
                self.refreshButtons()
            }
        }
    }

    @objc private func copyPressed() { copyOnly() }

    @objc private func pastePressed() { pasteNow() }

    @objc private func clearPressed() {
        pendingAction = .none
        textView.isEditable = true
        textView.textStorage?.setAttributedString(NSAttributedString())
        setStatus("Hold ⌥⇧' to talk, or press Record.")
        refreshButtons()
    }

    private func escapePressed() {
        if isRecording || awaitingFinal {
            cancelRecording()
        } else {
            panel.orderOut(nil)
        }
    }

    private func copyOnly() {
        let text = currentText()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        pasteGeneration += 1
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        setStatus("Copied to clipboard.")
    }

    // MARK: Paste delivery

    private func pasteNow() {
        let text = currentText()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let pb = NSPasteboard.general

        // Snapshot every clipboard item and type so it can be restored after
        // the target app has read the transcript.
        savedPasteboard = pb.pasteboardItems?.compactMap { item -> NSPasteboardItem? in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        }
        pasteGeneration += 1
        let gen = pasteGeneration

        pb.clearContents()
        let p = PasteboardPromise(text: text)
        promise = p
        let item = NSPasteboardItem()
        item.setDataProvider(p, forTypes: [.string])
        for marker in ["org.nspasteboard.TransientType",
                       "org.nspasteboard.ConcealedType",
                       "org.nspasteboard.AutoGeneratedType"] {
            item.setString("", forType: NSPasteboard.PasteboardType(marker))
        }
        pb.writeObjects([item])
        let ourChange = pb.changeCount

        p.onRead = { [weak self] in
            guard let self = self, self.pasteGeneration == gen else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                guard self.pasteGeneration == gen else { return }
                if pb.changeCount == ourChange {
                    pb.clearContents()
                    if let saved = self.savedPasteboard, !saved.isEmpty {
                        pb.writeObjects(saved)
                    }
                    self.savedPasteboard = nil
                }
            }
        }

        // Return focus to the app we were dictating into if it moved.
        if let target = targetApp, !target.isTerminated,
           NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier {
            if #available(macOS 14.0, *) {
                target.activate()
            } else {
                target.activate(options: [.activateIgnoringOtherApps])
            }
            usleep(150_000)
        }

        // Synthesized ⌘V.  No delivery ack exists for CGEvent; the pasteboard
        // promise's onRead is our read receipt.
        let src = CGEventSource(stateID: .hidSystemState)
        let vDown = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: true)
        vDown?.flags = .maskCommand
        let vUp = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: false)
        vUp?.flags = .maskCommand
        vDown?.post(tap: .cgAnnotatedSessionEventTap)
        usleep(3_000)
        vUp?.post(tap: .cgAnnotatedSessionEventTap)

        // If nothing read the promise, leave the transcript on the clipboard as
        // a plain string so a manual paste still works.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self = self, self.pasteGeneration == gen else { return }
            if pb.changeCount == ourChange {
                pb.clearContents()
                pb.setString(text, forType: .string)
                self.promise = nil
                self.savedPasteboard = nil
                self.setStatus("The target app didn't read the paste — transcript left on the clipboard.")
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        if isRecording {
            isRecording = false
            recorder.stop()
            socket?.send(["cmd": "cancel"])
        }
        awaitingFinal = false
        pendingAction = .none
    }
}

// MARK: - Voice Mixer panel

/// A small panel with one slider per Kokoro voice. The user sets each voice's
/// weight; Preview speaks a sample with the current blend, Save writes the
/// normalized spec ("am_eric:0.70,af_heart:0.30") back to the config.
final class VoiceMixerController: NSWindowController, NSWindowDelegate {
    private var sliders: [NSSlider] = []
    private var rowValueLabels: [NSTextField] = []
    private let footer = NSTextField(labelWithString: "")

    private let onPreview: (String) -> Void
    private let onSave:    (String) -> Void
    private let onClose:   () -> Void

    init(initial: [String: Double],
         onPreview: @escaping (String) -> Void,
         onSave:    @escaping (String) -> Void,
         onClose:   @escaping () -> Void) {
        self.onPreview = onPreview
        self.onSave    = onSave
        self.onClose   = onClose

        let width:  CGFloat = 460
        let rowH:   CGFloat = 30
        let topPad: CGFloat = 56          // header band
        let botPad: CGFloat = 64          // footer + buttons
        let height = topPad + CGFloat(kokoroVoices.count) * rowH + botPad

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        win.title = "Voice Mixer"
        win.isReleasedWhenClosed = false
        super.init(window: win)
        win.delegate = self

        let content = win.contentView!

        let header = NSTextField(wrappingLabelWithString:
            "Blend Kokoro voices. Set each voice\u{2019}s weight, then Preview or Save. "
            + "Weights are normalized, so only their ratio matters.")
        header.frame = NSRect(x: 20, y: height - 50, width: width - 40, height: 36)
        header.font = .systemFont(ofSize: 11)
        header.textColor = .secondaryLabelColor
        content.addSubview(header)

        for (i, v) in kokoroVoices.enumerated() {
            let y = height - topPad - CGFloat(i + 1) * rowH + 4

            let name = NSTextField(labelWithString: v.name)
            name.frame = NSRect(x: 20, y: y, width: 168, height: 20)
            name.font = .systemFont(ofSize: 12)
            name.lineBreakMode = .byTruncatingTail
            content.addSubview(name)

            let slider = NSSlider(value: (initial[v.id] ?? 0) * 100,
                                  minValue: 0, maxValue: 100,
                                  target: self, action: #selector(sliderMoved))
            slider.frame = NSRect(x: 196, y: y, width: width - 196 - 72, height: 20)
            slider.tag = i
            content.addSubview(slider)
            sliders.append(slider)

            let val = NSTextField(labelWithString: "0")
            val.frame = NSRect(x: width - 64, y: y, width: 44, height: 20)
            val.alignment = .right
            val.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            val.textColor = .secondaryLabelColor
            content.addSubview(val)
            rowValueLabels.append(val)
        }

        footer.frame = NSRect(x: 20, y: 46, width: width - 40, height: 18)
        footer.font = .systemFont(ofSize: 11)
        footer.textColor = .secondaryLabelColor
        footer.lineBreakMode = .byTruncatingTail
        content.addSubview(footer)

        let reset = NSButton(title: "Reset", target: self, action: #selector(resetTapped))
        reset.frame = NSRect(x: 20, y: 12, width: 80, height: 28)
        reset.bezelStyle = .rounded
        content.addSubview(reset)

        let preview = NSButton(title: "Preview", target: self, action: #selector(previewTapped))
        preview.frame = NSRect(x: width - 210, y: 12, width: 92, height: 28)
        preview.bezelStyle = .rounded
        content.addSubview(preview)

        let save = NSButton(title: "Save", target: self, action: #selector(saveTapped))
        save.frame = NSRect(x: width - 110, y: 12, width: 90, height: 28)
        save.bezelStyle = .rounded
        save.keyEquivalent = "\r"
        content.addSubview(save)

        refreshLabels()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    // Active (id, rawWeight) pairs for sliders above ~0.
    private func activeWeights() -> [(id: String, w: Double)] {
        var out: [(String, Double)] = []
        for (i, v) in kokoroVoices.enumerated() where sliders[i].doubleValue >= 0.5 {
            out.append((v.id, sliders[i].doubleValue))
        }
        return out
    }

    // "am_eric" for a single voice, else "am_eric:0.70,af_heart:0.30".
    private func blendSpec() -> String? {
        let active = activeWeights()
        guard !active.isEmpty else { return nil }
        if active.count == 1 { return active[0].id }
        let total = active.reduce(0) { $0 + $1.w }
        return active.map { "\($0.id):\(String(format: "%.2f", $0.w / total))" }
            .joined(separator: ",")
    }

    private func refreshLabels() {
        for (i, _) in kokoroVoices.enumerated() {
            rowValueLabels[i].stringValue = "\(Int(sliders[i].doubleValue.rounded()))"
        }
        if let spec = blendSpec() {
            footer.stringValue = "Mix: " + blendSummary(spec)
        } else {
            footer.stringValue = "Set at least one voice above 0%."
        }
    }

    @objc private func sliderMoved() { refreshLabels() }

    @objc private func resetTapped() {
        sliders.forEach { $0.doubleValue = 0 }
        refreshLabels()
    }

    @objc private func previewTapped() {
        guard let spec = blendSpec() else { NSSound.beep(); return }
        onPreview(spec)
    }

    @objc private func saveTapped() {
        guard let spec = blendSpec() else { NSSound.beep(); return }
        onSave(spec)
        window?.close()
    }

    func windowWillClose(_ notification: Notification) { onClose() }
}

// MARK: - Entry point

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
