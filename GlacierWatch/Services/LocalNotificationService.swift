import Foundation
import Combine
import UserNotifications

/// 本地智能提醒服务（经 iOS 原生 ANCS 自动同步震动至 Redmi Watch 2）
/// 支持：坐车防过站强提醒（Time Sensitive）、手表断连预警、每晚就寝准备提醒、每日早安简报。
final class LocalNotificationService: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    @Published var isAuthorized: Bool = false

    private let center = UNUserNotificationCenter.current()

    enum Identifier {
        static let bedtime = "glacierwatch.reminder.bedtime"
        static let morningBrief = "glacierwatch.reminder.morning"
        static let disconnect = "glacierwatch.alert.disconnect"
        static let transitPreAlert = "glacierwatch.transit.prealert"
        static let transitArrival = "glacierwatch.transit.arrival"
        static let navTurnPrompt = "glacierwatch.nav.turn"
        static let testPing = "glacierwatch.test.ancs"
    }

    override init() {
        super.init()
        center.delegate = self
        refreshAuthorizationStatus()
    }

    func refreshAuthorizationStatus() {
        center.getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                self?.isAuthorized = (settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional)
            }
        }
    }

    func requestAuthorization() async -> Bool {
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            await MainActor.run { self.isAuthorized = granted }
            return granted
        } catch {
            return false
        }
    }

    func scheduleDailyBedtimeReminder(enabled: Bool, hour: Int, minute: Int) {
        center.removePendingNotificationRequests(withIdentifiers: [Identifier.bedtime])
        guard enabled else { return }

        let content = UNMutableNotificationContent()
        content.title = "准备入睡 · GlacierWatch"
        content.body = "距离你的目标就寝时间还有 30 分钟，放下手机放松一下，今晚冲击 90+ 睡眠评分。"
        content.sound = .default

        var comps = DateComponents()
        comps.hour = hour
        comps.minute = minute
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
        center.add(UNNotificationRequest(identifier: Identifier.bedtime, content: content, trigger: trigger))
    }

    func scheduleMorningBriefing(enabled: Bool, hour: Int, minute: Int, bodyBattery: Int, recoveryText: String) {
        center.removePendingNotificationRequests(withIdentifiers: [Identifier.morningBrief])
        guard enabled else { return }

        let content = UNMutableNotificationContent()
        content.title = "早安精力简报 · 身体电量 \(bodyBattery)"
        content.body = "今日恢复度：\(recoveryText)。点开查看昨晚睡眠分期与今日负荷建议。"
        content.sound = .default

        var comps = DateComponents()
        comps.hour = hour
        comps.minute = minute
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
        center.add(UNNotificationRequest(identifier: Identifier.morningBrief, content: content, trigger: trigger))
    }

    func fireWatchDisconnectAlert(deviceName: String) {
        let content = UNMutableNotificationContent()
        content.title = "手表蓝牙已断开"
        content.body = "\(deviceName) 已离开连接范围或断开连接，请确认是否遗落手表。"
        content.sound = .default
        if #available(iOS 15.0, *) {
            content.interruptionLevel = .timeSensitive
        }
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        center.add(UNNotificationRequest(identifier: Identifier.disconnect, content: content, trigger: trigger))
    }

    /// 安排坐车防过站提醒（提前预警 + 到站强提醒，自动经 iOS ANCS 震动 Redmi Watch 2）
    func scheduleTransitCountdownAlerts(destination: String, totalSeconds: TimeInterval, leadMinutes: Int) {
        cancelTransitAlerts()
        guard totalSeconds > 10 else { return }

        let leadSeconds = TimeInterval(max(1, leadMinutes) * 60)
        if totalSeconds > leadSeconds + 30 {
            let pre = UNMutableNotificationContent()
            pre.title = "即将到达：\(destination)"
            pre.body = "预计还有 \(leadMinutes) 分钟到站，准备收拾物品下车（抬腕可直接刷表内交通卡出闸）。"
            pre.sound = .default
            if #available(iOS 15.0, *) { pre.interruptionLevel = .timeSensitive }
            let preTrigger = UNTimeIntervalNotificationTrigger(timeInterval: totalSeconds - leadSeconds, repeats: false)
            center.add(UNNotificationRequest(identifier: Identifier.transitPreAlert, content: pre, trigger: preTrigger))
        }

        let arrive = UNMutableNotificationContent()
        arrive.title = "到站提醒：\(destination)"
        arrive.body = "已到达预计下车时间！请立即下车，表内 NFC 交通卡可直接离线刷闸。"
        arrive.sound = .default
        if #available(iOS 15.0, *) { arrive.interruptionLevel = .timeSensitive }
        let arriveTrigger = UNTimeIntervalNotificationTrigger(timeInterval: totalSeconds, repeats: false)
        center.add(UNNotificationRequest(identifier: Identifier.transitArrival, content: arrive, trigger: arriveTrigger))
    }

    func fireImmediateTransitArrival(destination: String, distanceMeters: Int?) {
        let content = UNMutableNotificationContent()
        content.title = "已进入下车范围：\(destination)"
        if let d = distanceMeters {
            content.body = "距离「\(destination)」仅约 \(d) 米，请准备下车并抬腕刷表内交通卡出闸！"
        } else {
            content.body = "已到达「\(destination)」附近，请准备下车！"
        }
        content.sound = .default
        if #available(iOS 15.0, *) { content.interruptionLevel = .timeSensitive }
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        center.add(UNNotificationRequest(identifier: Identifier.transitArrival, content: content, trigger: trigger))
    }

    func cancelTransitAlerts() {
        center.removePendingNotificationRequests(withIdentifiers: [Identifier.transitPreAlert, Identifier.transitArrival])
    }

    /// 锁屏导航转向推表（先清掉上一条旧转向，避免通知中心刷屏，同时确保手表经 ANCS 每次新转向必震动亮屏）
    func fireTurnByTurnWatchAlert(arrow: String, headline: String, detail: String) {
        center.removeDeliveredNotifications(withIdentifiers: [Identifier.navTurnPrompt])
        center.removePendingNotificationRequests(withIdentifiers: [Identifier.navTurnPrompt])

        let content = UNMutableNotificationContent()
        content.title = "\(arrow) \(headline)"
        content.body = detail
        content.sound = .default
        if #available(iOS 15.0, *) {
            content.interruptionLevel = .timeSensitive
        }
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 0.4, repeats: false)
        center.add(UNNotificationRequest(identifier: Identifier.navTurnPrompt, content: content, trigger: trigger))
    }

    func clearNavigationAlerts() {
        center.removeDeliveredNotifications(withIdentifiers: [Identifier.navTurnPrompt])
        center.removePendingNotificationRequests(withIdentifiers: [Identifier.navTurnPrompt])
    }

    func sendTestANCSWatchNotification() {
        let content = UNMutableNotificationContent()
        content.title = "GlacierWatch 手表震动测试"
        content.body = "如果你手腕上的 Redmi Watch 2 刚震动，说明 ANCS 通知与坐车到站提醒已完全打通！"
        content.sound = .default
        if #available(iOS 15.0, *) { content.interruptionLevel = .timeSensitive }
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 3, repeats: false)
        center.add(UNNotificationRequest(identifier: Identifier.testPing, content: content, trigger: trigger))
    }

    // 前台也展示横幅与声音，便于测试与实车提醒
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }
}
