import Foundation

public enum GenerationMethod: String, Codable, Sendable {
    case sample, cloze, pairing, device, manual, edited, qwen, deepSeek, gemini, hydrogen
}

public struct Fragment: Codable, Equatable, Sendable {
    public let text: String
    public let region: PageRegion

    public init(_ text: String, at region: PageRegion) {
        self.text = text
        self.region = region
    }
}

public struct PrintLayout: Codable, Sendable {
    public let words: [Fragment]
    public let scanned: Bool

    public init(words: [Fragment], scanned: Bool) {
        self.words = words
        self.scanned = scanned
    }
}

/// The mark, its line and note share the verified revision. Supplemental PDF
/// excerpts keep their own physical positions within the immutable original.
public struct Evidence: Codable, Equatable, Sendable {
    public struct PrintedRow: Codable, Equatable, Sendable {
        public let page: Int
        public let cells: [Fragment]
    }
    struct Trace: Codable, Equatable, Sendable {
        let hash: Data
        let count: Int
    }
    // Only study_segments carry this local digest. Never include it in a model prompt.
    var trace: Trace?
    public enum Origin: String, Codable, Sendable { case handwriting, pdf, ocr }
    public let origin: Origin
    public var focus: Fragment
    public let line: [Fragment]
    public let context: String
    public let note: Fragment?
    public internal(set) var printedSupport: [PrintedRow]?
    public var excerpt: String { line.isEmpty ? focus.text : line.map(\.text).joined(separator: " ") }
}

extension Evidence {
    /// Only copy answers from the learner's current selection, its sentence
    /// or an attached note. Pages cited for context cannot supply the answer.
    public func anchored(question: String, answer proposed: String, rows: [Int]) -> ModelProposal? {
        checkedProposal(question: question, answer: proposed, rows: rows, requireVerbatim: true)
    }

    /// The visual trial can use a paraphrase. In both modes quote and row
    /// coordinates are rebuilt from local evidence, never from generated prose.
    func checkedProposal(question: String, answer proposed: String, rows: [Int],
                         requireVerbatim: Bool) -> ModelProposal? {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let answer = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
        let support = printedSupport ?? []
        if text.isEmpty && answer.isEmpty && rows.isEmpty {
            return ModelProposal(question: "", answer: "", quote: "")
        }
        guard (2...240).contains(text.count), (1...180).contains(answer.count),
              !text.utf8.contains(0), !answer.utf8.contains(0),
              !requireVerbatim || excerpt.contains(answer) || note?.text.contains(answer) == true,
              Set(rows).count == rows.count,
              rows.allSatisfy({ $0 > 0 && $0 <= support.count }) else { return nil }
        // A citation to a table or a pronoun should remain intelligible on
        // reopening. Keep each selected row together with its closest
        // neighbours, including the local lead-in to the mark. Never cross
        // to another page unless that page was explicitly cited by the model.
        var selected = Set(rows)
        for n in rows {
            for i in [n - 2, n - 1, n + 1, n + 2] where i > 0 && i <= support.count && support[i-1].page == support[n-1].page {
                selected.insert(i)
            }
        }
        if !support.isEmpty,
           let meta = try? JSONSerialization.jsonObject(with: Data(context.utf8)) as? [String: Any],
           let page = meta["page"] as? Int {
            let local = support.indices.filter { support[$0].page == page }
            let earlier = local.filter { (support[$0].cells.first?.region.midY ?? 2) <= focus.region.midY }
            for i in earlier.suffix(3) { selected.insert(i + 1) }
        }
        return ModelProposal(question: text, answer: answer, quote: excerpt, refs: selected.sorted())
    }

    /// Keep the original rectangles in local storage. The model needs only the
    /// marked box and the relative position of each text cell within a row.
    public func readingInput() throws -> String {
        var value: [String: Any] = [
            "focus": focus.text, "excerpt": excerpt,
            "handwriting": String((note?.text ?? "").prefix(400)),
        ]
        if let meta = try? JSONSerialization.jsonObject(with: Data(context.utf8)) as? [String: Any],
           let page = meta["page"] as? Int, meta["rows"] is [Any] {
            value["page"] = page
            value["box"] = focus.region.grid
            for key in ["chapter", "section", "nearby"] {
                if let hint = meta[key] as? String { value[key] = hint }
            }
            value["rows"] = (printedSupport ?? []).enumerated().compactMap { index, row -> [Any]? in
                guard let first = row.cells.first else { return nil }
                var cells: [Any] = [index + 1, row.page, first.region.grid[1]]
                for cell in row.cells { cells += [cell.region.grid[0], cell.text] as [Any] }
                return cells
            }
        } else if !context.isEmpty {
            value["nearby"] = context
        }
        let bytes = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: bytes, as: UTF8.self)
    }
}

public struct ModelProposal: Sendable {
    public let question: String
    public let answer: String
    public let quote: String
    public let refs: [Int]

    public init(question: String, answer: String, quote: String, refs: [Int] = []) {
        self.question = question
        self.answer = answer
        self.quote = quote
        self.refs = refs
    }

    var declined: Bool {
        refs.isEmpty && [question, answer, quote].allSatisfy { $0.allSatisfy(\.isWhitespace) }
    }
}

public struct LearningEngine: Sendable {
    public typealias Composite = @Sendable (Data, Int, Data) async throws -> Data
    let composite: Composite?
    let access: LessonAccess?
    let lesson: IncrementalModel?
    let parser: Int64
    let geometry: @Sendable (Data) throws -> HandwritingPage
    let read: @Sendable (Data, Int) async throws -> PrintLayout
    let propose: @Sendable (Evidence) async throws -> ModelProposal?

    public init(
        parser: Int64, geometry: @escaping @Sendable (Data) throws -> HandwritingPage,
        read: @escaping @Sendable (Data, Int) async throws -> PrintLayout,
        lesson: IncrementalModel? = nil, access: LessonAccess? = nil, composite: Composite? = nil,
        propose: @escaping @Sendable (Evidence) async throws -> ModelProposal?
    ) {
        self.composite = composite
        self.access = access
        self.lesson = lesson
        self.parser = parser
        self.geometry = geometry
        self.read = read
        self.propose = propose
    }
}
