import AVFAudio
import Foundation
import Speech

/// Apple's on-device `SpeechTranscriber`, fed 16 kHz mono Int16 PCM as it
/// arrives. The model runs in a system process, so it does not count against
/// the keyboard extension's memory limit.
@available(iOS 26.0, macOS 26.0, *)
@MainActor
final class LiveTranscriber {
    enum TranscriberError: LocalizedError {
        case unsupported
        case format

        var errorDescription: String? {
            switch self {
            case .unsupported: return "On-device speech recognition isn't available for this language or device."
            case .format: return "Could not convert the microphone audio for speech recognition."
            }
        }
    }

    /// The words so far, including ones that may still change.
    var onText: ((String) -> Void)?
    /// Recognition stopped working. Fires as soon as that is known, which can
    /// be while the user is still speaking.
    var onError: ((Error) -> Void)?

    private let chunks: AsyncStream<Data>.Continuation
    private var work: Task<String, Error>?

    /// Starts at once. Audio appended before the model is ready is queued.
    init(locale: Locale = .current) {
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        chunks = continuation
        work = Task { [weak self] in
            do {
                return try await Self.run(stream, locale: locale) { self?.onText?($0) }
            } catch {
                self?.onError?(error)
                throw error
            }
        }
    }

    func append(_ pcm: Data) {
        chunks.yield(pcm)
    }

    /// Ends the audio and returns the final text.
    func finish() async throws -> String {
        chunks.finish()
        return try await work?.value ?? ""
    }

    func cancel() {
        onText = nil
        onError = nil
        chunks.finish()
        work?.cancel()
        work = nil
    }

    /// Downloads Apple's speech model for `locale` if it is not on the device.
    static func installModel(locale: Locale = .current) async throws {
        try await install(for: makeTranscriber(locale))
    }

    private static func makeTranscriber(_ locale: Locale) async throws -> SpeechTranscriber {
        guard SpeechTranscriber.isAvailable,
              let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
        else { throw TranscriberError.unsupported }
        return SpeechTranscriber(locale: supported, preset: .progressiveTranscription)
    }

    private static func install(for transcriber: SpeechTranscriber) async throws {
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
    }

    private static func run(
        _ audio: AsyncStream<Data>, locale: Locale, onText: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        let transcriber = try await makeTranscriber(locale)
        try await install(for: transcriber)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]),
              let converter = PCMConverter(to: format)
        else { throw TranscriberError.format }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let reader = Task { @MainActor in
            var settled = ""
            for try await result in transcriber.results {
                let text = String(result.text.characters)
                if result.isFinal { settled += text }
                onText(result.isFinal ? settled : settled + text)
            }
            return settled.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        do {
            let end = try await analyzer.analyzeSequence(audio.compactMap { converter.convert($0).map(AnalyzerInput.init) })
            try Task.checkCancellation()
            guard let end else {
                // No audio came. The results stream does not end in this case
                // (macOS 27.2), so awaiting the reader would hang.
                reader.cancel()
                await analyzer.cancelAndFinishNow()
                return ""
            }
            try await analyzer.finalizeAndFinish(through: end)
            return try await reader.value
        } catch {
            reader.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }
}

/// 16 kHz mono Int16 `Data` to whatever format the speech model asks for.
/// Only ever used by the one task that drains the audio stream.
private final class PCMConverter: @unchecked Sendable {
    private let input = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private let output: AVAudioFormat
    private let converter: AVAudioConverter

    init?(to format: AVAudioFormat) {
        guard let converter = AVAudioConverter(from: input, to: format) else { return nil }
        output = format
        self.converter = converter
    }

    func convert(_ pcm: Data) -> AVAudioPCMBuffer? {
        let frames = AVAudioFrameCount(pcm.count / MemoryLayout<Int16>.size)
        guard frames > 0, let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: frames) else { return nil }
        source.frameLength = frames
        pcm.withUnsafeBytes { source.int16ChannelData![0].update(from: $0.bindMemory(to: Int16.self).baseAddress!, count: Int(frames)) }
        guard output != input else { return source }

        let capacity = AVAudioFrameCount(Double(frames) * output.sampleRate / input.sampleRate) + 32
        guard let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return nil }
        var pending: AVAudioPCMBuffer? = source
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            defer { pending = nil }
            status.pointee = pending == nil ? .noDataNow : .haveData
            return pending
        }
        return error == nil && converted.frameLength > 0 ? converted : nil
    }
}
