import EncreCore
import SwiftUI

@MainActor @Observable
final class Library {
    let store: CanvasStore
    private let runtime: AgentRuntime
    private var reading: (book: Int64, value: DeepSeekReading)?
    let documents = DocumentPipeline()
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
    private enum Source: Equatable {
        case book(Int64)
        case attachment(Int64)
    }
    @ObservationIgnored private var original: (source: Source, bytes: Task<Data, Error>)?
    private(set) var defaultStyle = PaperStyle(.plain)
    var pageStyle: PaperStyle { pages.isEmpty ? defaultStyle : pages[index].style }
    var insertOffset: Int?
    var imported: ImportSelection?
    private(set) var navigation = 0
    @ObservationIgnored private var cached: [Int64: CanvasPage] = [:]
    @ObservationIgnored private var loading: [Int64: Task<CanvasPage, Error>] = [:]
    var importing = false

    func importPDF(_ url: URL) {
        perform {
            let id = try await Textbook.importFile(url, to: self.store)
            try await self.show(id, importingPDF: true)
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

    let keychain = ModelKeychain(account: EncreApp.preference("default"))
    private(set) var connection: ModelConnection?
    private(set) var permission: LessonPermission?
    private(set) var keychainIssue: String?
    @ObservationIgnored private var session = UUID()

    var canUseModel: Bool {
        currentID != nil && page?.isSample == false && (canReadNotes || page?.background != nil)
    }

    func endSession() {
        session = UUID()
        if access.provider != nil { study.cancelPaper() }
        access.stop()
    }

    func restoreConnection() async {
        do {
            let saved = try await keychain.connection()
            if saved != connection { endSession(); documents.stop() }
            connection = saved
            keychainIssue = nil
            await loadPermission()
        } catch {
            endSession()
            documents.stop()
            connection = nil
            permission = nil
            keychainIssue = error.localizedDescription
        }
    }

    private func loadPermission() async {
        permission = nil
        guard let connection, let currentID else { return }
        let saved = try? await store.permission(in: currentID, connection: connection.id)
        if self.currentID == currentID, self.connection == connection { permission = saved }
    }

    func connect(_ service: CloudLesson, token: String) async throws {
        let key = token.trimmingCharacters(in: .whitespacesAndNewlines)
        #if DEBUG && targetEnvironment(simulator)
            if EncreApp.testID != nil {
                // UI tests must never send a credential or contact a provider.
                guard key == "encre-ui-fixture-1234" else { throw CloudLesson.ConnectionError.key }
            } else { try await service.verify(key: key) }
        #else
            try await service.verify(key: key)
        #endif
        try Task.checkCancellation()
        try await documents.decide(nil, pictures: false, store: store)
        let next = try await keychain.replace(service: service, key: key)
        endSession()
        connection = next
        permission = nil
        keychainIssue = nil
    }

    func disconnect() async throws {
        endSession()
        try await documents.decide(nil, pictures: false, store: store)
        try await keychain.remove()
        connection = nil
        permission = nil
        keychainIssue = nil
    }

    func decide(_ scope: LessonPermission, book: Int64, connection: ModelConnection) async throws {
        guard currentID == book, self.connection == connection else { throw StudyError.outdated }
        endSession()
        try await store.setPermission(scope, in: book, connection: connection.id)
        guard currentID == book, self.connection == connection else { throw StudyError.outdated }
        permission = scope
    }

    /// Activation is restricted to a visible study session. Restoring a key never starts a request.
    func activateLessons() async throws {
        guard canUseModel, let book = currentID, let page, let connection,
              let permission, permission != .local else { throw StudyError.outdated }
        let ticket = session
        let key = try await keychain.key(for: connection)
        guard await page.flush(), session == ticket, currentID == book,
              self.connection == connection, self.permission == permission,
              !Task.isCancelled else { throw CancellationError() }
        study.cancelPaper()
        try await access.enable(connection.service, key: key, notebook: book, store: store,
            automaticChapters: true, combinesPages: true, includeStudyContext: true,
            render: permission == .text ? nil : Handwriting.renderEvidence,
            allowOverview: permission == .fullPage || permission == .annotatedPages,
            arrange: InkPanel.arrange, chapterPanel: InkPanel.pages, allowDocuments: permission == .annotatedPages)
        guard session == ticket, currentID == book, !Task.isCancelled else {
            access.stop()
            throw CancellationError()
        }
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
            await self.restoreConnection()
            self.loaded = true
            try await self.openFirst()
        }
    }

    func open(_ id: Int64, pageID: Int64? = nil) {
        if currentID == id, let page, page.id == (pageID ?? page.id) { navigation += 1; return }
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
        #if DEBUG && targetEnvironment(simulator)
            if EncreApp.testID != nil { throw DeepSeekError.invalidInput }
        #endif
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
            if !book.archived { self.documents.cancel(book.id, library: self) }
            try await self.store.setArchived(!book.archived, notebook: book.id)
            self.study.wake()
            self.books = try await self.store.notebooks()
            if book.archived {
                try await self.show(book.id)
            } else if book.id == self.currentID {
                self.page = nil
                self.cached.removeAll()
                self.original = nil
                self.study.cancelPaper()
                self.endSession()
                self.permission = nil
                self.currentID = nil
                self.pages = []
                try await self.openFirst()
            }
        }
    }

    func addPage(at offset: Int, style: PaperStyle) {
        guard let currentID else { return }
        perform {
            let id = try await self.store.insertPaper(style, in: currentID, at: offset)
            try await self.show(currentID, pageID: id)
        }
    }

    func preparePDF(_ url: URL, at offset: Int) {
        guard let currentID else { return }
        perform {
            let (data, count) = try await Textbook.read(url)
            self.imported = ImportSelection(book: currentID, offset: offset, name: url.lastPathComponent,
                                            data: data, count: count)
        }
    }

    func insert(_ selection: ImportSelection, range: Range<Int>) {
        guard currentID == selection.book else { return }
        perform {
            try await Textbook.validate(selection.data, range: range)
            let id = try await self.store.insertPDF(selection.data, pages: range, in: selection.book, at: selection.offset)
            try await self.show(selection.book, pageID: id)
        }
    }

    func insertPhoto(at offset: Int, read: @escaping @MainActor () async throws -> Data) {
        guard let currentID else { return }
        perform {
            let data = try await Textbook.photo(read())
            let id = try await self.store.insertPDF(data, pages: 0..<1, in: currentID, at: offset, photo: true)
            try await self.show(currentID, pageID: id)
        }
    }

    func changePaper(_ style: PaperStyle, makeDefault: Bool) {
        guard let currentID, let page else { return }
        perform {
            try await self.store.setStyle(style, for: page.id, makeDefault: makeDefault)
            self.pages = try await self.store.pages(in: currentID)
            self.defaultStyle = try await self.store.defaultStyle(in: currentID)
        }
    }

    func toggleBookmark(_ item: Page) {
        guard let currentID else { return }
        perform {
            try await self.store.setBookmark(!item.bookmarked, page: item.id)
            self.pages = try await self.store.pages(in: currentID)
        }
    }

    func move(_ item: Page, to offset: Int) {
        guard let currentID else { return }
        perform {
            try await self.store.movePage(item.id, in: currentID, to: offset)
            self.pages = try await self.store.pages(in: currentID)
            self.navigation += 1
            self.searchRevision += 1
            self.study.cancelPaper()
            self.study.wake()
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

    private func show(_ id: Int64, pageID: Int64? = nil, importingPDF: Bool = false) async throws {
        let all = try await store.notebooks()
        guard let book = all.first(where: { $0.id == id && !$0.archived }) else { return }
        let list = try await store.pages(in: id)
        guard let target = list.first(where: { $0.id == (pageID ?? book.lastPageID) }) ?? list.first else {
            return
        }
        let next = try await load(target, in: id)
        let paper = try await store.defaultStyle(in: id)
        try await store.remember(page: target.id, in: id)
        books = try await store.notebooks()
        pages = list
        defaultStyle = paper
        navigation += 1
        let switching = currentID != id
        if switching {
            study.cancelPaper()
            endSession()
            if target.pdfIndex == nil { original = nil }
            cached.removeAll()
        }
        if page !== next { page?.highlight = nil }
        cached[next.id] = next
        currentID = id
        page = next
        if switching {
            await loadPermission()
            if list.contains(where: { $0.pdfIndex != nil && $0.attachmentID == nil }) {
                documents.load(id, importing: importingPDF, library: self)
            }
        }
        if target.isSample {
            study.wake()
        } else if next.status != .blank {
            try await store.enableStudy(pageID: target.id)
            await runtime.requestHandwriting(pageID: target.id)
        }
    }

    // Thumbnails and adjacent sheets share an in-flight read and retain only the last PDF.
    func sourceBytes(for item: Page, in book: Int64) async throws -> Data {
        let key = item.attachmentID.map(Source.attachment) ?? .book(book)
        if let original, original.source == key { return try await original.bytes.value }
        let bytes = Task { [store] in try await store.pdfOriginal(page: item.id) }
        original = (key, bytes)
        do { return try await bytes.value }
        catch {
            if original?.bytes == bytes { original = nil }
            throw error
        }
    }

    func load(_ item: Page, in book: Int64) async throws -> CanvasPage {
        if let saved = cached[item.id] { return saved }
        if let task = loading[item.id] {
            let value = try await task.value
            if book == currentID, !Task.isCancelled { cached[item.id] = value }
            return value
        }
        let task = Task { @MainActor [self] in
            let stored = try await store.drawing(for: item.id)
            var image: CGImage?
            if let index = item.pdfIndex {
                let bytes = try await sourceBytes(for: item, in: book)
                image = try await Textbook.background(bytes, index: index)
            }
            return try CanvasPage(page: item, stored: stored, store: store, background: image) { [weak self] in
                guard let self else { return }
                if item.isSample { self.study.wake() }
                else {
                    self.searchRevision += 1
                    Task { await self.runtime.requestHandwriting(pageID: item.id) }
                }
            }
        }
        loading[item.id] = task
        defer { loading[item.id] = nil }
        let value = try await task.value
        if book == currentID, !Task.isCancelled { cached[item.id] = value }
        return value
    }

    func trimPages(keeping visible: Set<Int64>) {
        cached = cached.filter { id, p in
            visible.contains(id) || p === page || (p.status != .blank && p.status != .saved)
        }
    }

    func didScroll(to visible: CanvasPage) {
        guard !busy, let currentID, visible !== page, cached[visible.id] === visible else { return }
        page?.highlight = nil
        page = visible
        Task {
            do {
                try await store.remember(page: visible.id, in: currentID)
                if visible.isSample { study.wake() }
                else if visible.status != .blank {
                    try await store.enableStudy(pageID: visible.id)
                    await runtime.requestHandwriting(pageID: visible.id)
                }
            } catch { issue = error.localizedDescription }
        }
    }

    func activity(_ active: Bool) {
        for item in cached.values { item.sceneActivityChanged(isActive: active) }
    }

    // Serialize navigation with persistence. A failed flush keeps the editable canvas on screen.
    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            for item in Array(cached.values) {
                if !(await item.flush()) {
                    page = item
                    navigation += 1
                    return
                }
            }
            do {
                try await action()
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}
