import Foundation
import Testing

@testable import EncreCore

@Test func acceptAndRateExactlyOnceAfterReopening() async throws {
    try await withStudyStore { store, url in
        let question = try #require(try await completeSample(store).first)
        try await store.decide(question, as: .accepted, at: baseline)
        let reopened = CanvasStore(databaseURL: url)
        try await reopened.decide(question, as: .accepted, at: baseline.addingTimeInterval(10))
        let overview = try await reopened.studyOverview()
        #expect(overview.suggestions.count == 1)
        #expect(overview.cards.count == 1)
        let card = try #require(overview.cards.first)
        #expect(card.isDue(at: baseline))
        let event = UUID()
        let next = try await reopened.rate(card, grade: .good, eventID: event, at: baseline)
        #expect(next == baseline.addingTimeInterval(86400))
        let replay = try await store.rate(card, grade: .good, eventID: event, at: baseline.addingTimeInterval(2))
        #expect(replay == next)
        await #expect(throws: StudyError.conflictingEvent) {
            try await store.rate(card, grade: .easy, eventID: event, at: baseline)
        }
        await #expect(throws: StudyError.notReady) {
            try await store.rate(card, grade: .again, eventID: UUID(), at: next)
        }
        let state = try await CanvasStore(databaseURL: url).studyOverview()
        let current = try #require(state.cards.first)
        #expect(current.reviewCount == 1)
        #expect(!current.isDue(at: baseline))
        #expect(current.isDue(at: next))
        #expect(state.recentReviews.count == 1)
        #expect(state.recentReviews.first?.id == event.uuidString)
        await #expect(throws: StudyError.notReady) {
            try await store.rate(current, grade: .easy, eventID: UUID(), at: next.addingTimeInterval(-1))
        }
        try await store.rate(current, grade: .again, eventID: UUID(), at: next)
        #expect(try await store.studyOverview().recentReviews.count == 2)
    }
}

@Test func rejectingAndRestoringDoesNotCreateCardsOrOverrideAcceptance() async throws {
    try await withStudyStore { store, url in
        let question = try #require(try await completeSample(store).first)
        try await store.decide(question, as: .dismissed)
        let reopened = CanvasStore(databaseURL: url)
        let state = try await reopened.studyOverview()
        #expect(state.suggestions.count == 1)
        #expect(state.cards.isEmpty)
        let dismissed = try #require(state.dismissed.first)
        try await reopened.decide(dismissed, as: .proposed)
        #expect(try await reopened.studyOverview().suggestions.count == 2)
        try await store.decide(question, as: .accepted)
        await #expect(throws: StudyError.outdated) { try await reopened.decide(question, as: .dismissed) }
        #expect(try await reopened.studyOverview().cards.count == 1)
    }
}

@Test func staleQuestionsHideAndChangedCardsKeepIdentityAndHistory() async throws {
    try await withStudyStore { store, url in
        let items = try await completeSample(store)
        let accepted = try #require(items.first)
        let other = try #require(items.last)
        let page = accepted.source.pageID
        try await store.decide(accepted, as: .accepted, at: baseline)
        let first = try #require(try await store.studyOverview().cards.first)
        let due = try await store.rate(first, grade: .again, eventID: UUID(), at: baseline)
        try await store.save(Data([2]), for: page, expecting: 1)
        let before = try await store.studyOverview()
        #expect(before.suggestions.isEmpty)
        await #expect(throws: StudyError.outdated) { try await store.decide(other, as: .accepted) }
        let job = try await claim(store)
        try await store.finish(job, drafts: Array(LocalSample.items.suffix(1)), at: baseline)
        let updated = try await store.studyOverview()
        #expect(updated.suggestions.first?.id == other.id)
        #expect(updated.suggestions.first?.source.revision == 2)
        let changed = try #require(updated.cards.first)
        #expect(changed.id == first.id)
        #expect(changed.needsConfirmation)
        #expect(!changed.isDue(at: due))
        await #expect(throws: StudyError.notReady) {
            try await store.rate(changed, grade: .again, eventID: UUID(), at: due)
        }
        try await store.keepCard(changed)
        let kept = try #require(try await store.studyOverview().cards.first)
        #expect(kept.isDue(at: due))
        #expect(!kept.item.source.isCurrent)
        try await store.setCardArchived(true, cardID: kept.id)
        #expect(try await store.studyOverview().cards.first?.archived == true)
        try await store.setCardArchived(false, cardID: kept.id)
        // Undoing the edit makes the original match again, without re-creating a question or a card.
        try await store.save(Data([1, 2]), for: page, expecting: 2)
        let restored = try await claim(store)
        try await store.finish(restored, drafts: LocalSample.items, at: baseline)
        let final = try await CanvasStore(databaseURL: url).studyOverview()
        #expect(final.cards.count == 1)
        #expect(final.cards.first?.item.source.revision == 3)
        #expect(final.cards.first?.reviewCount == 1)
        #expect(final.cards.first?.due == due)
        #expect(final.recentReviews.count == 1)
        #expect(final.suggestions.count == 1)
    }
}

@Test func reviewFailureRollsBackCardUpdateAndCanReplay() async throws {
    try await withStudyStore { store, url in
        let item = try #require(try await completeSample(store).first)
        try await store.decide(item, as: .accepted, at: baseline)
        let card = try #require(try await store.studyOverview().cards.first)
        let event = UUID()
        let other = try Connection(url: url)
        try other.run(
            """
            CREATE TRIGGER interrupt_rating BEFORE INSERT ON review_events
            BEGIN SELECT RAISE(ABORT, 'interrupted'); END
            """)
        await #expect(throws: (any Error).self) {
            try await store.rate(card, grade: .easy, eventID: event, at: baseline)
        }
        let state = try await store.studyOverview()
        #expect(state.cards.first?.reviewCount == 0)
        #expect(state.cards.first?.due == baseline)
        #expect(state.recentReviews.isEmpty)
        try other.run("DROP TRIGGER interrupt_rating")
        try await store.rate(card, grade: .easy, eventID: event, at: baseline)
        #expect(try await store.studyOverview().recentReviews.count == 1)
    }
}

@Test func erasingAllInkRetiresOnlyUnansweredQuestions() async throws {
    try await withStudyStore { store, url in
        let questions = try await completeSample(store)
        let first = try #require(questions.first)
        try await store.decide(first, as: .dismissed)
        try await store.save(Data([0]), for: first.source.pageID, expecting: 1)
        let empty = try await claim(store)
        try await store.finish(empty, drafts: [], at: baseline)
        let overview = try await store.studyOverview()
        #expect(overview.suggestions.isEmpty)
        #expect(overview.dismissed.isEmpty)
        let db = try Connection(url: url)
        let retained = try db.query("SELECT decision FROM study_questions") { SQLRow($0).text(0) }
        #expect(retained == ["dismissed"])
        try await store.save(Data([1, 2]), for: first.source.pageID, expecting: 2)
        let restored = try await claim(store)
        try await store.finish(restored, drafts: LocalSample.items, at: baseline)
        let afterUndo = try await store.studyOverview()
        #expect(afterUndo.dismissed.first?.id == first.id)
        #expect(afterUndo.suggestions.map(\.answer) == ["hiver"])
        await #expect(throws: StudyError.outdated) { try await store.decide(questions[1], as: .accepted) }
    }
}

@Test func adoptionFailureDoesNotConsumeTheSuggestion() async throws {
    try await withStudyStore { store, url in
        let question = try #require(try await completeSample(store).first)
        let db = try Connection(url: url)
        try db.run(
            """
            CREATE TRIGGER fail_card BEFORE INSERT ON review_cards
            BEGIN SELECT RAISE(ABORT, 'interrupted'); END
            """)
        await #expect(throws: (any Error).self) { try await store.decide(question, as: .accepted) }
        let state = try await store.studyOverview()
        #expect(state.suggestions.count == 2)
        #expect(state.cards.isEmpty)
        try db.run("DROP TRIGGER fail_card")
        try await store.decide(question, as: .accepted)
        #expect(try await store.studyOverview().cards.count == 1)
    }
}

@Test func archivedNotebooksPauseProposalsAndReviewsUntilRestored() async throws {
    try await withStudyStore { store, url in
        let items = try await completeSample(store)
        let question = try #require(items.first)
        let book = question.source.notebookID
        try await store.decide(question, as: .accepted, at: baseline)
        let card = try #require(try await store.studyOverview().cards.first)
        try await store.setArchived(true, notebook: book)
        let hidden = try await store.studyOverview()
        #expect(!hidden.hasSamples && hidden.cards.isEmpty && hidden.suggestions.isEmpty)
        await #expect(throws: StudyError.notReady) {
            try await store.rate(card, grade: .hard, eventID: UUID(), at: baseline)
        }
        let reopened = CanvasStore(databaseURL: url)
        try await reopened.setArchived(false, notebook: book)
        let restored = try await reopened.studyOverview()
        #expect(restored.cards == [card])
        #expect(restored.suggestions.count == 1)
        #expect(restored.recentReviews.isEmpty)
    }
}
