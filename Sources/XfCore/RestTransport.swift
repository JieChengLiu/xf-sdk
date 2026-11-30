import Foundation

/// REST 调用的公共部分：每次发送前现签，解析服务端统一包装 Result{code, message, data}。
/// 服务端业务失败时 HTTP 仍是 200，以 code != 200 表示失败。
final class RestTransport {
    let session: URLSession
    let baseURL: URL
    let auth: XfAuth?
    let clock: ServerClock

    private static let successCode = 200
    private static let tooManyRequests = 429
    /// 服务端每个 REST 响应都带，失败时放进 `XfError.requestId`
    static let requestIdHeader = "X-Request-Id"

    static func requestId(_ response: URLResponse?) -> String? {
        (response as? HTTPURLResponse)?.value(forHTTPHeaderField: requestIdHeader)
    }
    /// 限流时最多自动重发几次
    static let maxRateLimitRetries = 2
    /// Retry-After 超过这个秒数就不自动等，交给接入方
    static let maxAutoWaitSeconds = 10

    /// auth 为 nil 时不签名（设备注册接口）
    init(session: URLSession, baseURL: URL, auth: XfAuth?, clock: ServerClock) {
        self.session = session
        self.baseURL = baseURL
        self.auth = auth
        self.clock = clock
    }

    // MARK: 请求构造

    func url(_ path: String, query: [String: String?] = [:]) -> URL {
        let url = baseURL.appendingPathComponent(path)
        let items = query.compactMap { key, value in value.map { URLQueryItem(name: key, value: $0) } }
        guard !items.isEmpty, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.queryItems = items
        return components.url ?? url
    }

    func jsonRequest(_ path: String, body: [String: Any]) throws -> URLRequest {
        var request = URLRequest(url: url(path))
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    func getRequest(_ path: String, query: [String: String?] = [:]) -> URLRequest {
        var request = URLRequest(url: url(path, query: query))
        request.httpMethod = "GET"
        return request
    }

    func deleteRequest(_ path: String) -> URLRequest {
        var request = URLRequest(url: url(path))
        request.httpMethod = "DELETE"
        return request
    }

    func multipartRequest(_ path: String, form: MultipartForm) -> URLRequest {
        var request = URLRequest(url: url(path))
        request.httpMethod = "POST"
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = form.body()
        return request
    }

    func signed(_ request: URLRequest) throws -> URLRequest {
        guard let auth = auth else { return request }
        var request = request
        for (name, value) in try auth.headers(clock: clock) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    // MARK: 发送

    /// 发送并解析 Result 信封，返回 Result.data（对象、数组、布尔或 nil）。
    /// 报"请求已过期"时时钟已按响应 Date 头校准，换新签名重发一次。
    /// 服务端限流（HTTP 429）时请求没有被处理，按 Retry-After 等待后换新签名重发，最多 `maxRateLimitRetries` 次；
    /// 要求等待超过 `maxAutoWaitSeconds` 秒时不等，直接抛 `.rateLimited`，由接入方安排下一次调用。
    func result(_ request: URLRequest) async throws -> Any? {
        try await withRetries { try await self.resultOnce(request) }
    }

    /// 返回文件本身的接口（文档翻译）：成功是 HTTP 200 + 响应体，失败是非 200 + Result JSON。
    /// 不能看 Content-Type：译 JSON 文件时成功响应也是 application/json。重试规则同 `result`。
    func binary(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withRetries { try await self.binaryOnce(request) }
    }

    private func binaryOnce(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await send(signed(request))
        clock.observe(response: response)
        do {
            return try Self.binaryResult(data, response)
        } catch {
            throw XfError.tag(error, requestId: Self.requestId(response))
        }
    }

    private static func binaryResult(_ data: Data, _ response: URLResponse) throws -> (Data, HTTPURLResponse) {
        guard let http = response as? HTTPURLResponse else {
            throw XfError(kind: .protocol, message: "not an HTTP response")
        }
        if http.statusCode == Self.successCode { return (data, http) }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Self.nonJSONError(data, http: http)
        }
        let code = (json["code"] as? NSNumber)?.intValue ?? http.statusCode
        guard code != Self.successCode else {
            // 与 Android 一致：非 200 却带成功信封，按协议异常处理
            throw XfError(kind: .protocol, message: "document translate failed: HTTP \(http.statusCode)", serverCode: http.statusCode)
        }
        throw Self.resultError(code: code, message: json["message"] as? String ?? "HTTP \(http.statusCode)", http: http)
    }

    /// Result 信封里的失败归类。文档接口额度用完也回 HTTP 429（不带 Retry-After），那不是短时限流，不能自动重发
    static func resultError(code: Int?, message: String, http: HTTPURLResponse?) -> XfError {
        if (http?.statusCode == tooManyRequests || code == tooManyRequests) && !message.contains("Quota exceeded") {
            return XfError.rateLimited(message, retryAfterSeconds: retryAfterSeconds(http))
        }
        return XfError.fromServer(code: code, message: message)
    }

    /// 响应体不是 JSON 对象（网关错误页等）
    static func nonJSONError(_ data: Data, http: HTTPURLResponse?) -> XfError {
        let text = String(data: data.prefix(200), encoding: .utf8) ?? ""
        if let http = http, http.statusCode == tooManyRequests {
            return XfError.rateLimited("HTTP 429: \(text)", retryAfterSeconds: retryAfterSeconds(http))
        }
        if let http = http, !(200..<300).contains(http.statusCode) {
            return XfError(kind: .serverError, message: "HTTP \(http.statusCode): \(text)", serverCode: http.statusCode)
        }
        return XfError(kind: .protocol, message: "response is not a JSON object: \(text)")
    }

    private func withRetries<T>(_ operation: () async throws -> T) async throws -> T {
        var skewRetried = false
        var rateLimitRetries = 0
        while true {
            do {
                return try await operation()
            } catch let error as XfError where error.kind == .clockSkew && !skewRetried {
                skewRetried = true
            } catch let error as XfError where error.kind == .rateLimited
                        && rateLimitRetries < Self.maxRateLimitRetries
                        && (error.retryAfterSeconds ?? 1) <= Self.maxAutoWaitSeconds {
                rateLimitRetries += 1
                try await Self.wait(seconds: error.retryAfterSeconds ?? 1)
            }
        }
    }

    private static func wait(seconds: Int) async throws {
        do {
            try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
        } catch {
            throw XfError(kind: .canceled, message: "canceled", underlying: error)
        }
    }

    /// 服务端只发秒数；缺失或无法解析时返回 nil，由调用方取默认值
    static func retryAfterSeconds(_ response: HTTPURLResponse?) -> Int? {
        guard let value = response?.value(forHTTPHeaderField: "Retry-After"),
              let seconds = Int(value.trimmingCharacters(in: .whitespaces)) else { return nil }
        return max(1, seconds)
    }

    func object(_ request: URLRequest) async throws -> [String: Any] {
        guard let object = try await result(request) as? [String: Any] else {
            throw XfError(kind: .protocol, message: "expected JSON object in Result.data")
        }
        return object
    }

    private func resultOnce(_ request: URLRequest) async throws -> Any? {
        let (json, http) = try await jsonObjectAndResponse(signed(request))
        let code = (json["code"] as? NSNumber)?.intValue
        guard code == Self.successCode else {
            throw Self.resultError(code: code, message: json["message"] as? String ?? "unknown error", http: http)
                .withIds(requestId: Self.requestId(http))
        }
        let data = json["data"]
        return data is NSNull ? nil : data
    }

    /// 发送已签名的请求，响应体按 JSON 对象解析（不看 Result 信封）
    func jsonObject(_ request: URLRequest) async throws -> [String: Any] {
        try await jsonObjectAndResponse(request).0
    }

    func jsonObjectAndResponse(_ request: URLRequest) async throws -> ([String: Any], HTTPURLResponse?) {
        let (data, response) = try await send(request)
        clock.observe(response: response)
        let http = response as? HTTPURLResponse
        if let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            return (json, http)
        }
        throw Self.nonJSONError(data, http: http).withIds(requestId: Self.requestId(http))
    }

    // URLSession.data(for:) 要 iOS 15，这里自己包一层以支持 iOS 13
    func send(_ request: URLRequest, using session: URLSession? = nil) async throws -> (Data, URLResponse) {
        let session = session ?? self.session
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error = error {
                        continuation.resume(throwing: XfError.network(error))
                    } else if let response = response {
                        continuation.resume(returning: (data ?? Data(), response))
                    } else {
                        continuation.resume(throwing: XfError(kind: .protocol, message: "empty response"))
                    }
                }
                box.task = task
                task.resume()
            }
        } onCancel: {
            box.task?.cancel()
        }
    }

    private final class TaskBox {
        private let lock = NSLock()
        private var _task: URLSessionTask?
        var task: URLSessionTask? {
            get { lock.lock(); defer { lock.unlock() }; return _task }
            set { lock.lock(); _task = newValue; lock.unlock() }
        }
    }
}

/// multipart/form-data 构造。列表字段按 Spring 绑定规则重复同名字段。
struct MultipartForm {
    let boundary = "xf-\(UUID().uuidString)"
    private var parts: [(header: String, data: Data)] = []

    var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    mutating func add(_ name: String, _ value: String) {
        parts.append(("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n", Data(value.utf8)))
    }

    mutating func add(_ name: String, fileName: String, contentType: String, data: Data) {
        // 与 OkHttp 一致：引号和换行转义成 %22 / %0D / %0A，否则文件名里的 " 或换行会破坏 multipart 头
        let escaped = fileName.replacingOccurrences(of: "\"", with: "%22")
            .replacingOccurrences(of: "\r", with: "%0D").replacingOccurrences(of: "\n", with: "%0A")
        let header = "Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(escaped)\"\r\n"
            + "Content-Type: \(contentType)\r\n\r\n"
        parts.append((header, data))
    }

    func body() -> Data {
        var body = Data()
        for part in parts {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data(part.header.utf8))
            body.append(part.data)
            body.append(Data("\r\n".utf8))
        }
        body.append(Data("--\(boundary)--\r\n".utf8))
        return body
    }

    static func audioContentType(_ fileName: String) -> String {
        switch (fileName as NSString).pathExtension.lowercased() {
        case "wav": return "audio/wav"
        case "mp3": return "audio/mpeg"
        case "m4a", "aac": return "audio/mp4"
        case "ogg", "opus": return "audio/ogg"
        default: return "application/octet-stream"
        }
    }
}

// MARK: JSON 取值

extension Dictionary where Key == String, Value == Any {
    /// 缺失、NSNull、空串都返回 nil
    func str(_ key: String) -> String? {
        guard let value = self[key] as? String, !value.isEmpty else { return nil }
        return value
    }

    func int(_ key: String) -> Int? { (self[key] as? NSNumber)?.intValue }

    func int64(_ key: String) -> Int64? { (self[key] as? NSNumber)?.int64Value }

    func double(_ key: String) -> Double? { (self[key] as? NSNumber)?.doubleValue }

    func bool(_ key: String) -> Bool? { (self[key] as? NSNumber)?.boolValue }

    func objects(_ key: String) -> [[String: Any]] { self[key] as? [[String: Any]] ?? [] }
}
