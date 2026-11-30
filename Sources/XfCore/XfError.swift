import Foundation

/// SDK 统一错误。接入方按 `kind` 分支处理，`serverCode` / `message` 保留服务端原文便于排查。
public struct XfError: Error, CustomStringConvertible {

    public enum Kind: String {
        /// 设备时间与服务器相差过大（SDK 已自动校准重试一次仍失败）
        case clockSkew
        /// nonce 重复，一般是重放或重试逻辑有误
        case nonceReplay
        case signatureInvalid
        case deviceNotFound
        case deviceInactive
        case deviceExpired
        case macMismatch
        case productDisabled
        /// API Key 不存在、已禁用或已过期（message 里有具体原因）
        case apiKeyInvalid
        case quotaExceeded
        /// 参数校验失败
        case invalidRequest
        /// 服务端暂时限流（HTTP 429），请求没有被处理。SDK 已按 Retry-After 自动重试过；
        /// 仍失败时等 `retryAfterSeconds` 秒后再调。长音频转写里这不代表任务失败，继续用原 taskId 查询即可，
        /// 不要重新建任务。
        case rateLimited
        /// 服务端业务失败（上游厂商出错等）
        case serverError
        /// 网络不可达、超时、连接被断开
        case network
        /// 响应格式不符合预期
        case `protocol`
        case canceled
    }

    public let kind: Kind
    public let message: String
    public let serverCode: Int?
    public let underlying: Error?
    /// `rateLimited` 时服务端要求的等待秒数（Retry-After），其他情况为 nil
    public let retryAfterSeconds: Int?
    /// 反馈问题用的标识，向我们报障时带上即可直接查到服务端日志。拿不到时为 nil。
    /// - requestId：REST 调用失败时服务端响应头 X-Request-Id
    /// - connectionId：语音会话失败时这条连接的 ID（与 `StreamSession.connectionId` 相同）
    /// - traceId：语音会话配置阶段被拒时服务端给的本轮 ID，多数情况下为 nil
    public internal(set) var requestId: String?
    public internal(set) var connectionId: String?
    public internal(set) var traceId: String?
    /// 语音会话握手被拒（HTTP 401）时服务端给的具体原因，取自响应头 X-Auth-Error-Code，其他情况为 nil。
    /// 握手被拒时 `kind` 一律是 `.signatureInvalid`，要区分原因看这个字段：
    /// MISSING_PARAMS、TIMESTAMP_INVALID、TIMESTAMP_EXPIRED（设备时间不准）、DEVICE_NOT_FOUND、DEVICE_INACTIVE、
    /// DEVICE_EXPIRED、MAC_MISMATCH、PRODUCT_NOT_FOUND、PRODUCT_DISABLED、SECRET_NOT_CONFIGURED、SIGNATURE_INVALID、
    /// NONCE_REPLAY、API_KEY_INVALID、SERVER_BUSY、INTERNAL_ERROR。服务端以后可能新增取值，未知值按 SIGNATURE_INVALID 处理即可。
    public internal(set) var authErrorCode: String?

    public init(kind: Kind, message: String, serverCode: Int? = nil, underlying: Error? = nil, retryAfterSeconds: Int? = nil) {
        self.kind = kind
        self.message = message
        self.serverCode = serverCode
        self.underlying = underlying
        self.retryAfterSeconds = retryAfterSeconds
    }

    public var description: String {
        "XfError(kind: \(kind), serverCode: \(serverCode.map(String.init) ?? "nil"), message: \(message)"
            + (retryAfterSeconds.map { ", retryAfterSeconds: \($0)" } ?? "")
            + (requestId.map { ", requestId: \($0)" } ?? "")
            + (connectionId.map { ", connectionId: \($0)" } ?? "")
            + (traceId.map { ", traceId: \($0)" } ?? "")
            + (authErrorCode.map { ", authErrorCode: \($0)" } ?? "") + ")"
    }

    /// 补上还没有的标识（已有的不覆盖）
    func withIds(requestId: String? = nil, connectionId: String? = nil, traceId: String? = nil) -> XfError {
        var copy = self
        if copy.requestId == nil { copy.requestId = requestId }
        if copy.connectionId == nil { copy.connectionId = connectionId }
        if copy.traceId == nil { copy.traceId = traceId }
        return copy
    }

    /// 是 XfError 就补上标识，其他错误原样返回
    static func tag(_ error: Error, requestId: String? = nil, connectionId: String? = nil, traceId: String? = nil) -> Error {
        guard let xf = error as? XfError else { return error }
        return xf.withIds(requestId: requestId, connectionId: connectionId, traceId: traceId)
    }

    static func rateLimited(_ message: String, retryAfterSeconds: Int?) -> XfError {
        XfError(kind: .rateLimited, message: message, serverCode: 429, retryAfterSeconds: retryAfterSeconds ?? 1)
    }

    /// 服务端目前只回中文 message、没有细分错误码，只能按文案归类，与 Android 的 XfException.fromServer 保持一致。
    /// 服务端补上结构化错误码之后改成按码映射。
    static func fromServer(code: Int?, message: String) -> XfError {
        let kind: Kind
        if message.contains("请求已过期") {
            kind = .clockSkew
        } else if message.contains("请求重复") {
            kind = .nonceReplay
        } else if message.contains("设备授权已到期") {
            kind = .deviceExpired
        } else if message.contains("设备不存在") {
            kind = .deviceNotFound
        } else if message.contains("设备未激活") {
            kind = .deviceInactive
        } else if message.contains("MacId不匹配") {
            kind = .macMismatch
        } else if message.contains("设备产品") {
            kind = .productDisabled
        } else if isApiKeyRejection(code: code, message: message) {
            kind = .apiKeyInvalid
        } else if message.contains("签名") || message.contains("设备密钥未配置") {
            kind = .signatureInvalid
        } else if message.contains("Quota exceeded") {
            kind = .quotaExceeded
        } else if code == 400 || code == 404 || code == 413 || code == 415 {
            // 404 资源不存在或已过期（如文档对话的 documentId，需重新上传），413 超限，415 格式不支持
            kind = .invalidRequest
        } else if code == 401 {
            kind = .signatureInvalid
        } else {
            kind = .serverError
        }
        return XfError(kind: kind, message: message, serverCode: code)
    }

    // ApiKeyAuthServiceImpl 的几种失败文案："invalid api key"、"api key disabled"、
    // "api key expired"、"empty api key"、"missing Authorization header"
    // 大多数接口回 401；长音频转写回 500 + "鉴权失败: <原因>"。不能只看文案：上游厂商的报错
    // （如 "Incorrect API key provided"）也可能被原样包进 500
    private static func isApiKeyRejection(code: Int?, message: String) -> Bool {
        guard code == 401 || message.hasPrefix("鉴权失败") else { return false }
        return message.range(of: "api key", options: .caseInsensitive) != nil
            || message.contains("Authorization header")
    }

    static func network(_ error: Error) -> XfError {
        if (error as? URLError)?.code == .cancelled {
            return XfError(kind: .canceled, message: "canceled", underlying: error)
        }
        return XfError(kind: .network, message: error.localizedDescription, underlying: error)
    }
}
