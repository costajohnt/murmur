import Foundation

/// Cleanup tone presets. Every preset keeps the
/// FULL faithful "reformat, don't answer" core — they only append a style
/// layer on top (see `OllamaClient.systemPrompt(for:)`), so none of them can
/// weaken the don't-answer / don't-invent guard.
enum TonePreset: String, CaseIterable, Identifiable {
    case faithful
    case polished
    case casual

    var id: String { rawValue }

    var label: String {
        switch self {
        case .faithful: return "Faithful"
        case .polished: return "Polished"
        case .casual: return "Casual"
        }
    }

    var summary: String {
        switch self {
        case .faithful: return "Fix punctuation and fillers, leave your wording alone."
        case .polished: return "Also tighten grammar so it reads cleanly, without changing meaning."
        case .casual: return "Keep the relaxed spoken tone, just clean it up."
        }
    }
}

/// How much post-ASR cleanup to run. Trades latency for polish:
/// `.off` skips the LLM entirely (instant, raw transcript); `.light` runs the
/// LLM with the tightened formatter prompt but NO dictation-history context
/// (punctuation/capitalization only, no cold-context feedback loop); `.full`
/// is the history-aware path. The unwritten-key default is RAM-gated (see
/// `AppSettings.cleanupMode`) so low-memory Macs default Off.
enum CleanupMode: String, CaseIterable, Identifiable {
    case off
    case light
    case full

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "Off"
        case .light: return "Light"
        case .full: return "Full"
        }
    }

    var summary: String {
        switch self {
        case .off: return "Off — instant, raw transcript"
        case .light: return "Light — punctuation only, no history"
        case .full: return "Full — uses your dictation history"
        }
    }
}

/// The fixed global-hotkey choices (a small fixed set instead of a full
/// shortcut recorder).
/// Carbon virtual key codes + modifier masks, registered via
/// `RegisterEventHotKey`, which needs NO Input Monitoring or Accessibility
/// permission (unlike an NSEvent global monitor).
enum HotkeyBinding: String, CaseIterable, Identifiable {
    case optionSpace
    case controlOptionSpace
    case commandShiftSpace
    case optionD
    /// Bare F13/F14, no modifier: for a mapped external device (e.g. a
    /// Bluetooth remote remapped via Karabiner-Elements) rather than typing.
    /// F13/F14 have no physical key on virtually any keyboard, so there's
    /// zero collision risk with normal typing even with no modifier.
    case f13
    case f14

    var id: String { rawValue }

    var label: String {
        switch self {
        case .optionSpace: return "⌥ Space"
        case .controlOptionSpace: return "⌃⌥ Space"
        case .commandShiftSpace: return "⌘⇧ Space"
        case .optionD: return "⌥ D"
        case .f13: return "F13"
        case .f14: return "F14"
        }
    }

    /// Carbon virtual key code (kVK_Space = 49, kVK_ANSI_D = 2, kVK_F13 =
    /// 105, kVK_F14 = 107 — verified against the real HIToolbox constants,
    /// not hardcoded from memory).
    var keyCode: UInt32 {
        switch self {
        case .optionSpace, .controlOptionSpace, .commandShiftSpace: return 49
        case .optionD: return 2
        case .f13: return 105
        case .f14: return 107
        }
    }

    /// Carbon modifier mask (cmdKey 0x100, shiftKey 0x200, optionKey 0x800,
    /// controlKey 0x1000). Raw values so this file stays Foundation-only.
    /// F13/F14 use 0 (no modifier) — they're bare-key bindings by design.
    var carbonModifiers: UInt32 {
        switch self {
        case .optionSpace: return 0x800
        case .controlOptionSpace: return 0x1000 | 0x800
        case .commandShiftSpace: return 0x100 | 0x200
        case .optionD: return 0x800
        case .f13, .f14: return 0
        }
    }
}

/// UserDefaults-backed settings. SettingsView binds
/// via @AppStorage with these keys; the pipeline reads through these statics
/// so changes apply live, no restart. The zero-config defaults (no keys
/// written) are exactly today's behavior: Auto model, Faithful tone, hotkey
/// off. Launch-at-login is not stored here — it's derived from
/// SMAppService.mainApp.status, the source of truth.
enum AppSettings {
    static let cleanupModeKey = "cleanupMode"
    static let cleanupModelOverrideKey = "cleanupModelOverride"
    static let tonePresetKey = "tonePreset"
    static let hotkeyEnabledKey = "hotkeyEnabled"
    static let hotkeyBindingKey = "hotkeyBinding"
    static let hasCompletedOnboardingKey = "hasCompletedOnboarding"
    static let silenceAutoStopSecondsKey = "silenceAutoStopSeconds"
    static let recordIndefinitelyKey = "recordIndefinitely"
    static let brainstemURLKey = "brainstemURL"
    static let preferredInputDeviceUIDKey = "preferredInputDeviceUID"
    static let pushToTalkKey = "pushToTalk"
    static let checkForUpdatesKey = "checkForUpdates"
    static let lastUpdateCheckKey = "lastUpdateCheck"
    static let sendWordKey = "sendWord"
    static let wakeWordEnabledKey = "wakeWordEnabled"
    static let wakePhraseKey = "wakePhrase"

    /// Every read/write in this type goes through here. Tests swap in a
    /// throwaway suite so they never touch the user's real preferences.
    /// SettingsView's @AppStorage still binds to .standard directly.
    static var defaults: UserDefaults = .standard

    /// One-time launch cleanup of stored values that no longer parse (e.g. a
    /// tone preset removed in a later version). The pipeline already falls back
    /// to `.faithful` for unknown raw values, but SettingsView's @AppStorage
    /// binds to the raw string directly, so a stale value would render the Tone
    /// picker with no selected segment. Removing the key restores the
    /// unwritten-key default everywhere.
    static func migrateStaleValues() {
        if let raw = defaults.string(forKey: tonePresetKey), TonePreset(rawValue: raw) == nil {
            Log.log("settings: removing stale tone preset \"\(raw)\", reverting to default")
            defaults.removeObject(forKey: tonePresetKey)
        }
    }

    /// First-run gate for the permissions guide.
    /// Defaults to false (unwritten key) so a fresh install shows onboarding
    /// exactly once; set true when the user dismisses it.
    static var hasCompletedOnboarding: Bool {
        get { defaults.bool(forKey: hasCompletedOnboardingKey) }
        set { defaults.set(newValue, forKey: hasCompletedOnboardingKey) }
    }

    /// Shared RAM gate for both the cleanup-mode default (below) and
    /// OllamaClient's model choice — keeping one threshold means tuning it
    /// only requires touching one site.
    static var isHighMemoryMachine: Bool {
        ProcessInfo.processInfo.physicalMemory > 32 * 1024 * 1024 * 1024
    }

    /// How much cleanup to run on the next dictation. Defaults to `.off`
    /// so Murmur works out of the box with just Parakeet and no Ollama
    /// dependency. Users who want LLM cleanup can enable it in Settings.
    /// Once the user picks a mode the stored value wins.
    static var cleanupMode: CleanupMode {
        if let raw = defaults.string(forKey: cleanupModeKey),
           let mode = CleanupMode(rawValue: raw) {
            return mode
        }
        return .off
    }

    /// nil = Auto (the RAM-based resolve). Stored as "" for @AppStorage.
    static var cleanupModelOverride: String? {
        let value = defaults.string(forKey: cleanupModelOverrideKey) ?? ""
        return value.isEmpty ? nil : value
    }

    static var tonePreset: TonePreset {
        defaults.string(forKey: tonePresetKey).flatMap(TonePreset.init(rawValue:)) ?? .faithful
    }

    static var hotkeyEnabled: Bool {
        defaults.bool(forKey: hotkeyEnabledKey)
    }

    /// Hold the hotkey to record, release to stop. Off = the hotkey toggles.
    static var pushToTalk: Bool {
        defaults.bool(forKey: pushToTalkKey)
    }

    /// Opt-in (default off): checking contacts GitHub, and Murmur's promise
    /// is that nothing leaves the Mac unless the user asks for it.
    static var checkForUpdates: Bool {
        defaults.bool(forKey: checkForUpdatesKey)
    }

    static var hotkeyBinding: HotkeyBinding {
        defaults.string(forKey: hotkeyBindingKey).flatMap(HotkeyBinding.init(rawValue:)) ?? .optionSpace
    }

    /// SettingsView's @AppStorage default must match this exactly — it reads
    /// the same key as its own storage, independent of this getter.
    static let defaultSilenceAutoStopSeconds = 10.0

    /// Seconds of sustained near-silence before a listening recording
    /// auto-stops via the same path as a manual pill tap. 0 disables
    /// auto-stop. Read via `object(forKey:)` rather than `double(forKey:)` so
    /// an explicit user-chosen 0 (off) is distinguishable from an unwritten
    /// key — `double(forKey:)` returns 0.0 for both.
    /// Reads 0 while `recordIndefinitely` is on.
    static var silenceAutoStopSeconds: Double {
        if recordIndefinitely { return 0 }
        return (defaults.object(forKey: silenceAutoStopSecondsKey) as? Double) ?? defaultSilenceAutoStopSeconds
    }

    /// Opt-in: a recording runs until the user stops it, with no silence
    /// auto-stop and no `AudioRecorder.maxRecordingSeconds` cap (~230 MB of
    /// memory per hour). Default off. Wake-word dictations still stop on
    /// silence, since nothing else would end them.
    static var recordIndefinitely: Bool {
        defaults.bool(forKey: recordIndefinitelyKey)
    }

    /// Base URL of the brainstem vault-capture endpoint (e.g.
    /// "http://brainstem.example.ts.net"), no trailing "/capture". Empty
    /// (the unwritten-key default) means the "note to self" routing feature
    /// is entirely off: dictations paste like normal, prefix included.
    static var brainstemURL: String {
        defaults.string(forKey: brainstemURLKey) ?? ""
    }

    /// Word(s) that, said at the end of a dictation, press Return after the
    /// paste (e.g. "send" to submit in a terminal or chat box). Off (empty)
    /// until the user sets one, for every dictation path: a wake-word
    /// default would let ambient audio (a TV, a call) say the wake phrase
    /// then "send" and press Return in the focused app, terminals included.
    // ponytail: handsFree is unused today; kept so callers name the path
    // and the tests pin the wake-word case to off.
    static func sendWord(handsFree: Bool) -> String {
        (defaults.string(forKey: sendWordKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Hands-free: keep the mic open while idle and start dictating when the
    /// wake phrase is heard. Off by default (always-on mic).
    static var wakeWordEnabled: Bool {
        defaults.bool(forKey: wakeWordEnabledKey)
    }

    /// SettingsView's @AppStorage default must match this.
    static let defaultWakePhrase = "hey murmur"

    static var wakePhrase: String {
        let value = (defaults.string(forKey: wakePhraseKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? defaultWakePhrase : value
    }

    /// Persistent UID of the CoreAudio input device Murmur should record from.
    /// Empty (the unwritten-key default) means "System Default" — today's
    /// behavior, where AVAudioEngine binds to whatever macOS marks as the
    /// default input. A stored UID (e.g. the RØDE NT-USB Mini) is re-bound in
    /// `AudioRecorder.start()` whenever that device is connected; if it's
    /// unplugged the recorder silently falls back to the system default.
    static var preferredInputDeviceUID: String {
        get { defaults.string(forKey: preferredInputDeviceUIDKey) ?? "" }
        set { defaults.set(newValue, forKey: preferredInputDeviceUIDKey) }
    }
}
