import Foundation

extension CanvasStore {
    // folio is the one-based position. Persistent sources and jobs continue to use pages.id.
    func migrateWriting(in db: Connection) throws {
        let fields = try db.query("PRAGMA table_info(pages)") { SQLRow($0).text(1) }
        if !fields.contains("folio") {
            try db.run("ALTER TABLE pages ADD COLUMN folio INTEGER NOT NULL DEFAULT 0")
            try db.run("ALTER TABLE pages ADD COLUMN tint INTEGER NOT NULL DEFAULT 16777215")
            try db.run("ALTER TABLE pages ADD COLUMN spacing TEXT NOT NULL DEFAULT 'standard'")
            try db.run("ALTER TABLE pages ADD COLUMN bookmark INTEGER NOT NULL DEFAULT 0")
            try db.run(
                """
                WITH ranked AS (SELECT id,row_number() OVER (PARTITION BY notebook ORDER BY id) AS n FROM pages)
                UPDATE pages SET folio=(SELECT n FROM ranked WHERE ranked.id=pages.id)
                """)
            try db.run("CREATE INDEX page_order ON pages(notebook,folio)")
            try db.run(
                """
                CREATE TABLE paper_defaults(notebook INTEGER PRIMARY KEY REFERENCES notebooks(id),
                    paper TEXT NOT NULL,tint INTEGER NOT NULL,spacing TEXT NOT NULL)
                """)
            try db.run(
                """
                INSERT INTO paper_defaults SELECT notebook,paper,tint,spacing FROM pages WHERE folio=1
                """)
            try db.run(
                """
                CREATE TRIGGER number_new_pages AFTER INSERT ON pages WHEN NEW.folio=0
                BEGIN
                    UPDATE pages SET folio=(SELECT MAX(folio)+1 FROM pages WHERE notebook=NEW.notebook)
                    WHERE id=NEW.id;
                    INSERT OR IGNORE INTO paper_defaults VALUES(NEW.notebook,NEW.paper,NEW.tint,NEW.spacing);
                END
                """)
        }
        try db.run(
            """
            CREATE TABLE IF NOT EXISTS attachments(id INTEGER PRIMARY KEY, original BLOB NOT NULL
                CHECK(length(original)>0), photo INTEGER NOT NULL)
            """)
        let pdf = try db.query("PRAGMA table_info(pdf_pages)") { SQLRow($0).text(1) }
        if !pdf.contains("attachment") {
            try db.run("ALTER TABLE pdf_pages ADD COLUMN attachment INTEGER REFERENCES attachments(id)")
        }
        // Full-outline permission belongs to the notebook, including mixed notebooks.
        try db.run(
            "CREATE TABLE mixed_outline(notebook INTEGER PRIMARY KEY REFERENCES notebooks(id) ON DELETE CASCADE)")
        try db.run("INSERT INTO mixed_outline SELECT notebook FROM outline_books")
        try db.run("DROP VIEW active_outline")
        try db.run("DROP TABLE outline_books")
        try db.run("ALTER TABLE mixed_outline RENAME TO outline_books")
        try createOutlineView(in: db)
        try db.run("DROP VIEW study_pages")
        try db.run("DROP VIEW active_samples")
        try db.run(
            """
            CREATE VIEW study_pages AS
            SELECT p.id AS page,p.revision,p.notebook,n.title,n.opened,p.folio AS page_number
            FROM pages p JOIN notebooks n ON p.notebook=n.id WHERE n.archived=0
            """)
        try db.run(
            """
            CREATE VIEW active_samples AS
            SELECT p.id AS page,p.revision,p.notebook,n.title,n.opened,p.folio AS page_number
            FROM sample_pages s JOIN pages p ON s.page=p.id JOIN notebooks n ON p.notebook=n.id
            WHERE n.archived=0
            """)
        try db.run("PRAGMA user_version=14")
    }

    public func defaultStyle(in notebook: Int64) throws -> PaperStyle {
        guard
            let style = try database().query(
                "SELECT paper,tint,spacing FROM paper_defaults WHERE notebook=?", [.integer(notebook)],
                map: { stmt -> PaperStyle in
                    let row = SQLRow(stmt)
                    return PaperStyle(
                        Paper(rawValue: row.text(0)) ?? .plain,
                        rgb: UInt32(truncatingIfNeeded: row.integer(1)),
                        spacing: PaperStyle.Spacing(rawValue: row.text(2)) ?? .standard)
                }
            ).first
        else { throw StorageError("找不到笔记本") }
        return style
    }

    public func setStyle(_ style: PaperStyle, for page: Int64, makeDefault: Bool) throws {
        try database().transaction { db in
            let values: [SQLValue] = [
                .text(style.paper.rawValue), .integer(Int64(style.rgb)),
                .text(style.spacing.rawValue), .integer(page),
            ]
            try db.run(
                """
                UPDATE pages SET paper=?,tint=?,spacing=? WHERE id=?
                AND NOT EXISTS(SELECT 1 FROM pdf_pages WHERE page=pages.id)
                """, values, requireChange: true)
            if makeDefault {
                try db.run(
                    """
                    UPDATE paper_defaults SET paper=?,tint=?,spacing=? WHERE notebook=(SELECT notebook FROM pages WHERE id=?)
                    """, values, requireChange: true)
            }
            try touch(page, in: db)
        }
    }

    public func setBookmark(_ value: Bool, page: Int64) throws {
        try database().run(
            "UPDATE pages SET bookmark=? WHERE id=?",
            [.integer(value ? 1 : 0), .integer(page)], requireChange: true)
    }

    public func insertPaper(_ style: PaperStyle, in notebook: Int64, at offset: Int) throws -> Int64 {
        try insert(in: notebook, at: offset, style: style, original: nil, range: 0..<1, photo: false)
    }

    public func insertPDF(
        _ data: Data, pages: Range<Int>, in notebook: Int64, at offset: Int,
        photo: Bool = false
    ) throws -> Int64 {
        guard !data.isEmpty, !pages.isEmpty, pages.lowerBound >= 0 else { throw StorageError("无效的教材范围") }
        return try insert(
            in: notebook, at: offset, style: PaperStyle(.plain), original: data, range: pages, photo: photo)
    }

    private func insert(
        in notebook: Int64, at offset: Int, style: PaperStyle, original: Data?,
        range: Range<Int>, photo: Bool
    ) throws -> Int64 {
        try database().transaction { db in
            let book = SQLValue.integer(notebook)
            let count = try db.query("SELECT count(*) FROM pages WHERE notebook=?", [book]) {
                SQLRow($0).integer(0)
            }
            guard let total = count.first, total > 0, offset >= 0, offset <= total else {
                throw StorageError("无效的插页位置")
            }
            if let original {
                try db.run(
                    "INSERT INTO attachments(original,photo) VALUES(?,?)",
                    [.blob(original), .integer(photo ? 1 : 0)])
            }
            let attachment = db.insertedID
            try db.run(
                "UPDATE pages SET folio=folio+? WHERE notebook=? AND folio>?",
                [.integer(Int64(range.count)), book, .integer(Int64(offset))])
            var first: Int64 = 0
            for (i, index) in range.enumerated() {
                try db.run(
                    "INSERT INTO pages(notebook,paper,tint,spacing,folio) VALUES(?,?,?,?,?)",
                    [
                        book, .text(style.paper.rawValue), .integer(Int64(style.rgb)),
                        .text(style.spacing.rawValue), .integer(Int64(offset + i + 1)),
                    ])
                let page = db.insertedID
                if i == 0 { first = page }
                if original != nil {
                    try db.run(
                        "INSERT INTO pdf_pages(page,position,attachment) VALUES(?,?,?)",
                        [.integer(page), .integer(Int64(index)), .integer(attachment)])
                }
            }
            try changedOrder(book, in: db)
            try db.run("UPDATE notebooks SET last_page=? WHERE id=?", [.integer(first), book])
            return first
        }
    }

    public func movePage(_ page: Int64, in notebook: Int64, to offset: Int) throws {
        try database().transaction { db in
            let book = SQLValue.integer(notebook)
            let rows = try db.query("SELECT id FROM pages WHERE notebook=? ORDER BY folio", [book]) {
                SQLRow($0).integer(0)
            }
            guard rows.indices.contains(offset), let old = rows.firstIndex(of: page) else {
                throw StorageError("无效的页面位置")
            }
            guard old != offset else { return }
            try db.run(
                """
                UPDATE pages SET folio=CASE WHEN id=? THEN ? ELSE folio+? END
                WHERE notebook=? AND folio BETWEEN ? AND ?
                """,
                [
                    .integer(page), .integer(Int64(offset + 1)), .integer(old < offset ? -1 : 1), book,
                    .integer(Int64(min(old, offset) + 1)), .integer(Int64(max(old, offset) + 1)),
                ])
            try changedOrder(book, in: db)
        }
    }

    private func changedOrder(_ book: SQLValue, in db: Connection) throws {
        try reconsiderMarkedPages(in: book, db: db)
        // In-flight chapter observations must not outlive a change in their neighbours.
        try db.run("DELETE FROM chapter_readings WHERE page IN (SELECT id FROM pages WHERE notebook=?)", [book])
        try db.run("DELETE FROM study_runs WHERE notebook=?", [book])
        try db.run("UPDATE notebooks SET modified=? WHERE id=?", [.date(.now), book], requireChange: true)
    }

    func attachment(for page: Int64) throws -> Int64? {
        try database().query("SELECT attachment FROM pdf_pages WHERE page=?", [.integer(page)]) {
            SQLRow($0).isNull(0) ? nil : SQLRow($0).integer(0)
        }.first ?? nil
    }
}
