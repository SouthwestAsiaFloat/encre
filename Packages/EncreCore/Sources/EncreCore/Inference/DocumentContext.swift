import Foundation
import CryptoKit

extension DocumentGuide {
    /// Preserve column positions. Only the reader decides whether neighbouring cells
    /// are related or merely adjacent columns in a different passage.
    private func rows(_ fragments: [Fragment], page: Int) -> [Evidence.PrintedRow] {
        var lines = [[Fragment]]()
        for fragment in fragments {
            let box = fragment.region
            if let first = lines.last?.first?.region,
               abs(box.midY - first.midY) < max(first.height, box.height) * 0.48 {
                lines[lines.count - 1].append(fragment)
            } else {
                lines.append([fragment])
            }
        }
        return lines.map { Evidence.PrintedRow(page: page, cells: $0) }
    }

    /// The model receives short-lived row numbers. Its chosen references are
    /// resolved back to these exact positions. It cannot supply its own text or page.
    func orient(_ source: Evidence, on current: [Fragment] = [], before: [Fragment], after: [Fragment]) -> Evidence {
        struct Cell: Encodable {
            let x: Int
            let text: String
        }
        struct Row: Encodable {
            let ref, page, y: Int
            let cells: [Cell]
        }
        struct Orientation: Encodable {
            let page: Int
            let focusBox: [Int]
            let chapter, section, nearby: String?
            let rows: [Row]
        }
        let here = rows(current, page: physical)
        let box = source.focus.region
        var local = [Evidence.PrintedRow]()
        if let hit = here.firstIndex(where: { row in
            row.cells.contains { $0.region.overlapX(box) > 0 && $0.region.overlapY(box) > 0 }
        }) {
            // Nearest first for the size budget. Do not recite a lone excerpt.
            let start = max(0, hit - 3), end = min(here.count, hit + 3)
            local = (start..<end).sorted {
                (abs($0 - hit), $0) < (abs($1 - hit), $1)
            }.compactMap { i in
                if i == hit && here[i].cells.count == 1 && here[i].cells.first?.text == source.excerpt { return nil }
                return here[i]
            }
        }
        // Work outwards from the page break. The footer of a table and its
        // heading may be several short rows apart. Share one byte-independent
        // character budget across all three pages, preserving complete rows.
        let left = self.before == nil ? [] : Array(rows(before, page: physical - 1).reversed())
        let right = self.after == nil ? [] : rows(after, page: physical + 1)
        var support = [Evidence.PrintedRow]()
        var remaining = 1_120
        // Unconfirmed evidence may only use the space left over from the marked
        // page. Never evict any row from the original same-page request.
        let consult = possiblePrevious != nil || possibleNext != nil
        let batches = consult ? [[local], [left, right]] : [[local, left, right]]
        for batch in batches {
            for depth in 0..<(batch.map(\.count).max() ?? 0) {
                if remaining < 12 { break }
                for group in batch where group.indices.contains(depth) {
                    let row = group[depth]
                    let cost = row.cells.reduce(0) { $0 + $1.text.count + 12 }
                    // Never cut a quote, row or numerical expression to fit.
                    guard cost <= min(remaining, 320) else { continue }
                    support.append(row)
                    remaining -= cost
                }
            }
        }
        support.sort { a, b in
            (a.page, a.cells[0].region.midY) < (b.page, b.cells[0].region.midY)
        }
        // A raw bookmark can help find source headings during import. Keep it out of
        // the question prompt until its location and scope have been verified.
        guard !support.isEmpty || title != nil || section != nil else { return source }
        let excerpts = support.enumerated().map { i, row in
            Row(ref: i + 1, page: row.page, y: row.cells[0].region.grid[1],
                cells: row.cells.map { Cell(x: $0.region.grid[0], text: $0.text) })
        }
        let context = Orientation(page: physical, focusBox: box.grid, chapter: title, section: section,
                                  nearby: source.context.isEmpty ? nil : source.context,
                                  rows: excerpts)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(context) else { return source }
        var result = Evidence(origin: source.origin, focus: source.focus, line: source.line,
                              context: String(decoding: data, as: UTF8.self), note: source.note)
        result.printedSupport = support.isEmpty ? nil : support
        return result
    }
}

extension StudyInput {
    /// Remember an explicit decision to skip this particular piece of evidence.
    /// A changed guide, a different mark, or a corrected note must get another hearing.
    func evidenceDigest() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Data(SHA256.hash(data: try encoder.encode(evidence)))
    }
}
