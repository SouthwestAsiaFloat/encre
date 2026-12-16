import Foundation

/// A decision belongs to one notebook and one verified credential. Only its random ID goes into SQLite.
public enum LessonPermission: String, Sendable {
    case local, text, crops, fullPage, annotatedPages
}

extension CanvasStore {
    public func permission(in book: Int64, connection: UUID) throws -> LessonPermission? {
        let scope = try database().query(
            "SELECT scope FROM lesson_permissions WHERE notebook=? AND connection=?",
            [.integer(book), .text(connection.uuidString)]
        ) { SQLRow($0).text(0) }.first
        return scope.flatMap(LessonPermission.init(rawValue:))
    }

    public func setPermission(_ scope: LessonPermission, in book: Int64, connection: UUID) throws {
        try database().run(
            """
            INSERT INTO lesson_permissions(notebook,connection,scope)
            SELECT id,?,? FROM notebooks WHERE id=? AND archived=0
            ON CONFLICT(notebook) DO UPDATE SET connection=excluded.connection,scope=excluded.scope
            """, [.text(connection.uuidString), .text(scope.rawValue), .integer(book)], requireChange: true)
    }
}
