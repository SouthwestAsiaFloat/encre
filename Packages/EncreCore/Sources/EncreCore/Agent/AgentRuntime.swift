import Foundation

/// The application owns one runtime. No queue item depends on the lifetime of a view.
public actor AgentRuntime {
    public typealias Render = @Sendable (Data) async throws -> InkSnapshot
    typealias Extract = @Sendable (InkSnapshot, InkSnapshot) async throws -> [QuestionDraft]

    public enum Event: Sendable {
        case changed
        case unavailable(String)
    }

    public nonisolated let events: AsyncStream<Event>
    private let notify: AsyncStream<Event>.Continuation
    private let store: CanvasStore
    private let render: Render
    private let extract: Extract
    private let handwriting: HandwritingIndexer?
    private let learning: LearningEngine?
    private let outline: PageIndexer?
    public nonisolated let outlineVersion: OutlineVersion?
    private var outlineDiscovery: Set<Discovery> = []
    private var document: (book: Int64, attachment: Int64?, bytes: Data)?
    private let settle: TimeInterval
    private var active = false
    private var anotherPass = false
    private var discovery: Set<Discovery> = []
    private var learningDiscovery: Set<Discovery> = []
    private var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    public init(
        store: CanvasStore, render: @escaping Render, handwriting: HandwritingIndexer? = nil,
        learning: LearningEngine? = nil, outline: PageIndexer? = nil
    ) {
        self.init(
            store: store, settle: 0.8, render: render, extract: LocalSample.extract, handwriting: handwriting,
            learning: learning, outline: outline)
    }

    init(
        store: CanvasStore, settle: TimeInterval, render: @escaping Render, extract: @escaping Extract,
        handwriting: HandwritingIndexer? = nil, learning: LearningEngine? = nil, outline: PageIndexer? = nil
    ) {
        self.handwriting = handwriting
        self.learning = learning
        self.outline = outline
        let outlineInk = handwriting?.studyOnly == true ? nil : handwriting?.rule
        self.outlineVersion = outline.map { OutlineVersion(indexer: $0, parser: learning?.parser, handwriting: outlineInk, studyRule: handwriting?.rule) }
        self.store = store
        self.render = render
        self.extract = extract
        self.settle = settle
        (events, notify) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    deinit {
        timer?.cancel()
        notify.finish()
    }

    /// Foreground only. A background worker never receives a composite-page grant.
    public func prepareUnified(in book: Int64, focus: Int64?, access: LessonAccess,
                               local: @escaping IncrementalModel.Respond) async throws {
        guard let engine = learning, let version = outlineVersion, engine.access === access
        else { throw StudyError.notReady }
        let study = UnifiedStudy(book: book, store: store, engine: engine, version: version)
        try await study.run(focus: focus, access: access, local: local)
    }

    public func resume() {
        active = true
        wake()
    }

    /// Do not claim more work in the background. A claimed job can finish, or expire after termination.
    public func suspend() {
        active = false
        timer?.cancel()
        timer = nil
    }

    public func wake() {
        discovery.insert(.resume)
        signal()
    }

    /// A specific page is requested on open or after a save. Search requests all active pages.
    public func requestHandwriting(pageID: Int64? = nil) {
        guard handwriting != nil || learning != nil else { return }
        discovery.insert(pageID.map(Discovery.page) ?? .all)
        signal()
    }

    public func requestOutline(notebookID: Int64) {
        guard outline != nil else { return }
        discovery.insert(.notebook(notebookID))
        signal()
    }

    private func signal() {
        guard active else { return }
        timer?.cancel()
        timer = nil
        anotherPass = true
        guard worker == nil else { return }
        worker = Task(priority: .utility) { await self.drain() }
    }

    private func drain() async {
        var lastOutlineUpdate: ContinuousClock.Instant?
        defer {
            worker = nil
            document = nil
        }
        while active {
            anotherPass = false
            do {
                let step = try await nextStep()
                // A text PDF can yield hundreds of consecutive page jobs. Keep the final idle event,
                // but avoid reloading every card and chapter for every intermediate page.
                if case .run(let job) = step, case .outline = job.queue {
                    let now = ContinuousClock.now
                    if lastOutlineUpdate.map({ $0.duration(to: now) >= .milliseconds(350) }) ?? true {
                        lastOutlineUpdate = now
                        notify.yield(.changed)
                    }
                } else {
                    notify.yield(.changed)
                }
                switch step {
                case .run(let job):
                    await process(job)
                    continue
                case .wait(let deadline):
                    if active && !anotherPass { schedule(deadline) }
                case .idle:
                    break
                }
            } catch {
                notify.yield(.unavailable(error.localizedDescription))
                // On storage failure, leave the lease intact. The next foreground event or manual retry recovers.
            }
            if !anotherPass { return }
        }
    }

    private func nextStep() async throws -> QueueStep {
        var step = try await store.nextAnalysis(at: .now, settle: settle)
        if case .run = step { return step }
        let scope = discovery
        discovery = []
        var queues: [(AnalysisQueue, Set<Discovery>)] = []
        if let handwriting {
            var targets = scope.contains(.resume) && learning != nil ? scope.union([.enrolled]) : scope
            if handwriting.studyOnly {
                targets = targets.filter {
                    switch $0 {
                    case .page, .enrolled: true
                    default: false
                    }
                }
            } else if scope.contains(.resume), outline != nil {
                targets.insert(.all)
            }
            queues.append((.handwriting(handwriting.rule), targets))
        }
        if let learning {
            // Only enrolled pages can enter this queue. A library search does not enroll old notebooks.
            let rule = "study-1/\(learning.parser)/" + (handwriting?.rule ?? "geometry")
            learningDiscovery.formUnion(scope.contains(.resume) ? [.all] : scope)
            queues.append((.learning(rule), learningDiscovery))
        }
        if let version = outlineVersion {
            outlineDiscovery.formUnion(scope.contains(.resume) ? [.all] : scope)
            queues.append((.outline(version.rule, handwriting: version.handwriting), outlineDiscovery))
        }
        for (queue, targets) in queues where active {
            if case .learning = queue { learningDiscovery = [] }
            if case .outline = queue { outlineDiscovery = [] }
            let delay: TimeInterval
            if case .learning = queue, learning?.lesson != nil, settle > 0 {
                delay = max(2.4, settle)
            } else {
                delay = settle
            }
            let next = try await store.nextAnalysis(
                at: .now, settle: delay, queue: queue, discovery: targets)
            switch (step, next) {
            case (_, .run): return next
            case (.wait(let a), .wait(let b)): step = .wait(until: min(a, b))
            case (_, .idle): break
            default: step = next
            }
        }
        return step
    }

    private func schedule(_ deadline: Date) {
        let delay = max(0.01, deadline.timeIntervalSinceNow)
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            if !Task.isCancelled { await self?.signal() }
        }
    }

    private func process(_ job: AnalysisJob) async {
        do {
            let heartbeat = Task { [store] in
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(5))
                    if try await !store.continueRecognition(job, at: .now) { return }
                }
            }
            defer { heartbeat.cancel() }
            if case .outline = job.queue, let outline {
                let ink = try await store.outlineInk(job)
                var layout: PrintLayout?
                if let index = job.pdfIndex, let learning {
                    layout = try await printedLayout(job, index: index, using: learning)
                }
                guard try await store.continueRecognition(job, at: .now) else { return }
                let digest = await outline.digest(ink: ink, printLayout: layout)
                try await store.finishOutline(job, digest: digest, at: .now)
                return
            }
            if case .learning = job.queue, let learning {
                try await learn(job, using: learning)
                return
            }
            if case .handwriting = job.queue, let handwriting {
                try await index(job, using: handwriting)
                return
            }
            let snapshot = try await render(job.drawing)
            let drafts: [QuestionDraft]
            if snapshot.isEmpty {
                drafts = []
            } else {
                let original = job.drawing == job.original ? snapshot : try await render(job.original)
                drafts = try await extract(snapshot, original)
            }
            try await store.finish(job, drafts: drafts, at: .now)
        } catch {
            do {
                try await store.fail(job, message: error.localizedDescription, at: .now)
            } catch {
                notify.yield(.unavailable(error.localizedDescription))
            }
        }
    }

    private func index(_ job: AnalysisJob, using indexer: HandwritingIndexer) async throws {
        let page = try indexer.prepare(job.drawing)
        var previous = try await store.previousLines(for: job)
        var additions = [RecognizedLine]()
        for line in page.lines(excludingMarks: job.pdfIndex != nil) {
            if previous.removeValue(forKey: line.signature) != nil { continue }
            guard try await store.continueRecognition(job, at: .now) else { return }
            let text = try await page.recognize(line.indices) ?? ""
            additions.append(
                RecognizedLine(line: line, text: text.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        try await store.finishHandwriting(job, removed: Array(previous.values), added: additions, at: .now)
    }

    /// Share the immutable source while draining one book. Release it when idle.
    private func printedLayout(_ job: AnalysisJob, index: Int, using engine: LearningEngine) async throws -> PrintLayout {
        if let cached = try await store.layout(page: job.pageID, parser: engine.parser) { return cached }
        let pdf: Data
        let attachment = try await store.attachment(for: job.pageID)
        if let document, document.book == job.notebookID, document.attachment == attachment {
            pdf = document.bytes
        } else {
            pdf = try await store.pdfOriginal(page: job.pageID)
            document = (job.notebookID, attachment, pdf)
        }
        let layout = try await engine.read(pdf, index)
        try await store.cache(layout, page: job.pageID, parser: engine.parser)
        return layout
    }

    private func adjacentLines(_ page: Int64?, index: Int, using engine: LearningEngine) async -> [Fragment] {
        guard let page, !Task.isCancelled else { return [] }
        do {
            if let hit = try await store.layout(page: page, parser: engine.parser) {
                return MarkGrouping(hit).printedLines
            }
            let bytes = try await store.pdfOriginal(page: page)
            let layout = try await engine.read(bytes, index)
            try await store.cache(layout, page: page, parser: engine.parser)
            return MarkGrouping(layout).printedLines
        } catch { return [] }
    }

    private func learn(_ job: AnalysisJob, using engine: LearningEngine) async throws {
        let page = try handwriting?.prepare(job.drawing) ?? engine.geometry(job.drawing)
        let known = try await store.knownLines(page: job.pageID, rule: handwriting?.rule ?? "")
        var lines: [RecognizedLine] = []
        for line in page.lines(excludingMarks: job.pdfIndex != nil) {
            let text: String
            if let cached = known[line.signature] {
                text = cached
            } else {
                guard try await store.continueRecognition(job, at: .now) else { return }
                text =
                    try await page.recognize(line.indices)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    ?? ""
            }
            lines.append(RecognizedLine(line: line, text: text))
        }

        let inputs: [StudyInput]
        var printed = [Fragment]()
        if let index = job.pdfIndex {
            let marks = page.strokes.filter { $0.mark != nil }
            if marks.isEmpty {
                inputs = []
            } else {
                let layout = try await printedLayout(job, index: index, using: engine)
                let groups = MarkGrouping(layout)
                inputs = groups.inputs(marks: marks, notes: lines)
                if !inputs.isEmpty { printed = groups.printedLines }
            }
        } else {
            inputs = NoteFact.grouped(StudyInput.notes(lines))
            let scoped = await engine.access?.model(
                notebook: job.notebookID, page: job.pageID, revision: job.revision)
            if let model = scoped ?? engine.lesson {
                if let version = outlineVersion, let interpret = model.interpret, model.available(),
                   let window = try? await store.chapterWindow(for: job, version: version) {
                    // A failed or stale observation must never prevent the local lesson.
                    if let reply = try? await interpret(.chapters(window.pages)),
                       let checked = try? ChapterReading.checked(reply, against: window.pages) {
                        _ = try? await store.publish(checked, method: model.method, window: window,
                                                     job: job, version: version)
                    }
                }
                try await learnNotes(inputs, ink: lines, job: job, model: model, store: store)
                return
            }
        }

        // Titles can orient the reader. Only located original text can support a question.
        let guide = job.pdfIndex == nil ? nil : try await store.documentGuide(book: job.notebookID, page: job.pageID)
        var changedGuide = false
        var previousDeclines = Set<Data>()
        if let guide {
            let use = try await store.documentUse(guide, on: job.pageID)
            changedGuide = !use.unchanged
            previousDeclines = use.declined
        }
        let prior = try await store.priorEvidence(page: job.pageID, protectedOnly: changedGuide)
        var neighbours: ([Fragment], [Fragment])?
        var declined = [String: Data]()
        let cached = job.pdfIndex == nil ? try await store.priorPoints(page: job.pageID) : [:]
        var unchanged = [String]()
        if job.pdfIndex != nil {
            let earlier = try await store.previousInk(job.pageID)
            if !earlier.isEmpty && !page.strokes.isEmpty {
                let delta = StudyProgress(page: job.pageID, revision: job.revision, strokes: page.strokes)
                    .delta(from: earlier)
                let previous = try await store.priorEvidence(page: job.pageID)
                unchanged += previous.compactMap { key, evidence in
                    key.hasPrefix("visual/") && delta.retains(evidence.focus) ? key : nil
                }
            }
        }
        // A late import guide must not recreate local drafts for a revision
        // already judged (including an explicit decision to skip the page).
        if job.pdfIndex != nil, try await store.studiedRevisions(job.notebookID)[job.pageID] == job.revision {
            try await store.finishLearning(job, unchanged: unchanged, drafts: [], document: guide, at: .now)
            return
        }
        var facts = [NoteFact]()
        var drafts = [StudyDraft]()
        for input in inputs {
            var old = prior[input.key]
            // Extra citations were selected by the model after the mark was resolved.
            old?.printedSupport = nil
            // A user's narrower word selection is still anchored to the original mark and line.
            if let value = old, value.line.contains(value.focus) { old?.focus = input.evidence.focus }
            if old == input.evidence {
                unchanged.append(input.key)
                continue
            }
            if !previousDeclines.isEmpty {
                let hash = try input.evidenceDigest()
                if previousDeclines.contains(hash) {
                    declined[input.key] = hash
                    continue
                }
            }
            if let point = cached[input.evidence.focus.text]?.first(where: { $0.evidence == input.evidence }) {
                facts.append(point)
                continue
            }
            guard try await store.continueRecognition(job, at: .now) else { return }
            if input.evidence.origin == .handwriting {
                let points = NoteFact.extract(input)
                if !points.isEmpty {
                    facts += points
                    continue
                }
                if NoteFact.ignore(input.evidence.focus.text) { continue }
            }
            var oriented = input.evidence
            if let guide {
                if neighbours == nil {
                    let left = await adjacentLines(guide.before, index: guide.physical - 2, using: engine)
                    let right = await adjacentLines(guide.after, index: guide.physical, using: engine)
                    neighbours = (left, right)
                }
                if let neighbours {
                    oriented = guide.orient(input.evidence, on: printed, before: neighbours.0, after: neighbours.1)
                }
                guard try await store.continueRecognition(job, at: .now) else { return }
            }
            let proposal = oriented.focus.text.isEmpty ? nil : try? await engine.propose(oriented)
            if guide != nil && proposal?.declined == true {
                declined[input.key] = try input.evidenceDigest()
                continue
            }
            drafts.append(input.draft(proposal, available: oriented.printedSupport ?? []))
        }
        try await store.finishLearning(job, unchanged: unchanged, drafts: drafts, facts: facts,
                                       document: guide, declined: declined, at: .now)
    }
}
