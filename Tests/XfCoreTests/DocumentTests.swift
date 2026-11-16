import Foundation
import XCTest
@testable import XfCore

/// 文档翻译返回文件本身（非 Result 信封）、文档上传
final class DocumentTests: XCTestCase {

    typealias Stub = (status: Int, headers: [String: String], body: Data)

    final class StubProtocol: URLProtocol {
        static var responses: [Stub] = []
        static var requests: [URLRequest] = []
        private static let lock = NSLock()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.lock.lock()
            Self.requests.append(request)
            let next: Stub = Self.responses.isEmpty ? (status: 500, headers: [:], body: Data("{}".utf8)) : Self.responses.removeFirst()
            Self.lock.unlock()
            let response = HTTPURLResponse(url: request.url!, statusCode: next.status, httpVersion: "HTTP/1.1",
                                           headerFields: next.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: next.body)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var api: DocumentAPI!

    override func setUp() {
        super.setUp()
        StubProtocol.responses = []
        StubProtocol.requests = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let transport = RestTransport(session: URLSession(configuration: configuration),
                                      baseURL: URL(string: "https://example.test/")!, auth: nil, clock: ServerClock())
        api = DocumentAPI(transport: transport, chat: ChatAPI(transport: transport))
    }

    func testTranslateReturnsFileAndDecodesFilename() async throws {
        let docx = Data([0x50, 0x4B, 0x03, 0x04, 0x00, 0x7F])
        StubProtocol.responses = [(status: 200, headers: [
            "Content-Type": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            "Content-Disposition": "attachment; filename=\"=?UTF-8?Q?x?=\"; filename*=UTF-8''translated_zh-CN_%E6%89%8B%E5%86%8C.docx",
            "X-Translation-Engine": "azure_document",
            "X-Request-Id": "req-1",
        ], body: docx)]

        let result = try await api.translate(docx, fileName: "手册.docx", to: "zh-CN", from: "en-US")

        XCTAssertEqual(result.content, docx)
        XCTAssertEqual(result.fileName, "translated_zh-CN_手册.docx")
        XCTAssertEqual(result.engine, "azure_document")
        XCTAssertEqual(result.requestId, "req-1")
        let request = StubProtocol.requests[0]
        XCTAssertEqual(request.url?.path, "/api/transcriptions/document-translate")
        XCTAssertEqual(request.timeoutInterval, DocumentAPI.translateTimeout)
    }

    /// 译 JSON 文件时成功响应也是 application/json，只能按 HTTP 状态区分
    func testTranslatedJsonFileIsNotMistakenForError() async throws {
        let translated = Data(#"{"code":400,"message":"被翻译的内容"}"#.utf8)
        StubProtocol.responses = [(status: 200, headers: ["Content-Type": "application/json"], body: translated)]
        let result = try await api.translate(translated, fileName: "a.json", to: "ja")
        XCTAssertEqual(result.content, translated)
        XCTAssertEqual(result.fileName, "translated_ja_a.json")
    }

    func testTranslateErrorMapsFromResultJson() async {
        StubProtocol.responses = [(status: 415, headers: ["Content-Type": "application/json"],
                                   body: Data(#"{"code":415,"message":"不支持的文档格式","data":null}"#.utf8))]
        do {
            _ = try await api.translate(Data([1]), fileName: "a.pdf", to: "zh-CN")
            XCTFail("415 should throw")
        } catch {
            XCTAssertEqual((error as? XfError)?.kind, .invalidRequest)
            XCTAssertEqual((error as? XfError)?.serverCode, 415)
        }
    }

    /// 额度用完：HTTP 429 但不带 Retry-After，不能当限流把整份文件自动重传
    func testQuotaExceededIsNotRetried() async {
        StubProtocol.responses = [(status: 429, headers: [:], body: Data(#"{"code":429,"message":"Quota exceeded: daily"}"#.utf8))]
        do {
            _ = try await api.translate(Data([1]), fileName: "a.txt", to: "zh-CN")
            XCTFail("quota should throw")
        } catch {
            XCTAssertEqual((error as? XfError)?.kind, .quotaExceeded)
        }
        XCTAssertEqual(StubProtocol.requests.count, 1)
    }

    func testExpiredDocumentIsInvalidRequest() {
        XCTAssertEqual(XfError.fromServer(code: 404, message: "文档不存在、已过期或无权访问").kind, .invalidRequest)
    }

    func testMultipartFileNameIsEscaped() {
        var form = MultipartForm()
        form.add("document", fileName: "a\"b\r\nX: y.docx", contentType: "application/octet-stream", data: Data())
        let body = String(decoding: form.body(), as: UTF8.self)
        XCTAssertTrue(body.contains("filename=\"a%22b%0D%0AX: y.docx\""))
    }

    func testUploadParsesDocument() async throws {
        StubProtocol.responses = [(status: 200, headers: ["Content-Type": "application/json"], body: Data(
            #"{"code":200,"message":"ok","data":{"documentId":"c435af82-f722-4241-939c-5cf056a3552b","filename":"manual.docx","size":20480,"expiresAt":1794445200000}}"#.utf8))]
        let uploaded = try await api.upload(Data([1, 2, 3]), fileName: "manual.docx")
        XCTAssertEqual(uploaded.documentId, "c435af82-f722-4241-939c-5cf056a3552b")
        XCTAssertEqual(uploaded.size, 20480)
        XCTAssertEqual(uploaded.expiresAt, 1794445200000)
        XCTAssertEqual(StubProtocol.requests[0].url?.path, "/api/transcriptions/documents")
    }

    func testFilenameParsing() {
        XCTAssertEqual(DocumentAPI.fileName(fromContentDisposition: "attachment; filename=\"../../evil.txt\""), "evil.txt")
        XCTAssertEqual(DocumentAPI.fileName(fromContentDisposition: "attachment; filename=plain.csv"), "plain.csv")
        XCTAssertNil(DocumentAPI.fileName(fromContentDisposition: "attachment; filename=\"=?UTF-8?Q?x?=\""))
        XCTAssertNil(DocumentAPI.fileName(fromContentDisposition: "attachment"))
        XCTAssertNil(DocumentAPI.fileName(fromContentDisposition: "attachment; filename=\"..\""))
    }
}
