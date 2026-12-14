import Foundation
import Testing

@testable import EncreCore

private let sample = LessonRequest(
    changed: [.init(id: 1, x: 12, y: 14, text: "Le train arrive à midi.", margin: nil, revised: false)],
    nearby: [])

@Test func cloudUsesOnlyAuthorizedFutureRevisionsAndClearsOnRevocation() async throws {
    try await withStudyStore { store, _ in
        let book = try #require(try await store.notebooks().first)
        let page = try #require(book.lastPageID)
        try await store.save(Data([1]), for: page, expecting: 0)
        let other = try await store.createNotebook(title: "unrelated", paper: .plain)
        let session = await LessonAccess { service, batch, key in
            #expect(service == .gemini && key == "ephemeral-placeholder")
            #expect(batch.purpose == .draft && batch.prompt == (try? sample.json()))
            return #"{"cards":[]}"#
        }
        #expect(await session.model(notebook: book.id, page: page, revision: 2) == nil)
        try await session.enable(.gemini, key: "ephemeral-placeholder", notebook: book.id, store: store)
        #expect(await session.model(notebook: book.id, page: page, revision: 1) == nil)
        #expect(await session.model(notebook: other, page: page, revision: 2) == nil)
        let next = try await store.appendPage(to: book.id, paper: .plain)
        #expect(await session.model(notebook: book.id, page: next, revision: 1) != nil)
        let live = try #require(await session.model(notebook: book.id, page: page, revision: 2))
        #expect(live.method == .gemini)
        _ = try await live.generate(sample)
        #expect(await session.remaining == 19)
        await session.stop()
        await #expect(throws: (any Error).self) { try await live.generate(sample) }
        #expect(await session.provider == nil)
        try await session.enable(.qwen, key: "ephemeral-placeholder", notebook: book.id, store: store)
        await #expect(throws: (any Error).self) { try await live.generate(sample) }
        #expect(await session.remaining == 20)
    }
}

@Test func requestCapAndErrorCannotCauseUnattendedResends() async throws {
    try await withStudyStore { store, _ in
        let book = try #require(try await store.notebooks().first)
        let page = try #require(book.lastPageID)
        let access = await LessonAccess { service, _, _ in
            if service == .deepseek { throw TestError.timeout }
            return #"{"cards":[]}"#
        }
        try await access.enable(.qwen, key: "ephemeral-placeholder", notebook: book.id, store: store)
        let model = try #require(await access.model(notebook: book.id, page: page, revision: 1))
        for _ in 0..<20 { _ = try await model.generate(sample) }
        #expect(await access.provider == nil)
        await #expect(throws: (any Error).self) { try await model.generate(sample) }
        try await access.enable(.deepseek, key: "ephemeral-placeholder", notebook: book.id, store: store)
        let failing = try #require(await access.model(notebook: book.id, page: page, revision: 2))
        await #expect(throws: (any Error).self) { try await failing.generate(sample) }
        #expect(await access.provider == nil)
        #expect(await access.model(notebook: book.id, page: page, revision: 3) == nil)
    }
}

@Test func cloudGrantRevokedWhileProviderInFlightDropsResponse() async throws {
    try await withStudyStore { store, _ in
        let book = try #require(try await store.notebooks().first)
        let page = try #require(book.lastPageID)
        let (start, started) = AsyncStream<Void>.makeStream()
        let (gate, finish) = AsyncStream<Void>.makeStream()
        let session = await LessonAccess { _, _, _ in
            started.finish()
            for await _ in gate {}
            return #"{"cards":[]}"#
        }
        try await session.enable(.qwen, key: "ephemeral-placeholder", notebook: book.id, store: store)
        let enabled = try #require(await session.model(notebook: book.id, page: page, revision: 2))
        let work = Task { try await enabled.generate(sample) }
        for await _ in start {}
        await session.stop()
        finish.finish()
        await #expect(throws: (any Error).self) { try await work.value }
    }
}

@Test func providerEnvelopesUseOnlyCurrentTranscriptionAndTypedOutputs() throws {
    let text = #"{"points":[{"source":1,"support":0,"cue":"train","recall":"Le train arrive à 【midi】."}]}"#
    for provider in CloudLesson.allCases {
        let payload = String(decoding: try provider.payload(.draft(sample)), as: UTF8.self)
        #expect(payload.contains("Le train arrive à midi."))
        #expect(!["apiKey", "title", "notebookID", "revision", "drawing", "grade"].contains(where: payload.contains))
        #expect(provider.endpoint.scheme == "https" && provider.endpoint.query == nil)
        let response: [String: Any]
        if provider.google {
            let parts: [[String: Any]] = [["thought": true, "text": "not returned"], ["text": text]]
            response = ["candidates": [["finishReason": "STOP", "content": ["parts": parts]]]]
        } else {
            response = ["choices": [["finish_reason": "stop", "message": ["content": text]]]]
        }
        let parsed = try provider.response(JSONSerialization.data(withJSONObject: response))
        let point = try #require(try LessonResponse.decode(parsed).first)
        #expect(point.question == "Le train arrive à ＿＿＿." && point.answer == "midi")
        #expect(throws: (any Error).self) { try provider.response(Data("{}".utf8)) }
    }
}
