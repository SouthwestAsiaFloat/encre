import Foundation

/// A saved drawing's visible strokes, in drawing order. Geometry includes the rendered path and eraser mask.
public struct InkStroke: Sendable {
    let id: UUID
    let region: PageRegion
    let geometry: Data
    public enum Mark: Sendable { case circle, underline, highlight }
    let mark: Mark?

    public init(id: UUID, region: PageRegion, geometry: Data, mark: Mark? = nil) {
        self.mark = mark
        self.id = id
        self.region = region
        self.geometry = geometry
    }
}

public struct HandwritingPage: Sendable {
    let strokes: [InkStroke]
    let recognize: @Sendable ([Int]) async throws -> String?

    /// Indices refer to this snapshot, even if the platform returns multiple fragments with the same ID.
    public init(strokes: [InkStroke], recognize: @escaping @Sendable ([Int]) async throws -> String?) {
        self.strokes = strokes
        self.recognize = recognize
    }
}

struct InkLine: Sendable {
    let indices: [Int]
    let region: PageRegion
    let signature: Data
}

extension HandwritingPage {
    /// Group larger strokes first so a dot or accent can join the body below it without bridging two lines.
    /// All comparisons are in normalized page coordinates. Horizontal gaps also separate distant columns.
    func lines(excludingMarks: Bool = false) -> [InkLine] {
        var bands: [Band] = []
        let ordered = strokes.indices.filter { !excludingMarks || strokes[$0].mark == nil }.sorted {
            strokes[$0].region.height > strokes[$1].region.height
        }
        // A long freehand divider or connector must not become the baseline for
        // several rows of writing. Retain it separately as evidence for the diagram.
        let typical = ordered.count >= 12 ? strokes[ordered[ordered.count / 4]].region.height : 1
        var structural = [InkLine]()
        for i in ordered {
            let box = strokes[i].region
            if box.height > 3 * typical {
                structural.append(line([i]))
                continue
            }
            var best: Int?
            var distance = Double.infinity
            for j in bands.indices {
                let band = bands[j]
                let delta = abs(box.midY - band.anchor.midY)
                let tolerance = box.height < band.anchor.height * 0.5 ? 0.94 : 0.55
                guard delta <= band.anchor.height * tolerance else { continue }
                let gap = max(0, box.x - band.right, band.left - box.right)
                let score = (delta + gap * 0.12) / band.anchor.height
                if score < distance {
                    distance = score
                    best = j
                }
            }
            if let best {
                bands[best].append(i, box)
            } else {
                bands.append(Band(anchor: box, indices: [i], left: box.x, right: box.right))
            }
        }
        var result = structural
        for band in bands {
            let byX = band.indices.sorted { strokes[$0].region.x < strokes[$1].region.x }
            var group = [Int]()
            var right = band.left
            for i in byX {
                let box = strokes[i].region
                if box.x - right > max(0.025, band.anchor.height * 1.8) {
                    result.append(line(group))
                    group.removeAll(keepingCapacity: true)
                }
                group.append(i)
                right = max(right, box.right)
            }
            result.append(line(group))
        }
        return result.sorted { $0.region.y < $1.region.y }
    }

    private func line(_ members: [Int]) -> InkLine {
        let indices = members.sorted()
        var left = 1.0
        var top = 1.0
        var right = 0.0
        var bottom = 0.0
        var signature = Data()
        // A changed membership invalidates both sides of a move, merge or split. Do not persist Swift hashValue.
        for i in indices {
            let stroke = strokes[i]
            let box = stroke.region
            left = min(left, box.x)
            top = min(top, box.y)
            right = max(right, box.right)
            bottom = max(bottom, box.y + box.height)
            withUnsafeBytes(of: stroke.id.uuid) { signature.append(contentsOf: $0) }
            for n in [box.x, box.y, box.width, box.height] {
                withUnsafeBytes(of: n.bitPattern.littleEndian) { signature.append(contentsOf: $0) }
            }
            withUnsafeBytes(of: UInt64(stroke.geometry.count).littleEndian) {
                signature.append(contentsOf: $0)
            }
            signature.append(stroke.geometry)
        }
        // Nonempty groups contain only validated PageRegions. Pad the overlay within the paper.
        left = max(0, left - 0.009)
        top = max(0, top - 0.007)
        let region = PageRegion(
            x: left, y: top, width: min(1, right + 0.009) - left, height: min(1, bottom + 0.007) - top)!
        return InkLine(indices: indices, region: region, signature: signature)
    }

    private struct Band {
        let anchor: PageRegion
        var indices: [Int]
        var left: Double
        var right: Double

        mutating func append(_ index: Int, _ box: PageRegion) {
            indices.append(index)
            left = min(left, box.x)
            right = max(right, box.right)
        }
    }
}

extension PageRegion {
    var right: Double { x + width }
    var midY: Double { y + height / 2 }
}
