import Foundation
import Testing

@testable import EncreCore

private actor ExtractionGate {
    private var pending: CheckedContinuation<Void, Never>?
    private(set) var count = 0
    var isWaiting: Bool { pending != nil }

    func extract(_ current: InkSnapshot, _ original: InkSnapshot) async throws -> [QuestionDraft] {
        count += 1
        if count == 1 { await withCheckedContinuation { pending = $0 } }
        return try LocalSample.extract(current: current, original: original)
    }

    func release() {
        pending?.resume()
        pending = nil
    }
}

@Test func rejectsInvalidSnapshotsAndOnlyUsesRowsStillPresent() throws {
    #expect(InkSnapshot(width: .max, height: 2, alpha: Data()) == nil)
    #expect(InkSnapshot(width: 20, height: 5, alpha: Data([0])) == nil)
    #expect(PageRegion(x: -0.01, y: 0, width: 1, height: 1) == nil)
    #expect(PageRegion(x: 0, y: 0.8, width: 1, height: 0.5) == nil)
    #expect(PageRegion(x: .nan, y: 0, width: 1, height: 1) == nil)
    let original = try mask(Data([1, 2]))
    for (content, keys): ([UInt8], [String]) in [
        ([1, 2], ["summer", "winter"]), ([1, 2, 4], ["summer", "winter"]), ([2], ["winter"]),
        ([1, 2, 3], ["winter"]), ([1], ["summer"]), ([], []),
    ] {
        #expect(try LocalSample.extract(current: mask(Data(content)), original: original).map(\.key) == keys)
    }
}

@Test func runningAgentCoalescesWakeupsAndDiscardsOldExtraction() async throws {
    try await withStudyStore { store, url in
        let page = try await samplePage(store)
        let gate = ExtractionGate()
        let runtime = AgentRuntime(
            store: store, settle: 0.01, render: mask,
            extract: { try await gate.extract($0, $1) })
        await runtime.resume()
        try await eventually { await gate.isWaiting }
        do {
            try await store.save(Data([1]), for: page, expecting: 1)
            try await store.save(Data([2]), for: page, expecting: 2)
            for _ in 0..<12 { await runtime.wake() }
            #expect(try await store.studyOverview().suggestions.isEmpty)
        } catch {
            await gate.release()
            throw error
        }
        await gate.release()
        try await eventually { try await store.studyOverview().analyses.first?.state == .completed }
        await runtime.suspend()
        let state = try await CanvasStore(databaseURL: url).studyOverview()
        #expect(await gate.count == 2)
        #expect(state.suggestions.map(\.answer) == ["hiver"])
        #expect(state.analyses.first?.revision == 3)
    }
}

@Test func resumingRecoversLostNotificationAndEmptyInkSkipsExtraction() async throws {
    try await withStudyStore { store, _ in
        let page = try await samplePage(store)
        try await store.save(Data([0]), for: page, expecting: 1)
        let runtime = AgentRuntime(
            store: store, settle: 0, render: mask,
            extract: { _, _ in
                Issue.record("Erased pages should not be extracted")
                return []
            })
        await runtime.resume()
        try await eventually { try await store.studyOverview().analyses.first?.state == .completed }
        await runtime.suspend()
        let state = try await store.studyOverview()
        #expect(state.analyses.first?.matchCount == 0)
        #expect(state.suggestions.isEmpty)
    }
}

private actor FlakyRenderer {
    var attempts = 0
    func make(_ data: Data) throws -> InkSnapshot {
        attempts += 1
        if attempts == 1 { throw TestError.snapshot }
        return try mask(data)
    }
}

@Test func failedRenderRetriesOnTimerWithoutAnExtraSave() async throws {
    try await withStudyStore { store, _ in
        _ = try await samplePage(store)
        let renderer = FlakyRenderer()
        let agent = AgentRuntime(
            store: store, settle: 0, render: { try await renderer.make($0) },
            extract: LocalSample.extract)
        await agent.resume()
        try await eventually { try await store.studyOverview().suggestions.count == 2 }
        await agent.suspend()
        #expect(try await store.studyOverview().analyses.first?.attempts == 2)
    }
}
