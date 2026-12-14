import Foundation

public enum Paper: String, CaseIterable, Sendable {
    case plain, dots, ruled, grid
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
    public let paper: Paper
    public let isSample: Bool
    public let pdfIndex: Int?
}

public struct StoredDrawing: Sendable {
    public let revision: Int64
    public let data: Data?
}
