# GlacierWatch v2.1 任务书：Redmi Watch 2 (`midr.watch.k65`) 真机 `XiaomiBleProtocolV1` 加密协议栈、免弹窗骑行导航与一键全量同步

> **协同分工说明**
> - **本地 Windows Antigravity（已完成前置工作）**：
>   1. 已用个人开发证书完成双扩展分步重签并通过 `tidevice` 装入 iPhone 17 Pro Max 实机运行抓包；
>   2. 已根据真机抓包 (`FE95/0051 = 0000020111f9...`, `FE95/0052 = 00000300`, `FE95/0050 = 000007`) 100% 对出 K65 的真实协议栈为 **`XiaomiBleProtocolV1` + `AES-128-CCM` + `xiaomi.proto`**；
>   3. 已完成并提交以下 4 个底层文件到本仓库（且保持当前工程 100% 编译通过）：
>      - `GlacierWatch/Services/ProtobufWire.swift`（新增 `sint32` ZigZag 编码与嵌套字段便捷读取扩展）
>      - `GlacierWatch/Services/XiaomiCrypto.swift`（基于 `CommonCrypto` 零外部依赖的 RFC 3610 `AES-128-CCM` 12B Nonce / 4B Tag 加解密 + 精确对齐的 `miwear-auth` 双向会话密钥派生，测试向量已与 PyCryptodome `AES.MODE_CCM` 逐比特校验一致）
>      - `GlacierWatch/Models/WatchModels.swift`（新增 `.authenticated` 加密就绪态、`InstalledWatchfaceItem` 真表表盘模型、`WatchHardwareInfo` 固件/充电/佩戴状态、`FE95/0052` 设为默认主写通道）
>      - `GlacierWatch/Views/Components/WatchHardwareView.swift`（修复 iPhone 17 Pro Max 上表盘时间 `20:36` 折成两行 `20:3 / 6` 的问题）
>   4. 已将完整权威的 `.proto` 定义与参考实现存入仓库 `docs/xiaomi_proto/` 与 `docs/xiaomi_v1_reference/`，可直接 `cat` 对照，零猜测！
> - **云主机 Antigravity（本次负责完成）**：
>   完成下方 **5 项功能重构**，通过 macOS Xcode / GitHub Actions 编译验证，发布新 Release Tag **`v2.1.0-k65`** 并上传 **`GlacierWatch-Full-HealthKit-Unsigned.ipa`**（打印下载链接与 SHA-256），交回本地 Windows 重签并秒推入 iPhone 17 Pro Max。

---

## 一、真机抓包破译结论（为什么 v2.0.0 电量不刷、找手表不震、切表盘无效）

在 iPhone 17 Pro Max 真机连上 Redmi Watch 2 (`44:27:F3:39:1C:B8`) 后的抓包实证：
1. **`FE95/0050` 返回 `000007`**，手表在 `FE95/0051` 主动发出 **`00 00 02 01 11 f9 08 b9 01 cc 4e 6c dd 2b`**，在 `FE95/0052` 发出 **`00 00 03 00`**：
   - 这 100% 证实 K65 运行的是 **`XiaomiBleProtocolV1`**（详见 `docs/xiaomi_v1_reference/XiaomiBleProtocolV1.java` & `XiaomiCharacteristicV1.java`）：
     - **`0xFE95 / 0x0052`**：**Phone -> Watch 命令写入主通道**（同时开启 Notify 接收手表的 `00 00 03 00` 单包 ACK 与分片 ACK）！
     - **`0xFE95 / 0x0051`**：**Watch -> Phone 响应/事件通知主通道**（收到手表数据后，手机必须往 **`0x0051`** 回写 `00 00 03 00` 单包 ACK 或 `00 00 01 01` / `00 00 01 00` 分片 ACK！）
     - **`0xFE95 / 0x0053`**：Activity 运动健康分片数据通道（开启 Notify）。
2. **之前全部指令无效的 3 个直接原因**：
   - **缺少 L1 帧头与流控**：之前直接发裸 Protobuf（如 `0802100c...`），缺少 `00 00 02 02`（明文握手帧头）或 `00 00 02 01 <uint16_le(encryptedIndex)>`（加密命令帧头）。
   - **握手子命令号与密钥顺序错位**：`miwear-auth` 挑战是 `type=1, subtype=26` (`Account.appVerify` field `30`)，确认是 `type=1, subtype=27` (`Account.appConfirm` field `32`)，而非 `subtype=1`！（密钥派生已在 `XiaomiCrypto.swift` 中修正完毕）。
   - **`Command` 外层字段号错位**：见 `docs/xiaomi_proto/xiaomi.proto`！之前所有指令都把业务载荷写进了 `Command` 的 `field 3`，但 `field 3` 仅属于 `Account auth`！真实映射如下：
     ```protobuf
     message Command {
       required uint32 type = 1;
       optional uint32 subtype = 2;
       optional Account auth = 3;          // type = 1
       optional System system = 4;         // type = 2  <-- 注意是 field 4！
       optional Watchface watchface = 6;   // type = 4  <-- 注意是 field 6！
       optional Notification notification = 9; // type = 7 <-- 注意是 field 9！
       optional Health health = 10;        // type = 8  <-- 注意是 field 10！
       optional Weather weather = 12;      // type = 10 <-- 注意是 field 12！
       optional Calendar calendar = 14;    // type = 12 <-- 注意是 field 14！
       optional Schedule schedule = 19;    // type = 17 <-- 注意是 field 19！
       optional Music music = 20;          // type = 18
       optional uint32 status = 100;
     }
     ```

---

## 二、必须完成的 5 项代码改造清单

### 任务 1：重写 `GlacierWatch/Services/XiaomiWearProtocol.swift`（严格对齐 `docs/xiaomi_proto/*.proto`）
1. 为 `K65CommandFrame` 增加 `var requiresEncryption: Bool = true`（仅握手 Step 1 / Step 2 为 `false`，其余业务指令均为 `true`）。
2. **认证指令 (`type = 1`, `field 3 = Account`)**：
   - **Step 1 (`subtype = 26`, 明文 `requiresEncryption = false`)**：
     `Account { appVerify (f30) = { nonce (f1) = phoneNonce16B } }`
   - **Step 2 (`subtype = 27`, 明文 `requiresEncryption = false`)**：
     - 先构造 `CompanionDevice` 明文 (`wear_account.proto`)：`f1(uint32)=0`, `f2(float)=18.0`, `f3(string)="iPhone"`, `f4(uint32)=224`, `f5(string)="CN"`；
     - 用 `XiaomiCrypto.encryptPayload(companionPlain, keys: keys, index: 0)` 加密得到 `encryptedDeviceInfo`（注意此处消耗了 `index = 0`，后续正式加密指令从 `encryptedIndex = 1` 起算！）；
     - 用 `XiaomiCrypto.computeAppConfirmHmac(keys: keys, phoneNonce: phoneNonce, watchNonce: watchNonce)` 得到 `encryptedNonces`；
     - 封装 `Account { appConfirm (f32) = { encryptedNonces (f1), encryptedDeviceInfo (f2) } }`。
3. **系统与电量/震动指令 (`type = 2`, `field 4 = System`, 见 `wear_system.proto` & `XiaomiSystemService.java`)**：
   - **查实时电量**：`type = 2, subtype = 1`（无业务 body，仅发 `f1=2, f2=1`）
   - **查真实固件/序列号/型号**：`type = 2, subtype = 2`（仅发 `f1=2, f2=2`）
   - **查基础佩戴/充电/电量/睡眠状态**：`type = 2, subtype = 78`（仅发 `f1=2, f2=78`）
   - **同步手机当前时间**：`type = 2, subtype = 3, f4 = { clock (f4) = ... }`（注意 `TimeZone.zoneOffset` / `dstOffset` 为 15 分钟为单位的 `sint32` ZigZag，用 `writeSint32`！）
   - **找手表真震动 (`CMD_FIND_WATCH`)**：`type = 2, subtype = 18, f4 = { findDevice (f5) = (ring ? 0 : 1) }`（注意：`0` 是开始响铃震动，`1` 是停止！）
   - **勿扰模式 (`CMD_DND_MODE_SET`)**：`type = 2, subtype = 23, f4 = { dndStatus (f11) = { status (f1) = (enabled ? 0 : 2) } }`（`0` 开启勿扰，`2` 关闭勿扰）
   - **抬腕亮屏**：`type = 2, subtype = 25, f4 = { raiseToWake (f7) = { mode (f1) = (enabled ? 0 : 2) } }`
   - **解锁亮屏通知开关（确保手机不锁屏挂车把骑行时手表也能亮屏震动！）**：
     `type = 2, subtype = 15, f4 = { miscSettingSet (f35) = { miscNotificationSettings (f1) = { wakeScreen (f1) = 1, onlyWhenPhoneLocked (f2) = 2 } } }`
4. **表盘列表读取与真机切表盘 (`type = 4`, `field 6 = Watchface`, 见 `wear_watch_face.proto` & `XiaomiWatchfaceService.java`)**：
   - **拉取真表全部已安装表盘**：`type = 4, subtype = 0`（仅发 `f1=4, f2=0`）
   - **切换真表当前表盘**：`type = 4, subtype = 1, f6 = { watchfaceId (f2) = realWatchfaceID }`
5. **免手机弹窗·直推手表屏幕震动卡片 (`type = 7`, `field 9 = Notification`, 见 `wear_notification.proto` & `XiaomiNotificationService.java`)**：
   - **开启通知自动亮屏**：`type = 7, subtype = 7, f9 = { screenOnOnNotifications (f7) = true }`
   - **直推骑行转向卡片到手表 (`subtype = 0`)**：
     `Notification { notification2 (f3) = { notification3 (f1) = { package (f1) = "com.autonavi.minimap", appName (f2) = "骑行导航", title (f3) = "\(arrow) \(headline)", unknown4 (f4) = "", body (f5) = detail, timestamp (f6) = "yyyyMMdd'T'HHmmss", id (f7) = 9527 } } }`
   - **清除上一条转向卡片 (`subtype = 1`)**：
     `Notification { notificationDismiss (f4) = { notificationId (f1) = { id (f1) = 9527, package (f2) = "com.autonavi.minimap" } } }`
6. **运动健康实时流、天气、日历、闹钟**：
   - **开启/关闭实时步数+热量+心率流**：`type = 8, subtype = (enable ? 45 : 46)`（手表会以 `type = 8, subtype = 47` 推送 `Health.realTimeStats (f39)`：`steps=f1, calories=f2, heartRate=f4, standingHours=f6`！）
   - **触发今日运动数据同步**：`type = 8, subtype = 1, f10 = { activitySyncRequestToday (f5) = { unknown1 (f1) = 1 } }`
   - **天气推送 (`type = 10, subtype = 0, f12 = Weather`)**、**日历同步 (`type = 12, subtype = 1, f14 = Calendar`)**、**闹钟同步 (`type = 17, subtype = 3, f19 = Schedule`)** 均按 `docs/xiaomi_proto/` 真实字段编码。
7. **实现完整的回包解析器 `parseIncomingCommand(_ plainData: Data) -> XiaomiParsedEvent`**：
   解析：
   - `(1, 26)` -> `.authWatchNonce(watchNonce, watchHmac)`
   - `(1, 27)` 或 `(1, 5)` -> `.authConfirmed`
   - `(2, 1)` -> `.battery(level: Int, state: Int?)` (`f4.f2.f1 -> f1=level, f2=state`, `state==1` 为充电中)
   - `(2, 2)` -> `.deviceInfo(serial: String, firmware: String, model: String)` (`f4.f3 -> f1, f2, f4`)
   - `(2, 78)` -> `.basicDeviceState(isCharging: Bool, batteryLevel: Int?, isWorn: Bool, isAsleep: Bool)` (`f4.f48`)
   - `(2, 79)` -> `.deviceStateChanged(chargingState: Int?, wearingState: Int?)` (`f4.f49` — 收到时顺便再发一次 `(2, 1)` 刷新精确电量百分比)
   - `(4, 0)` -> `.watchfaceList([InstalledWatchfaceItem])` (`f6.f1 -> repeated f1 { id=f1, name=f2, active=f3, canDelete=f4 }`)
   - `(4, 1)` -> `.watchfaceSetAck`
   - `(8, 47)` / `(8, 50)` -> `.realTimeStats(steps: Int?, calories: Int?, heartRate: Int?, standingHours: Int?)`
   - `(7, 16)` -> 手表查询通知图标时直接静默忽略（使用内置高德/默认图标，不阻塞）

---

### 任务 2：升级 `GlacierWatch/Services/WatchBLEManager.swift` 实现完整 `XiaomiBleProtocolV1` L1 传输层
参照 `docs/xiaomi_v1_reference/XiaomiCharacteristicV1.java` 与 `XiaomiBleProtocolV1.java`：
1. **双特征分工**：
   - `txChar` = `0xFE95 / 0x0052`（同时 `setNotifyValue(true)` 接收手表的 `00 00 03 00` 单包 ACK 与 `00 00 01 xx` 分片 ACK）；
   - `rxChar` = `0xFE95 / 0x0051`（`setNotifyValue(true)` 接收手表发来的响应与主动推送；手机确认收到后往 **`rxChar` (`0051`)** 回写 `00 00 03 00` 单包 ACK！）；
   - `activityChar` = `0xFE95 / 0x0053`（`setNotifyValue(true)`）。
2. **L1 发送队列（防丢包流控 + 分片支持）**：
   - 维护 `pendingFrames: [K65CommandFrame]` 队列与 `waitingAck: Bool`（配 `1.0s` 超时兜底自动放行下一帧，绝不死锁）。
   - **未加密单帧**（仅用于握手 Step 1 & Step 2）：`[0x00, 0x00, 0x02, 0x02] + plainProtobuf`，写入 `0x0052` (`.withoutResponse`)。
   - **加密帧**（握手成功后，`encryptedIndex: UInt16` 从 **`1`** 起算，每发一条业务消息递增 1）：
     - 先调用 `XiaomiCrypto.encryptPayload(plainProtobuf, keys: sessionKeys, index: UInt32(encryptedIndex))`；
     - 获取 `maxWrite = max(20, min(244, peripheral.maximumWriteValueLength(for: .withoutResponse)))`；
     - 若 `encrypted.count + 6 <= maxWrite`（单帧）：构造 `[0x00, 0x00, 0x02, 0x01, UInt8(idx & 0xFF), UInt8(idx >> 8)] + encrypted`，`encryptedIndex &+= 1`，写入 `0x0052`；
     - 若超过单帧长度（分片发送，如多日历日程/天气预报）：先在 `encrypted` 前拼上 `uint16_le(idx)`，`encryptedIndex &+= 1`，发 `[0x00, 0x00, 0x00, 0x01, UInt8(totalChunks & 0xFF), UInt8(totalChunks >> 8)]`，收到 `0052` 的 `00 00 01 01` 后依次发 `[UInt8(c & 0xFF), UInt8(c >> 8)] + chunkData` (`c = 1...totalChunks`)。
3. **L1 接收状态机（含多包分片重组，用于接收完整表盘列表！）**：
   - 在 `0052` 收到 `00 00 03 00` -> 标记 `waitingAck = false`，立即发送队列下一条；收到 `00 00 01 01` -> 发送待发分片；收到 `00 00 01 00` -> 分片发送完成，发下一条。
   - 在 `0051` 收到数据 `bytes`：
     - `chunkId = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)`：
     - 若 `chunkId == 0` 且 `bytes[2] == 0x02`（单包命令）：
       1) 立即向 `0051` 回写 `Data([0x00, 0x00, 0x03, 0x00])`；
       2) 若 `bytes[3] == 0x01`（密文）：用 `XiaomiCrypto.decryptPayload(payload, keys: sessionKeys)` 解密；若解密返回 `nil`（例如后台「小米运动健康」刚重置过会话密钥），记录日志并**自动重新触发一次 `startEncryptedHandshake()`**！
       3) 若 `bytes[3] == 0x02` 或 `0x00`（明文）：直接取 `bytes[4...]`；
       4) 交给 `XiaomiWearProtocol.parseIncomingCommand` 分发事件！
     - 若 `chunkId == 0` 且 `bytes[2] == 0x00`（多包分片开始请求）：
       记录 `rxExpectedEncrypted = (bytes[3] == 1)`，`rxExpectedChunks = Int(UInt16(bytes[4]) | (UInt16(bytes[5]) << 8))`，清空 `rxChunks` 字典，立即向 `0051` 回写 `Data([0x00, 0x00, 0x01, 0x01])`！
     - 若 `chunkId > 0`（分片数据 `1...rxExpectedChunks`）：
       保存 `rxChunks[Int(chunkId)] = Data(bytes[2...])`；当收齐 `rxChunks.count == rxExpectedChunks` 时，立即向 `0051` 回写 `Data([0x00, 0x00, 0x01, 0x00])`，按 `1...rxExpectedChunks` 拼接后解密并调用 `parseIncomingCommand`！
4. **连表自动握手 & 握手成功自动全量初始化**：
   - 当发现 `0xFE95` 的 `0051` 与 `0052` 特征并开启 Notify 后（延迟 `0.3s` 等待 CCCD 生效），只要 `KeychainStore.loadAuthKey()` 存在，**无需用户手动点按钮，自动发起 `miwear-auth` Step 1 -> Step 2 双向握手**！
   - 收到 `.authConfirmed` 后，置 `connectionPhase = .authenticated`，并自动依次入队：
     `buildDeviceInfoQuery()` -> `buildBasicDeviceStateQuery()` -> `buildBatteryQuery()` -> `buildUnlockWatchNotificationSettings()` -> `buildScreenOnNotifications(true)` -> `buildWatchfaceListQuery()` -> `buildRealTimeStatsEnable(true)`！

---

### 任务 3：骑车导航「只推手表震动亮屏、绝不在手机端弹窗打扰」
用户明确需求：**“导航的话，不需要推到手机上，只是方便骑车时看手表”**。
1. 在 `TurnByTurnNavigationService.swift` 中：
   - 新增 `@Published var watchOnlySilentOnPhone: Bool = true`（**默认开启 `true`**：骑行纯手表模式，不发手机本地通知横幅！）。
   - 新增闭包 `var onPushTurnToWatchBLE: ((TurnDirection, String, String) -> Bool)?` 与 `var onClearTurnOnWatchBLE: (() -> Void)?`。
   - 在所有触发转向提示的地方（`beginActiveSession`、路口提前预告 `preAlert`、路口立即执行 `immediateAlert`、偏航重算、到达目的地、以及 **`sendDemoTurnToWatch()` 模拟转向测试**）：
     - 优先调用 `onPushTurnToWatchBLE?(direction, headline, detail)`：由 `AppState` 通过加密 BLE 先发一条 `buildDismissWatchNavigationCard(id: 9527)` 再发一条 `buildDirectWatchNavigationCard(id: 9527, title: "\(direction.arrowEmoji) \(headline)", body: detail)` 直接震动点亮手表屏幕！
     - 当 `watchOnlySilentOnPhone == true` 时，**完全不调用 `notificationService?.fireTurnByTurnWatchAlert(...)`**，保证手机屏幕干干净净零弹窗（仅在 App 内部保留顶部灵动胶囊进度供低头看一眼）！
2. 在 `TransitReminderSheet.swift` 的转向导航区域：
   - 增加一个清晰的开关 `Toggle("仅推手表震动亮屏（手机零弹窗·骑行推荐）", isOn: $app.navigation.watchOnlySilentOnPhone)`（默认开启），并把文案更新为「蓝牙加密直推手表屏幕卡片，无需锁屏、不在手机弹横幅」。

---

### 任务 4：真表表盘列表动态展示与一键切换真表表盘
1. `WatchBLEManager` 新增 `@Published var installedWatchfaces: [InstalledWatchfaceItem] = []`，收到 `.watchfaceList` 事件时更新列表。
2. `AppState` 新增 `selectInstalledWatchface(_ item: InstalledWatchfaceItem)`：立即发送 `buildSetWatchFaceByID(item.id, displayName: item.displayTitle)` 并在本地高亮该表盘；同时更新 `cycleWatchFace()`：若 `ble.installedWatchfaces` 非空，除了切换 App 内的 3D 预览风格外，也同步循环切换 `installedWatchfaces` 中的下一个真实表盘下发给真表！
3. 在 `ControlWatchfaceTabView.swift` 的 `watchfaceCard` 中：
   - 顶部右侧增加一个「刷新真表表盘」小按钮（发送 `buildWatchfaceListQuery()`）；
   - 若 `app.ble.installedWatchfaces` 非空，直接展示真表内读取到的真实表盘列表（显示表盘名、当前激活绿点，点任意一项立即秒切真表屏幕表盘！）；下方保留 4 款 3D 预览外观选择器。

---

### 任务 5：新增「一键同步手表」按钮，零二次确认直接从手表同步所有数据
用户明确需求：**“新增一个同步按钮，无需二次确认，直接同步所有数据从手表”**。
1. **彻底移除二次确认弹窗**：
   - 删除 `MainContainerView.swift` 中的 `.alert(..., isPresented: $app.showDemoHealthWriteAlert)` 二次确认弹窗；
   - 在 `AppState.swift` 中新增核心方法 `func syncAllFromWatchNow()`（无任何二次确认！）：
     - 若当前已连手表但尚未完成加密握手（且有 Auth Key），自动触发握手并在握手完成后自动跑全量拉取；
     - 若已握手就绪（`.authenticated`），立即一键向手表下发全套同步队列：
       `buildBatteryQuery()` + `buildBasicDeviceStateQuery()` + `buildDeviceInfoQuery()` + `buildRealTimeStatsEnable(true)` + `buildActivityFetchToday()` + `buildWatchfaceListQuery()` + `buildCurrentTimeSync()`；
     - 同时若 HealthKit 已授权，静默并行拉取最新 Apple 健康记录合并，并把拿到的手表实时步数/心率/卡路里直接刷新到首页仪表盘（`healthDataSource = .watchBLELive`），弹出简洁 Toast 显示同步结果（如 `"已同步手表：电量 83% · 7,428 步 · 心率 74"`）。
2. **首页醒目入口 (`OverviewTabView.swift`)**：
   - 在首页状态胶囊旁 / 3D 手表舞台下方工具行，以及恢复度大卡片的主按钮位置，放置清晰醒目、单次点击即刻执行的 **「一键同步手表」** 按钮（带旋转同步动画 `isSyncingBLE`，点击直接调 `app.syncAllFromWatchNow()`，零弹窗确认！）；
   - 右上角工具栏保留「读取健康」、「蓝牙配对」、「协议实验室」，并在状态胶囊电量旁支持显示充电闪电图标（当 `ble.hardwareInfo.isCharging == true` 时）。
3. **双 App 抢线友好提示 (`PairingAuthSheet.swift`)**：
   - 在配对页底部补充一行贴心说明：「提示：手表内 2 张 NFC 交通卡独立运行于安全芯片，日常骑行/控表时可在 iPhone 后台上滑关闭『小米运动健康』进程（切勿点解绑！），避免后台进程与 GlacierWatch 争抢同一个 AES-CCM 加密计数器。」

---

## 三、签名与构建交付红线（务必严格遵守）

1. **严禁改动签名标识**（本地 Windows 已配好 `cer_file.p12` 与对应描述文件，改了就无法重签）：
   - 主包 `PRODUCT_BUNDLE_IDENTIFIER` 必须保持：**`com.supercaps2.magic`**
   - 短信扩展 `PRODUCT_BUNDLE_IDENTIFIER` 必须保持：**`com.supercaps2.magic.msgfilter`**
   - App Group 必须保持：**`group.com.commonuse.magic`**（检查 `GlacierWatch.entitlements`、`MessageFilterExtension.entitlements` 与 `Shared/SMSFilterRules.swift`）
   - `CURRENT_PROJECT_VERSION` 递增为 `4`（或 `2.1.0`），确保覆盖安装顺畅。
2. **编译与发布产出**：
   - 推送到 `main` 确保 GitHub Actions (`build-ios-ipa.yml`) 两个 Target（`GlacierWatch` 与 `GlacierWatchFreeSign`）全部编译绿灯；
   - 创建 GitHub Release **`v2.1.0-k65`**，上传纯净未污染的 **`GlacierWatch-Full-HealthKit-Unsigned.ipa`**；
   - 在最终回复中给出 **`GlacierWatch-Full-HealthKit-Unsigned.ipa` 的直链下载地址** 与 **精确 `SHA-256` 校验值**，以便本地 Windows 一键下载、双扩展重签并通过 USB 直装进 iPhone 17 Pro Max！
