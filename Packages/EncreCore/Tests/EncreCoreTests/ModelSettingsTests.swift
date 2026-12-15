import Foundation
import Testing

@testable import EncreCore

@Test func modelCheckNeverSendsNotesOrAuthenticatesAnotherHost() throws {
    let token = "encre-test-credential"
    for (service, url, response) in [
        (
            CloudLesson.qwen, "https://dashscope.aliyuncs.com/api/v1/models",
            #"{"output":{"models":[{"id":"example"}]}}"#
        ),
        (.deepseek, "https://api.deepseek.com/models", #"{"data":[{"id":"example"}]}"#),
        (
            .hydrogen, "https://generativelanguage.googleapis.com/v1beta/models",
            #"{"models":[{"name":"example"}]}"#
        ),
    ] {
        let request = try service.catalogRequest(key: token)
        #expect(request.url?.absoluteString == url)
        #expect(request.httpMethod == "GET" && request.httpBody == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == (service.google ? nil : "Bearer " + token))
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == (service.google ? token : nil))
        try service.checkCatalog(Data(response.utf8), status: 200)
        #expect(throws: CloudLesson.ConnectionError.self) {
            try service.checkCatalog(Data(response.utf8), status: 403)
        }
        #expect(throws: CloudLesson.ConnectionError.self) {
            try service.checkCatalog(Data("{}".utf8), status: 200)
        }
        #expect(throws: CloudLesson.ConnectionError.self) { try service.catalogRequest(key: "bad key") }
    }
}

@Test func permissionBelongsOnlyToOneNotebookAndCredential() async throws {
    try await withStudyStore { store, url in
        let first = try #require(try await store.notebooks().first?.id)
        let other = try await store.createNotebook(title: "Other", paper: .plain)
        let service = UUID()
        #expect(try await store.permission(in: first, connection: service) == nil)
        try await store.setPermission(.crops, in: first, connection: service)
        let reopened = CanvasStore(databaseURL: url)
        #expect(try await reopened.permission(in: first, connection: service) == .crops)
        #expect(try await reopened.permission(in: other, connection: service) == nil)
        #expect(try await reopened.permission(in: first, connection: UUID()) == nil)
        try await reopened.setPermission(.local, in: first, connection: service)
        #expect(try await store.permission(in: first, connection: service) == .local)
        try await store.setArchived(true, notebook: other)
        await #expect(throws: StorageError.self) {
            try await store.setPermission(.text, in: other, connection: service)
        }
    }
}

@Test func upgradeFromWritingBetaKeepsInkWithoutOptingIn() async throws {
    try await withStudyStore { store, url in
        let first = try #require(try await store.notebooks().first)
        let page = try #require(first.lastPageID)
        try await store.save(Data([8, 1]), for: page, expecting: 0)
        let db = try Connection(url: url)
        try db.run("DROP TABLE lesson_permissions")
        try db.run("PRAGMA user_version=14")
        let reopened = CanvasStore(databaseURL: url)
        #expect(try await reopened.permission(in: first.id, connection: UUID()) == nil)
        #expect(try await reopened.drawing(for: page).data == Data([8, 1]))
        #expect(try db.query("PRAGMA foreign_key_check") { _ in true }.isEmpty)
    }
}
