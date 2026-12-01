import AVFoundation
import CoreAudio
import Foundation

/// Records microphone input via AVAudioEngine, converting to 16 kHz mono
/// Float32 (what Parakeet expects). Samples accumulate in memory; `stop()`
/// returns them. `writeWav` persists them as a 16-bit PCM WAV for history /
/// v2 re-transcribe.
final class AudioRecorder {
    static let sampleRate = 16_000.0

    private let engine = AVAudioEngine()
    private var samples: [Float] = []
    private let lock = NSLock()
    /// False for the wake-word listener: it consumes audio through `onChunk`
    /// and runs for hours, so nothing accumulates and the length cap never
    /// applies.
    private let accumulates: Bool

    /// Guarded by `lock`. `.starting` is a distinct state because binding an
    /// input device itself posts a configuration-change notification — without
    /// it the observer below would tear down the engine `start()` is still
    /// setting up.
    enum RecordingState { case idle, starting, recording }
    private var recordingState: RecordingState = .idle
    /// Guarded by `lock`. Set when a route change stops a recording, so the
    /// following `stop()` also resets the engine. Without the reset the next
    /// `start()` built its tap on the graph from before the change (#57).
    private var needsEngineReset = false
    /// Guarded by `lock`. When `engine.start()` returned for this recording.
    private var engineStartedAt: Date?
    /// Starting an engine on a freshly bound device posts one more
    /// configuration change shortly after `start()` returns, while audio keeps
    /// flowing. A change inside this window with the engine still running is
    /// that echo, not a route change.
    private static let startEchoWindow: TimeInterval = 1.0
    private var configurationObserver: NSObjectProtocol?

    init(accumulates: Bool = true) {
        self.accumulates = accumulates
        // AVAudioEngine posts this whenever the audio graph changes under it:
        // the default input switched, a device was unplugged, a Bluetooth mic
        // connected. Without reacting, a recording in progress keeps pulling
        // buffers from a device that is gone (#37).
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            // Hop to the main actor so the reset serializes with start()/
            // stop(), which run there too. Reacting on the posting thread let
            // an idle-state check race a start() that began right after it.
            Task { @MainActor in self?.handleConfigurationChange() }
        }
    }

    deinit {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
    }

    /// Live audio level (0..1, dB-mapped + attack/decay smoothed), computed in
    /// the existing input tap — no second tap. Set on the main thread, called
    /// on the audio thread; both sides go through `lock` (same one guarding
    /// `samples`) since a plain var would let the audio thread read a torn/
    /// stale reference while the main thread reassigns it. The consumer is
    /// responsible for hopping to the main actor.
    var onLevel: ((Float) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onLevel }
        set { lock.lock(); defer { lock.unlock() }; _onLevel = newValue }
    }
    private var _onLevel: ((Float) -> Void)?
    private var smoothedLevel: Float = 0

    /// Why a recording stopped itself.
    enum AutoStopReason {
        /// Sustained near-silence for `AppSettings.silenceAutoStopSeconds`.
        case silence
        /// Hit `maxRecordingSeconds`; the buffer is not allowed to grow further.
        case maxDuration
        /// The audio route changed mid-recording — the device this tap is
        /// attached to is gone or was switched.
        case deviceChanged
    }

    /// Fires at most once per recording when the recording stops itself:
    /// sustained near-silence or the length cap (audio thread), or a route
    /// change (main actor).
    /// Same cross-thread setup/guard as `onLevel` above. The consumer is
    /// responsible for hopping to the main actor and driving the same
    /// stop-and-process path as a manual stop.
    var onAutoStop: ((AutoStopReason) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onAutoStop }
        set { lock.lock(); defer { lock.unlock() }; _onAutoStop = newValue }
    }
    private var _onAutoStop: ((AutoStopReason) -> Void)?

    /// Every converted 16 kHz chunk, on the audio thread. Same cross-thread
    /// setup as `onLevel`; the consumer hops off the audio thread itself.
    var onChunk: (([Float]) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onChunk }
        set { lock.lock(); defer { lock.unlock() }; _onChunk = newValue }
    }
    private var _onChunk: (([Float]) -> Void)?
    /// `smoothedLevel` above and `recordStartTime`/`silenceStartTime`/
    /// `noiseFloor`/`didFireAutoStop`/`silenceAutoStopDuration` below are written on the
    /// main actor in `start()` and read/written on the audio thread in
    /// `updateLevel()`, so every access to them goes through `lock`.
    private var recordStartTime: Date?
    private var silenceStartTime: Date?
    /// Running estimate of the room's level, same 0..1 space as
    /// `smoothedLevel`. nil until the first chunk of a recording.
    private var noiseFloor: Float?
    private var didFireAutoStop = false
    /// Snapshotted from AppSettings at `start()` so the audio thread never
    /// touches UserDefaults mid-recording. 0 disables auto-stop.
    private var silenceAutoStopDuration: TimeInterval = 0
    /// `maxSamples`, or unlimited while `AppSettings.recordIndefinitely` is on.
    /// Set per recording in `resetForNewRecording`.
    private var sampleCap = maxSamples

    /// Level mapping/smoothing constants: speech RMS maps to roughly
    /// -50 dB (very quiet) .. -10 dB (loud), so quiet speech still moves the
    /// bars. Attack is fast (bars jump on speech onset), decay slower (no
    /// jitter between words).
    private static let dbFloor: Float = -50
    private static let dbCeiling: Float = -10
    private static let attackAlpha: Float = 0.6
    private static let decayAlpha: Float = 0.2

    /// Near-silence, for auto-stop purposes: a small margin above dbFloor so
    /// room tone / mic hiss (which sits at the floor) doesn't need to hit
    /// literal zero to count as "silence". Expressed in the same normalized
    /// 0..1 space as `smoothedLevel`. The lowest the threshold goes; in a
    /// noisier room it follows the measured floor instead (#82).
    private static let silenceMarginDb: Float = 5
    static let fixedSilenceThreshold: Float = silenceMarginDb / (dbCeiling - dbFloor)
    /// Room tone above the fixed cutoff (an ordinary room on a laptop mic sits
    /// around -30 dBFS) never counted as silence, so auto-stop never fired
    /// (#82). Silence is instead anything within this margin of the measured
    /// noise floor. 8 dB clears the floor tracker's bias toward the quiet
    /// dips of the room tone and stays well under speech.
    static let silenceMarginAboveFloor: Float = 8 / (dbCeiling - dbFloor)
    /// The floor rises only this fast (1 dB/s), so speech barely lifts it and
    /// pauses pull it back down.
    static let noiseFloorRisePerSecond: Float = 1 / (dbCeiling - dbFloor)
    /// The floor falls toward a quieter level at most this fast (30 dB/s):
    /// fast enough that a 300 ms pause between phrases pulls it back to the
    /// room, so speech never parks it at the cap, but not instantly, so the
    /// few chunks the smoothed level needs to climb back after a dropout cost
    /// only a dB or two.
    static let noiseFloorDropPerSecond: Float = 30 / (dbCeiling - dbFloor)
    /// Digital silence: a muted mic or a Bluetooth profile switch delivers
    /// zeros, far under any real room. The floor ignores those chunks, of
    /// any length; following them would drop it to the bottom of the meter,
    /// and at 1 dB/s it takes ~11 s to climb back over the #82 room tone.
    static let dropoutDb: Float = -90
    /// -32 dBFS: louder "room tone" is more likely sustained speech. The
    /// threshold above it (-24 dBFS) stays 9 dB under -15 dBFS speech and
    /// still covers the #82 room (-30.6 dBFS, a few dB of jitter).
    static let maxNoiseFloor: Float = 18 / (dbCeiling - dbFloor)
    /// Never auto-stop this early — the user hasn't necessarily started
    /// talking yet.
    private static let silenceGraceSeconds: TimeInterval = 1.5

    /// Hard ceiling on a single recording. `samples` grows for the entire
    /// recording at 16 kHz mono Float32 — ~64 KB/s, ~230 MB/hour — and silence
    /// auto-stop can be switched off entirely, so a forgotten recording in a
    /// room with any ambient noise otherwise grows until the process is killed
    /// (#36). 15 minutes is ~58 MB and far longer than any real dictation.
    static let maxRecordingSeconds: TimeInterval = 15 * 60
    private static let maxSamples = Int(sampleRate * maxRecordingSeconds)

    let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: AudioRecorder.sampleRate,
        channels: 1,
        interleaved: false
    )!

    enum RecorderError: LocalizedError {
        case micDenied
        /// The input never reported a usable format (0 Hz / 0 channels).
        case deviceNotReady
        case converterUnavailable
        case engineFailed(step: String, reason: String)

        var errorDescription: String? {
            switch self {
            case .micDenied: return "Microphone access denied (System Settings > Privacy & Security > Microphone)"
            case .deviceNotReady: return "The microphone isn't ready (Bluetooth may still be connecting). Try again."
            case .converterUnavailable: return "Could not create audio converter for input format"
            case .engineFailed(let step, let reason):
                return "Could not start the microphone (\(step): \(reason)). Try again, or reconnect the input device."
            }
        }
    }

    /// Requests mic permission if needed, then starts the engine tap.
    /// Main actor, like `stop()` and the configuration-change handler, so the
    /// engine graph is only ever mutated from one place. `silenceAutoStop`
    /// overrides `AppSettings.silenceAutoStopSeconds` for this recording
    /// (0 = off).
    @MainActor
    func start(silenceAutoStop: TimeInterval? = nil) async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            break
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard granted else { throw RecorderError.micDenied }
        default:
            throw RecorderError.micDenied
        }

        // Settles to .recording or back to .idle on the way out, whichever
        // path start() leaves by.
        var didStart = false
        defer { setRecordingState(didStart ? .recording : .idle) }

        resetEngineIfRouteStopped()
        resetForNewRecording(silenceAutoStop: silenceAutoStop ?? AppSettings.silenceAutoStopSeconds)
        do {
            try await startEngine()
            didStart = true
        } catch {
            // A failed start leaves whatever graph made it fail (a tap format
            // mismatch on a stale input node, #57). Without a reset every
            // retry materializes the same node and fails the same way until
            // an unrelated route change arrives while idle.
            resetEngine("engine reset after failed start")
            Log.log("recorder: start failed, engine reset")
            throw error
        }
    }

    /// The graph half of `start()`: everything that can raise on a stale
    /// engine.
    @MainActor
    private func startEngine() async throws {

        // A previous recording can leave the engine running (e.g. stop() ran
        // while the hardware was mid-reset, or a device change restarted it
        // under us). Reconfiguring a running engine is what leaves the input
        // node in the inconsistent state that makes installTap raise.
        if engine.isRunning {
            // Best-effort: if the graph is already stale this raises, and there
            // is nothing to recover here — the guards below decide whether the
            // recording can proceed.
            _ = try? catchingNSException("engine reset") {
                self.engine.inputNode.removeTap(onBus: 0)
                self.engine.stop()
            }
        }

        // Materializing the input node builds the underlying AUGraph, which is
        // exactly what raises when that graph is stale (#35).
        let input = try catchingNSException("input node") { self.engine.inputNode }
        // Bind the user-chosen input device (e.g. the RØDE on the dock) before
        // reading its format or installing the tap. Empty UID = System Default,
        // in which case we leave the engine on its default input untouched.
        // Must happen before `outputFormat(forBus:)` below, because switching
        // the underlying device changes that format. If the chosen device isn't
        // currently connected we fall through to the system default rather than
        // failing the recording.
        bindPreferredInputDevice(on: input)
        // Bluetooth mics (AirPods) switch from A2DP to HFP call mode the moment
        // recording starts; mid-handoff the input node reports a transient
        // invalid format (0 Hz / 0 channels). `installTap` with such a format
        // raises an Objective-C NSException that Swift's `try` cannot catch, so
        // the process aborts (SIGABRT). Wait for the device to settle to a valid
        // format before reading it once for both the converter and the tap.
        //
        // Read the hardware side (`inputFormat`), not `outputFormat`: after
        // binding a device whose rate differs from the one the node was
        // materialized on (AirPods Max in HFP run at 24 kHz, the built-in mic
        // at 48 kHz), `outputFormat` still reports the old rate, and a tap in
        // that format raises "Failed to create tap due to format mismatch".
        var tapFormat = Self.tapFormat(hardware: try catchingNSException("input format") { input.inputFormat(forBus: 0) })
        for _ in 0..<20 where tapFormat == nil {
            try await Task.sleep(for: .milliseconds(100))
            tapFormat = Self.tapFormat(hardware: try catchingNSException("input format") { input.inputFormat(forBus: 0) })
        }
        guard let inputFormat = tapFormat else {
            throw RecorderError.deviceNotReady
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw RecorderError.converterUnavailable
        }

        try catchingNSException("install tap") {
            input.removeTap(onBus: 0)
            // ~1600 frames at 48 kHz ≈ 33 ms per buffer → ~30 Hz level updates.
            // The converter is captured by the tap closure, not stored on self:
            // the callback runs on the audio thread and `removeTap` does not
            // wait for an in-flight callback, so a shared var would be read
            // there while stop() nils it on the main thread with no lock (#55).
            // Owned by the closure, it lives exactly as long as the tap does and
            // no thread ever reads a reference another is releasing.
            input.installTap(onBus: 0, bufferSize: 1600, format: inputFormat,
                             block: Self.tapBlock(for: self, converter: converter))
            self.engine.prepare()
        }
        try engine.start()
        lock.withLock { engineStartedAt = Date() }
    }

    private func resetForNewRecording(silenceAutoStop: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        recordingState = .starting
        samples.removeAll()
        smoothedLevel = 0
        recordStartTime = Date()
        silenceStartTime = nil
        noiseFloor = nil
        didFireAutoStop = false
        silenceAutoStopDuration = silenceAutoStop
        sampleCap = AppSettings.recordIndefinitely ? .max : Self.maxSamples
    }

    private func setRecordingState(_ state: RecordingState) {
        lock.withLock { recordingState = state }
    }

    /// The format to install the tap and build the converter with: the input
    /// node's hardware side (`inputFormat(forBus:)`), never its output side,
    /// which keeps the rate of the device the node was materialized on (#57).
    /// nil while the device reports no usable format (Bluetooth mid-handoff).
    static func tapFormat(hardware: AVAudioFormat) -> AVAudioFormat? {
        hardware.sampleRate > 0 && hardware.channelCount > 0 ? hardware : nil
    }

    enum ConfigurationChangeAction: Equatable {
        /// The echo of our own device bind.
        case ignore
        /// The recording already stopped itself (silence, length cap, or an
        /// earlier route change) and its `stop()` has not run yet: no second
        /// auto-stop, but that `stop()` still resets the engine.
        case resetAfterAutoStop
        /// Starting an engine on a freshly bound device posts one more change
        /// shortly after `start()` returns while audio keeps flowing.
        case keepThroughStartEcho
        /// The route changed under a live recording: auto-stop it, and reset
        /// the engine in the `stop()` that follows.
        case stopRecording
        /// Idle: drop the stale graph so the next `start()` rebuilds it.
        case resetEngine

        /// The `stop()` that follows must reset the engine (#57).
        var resetsEngineOnStop: Bool {
            self == .stopRecording || self == .resetAfterAutoStop
        }
    }

    /// What `handleConfigurationChange` does, pure so it can be tested without
    /// an engine.
    static func configurationChangeAction(
        state: RecordingState,
        didFireAutoStop: Bool,
        secondsSinceEngineStart: TimeInterval?,
        engineRunning: Bool
    ) -> ConfigurationChangeAction {
        switch state {
        case .idle:
            return .resetEngine
        case .starting:
            return .ignore
        case .recording:
            if didFireAutoStop { return .resetAfterAutoStop }
            if let secondsSinceEngineStart, secondsSinceEngineStart < startEchoWindow, engineRunning {
                return .keepThroughStartEcho
            }
            return .stopRecording
        }
    }

    /// Hopped onto the main actor from the configuration-change observer, so
    /// it never interleaves with start()/stop(); the state checks below see
    /// whatever those left behind.
    @MainActor
    private func handleConfigurationChange() {
        let action: ConfigurationChangeAction = lock.withLock {
            let action = Self.configurationChangeAction(
                state: recordingState,
                didFireAutoStop: didFireAutoStop,
                secondsSinceEngineStart: engineStartedAt.map { Date().timeIntervalSince($0) },
                engineRunning: engine.isRunning
            )
            if action == .stopRecording { didFireAutoStop = true }
            if action.resetsEngineOnStop { needsEngineReset = true }
            return action
        }
        switch action {
        case .ignore:
            break
        case .resetAfterAutoStop:
            Log.log("recorder: audio route changed after auto-stop; engine resets on stop")
        case .keepThroughStartEcho:
            Log.log("recorder: configuration change right after start, engine still running; keeping the recording")
        case .stopRecording:
            Log.log("recorder: audio route changed mid-recording, stopping")
            onAutoStop?(.deviceChanged)
        case .resetEngine:
            // Idle: drop the stale graph so the next start() rebuilds it against
            // the current devices instead of the ones present when it was first
            // materialized.
            resetEngine("engine reset after route change")
            Log.log("recorder: audio route changed while idle, engine reset")
        }
    }

    /// A route change ended the last recording: rebuild the graph, the same
    /// reset the idle branch does, so the next start() reads the formats of
    /// the devices present then (#57). Runs from stop(), and again from
    /// start() in case that stop never came.
    @MainActor
    private func resetEngineIfRouteStopped() {
        let pending = lock.withLock {
            let pending = needsEngineReset
            needsEngineReset = false
            return pending
        }
        guard pending else { return }
        resetEngine("engine reset after route stop")
        Log.log("recorder: engine reset after route-change stop")
    }

    @MainActor
    private func resetEngine(_ step: String) {
        _ = try? catchingNSException(step) {
            self.engine.stop()
            self.engine.reset()
        }
    }

    /// Runs `body`, turning an Objective-C NSException into a Swift error.
    /// Every AVAudioEngine call that materializes or mutates the input graph
    /// can raise one once that graph is stale (sleep/wake, device change), and
    /// Swift `try` cannot intercept a raise — the process aborts instead (#33,
    /// #35). Callers doing best-effort cleanup use `try?`.
    @discardableResult
    private func catchingNSException<T>(_ step: String, _ body: () -> T) throws -> T {
        var value: T?
        var raised: NSError?
        let ok = MurmurCatchNSException({ value = body() }, &raised)
        guard ok, let value else {
            let reason = raised?.localizedDescription ?? "unknown"
            Log.log("recorder: \(step) raised \(reason)")
            throw RecorderError.engineFailed(step: step, reason: reason)
        }
        return value
    }

    /// Points the engine's input node at the device stored in
    /// `AppSettings.preferredInputDeviceUID`. No-op when that's empty (System
    /// Default) or when the stored device isn't currently connected — either
    /// way the engine keeps its existing default input. Setting
    /// `kAudioOutputUnitProperty_CurrentDevice` on the input node's audio unit
    /// is the supported way to make AVAudioEngine capture from a specific
    /// CoreAudio device on macOS; it must be done before the format is read.
    private func bindPreferredInputDevice(on input: AVAudioInputNode) {
        let uid = AppSettings.preferredInputDeviceUID
        let resolved: AudioDeviceID?
        if uid.isEmpty {
            // System Default: bind whatever is default *now*. Leaving the
            // engine on its own default meant it kept the device that was
            // current when the input node was first materialized, so switching
            // the system input needed an app restart to take effect (#37).
            resolved = AudioInputDevice.systemDefault()
        } else if let match = AudioInputDevice.deviceID(forUID: uid) {
            resolved = match
        } else {
            Log.log("recorder: preferred input '\(uid)' not connected; using system default")
            resolved = AudioInputDevice.systemDefault()
        }
        guard var deviceID = resolved else { return }
        let unit = input.audioUnit
        guard let unit else { return }
        let status = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        if status != noErr {
            Log.log("recorder: failed to bind input device \(deviceID) (status \(status)); using system default")
        }
    }

    /// The samples recorded so far, without stopping.
    func snapshotSamples() -> [Float] {
        lock.withLock { samples }
    }

    /// Stops recording and returns the accumulated 16 kHz mono samples.
    @MainActor
    func stop() -> [Float] {
        // Teardown touches the same graph start() does, so it can raise for the
        // same reasons. The samples are already captured and there is nothing
        // to recover, so log and carry on rather than aborting the process.
        _ = try? catchingNSException("engine teardown") {
            self.engine.inputNode.removeTap(onBus: 0)
            self.engine.stop()
        }
        resetEngineIfRouteStopped()
        // Only now go idle. The configuration-change handler resets the engine
        // when it sees .idle (#50); it runs on the main actor now, so it can no
        // longer land inside this teardown either way.
        setRecordingState(.idle)
        lock.lock()
        defer { lock.unlock() }
        return samples
    }

    /// Built outside `start()` on purpose: a closure literal written inside a
    /// @MainActor method is inferred main-actor-isolated, and the audio render
    /// thread calling it is exactly what Swift's dynamic isolation checks trap
    /// on. A nonisolated static factory gives the tap no isolation at all.
    private nonisolated static func tapBlock(
        for recorder: AudioRecorder,
        converter: AVAudioConverter
    ) -> AVAudioNodeTapBlock {
        { [weak recorder] buffer, _ in
            recorder?.appendConverted(buffer, using: converter)
        }
    }

    private func appendConverted(_ buffer: AVAudioPCMBuffer, using converter: AVAudioConverter) {
        let ratio = AudioRecorder.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }

        var consumed = false
        var convError: NSError?
        converter.convert(to: out, error: &convError) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        guard convError == nil, let channel = out.floatChannelData else { return }
        let chunk = Array(UnsafeBufferPointer(start: channel[0], count: Int(out.frameLength)))
        let hitCap = accumulates && lock.withLock {
            Self.append(chunk, to: &samples, cap: sampleCap, didFireAutoStop: &didFireAutoStop)
        }
        onChunk?(chunk)
        updateLevel(chunk)
        if hitCap {
            Log.log("recorder: hit the \(Int(Self.maxRecordingSeconds / 60))-minute recording cap, stopping")
            onAutoStop?(.maxDuration)
        }
    }

    /// The append-with-cap step of the tap callback, pure so the cap can be
    /// tested without an engine (#51). The bound is enforced here rather than
    /// by reacting to the auto-stop callback, so memory stays capped even if
    /// the consumer never stops us: a chunk is appended only while the buffer
    /// is below `cap`, so the buffer overshoots `cap` by at most one chunk.
    /// Returns true exactly once, the first time the buffer reaches `cap`
    /// with `didFireAutoStop` still false, and latches the flag.
    static func append(_ chunk: [Float], to samples: inout [Float], cap: Int, didFireAutoStop: inout Bool) -> Bool {
        if samples.count < cap {
            samples.append(contentsOf: chunk)
        }
        let hitCap = samples.count >= cap && !didFireAutoStop
        if hitCap { didFireAutoStop = true }
        return hitCap
    }

    /// RMS → dB → normalized 0..1 with asymmetric smoothing. Runs on the
    /// audio thread. `smoothedLevel` is reset by `start()` on the main actor,
    /// so it is read and written under `lock`; the callbacks run after
    /// releasing it (the lock is non-reentrant and the getters re-lock).
    private func updateLevel(_ chunk: [Float]) {
        guard !chunk.isEmpty else { return }
        var sum: Float = 0
        for sample in chunk { sum += sample * sample }
        let rms = (sum / Float(chunk.count)).squareRoot()
        let db = 20 * log10(max(rms, 1e-7))
        let normalized = min(max((db - Self.dbFloor) / (Self.dbCeiling - Self.dbFloor), 0), 1)
        let now = Date()
        let chunkSeconds = TimeInterval(chunk.count) / Self.sampleRate
        let (level, shouldFire, floor): (Float, Bool, Float) = lock.withLock {
            smoothedLevel = Self.smoothedLevel(normalized, from: smoothedLevel)
            let floor = Self.trackNoiseFloor(level: smoothedLevel, floor: noiseFloor, elapsed: chunkSeconds,
                                             dropout: db <= Self.dropoutDb)
            noiseFloor = floor
            guard !didFireAutoStop, let recordStartTime else { return (smoothedLevel, false, floor) }
            let step = Self.silenceStep(
                level: smoothedLevel, now: now, recordStart: recordStartTime,
                silenceStart: silenceStartTime, duration: silenceAutoStopDuration,
                threshold: Self.silenceThreshold(noiseFloor: floor)
            )
            silenceStartTime = step.silenceStart
            if step.fire { didFireAutoStop = true }
            return (smoothedLevel, step.fire, floor)
        }
        onLevel?(level)
        if shouldFire {
            Log.log(String(format: "recorder: silence auto-stop, noise floor %.1f dB",
                           Self.dbFloor + floor * (Self.dbCeiling - Self.dbFloor)))
            onAutoStop?(.silence)
        }
    }

    /// The silence auto-stop decision, pure so it can be tested without an
    /// engine or a clock. Accumulates time at/below `threshold` and fires once
    /// that reaches `duration`; never inside the `grace` window after
    /// `recordStart`, never when `duration` is 0 (auto-stop off). Loud audio
    /// clears the accumulated silence. Returns the new silence-start mark.
    static func silenceStep(
        level: Float,
        now: Date,
        recordStart: Date,
        silenceStart: Date?,
        duration: TimeInterval,
        grace: TimeInterval = silenceGraceSeconds,
        threshold: Float = fixedSilenceThreshold
    ) -> (fire: Bool, silenceStart: Date?) {
        guard duration > 0, now.timeIntervalSince(recordStart) >= grace else { return (false, silenceStart) }
        guard level <= threshold else { return (false, nil) }
        let start = silenceStart ?? now
        return (now.timeIntervalSince(start) >= duration, start)
    }

    /// Meter smoothing, pure so tests can drive the recorder's level path:
    /// fast attack (bars jump on speech onset), slower decay.
    static func smoothedLevel(_ normalized: Float, from previous: Float) -> Float {
        let alpha = normalized > previous ? attackAlpha : decayAlpha
        return previous + alpha * (normalized - previous)
    }

    /// One step of the noise-floor tracker, pure for the same reason as
    /// `silenceStep`: falls toward a quieter level at most `dropRate` per
    /// second, rises at most `riseRate`, never above `maxNoiseFloor`, and
    /// holds still through a `dropout` chunk. The first chunk of a recording
    /// seeds it.
    static func trackNoiseFloor(
        level: Float,
        floor: Float?,
        elapsed: TimeInterval,
        dropout: Bool = false,
        riseRate: Float = noiseFloorRisePerSecond,
        dropRate: Float = noiseFloorDropPerSecond
    ) -> Float {
        guard let floor else { return min(level, maxNoiseFloor) }
        if dropout { return floor }
        if level < floor { return max(level, floor - dropRate * Float(elapsed)) }
        return min(level, floor + riseRate * Float(elapsed), maxNoiseFloor)
    }

    /// Level at or below which audio counts as silence: `silenceMarginAboveFloor`
    /// over the measured floor, never below the fixed quiet-room threshold.
    static func silenceThreshold(noiseFloor: Float) -> Float {
        max(fixedSilenceThreshold, noiseFloor + silenceMarginAboveFloor)
    }

    /// Writes samples to a 16-bit PCM WAV at 16 kHz mono.
    static func writeWav(_ samples: [Float], to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: AudioRecorder.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        // History audio is private: owner-only, set before any samples land.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: AudioRecorder.sampleRate,
            channels: 1,
            interleaved: false
        )!
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            buffer.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        try file.write(from: buffer)
    }
}
