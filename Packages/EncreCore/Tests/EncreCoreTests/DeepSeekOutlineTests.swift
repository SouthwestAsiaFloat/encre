import Foundation
import Testing

@testable import EncreCore

private func envelope(_ content: String, finish: String = "stop") throws -> Data {
    try JSONSerialization.data(withJSONObject: [
        "model": "offline-fixture",
        "usage": ["prompt_tokens": 100, "completion_tokens": 30],
        "choices": [["finish_reason": finish, "message": ["content": content]]],
    ])
}

private let sample = """
    {"topics":[{"title":"蒸发吸热","pages":[
        {"page":1,"quote":"蒸发吸热"},
        {"page":2,"quote":"L'eau se transforme en vapeur et refroidit le tissu."}]}]}
    """

@Test func previewIsTheOnlyMaterialSentAndRulesStayLocal() async throws {
    let original = await OutlineBook.pilot.indexed()
    let selection = try #require(DeepSeekSelection(original, range: 1...2))
    let payload = try #require(
        try JSONSerialization.jsonObject(with: selection.body()) as? [String: Any])
    let messages = try #require(payload["messages"] as? [[String: String]])
    #expect(messages.count == 2 && messages.last?["role"] == "user")
    let sent = try #require(messages.last?["content"])
    let expected = try JSONEncoder().encode(selection.excerpts)
    #expect(
        try (JSONSerialization.jsonObject(with: Data(sent.utf8)) as? NSArray)
            == (JSONSerialization.jsonObject(with: expected) as? NSArray))
    #expect(!sent.contains("avocat") && !sent.contains(OutlineBook.pilot.name))
    #expect(!sent.contains("revision") && !sent.contains("region"))
    #expect(DeepSeekSelection(original, range: 1...17) == nil)
    #expect(DeepSeekSelection(original, range: 0...1) == nil)
    let reading = try selection.decode(envelope(sample), status: 200, milliseconds: 100)
    let suggested = original.applying(reading)
    #expect(suggested.chapters.first?.lastNumber == 2)
    #expect(suggested.chapters.first?.title == "蒸发吸热")
    #expect(suggested.matching("蒸发吸热").map(\.number) == [1, 2])
    #expect(
        reading.model == "offline-fixture" && reading.inputTokens == 100 && reading.outputTokens == 30)
    let link = try #require(suggested.related(to: original.pages[0]).first)
    #expect(link.viaDeepSeek && link.page.number == 2)
    let evidence = try #require(link.evidence)
    #expect(evidence.text.contains("vapeur"))
    #expect(link.page.location(of: evidence)?.region == evidence.fragment.region)
    #expect(link.page.location(of: evidence)?.region != link.page.source?.region)
    #expect(suggested.applying(nil).chapters == original.chapters)
    #expect(
        suggested.pages == original.pages
            && suggested.pages.allSatisfy { $0.digest?.modelAssisted == false })
}

@Test func invalidCloudResponsesCannotReplaceLocalIndex() async throws {
    let original = await OutlineBook.pilot.indexed()
    let selection = try #require(DeepSeekSelection(original, range: 1...2))
    for status in [301, 401, 402, 429, 503] {
        #expect(throws: DeepSeekError.http(status)) {
            try selection.decode(Data(), status: status, milliseconds: 0)
        }
    }
    for content in [
        "", "  ", "not json", "{}", #"{"topics":[]}"#,
        sample.replacingOccurrences(of: "蒸发吸热", with: "编造主题"),
        sample.replacingOccurrences(of: "vapeur", with: "liquide"),
        sample.replacingOccurrences(of: #""page":2"#, with: #""page":1"#),
        sample.replacingOccurrences(of: #""page":2"#, with: #""page":3"#),
        sample.replacingOccurrences(of: #""title":"蒸发吸热""#, with: #""title":"蒸发制冷""#),
        sample.replacingOccurrences(
            of: #"L'eau se transforme en vapeur et refroidit le tissu."#, with: "蒸发吸热"),
        #"{"topics":[{"title":"蒸发吸热","pages":[{"page":1,"quote":"蒸发吸热"}]}]}"#,
    ] {
        let data = try envelope(content)
        #expect(throws: DeepSeekError.invalidResponse) {
            try selection.decode(data, status: 200, milliseconds: 0)
        }
    }
    let truncated = try envelope(sample, finish: "length")
    #expect(throws: DeepSeekError.invalidResponse) {
        try selection.decode(truncated, status: 200, milliseconds: 0)
    }
    await #expect(throws: DeepSeekError.invalidInput) { try await selection.send(apiKey: "") }
    #expect(original.reading == nil && original.chapters.first?.lastNumber == 1)
}

@Test func cloudReadingRespectsEditsAndRejectsStaleOrMovedEvidence() async throws {
    let original = await OutlineBook.pilot.indexed()
    let selection = try #require(DeepSeekSelection(original, range: 1...2))
    let reading = try selection.decode(envelope(sample), status: 200, milliseconds: 0)
    func replacing(_ page: OutlinePage, book: Int64 = 10) -> NotebookOutline {
        OutlineTopics.build(
            book: book, pages: original.pages.map { $0.id == page.id ? page : $0 },
            includesUnmarked: true
        ).applying(reading)
    }
    let second = original.pages[1]
    func edit(_ page: OutlinePage, _ boundary: ChapterBoundary, revision: Int64 = 1) -> OutlinePage {
        OutlinePage(
            id: page.id, number: page.number, revision: revision, state: page.state,
            digest: page.digest, isPDF: page.isPDF, boundary: boundary,
            chapterName: boundary == .start ? "手动" : nil, source: page.source)
    }
    let split = replacing(edit(second, .start))
    #expect(split.reading != nil && split.chapters.first?.lastNumber == 1)
    #expect(split.chapters[1].title == "手动")
    #expect(replacing(edit(original.pages[2], .join)).chapters.first?.lastNumber == 3)
    #expect(replacing(edit(second, .automatic, revision: 2)).reading == nil)
    #expect(replacing(second, book: 11).reading == nil)
    let changed = await OutlineBook.development[0].indexed()
    #expect(changed.applying(reading).reading == nil)
    #expect(DeepSeekSelection(changed, range: 6...6) == nil)
}

/// Offline replay of the verified fields from the single live pilot. No API call or credential.
func offlinePilot(_ local: NotebookOutline) throws -> NotebookOutline {
    let selection = try #require(DeepSeekSelection(local, range: 1...7))
    let content = """
        {"topics":[
          {"title":"蒸发吸热","pages":[{"page":1,"quote":"蒸发吸热"},
              {"page":2,"quote":"Le linge sèche"},{"page":7,"quote":"汗液散热"}]},
          {"title":"Un avocat au tribunal","pages":[{"page":3,"quote":"Un avocat au tribunal"},
              {"page":4,"quote":"职业词汇"}]},
          {"title":"Un avocat bien mûr","pages":[{"page":5,"quote":"Un avocat bien mûr"},
              {"page":6,"quote":"水果词汇"}]}
        ]}
        """
    let reading = try selection.decode(envelope(content), status: 200, milliseconds: 0)
    return local.applying(reading)
}

@Test func replayCrossLanguagePilot() async throws {
    let local = await OutlineBook.pilot.indexed()
    let replay = try offlinePilot(local)
    let (starts, pairs) = predictions(replay)
    #expect(starts == OutlineBook.pilot.starts)
    #expect(pairs == OutlineBook.pilot.positives)
    #expect(replay.applying(nil).chapters == local.chapters)
}

@Test func previewCapsDensePagesAndKeepsMarginEvidence() async throws {
    let text = String(repeating: "本页文字", count: 48)
    let book = OutlineBook(
        name: "不发送的书名", starts: [], clusters: [],
        pages: (1...20).map { "题目\($0)|" + text + "|第三行|第四行@手写旁注" }, scans: [1])
    let local = await book.indexed()
    #expect(DeepSeekSelection(local, range: 1...17) == nil)
    let selection = try #require(DeepSeekSelection(local, range: 1...16))
    #expect(selection.excerpts.count == 16)
    let first = try #require(selection.excerpts.first)
    #expect(first.lines == ["题目1", String(text.prefix(120)), "手写旁注"])
    #expect(local.pages[0].digest?.evidence.prefix(3).map(\.origin) == [.scan, .scan, .ink])
    let single = try #require(DeepSeekSelection(local, range: 1...1))
    let quote = String(text.prefix(120))
    let content = """
        {"topics":[{"title":"本页文字","pages":[{"page":1,"quote":"\(quote)"}]}]}
        """
    let reading = try single.decode(envelope(content), status: 200, milliseconds: 1)
    #expect(reading.matches[1]?.quote == quote)
    #expect(reading.matches[1]?.line.text == text)
    #expect(throws: DeepSeekError.invalidResponse) {
        try single.decode(
            envelope(content.replacingOccurrences(of: quote, with: text)),
            status: 200, milliseconds: 1)
    }
}
