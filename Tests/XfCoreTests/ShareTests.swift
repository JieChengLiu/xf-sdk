import XCTest
@testable import XfCore

/// 实时字幕分享：share_start 参数（含小结）、各下行事件的解析。与 Android ShareSessionTest 对应。
final class ShareTests: XCTestCase {

    func testOptionsJSON() {
        let plain = ShareOptions().toJSON()
        XCTAssertEqual(plain["type"] as? String, "share_start")
        XCTAssertNil(plain["summary"])
        XCTAssertNil(plain["summaryIntervalMinutes"])

        let auto = ShareOptions(roomId: "sr_1", summary: true).toJSON()
        XCTAssertEqual(auto["summary"] as? Bool, true)
        XCTAssertEqual(auto["roomId"] as? String, "sr_1")

        let full = ShareOptions(maxViewers: 50, summaryTemplates: ["meeting", "todo"], summaryIntervalMinutes: 5,
                                summaryLanguage: "zh-CN").toJSON()
        XCTAssertEqual(full["summary"] as? [String], ["meeting", "todo"])
        XCTAssertEqual(full["summaryIntervalMinutes"] as? Int, 5)
        XCTAssertEqual(full["summaryLanguage"] as? String, "zh-CN")
        XCTAssertEqual(full["maxViewers"] as? Int, 50)
        XCTAssertNil(full["command"], "分享控制帧用 type，不是 command")
    }

    func testParsesShareEvents() {
        guard case .share(.started(let started))? = StreamEvent.parse([
            "type": "share_started", "roomId": "sr_1", "shareCode": "abc", "watchUrl": "https://w?c=abc",
            "watchUrls": ["A": "https://w?c=abc&lang=zh-CN"], "allowReshare": true, "maxViewers": 50,
            "summary": ["types": "meeting,todo", "intervalMinutes": 5],
        ]) else { return XCTFail("share_started not parsed") }
        XCTAssertEqual(started.shareCode, "abc")
        XCTAssertEqual(started.watchUrls["A"], "https://w?c=abc&lang=zh-CN")
        XCTAssertEqual(started.summary?.templates, "meeting,todo")
        XCTAssertEqual(started.summary?.intervalMinutes, 5)
        XCTAssertFalse(started.reset)

        guard case .share(.started(let reset))? = StreamEvent.parse(["type": "share_reset_ok", "roomId": "sr_1", "shareCode": "n"])
        else { return XCTFail("share_reset_ok not parsed") }
        XCTAssertTrue(reset.reset)
        XCTAssertNil(reset.summary)

        guard case .share(.recap(let recap))? = StreamEvent.parse([
            "type": "share_recap", "index": 1, "fromMs": 1, "toMs": 2, "sentenceCount": 8, "language": "zh-CN", "text": "- 要点",
        ]) else { return XCTFail("share_recap not parsed") }
        XCTAssertEqual(recap.index, 1)
        XCTAssertEqual(recap.text, "- 要点")

        guard case .share(.stopped(_, let reason, let summaryId))? = StreamEvent.parse(
            ["type": "share_stopped", "roomId": "sr_1", "summaryId": "share_x"]) else { return XCTFail("share_stopped not parsed") }
        XCTAssertNil(reason)
        XCTAssertEqual(summaryId, "share_x")

        guard case .share(.summary(let summary))? = StreamEvent.parse([
            "type": "share_summary", "summaryId": "share_x", "status": "completed", "title": "周会", "durationMs": 600000,
            "languages": ["zh-CN"],
            "items": [["type": "meeting", "status": "completed", "text": "下周三上线"], ["type": "mindmap", "text": "# 导图"]],
        ]) else { return XCTFail("share_summary not parsed") }
        XCTAssertEqual(summary.title, "周会")
        XCTAssertEqual(summary.durationMs, 600000)
        XCTAssertEqual(summary.languages, ["zh-CN"])
        XCTAssertEqual(summary.items.map(\.type), ["meeting", "mindmap"])

        guard case .serverError(_, let code, _, _)? = StreamEvent.parse(
            ["type": "share_error", "code": "SHARE_INVALID_SUMMARY", "message": "bad"]) else { return XCTFail("share_error not parsed") }
        XCTAssertEqual(code, "SHARE_INVALID_SUMMARY")
    }
}
