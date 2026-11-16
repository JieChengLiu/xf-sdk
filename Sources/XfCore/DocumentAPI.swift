import Foundation

/// 文档翻译与文档对话，对应 /api/transcriptions/document-translate 和 /api/transcriptions/documents。
///
/// - `upload` + `chat`：上传文档拿 documentId（有效 24 小时），再针对文档内容多轮问答。单文件最大 10 MB
/// - `translate`：上传文档，同步返回译文文件（尚未正式开放）
///
/// 文件名必须带正确的扩展名，服务端按扩展名判断格式。文档对话支持的格式见 README「文档对话」。
///
///     let doc = try await client.document.upload(fileURL: url)
///     for try await chunk in client.document.chat(doc.documentId, messages: [.user("交付日期？")]) { ... }
public final class DocumentAPI {
    private let transport: RestTransport
    /// 文档对话复用它的 SSE 解析
    private let chatAPI: ChatAPI

    /// Office 文档服务端最多等上游 180 秒，默认 60 秒不够
    static let translateTimeout: TimeInterval = 200

    init(transport: RestTransport, chat: ChatAPI) {
        self.transport = transport
        self.chatAPI = chat
    }

    /// 翻译整份文档，返回译文文件。同一文件格式进、同一格式出。尚未正式开放，接口可能调整。
    /// - Parameters:
    ///   - fileName: 必须带扩展名，如 manual.docx
    ///   - targetLanguage: 目标语言，如 zh-CN、zh-Hant、en-US、ja，不能是 auto
    ///   - sourceLanguage: 源语言，不传或传 auto 自动识别
    public func translate(_ document: Data, fileName: String, to targetLanguage: String,
                          from sourceLanguage: String? = nil) async throws -> DocumentTranslation {
        var form = MultipartForm()
        form.add("targetLanguage", targetLanguage)
        if let sourceLanguage = sourceLanguage { form.add("sourceLanguage", sourceLanguage) }
        form.add("document", fileName: fileName, contentType: "application/octet-stream", data: document)
        var request = transport.multipartRequest("api/transcriptions/document-translate", form: form)
        request.timeoutInterval = Self.translateTimeout
        let (data, http) = try await transport.binary(request)
        return DocumentTranslation(
            content: data,
            fileName: Self.fileName(fromContentDisposition: http.value(forHTTPHeaderField: "Content-Disposition"))
                ?? "translated_\(targetLanguage)_\(fileName)",
            contentType: http.value(forHTTPHeaderField: "Content-Type"),
            engine: http.value(forHTTPHeaderField: "X-Translation-Engine"),
            requestId: http.value(forHTTPHeaderField: "X-Request-Id"))
    }

    /// 读本地文件后翻译，文件名取 fileURL 的最后一段
    public func translate(fileURL: URL, to targetLanguage: String, from sourceLanguage: String? = nil) async throws -> DocumentTranslation {
        try await translate(try Data(contentsOf: fileURL), fileName: fileURL.lastPathComponent,
                            to: targetLanguage, from: sourceLanguage)
    }

    /// 上传文档用于 `chat`，返回 documentId。支持 TXT、JSON、MD、CSV、TSV、DOCX、XLSX、PPTX；fileName 必须带扩展名
    public func upload(_ document: Data, fileName: String) async throws -> UploadedDocument {
        var form = MultipartForm()
        form.add("document", fileName: fileName, contentType: "application/octet-stream", data: document)
        return try UploadedDocument(try await transport.object(transport.multipartRequest("api/transcriptions/documents", form: form)))
    }

    public func upload(fileURL: URL) async throws -> UploadedDocument {
        try await upload(try Data(contentsOf: fileURL), fileName: fileURL.lastPathComponent)
    }

    /// 针对已上传文档对话，SSE 流式返回，元素同 `ChatAPI.stream`，最后一个 chunk 带 usage。
    /// 回答里的 [L12] 之类标记是引用的文档行号。
    ///
    /// 无状态：服务端不保存对话历史，多轮时把之前的 user / assistant 消息按顺序全部带上，最后一条必须是 user。
    /// 只接受 user / assistant（最多 40 条）；回答风格等要求放 `prompt`（可选，4000 字以内）。
    /// documentId 绑定上传时的设备 / API Key，换身份或过期返回 404（`XfError.serverCode`），需重新 `upload`。
    public func chat(_ documentId: String, messages: [ChatMessage], prompt: String? = nil) -> AsyncThrowingStream<ChatChunk, Error> {
        var body: [String: Any] = ["messages": messages.map { $0.json }]
        body["prompt"] = prompt
        return chatAPI.stream(path: "api/transcriptions/documents/\(documentId)/chat", body: body, expectedChoices: 1)
    }

    /// RFC 6266：优先 filename*（UTF-8 百分号编码），其次 filename；只取最后一段，防止带路径
    static func fileName(fromContentDisposition header: String?) -> String? {
        guard let header = header else { return nil }
        var name: String?
        if let value = firstMatch(#"filename\*\s*=\s*[^']*'[^']*'([^;]+)"#, in: header) {
            name = value.trimmingCharacters(in: .whitespaces).removingPercentEncoding
        }
        if name == nil, let value = firstMatch(#"filename\s*=\s*(?:"([^"]*)"|([^;]+))"#, in: header) {
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            // RFC 2047 编码（=?UTF-8?Q?...?=）不解析，交给兜底文件名
            name = trimmed.hasPrefix("=?") ? nil : trimmed
        }
        guard let last = name?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init),
              !last.trimmingCharacters(in: .whitespaces).isEmpty, last != ".", last != ".." else { return nil }
        return last
    }

    /// 第一个非空捕获组
    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        for i in 1..<match.numberOfRanges {
            if let range = Range(match.range(at: i), in: text), !range.isEmpty { return String(text[range]) }
        }
        return nil
    }
}

public struct DocumentTranslation {
    /// 译文文件内容，直接写盘即可
    public let content: Data
    /// 服务端给的下载文件名，形如 translated_zh-CN_manual.docx
    public let fileName: String
    public let contentType: String?
    /// internal_mt（文本类文件）或 azure_document（Office 等）
    public let engine: String?
    /// 排查问题时提供给技术支持
    public let requestId: String?
}

public struct UploadedDocument {
    public let documentId: String
    public let fileName: String?
    /// 字节数
    public let size: Int64
    /// 过期时间，毫秒时间戳；对话不会延长有效期，过期后重新上传
    public let expiresAt: Int64

    init(_ json: [String: Any]) throws {
        guard let id = json.str("documentId") else { throw XfError(kind: .protocol, message: "documentId missing") }
        documentId = id
        fileName = json.str("filename")
        size = json.int64("size") ?? 0
        expiresAt = json.int64("expiresAt") ?? 0
    }
}
