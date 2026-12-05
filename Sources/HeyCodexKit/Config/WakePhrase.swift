import Foundation

/// The spoken phrase enrolled into the local keyword spotter.
public enum WakePhrase: Equatable, Sendable {
    /// Suggestions only, for the field that accepts any short phrase. Kept to three
    /// that measure cleanly (`swift run hey-codex-selftest phrase-fitness`) rather
    /// than a list of invented assistant names.
    public static let presets = ["Hey Codex", "Hey Jarvis", "Hey Computer"]

    /// Normalizes the phrase accepted by the settings UI. A short, multiword
    /// phrase has substantially lower accidental-trigger risk than a single word.
    public static func normalize(_ phrase: String) -> String? {
        let words = phrase
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !words.isEmpty, words.count <= 5 else { return nil }
        let normalized = words.joined(separator: " ")
        guard normalized.count <= 48,
              normalized.allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " || $0 == "'" || $0 == "-" })
        else { return nil }
        return normalized
    }

    public static func normalizeKorean(_ value: String) -> String? {
        guard let phrase = normalize(value.precomposedStringWithCanonicalMapping) else { return nil }
        let syllables = phrase.unicodeScalars.filter { $0 != " " }
        guard syllables.count >= 3, syllables.allSatisfy({ (0xAC00...0xD7A3).contains($0.value) })
        else { return nil }
        return phrase
    }

    public static func matchesKoreanPrefix(_ phrase: String, in transcript: String) -> Bool {
        let key = phrase.replacingOccurrences(of: " ", with: "")
        guard !key.isEmpty else { return false }
        var prefix = ""
        for word in transcript.precomposedStringWithCanonicalMapping.split(
            whereSeparator: { $0.isWhitespace || $0.isPunctuation }
        ) {
            prefix += word
            if prefix.count >= key.count { return prefix == key }
        }
        return false
    }

    public static func isRecommended(_ phrase: String) -> Bool {
        phrase.split(whereSeparator: { $0.isWhitespace }).count >= 2
    }
}
