import Foundation

extension PageRegion {
    var midX: Double { x + width / 2 }
    var bottom: Double { y + height }

    func together(_ other: PageRegion) -> PageRegion {
        let left = min(x, other.x)
        let top = min(y, other.y)
        return PageRegion(
            x: left, y: top, width: min(1, max(right, other.right)) - left,
            height: min(1, max(bottom, other.bottom)) - top) ?? self
    }

    func overlapX(_ other: PageRegion) -> Double { min(right, other.right) - max(x, other.x) }
    func overlapY(_ other: PageRegion) -> Double { min(bottom, other.bottom) - max(y, other.y) }
}

/// A visual row may contain several unrelated columns. Split it at gutters before choosing a target.
struct MarkGrouping {
    private struct Run {
        var words: [Fragment]
        var region: PageRegion
        var text: String { words.map(\.text).joined(separator: " ") }
    }

    private struct Selection {
        let row: Int
        var indices: Set<Int>
        var region: PageRegion
        var note: RecognizedLine?
    }

    private let runs: [Run]
    private let origin: Evidence.Origin

    var printedLines: [Fragment] {
        // A short word (e.g. “du”) may have a shorter PDF glyph box than its neighbours.
        // Rejoin narrow gaps only for reading. Mark selection keeps its original run identities.
        var lines = [Fragment]()
        for run in runs {
            if let previous = lines.last {
                let a = previous.region, b = run.region
                let gap = b.x - a.right
                if gap >= 0, gap < min(0.035, max(a.height, b.height) * 2),
                    abs(a.midY - b.midY) < min(a.height, b.height) * 0.45
                {
                    lines[lines.count - 1] = Fragment(previous.text + " " + run.text, at: a.together(b))
                    continue
                }
            }
            lines.append(Fragment(run.text, at: run.region))
        }
        return lines
    }

    init(_ layout: PrintLayout) {
        origin = layout.scanned ? .ocr : .pdf
        var rows: [[Fragment]] = []
        for word in layout.words.sorted(by: { $0.region.midY < $1.region.midY }) where !word.text.isEmpty {
            if let first = rows.last?.first?.region,
                abs(first.midY - word.region.midY) < max(first.height, word.region.height) * 0.48
            {
                rows[rows.count - 1].append(word)
            } else {
                rows.append([word])
            }
        }
        var result: [Run] = []
        for row in rows {
            let start = result.count
            var run: Run?
            for word in row.sorted(by: { $0.region.x < $1.region.x }) {
                if let current = run {
                    let gap = word.region.x - current.region.right
                    let gutter = min(0.048, max(0.021, word.region.height * 2))
                    if gap < gutter {
                        run?.words.append(word)
                        run?.region = current.region.together(word.region)
                        continue
                    }
                    result.append(current)
                }
                run = Run(words: [word], region: word.region)
            }
            if let run { result.append(run) }
            // Two aligned term/definition pairs: join only across the two smaller gaps.
            // The wide central gutter must remain intact, even if the left definition is short.
            if result.count - start == 4 {
                let parts = Array(result.suffix(4))
                let gaps = (1...3).map { parts[$0].region.x - parts[$0 - 1].region.right }
                let side = max(gaps[0], gaps[2])
                if side < 0.1, gaps[1] > max(0.09, side * 1.4),
                    parts[0].region.width < 0.16, parts[2].region.width < 0.16
                {
                    result.removeLast(4)
                    for i in [0, 2] {
                        result.append(
                            Run(
                                words: parts[i].words + parts[i + 1].words,
                                region: parts[i].region.together(parts[i + 1].region)))
                    }
                }
            }
        }
        runs = result
    }

    private func select(_ stroke: InkStroke) -> Selection? {
        guard let mark = stroke.mark else { return nil }
        let box = stroke.region
        var best: Selection?
        var distance = Double.infinity
        for (i, run) in runs.enumerated() {
            let line = run.region
            guard line.overlapX(box) > 0 else { continue }
            let dy: Double
            if mark == .underline {
                let offset = box.midY - line.bottom
                guard offset >= -0.45 * line.height, offset < max(0.011, line.height * 0.92) else { continue }
                dy = abs(offset - line.height * 0.16)
            } else {
                guard line.overlapY(box) > 0 else { continue }
                dy = abs(line.midY - box.midY)
            }
            let indices = run.words.indices.filter { j in
                let word = run.words[j].region
                return word.overlapX(box) >= min(word.width, box.width) * 0.47
            }
            guard let first = indices.first, let last = indices.last else { continue }
            let region = run.words[first].region.together(run.words[last].region)
            let score = dy + 0.25 * max(0, abs(box.midX - region.midX) - region.width / 2)
            if score < distance {
                distance = score
                best = Selection(row: i, indices: Set(indices), region: region)
            }
        }
        return best
    }

    func inputs(marks: [InkStroke], notes: [RecognizedLine]) -> [StudyInput] {
        var selections: [Selection] = []
        for mark in marks {
            guard var hit = select(mark) else { continue }
            for i in selections.indices.reversed()
            where hit.row == selections[i].row
                && !selections[i].indices.isDisjoint(with: hit.indices)
            {
                let other = selections.remove(at: i)
                hit.indices.formUnion(other.indices)
                hit.region = hit.region.together(other.region)
            }
            selections.append(hit)
        }
        // Pair each note at most once. Reject ties and notes separated by another text column.
        for note in notes {
            let ink = note.line.region
            let choices: [(Int, Double)] = selections.indices.compactMap { i in
                let focus = selections[i].region
                let dx = max(0, -focus.overlapX(ink))
                let dy = max(0, -focus.overlapY(ink))
                guard dx < 0.105, dy < 0.045, abs(focus.midY - ink.midY) < 0.075 else { return nil }
                let row = runs[selections[i].row].region
                if runs.contains(where: { other in
                    other.region.overlapY(row) > 0 && other.region.overlapX(row) <= 0
                        && other.region.overlapX(ink) > 0 && other.region.overlapX(row.together(ink)) > 0
                }) {
                    return nil
                }
                return (i, hypot(dx, dy * 1.7) + abs(focus.midY - ink.midY) * 0.3)
            }.sorted { $0.1 < $1.1 }
            guard let first = choices.first, choices.count == 1 || choices[1].1 - first.1 > 0.006 else {
                continue
            }
            let existing = selections[first.0].note
            if existing == nil || (existing?.text.isEmpty == true && !note.text.isEmpty) {
                selections[first.0].note = note
            }
        }
        return selections.map { hit in
            let run = runs[hit.row]
            let ids = hit.indices.sorted()
            let focus = ids.map { run.words[$0].text }.joined(separator: " ")
            let note = hit.note.map { Fragment($0.text, at: $0.line.region) }
            let signature = hit.note?.line.signature.base64EncodedString() ?? ""
            let key = "print/\(hit.row)/\(ids)/\(signature)/\(focus)/\(note?.text ?? "")"
            let evidence = Evidence(
                origin: origin, focus: Fragment(focus, at: hit.region), line: run.words,
                context: context(for: hit.row), note: note)
            // Remember the exact occurrence. Searching the excerpt by spelling alone
            // can blank a second occurrence or a substring of another word.
            var input = StudyInput(key: key, evidence: evidence)
            if let first = ids.first, let last = ids.last, last - first + 1 == ids.count {
                input.markedOffset = run.words.prefix(first).reduce(0) { $0 + $1.text.utf16.count + 1 }
            }
            return input
        }
    }

    private func context(for index: Int) -> String {
        let row = runs[index].region
        let above = runs[..<index].reversed().filter {
            abs($0.region.x - row.x) < 0.04 && $0.region.overlapX(row) > 0 && $0.region.bottom <= row.y
                && row.y - $0.region.bottom < 0.12
        }
        let title = above.first { $0.region.height > row.height * 1.3 }
        let prior = above.first.flatMap { row.y - $0.region.bottom < row.height * 0.95 ? $0 : nil }
        return [title?.text, prior?.text == title?.text ? nil : prior?.text].compactMap { $0 }
            .map { String($0.prefix(160)) }.joined(separator: "\n")
    }
}
