import EncreCore
import SwiftUI

@MainActor @Observable
final class Library {
    private let store: CanvasStore
    private let runtime: AgentRuntime
    private var reading: (book: Int64, value: DeepSeekReading)?
    let study: StudyModel
    let access: LessonAccess
    let handwritingRule: String?
    let canReadNotes: Bool
    private(set) var searchRevision = 0
    private(set) var books: [Notebook] = []
    private(set) var pages: [Page] = []
    private(set) var currentID: Int64?
    private(set) var page: CanvasPage?
    private(set) var busy = false
    private(set) var loaded = false
    var issue: String?
    var export: PDFExport?
    private var original: Data?
    var importing = false

    func importPDF(_ url: URL) {
        perform {
            let id = try await Textbook.importFile(url, to: self.store)
            try await self.show(id)
        }
    }

    var book: Notebook? { books.first { $0.id == currentID } }
    var index: Int { pages.firstIndex { $0.id == page?.id } ?? 0 }
    var paper: Paper { pages.isEmpty ? .dots : pages[index].paper }

    init(store: CanvasStore, runtime: AgentRuntime, access: LessonAccess, handwritingRule: String?, canReadNotes: Bool) {
        self.access = access
        self.store = store
        self.runtime = runtime
        self.study = StudyModel(store: store, runtime: runtime)
        self.canReadNotes = canReadNotes
        self.handwritingRule = handwritingRule
    }

    func enableLessons(_ provider: CloudLesson, key: String, notebook: Int64, includeChapter: Bool, automaticChapters: Bool, combinesPages: Bool, includeStudyContext: Bool, images: Bool, overview: Bool) async throws {
        guard currentID == notebook, let page, !page.isSample, page.background == nil,
            await page.flush(), currentID == notebook else { throw StudyError.outdated }
        try await access.enable(provider, key: key, notebook: notebook, store: store, includeChapter: includeChapter,
                                automaticChapters: automaticChapters, combinesPages: combinesPages, includeStudyContext: includeStudyContext,
                                render: images ? Handwriting.renderEvidence : nil, allowOverview: overview, arrange: InkPanel.arrange)
        if currentID != notebook { access.stop() }
    }

    func observe() async {
        for await event in runtime.events {
            searchRevision += 1
            await study.handle(event)
        }
    }

    func prepareSearch() {
        Task { await runtime.requestHandwriting() }
    }

    func search(_ query: String) async throws -> HandwritingSearch? {
        guard let handwritingRule else { return nil }
        return try await store.searchHandwriting(query, rule: handwritingRule)
    }

    func reindexPage() {
        guard let page, !page.isSample, handwritingRule != nil else { return }
        perform {
            try await self.store.resetHandwriting(pageID: page.id)
            page.highlight = nil
            self.searchRevision += 1
            await self.runtime.requestHandwriting(pageID: page.id)
        }
    }

    func retrySearch() {
        Task {
            do {
                try await store.retryHandwriting()
                await runtime.wake()
            } catch {
                issue = error.localizedDescription
            }
        }
    }

    func start() {
        perform {
            #if DEBUG && targetEnvironment(simulator)
                if EncreApp.testID != nil {
                    try await SampleDrawing.prepareTestInk(in: self.store)
                    try await SampleDrawing.textbookFixture(in: self.store)
                    await self.runtime.wake()
                }
            #endif
            self.books = try await self.store.notebooks()
            self.loaded = true
            try await self.openFirst()
        }
    }

    func open(_ id: Int64, pageID: Int64? = nil) {
        if currentID == id, let page, page.id == (pageID ?? book?.lastPageID) { return }
        perform { try await self.show(id, pageID: pageID) }
    }

    func create(title: String, paper: Paper) {
        perform {
            let id = try await self.store.createNotebook(title: title, paper: paper)
            try await self.show(id)
        }
    }

    func createSample() {
        perform {
            let data = SampleDrawing.drawing.dataRepresentation()
            let id = try await self.store.createSampleNotebook(drawing: data)
            try await self.show(id)
        }
    }

    func prepareStudy(_ present: @escaping @MainActor () -> Void) {
        perform {
            await self.study.refresh()
            present()
        }
    }

    func prepareOutline(_ present: @escaping @MainActor () -> Void) {
        guard let currentID else { return }
        perform {
            await self.runtime.requestOutline(notebookID: currentID)
            present()
        }
    }

    func outline(for id: Int64) async throws -> NotebookOutline {
        guard let version = runtime.outlineVersion else { throw StudyError.notReady }
        let local = try await store.outline(notebookID: id, version: version)
        guard let reading, reading.book == id else { return local }
        let projection = local.applying(reading.value)
        if projection.reading == nil { self.reading = nil }
        return projection
    }

    func requestReading(_ selection: DeepSeekSelection, book: Int64, key: String) async throws {
        guard currentID == book, selection.isCurrent(in: try await outline(for: book)) else {
            throw StudyError.outdated
        }
        try Task.checkCancellation()
        let result = try await selection.send(apiKey: key)
        guard currentID == book, selection.isCurrent(in: try await outline(for: book)) else {
            throw StudyError.outdated
        }
        try Task.checkCancellation()
        reading = (book, result)
        searchRevision += 1
    }

    func clearReading() {
        reading = nil
        searchRevision += 1
    }

    func setOutlineScope(_ full: Bool, in book: Int64) async throws {
        try await store.setFullOutline(full, notebookID: book)
        await runtime.requestOutline(notebookID: book)
        searchRevision += 1
    }

    func rebuildOutline(in book: Int64, failedOnly: Bool) async throws {
        try await store.rebuildOutline(notebookID: book, failedOnly: failedOnly)
        await runtime.requestOutline(notebookID: book)
        searchRevision += 1
    }

    func setChapter(_ boundary: ChapterBoundary, at page: Int64, title: String = "") async throws {
        try await store.setChapter(boundary, at: page, title: title)
        searchRevision += 1
    }

    func locate(_ source: SourceLocation) {
        perform {
            if self.page?.id != source.pageID {
                try await self.show(source.notebookID, pageID: source.pageID)
            }
            let saved = try await self.store.drawing(for: source.pageID)
            guard self.page?.id == source.pageID else { throw StudyError.outdated }
            self.page?.highlight = saved.revision == source.revision ? source.region : nil
            if saved.revision != source.currentRevision { throw StudyError.outdated }
        }
    }

    func rename(_ id: Int64, title: String) {
        perform {
            try await self.store.rename(id, to: title)
            self.study.wake()
            self.books = try await self.store.notebooks()
        }
    }

    func archive(_ book: Notebook) {
        perform {
            try await self.store.setArchived(!book.archived, notebook: book.id)
            self.study.wake()
            self.books = try await self.store.notebooks()
            if book.archived {
                try await self.show(book.id)
            } else if book.id == self.currentID {
                self.page = nil
                self.study.cancelPaper()
                self.access.stop()
                self.currentID = nil
                self.pages = []
                try await self.openFirst()
            }
        }
    }

    func addPage() {
        guard let currentID else { return }
        perform {
            let id = try await self.store.appendPage(to: currentID, paper: self.paper)
            try await self.show(currentID, pageID: id)
        }
    }

    func changePaper(_ paper: Paper) {
        guard let currentID, let page else { return }
        perform {
            try await self.store.setPaper(paper, for: page.id)
            self.pages = try await self.store.pages(in: currentID)
        }
    }

    func exportBook() {
        guard let book else { return }
        perform {
            self.export = try await PDFExport.make(title: book.title, pages: self.pages, store: self.store)
        }
    }

    private func openFirst() async throws {
        if let first = books.first(where: { !$0.archived }) {
            try await show(first.id)
        }
    }

    private func show(_ id: Int64, pageID: Int64? = nil) async throws {
        let all = try await store.notebooks()
        guard let book = all.first(where: { $0.id == id && !$0.archived }) else { return }
        let list = try await store.pages(in: id)
        guard let target = list.first(where: { $0.id == (pageID ?? book.lastPageID) }) ?? list.first else {
            return
        }
        let stored = try await store.drawing(for: target.id)
        var pdf: Data?
        var image: CGImage?
        if let index = target.pdfIndex {
            if currentID == id, let original {
                pdf = original
            } else {
                pdf = try await store.pdfOriginal(page: target.id)
            }
            if let pdf { image = try await Textbook.background(pdf, index: index) }
        }
        let next = try CanvasPage(page: target, stored: stored, store: store, background: image) {
            [weak self] in
            guard let self else { return }
            if target.isSample {
                self.study.wake()
            } else {
                self.searchRevision += 1
                Task { await self.runtime.requestHandwriting(pageID: target.id) }
            }
        }
        try await store.remember(page: target.id, in: id)
        books = try await store.notebooks()
        pages = list
        original = pdf
        if currentID != id { study.cancelPaper(); access.stop() }
        currentID = id
        page = next
        if target.isSample {
            study.wake()
        } else if stored.data != nil {
            try await store.enableStudy(pageID: target.id)
            await runtime.requestHandwriting(pageID: target.id)
        }
    }

    // Serialize navigation with persistence. A failed flush keeps the editable canvas on screen.
    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            if let page, !(await page.flush()) { return }
            do {
                try await action()
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}
