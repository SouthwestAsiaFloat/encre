import Foundation

struct StudyInput: Sendable {
    let key: String
    let evidence: Evidence
    /// Transient UTF-16 position in the joined line. Never sent to a model or stored as evidence.
    var markedOffset: Int?

    static func notes(_ lines: [RecognizedLine]) -> [StudyInput] {
        lines.compactMap { item in
            let fragment = Fragment(item.text, at: item.line.region)
            guard !item.text.isEmpty || !item.line.indices.isEmpty else { return nil }
            return StudyInput(
                key: "ink/" + item.line.signature.base64EncodedString() + "/" + item.text,
                evidence: Evidence(origin: .handwriting, focus: fragment, line: [], context: "", note: nil))
        }
    }

    func draft(_ proposal: ModelProposal?, available: [Evidence.PrintedRow] = []) -> StudyDraft {
        let focus = evidence.focus.text
        let excerpt = evidence.excerpt
        let note = evidence.note?.text ?? ""
        func make(_ question: String, _ answer: String, _ method: GenerationMethod) -> StudyDraft {
            StudyDraft(input: self, question: question, answer: answer, method: method)
        }
        if !focus.isEmpty, let proposal {
            let answer = proposal.answer.trimmingCharacters(in: .whitespacesAndNewlines)
            let question = proposal.question.trimmingCharacters(in: .whitespacesAndNewlines)
            // The answer must be extractive, and the cited quote must cover the selected text.
            if (2...240).contains(question.count), (1...180).contains(answer.count),
                !question.utf8.contains(0), !answer.utf8.contains(0),
                excerpt.contains(proposal.quote), proposal.quote.contains(focus),
                proposal.quote.contains(answer) || (!note.isEmpty && note.contains(answer)),
                Set(proposal.refs).count == proposal.refs.count,
                proposal.refs.allSatisfy({ $0 > 0 && $0 <= available.count })
            {
                var citation = evidence
                if !proposal.refs.isEmpty {
                    citation.printedSupport = proposal.refs.sorted().map { available[$0 - 1] }
                }
                let original = StudyInput(key: key, evidence: citation, markedOffset: markedOffset)
                return StudyDraft(input: original, question: question, answer: answer, method: .device)
            }
        }
        if focus.isEmpty { return make("", "", .manual) }
        if !note.isEmpty { return make("你给「\(focus)」写了什么旁注？", note, .pairing) }
        if !evidence.line.isEmpty, excerpt != focus, let question = printedCloze(in: excerpt, focus: focus) {
            return make(question, focus, .cloze)
        }
        for separator in ["=", "＝", "：", ":", "→", " — "] {
            if let range = focus.range(of: separator) {
                let left = focus[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                let right = focus[range.upperBound...].trimmingCharacters(in: .whitespaces)
                if !left.isEmpty, !right.isEmpty { return make("\(left) \(separator) ＿＿＿", right, .cloze) }
            }
        }
        let words = focus.split(whereSeparator: \.isWhitespace)
        if words.count > 1, let word = words.max(by: { $0.count < $1.count }) {
            return make(focus.replacingOccurrences(of: word, with: "＿＿＿"), String(word), .cloze)
        }
        let length = min(max(1, focus.count / 3), max(0, focus.count - 1))
        if length > 0 {
            return make("补全原文 · " + focus.prefix(length) + "＿＿＿", focus, .cloze)
        }
        return make("", focus, .manual)
    }

    /// Keep the original line for citations. When a printed line contains multiple
    /// sentences, a local fallback needs only the one containing the actual mark.
    private func printedCloze(in text: String, focus: String) -> String? {
        guard let markedOffset,
              let mark = Range(NSRange(location: markedOffset, length: focus.utf16.count), in: text),
              text[mark] == focus else { return nil }
        var span = text.startIndex..<text.endIndex
        text.enumerateSubstrings(in: span, options: [.bySentences, .substringNotRequired]) { _, sentence, _, stop in
            guard sentence.lowerBound <= mark.lowerBound, sentence.upperBound >= mark.upperBound else { return }
            let surrounding = text[sentence.lowerBound..<mark.lowerBound] + text[mark.upperBound..<sentence.upperBound]
            if surrounding.contains(where: { $0.isLetter || $0.isNumber }) { span = sentence }
            stop = true
        }
        return (String(text[span.lowerBound..<mark.lowerBound]) + "＿＿＿" + text[mark.upperBound..<span.upperBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct StudyDraft: Sendable {
    let input: StudyInput
    let question: String
    let answer: String
    let method: GenerationMethod
}
