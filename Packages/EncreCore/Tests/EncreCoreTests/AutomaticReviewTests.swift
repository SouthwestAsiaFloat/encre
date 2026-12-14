import Foundation
import Testing

@testable import EncreCore

private func inputs(_ texts: [String]) -> [StudyInput] {
    StudyInput.notes(
        texts.enumerated().map { i, text in
            RecognizedLine(
                line: InkLine(
                    indices: [i],
                    region: PageRegion(x: 0.1, y: 0.1 + 0.08 * Double(i), width: 0.4, height: 0.03)!,
                    signature: Data(text.utf8)), text: text)
        })
}

private func publish(_ store: CanvasStore, _ page: Int64, _ texts: [String], _ t: Date = baseline)
    async throws
{
    let revision = try await store.drawing(for: page).revision
    try await store.save(Data([1]), for: page, expecting: revision)
    let step = try await store.nextAnalysis(
        at: t, settle: 0, queue: .learning("test"), discovery: [.page(page)])
    guard case .run(let job) = step, job.pageID == page else { throw TestError.noJob }
    let facts = NoteFact.grouped(inputs(texts)).flatMap(NoteFact.extract)
    #expect(try await store.finishLearning(job, unchanged: [], drafts: [], facts: facts, at: t))
}

@Test func automaticEditsPreserveOnlyStillValidFactsAcrossReopen() async throws {
    try await withStudyStore { store, url in
        let page = try #require(try await store.notebooks().first?.lastPageID)
        try await publish(store, page, ["le quai 码头", "où = 或者", "ou = 或者"])
        let first = try await store.studyOverview()
        #expect(first.cards.count == 3 && first.suggestions.isEmpty)
        let kept = try #require(first.cards.first)
        let wrong = first.cards[1]
        let event = UUID()
        let due = try await store.rate(kept, grade: .again, eventID: event, at: baseline)
        let t = baseline.addingTimeInterval(5)
        try await publish(store, page, ["où = 哪里", "ou = 或者", "le quai：码头", "au bord de 在…旁边"], t)
        let reopened = CanvasStore(databaseURL: url)
        let update = try await reopened.studyOverview()
        #expect(update.cards.count == 4)
        #expect(!update.cards.contains { $0.id == wrong.id })
        #expect(update.cards.filter { $0.batch == t }.count == 2)
        let current = try #require(update.cards.first { $0.id == kept.id })
        #expect(current.reviewCount == 1 && current.due == due && current.batch == baseline)
        #expect(!current.isDue(at: t) && current.isDue(at: due))
        #expect(try await reopened.rate(kept, grade: .again, eventID: event, at: t) == due)
        await #expect(throws: StudyError.notReady) {
            try await reopened.rate(wrong, grade: .good, eventID: UUID(), at: due)
        }
        try await publish(store, page, [])
        #expect(try await store.studyOverview().cards.isEmpty)
        try await publish(store, page, ["le quai = 码头"])
        let restored = try await store.studyOverview()
        #expect(restored.cards.map(\.id) == [kept.id])
        #expect(restored.cards.first?.due == due && restored.recentReviews.count == 1)
    }
}

@Test func crossPageDuplicatesCorrectionsAndNotebookBoundaries() async throws {
    try await withStudyStore { store, _ in
        let book = try #require(try await store.notebooks().first)
        let page = try #require(book.lastPageID)
        let next = try await store.appendPage(to: book.id, paper: .plain)
        let other = try await store.createNotebook(title: "Other", paper: .plain)
        let independent = try #require(try await store.pages(in: other).first?.id)
        try await publish(store, page, ["saisir = 抓住／理解"])
        let first = try #require(try await store.studyOverview().cards.first)
        try await publish(store, next, ["saisir → 理解/抓住"])
        #expect(try await store.studyOverview().cards == [first])
        try await publish(store, page, [])
        let moved = try #require(try await store.studyOverview().cards.first)
        #expect(moved.id == first.id && moved.item.source.pageID == next)
        try await publish(store, independent, ["saisir = 理解/抓住"])
        try await publish(store, page, ["saisir = 输入"])
        let paused = try await store.studyOverview()
        #expect(paused.cards.map { $0.item.source.pageID } == [independent])
        #expect(paused.conflicts.map(\.source.pageID) == [page, next])
        #expect(paused.conflicts.map(\.answer) == ["输入", "理解/抓住"])
        #expect(paused.conflicts.allSatisfy { $0.source.notebookID == book.id && $0.source.isCurrent })
        try await publish(store, page, ["订正：saisir = 输入"])
        let updated = try await store.studyOverview()
        #expect(updated.conflicts.isEmpty)
        #expect(updated.cards.count == 2)
        #expect(updated.cards.contains { $0.item.answer == "输入" })
        await #expect(throws: StudyError.notReady) {
            try await store.rate(moved, grade: .easy, eventID: UUID(), at: baseline)
        }
        try await store.setArchived(true, notebook: book.id)
        #expect(try await store.studyOverview().cards.map { $0.item.source.pageID } == [independent])
    }
}

@Test func lateAutoResultCannotWriteAndFailedCommitIsRetryable() async throws {
    try await withStudyStore { store, url in
        let p = try #require(try await store.notebooks().first?.lastPageID)
        try await store.save(Data([1]), for: p, expecting: 0)
        let queue = AnalysisQueue.learning("test")
        guard case .run(let old) = try await store.nextAnalysis(at: baseline, settle: 0, queue: queue)
        else { throw TestError.noJob }
        try await store.save(Data([2]), for: p, expecting: 1)
        let facts = inputs(["je suis = 我是"]).flatMap(NoteFact.extract)
        #expect(
            try await !store.finishLearning(old, unchanged: [], drafts: [], facts: facts, at: baseline))
        let new = CanvasStore(databaseURL: url)
        guard case .run(let job) = try await new.nextAnalysis(at: baseline, settle: 0, queue: queue)
        else { throw TestError.noJob }
        let db = try Connection(url: url)
        try db.run(
            "CREATE TRIGGER stop BEFORE INSERT ON point_sources BEGIN SELECT RAISE(ABORT, 'test'); END")
        await #expect(throws: (any Error).self) {
            try await new.finishLearning(job, unchanged: [], drafts: [], facts: facts, at: baseline)
        }
        #expect(try db.query("SELECT id FROM study_questions") { _ in 1 }.isEmpty)
        try db.run("DROP TRIGGER stop")
        #expect(
            try await new.finishLearning(job, unchanged: [], drafts: [], facts: facts, at: baseline))
        #expect(
            try await !new.finishLearning(job, unchanged: [], drafts: [], facts: facts, at: baseline))
        #expect(try await new.studyOverview().cards.count == 1)
    }
}

@Test func upgradeFromBuildEightPreservesGradedCardsAndDoesNotEnrollOtherBooks() async throws {
    try await withStudyStore { store, url in
        let items = try await completeSample(store)
        try await store.decide(items[0], as: .accepted, at: baseline)
        try await store.decide(items[1], as: .dismissed)
        let card = try #require(try await store.studyOverview().cards.first)
        try await store.rate(card, grade: .good, eventID: UUID(), at: baseline)
        let before = try await store.studyOverview()
        let db = try Connection(url: url)
        try db.run("ALTER TABLE learning_jobs DROP COLUMN lesson")
        try db.run("DROP TABLE point_sources")
        try db.run("DROP TABLE review_points")
        try db.run("PRAGMA user_version=5")
        let reopened = CanvasStore(databaseURL: url)
        #expect(try await reopened.studyOverview() == before)
        #expect(try db.query("PRAGMA foreign_key_check") { _ in 1 }.isEmpty)
        #expect(try db.query("SELECT * FROM learning_pages") { _ in 1 }.isEmpty)
        #expect(try db.query("PRAGMA integrity_check") { SQLRow($0).text(0) } == ["ok"])
    }
}

@Test func noAutomaticGuessFromNoiseOrLeakingQuestion() {
    let rejected = inputs(["mot", "TODO: class", "réponse = réponse", "clé = ???", "été=I*", "12:30"])
    #expect(rejected.flatMap(NoteFact.extract).isEmpty)
    let accepted = inputs(["Elle [a] faim.", "dîner = 晚餐；déjeuner = 午餐"])
    let points = accepted.flatMap(NoteFact.extract)
    #expect(points.map(\.answer) == ["a", "晚餐", "午餐"])
    #expect(points.first?.prompt == "Elle ＿＿＿ faim.")
}
