import EncreCore
import Foundation
import Security

struct ModelConnection: Codable, Sendable, Equatable {
    let id: UUID
    let service: CloudLesson
    let suffix: String
}

/// One atomic credential item. Observable UI state contains only ModelConnection.
actor ModelKeychain {
    enum Failure: LocalizedError {
        case inaccessible, changed
        var errorDescription: String? {
            switch self {
            case .inaccessible: "无法访问本机钥匙串，请解锁设备后重试。"
            case .changed: "模型连接已更改，请重新确认。"
            }
        }
    }

    private struct Item: Codable {
        let connection: ModelConnection
        let key: String
    }

    private let account: String

    init(account: String) { self.account = account }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.encre.notebook.model",
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }

    private func read() throws -> Item? {
        var find = query
        find[kSecReturnData as String] = true
        find[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(find as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
            let item = try? JSONDecoder().decode(Item.self, from: data),
            CloudLesson.selectable.contains(item.connection.service)
        else { throw Failure.inaccessible }
        return item
    }

    func connection() throws -> ModelConnection? { try read()?.connection }

    func key(for connection: ModelConnection) throws -> String {
        guard let item = try read(), item.connection == connection else { throw Failure.changed }
        return item.key
    }

    func replace(service: CloudLesson, key: String) throws -> ModelConnection {
        try Task.checkCancellation()
        let connection = ModelConnection(id: UUID(), service: service, suffix: String(key.suffix(4)))
        let values: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(Item(connection: connection, key: key)),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure.inaccessible }
        return connection
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.inaccessible }
    }
}
