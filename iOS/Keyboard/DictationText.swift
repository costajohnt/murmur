import Foundation

enum DictationText {
    /// What to insert for `transcript` when `before` is the text left of the
    /// cursor: a space first unless the cursor already follows one.
    static func insertion(_ transcript: String, after before: String?) -> String {
        guard let last = before?.last, !last.isWhitespace, !"([{\"'“‘/".contains(last) else { return transcript }
        return " " + transcript
    }
}
