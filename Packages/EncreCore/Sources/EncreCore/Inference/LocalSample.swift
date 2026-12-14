import Foundation

struct QuestionDraft: Equatable, Sendable {
    let key: String
    let region: PageRegion
    let excerpt: String
    let question: String
    let answer: String
}

/// A fixed lesson. Only its registered sample page is eligible for this local comparison.
enum LocalSample {
    static let version: Int64 = 1

    static let items = [
        QuestionDraft(
            key: "summer",
            region: PageRegion(x: 0.07, y: 0.16, width: 0.86, height: 0.14)!,
            excerpt: "été = 夏天", question: "法语里的 « été » 是哪个季节？", answer: "夏天"),
        QuestionDraft(
            key: "winter",
            region: PageRegion(x: 0.07, y: 0.34, width: 0.86, height: 0.14)!,
            excerpt: "hiver = 冬天", question: "“冬天”用法语怎么写？", answer: "hiver"),
    ]

    static func extract(current: InkSnapshot, original: InkSnapshot) throws -> [QuestionDraft] {
        guard current.width == original.width, current.height == original.height else {
            throw StorageError("示例与当前页面尺寸不一致")
        }
        return items.filter { current.matches(original, in: $0.region) }
    }
}
