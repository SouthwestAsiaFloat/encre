import CryptoKit
import Foundation

/// Remember positive and empty decisions across launches. Multiple facts can share a line,
/// and the same fact may occur twice on one page. Unavailable batches remain retryable.
struct LessonMemory: Codable, Sendable {
    static let unavailable = "本机模型不可用，已使用本地规则。"
    static let unchecked = "部分题目未完成核对，已暂停加入复习。可稍后重试。"
    static let failed = "部分内容未能用模型处理，已用本地规则。可稍后重试。"
    static let outdated = "出题时章节已变化，未采用这批新题。可重试。"

    let revision: Int64
    var analyzed = [Evidence]()
    var deferred = [Evidence]()
    var facts = [NoteFact]()
    var message: String?

    func surviving(in current: [Evidence]) -> [NoteFact] {
        facts.filter { fact in
            let e = fact.evidence
            if current.contains(e) { return true }
            guard let support = e.note else { return false }
            return current.contains { $0.focus == e.focus && $0.note == nil }
                && current.contains { $0.focus == support && $0.note == nil }
        }
    }

    /// Rebind a moved, standalone statement without inferring it again. Margin and
    /// continuation relationships must be established again if either endpoint moves.
    func moved(to evidence: Evidence) -> [NoteFact] {
        guard evidence.note == nil else { return [] }
        let matches = analyzed.filter { $0.note == nil && $0.focus.text == evidence.focus.text }
        guard matches.count == 1, let old = matches.first,
            !facts.contains(where: { $0.evidence.note == old.focus || ($0.evidence.focus == old.focus && $0.evidence.note != nil) })
        else { return [] }
        return facts.filter { $0.evidence == old }.map {
            NoteFact(cue: $0.cue, answer: $0.answer, evidence: evidence, correction: $0.correction,
                     recall: $0.recall, generator: $0.generator, exercise: $0.exercise)
        }
    }
}

extension AgentRuntime {
    /// Computation happens outside SQLite. finishLearning rechecks revision, rule and lease
    /// before publishing all model decisions, source changes and new cards together.
    func learnNotes(
        _ inputs: [StudyInput], ink readings: [RecognizedLine], job: AnalysisJob, model: IncrementalModel, store: CanvasStore
    ) async throws {
        let previous = try await store.lessonMemory(page: job.pageID)
        let available = model.available()
        let collect = model.collectOnly && available
        let protected = try await store.priorEvidence(page: job.pageID, protectedOnly: true)
        let proposals = try await store.priorEvidence(page: job.pageID)
        var memory = LessonMemory(revision: job.revision)
        var unchanged = [String]()
        var drafts = [StudyDraft]()
        var context = [StudyInput]()
        var changed = [StudyInput]()
        var local = [StudyInput]()
        let old = previous?.analyzed ?? []
        let deferred = previous?.deferred ?? []
        // A same-version rerun is an explicit retry. A newly available on-device model
        // can also catch up on this page. Never send an offline backlog to a cloud grant.
        let retry = available && (previous?.revision == job.revision
            || (model.method == .device && previous?.message == LessonMemory.unavailable))
        let legacy = previous == nil ? try await store.priorPoints(page: job.pageID) : [:]
        for input in inputs {
            let e = input.evidence
            if protected[input.key] == e {
                unchanged.append(input.key)
                continue
            }
            if old.contains(e) {
                memory.analyzed.append(e)
            } else if !retry && deferred.contains(e) {
                memory.deferred.append(e)
                memory.message = previous?.message
                if proposals[input.key] == e { unchanged.append(input.key) }
            } else if let point = legacy[e.focus.text]?.first(where: { $0.evidence == e }) {
                memory.analyzed.append(e)
                memory.facts.append(point)
            } else if let rebound = previous?.moved(to: e), !rebound.isEmpty {
                memory.analyzed.append(e)
                memory.facts += rebound
            } else if collect {
                memory.analyzed.append(e)
                continue
            } else if LessonBatch.unsafe(e.focus.text) || e.note.map({ LessonBatch.unsafe($0.text) }) == true {
                continue
            } else if LessonBatch.length(input) > 620 || e.focus.text.isEmpty {
                local.append(input)
                continue
            } else if !available {
                local.append(input)
                memory.deferred.append(e)
                memory.message = LessonMemory.unavailable
                continue
            } else {
                changed.append(input)
                continue
            }
            context.append(input)
        }
        memory.facts += previous?.surviving(in: memory.analyzed + memory.deferred) ?? []

        var chapter: LessonChapter?
        var ink: [Fragment] = []
        if !changed.isEmpty, model.useChapterContext, let version = outlineVersion {
            ink = inputs.flatMap { [$0.evidence.focus, $0.evidence.note].compactMap { $0 } }
            chapter = try? await store.lessonChapter(for: job, version: version, ink: ink)
            if model.interpret != nil { chapter?.semanticMethod = model.method }
        }
        let batches = LessonBatch.make(
            changed: changed, context: context, previous: old + deferred,
            useChapterContext: model.useChapterContext, chapter: chapter)
        // Retain the previously validated facts. An edit to another page or a
        // changed chapter boundary can invalidate a turn without revoking this page's lease.
        var dependency: (snapshot: ChapterSnapshot, fallback: LessonMemory)?
        if let chapter, batches.contains(where: { $0.request.background?.dependsOnChapter == true }) {
            var fallback = memory
            fallback.message = LessonMemory.outdated
            fallback.deferred += changed.map(\.evidence)
            dependency = (chapter.snapshot, fallback)
        }
        func confirmChapter(on runtime: isolated AgentRuntime) async throws -> Bool {
            guard dependency != nil, let prior = chapter, let version = runtime.outlineVersion else { return true }
            guard let fresh = try await store.refreshedChapter(prior, for: job, version: version, ink: ink)
            else { return false }
            chapter = fresh
            dependency?.snapshot = fresh.snapshot
            return true
        }
        for batch in batches {
            guard try await store.continueRecognition(job, at: .now) else { return }
            if try await !confirmChapter(on: self), let fallback = dependency?.fallback {
                memory = fallback
                break
            }
            let fresh = batch.sources.prefix(batch.request.changed.count)
            var points: [LessonPoint]
            do {
                points = try await model.generate(batch.request)
            } catch {
                memory.message = LessonMemory.failed
                memory.deferred += fresh.map(\.evidence)
                local += fresh
                continue
            }
            if let review = model.review {
                guard try await store.continueRecognition(job, at: .now) else { return }
                if try await !confirmChapter(on: self), let fallback = dependency?.fallback {
                    memory = fallback
                    break
                }
                let supported = points.compactMap { batch.candidate($0) }
                do {
                    points = supported.isEmpty ? [] : try await review(batch.request, supported)
                } catch {
                    // Persist the need to retry this input. Never store unverified model text
                    // or turn an unanswered safety check into an automatic rule-based card.
                    memory.message = LessonMemory.unchecked
                    memory.deferred += fresh.map(\.evidence)
                    continue
                }
            }
            guard try await store.continueRecognition(job, at: .now) else { return }
            var facts = batch.validated(points)
            for i in facts.indices { facts[i].generator = model.method }
            memory.analyzed += fresh.map(\.evidence)
            memory.facts += facts
            // An explicit skip or a failed audit must not be undone by the pairing heuristic.
            if model.fillOmissions && model.review == nil {
                for input in fresh {
                    let missing = NoteFact.extract(input).filter { rule in
                        guard rule.suitableForReview else { return false }
                        if rule.explicit { return !facts.contains { $0.topic == rule.topic } }
                        return rule.shortGloss && !facts.contains { $0.evidence.focus == input.evidence.focus }
                    }
                    memory.facts += missing
                }
                memory.facts += batch.omittedGlosses(after: memory.facts)
            }
        }
        // No second per-line model call on failure or on an explicit empty response.
        if model.fillOmissions {
            if local.contains(where: { $0.evidence.focus.text.count <= 2 }) {
                let eligible = local.filter { LessonBatch.length($0) <= 620 }
                for batch in LessonBatch.make(changed: eligible, context: context, previous: old + deferred) {
                    memory.facts += batch.omittedGlosses(after: memory.facts)
                }
            }
            for input in local {
                if memory.facts.contains(where: { $0.evidence.focus == input.evidence.focus
                    || $0.evidence.note == input.evidence.focus }) { continue }
                let points = NoteFact.extract(input).filter { $0.safeFallback && $0.suitableForReview }
                memory.facts += points
                if points.isEmpty && !NoteFact.ignore(input.evidence.focus.text)
                    && !LessonQuality.excluded(input.evidence.focus.text) {
                    drafts.append(input.draft(nil))
                }
            }
        }
        if memory.message != LessonMemory.outdated, try await !confirmChapter(on: self), let fallback = dependency?.fallback {
            memory = fallback
            drafts = []
        }
        memory.facts = NoteFact.resolvingOverlappingPractice(memory.facts)
        let segments = inputs.map { input -> Evidence in
            var evidence = input.evidence
            let count = readings.lazy.filter { $0.line.region == input.evidence.focus.region ||
                $0.line.region == input.evidence.note?.region }.reduce(0) { $0 + $1.line.indices.count }
            evidence.trace = Evidence.Trace(hash: Data(SHA256.hash(data: Data(input.key.utf8))), count: count)
            return evidence
        }
        try await store.finishLearning(
            job, unchanged: unchanged, drafts: drafts, facts: memory.facts, segments: segments, lesson: memory,
            chapter: dependency, at: .now)
    }
}
