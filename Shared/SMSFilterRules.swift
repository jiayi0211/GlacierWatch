import Foundation

enum SharedAppConfig {
    static let appGroupID = "group.com.glacierwatch.k65companion"
    static let smsRulesKey = "glacierwatch.smsFilterRules.v1"

    static var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: appGroupID) ?? .standard
    }
}

enum SMSFilterVerdict: Equatable {
    case allow(reason: String)
    case blockJunk(matchedKeywords: [String])

    var isBlocked: Bool {
        if case .blockJunk = self { return true }
        return false
    }
}

/// 主 App 与 iOS 原生 ILMessageFilterExtension 共享的本地短信过滤规则（零云端上传）
struct SMSFilterRules: Codable, Equatable {
    var isEnabled: Bool = true
    var otpWhitelistEnabled: Bool = true
    var otpKeywords: [String] = ["验证码", "校验码", "取件码", "动态密码", "确认码", "提货码"]
    var blockedKeywords: [String] = ["退订", "回T", "回N", "回TD", "优惠券", "限时特惠", "贷款", "领红包", "中奖", "信用卡分期"]

    func evaluate(sender: String = "", body: String) -> SMSFilterVerdict {
        guard isEnabled else {
            return .allow(reason: "短信过滤已暂停")
        }
        let content = "\(sender) \(body)"
        if otpWhitelistEnabled, let hit = otpKeywords.first(where: { content.localizedCaseInsensitiveContains($0) }) {
            return .allow(reason: "命中验证码白名单（\(hit)）")
        }
        let hits = blockedKeywords.filter { !$0.isEmpty && content.localizedCaseInsensitiveContains($0) }
        if !hits.isEmpty {
            return .blockJunk(matchedKeywords: hits)
        }
        return .allow(reason: "未命中拦截词")
    }

    static func loadShared() -> SMSFilterRules {
        guard let data = SharedAppConfig.sharedDefaults.data(forKey: SharedAppConfig.smsRulesKey),
              let decoded = try? JSONDecoder().decode(SMSFilterRules.self, from: data) else {
            return SMSFilterRules()
        }
        return decoded
    }

    func saveShared() {
        if let data = try? JSONEncoder().encode(self) {
            SharedAppConfig.sharedDefaults.set(data, forKey: SharedAppConfig.smsRulesKey)
        }
    }
}
