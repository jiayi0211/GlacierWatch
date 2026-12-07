import Foundation
import CoreBluetooth
import CryptoKit

/// Redmi Watch 2 (`midr.watch.k65`, 固件 v1.2.253) `XiaomiBleProtocolV1` + 官方 `wear_*.proto` 字节级协议层
/// 严格对齐真机 C `nanopb` 固件 `required` 字段与外层字段号：
/// - `f1 = type`, `f2 = id/subtype`, `f100 = error_code/status`
/// - `f3 = Account (type=1)`
/// - `f4 = System (type=2)`
/// - `f6 = WatchFace (type=4)`
/// - `f9 = Notification (type=7)`
/// - `f10 = Fitness/Health (type=8)`
/// - `f12 = Weather (type=10)`
/// - `f14 = Calendar (type=12)`
/// - `f19 = Clock/Schedule (type=17)`
/// - `f20 = Media/Music (type=18)`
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
    case auth         = 1   // Command.account = f3
    case system       = 2   // Command.system = f4
    case watchface    = 4   // Command.watch_face = f6
    case notification = 7   // Command.notification = f9
    case health       = 8   // Command.fitness = f10
    case weather      = 10  // Command.weather = f12
    case calendar     = 12  // Command.calendar = f14
    case schedule     = 17  // Command.clock = f19
    case music        = 18  // Command.media = f20
    case dataUpload   = 22  // Command.dataUpload / mass = f24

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
        case .dataUpload:   return 24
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
    case watchfaceDeleteAck(ack: Int)
    case watchfacePrepareResponse(status: Int, expectedSliceLength: Int?)
    case watchfaceInstallResult(id: String, code: Int)
    case dataUploadAck(errno: Int, resumePosition: Int, chunkSize: Int)
    case quietModeStatus(enabled: Bool, mode: Int, status: Int?)
    case alarmList([WatchAlarm])
    case alarmActionAck(subtype: Int, ackId: Int?, status: Int?)
    case realTimeStats(steps: Int?, calories: Int?, heartRate: Int?, standingHours: Int?, distanceMeters: Int?, isWorkoutScope: Bool)
    case activityFileList(subtype: Int, ids: [WatchFileID], status: Int?, isMalformed: Bool)
    case activityFileRequestAck(status: Int?)
    case findPhoneRequest(start: Bool)
    case callControlFromWatch(subtype: Int)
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

    // MARK: - Outer WearPacket Envelope (`wear.proto`)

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

    /// Step 1 (`1, 26`, 明文): `Account { auth_app_verify(f30) = { app_random(f1) = phoneNonce16B } }`
    static func buildAuthAppVerify(phoneNonce: Data) -> K65CommandFrame {
        let payload = wrapCommand(type: .auth, subtype: 26) { account in
            account.writeMessage(field: 30) { appVerify in
                appVerify.writeBytes(field: 1, value: phoneNonce)
            }
        }
        return K65CommandFrame(
            summary: "miwear-auth Step1 AppVerify (1,26 · 16B Nonce)",
            firmwareSymbol: "Account.AUTH_VERIFY",
            payload: payload,
            requiresEncryption: false
        )
    }

    /// Step 2 (`1, 27`, 明文外层 + `index=0` 加密 `CompanionDevice`):
    /// 对齐官方 `wear_account.proto`：声明 `app_capability = 0xFFFFFFFF` 全能力位以确保通知/表盘/震动控制全开
    static func buildAuthAppConfirm(
        keys: XiaomiCrypto.SessionKeys,
        phoneNonce: Data,
        watchNonce: Data
    ) -> K65CommandFrame? {
        var companion = ProtobufWriter()
        companion.writeUInt32(field: 1, value: 0)           // ANDROID(0) 模式使手表开启完整 BLE 通知/卡片直推能力
        companion.writeFloat(field: 2, value: 18.0)         // system_version
        companion.writeString(field: 3, value: "iPhone")    // device_name
        companion.writeUInt32(field: 4, value: 0xFFFF_FFFF) // app_capability 全能力位开启
        companion.writeString(field: 5, value: "CN")        // region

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
            firmwareSymbol: "Account.AUTH_CONFIRM",
            payload: payload,
            requiresEncryption: false
        )
    }

    // MARK: - 2. System (`type = 2, field 4 = System`, `wear_system.proto`)

    static func buildBatteryQuery() -> K65CommandFrame {
        let payload = wrapCommand(type: .system, subtype: 1)
        return K65CommandFrame(
            summary: "查询实时电量与充电状态 (2,1)",
            firmwareSymbol: "System.GET_DEVICE_STATUS",
            payload: payload
        )
    }

    static func buildDeviceInfoQuery() -> K65CommandFrame {
        let payload = wrapCommand(type: .system, subtype: 2)
        return K65CommandFrame(
            summary: "查询真实固件版本与序列号 (2,2)",
            firmwareSymbol: "System.GET_DEVICE_INFO",
            payload: payload
        )
    }

    /// 注意：经 K65 v1.2.253 (`0x0013f928` / `0x001dff85`) 实证，K65 固件不支持 `(2,78)`（返回 err 1），常规电量请使用 `(2,1)` `buildBatteryQuery()`
    static func buildBasicDeviceStateQuery() -> K65CommandFrame {
        let payload = wrapCommand(type: .system, subtype: 78)
        return K65CommandFrame(
            summary: "查询佩戴/充电/电量状态 (2,78)",
            firmwareSymbol: "System.GET_BASIC_STATUS",
            payload: payload
        )
    }

    static func buildDeviceStatusQuery() -> K65CommandFrame {
        buildBasicDeviceStateQuery()
    }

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
            firmwareSymbol: "System.SET_SYSTEM_TIME",
            payload: payload
        )
    }

    /// 标准寻表指令 (`2, 18`: `find_mode(f5) = 0` 开始，`1` 停止)
    static func buildFindWatch(ring: Bool = true) -> K65CommandFrame {
        let payload = wrapCommand(type: .system, subtype: 18) { sys in
            sys.writeUInt32(field: 5, value: ring ? 0 : 1)
        }
        return K65CommandFrame(
            summary: ring ? "发送标准寻表指令 (2,18 · start=0)" : "停止寻表指令 (2,18 · stop=1)",
            firmwareSymbol: "System.FIND_WEAR",
            payload: payload
        )
    }

    /// 硬件马达直接脉冲测试 (`2, 59`: `System.TEST_VIBRATOR`, `f4.f41 VibratorEffect`)
    /// 注意：经 K65 v1.2.253 (`0x001dff85` / `0x0013f928`) 实证，K65 `System_fields` 不含 `f41` 且拒收 `(2,59)` (err 1)；K65 震动唤醒请改用 `(7,0)` 通知/来电卡片
    static func buildDirectMotorVibrationBurst() -> K65CommandFrame {
        let pulses: [(on: Bool, ms: UInt32, strength: UInt32)] = [
            (true, 450, 2),
            (false, 140, 0),
            (true, 450, 2),
            (false, 140, 0),
            (true, 550, 2),
            (false, 140, 0),
            (true, 550, 2)
        ]
        let payload = wrapCommand(type: .system, subtype: 59) { sys in
            sys.writeMessage(field: 41) { effect in
                for seg in pulses {
                    effect.writeMessage(field: 1) { s in
                        s.writeBool(field: 1, value: seg.on)
                        s.writeUInt32(field: 2, value: seg.ms)
                        if seg.on {
                            s.writeUInt32(field: 3, value: seg.strength)
                        }
                    }
                }
            }
        }
        return K65CommandFrame(
            summary: "直驱手表线性马达 4 连强震脉冲 (2,59)",
            firmwareSymbol: "System.TEST_VIBRATOR",
            payload: payload
        )
    }

    /// 骑行路口转向专用双短震脉冲 (`2, 59`: `System.TEST_VIBRATOR`)，配合 `(7,0)` 转向卡片提供清晰物理震感
    static func buildNavigationMotorPulse() -> K65CommandFrame {
        let pulses: [(on: Bool, ms: UInt32, strength: UInt32)] = [
            (true, 240, 2),
            (false, 90, 0),
            (true, 280, 2)
        ]
        let payload = wrapCommand(type: .system, subtype: 59) { sys in
            sys.writeMessage(field: 41) { effect in
                for seg in pulses {
                    effect.writeMessage(field: 1) { s in
                        s.writeBool(field: 1, value: seg.on)
                        s.writeUInt32(field: 2, value: seg.ms)
                        if seg.on {
                            s.writeUInt32(field: 3, value: seg.strength)
                        }
                    }
                }
            }
        }
        return K65CommandFrame(
            summary: "骑行转向双短震脉冲提醒 (2,59)",
            firmwareSymbol: "System.TEST_VIBRATOR",
            payload: payload
        )
    }

    /// 读取手表当前勿扰模式真实状态 (`2, 22`: `System.GET_QUIET_MODE`, 含 `f4={}` 空载体)
    static func buildQuietModeQuery() -> K65CommandFrame {
        let payload = wrapCommand(type: .system, subtype: 22) { _ in }
        return K65CommandFrame(
            summary: "读取手表勿扰状态 (2,22)",
            firmwareSymbol: "System.GET_QUIET_MODE",
            payload: payload
        )
    }

    /// 勿扰模式 (`2, 23`: `timing_setting(f11)` 补全 `timing_mode + start_time + end_time + repeat_days + timestamp`)
    static func buildQuietMode(enabled: Bool) -> K65CommandFrame {
        let nowSec = UInt32(max(0, Int(Date().timeIntervalSince1970)))
        let payload = wrapCommand(type: .system, subtype: 23) { sys in
            sys.writeMessage(field: 11) { dnd in
                dnd.writeUInt32(field: 1, value: enabled ? 0 : 2) // 0=ALL_DAY_ON, 2=ALL_DAY_OFF
                dnd.writeMessage(field: 2) { start in
                    start.writeUInt32(field: 1, value: 22)
                    start.writeUInt32(field: 2, value: 0)
                }
                dnd.writeMessage(field: 3) { end in
                    end.writeUInt32(field: 1, value: 7)
                    end.writeUInt32(field: 2, value: 0)
                }
                dnd.writeUInt32(field: 4, value: 0x7F)
                dnd.writeUInt32(field: 5, value: nowSec)
            }
        }
        return K65CommandFrame(
            summary: "手表勿扰模式 -> \(enabled ? "全天开启(0)" : "关闭(2)") (2,23)",
            firmwareSymbol: "System.SET_QUIET_MODE",
            payload: payload
        )
    }

    /// 勿扰手机同步开关 (`2, 15`: `SystemSetting.dnd_mode(f2)`)
    /// 注意：经 K65 v1.2.253 (`0x001dff85` / `0x0013f928`) 实证，K65 不含 `f35` 且拒收 `(2,15)` (err 1)
    static func buildDNDSyncWithPhone(_ enabled: Bool) -> K65CommandFrame {
        let payload = wrapCommand(type: .system, subtype: 15) { sys in
            sys.writeMessage(field: 35) { setting in
                setting.writeMessage(field: 2) { dndSync in
                    dndSync.writeBool(field: 1, value: enabled)
                }
            }
        }
        return K65CommandFrame(
            summary: "同步勿扰状态开关 -> \(enabled ? "开启" : "关闭") (2,15)",
            firmwareSymbol: "System.SET_DND_SYNC",
            payload: payload
        )
    }

    /// 抬腕亮屏 (`2, 25`: `wrist_screen(f7) = { timing_mode(f1) = 0 全天开启 / 2 关闭, sensitivity(f4) = 2 高灵敏 }`)
    static func buildWristScreen(enabled: Bool) -> K65CommandFrame {
        let payload = wrapCommand(type: .system, subtype: 25) { sys in
            sys.writeMessage(field: 7) { rtw in
                rtw.writeUInt32(field: 1, value: enabled ? 0 : 2)
                rtw.writeUInt32(field: 4, value: 2)
            }
        }
        return K65CommandFrame(
            summary: "抬腕亮屏 -> \(enabled ? "开启(0)" : "关闭(2)") (2,25)",
            firmwareSymbol: "System.SET_WRIST_SCREEN",
            payload: payload
        )
    }

    /// 解锁全天候亮屏震动通知 (`2, 15`: `SystemSetting.NotificationSetting`)
    /// 注意：经 K65 v1.2.253 (`0x001dff85` / `0x0013f928`) 实证，K65 不含 `f35` 且拒收 `(2,15)` (err 1)；K65 通知自动亮屏请使用 `(7,7)` `buildScreenOnNotifications(true)`
    static func buildUnlockWatchNotificationSettings() -> K65CommandFrame {
        let payload = wrapCommand(type: .system, subtype: 15) { sys in
            sys.writeMessage(field: 35) { miscSet in
                miscSet.writeMessage(field: 1) { notifSettings in
                    notifSettings.writeUInt32(field: 1, value: 1) // auto_screen = ON (1)
                    notifSettings.writeUInt32(field: 2, value: 2) // only_lockscreen = OFF (2)
                    notifSettings.writeUInt32(field: 3, value: 2) // only_wear = OFF (2)
                }
            }
        }
        return K65CommandFrame(
            summary: "开启不锁屏+未紧贴手腕也亮屏震动通知 (2,15)",
            firmwareSymbol: "System.SET_SYSTEM_SETTING",
            payload: payload
        )
    }

    static func buildRemoteCameraTrigger(enabled: Bool = true) -> K65CommandFrame {
        let payload = wrapCommand(type: .system, subtype: 8) { sys in
            sys.writeMessage(field: 15) { cam in
                cam.writeBool(field: 1, value: enabled)
            }
        }
        return K65CommandFrame(
            summary: "表端遥控拍照快门 -> \(enabled ? "开启" : "关闭") (2,8)",
            firmwareSymbol: "System.SET_HID_STATUS",
            payload: payload
        )
    }

    /// 侧键快捷功能 (`2, 32`: K65 v1.2.253 `System.f12` `0x001dff49` & `ds_get_support_down_button_list` `0x00096728` 实证对齐)
    /// K65 原厂仅支持 `{type=2, sub_type=16}`（运动列表）与 `{type=3, sub_type=<sport_id>}`，严禁下发无效 `sub_type=1..5` 写入 NVRAM
    static func buildSideButtonShortcut(_ shortcut: SideButtonShortcut) -> K65CommandFrame {
        let k65Type: UInt32 = 2
        let k65SubType: UInt32 = 16 // Workout list (`0x00096728` / `0x0009bc68`)
        let payload = wrapCommand(type: .system, subtype: 32) { sys in
            sys.writeMessage(field: 12) { sc in
                sc.writeUInt32(field: 1, value: k65Type)
                sc.writeUInt32(field: 2, value: k65SubType)
            }
        }
        let label = shortcut == .workout ? "运动列表" : "\(shortcut.rawValue)(K65映射运动列表)"
        return K65CommandFrame(
            summary: "侧键快捷功能 -> \(label) (2,32 type=\(k65Type),sub=\(k65SubType))",
            firmwareSymbol: "System.SET_SHORTCUT_1",
            payload: payload
        )
    }

    // MARK: - 3. WatchFace (`type = 4, field 6 = WatchFace`, `wear_watch_face.proto`)

    /// 拉取真表全部已安装表盘列表 (`4, 0`)：
    /// 关键修复：必须带空 `watch_face(f6) = {}` (`32 00`)，对齐官方 `OronBox` `WatchFace()`，
    /// 使 K65 C `nanopb` `pkt->which_payload == WearPacket_watch_face_tag (6)`！
    static func buildWatchfaceListQuery() -> K65CommandFrame {
        let payload = wrapCommand(type: .watchface, subtype: 0) { _ in }
        return K65CommandFrame(
            summary: "读取真表已安装表盘列表 (4,0 · 含 f6 空载体)",
            firmwareSymbol: "WatchFace.GET_INSTALLED_LIST",
            payload: payload
        )
    }

    /// 按真表表盘 ID 秒切物理表盘 (`4, 1`: `f6 = { id(f2) = watchfaceID }`)
    static func buildSetWatchFaceByID(_ watchfaceID: String, displayName: String? = nil) -> K65CommandFrame {
        let payload = wrapCommand(type: .watchface, subtype: 1) { wf in
            wf.writeString(field: 2, value: watchfaceID)
        }
        let label = displayName ?? watchfaceID
        return K65CommandFrame(
            summary: "切换真表表盘 -> \(label) [id=\(watchfaceID)] (4,1)",
            firmwareSymbol: "WatchFace.SET_WATCH_FACE",
            payload: payload
        )
    }

    static func buildSetWatchFace(_ style: WatchFaceStyle) -> K65CommandFrame {
        buildSetWatchFaceByID(style.firmwareWatchfaceID, displayName: style.displayName)
    }

    /// 删除用户已安装的第三方表盘 (`4, 2`: `f6 = { id(f2) = watchfaceID }`)
    static func buildWatchfaceDelete(_ watchfaceID: String, displayName: String? = nil) -> K65CommandFrame {
        let payload = wrapCommand(type: .watchface, subtype: 2) { wf in
            wf.writeString(field: 2, value: watchfaceID)
        }
        let label = displayName ?? watchfaceID
        return K65CommandFrame(
            summary: "删除用户表盘 -> \(label) [id=\(watchfaceID)] (4,2)",
            firmwareSymbol: "WatchFace.REMOVE_WATCH_FACE",
            payload: payload
        )
    }

    /// 发起自定义 `.bin` 表盘安装准备 (`4, 4`: `f6.f6 = PrepareInfo { id, size, version_code=65536 }`)
    static func buildWatchfaceInstallPrepare(id: String, size: Int) -> K65CommandFrame {
        let payload = wrapCommand(type: .watchface, subtype: 4) { wf in
            wf.writeMessage(field: 6) { info in
                info.writeString(field: 1, value: id)
                info.writeUInt32(field: 2, value: UInt32(max(0, size)))
                info.writeVarint(field: 3, value: 65536)
            }
        }
        return K65CommandFrame(
            summary: "准备刷入自定义表盘 [id=\(id), \(size)B] (4,4)",
            firmwareSymbol: "WatchFace.PREPARE_INSTALL_WATCH_FACE",
            payload: payload
        )
    }

    /// 发起大文件上传通道握手 (`22, 0`: `DataUpload.dataUploadRequest(f1)`, `type = 16` 为表盘)
    /// 注意：经 K65 v1.2.253 (`0x0013ee22` / `0x0013d86c`) 实证，K65 `WearPacket` 无 `f24` 且拒收 `type>18` (err 1)，`(4,4)` 返回 `status=0` 后直接通过 `0x0055` 发送 MLL 分块即可
    static func buildDataUploadStart(type: UInt8 = 16, md5: Data, size: Int) -> K65CommandFrame {
        let payload = wrapCommand(type: .dataUpload, subtype: 0) { du in
            du.writeMessage(field: 1) { req in
                req.writeUInt32(field: 1, value: UInt32(type))
                req.writeBytes(field: 2, value: md5)
                req.writeUInt32(field: 3, value: UInt32(max(0, size)))
            }
        }
        return K65CommandFrame(
            summary: "启动 0055 表盘数据上传 (22,0 · \(size)B)",
            firmwareSymbol: "DataUpload.CMD_UPLOAD_START",
            payload: payload
        )
    }

    /// 解析小米/红米 `.bin` 表盘文件头（对齐 Gadgetbridge `XiaomiFWHelper.parseAsWatchface`）
    static func parseWatchfaceBinary(_ data: Data, fallbackName: String) -> (id: String, name: String)? {
        let bytes = [UInt8](data)
        guard bytes.count >= 0x80 else { return nil }
        guard bytes[0] == 0x5A && bytes[1] == 0xA5 else { return nil }

        func readCString(at offset: Int, maxLen: Int) -> String {
            guard offset < bytes.count else { return "" }
            var slice: [UInt8] = []
            let limit = min(bytes.count, offset + maxLen)
            for i in offset..<limit {
                let b = bytes[i]
                if b == 0 { break }
                slice.append(b)
            }
            return String(bytes: slice, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }

        var id = readCString(at: 0x28, maxLen: 32)
        if id.isEmpty || id.range(of: #"^\d{5,16}$"#, options: .regularExpression) == nil {
            // 兜底在文件头前 160 字节内提取 7-12 位纯数字表盘 ID
            let headASCII = bytes.prefix(160).map { ($0 >= 0x30 && $0 <= 0x39) ? Character(UnicodeScalar($0)) : " " }
            let joined = String(headASCII)
            let digits = joined.split(separator: " ").map(String.init).first(where: { $0.count >= 7 && $0.count <= 12 })
            if let digits {
                id = digits
            } else {
                // 使用稳定哈希生成 9 位用户表盘 ID
                let hashVal = 650000000 + (abs(data.hashValue) % 99_999_999)
                id = "\(hashVal)"
            }
        }

        var name = ""
        if bytes.count >= 0x6C && !(bytes[0x68] == 0xFF && bytes[0x69] == 0xFF && bytes[0x6A] == 0xFF && bytes[0x6B] == 0xFF) {
            name = readCString(at: 0x68, maxLen: 40)
        }
        if name.isEmpty {
            name = fallbackName.replacingOccurrences(of: ".bin", with: "", options: .caseInsensitive)
        }
        return (id: id, name: name)
    }

    static func md5Digest(_ data: Data) -> Data {
        Data(Insecure.MD5.hash(data: data))
    }

    /// 标准 IEEE 802.3 / zlib CRC-32（`XiaomiDataUploadService` 文件尾部校验用）
    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ 0xEDB8_8320
                } else {
                    crc >>= 1
                }
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    // MARK: - 4. Notification (`type = 7, field 9 = Notification`, `wear_notification.proto`)

    /// 开启手表收到通知自动亮屏 (`7, 7`)
    static func buildScreenOnNotifications(_ enabled: Bool = true) -> K65CommandFrame {
        let payload = wrapCommand(type: .notification, subtype: 7) { notif in
            notif.writeBool(field: 7, value: enabled)
        }
        return K65CommandFrame(
            summary: "通知自动亮屏 -> \(enabled ? "开启" : "关闭") (7,7)",
            firmwareSymbol: "Notification.SET_AUTO_SCREEN",
            payload: payload
        )
    }

    /// 开启手表内置应用通知总开关与高德导航开关 (`7, 4`: `SET_APP`)
    static func buildEnableWatchAppType(_ appType: UInt32, label: String) -> K65CommandFrame {
        let payload = wrapCommand(type: .notification, subtype: 4) { notif in
            notif.writeMessage(field: 5) { appInfo in
                appInfo.writeUInt32(field: 1, value: appType)
                appInfo.writeBool(field: 2, value: true)
            }
        }
        return K65CommandFrame(
            summary: "放行手表通知类别 \(label) [type=\(appType)] (7,4)",
            firmwareSymbol: "Notification.SET_APP",
            payload: payload
        )
    }

    /// 构造包含全部 10 个 C `nanopb` `required` 必填字段的 `NotifyData` 字节流
    private static func writeCompleteNotifyData(
        into n3: inout ProtobufWriter,
        id: UInt32,
        title: String,
        subTitle: String = "",
        body: String,
        appName: String,
        packageName: String,
        appGroup: String = "glacierwatch",
        callType: UInt32 = 0,
        callNumber: String = "",
        date: Date = Date()
    ) {
        let ts = navTimestampFormatter.string(from: date)
        let safeTitle = title.isEmpty ? appName : title
        let safeBody = body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? safeTitle : body
        let notifyKey = "0|\(packageName)|\(id)|null|0"

        n3.writeString(field: 1, value: packageName) // required app_id
        n3.writeString(field: 2, value: appName)     // required app_name
        n3.writeString(field: 3, value: safeTitle)   // required title
        n3.writeString(field: 4, value: subTitle)    // required sub_title
        n3.writeString(field: 5, value: safeBody)    // required text
        n3.writeString(field: 6, value: ts)          // required date
        n3.writeUInt32(field: 7, value: id)          // required uid
        if callType != 0 {
            n3.writeUInt32(field: 8, value: callType) // optional CallType (1 = INCOMING_CALL)
        }
        n3.writeString(field: 9, value: appGroup)    // required app_group (K65 nanopb 必填！)
        n3.writeString(field: 10, value: callNumber) // required call_number (K65 nanopb 必填！)
        n3.writeBool(field: 11, value: false)        // support_reply
        n3.writeString(field: 12, value: notifyKey)  // required key (K65 nanopb 必填！)
        n3.writeBool(field: 13, value: false)        // support_open
    }

    /// 免手机弹窗·直推骑行转向震动亮屏卡片到手表 (`7, 0`)：
    /// 同时提供 `useListWrapper = false` (`Notification.data = f1`, 官方 OronBox 标准) 与 `useListWrapper = true` (`Notification.data_list = f3`, Gadgetbridge 标准)
    static func buildDirectWatchNavigationCard(
        id: UInt32 = 9527,
        title: String,
        body: String,
        appName: String = "骑行导航",
        packageName: String = "com.autonavi.minimap",
        useListWrapper: Bool = true,
        date: Date = Date()
    ) -> K65CommandFrame {
        let payload = wrapCommand(type: .notification, subtype: 0) { notif in
            if useListWrapper {
                notif.writeMessage(field: 3) { list in
                    list.writeMessage(field: 1) { n3 in
                        writeCompleteNotifyData(
                            into: &n3,
                            id: id,
                            title: title,
                            body: body,
                            appName: appName,
                            packageName: packageName,
                            date: date
                        )
                    }
                }
            } else {
                notif.writeMessage(field: 1) { n3 in
                    writeCompleteNotifyData(
                        into: &n3,
                        id: id,
                        title: title,
                        body: body,
                        appName: appName,
                        packageName: packageName,
                        date: date
                    )
                }
            }
        }
        return K65CommandFrame(
            summary: "直推手表转向卡片[\(useListWrapper ? "f3" : "f1")]: \(title) (7,0)",
            firmwareSymbol: "Notification.ADD_NOTIFY",
            payload: payload
        )
    }

    /// 双格式全兼容直推卡片（同一 `uid` + `key` 先发 `f1` 单条再发 `f3` 列表，100% 兼容新旧 RTOS 固件且不重影）
    static func buildDirectWatchNavigationPair(
        id: UInt32,
        title: String,
        body: String,
        appName: String = "骑行导航",
        packageName: String = "com.autonavi.minimap",
        date: Date = Date()
    ) -> [K65CommandFrame] {
        [
            buildDirectWatchNavigationCard(id: id, title: title, body: body, appName: appName, packageName: packageName, useListWrapper: false, date: date),
            buildDirectWatchNavigationCard(id: id, title: title, body: body, appName: appName, packageName: packageName, useListWrapper: true, date: date)
        ]
    }

    /// 全屏持续强震「查找手表」来电提醒帧 (`7, 0` + `call_type = 1 INCOMING_CALL`)：
    /// 即使 `(2,18)` 在 BLE V1 固件不驱动马达，来电提醒也会强制亮屏并持续强震直至手表端挂断或手机停止！
    static func buildFindWatchIncomingCallAlertFrames(ring: Bool) -> [K65CommandFrame] {
        let callID: UInt32 = 9999
        let pkg = "phone"
        if !ring {
            return buildDismissWatchNavigationPair(id: callID, packageName: pkg)
        }
        let now = Date()
        let singleCall = wrapCommand(type: .notification, subtype: 0) { notif in
            notif.writeMessage(field: 1) { n3 in
                writeCompleteNotifyData(
                    into: &n3,
                    id: callID,
                    title: "正在查找手表",
                    body: "轻点手表屏幕即可停止震动",
                    appName: "GlacierWatch",
                    packageName: pkg,
                    appGroup: "phone",
                    callType: 1, // INCOMING_CALL
                    callNumber: "GlacierWatch 寻表强震",
                    date: now
                )
            }
        }
        let listCall = wrapCommand(type: .notification, subtype: 0) { notif in
            notif.writeMessage(field: 3) { list in
                list.writeMessage(field: 1) { n3 in
                    writeCompleteNotifyData(
                        into: &n3,
                        id: callID,
                        title: "正在查找手表",
                        body: "轻点手表屏幕即可停止震动",
                        appName: "GlacierWatch",
                        packageName: pkg,
                        appGroup: "phone",
                        callType: 1, // INCOMING_CALL
                        callNumber: "GlacierWatch 寻表强震",
                        date: now
                    )
                }
            }
        }
        return [
            K65CommandFrame(summary: "触发手表全屏寻表强震[f1] (7,0 · INCOMING_CALL)", firmwareSymbol: "Notification.CALL_RING", payload: singleCall),
            K65CommandFrame(summary: "触发手表全屏寻表强震[f3] (7,0 · INCOMING_CALL)", firmwareSymbol: "Notification.CALL_RING_LIST", payload: listCall)
        ]
    }

    /// 清除手表上旧的卡片 (`7, 1`)，补齐 `NotifyId` 全部 4 个 `required` 必填字段 (`uid, app_id, app_group, key`)
    static func buildDismissWatchNavigationCard(
        id: UInt32 = 9527,
        packageName: String = "com.autonavi.minimap",
        useListWrapper: Bool = true
    ) -> K65CommandFrame {
        let appGroup = packageName == "phone" ? "phone" : "glacierwatch"
        let notifyKey = "0|\(packageName)|\(id)|null|0"
        let payload = wrapCommand(type: .notification, subtype: 1) { notif in
            if useListWrapper {
                notif.writeMessage(field: 4) { dismiss in
                    dismiss.writeMessage(field: 1) { nid in
                        nid.writeUInt32(field: 1, value: id)
                        nid.writeString(field: 2, value: packageName)
                        nid.writeString(field: 3, value: appGroup)
                        nid.writeString(field: 4, value: notifyKey)
                    }
                }
            } else {
                notif.writeMessage(field: 2) { nid in
                    nid.writeUInt32(field: 1, value: id)
                    nid.writeString(field: 2, value: packageName)
                    nid.writeString(field: 3, value: appGroup)
                    nid.writeString(field: 4, value: notifyKey)
                }
            }
        }
        return K65CommandFrame(
            summary: "清除手表旧卡片 #\(id) [\(useListWrapper ? "f4" : "f2")] (7,1)",
            firmwareSymbol: "Notification.REMOVE_NOTIFY",
            payload: payload
        )
    }

    static func buildDismissWatchNavigationPair(
        id: UInt32 = 9527,
        packageName: String = "com.autonavi.minimap"
    ) -> [K65CommandFrame] {
        [
            buildDismissWatchNavigationCard(id: id, packageName: packageName, useListWrapper: false),
            buildDismissWatchNavigationCard(id: id, packageName: packageName, useListWrapper: true)
        ]
    }

    static func buildNotificationAppFilter(bundleID: String, allowed: Bool) -> K65CommandFrame {
        let appType = mapBundleIDToXiaomiAppType(bundleID)
        let payload = wrapCommand(type: .notification, subtype: 4) { notif in
            notif.writeMessage(field: 5) { appInfo in
                appInfo.writeUInt32(field: 1, value: appType)
                appInfo.writeBool(field: 2, value: allowed)
            }
        }
        return K65CommandFrame(
            summary: "手表应用通知过滤 \(bundleID) [type=\(appType)] -> \(allowed ? "放行" : "屏蔽") (7,4)",
            firmwareSymbol: "Notification.SET_APP",
            payload: payload
        )
    }

    /// 映射 iOS Bundle ID 至 K65 通知类别表 (`0x001de6e8` / `0x0013df88`：NVRAM 仅存 `app_type` `0..19`，高德 iOS 为 `com.autonavi.amap` -> `19`)
    private static func mapBundleIDToXiaomiAppType(_ bundleID: String) -> UInt32 {
        switch bundleID {
        case "com.apple.mobilephone": return 1                           // CALL
        case "com.apple.MobileSMS": return 6                             // SMS
        case "com.tencent.xin": return 2                                 // WECHAT
        case "com.tencent.mqq": return 3                                 // QQ
        case "com.alipay.iphoneclient": return 4                         // ALIPAY
        case "com.taobao.taobao4iphone": return 9                        // TAOBAO
        case "com.ss.iphone.ugc.Aweme": return 10                        // TIKTOK
        case "com.laiwang.DingTalk": return 11                           // DINGDING
        case "com.xunmeng.pinduoduo": return 14                          // PINDUODUO
        case "com.autonavi.amap", "com.autonavi.minimap": return 19      // GAODEMAP (K65 slot 19)
        default: return 5                                                // OTHER (保持在 K65 NVRAM 0..19 有效范围)
        }
    }

    // MARK: - 5. Health (`type = 8, field 10 = Health`, `wear_fitness.proto`)

    static func buildRealTimeStatsEnable(_ enable: Bool = true) -> K65CommandFrame {
        let payload = wrapCommand(type: .health, subtype: enable ? 45 : 46)
        return K65CommandFrame(
            summary: enable ? "开启手表实时步数/热量/心率流 (8,45)" : "关闭实时运动体征流 (8,46)",
            firmwareSymbol: enable ? "Fitness.START_REALTIME" : "Fitness.STOP_REALTIME",
            payload: payload
        )
    }

    /// 请求今日健康文件清单 (`8, 1`：经 K65 v1.2.253 `0x001400dc` 实证，`Fitness_fields` 无 `f5` 且要求 `which_payload == 0`，裸帧最洁净)
    static func buildActivityFetchToday(forceFull: Bool = false) -> K65CommandFrame {
        let payload = wrapCommand(type: .health, subtype: 1)
        return K65CommandFrame(
            summary: forceFull ? "复查今日健康文件清单 (8,1)" : "请求今日健康文件清单 (8,1)",
            firmwareSymbol: "Fitness.GET_TODAY_IDS",
            payload: payload
        )
    }

    static func buildActivityFetchPast() -> K65CommandFrame {
        let payload = wrapCommand(type: .health, subtype: 2)
        return K65CommandFrame(
            summary: "请求历史健康文件清单 (8,2)",
            firmwareSymbol: "Fitness.GET_PAST_IDS",
            payload: payload
        )
    }

    /// 请求手表通过 `0xFE95 / 0x0053` 下发单个 7B FileID 对应的原始二进制健康文件（绝不附带 (8,5) 删表指令！）
    static func buildActivityFileRequest(fileID: WatchFileID) -> K65CommandFrame {
        let payload = wrapCommand(type: .health, subtype: 3) { health in
            health.writeBytes(field: 2, value: fileID.rawData)
        }
        return K65CommandFrame(
            summary: "拉取原始健康文件 \(fileID.humanLabel) (8,3)",
            firmwareSymbol: "Fitness.REQUEST_FILE",
            payload: payload
        )
    }

    static func buildFitnessSyncRequest() -> K65CommandFrame {
        buildActivityFetchToday(forceFull: false)
    }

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
            firmwareSymbol: "Fitness.SET_USER_PROFILE",
            payload: payload
        )
    }

    /// 同步心率监测与预警 (`8, 11`: K65 v1.2.253 `Fitness.f8` `0x001dd6c1` & `set_hr` `0x0008f1c8` 实证对齐)
    /// - 仅含 `f1..f6`（无 `f7..f9`）；连续监测 (`f1 == false`) 时 `f2` 经位掩码 `0x4000042a` (`0x0008f260`) 严格限定 `{1, 3, 5, 10, 30}` 分钟，`f2=0` 将返回 err 1
    static func buildHealthMonitorSync(settings: WatchSettings, intervalMinutes: UInt32 = 10) -> K65CommandFrame {
        let allowedIntervals: Set<UInt32> = [1, 3, 5, 10, 30]
        let validFreq: UInt32 = settings.continuousHREnabled
            ? (allowedIntervals.contains(intervalMinutes) ? intervalMinutes : 10)
            : 0
        let clampedAlert = UInt32(max(100, min(200, settings.highHeartRateAlertBPM)))
        let payload = wrapCommand(type: .health, subtype: 11) { health in
            health.writeMessage(field: 8) { hr in
                hr.writeBool(field: 1, value: !settings.continuousHREnabled)
                hr.writeUInt32(field: 2, value: validFreq)
                hr.writeBool(field: 3, value: settings.continuousHREnabled)
                hr.writeUInt32(field: 4, value: clampedAlert)
                hr.writeMessage(field: 5) { adv in
                    adv.writeBool(field: 1, value: true)
                }
            }
        }
        return K65CommandFrame(
            summary: "同步心率监测(\(settings.continuousHREnabled ? "\(validFreq)m" : "关"))与预警 \(clampedAlert)bpm (8,11)",
            firmwareSymbol: "Fitness.SET_HEART_RATE",
            payload: payload
        )
    }

    /// 同步血氧监测 (`8, 9`: K65 v1.2.253 `Fitness.f7` `0x001dd3d3` & `set_bloodoxygen` `0x0008f334` 实证对齐)
    /// - `f1 (REQ bool)`: 必须为 `false`（非 0 返回 err 1）
    /// - `f2 (REQ u8)`: `1` 开启 / `0` 关闭（`2` 返回 err 1）
    /// - `f3 (OPT u8)`: `f2 == 1` 时必须为 `10` 或 `30` 分钟（否则返回 err 4）；无 `f4`
    static func buildSpo2MonitorSync(enabled: Bool, intervalMinutes: UInt32 = 30) -> K65CommandFrame {
        let validInterval: UInt32 = (intervalMinutes == 10) ? 10 : 30
        let payload = wrapCommand(type: .health, subtype: 9) { health in
            health.writeMessage(field: 7) { spo2 in
                spo2.writeBool(field: 1, value: false)
                spo2.writeUInt32(field: 2, value: enabled ? 1 : 0)
                if enabled {
                    spo2.writeUInt32(field: 3, value: validInterval)
                }
            }
        }
        return K65CommandFrame(
            summary: "同步血氧监测 -> \(enabled ? "开启(\(validInterval)m)" : "关闭") (8,9)",
            firmwareSymbol: "Fitness.SET_SPO2",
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
            firmwareSymbol: "Fitness.SET_STRESS",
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
            }
        }
        return K65CommandFrame(
            summary: "同步久坐站立提醒 -> \(enabled ? "开启" : "关闭") (8,13)",
            firmwareSymbol: "Fitness.SET_STANDING",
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
            firmwareSymbol: "Weather.SET_CURRENT_WEATHER",
            payload: payload
        )
    }

    private static func mapWMOToXiaomiCondition(_ wmo: Int) -> UInt32 {
        switch wmo {
        case 0: return 0
        case 1, 2: return 1
        case 3: return 2
        case 45, 48: return 18
        case 51...67: return 7
        case 71...77, 85, 86: return 14
        case 80...82: return 3
        case 95...99: return 4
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
            firmwareSymbol: "Calendar.SYNC_CALENDAR",
            payload: payload
        )
    }

    // MARK: - 8. Alarms (`type = 17, field 19 = Schedule/Clock`, K65 `v1.2.253` `0x1dcc60` nanopb 实证对齐)

    /// 读取手表全部真实闹钟 (`17, 0`：经 K65 `v1.2.253` `0x141598` 固件反汇编核实，`WearPacket.which_payload` 必须为 0，严禁附带空 `f19={}`！)
    static func buildAlarmsQuery() -> K65CommandFrame {
        let payload = wrapCommand(type: .schedule, subtype: 0)
        return K65CommandFrame(
            summary: "读取真表闹钟列表 (17,0)",
            firmwareSymbol: "Clock.GET_CLOCK",
            payload: payload
        )
    }

    /// 编码 K65 `ClockData` (`0x1dcbac`：仅含 f2=Time, f3=clock_mode, f4=days, f5=enable, f6=label；不含 f7 smart)
    /// 经 K65 v1.2.253 闹钟调度器 (`0x000588f6`) 实证：`clock_mode` `0->ONCE`, `1->DAILY`, `4->MON-FRI(0x1F)`，其余读取 `f4 days` (`bit0=周一..bit6=周日`)
    /// 注：K65 v1.2.253 BLE `(17,0..5)` 回调槽 `[0x1007a428]` 未注册（表端闹钟为本地存储，BLE 静默无应答）；本编码保持严格协议对齐以兼容支持闹钟同步的固件
    private static func writeAlarmDetails(into details: inout ProtobufWriter, alarm: WatchAlarm) {
        let repeatMode: UInt32 = {
            if alarm.repeatMask == 0 { return 0 }          // ONCE
            if alarm.repeatMask == 0x7F { return 1 }       // DAILY
            if alarm.repeatMask == 0b0011111 { return 4 }  // MON-FRI (K65 0x000588f6: 4 -> 0x1F)
            return 5                                       // CUSTOM WEEKLY (reads f4 days)
        }()
        details.writeMessage(field: 2) { hm in
            hm.writeUInt32(field: 1, value: UInt32(max(0, min(23, alarm.hour))))
            hm.writeUInt32(field: 2, value: UInt32(max(0, min(59, alarm.minute))))
        }
        details.writeUInt32(field: 3, value: repeatMode)
        if repeatMode != 0 && repeatMode != 1 {
            details.writeUInt32(field: 4, value: UInt32(alarm.repeatMask & 0x7F))
        }
        details.writeBool(field: 5, value: alarm.isEnabled)
        let trimmedLabel = alarm.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLabel.isEmpty {
            details.writeString(field: 6, value: trimmedLabel)
        }
    }

    /// 新建真表闹钟 (`17, 1`: `Clock.ADD_CLOCK`, `f19.f2 = ClockData`)
    static func buildAlarmCreate(_ alarm: WatchAlarm) -> K65CommandFrame {
        let payload = wrapCommand(type: .schedule, subtype: 1) { sched in
            sched.writeMessage(field: 2) { details in
                writeAlarmDetails(into: &details, alarm: alarm)
            }
        }
        return K65CommandFrame(
            summary: "新建手表闹钟 \(alarm.formattedTime) (17,1)",
            firmwareSymbol: "Clock.ADD_CLOCK",
            payload: payload
        )
    }

    /// 修改已有真表闹钟 (`17, 2`: `Clock.UPDATE_CLOCK`, `f19.f3 = ClockInfo`)
    static func buildAlarmUpdate(_ alarm: WatchAlarm) -> K65CommandFrame {
        let alarmID = UInt32(max(1, alarm.firmwareIndex))
        let payload = wrapCommand(type: .schedule, subtype: 2) { sched in
            sched.writeMessage(field: 3) { edit in
                edit.writeUInt32(field: 1, value: alarmID)
                edit.writeMessage(field: 2) { details in
                    writeAlarmDetails(into: &details, alarm: alarm)
                }
            }
        }
        return K65CommandFrame(
            summary: "更新手表闹钟 #\(alarmID) \(alarm.formattedTime) (17,2)",
            firmwareSymbol: "Clock.UPDATE_CLOCK",
            payload: payload
        )
    }

    /// 启停已有真表闹钟 (`17, 5`: K65 `v1.2.253` `0x1416b4` / `0x075f0e` 专用 `dc_enable_clock`, `f19.f3 = ClockInfo`)
    static func buildAlarmSetEnabled(_ alarm: WatchAlarm) -> K65CommandFrame {
        let alarmID = UInt32(max(1, alarm.firmwareIndex))
        let payload = wrapCommand(type: .schedule, subtype: 5) { sched in
            sched.writeMessage(field: 3) { edit in
                edit.writeUInt32(field: 1, value: alarmID)
                edit.writeMessage(field: 2) { details in
                    writeAlarmDetails(into: &details, alarm: alarm)
                }
            }
        }
        return K65CommandFrame(
            summary: "\(alarm.isEnabled ? "开启" : "关闭")手表闹钟 #\(alarmID) \(alarm.formattedTime) (17,5)",
            firmwareSymbol: "Clock.ENABLE_CLOCK",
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
            summary: "删除手表闹钟 #\(alarmID) \(alarm.formattedTime) (17,4)",
            firmwareSymbol: "Clock.DELETE_CLOCK",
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
        case (2, 1), (2, 97):
            if let sys = fields.nested(4) {
                if let battery = sys.nested(2)?.nested(1) ?? sys.nested(63),
                   let level = battery.int(1) {
                    let rawState = battery.int(2)
                    let charging: Bool? = rawState.map { $0 == 1 }
                    return .battery(level: max(0, min(100, level)), isCharging: charging)
                }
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
        case (2, 22), (2, 23):
            let mode = fields.nested(4)?.nested(11)?.int(1) ?? (status == 0 ? 0 : 2)
            return .quietModeStatus(enabled: mode == 0 || mode == 1 || mode == 3, mode: mode, status: status)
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

        // 4. WatchFace (同时支持 WatchFaceItem.List f6.f1 与 WatchFaceInfo.List f6.f8)
        case (4, 0):
            if let wfContainer = fields.nested(6) {
                let fullItems = wfContainer.nested(1)?.allNested(1) ?? []
                if !fullItems.isEmpty {
                    let items: [InstalledWatchfaceItem] = fullItems.compactMap { entry in
                        guard let id = entry.string(1), !id.isEmpty else { return nil }
                        let name = entry.string(2) ?? ""
                        let active = entry.bool(3) ?? false
                        let canDelete = entry.bool(4) ?? false
                        return InstalledWatchfaceItem(id: id, name: name, isActive: active, canDelete: canDelete)
                    }
                    return .watchfaceList(items)
                }
                let compactItems = wfContainer.nested(8)?.allNested(1) ?? []
                if !compactItems.isEmpty {
                    let items: [InstalledWatchfaceItem] = compactItems.enumerated().compactMap { idx, entry in
                        guard let id = entry.string(1), !id.isEmpty else { return nil }
                        return InstalledWatchfaceItem(id: id, name: "", isActive: idx == 0, canDelete: false)
                    }
                    return .watchfaceList(items)
                }
            }
            return .watchfaceList([])
        case (4, 1):
            let ack = fields.nested(6)?.int(4) ?? 1
            return .watchfaceSetAck(ack: ack)
        case (4, 2):
            let ack = fields.nested(6)?.int(4) ?? (status == 0 ? 1 : 0)
            return .watchfaceDeleteAck(ack: ack)
        case (4, 4):
            if let wf = fields.nested(6) {
                if let reply = wf.nested(9) {
                    let st = reply.int(2) ?? (status ?? 255)
                    return .watchfacePrepareResponse(status: st, expectedSliceLength: reply.int(4))
                }
                if let st = wf.int(5) {
                    return .watchfacePrepareResponse(status: st, expectedSliceLength: nil)
                }
            }
            return .watchfacePrepareResponse(status: status ?? 255, expectedSliceLength: nil)
        case (4, 5):
            let res = fields.nested(6)?.nested(7)
            return .watchfaceInstallResult(id: res?.string(1) ?? "", code: res?.int(2) ?? 1)

        // 17. Schedule / Alarms (`wear_clock.proto`)
        case (17, 0):
            if let sched = fields.nested(19), let alarmsMsg = sched.nested(1) {
                let rawAlarms = alarmsMsg.allNested(1)
                let parsed: [WatchAlarm] = rawAlarms.compactMap { entry in
                    guard let id = entry.int(1), let details = entry.nested(2) else { return nil }
                    let hm = details.nested(2)
                    let hour = hm?.int(1) ?? 7
                    let minute = hm?.int(2) ?? 0
                    let repMode = details.int(3) ?? 1
                    let repFlags = details.int(4) ?? 0
                    let enabled = details.bool(5) ?? true
                    let labelStr = (details.string(6) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let mask: UInt8
                    switch repMode {
                    case 0:
                        mask = 0
                    case 1:
                        mask = 0x7F
                    case 4:
                        // K65 v1.2.253 0x000588f6 实证：clock_mode == 4 映射 0x1F（周一至周五）
                        mask = repFlags > 0 ? UInt8(max(0, min(127, repFlags))) : 0b0011111
                    case 2, 3:
                        // 兼容其他固件的法定工作日(2)/节假日(3)
                        let defaultMask: UInt8 = (repMode == 2) ? 0b0011111 : 0b1100000
                        mask = repFlags > 0 ? UInt8(max(0, min(127, repFlags))) : defaultMask
                    default:
                        mask = UInt8(max(0, min(127, repFlags)))
                    }
                    return WatchAlarm(
                        firmwareIndex: id,
                        hour: hour,
                        minute: minute,
                        label: labelStr,
                        isEnabled: enabled,
                        repeatMask: mask
                    )
                }
                return .alarmList(parsed)
            }
            return .alarmList([])
        case (17, 1), (17, 2), (17, 3), (17, 4), (17, 5):
            let ackId = fields.nested(19)?.int(4)
            return .alarmActionAck(subtype: subtype, ackId: ackId, status: status)

        // 22. Mass DataUpload (`wear_mass.proto`)
        case (22, 0):
            if let du = fields.nested(24), let ack = du.nested(2) {
                let errno = ack.int(2) ?? (status ?? 255)
                let resume = ack.int(4) ?? 0
                let chunkSize = ack.int(5) ?? 2048
                return .dataUploadAck(errno: errno, resumePosition: resume, chunkSize: max(256, chunkSize))
            }
            return .dataUploadAck(errno: status ?? 255, resumePosition: 0, chunkSize: 2048)

        // 7. Notification / Call Control / Icon Query
        case (7, 2), (7, 5):
            return .callControlFromWatch(subtype: subtype)
        case (7, 15), (7, 16):
            let pkg = fields.nested(9)?.nested(16)?.string(1) ?? ""
            return .ignoredNotificationIconQuery(packageName: pkg)

        // 8. Health File Lists (8,1)/(8,2) & Realtime Stream
        case (8, 1), (8, 2):
            if let st = status, st != 0 {
                return .activityFileList(subtype: subtype, ids: [], status: st, isMalformed: false)
            }
            guard let health = fields.nested(10) else {
                // 规范允许空清单省略 health 字段，按合法空清单返回
                return .activityFileList(subtype: subtype, ids: [], status: status, isMalformed: false)
            }
            let rawIDs = health.bytes(2) ?? Data()
            switch WatchFileID.parseListChecked(from: rawIDs) {
            case .valid(let ids):
                return .activityFileList(subtype: subtype, ids: ids, status: status, isMalformed: false)
            case .malformedLength:
                return .activityFileList(subtype: subtype, ids: [], status: status, isMalformed: true)
            }
        case (8, 3):
            return .activityFileRequestAck(status: status)
        case (8, 47):
            if let health = fields.nested(10),
               let rt = health.nested(39) {
                return .realTimeStats(
                    steps: rt.int(1),
                    calories: rt.int(2),
                    heartRate: rt.int(4),
                    standingHours: rt.int(6),
                    distanceMeters: rt.int(3),
                    isWorkoutScope: false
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
                    distanceMeters: ws.int(4),
                    isWorkoutScope: true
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
