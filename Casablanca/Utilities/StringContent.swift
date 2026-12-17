import Foundation

extension StringProtocol {
    /// Whether the text has anything besides whitespace and newlines: the same
    /// answer as `!trimmingCharacters(in: .whitespacesAndNewlines).isEmpty`
    /// (the same character set, so zero-width space counts as whitespace too),
    /// but it stops at the first other scalar instead of copying the whole
    /// string (a transcript can be hundreds of kilobytes, and views ask on
    /// every render).
    var containsNonWhitespace: Bool {
        let whitespace = CharacterSet.whitespacesAndNewlines
        return unicodeScalars.contains { !whitespace.contains($0) }
    }
}

extension Optional where Wrapped: StringProtocol {
    /// `containsNonWhitespace`, false for nil.
    var containsNonWhitespace: Bool {
        self?.containsNonWhitespace ?? false
    }
}
