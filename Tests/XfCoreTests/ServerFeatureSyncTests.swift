import XCTest
@testable import XfCore

/// 跟进服务端 11 月新增的协议：设备指令、设备位置、长音频 languageIdMode。与 Android 的 ServerFeatureSyncTest 对应。
/// 握手 401 的 authErrorCode 依赖 URLSessionWebSocketTask 的真实握手，这里不覆盖。
final class ServerFeatureSyncTests: XCTestCase {

    func testParsesDeviceCommandWithLabel() throws {
        let event = StreamEvent.parse([
            "type": "device_command",
            "task_id": NSNumber(value: Int64(1764400000000)),
            "cmd": "self.set_alarm",
            "arguments": ["time": "2026-12-01 07:00:00",
                          "time_timestamp": NSNumber(value: Int64(1764543600000)),
                          "label": "喝水"] as [String: Any],
        ])
        guard case .deviceCommand(let command)? = event else { return XCTFail("not deviceCommand: \(String(describing: event))") }
        XCTAssertEqual(command.cmd, "self.set_alarm")
        XCTAssertEqual(command.taskId, 1764400000000)
        XCTAssertEqual(command.label, "喝水")
        XCTAssertEqual((command.arguments["time_timestamp"] as? NSNumber)?.int64Value, 1764543600000)
    }

    func testDeviceCommandWithoutLabelOrArguments() {
        guard case .deviceCommand(let command)? = StreamEvent.parse(["type": "device_command", "cmd": "self.smart_home_control"])
        else { return XCTFail("not deviceCommand") }
        XCTAssertNil(command.label)
        XCTAssertNil(command.taskId)
        XCTAssertTrue(command.arguments.isEmpty)
    }

    func testLocationGoesIntoExtWithCoordType() throws {
        var config = StreamConfig.voiceChat(language: "zh-CN")
        config.location = StreamConfig.Location(latitude: 22.54, longitude: 113.95, coordType: .gcj02)
        let ext = try XCTUnwrap(config.json(deviceId: "device-001", macId: nil)["ext"] as? [String: Any])
        let location = try XCTUnwrap(ext["location"] as? [String: Any])
        XCTAssertEqual(location["latitude"] as? Double, 22.54)
        XCTAssertEqual(location["longitude"] as? Double, 113.95)
        XCTAssertEqual(location["coord_type"] as? String, "GCJ02")
    }

    func testLocationDefaultsToWgs84AndRawExtStillWins() throws {
        var config = StreamConfig.voiceChat(language: "zh-CN")
        config.location = StreamConfig.Location(latitude: 1, longitude: 2)
        let ext = try XCTUnwrap(config.json(deviceId: nil, macId: nil)["ext"] as? [String: Any])
        XCTAssertEqual((ext["location"] as? [String: Any])?["coord_type"] as? String, "WGS84")

        config.ext["location"] = "3.0,4.0"
        let overridden = try XCTUnwrap(config.json(deviceId: nil, macId: nil)["ext"] as? [String: Any])
        XCTAssertEqual(overridden["location"] as? String, "3.0,4.0")

        let plain = StreamConfig.voiceChat(language: "zh-CN").json(deviceId: nil, macId: nil)["ext"] as? [String: Any]
        XCTAssertNil(plain?["location"])
    }

    func testLanguageIdModeInJsonAndMultipart() {
        var request = TranscriptionRequest(taskName: "t", sourceLanguage: "zh-CN", audioFormat: "wav")
        XCTAssertNil(request.json()["languageIdMode"])
        XCTAssertFalse(request.formFields().contains { $0.0 == "languageIdMode" })

        request.candidateLanguages = ["zh-CN", "en-US"]
        request.languageIdMode = "single"
        XCTAssertEqual(request.json()["languageIdMode"] as? String, "single")
        XCTAssertEqual(request.formFields().filter { $0.0 == "languageIdMode" }.map { $0.1 }, ["single"])
    }

    func testAuthErrorCodeShowsInDescription() {
        var error = XfError(kind: .signatureInvalid, message: "handshake rejected: DEVICE_EXPIRED", serverCode: 401)
        XCTAssertNil(error.authErrorCode)
        error.authErrorCode = "DEVICE_EXPIRED"
        XCTAssertTrue(error.description.contains("authErrorCode: DEVICE_EXPIRED"))
    }
}
