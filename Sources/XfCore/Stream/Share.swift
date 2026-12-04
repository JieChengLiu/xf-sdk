import Foundation

/// 实时字幕分享的参数（`StreamSession.shareStart(_:)`）。全部可选，不传用服务端默认值。
public struct ShareOptions {
    /// 同时观看人数上限，默认 200
    public var maxViewers: Int?
    /// 观众能否再转发（生成二级分享码），默认 true
    public var allowReshare: Bool?
    /// 分享有效期（秒），默认 4 小时，最长 24 小时
    public var ttlSeconds: Int64?
    /// 断线重连时带上一次 `ShareEvent.Started.roomId`，续用原分享码，观众不用重新扫码
    public var roomId: String?
    /// 分享结束时生成整场总结（自动选择总结模板）
    public var summary: Bool
    /// 指定整场总结的模板代码（如 meeting、todo），非空时忽略 summary 并按这些模板生成
    public var summaryTemplates: [String]
    /// 定时小结间隔（分钟，1~60），每隔这么久把这段时间的内容总结成几条要点
    public var summaryIntervalMinutes: Int?
    /// 小结语言，默认跟字幕内容的语言一致
    public var summaryLanguage: String?

    public init(maxViewers: Int? = nil, allowReshare: Bool? = nil, ttlSeconds: Int64? = nil, roomId: String? = nil,
                summary: Bool = false, summaryTemplates: [String] = [], summaryIntervalMinutes: Int? = nil,
                summaryLanguage: String? = nil) {
        self.maxViewers = maxViewers
        self.allowReshare = allowReshare
        self.ttlSeconds = ttlSeconds
        self.roomId = roomId
        self.summary = summary
        self.summaryTemplates = summaryTemplates
        self.summaryIntervalMinutes = summaryIntervalMinutes
        self.summaryLanguage = summaryLanguage
    }

    func toJSON() -> [String: Any] {
        var json: [String: Any] = ["type": "share_start"]
        if let maxViewers { json["maxViewers"] = maxViewers }
        if let allowReshare { json["allowReshare"] = allowReshare }
        if let ttlSeconds { json["ttlSeconds"] = ttlSeconds }
        if let roomId { json["roomId"] = roomId }
        if !summaryTemplates.isEmpty {
            json["summary"] = summaryTemplates
        } else if summary {
            json["summary"] = true
        }
        if let summaryIntervalMinutes { json["summaryIntervalMinutes"] = summaryIntervalMinutes }
        if let summaryLanguage { json["summaryLanguage"] = summaryLanguage }
        return json
    }
}

/// 实时字幕分享的下行事件，包在 `StreamEvent.share` 里。分享出错走 `.serverError`，code 以 SHARE_ 开头。
public enum ShareEvent {
    /// 分享已开启（share_started）或分享码已重置（share_reset_ok，reset 为 true）
    case started(Started)
    /// 分享已结束（share_stopped）
    case stopped(roomId: String?, reason: String?, summaryId: String?)
    /// 定时小结（share_recap），观众同时收到同一条
    case recap(Recap)
    /// 整场总结（share_summary）
    case summary(Summary)

    /// watchUrl 直接显示成二维码；双通道互译还有按两侧语言区分的 watchUrls（key 为 A / B）
    public struct Started {
        public let roomId: String
        public let shareCode: String
        public let watchUrl: String?
        public let watchUrls: [String: String]
        public let resumed: Bool
        public let allowReshare: Bool
        public let maxViewers: Int?
        public let expiresAt: Int64?
        /// 开启的小结设置，没开小结时为 nil
        public let summary: SummarySettings?
        public let reset: Bool
    }

    public struct SummarySettings {
        /// 整场总结的模板（auto 表示自动选择），没开整场总结时为 nil
        public let templates: String?
        public let intervalMinutes: Int?
        public let language: String?
    }

    /// text 是几条要点，fromMs ~ toMs 是这段时间
    public struct Recap {
        public let index: Int
        public let text: String
        public let fromMs: Int64?
        public let toMs: Int64?
        public let sentenceCount: Int?
        public let language: String?
    }

    /// status 为 completed 时 items 是各模板的总结正文（思维导图 type 为 mindmap），failed 时生成失败。raw 是服务端原始消息
    public struct Summary {
        public let summaryId: String
        public let status: String?
        public let title: String?
        public let templateName: String?
        public let durationMs: Int64?
        public let sentenceCount: Int?
        public let languages: [String]
        public let items: [SummaryItem]
        public let raw: [String: Any]
    }

    public struct SummaryItem {
        public let type: String
        public let status: String?
        public let text: String?
    }

    static func parse(_ type: String, _ json: [String: Any]) -> ShareEvent? {
        switch type {
        case "share_started", "share_reset_ok":
            var urls: [String: String] = [:]
            if let raw = json["watchUrls"] as? [String: Any] {
                for (k, v) in raw { if let s = v as? String, !s.isEmpty { urls[k] = s } }
            }
            let settings = (json["summary"] as? [String: Any]).map {
                SummarySettings(templates: $0.str("types"), intervalMinutes: $0.int("intervalMinutes"), language: $0.str("language"))
            }
            return .started(Started(
                roomId: json.str("roomId") ?? "", shareCode: json.str("shareCode") ?? "",
                watchUrl: json.str("watchUrl"), watchUrls: urls,
                resumed: json.bool("resumed") ?? false, allowReshare: json.bool("allowReshare") ?? false,
                maxViewers: json.int("maxViewers"), expiresAt: json.int64("expiresAt"),
                summary: settings, reset: type == "share_reset_ok"))
        case "share_stopped":
            return .stopped(roomId: json.str("roomId"), reason: json.str("reason"), summaryId: json.str("summaryId"))
        case "share_recap":
            return .recap(Recap(index: json.int("index") ?? 0, text: json.str("text") ?? "",
                                fromMs: json.int64("fromMs"), toMs: json.int64("toMs"),
                                sentenceCount: json.int("sentenceCount"), language: json.str("language")))
        case "share_summary":
            return .summary(Summary(
                summaryId: json.str("summaryId") ?? "", status: json.str("status"), title: json.str("title"),
                templateName: json.str("templateName"), durationMs: json.int64("durationMs"),
                sentenceCount: json.int("sentenceCount"),
                languages: json["languages"] as? [String] ?? [],
                items: json.objects("items").map { SummaryItem(type: $0.str("type") ?? "", status: $0.str("status"), text: $0.str("text")) },
                raw: json))
        default:
            return nil
        }
    }
}

extension StreamSession {
    /// 开启实时字幕分享，结果是 `ShareEvent.started`（带观众扫码用的 watchUrl）。需要后台给公司开通字幕分享，
    /// 未开通时收到 code 为 SHARE_NOT_ENABLED 的 `.serverError`。
    public func shareStart(_ options: ShareOptions = ShareOptions()) { sendCommand(options.toJSON()) }

    /// 作废所有旧分享码换新码，结果是 `ShareEvent.started`（reset 为 true）。kickViewers 为 true 时正在看的观众立即断开
    public func shareReset(kickViewers: Bool = false) { sendCommand(["type": "share_reset", "kickViewers": kickViewers]) }

    /// 结束分享，结果是 `ShareEvent.stopped`；开了整场总结时之后还会收到 `ShareEvent.summary`
    public func shareStop() { sendCommand(["type": "share_stop"]) }
}
