import Foundation

/// Coordinates are fractions of the unzoomed page, with the origin at its top left.
public struct PageRegion: Sendable, Equatable, Codable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init?(x: Double, y: Double, width: Double, height: Double) {
        guard x >= 0, y >= 0, width > 0, height > 0, x + width <= 1, y + height <= 1 else { return nil }
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// An unpadded, row-major alpha mask of ink only. No background, toolbar, or paper grid.
public struct InkSnapshot: Sendable {
    public let width: Int
    public let height: Int
    public let alpha: Data

    public init?(width: Int, height: Int, alpha: Data) {
        guard width > 0, height > 0, width <= Int.max / height, alpha.count == width * height else { return nil }
        self.width = width
        self.height = height
        self.alpha = alpha
    }

    public var isEmpty: Bool { !alpha.contains(where: { $0 != 0 }) }

    func matches(_ original: InkSnapshot, in region: PageRegion) -> Bool {
        guard width == original.width, height == original.height else { return false }
        let x = Int(region.x * Double(width))
        let y = Int(region.y * Double(height))
        let endX = min(width, Int(ceil((region.x + region.width) * Double(width))))
        let endY = min(height, Int(ceil((region.y + region.height) * Double(height))))
        var containsInk = false
        return alpha.withUnsafeBytes { (current: UnsafeRawBufferPointer) in
            original.alpha.withUnsafeBytes { (reference: UnsafeRawBufferPointer) in
                for row in y..<endY {
                    let base = row * width
                    for column in x..<endX {
                        let i = base + column
                        let ink = current[i] >= 128
                        if ink != (reference[i] >= 128) { return false }
                        containsInk = containsInk || ink
                    }
                }
                return containsInk
            }
        }
    }
}
