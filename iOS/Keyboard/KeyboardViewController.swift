import AVFAudio
import os
import UIKit

/// One big Dictate key plus the few keys needed around it. Everything the user
/// must know is on screen and in the haptics; nothing depends on hearing.
final class KeyboardViewController: UIInputViewController {
    private enum Phase { case idle, starting, listening, finishing }

    private var phase = Phase.idle { didSet { render() } }
    private var capture: WebAudioCapture?
    private var transcriber: LiveTranscriber?
    private var level: Float = 0
    private var tappedAt = Date()
    private var firstAudioAt: Date?
    private var startTimeout: Task<Void, Never>?
    private var clock: Timer?

    private let status = UILabel()
    private let words = UILabel()
    private let meter = UIProgressView(progressViewStyle: .bar)
    private let measurements = UILabel()
    private let dictateKey = UIButton(configuration: .filled())
    private var globeKey: UIButton!
    private let haptics = UINotificationFeedbackGenerator()
    private let thump = UIImpactFeedbackGenerator(style: .heavy)

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        layOut()
        render()
        show("Tap Dictate and speak")
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Load the page before the first tap so only the microphone is left to open.
        if hasFullAccess, capture == nil { capture = makeCapture() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // shortcut: closing the keyboard mid-dictation drops the words, since
        // the next field may not be the one they were meant for. Hold them for
        // the user to place if this becomes more than a prototype.
        if phase != .idle { abandon("Stopped: the keyboard closed") }
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        globeKey.isHidden = !needsInputModeSwitchKey
    }

    // MARK: - Dictation

    private func dictateTapped() {
        switch phase {
        case .idle: start()
        case .starting: abandon("Cancelled")
        case .listening: finish()
        case .finishing: break
        }
    }

    private func start() {
        guard hasFullAccess else {
            return fail("Turn on Allow Full Access: Settings, General, Keyboard, Keyboards, Murmur")
        }
        tappedAt = Date()
        firstAudioAt = nil
        level = 0
        words.text = nil
        measurements.text = nil
        thump.prepare()
        // iOS mutes haptics while recording unless asked not to.
        try? AVAudioSession.sharedInstance().setAllowHapticsAndSystemSoundsDuringRecording(true)

        let transcriber = LiveTranscriber()
        transcriber.onText = { [weak self] in self?.words.text = $0 }
        transcriber.onError = { [weak self] in self?.abandon($0.localizedDescription) }
        self.transcriber = transcriber
        phase = .starting
        show("Starting…")

        let capture = capture ?? makeCapture()
        self.capture = capture
        capture.start()
        startTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self, self.phase == .starting else { return }
            self.abandon("The microphone did not start. Try again.")
        }
    }

    private func makeCapture() -> WebAudioCapture {
        let capture = WebAudioCapture(host: view)
        capture.onAudio = { [weak self] in self?.heard($0, rms: $1) }
        capture.onFailure = { [weak self] in self?.captureFailed($0) }
        return capture
    }

    private func heard(_ pcm: Data, rms: Float) {
        if phase == .starting {
            startTimeout?.cancel()
            firstAudioAt = Date()
            phase = .listening
            thump.impactOccurred()
            tick()
            clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
        }
        guard phase == .listening else { return }
        transcriber?.append(pcm)
        level = AudioLevel.smoothed(AudioLevel.normalized(db: AudioLevel.decibels(rms: rms)), from: level)
        meter.setProgress(level, animated: false)
    }

    private func tick() {
        guard phase == .listening, let firstAudioAt else { return }
        let seconds = Int(Date().timeIntervalSince(firstAudioAt))
        show(String(format: "Listening %d:%02d", seconds / 60, seconds % 60), color: .systemRed)
    }

    /// A call or another app took the microphone: keep what was already said.
    private func captureFailed(_ reason: String) {
        if phase == .listening { return finish() }
        abandon(reason.hasPrefix("NotAllowedError")
            ? "Open the Murmur app once and allow the microphone"
            : "Microphone unavailable (\(reason))")
    }

    private func finish() {
        guard let transcriber else { return }
        stopListening()
        phase = .finishing
        show("Writing…")
        haptics.prepare()
        let stoppedAt = Date()
        Task {
            // nil after an error, which `onError` has already shown. A different
            // transcriber means the keyboard closed meanwhile.
            guard let text = try? await transcriber.finish(), self.transcriber === transcriber else { return }
            guard TranscriptGuard.isMeaningful(text) else { return fail("No speech heard") }
            textDocumentProxy.insertText(
                DictationText.insertion(text, after: textDocumentProxy.documentContextBeforeInput))
            words.text = text
            reset()
            show("Inserted", color: .systemGreen)
            showMeasurements(stoppedAt: stoppedAt)
            haptics.notificationOccurred(.success)
        }
    }

    private func abandon(_ message: String) {
        transcriber?.cancel()
        fail(message)
    }

    private func fail(_ message: String) {
        reset()
        show(message, color: .systemOrange)
        haptics.notificationOccurred(.error)
    }

    private func stopListening() {
        startTimeout?.cancel()
        clock?.invalidate()
        clock = nil
        capture?.stop()
        meter.progress = 0
    }

    private func reset() {
        stopListening()
        transcriber = nil
        phase = .idle
    }

    // MARK: - Display

    private func show(_ message: String, color: UIColor = .label) {
        status.text = message
        status.textColor = color
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    /// The numbers the on-phone test reads off the screen.
    private func showMeasurements(stoppedAt: Date) {
        let used = Self.footprint(), free = os_proc_available_memory()
        measurements.text = String(
            format: "mic %.0f ms · text %.0f ms · memory %d of %d MB",
            (firstAudioAt ?? tappedAt).timeIntervalSince(tappedAt) * 1000,
            Date().timeIntervalSince(stoppedAt) * 1000,
            used >> 20, (used + free) >> 20)
    }

    private static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    private func render() {
        let recording = phase == .listening
        var look = dictateKey.configuration ?? .filled()
        look.title = switch phase {
        case .idle: "Dictate"
        case .starting: "Cancel"
        case .listening: "Stop"
        case .finishing: "Writing…"
        }
        look.image = UIImage(systemName: recording ? "stop.fill" : "mic.fill")
        look.baseBackgroundColor = recording ? .systemRed : .systemBlue
        look.showsActivityIndicator = phase == .starting || phase == .finishing
        dictateKey.configuration = look
        dictateKey.isEnabled = phase != .finishing
        meter.isHidden = !recording
    }

    private func layOut() {
        status.font = .preferredFont(forTextStyle: .headline)
        status.numberOfLines = 2
        status.adjustsFontSizeToFitWidth = true
        status.textAlignment = .center
        words.font = .preferredFont(forTextStyle: .title3)
        words.numberOfLines = 3
        words.lineBreakMode = .byTruncatingHead
        words.textAlignment = .center
        words.setContentHuggingPriority(.defaultLow, for: .vertical)
        words.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        measurements.font = .preferredFont(forTextStyle: .caption2)
        measurements.textColor = .secondaryLabel
        measurements.textAlignment = .center
        meter.progressTintColor = .systemRed

        dictateKey.configuration?.buttonSize = .large
        dictateKey.configuration?.imagePadding = 8
        dictateKey.addAction(UIAction { [weak self] _ in self?.dictateTapped() }, for: .touchUpInside)

        globeKey = key("globe", label: "Next keyboard")
        globeKey.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        let space = key("space", label: "Space") { [weak self] in self?.textDocumentProxy.insertText(" ") }
        let delete = key("delete.left", label: "Delete") { [weak self] in self?.textDocumentProxy.deleteBackward() }
        let enter = key("return", label: "Return") { [weak self] in self?.textDocumentProxy.insertText("\n") }
        let row = UIStackView(arrangedSubviews: [globeKey, space, delete, enter])
        row.distribution = .fillEqually
        row.spacing = 6

        let stack = UIStackView(arrangedSubviews: [status, words, meter, dictateKey, row, measurements])
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let height = view.heightAnchor.constraint(equalToConstant: 290)
        height.priority = .init(999)
        NSLayoutConstraint.activate([
            height,
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -6),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
        ])
    }

    private func key(_ symbol: String, label: String, action: (() -> Void)? = nil) -> UIButton {
        var look = UIButton.Configuration.gray()
        look.image = UIImage(systemName: symbol)
        look.buttonSize = .large
        let button = UIButton(configuration: look)
        button.accessibilityLabel = label
        if let action { button.addAction(UIAction { _ in action() }, for: .touchUpInside) }
        return button
    }
}
