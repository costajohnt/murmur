import Foundation

/// Meter mapping shared by the Mac recorder and the iPhone keyboard: RMS → dB
/// → normalized 0..1 with asymmetric smoothing.
///
/// Speech RMS maps to roughly -50 dB (very quiet) .. -10 dB (loud), so quiet
/// speech still moves the bars. Attack is fast (bars jump on speech onset),
/// decay slower (no jitter between words).
enum AudioLevel {
    static let dbFloor: Float = -50
    static let dbCeiling: Float = -10
    private static let attackAlpha: Float = 0.6
    private static let decayAlpha: Float = 0.2

    static func decibels(rms: Float) -> Float {
        20 * log10(max(rms, 1e-7))
    }

    static func normalized(db: Float) -> Float {
        min(max((db - dbFloor) / (dbCeiling - dbFloor), 0), 1)
    }

    static func smoothed(_ normalized: Float, from previous: Float) -> Float {
        let alpha = normalized > previous ? attackAlpha : decayAlpha
        return previous + alpha * (normalized - previous)
    }
}
