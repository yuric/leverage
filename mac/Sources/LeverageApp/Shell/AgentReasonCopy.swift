import Foundation

enum AgentReasonCopy {
    static func attributed(_ reason: String, to author: String) -> String? {
        let normalized = reason.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var firstSentence: String?
        normalized.enumerateSubstrings(in: normalized.startIndex..<normalized.endIndex, options: .bySentences) {
            sentence, _, _, stop in
            firstSentence = sentence?.trimmingCharacters(in: .whitespacesAndNewlines)
            stop = true
        }
        guard let firstSentence, !firstSentence.isEmpty else { return nil }
        let quoted = firstSentence.replacingOccurrences(of: "“", with: "‘").replacingOccurrences(of: "”", with: "’")
        return "“\(quoted)” — \(author)"
    }
}
