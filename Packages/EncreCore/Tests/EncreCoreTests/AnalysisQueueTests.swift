import Foundation
import Testing

@testable import EncreCore

@Test func onlyRegisteredPagesRunAndACrashBeforeEnqueueRecovers() async throws {
    try await withStudyStore { store, url in
        let personal = try #require(try await store.notebooks().first?.lastPageID)
        try await store.save(Data([1, 2]), for: personal, expecting: 0)
        if case .idle = try await store.nextAnalysis(at: baseline, settle: 0) {
        } else {
            Issue.record("Personal page ran")
        }
        let sample = try await samplePage(store)
        let book = try #require(try await store.notebooks().first)
        let extra = try await store.appendPage(to: book.id, paper: .dots)
        try await store.save(Data([1, 2]), for: extra, expecting: 0)
        let reopened = CanvasStore(databaseURL: url)
        let job = try await claim(reopened)
        #expect(job.pageID == sample)
        #expect(job.drawing == job.original)
        #expect(try await reopened.finish(job, drafts: LocalSample.items, at: baseline))
        #expect(try await reopened.studyOverview().analyses.count == 1)
        if case .idle = try await reopened.nextAnalysis(at: baseline, settle: 0) {
        } else {
            Issue.record("Unexpected extra job")
        }
    }
}

@Test func continuousEditsSettleAtLatestRevisionOnly() async throws {
    try await withStudyStore { store, _ in
        let page = try await samplePage(store)
        for revision in 1...4 {
            let time = baseline.addingTimeInterval(Double(revision) * 0.25)
            try await store.save(Data([UInt8(revision)]), for: page, expecting: Int64(revision))
            let step = try await store.nextAnalysis(at: time, settle: 0.8)
            guard case .wait(let next) = step else {
                Issue.record("Did not debounce")
                return
            }
            #expect(next == time.addingTimeInterval(0.8))
        }
        let job = try await claim(store, at: baseline.addingTimeInterval(2))
        #expect(job.revision == 5)
        #expect(job.attempt == 1)
        #expect(job.drawing == Data([4]))
        #expect(try await store.studyOverview().analyses.count == 1)
    }
}

@Test func revisionAndLeaseBlockLateResultsIncludingAfterReopen() async throws {
    try await withStudyStore { store, url in
        let page = try await samplePage(store)
        let old = try await claim(store)
        try await store.save(Data([2]), for: page, expecting: 1)
        #expect(try await !store.finish(old, drafts: LocalSample.items, at: baseline))
        let current = try await claim(store)
        let newer = Array(LocalSample.items.suffix(1))
        #expect(try await store.finish(current, drafts: newer, at: baseline))
        #expect(try await !store.fail(old, message: "late", at: baseline))
        #expect(try await !store.finish(old, drafts: LocalSample.items, at: baseline))
        #expect(try await !store.finish(current, drafts: newer, at: baseline))
        let overview = try await CanvasStore(databaseURL: url).studyOverview()
        #expect(overview.suggestions.map(\.answer) == ["hiver"])
        #expect(overview.analyses.first?.state == .completed)
        #expect(overview.analyses.first?.revision == 2)
    }
}

@Test func reclaimAfterInterruptionAndRejectExpiredOwner() async throws {
    try await withStudyStore { store, url in
        _ = try await samplePage(store)
        let old = try await claim(store)
        let reopened = CanvasStore(databaseURL: url)
        let expiry = baseline.addingTimeInterval(CanvasStore.leaseDuration)
        let step = try await reopened.nextAnalysis(at: baseline, settle: 0)
        guard case .wait(let until) = step else {
            Issue.record("Lost lease")
            return
        }
        #expect(until == expiry)
        #expect(try await !store.finish(old, drafts: LocalSample.items, at: expiry))
        let successor = try await claim(reopened, at: expiry)
        #expect(successor.lease != old.lease)
        #expect(successor.attempt == 2)
        #expect(try await !store.finish(old, drafts: [], at: expiry))
        #expect(try await reopened.finish(successor, drafts: LocalSample.items, at: expiry))
        #expect(try await store.studyOverview().suggestions.count == 2)
    }
}

@Test func repeatedFailuresBackOffAndManualRetryIsDurable() async throws {
    try await withStudyStore { store, url in
        let page = try await samplePage(store)
        var now = baseline
        for attempt in 1...3 {
            let job = try await claim(store, at: now)
            #expect(job.attempt == attempt)
            #expect(try await store.fail(job, message: "test", at: now))
            let step = try await store.nextAnalysis(at: now, settle: 0)
            if attempt < 3 {
                guard case .wait(let until) = step else {
                    Issue.record("Missing retry")
                    return
                }
                #expect(until == now.addingTimeInterval(attempt == 1 ? 1 : 4))
                now = until
            } else if case .idle = step {
            } else {
                Issue.record("Exceeded retry cap")
            }
        }
        let reopened = CanvasStore(databaseURL: url)
        let state = try #require(try await reopened.studyOverview().analyses.first)
        #expect(state.state == .failed)
        #expect(state.message == "test")
        try await reopened.retryAnalysis(pageID: page)
        let retried = try await claim(reopened, at: Date.now.addingTimeInterval(1))
        #expect(retried.attempt == 1)
    }
}

@Test func archiveAndRestoreInvalidatesClaimEvenIfPageIsUnchanged() async throws {
    try await withStudyStore { store, _ in
        _ = try await samplePage(store)
        let job = try await claim(store)
        let book = try #require(try await store.notebooks().first)
        try await store.setArchived(true, notebook: book.id)
        #expect(try await store.studyOverview().analyses.isEmpty)
        #expect(try await !store.finish(job, drafts: LocalSample.items, at: baseline))
        try await store.setArchived(false, notebook: book.id)
        let second = try await claim(store)
        #expect(try await !store.finish(job, drafts: LocalSample.items, at: baseline))
        #expect(try await store.finish(second, drafts: LocalSample.items, at: baseline))
        #expect(try await store.studyOverview().suggestions.count == 2)
    }
}

@Test func interruptedCandidateTransactionIsAllOrNothing() async throws {
    try await withStudyStore { store, url in
        _ = try await samplePage(store)
        let job = try await claim(store)
        let other = try Connection(url: url)
        try other.run(
            """
            CREATE TRIGGER stop_halfway BEFORE INSERT ON study_questions WHEN NEW.item_key = 'winter'
            BEGIN SELECT RAISE(ABORT, 'interrupted'); END
            """)
        await #expect(throws: (any Error).self) {
            try await store.finish(job, drafts: LocalSample.items, at: baseline)
        }
        let interrupted = try await store.studyOverview()
        #expect(interrupted.suggestions.isEmpty)
        #expect(interrupted.analyses.first?.state == .running)
        try other.run("DROP TRIGGER stop_halfway")
        #expect(try await store.finish(job, drafts: LocalSample.items, at: baseline))
        #expect(try await store.studyOverview().suggestions.count == 2)
    }
}
