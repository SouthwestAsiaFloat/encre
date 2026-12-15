import Foundation

/// The application and the evaluation client share the exact outbound contract. A request
/// contains a bounded teaching turn, with at most one authorized raster. No store objects or schedules.
public enum CloudLesson: String, Codable, Sendable, CaseIterable {
    case qwen = "qwen3.7-flash"
    case deepseek = "deepseek-flash"
    case gemini = "gemini-3.1-flash-lite"
    case hydrogen = "gemini-4-hydrogen"

    // Keep the old raw value for stored provenance. A new grant always names a specific model.
    public static let selectable: [Self] = [.qwen, .deepseek, .hydrogen]

    var google: Bool { self == .gemini || self == .hydrogen }

    public var name: String {
        switch self {
        case .qwen: "通义千问"
        case .deepseek: "DeepSeek"
        case .gemini: "Gemini"
        case .hydrogen: "Gemini 4 Hydrogen"
        }
    }

    public var recipient: String {
        switch self {
        case .qwen: "阿里云百炼（北京）"
        case .deepseek: "DeepSeek 官方 API"
        case .gemini, .hydrogen: "Google Gemini Developer API"
        }
    }

    var method: GenerationMethod {
        switch self {
        case .qwen: .qwen
        case .deepseek: .deepSeek
        case .gemini: .gemini
        case .hydrogen: .hydrogen
        }
    }

    var endpoint: URL {
        switch self {
        case .qwen: URL(string: "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions")!
        case .deepseek: URL(string: "https://api.deepseek.com/chat/completions")!
        case .gemini, .hydrogen: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(rawValue):generateContent")!
        }
    }

    enum Failure: Error { case invalid, refused, http(Int), badRequest(String), incomplete }

    func outputLimit(for turn: TeachingTurn) -> Int {
        self == .hydrogen ? max(3072, turn.outputLimit + 1536) : turn.outputLimit
    }

    func payload(_ turn: TeachingTurn) throws -> Data {
        guard (1...8192).contains(turn.outputLimit) else { throw Failure.invalid }
        let prompt = turn.prompt
        let instructions = turn.instructions
        var body: [String: Any]
        var parts: [[String: Any]] = [["text": prompt]]
        var content: Any = prompt
        if let view = turn.view {
            guard turn.purpose == .readInk, view.jpeg.count <= 1_000_000,
                  view.jpeg.starts(with: [255, 216, 255]) else { throw Failure.invalid }
            let encoded = view.jpeg.base64EncodedString()
            if google {
                parts.append(["inlineData": ["mimeType": "image/jpeg", "data": encoded]])
            } else {
                content = [["type": "text", "text": prompt],
                           ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + encoded]]] as [[String: Any]]
            }
        } else if turn.purpose == .readInk { throw Failure.invalid }
        if google {
            let schema = turn.schema
            var config: [String: Any] = [
                "responseJsonSchema": schema,
                "maxOutputTokens": outputLimit(for: turn), "responseMimeType": "application/json",
                "thinkingConfig": ["thinkingLevel": self == .hydrogen ? "low" : "minimal"],
            ]
            if self == .gemini { config["temperature"] = 0 }
            body = [
                "systemInstruction": ["parts": [["text": instructions]]],
                "contents": [["role": "user", "parts": parts] as [String: Any]],
                "generationConfig": config,
            ]
        } else {
            body = [
                "model": rawValue, "temperature": 0, "max_tokens": turn.outputLimit,
                "messages": [
                    ["role": "system", "content": instructions],
                    ["role": "user", "content": content],
                ],
                "response_format": ["type": "json_object"],
            ]
            if self == .qwen {
                body["enable_thinking"] = false
                if turn.demands && [.inventory, .inspect, .compose, .compareSolution, .evidenceCheck].contains(turn.purpose) {
                    body["response_format"] = [
                        "type":"json_schema",
                        "json_schema":["name":turn.purpose.rawValue,"strict":true,"schema":turn.schema] as [String:Any]
                    ] as [String:Any]
                }
            }
            if self == .deepseek { body["thinking"] = ["type": "disabled"] }
        }
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
        guard data.count <= 24_000 + (turn.view?.jpeg.base64EncodedString().utf8.count ?? 0) else { throw Failure.invalid }
        return data
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 45
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    static func valid(_ key: String) -> Bool {
        (12...512).contains(key.utf8.count)
            && key.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
                    || "-_.".utf8.contains($0)
            }
    }

    public enum ConnectionError: LocalizedError {
        case key, unavailable, limited

        public var errorDescription: String? {
            switch self {
            case .key: "密钥无效或没有访问权限。请核对服务和 API Key。"
            case .unavailable: "暂时无法连接模型服务，请检查网络后重试。"
            case .limited: "请求过于频繁或额度不足，请稍后重试。"
            }
        }
    }

    /// Only request the provider's catalog. No generation, notebook identifier or user content.
    func catalogRequest(key: String) throws -> URLRequest {
        guard Self.valid(key) else { throw ConnectionError.key }
        let path: String
        switch self {
        case .qwen: path = "/api/v1/models"
        case .deepseek: path = "/models"
        case .hydrogen, .gemini: path = "/v1beta/models"
        }
        guard let url = URL(string: path, relativeTo: endpoint)?.absoluteURL else {
            throw ConnectionError.unavailable
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        authorize(&request, key: key)
        return request
    }

    private func authorize(_ request: inout URLRequest, key: String) {
        if google { request.setValue(key, forHTTPHeaderField: "x-goog-api-key") }
        else { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
    }

    func checkCatalog(_ bytes: Data, status: Int) throws {
        switch status {
        case 400, 401, 403: throw ConnectionError.key
        case 429: throw ConnectionError.limited
        case 200: break
        default: throw ConnectionError.unavailable
        }
        guard let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw ConnectionError.unavailable
        }
        let output = object["output"] as? [String: Any]
        let list = google ? object["models"] : (output?["models"] ?? object["data"])
        guard let models = list as? [[String: Any]], !models.isEmpty else { throw ConnectionError.unavailable }
    }

    public func verify(key: String) async throws {
        let request = try catalogRequest(key: key)
        let (bytes, response) = try await Self.session.data(for: request)
        try Task.checkCancellation()
        try checkCatalog(bytes, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    func send(_ body: Data, key: String) async throws -> Data {
        guard body.count <= 1_360_000, Self.valid(key) else { throw Failure.invalid }
        var request = URLRequest(url: endpoint)
        request.httpBody = body
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        authorize(&request, key: key)
        try Task.checkCancellation()
        let (bytes, response) = try await Self.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        // Never retain the provider's raw diagnostic: it can echo the input.
        if status == 400, bytes.count < 32_768 {
            let text = String(decoding:bytes,as:UTF8.self).lowercased()
            let tag = ["location","region","api_key_invalid","schema","thinking","token","image","quota",
                       "billing","invalid_argument","failed_precondition"].first { text.contains($0) }
            throw Failure.badRequest(tag ?? "other")
        }
        guard status == 200, bytes.count < 512_000 else { throw Failure.http(status) }
        return bytes
    }

    func response(_ bytes: Data) throws -> String {
        typealias Object = [String: Any]
        guard let value = try JSONSerialization.jsonObject(with: bytes) as? Object else {
            throw Failure.invalid
        }
        if google {
            guard let first = (value["candidates"] as? [Object])?.first,
                first["finishReason"] as? String == "STOP",
                let parts = (first["content"] as? Object)?["parts"] as? [Object]
            else { throw Failure.incomplete }
            let visible = parts.filter { $0["thought"] as? Bool != true }
            let text = visible.compactMap { $0["text"] as? String }.joined()
            guard !visible.isEmpty, visible.allSatisfy({ $0["text"] is String }),
                  let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)), json is Object
            else { throw Failure.incomplete }
            if let model = value["modelVersion"] as? String,
               model != rawValue && !model.hasPrefix(rawValue + "-") { throw Failure.refused }
            return text
        }
        guard let first = (value["choices"] as? [Object])?.first,
            first["finish_reason"] as? String == "stop",
            let text = (first["message"] as? Object)?["content"] as? String
        else { throw Failure.incomplete }
        return text
    }

    func respond(_ turn: TeachingTurn, key: String) async throws -> String {
        try await response(send(payload(turn), key: key))
    }
}
