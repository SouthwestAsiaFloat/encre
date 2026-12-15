import Foundation

public enum Paper: String, CaseIterable, Codable, Sendable {
    case plain, dots, ruled, grid, cornell, handwriting
}

public struct PaperStyle: Equatable, Codable, Sendable {
    public enum Spacing: String, Codable, CaseIterable, Sendable {
        case tight, standard, wide
    }

    public var paper: Paper
    public var rgb: UInt32
    public var spacing: Spacing

    public init(_ paper: Paper, rgb: UInt32 = 0xffffff, spacing: Spacing = .standard) {
        self.paper = paper
        self.rgb = rgb & 0xffffff
        self.spacing = spacing
    }
}

public struct Notebook: Identifiable, Equatable, Sendable {
    public let id: Int64
    public let title: String
    public let pageCount: Int
    public let lastPageID: Int64?
    public let modified: Date
    public let archived: Bool
}

public struct Page: Identifiable, Equatable, Sendable {
    public let id: Int64
    public let style: PaperStyle
    public var paper: Paper { style.paper }
    public let bookmarked: Bool
    public let attachmentID: Int64?
    public let isPhoto: Bool
    public let isSample: Bool
    public let pdfIndex: Int?
}

public struct StoredDrawing: Sendable {
    public let revision: Int64
    public let data: Data?
}
