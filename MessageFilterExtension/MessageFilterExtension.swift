import Foundation
import IdentityLookup

/// iOS 原生短信过滤扩展（IdentityLookup / ILMessageFilterExtension）
/// 启用路径：iPhone 设置 → 信息 → 未知与过滤信息 → 勾选 GlacierWatch
/// 作用：在本地依据用户配置的关键词与验证码白名单将营销/广告短信静默归入垃圾信息，
/// 从系统源头阻止垃圾短信通过 ANCS 震动推送至 Redmi Watch 2。
final class MessageFilterExtension: ILMessageFilterExtension {}

extension MessageFilterExtension: ILMessageFilterQueryHandling {
    func handle(
        _ queryRequest: ILMessageFilterQueryRequest,
        context: ILMessageFilterExtensionContext,
        completion: @escaping (ILMessageFilterQueryResponse) -> Void
    ) {
        let response = ILMessageFilterQueryResponse()
        let rules = SMSFilterRules.loadShared()
        let sender = queryRequest.sender ?? ""
        let body = queryRequest.messageBody ?? ""

        let verdict = rules.evaluate(sender: sender, body: body)
        switch verdict {
        case .allow:
            response.action = .allow
        case .blockJunk:
            response.action = .junk
        }
        completion(response)
    }
}
