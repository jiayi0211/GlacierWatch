import Foundation
import CoreBluetooth

/// Redmi Watch 2 (`midr.watch.k65`, 固件 v1.2.253) `XiaomiBleProtocolV1` + `xiaomi.proto` 协议编解码层
/// 严格对齐真机抓包与 `docs/xiaomi_proto/*.proto` 外层字段号：
/// - `f1 = type`, `f2 = subtype`, `f100 = status`
/// - `f3 = Account (type=1)`
/// - `f4 = System (type=2)`
/// - `f6 = Watchface (type=4)`
/// - `f9 = Notification (type=7)`
/// - `f10 = Health (type=8)`
/// - `f12 = Weather (type=10)`
/// - `f14 = Calendar (type=12)`
/// - `f19 = Schedule (type=17)`
/// - `f20 = Music (type=18)`
enum K65UUID {
    static let productID: UInt16 = 0x1467

    static let deviceInfoService  = CBUUID(string: "180A")
    static let xiaomiService      = CBUUID(string: "FE95")
    static let vendor70maiService = CBUUID(string: "3802")
    static let xiaomiWearService  = CBUUID(string: "FDAB")

    // 0xFDAB — Xiaomi Wear Service (SIG Base UUID)
    static let wearSDP     = CBUUID(string: "00000001-0000-1000-8000-00805F9B34FB")
    static let wearControl = CBUUID(string: "00000002-0000-1000-8000-00805F9B34FB")
    static let wearData    = CBUUID(string: "00000003-0000-1000-8000-00805F9B34FB")

    // 0xFE95 — Xiaomi BleProtocolV1 Encrypted Channels (SIG Base UUID)
    static let miVersion         = CBUUID(string: "00000050-0000-1000-8000-00805F9B34FB")
    static let miWearAuthSIG     = CBUUID(string: "00000051-0000-1000-8000-00805F9B34FB") // RX (Watch -> Phone + Phone ACK)
    static let miWearDataSIG     = CBUUID(string: "00000052-0000-1000-8000-00805F9B34FB") // TX (Phone -> Watch + Watch ACK)
    static let miWearActivitySIG = CBUUID(string: "00000053-0000-1000-8000-00805F9B34FB") // Activity Stream Notify
    static let miWearUploadSIG   = CBUUID(string: "00000055-0000-1000-8000-00805F9B34FB") // Data Upload

    // 0x180A — Standard Device Information
    static let devInfoManufacturer = CBUUID(string: "2A29")
    static let devInfoSerialNumber = CBUUID(string: "2A25")
    static let devInfoFirmwareRev  = CBUUID(string: "2A26")
    static let devInfoHardwareRev  = CBUUID(string: "2A27")
    static let devInfoSoftwareRev  = CBUUID(string: "2A28") // K65 实测为未初始化栈残留，禁止解析

    static let appleANCS = CBUUID(string: "7905F431-B5CE-4E99-A40F-4B1E122D00D0")
    static let appleAMS  = CBUUID(string: "89D3502B-0F36-433A-8EF4-C502AD55F8DC")
}

enum WearCommandType: UInt32 {
    case auth         = 1   // Command.auth = f3
    case system       = 2   // Command.system = f4
    case watchface    = 4   // Command.watchface = f6
    case notification = 7   // Command.notification = f9
    case health       = 8   // Command.health = f10
    case weather      = 10  // Command.weather = f12
    case calendar     = 12  // Command.calendar = f14
    case schedule     = 17  // Command.schedule = f19
    case music        = 18  // Command.music = f20

    var payloadFieldNumber: UInt32 {
        switch self {
        case .auth:         return 3
        case .system:       return 4
        case .watchface:    return 6
        case .notification: return 9
        case .health:       return 10
        case .weather:      return 12
        case .calendar:     return 14
        case .schedule:     return 19
        case .music:        return 20
        }
    }
}

struct K65CommandFrame {
    let summary: String
    let firmwareSymbol: String
    let payload: Data
    var requiresEncryption: Bool = true
}

enum XiaomiParsedEvent: Equatable {
    case authWatchNonce(watchNonce: Data, watchHmac: Data)
    case authConfirmed(status: Int?)
    case battery(level: Int, isCharging: Bool?)
    case deviceInfo(serial: String, firmware: String, model: String)
    case basicDeviceState(isCharging: Bool, batteryLevel: Int?, isWorn: Bool, isAsleep: Bool)
    case deviceStateChanged(chargingState: Int?, wearingState: Int?, sleepState: Int?)
    case watchfaceList([InstalledWatchfaceItem])
    case watchfaceSetAck(ack: Int)
    case realTimeStats(steps: Int?, calories: Int?, heartRate: Int?, standingHours: Int?, distanceMeters: Int?)
    case findPhoneRequest(start: Bool)
    case ignoredNotificationIconQuery(packageName: String)
    case other(type: Int, subtype: Int, status: Int?, summary: String)
}

enum XiaomiWearProtocol {
    private static let navTimestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd'T'HHmmss"
        return f
    }()

    private static let weatherISOFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        return f
    }()

    // MARK: - Outer Command Envelope (`docs/xiaomi_proto/xiaomi.proto`)

    static func wrapCommand(
        type: WearCommandType,
        subtype: UInt32,
        bodyBuilder: ((inout ProtobufWriter) -> Void)? = nil
    ) -> Data {
        var writer = ProtobufWriter()
        writer.writeUInt32(field: 1, value: type.rawValue)
        writer.writeUInt32(field: 2, value: subtype)
        if let bodyBuilder {
            writer.writeMessage(field: type.payloadFieldNumber, build: bodyBuilder)
        }
        return writer.data
    }

    // MARK: - 1. Auth (`type = 1, field 3 = Account`, `wear_account.proto`)

    /// Step 1 (`1, 26`, 明文): `Account { appVerify(f30) = { nonce(f1) = phoneNonce16B } }`
    static func buildAuthAppVerify(phoneNonce: Data) -> K65CommandFrame {
        let payload = wrapCommand(type: .auth, subtype: 26) { account in
            account.writeMessage(field: 30) { appVerify in
                appVerify.writeBytes(field: 1, value: phoneNonce)
            }
        }
        return K65CommandFrame(
            summary: "miwear-auth Step1 AppVerify (1,26 · 16B Nonce)",
            firmwareSymbol: "XiaomiAuthService.CMD_NONCE",
            payload: payload,
            requiresEncryption: false
        )
    }

    /// Step 2 (`1, 27`, 明文外层 + `index=0` 加密 `CompanionDevice`):
    /// `Account { appConfirm(f32) = { encryptedNonces(f1), encryptedDeviceInfo(f2) } }`
    static func buildAuthAppConfirm(
        keys: XiaomiCrypto.SessionKeys,
        phoneNonce: Data,
        watchNonce: Data
    ) -> K65CommandFrame? {
        var companion = ProtobufWriter()
        companion.writeUInt32(field: 1, value: 0)
        companion.writeFloat(field: 2, value: 18.0)
        companion.writeString(field: 3, value: "iPhone")
        companion.writeUInt32(field: 4, value: 224)
        companion.writeString(field: 5, value: "CN")

        // 注意：Step 2 固定消耗 index = 0，后续正式加密命令从 encryptedIndex = 1 起算
        guard let encryptedDeviceInfo = XiaomiCrypto.encryptPayload(companion.data, keys: keys, index: 0) else {
            return nil
        }
        let encryptedNonces = XiaomiCrypto.computeAppConfirmHmac(
            keys: keys,
            phoneNonce: phoneNonce,
            watchNonce: watchNonce
        )

        let payload = wrapCommand(type: .auth, subtype: 27) { account in
            account.writeMessage(field: 32) { appConfirm in
                appConfirm.writeBytes(field: 1, value: encryptedNonces)
                appConfirm.writeBytes(field: 2, value: encryptedDeviceInfo)
            }
        }
        return K65CommandFrame(
            summary: "miwear-auth Step2 AppConfirm (1,27 · HMAC+CCM#0)",
            firmwareSymbol: "XiaomiAuthService.CMD_AUTH",
            payload: payload,
            requiresEncryption: false
        )
    }

    // MARK: - 2. System (`type = 2, field 4 = System`, `wear_system.proto`)

    /// 查实时电量百分比与充电状态 (`2, 1`)
    static func buildBatteryQuery() -> K65CommandFrame {
        let payload = wrapCommand(type: .system, subtype: 1)
        return K65CommandFrame(
            summary: "查询实时电量与充电状态 (2,1)",
            firmwareSymbol: "XiaomiSystemService.CMD_BATTERY",
            payload: payload
        )
    }

    /// 查真实固件版本、序列号与型号 (`2, 2`)
    static func buildDeviceInfoQuery() -> K65CommandFrame {
        let payload = wrapCommand(type: .system, subtype: 2)
        return K65CommandFrame(
            summary: "查询真实固件版本与序列号 (2,2)",
            firmwareSymbol: "XiaomiSystemService.CMD_DEVICE_INFO",
            payload: payload
        )
    }

    /// 查基础佩戴 / 充电 / 电量 / 睡眠状态 (`2, 78`)
    static func buildBasicDeviceStateQuery() -> K65CommandFrame {
        let payload = wrapCommand(type: .system, subtype: 78)
        return K65CommandFrame(
            summary: "查询佩戴/充电/电量状态 (2,78)",
            firmwareSymbol: "XiaomiSystemService.CMD_DEVICE_STATE_GET",
            payload: payload
        )
    }

    /// 兼容旧调用入口（转发至基础设备状态查询）
    static func buildDeviceStatusQuery() -> K65CommandFrame {
        buildBasicDeviceStateQuery()
    }

    /// 同步手机当前精确时间与时区 (`2, 3`, 15 分钟为单位的 ZigZag `sint32`)
    static func buildCurrentTimeSync(date: Date = Date(), is24Hour: Bool = true) -> K65CommandFrame {
        let cal = Calendar(identifier: .gregorian)
        let tz = TimeZone.current
        let comps = cal.dateComponents(in: tz, from: date)
        let year = UInt32(comps.year ?? 2026)
        let month = UInt32(comps.month ?? 1)
        let day = UInt32(comps.day ?? 1)
        let hour = UInt32(comps.hour ?? 0)
        let minute = UInt32(comps.minute ?? 0)
        let second = UInt32(comps.second ?? 0)
        let ms = UInt32((comps.nanosecond ?? 0) / 1_000_000)

        let dstSec = Int(tz.daylightSavingTimeOffset(for: date))
        let totalSec = tz.secondsFromGMT(for: date)
        let rawZoneSec = totalSec - dstSec
        let zoneOffsetQuarters = Int32(rawZoneSec / 900)
        let dstOffsetQuarters = Int32(dstSec / 900)

        let payload = wrapCommand(type: .system, subtype: 3) { sys in
            sys.writeMessage(field: 4) { clock in
                clock.writeMessage(field: 1) { d in
                    d.writeUInt32(field: 1, value: year)
                    d.writeUInt32(field: 2, value: month)
                    d.writeUInt32(field: 3, value: day)
                }
                clock.writeMessage(field: 2) { t in
                    t.writeUInt32(field: 1, value: hour)
                    t.writeUInt32(field: 2, value: minute)
                    t.writeUInt32(field: 3, value: second)
                    t.writeUInt32(field: 4, value: ms)
                }
                clock.writeMessage(field: 3) { z in
                    z.writeSint32(field: 1, value: zoneOffsetQuarters)
                    z.writeSint32(field: 2, value: dstOffsetQuarters)
                    z.writeString(field: 3, value: tz.identifier)
                }
                clock.writeBool(field: 4, value: !is24Hour)
            }
        }
        return K65CommandFrame(
            summary: String(format: "校准手表时间 %02d:%02d:%02d (2,3)", hour, minute, second),
            firmwareSymbol: "XiaomiSystemService.CMD_CLOCK",
            payload: payload
        )
    }

    /// 找手表真震动响铃 (`2, 18`: `findDevice(f5) = 0` 开始震动，`1` 停止)
    static func buildFindWatch(ring: Bool = true) -> K65CommandFrame {
        let payload = wrapCommand(type: .system, subtype: 18) { sys in
            sys.writeUInt32(field: 5, value: ring ? 0 : 1)
        }
        return K65CommandFrame(
            summary: ring ? "触发找手表强震响铃 (2,18 · start=0)" : "停止找手表震动 (2,18 · stop=1)",
            firmwareSymbol: "XiaomiSystemService.CMD_FIND_WATCH",
            payload: payload
        )
    }

    /// 勿扰模式 (`2, 23`: `dndStatus(f11) = { status(f1) = 0 开启 / 2 关闭 }`)
    static func buildQuietMode(enabled: Bool) -> K65CommandFrame {
        let payload = wrapCommand(type: .system, subtype: 23) { sys in
            sys.writeMessage(field: 11) { dnd in
                dnd.writeUInt32(field: 1, value: enabled ? 0 : 2)
            }
        }
        return K65CommandFrame(
            summary: "手表勿扰模式 -> \(enabled ? "开启(0)" : "关闭(2)") (2,23)",
            firmwareSymbol: "XiaomiSystemService.CMD_DND_MODE_SET",
            payload: payload
        )
    }

    /// 抬腕亮屏 (`2, 25`: `raiseToWake(f7) = { mode(f1) = 0 全天开启 / 2 关闭 }`)
    static func buildWristScreen(enabled: Bool) -> K65CommandFrame {
        let payload = wrapCommand(type: .system, subtype: 25) { sys in
            sys.writeMessage(field: 7) { rtw in
                rtw.writeUInt32(field: 1, value: enabled ? 0 : 2)
            }
        }
        return K65CommandFrame(
            summary: "抬腕亮屏 -> \(enabled ? "开启(0)" : "关闭(2)") (2,25)",
            firmwareSymbol: "XiaomiSystemService.RaiseToWake",
            payload: payload
        )
    }

    /// 解锁亮屏通知设置 (`2, 15`)：即使手机未锁屏挂在车把上骑行，手表收到导航卡片也会亮屏震动！
    static func buildUnlockWatchNotificationSettings() -> K65CommandFrame {
        let payload = wrapCommand(type: .system, subtype: 15) { sys in
            sys.writeMessage(field: 35) { miscSet in
                miscSet.writeMessage(field: 1) { notifSettings in
                    notifSettings.writeUInt32(field: 1, value: 1) // wakeScreen = 1 (enable)
                    notifSettings.writeUInt32(field: 2, value: 2) // onlyWhenPhoneLocked = 2 (disable)
                }
            }
        }
        return K65CommandFrame(
            summary: "开启不锁屏也亮屏震动通知 (2,15)",
            firmwareSymbol: "XiaomiSystemService.CMD_MISC_SETTING_SET",
            payload: payload
        )
    }

    /// 遥控拍照开关 (`2, 8`: `camera(f15) = { enabled(f1) = true }`)
    static func buildRemoteCameraTrigger(enabled: Bool = true) -> K65CommandFrame {
        let payload = wrapCommand(type: .system, subtype: 8) { sys in
            sys.writeMessage(field: 15) { cam in
                cam.writeBool(field: 1, value: enabled)
            }
        }
        return K65CommandFrame(
            summary: "表端遥控拍照快门 -> \(enabled ? "开启" : "关闭") (2,8)",
            firmwareSymbol: "XiaomiSystemService.CMD_CAMERA_REMOTE_SET",
            payload: payload
        )
    }

    static func buildSideButtonShortcut(_ shortcut: SideButtonShortcut) -> K65CommandFrame {
        let payload = wrapCommand(type: .system, subtype: 30) { sys in
            sys.writeMessage(field: 10) { items in
                items.writeMessage(field: 1) { item in
                    item.writeString(field: 1, value: "shortcut_\(shortcut.firmwareCode)")
                    item.writeString(field: 2, value: shortcut.rawValue)
                    item.writeUInt32(field: 5, value: 1)
                }
            }
        }
        return K65CommandFrame(
            summary: "侧键快捷功能 -> \(shortcut.rawValue)",
            firmwareSymbol: "XiaomiSystemService.CMD_DISPLAY_ITEMS_SET",
            payload: payload
        )
    }

    // MARK: - 3. Watchface (`type = 4, field 6 = Watchface`, `wear_watch_face.proto`)

    /// 拉取真表全部已安装表盘列表 (`4, 0`)
    static func buildWatchfaceListQuery() -> K65CommandFrame {
        let payload = wrapCommand(type: .watchface, subtype: 0)
        return K65CommandFrame(
            summary: "读取真表已安装表盘列表 (4,0)",
            firmwareSymbol: "XiaomiWatchfaceService.CMD_WATCHFACE_LIST",
            payload: payload
        )
    }

    /// 按真表表盘 ID 秒切物理表盘 (`4, 1`: `f6 = { watchfaceId(f2) = id }`)
    static func buildSetWatchFaceByID(_ watchfaceID: String, displayName: String? = nil) -> K65CommandFrame {
        let payload = wrapCommand(type: .watchface, subtype: 1) { wf in
            wf.writeString(field: 2, value: watchfaceID)
        }
        let label = displayName ?? watchfaceID
        return K65CommandFrame(
            summary: "切换真表表盘 -> \(label) (4,1)",
            firmwareSymbol: "XiaomiWatchfaceService.CMD_WATCHFACE_SET",
            payload: payload
        )
    }

    static func buildSetWatchFace(_ style: WatchFaceStyle) -> K65CommandFrame {
        buildSetWatchFaceByID(style.firmwareWatchfaceID, displayName: style.displayName)
    }

    // MARK: - 4. Notification (`type = 7, field 9 = Notification`, `wear_notification.proto`)

    /// 开启手表收到通知自动亮屏 (`7, 7`)
    static func buildScreenOnNotifications(_ enabled: Bool = true) -> K65CommandFrame {
        let payload = wrapCommand(type: .notification, subtype: 7) { notif in
            notif.writeBool(field: 7, value: enabled)
        }
        return K65CommandFrame(
            summary: "通知自动亮屏 -> \(enabled ? "开启" : "关闭") (7,7)",
            firmwareSymbol: "XiaomiNotificationService.CMD_SCREEN_ON_ON_NOTIFICATIONS_SET",
            payload: payload
        )
    }

    /// 免手机弹窗·直接推送骑行转向震动亮屏卡片到手表 (`7, 0`)
    static func buildDirectWatchNavigationCard(
        id: UInt32 = 9527,
        title: String,
        body: String,
        appName: String = "骑行导航",
        packageName: String = "com.autonavi.minimap",
        date: Date = Date()
    ) -> K65CommandFrame {
        let ts = navTimestampFormatter.string(from: date)
        let safeBody = body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "请注意前方路口转向" : body
        let payload = wrapCommand(type: .notification, subtype: 0) { notif in
            notif.writeMessage(field: 3) { n2 in
                n2.writeMessage(field: 1) { n3 in
                    n3.writeString(field: 1, value: packageName)
                    n3.writeString(field: 2, value: appName)
                    n3.writeString(field: 3, value: title)
                    n3.writeString(field: 4, value: "")
                    n3.writeString(field: 5, value: safeBody)
                    n3.writeString(field: 6, value: ts)
                    n3.writeUInt32(field: 7, value: id)
                }
            }
        }
        return K65CommandFrame(
            summary: "直推手表转向卡片: \(title) (7,0 · 免手机弹窗)",
            firmwareSymbol: "XiaomiNotificationService.CMD_NOTIFICATION_SEND",
            payload: payload
        )
    }

    /// 清除手表上旧的导航转向卡片 (`7, 1`)
    static func buildDismissWatchNavigationCard(
        id: UInt32 = 9527,
        packageName: String = "com.autonavi.minimap"
    ) -> K65CommandFrame {
        let payload = wrapCommand(type: .notification, subtype: 1) { notif in
            notif.writeMessage(field: 4) { dismiss in
                dismiss.writeMessage(field: 1) { nid in
                    nid.writeUInt32(field: 1, value: id)
                    nid.writeString(field: 2, value: packageName)
                }
            }
        }
        return K65CommandFrame(
            summary: "清除手表旧转向卡片 #\(id) (7,1)",
            firmwareSymbol: "XiaomiNotificationService.CMD_NOTIFICATION_DISMISS",
            payload: payload
        )
    }

    static func buildNotificationAppFilter(bundleID: String, allowed: Bool) -> K65CommandFrame {
        let payload = wrapCommand(type: .notification, subtype: 7) { notif in
            notif.writeBool(field: 7, value: true)
        }
        return K65CommandFrame(
            summary: "本地消息白名单规则 \(bundleID) -> \(allowed ? "放行" : "屏蔽")",
            firmwareSymbol: "NotificationRule.Local",
            payload: payload
        )
    }

    // MARK: - 5. Health (`type = 8, field 10 = Health`, `wear_fitness.proto`)

    /// 开启/关闭实时步数 + 卡路里 + 心率流 (`8, 45` 开启 / `8, 46` 关闭，手表回推 `8, 47`)
    static func buildRealTimeStatsEnable(_ enable: Bool = true) -> K65CommandFrame {
        let payload = wrapCommand(type: .health, subtype: enable ? 45 : 46)
        return K65CommandFrame(
            summary: enable ? "开启手表实时步数/热量/心率流 (8,45)" : "关闭实时运动体征流 (8,46)",
            firmwareSymbol: enable ? "XiaomiHealthService.CMD_REALTIME_STATS_START" : "XiaomiHealthService.CMD_REALTIME_STATS_STOP",
            payload: payload
        )
    }

    /// 触发今日运动健康记录同步 (`8, 1`: `f10 = { activitySyncRequestToday(f5) = { unknown1(f1) = 1 } }`)
    static func buildActivityFetchToday(forceFull: Bool = true) -> K65CommandFrame {
        let payload = wrapCommand(type: .health, subtype: 1) { health in
            health.writeMessage(field: 5) { req in
                req.writeUInt32(field: 1, value: forceFull ? 1 : 0)
            }
        }
        return K65CommandFrame(
            summary: "请求今日运动健康数据同步 (8,1)",
            firmwareSymbol: "XiaomiHealthService.CMD_ACTIVITY_FETCH_TODAY",
            payload: payload
        )
    }

    static func buildFitnessSyncRequest() -> K65CommandFrame {
        buildActivityFetchToday(forceFull: true)
    }

    /// 同步个人体能档案校准 VO2max 与卡路里 (`8, 0`: `Health.userInfo(f1)`)
    static func buildUserProfileSync(_ profile: UserBodyProfile) -> K65CommandFrame {
        let currentYear = Calendar.current.component(.year, from: Date())
        let age = max(12, min(90, currentYear - profile.birthYear))
        let maxHR = UInt32(max(120, min(210, age <= 40 ? (220 - age) : Int((207.0 - 0.7 * Double(age)).rounded()))))
        let birthday = UInt32(profile.birthYear * 10000 + 101)

        let payload = wrapCommand(type: .health, subtype: 0) { health in
            health.writeMessage(field: 1) { u in
                u.writeUInt32(field: 1, value: UInt32(max(100, profile.heightCm)))
                u.writeFloat(field: 2, value: Float(profile.weightKg))
                u.writeUInt32(field: 3, value: birthday)
                u.writeUInt32(field: 4, value: profile.isMale ? 1 : 2)
                u.writeUInt32(field: 5, value: maxHR)
                u.writeUInt32(field: 6, value: 350)
                u.writeUInt32(field: 7, value: 8000)
                u.writeUInt32(field: 9, value: 12)
                u.writeUInt32(field: 11, value: 30)
            }
        }
        return K65CommandFrame(
            summary: "同步体能档案 \(profile.heightCm)cm/\(Int(profile.weightKg.rounded()))kg (8,0)",
            firmwareSymbol: "XiaomiHealthService.CMD_SET_USER_INFO",
            payload: payload
        )
    }

    /// 同步心率监测与高心率预警 (`8, 11`: `Health.heartRate(f8)`)
    static func buildHealthMonitorSync(settings: WatchSettings) -> K65CommandFrame {
        let payload = wrapCommand(type: .health, subtype: 11) { health in
            health.writeMessage(field: 8) { hr in
                hr.writeBool(field: 1, value: !settings.continuousHREnabled) // disabled = !enabled
                hr.writeUInt32(field: 2, value: 0) // 0 = smart continuous
                hr.writeBool(field: 3, value: settings.continuousHREnabled)
                hr.writeUInt32(field: 4, value: UInt32(settings.highHeartRateAlertBPM))
                hr.writeMessage(field: 5) { adv in
                    adv.writeBool(field: 1, value: true)
                }
                hr.writeUInt32(field: 7, value: 1)
                hr.writeMessage(field: 8) { low in
                    low.writeBool(field: 1, value: false)
                    low.writeUInt32(field: 2, value: 45)
                }
                hr.writeUInt32(field: 9, value: 1)
            }
        }
        return K65CommandFrame(
            summary: "同步心率监测与预警 \(settings.highHeartRateAlertBPM)bpm (8,11)",
            firmwareSymbol: "XiaomiHealthService.CMD_CONFIG_HEART_RATE_SET",
            payload: payload
        )
    }

    static func buildSpo2MonitorSync(enabled: Bool) -> K65CommandFrame {
        let payload = wrapCommand(type: .health, subtype: 9) { health in
            health.writeMessage(field: 7) { spo2 in
                spo2.writeUInt32(field: 1, value: 1)
                spo2.writeUInt32(field: 2, value: enabled ? 2 : 0)
                spo2.writeMessage(field: 4) { low in
                    low.writeBool(field: 1, value: false)
                    low.writeUInt32(field: 2, value: 90)
                }
            }
        }
        return K65CommandFrame(
            summary: "同步血氧监测 -> \(enabled ? "开启" : "关闭") (8,9)",
            firmwareSymbol: "XiaomiHealthService.CMD_CONFIG_SPO2_SET",
            payload: payload
        )
    }

    static func buildStressMonitorSync(enabled: Bool, highAlert: Bool) -> K65CommandFrame {
        let payload = wrapCommand(type: .health, subtype: 15) { health in
            health.writeMessage(field: 10) { stress in
                stress.writeBool(field: 1, value: enabled)
                stress.writeMessage(field: 2) { relax in
                    relax.writeBool(field: 1, value: highAlert)
                    relax.writeUInt32(field: 2, value: 0)
                }
            }
        }
        return K65CommandFrame(
            summary: "同步全天压力监测 -> \(enabled ? "开启" : "关闭") (8,15)",
            firmwareSymbol: "XiaomiHealthService.CMD_CONFIG_STRESS_SET",
            payload: payload
        )
    }

    static func buildStandingMonitorSync(enabled: Bool) -> K65CommandFrame {
        let payload = wrapCommand(type: .health, subtype: 13) { health in
            health.writeMessage(field: 9) { sr in
                sr.writeBool(field: 1, value: enabled)
                sr.writeMessage(field: 2) { hm in hm.writeUInt32(field: 1, value: 8); hm.writeUInt32(field: 2, value: 0) }
                sr.writeMessage(field: 3) { hm in hm.writeUInt32(field: 1, value: 22); hm.writeUInt32(field: 2, value: 0) }
                sr.writeBool(field: 4, value: false)
                sr.writeMessage(field: 6) { hm in hm.writeUInt32(field: 1, value: 12); hm.writeUInt32(field: 2, value: 0) }
                sr.writeMessage(field: 7) { hm in hm.writeUInt32(field: 1, value: 14); hm.writeUInt32(field: 2, value: 0) }
            }
        }
        return K65CommandFrame(
            summary: "同步久坐站立提醒 -> \(enabled ? "开启" : "关闭") (8,13)",
            firmwareSymbol: "XiaomiHealthService.CMD_CONFIG_STANDING_REMINDER_SET",
            payload: payload
        )
    }

    // MARK: - 6. Weather (`type = 10, field 12 = Weather`, `wear_weather.proto`)

    static func buildWeatherPush(_ weather: WeatherSnapshot) -> K65CommandFrame {
        let rawISO = weatherISOFormatter.string(from: weather.updatedAt)
        let isoWithColon: String = {
            guard rawISO.count >= 22 else { return rawISO }
            let idx = rawISO.index(rawISO.endIndex, offsetBy: -2)
            return String(rawISO[..<idx]) + ":" + String(rawISO[idx...])
        }()
        let locKey = "accu:\(abs(weather.cityName.hashValue) % 1_000_000)"
        let tempInt = Int32(weather.temperatureC.rounded())
        let uvInt = Int32((weather.uvIndexMax ?? 3.0).rounded())
        let cond = mapWMOToXiaomiCondition(weather.weatherCode)

        let payload = wrapCommand(type: .weather, subtype: 0) { w in
            w.writeMessage(field: 1) { current in
                current.writeMessage(field: 1) { meta in
                    meta.writeString(field: 1, value: isoWithColon)
                    meta.writeString(field: 2, value: weather.cityName)
                    meta.writeString(field: 3, value: weather.cityName)
                    meta.writeString(field: 4, value: locKey)
                    meta.writeBool(field: 5, value: true)
                }
                current.writeUInt32(field: 2, value: cond)
                current.writeMessage(field: 3) { unitVal in
                    unitVal.writeString(field: 1, value: "℃")
                    unitVal.writeSint32(field: 2, value: tempInt)
                }
                current.writeMessage(field: 4) { unitVal in
                    unitVal.writeString(field: 1, value: "%")
                    unitVal.writeSint32(field: 2, value: Int32(weather.precipProbability ?? 45))
                }
                current.writeMessage(field: 5) { unitVal in
                    unitVal.writeString(field: 1, value: "0")
                    unitVal.writeSint32(field: 2, value: 2)
                }
                current.writeMessage(field: 6) { unitVal in
                    unitVal.writeString(field: 1, value: "")
                    unitVal.writeSint32(field: 2, value: uvInt)
                }
                current.writeMessage(field: 7) { unitVal in
                    unitVal.writeString(field: 1, value: "优")
                    unitVal.writeSint32(field: 2, value: 35)
                }
                current.writeMessage(field: 8) { _ in }
                current.writeFloat(field: 9, value: Float(weather.pressureHPa * 100.0))
            }
        }
        return K65CommandFrame(
            summary: "推送实时天气 \(weather.cityName) \(tempInt)℃ (10,0)",
            firmwareSymbol: "XiaomiWeatherService.CMD_SET_CURRENT_WEATHER",
            payload: payload
        )
    }

    private static func mapWMOToXiaomiCondition(_ wmo: Int) -> UInt32 {
        switch wmo {
        case 0: return 0           // 晴
        case 1, 2: return 1        // 多云
        case 3: return 2           // 阴
        case 45, 48: return 18     // 雾
        case 51...67: return 7     // 雨
        case 71...77, 85, 86: return 14 // 雪
        case 80...82: return 3     // 阵雨
        case 95...99: return 4     // 雷阵雨
        default: return 1
        }
    }

    // MARK: - 7. Calendar (`type = 12, field 14 = Calendar`, `wear_calendar.proto`)

    static func buildCalendarSync(events: [CalendarEventItem]) -> K65CommandFrame {
        let payload = wrapCommand(type: .calendar, subtype: 1) { cal in
            cal.writeMessage(field: 2) { list in
                for ev in events.prefix(15) {
                    list.writeMessage(field: 1) { item in
                        item.writeString(field: 1, value: String(ev.title.prefix(48)))
                        item.writeString(field: 2, value: "")
                        item.writeString(field: 3, value: String((ev.location ?? "").prefix(36)))
                        item.writeUInt32(field: 4, value: UInt32(max(0, Int(ev.startDate.timeIntervalSince1970))))
                        item.writeUInt32(field: 5, value: UInt32(max(0, Int(ev.endDate.timeIntervalSince1970))))
                        item.writeBool(field: 6, value: false)
                        item.writeUInt32(field: 7, value: 15)
                    }
                }
                list.writeBool(field: 2, value: false)
            }
        }
        return K65CommandFrame(
            summary: "同步 \(events.count) 条真实系统日历日程 (12,1)",
            firmwareSymbol: "XiaomiCalendarService.CMD_CALENDAR_SET",
            payload: payload
        )
    }

    // MARK: - 8. Alarms (`type = 17, field 19 = Schedule`, `wear_clock.proto`)

    static func buildAlarmUpdate(_ alarm: WatchAlarm) -> K65CommandFrame {
        let alarmID = UInt32(max(1, alarm.firmwareIndex))
        let repeatMode: UInt32 = {
            if alarm.repeatMask == 0 { return 0 }
            if alarm.repeatMask == 0x7F { return 1 }
            return 5
        }()

        let payload = wrapCommand(type: .schedule, subtype: 3) { sched in
            sched.writeMessage(field: 3) { edit in
                edit.writeUInt32(field: 1, value: alarmID)
                edit.writeMessage(field: 2) { details in
                    details.writeMessage(field: 2) { hm in
                        hm.writeUInt32(field: 1, value: UInt32(alarm.hour))
                        hm.writeUInt32(field: 2, value: UInt32(alarm.minute))
                    }
                    details.writeUInt32(field: 3, value: repeatMode)
                    details.writeUInt32(field: 4, value: UInt32(alarm.repeatMask))
                    details.writeBool(field: 5, value: alarm.isEnabled)
                    details.writeUInt32(field: 7, value: 2)
                }
            }
        }
        return K65CommandFrame(
            summary: "同步闹钟 #\(alarmID) \(alarm.formattedTime) (17,3)",
            firmwareSymbol: "XiaomiScheduleService.editAlarm",
            payload: payload
        )
    }

    static func buildAlarmDelete(_ alarm: WatchAlarm) -> K65CommandFrame {
        let alarmID = UInt32(max(1, alarm.firmwareIndex))
        let payload = wrapCommand(type: .schedule, subtype: 4) { sched in
            sched.writeMessage(field: 5) { del in
                del.writeUInt32(field: 1, value: alarmID)
            }
        }
        return K65CommandFrame(
            summary: "删除闹钟 #\(alarmID) \(alarm.formattedTime) (17,4)",
            firmwareSymbol: "XiaomiScheduleService.deleteAlarm",
            payload: payload
        )
    }

    // MARK: - 9. Incoming Command Parser (`parseIncomingCommand`)

    static func parseIncomingCommand(_ plainData: Data) -> XiaomiParsedEvent {
        let fields = ProtobufReader.parseFields(from: plainData)
        guard let cmdType = fields.int(1) else {
            return .other(type: -1, subtype: -1, status: nil, summary: describeIncomingPacket(plainData))
        }
        let subtype = fields.int(2) ?? 0
        let status = fields.int(100)

        switch (cmdType, subtype) {
        // 1. Auth
        case (1, 26):
            if let auth = fields.nested(3),
               let deviceVerify = auth.nested(31),
               let watchNonce = deviceVerify.bytes(1),
               let watchHmac = deviceVerify.bytes(2) {
                return .authWatchNonce(watchNonce: watchNonce, watchHmac: watchHmac)
            }
        case (1, 27), (1, 5):
            let authStatus = fields.nested(3)?.int(8) ?? status
            return .authConfirmed(status: authStatus)

        // 2. System
        case (2, 1):
            if let sys = fields.nested(4),
               let power = sys.nested(2),
               let battery = power.nested(1),
               let level = battery.int(1) {
                let rawState = battery.int(2)
                let charging: Bool? = rawState.map { $0 == 1 }
                return .battery(level: max(0, min(100, level)), isCharging: charging)
            }
        case (2, 2):
            if let sys = fields.nested(4),
               let info = sys.nested(3) {
                let sn = info.string(1) ?? ""
                let fw = info.string(2) ?? ""
                let model = info.string(4) ?? ""
                return .deviceInfo(serial: sn, firmware: fw, model: model)
            }
        case (2, 17):
            let findVal = fields.nested(4)?.int(5) ?? 0
            return .findPhoneRequest(start: findVal == 0)
        case (2, 78):
            if let sys = fields.nested(4),
               let state = sys.nested(48) {
                let isCharging = state.bool(1) ?? false
                let batteryLevel = state.int(2)
                let isWorn = state.bool(3) ?? true
                let isAsleep = state.bool(4) ?? false
                return .basicDeviceState(
                    isCharging: isCharging,
                    batteryLevel: batteryLevel,
                    isWorn: isWorn,
                    isAsleep: isAsleep
                )
            }
        case (2, 79):
            if let sys = fields.nested(4),
               let state = sys.nested(49) {
                return .deviceStateChanged(
                    chargingState: state.int(1),
                    wearingState: state.int(2),
                    sleepState: state.int(3)
                )
            }

        // 4. Watchface
        case (4, 0):
            if let wfContainer = fields.nested(6) {
                let rawItems = wfContainer.nested(1)?.allNested(1) ?? []
                let items: [InstalledWatchfaceItem] = rawItems.compactMap { entry in
                    guard let id = entry.string(1), !id.isEmpty else { return nil }
                    let name = entry.string(2) ?? ""
                    let active = entry.bool(3) ?? false
                    let canDelete = entry.bool(4) ?? false
                    return InstalledWatchfaceItem(id: id, name: name, isActive: active, canDelete: canDelete)
                }
                return .watchfaceList(items)
            }
            return .watchfaceList([])
        case (4, 1):
            let ack = fields.nested(6)?.int(4) ?? 1
            return .watchfaceSetAck(ack: ack)

        // 7. Notification Icon Query (静默忽略，手表自动使用内置图标)
        case (7, 15), (7, 16):
            let pkg = fields.nested(9)?.nested(16)?.string(1) ?? ""
            return .ignoredNotificationIconQuery(packageName: pkg)

        // 8. Health Realtime Stream & Live Workout Stats
        case (8, 47):
            if let health = fields.nested(10),
               let rt = health.nested(39) {
                return .realTimeStats(
                    steps: rt.int(1),
                    calories: rt.int(2),
                    heartRate: rt.int(4),
                    standingHours: rt.int(6),
                    distanceMeters: nil
                )
            }
        case (8, 50):
            if let health = fields.nested(10),
               let ws = health.nested(42) {
                return .realTimeStats(
                    steps: ws.int(3),
                    calories: ws.int(2),
                    heartRate: ws.int(1),
                    standingHours: nil,
                    distanceMeters: ws.int(4)
                )
            }

        default:
            break
        }

        return .other(
            type: cmdType,
            subtype: subtype,
            status: status,
            summary: describeIncomingPacket(plainData)
        )
    }

    // MARK: - BLE Broadcast & String Sanitization Helpers

    /// 解析 K65 广播 ServiceData[0xFE95] MiBeacon 帧（实证：10 59 67 14 27 b8 1c 39 f3 27 44）
    static func parseMiBeaconFE95(_ data: Data) -> (productID: UInt16?, macAddress: String?) {
        let bytes = Array(data)
        guard bytes.count >= 4 else { return (nil, nil) }
        let frameCtrl = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        let pid = UInt16(bytes[2]) | (UInt16(bytes[3]) << 8)
        var mac: String? = nil
        let hasMAC = (frameCtrl & 0x0010) != 0
        if hasMAC && bytes.count >= 11 {
            let macBytes = bytes[5..<11].reversed()
            mac = macBytes.map { String(format: "%02X", $0) }.joined(separator: ":")
        }
        return (pid, mac)
    }

    /// 过滤 0x180A/0x2A25 SN 尾部 Apollo3 SRAM (0x100be8f4) + FreeRTOS 0xA5 栈泄漏字节
    static func sanitizeDeviceInfoString(_ data: Data, maxLength: Int = 32) -> String {
        var cleanBytes: [UInt8] = []
        cleanBytes.reserveCapacity(min(data.count, maxLength))
        for b in data {
            if cleanBytes.count >= maxLength { break }
            if b < 0x20 || b > 0x7E { break }
            cleanBytes.append(b)
        }
        return (String(bytes: cleanBytes, encoding: .ascii) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func describeIncomingPacket(_ data: Data) -> String {
        let fields = ProtobufReader.parseFields(from: data)
        let hexPreview = data.prefix(48).hexString + (data.count > 48 ? "…" : "")
        if fields.isEmpty {
            return "RAW(\(data.count)B): \(hexPreview)"
        }
        let summary = fields.prefix(8).map { f -> String in
            if let v = f.varintValue { return "f\(f.fieldNumber)=\(v)" }
            if let b = f.bytesValue { return "f\(f.fieldNumber)=[\(b.count)B]" }
            return "f\(f.fieldNumber)"
        }.joined(separator: ", ")
        return "PB(\(data.count)B): {\(summary)} | hex=\(hexPreview)"
    }
}
