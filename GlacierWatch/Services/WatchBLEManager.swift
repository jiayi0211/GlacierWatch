import Foundation
import CoreBluetooth
import UIKit

/// Redmi Watch 2 (`midr.watch.k65`) 完整 `XiaomiBleProtocolV1` L1 加密传输与自动握手管理器
/// 对齐 `XiaomiCharacteristicV1.java` 与 `MiProtocolV1.swift`：
/// - `0xFE95 / 0x0052` (`txCharacteristic`)：Phone -> Watch 写入主通道 + Notify 接收手表 `00 00 03 00` / `00 00 01 xx` ACK
/// - `0xFE95 / 0x0051` (`rxCharacteristic`)：Watch -> Phone 通知主通道 + Phone 向 `0051` 回写 `00 00 03 00` / `00 00 01 xx` ACK（含 `00 00 01 05` 缺失分片重传请求）
/// - `0xFE95 / 0x0053` (`activityCharacteristic`)：Activity 分片数据 Notify 通道 + L1 ACK 回写
final class WatchBLEManager: NSObject, ObservableObject {
    @Published var bluetoothState: CBManagerState = .unknown
    @Published var connectionPhase: WatchConnectionPhase = .demoPreview
    @Published var discoveredDevices: [DiscoveredWatch] = []
    @Published var connectedDeviceName: String = "Redmi Watch 2 · K65"
    @Published var discoveredServiceUUIDs: [String] = []
    @Published var discoveredGATTDetails: [String] = []
    @Published var hasWriteCharacteristic: Bool = false
    @Published var hardwareInfo: WatchHardwareInfo = WatchHardwareInfo()
    @Published var selectedWriteChannel: K65WriteChannel = .fe95Data0052
    @Published var availableWriteChannels: [K65WriteChannel] = []
    @Published var installedWatchfaces: [InstalledWatchfaceItem] = []
    enum ActivityChannelState: Equatable {
        case notFound
        case discovered
        case subscribing
        case ready
        case failed(String)

        var isReady: Bool {
            if case .ready = self { return true }
            return false
        }
    }

    @Published var isAuthenticated: Bool = false
    @Published var isAutoReconnecting: Bool = false
    @Published var activityChannelState: ActivityChannelState = .notFound
    @Published var sessionContentionWarning: String? = nil
    @Published var watchfaceUploadProgress: Double? = nil
    @Published var watchfaceUploadStatus: String? = nil

    var isActivityChannelReady: Bool {
        activityChannelState.isReady && activityCharacteristic != nil
    }

    var onLog: ((BLELogEntry.Direction, String) -> Void)?
    var onIncomingPayload: ((Data) -> Void)?
    var onParsedEvent: ((XiaomiParsedEvent) -> Void)?
    var onActivityDecryptedSlice: ((Data, UInt64) -> Void)?
    var onActivityFrameAborted: ((String) -> Void)?
    var onActivityChannelReadyChanged: ((Bool) -> Void)?
    var onRehandshakeStarted: ((String) -> Void)?
    var onAuthenticated: (() -> Void)?
    var onCommandDeliveryFailed: ((K65CommandFrame, String) -> Void)?
    var onUnexpectedDisconnect: ((String) -> Void)?

    private var centralManager: CBCentralManager!
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var isUserInitiatedDisconnect: Bool = false
    private var channelCharacteristics: [K65WriteChannel: CBCharacteristic] = [:]
    private var safeReadCharacteristics: [CBCharacteristic] = []
    private var filterXiaomiOnly: Bool = false

    // XiaomiBleProtocolV1 Dedicated Characteristics on 0xFE95
    private var txCharacteristic: CBCharacteristic?       // 0x0052
    private var rxCharacteristic: CBCharacteristic?       // 0x0051
    private var activityCharacteristic: CBCharacteristic? // 0x0053
    private var uploadCharacteristic: CBCharacteristic?   // 0x0055
    private var rxNotifyEnabled: Bool = false
    private var txNotifyEnabled: Bool = false
    private var autoHandshakeScheduled: Bool = false

    // miwear-auth + AES-128-CCM Session State + Unified Epoch & Contention Backoff
    private var sessionKeys: XiaomiCrypto.SessionKeys?
    private var pendingPhoneNonce: Data?
    private var isAwaitingAuthConfirm: Bool = false
    private var sessionEpoch: UInt64 = 0
    private var nextTxID: UInt64 = 0
    private var authStep2TxID: UInt64? = nil
    private var pendingAuthStep2Insert: Bool = false
    private var handshakeStartedAt: Date? = nil
    private var handshakeDeadlineWorkItem: DispatchWorkItem? = nil
    private var encryptedIndex: UInt16 = 1 // index = 0 专用于 Auth Step 2 CompanionDevice
    private var lastAutoRehandshakeAt: Date = .distantPast
    private var sessionAuthenticatedAt: Date? = nil
    private var cleanRxMessagesInSession: Int = 0
    private var rehandshakeFailureStreak: Int = 0
    private let maxAutoRehandshakeStreak: Int = 3
    private var scheduledRehandshakeWorkItem: DispatchWorkItem? = nil

    var isFreshHandshakeInProgress: Bool {
        guard connectionPhase == .authenticating, let started = handshakeStartedAt else { return false }
        return Date().timeIntervalSince(started) < 3.0
    }

    // L1 TX In-Flight State Machine (P1-04/05: 严格 txID/epoch/阶段/实际下发标记 + 有界分片与 NACK 重试预算)
    private enum TxStage: Equatable {
        case waitingSingleAck
        case waitingChunkStartAck
        case waitingChunkEndAck
    }

    private struct InFlightTx {
        let txID: UInt64
        let command: K65CommandFrame
        let epoch: UInt64
        let wireSinglePacket: Data?
        let chunkStartFrame: Data?
        let chunkStream: Data?
        let chunkPayloadSize: Int
        var stage: TxStage
        var retriesRemaining: Int
        var chunkEndRetriesRemaining: Int
        var nackResendBudget: Int
        let hardDeadlineAt: Date
        /// 事务生命周期内单向标记：只要曾向 BLE 写出过任何字节（含首包/起始帧/部分分片），就永不清零，用于失败后强制迟到 ACK 隔离
        var hasSentAnyPacketToBLE: Bool
        /// 是否曾因超时重传过可能产生重复 ACK 的包（成功后需短暂排空隔离，防第二个 ACK 错认下一事务）
        var hadTimeoutRetransmission: Bool
        /// 当前阶段是否已真正提交到 BLE（用于拦截排队期间到达的旧 ACK）
        var isStageDispatchedToBLE: Bool
    }

    // CoreBluetooth Write Backpressure Queue (绑定 peripheralID + epoch + txID，仅在实际下发后才启动 ACK 计时)
    private struct QueuedBLEWrite {
        let peripheralID: UUID
        let epoch: UInt64
        let txID: UInt64?
        let data: Data
        let characteristic: CBCharacteristic
        let writeType: CBCharacteristicWriteType
        let isPriorityAck: Bool
        let startsAckTimeoutContext: String?
        let startsAckTimeoutDelay: TimeInterval?
    }

    private var pendingFrames: [K65CommandFrame] = []
    private var deferredEncryptedFrames: [K65CommandFrame] = []
    private var inFlightTx: InFlightTx? = nil
    private var ackTimeoutWorkItem: DispatchWorkItem?
    private var txHardDeadlineWorkItem: DispatchWorkItem?
    private var txQuarantineWorkItem: DispatchWorkItem?
    private var txQuarantineUntil: Date? = nil
    private var isTxQuarantined: Bool = false
    private var writeBackpressureQueue: [QueuedBLEWrite] = []

    // L1 Command Dedicated RX State Machine (0x0051, 收敛到与 0053 同源的健壮接收器)
    private let commandRxChannel = XiaomiV1RxChannel(
        channelLabel: "FE95/0051",
        requireEncryption: false,
        missingChunkTimeout: 1.4,
        maxMissingRetries: 3
    )

    // L1 Activity Dedicated RX State Machine (0x0053, 严格与 0051 隔离且强制要求 AES-CCM 加密！)
    private let activityRxChannel = XiaomiV1RxChannel(
        channelLabel: "FE95/0053",
        requireEncryption: true,
        missingChunkTimeout: 1.8,
        maxMissingRetries: 3
    )

    // 集中管理 (8,45) 1Hz 实时流的期望状态、0053 同步暂停状态与后台省电暂停状态（避免撞包并保护手表续航）
    private(set) var isRealtimeStreamPausedForActivitySync: Bool = false
    private(set) var isRealtimeStreamPausedForBackground: Bool = false
    private var desiredRealtimeStreamEnabled: Bool = true

    // CoreBluetooth 后台状态恢复与低功耗无感自动重连状态
    private static let bleRestoreIdentifier = "com.glacierwatch.ble.central.k65"
    private static let lastPeripheralUUIDKey = "glacierwatch.ble.lastPeripheralUUID"
    private var pendingRestoredPeripherals: [CBPeripheral] = []
    private var autoReconnectWorkItem: DispatchWorkItem?
    private var autoReconnectBgTaskID: UIBackgroundTaskIdentifier = .invalid
    private var lastConnectedAt: Date?
    private var rapidDisconnectStreak: Int = 0
    private let maxRapidAutoReconnectStreak: Int = 3

    var activitySessionGeneration: UInt64 {
        sessionEpoch
    }

    func abortActivityL1Frame(reason: String? = nil) {
        activityRxChannel.abortCurrentFrame(reason: reason)
    }

    private var shouldRealtimeStreamBeActive: Bool {
        desiredRealtimeStreamEnabled && !isRealtimeStreamPausedForActivitySync && !isRealtimeStreamPausedForBackground
    }

    func requestRealtimeStreamEnabled(_ enabled: Bool) {
        desiredRealtimeStreamEnabled = enabled
        guard isAuthenticated else { return }
        if enabled && (isRealtimeStreamPausedForActivitySync || isRealtimeStreamPausedForBackground) {
            let reason = isRealtimeStreamPausedForActivitySync ? "0053 原始健康文件同步进行中" : "App 处于后台省电模式"
            onLog?(.info, "[实时流] \(reason)，已暂缓重新开启 (8,45) 实时流")
            return
        }
        coalesceRealtimeCommands(enable: enabled)
    }

    func setRealtimeStreamPausedForActivitySync(_ paused: Bool) {
        isRealtimeStreamPausedForActivitySync = paused
        if paused {
            // P1-08: 暂停时先清掉队列里尚未发出的 (8,45) 开启帧，确保下载屏障生效
            pendingFrames.removeAll { $0.firmwareSymbol == "Fitness.START_REALTIME" }
            deferredEncryptedFrames.removeAll { $0.firmwareSymbol == "Fitness.START_REALTIME" }
            if isAuthenticated {
                coalesceRealtimeCommands(enable: false)
            }
        } else if shouldRealtimeStreamBeActive && isAuthenticated {
            coalesceRealtimeCommands(enable: true)
        }
    }

    func setRealtimeStreamPausedForBackground(_ paused: Bool) {
        if paused {
            flushPendingAutoReconnectForBackground()
        } else if !isUserInitiatedDisconnect,
                  rapidDisconnectStreak > maxRapidAutoReconnectStreak,
                  centralManager.state == .poweredOn,
                  KeychainStore.loadAuthKey() != nil,
                  let target = activePeripheral,
                  target.state != .connected {
            // 回到前台自动解除连续短时断连的省电熔断，发起一次全新的低功耗连接尝试
            rapidDisconnectStreak = 0
            submitPendingReconnectNow(
                for: target,
                reason: "[自动重连] App 回到前台，解除连续短时断连熔断并重新发起低功耗连接"
            )
        }
        guard isRealtimeStreamPausedForBackground != paused else { return }
        isRealtimeStreamPausedForBackground = paused
        if paused {
            pendingFrames.removeAll { $0.firmwareSymbol == "Fitness.START_REALTIME" }
            deferredEncryptedFrames.removeAll { $0.firmwareSymbol == "Fitness.START_REALTIME" }
            if isAuthenticated && !isRealtimeStreamPausedForActivitySync {
                onLog?(.info, "[后台省电] 暂停 (8,45) 1Hz 实时流（保持蓝牙加密与 0053 通道在线）")
                coalesceRealtimeCommands(enable: false)
            }
        } else if shouldRealtimeStreamBeActive && isAuthenticated {
            onLog?(.info, "[前台恢复] 重新开启 (8,45) 实时体征流")
            coalesceRealtimeCommands(enable: true)
        }
    }

    private func coalesceRealtimeCommands(enable: Bool) {
        pendingFrames.removeAll { $0.firmwareSymbol == "Fitness.START_REALTIME" || $0.firmwareSymbol == "Fitness.STOP_REALTIME" }
        deferredEncryptedFrames.removeAll { $0.firmwareSymbol == "Fitness.START_REALTIME" || $0.firmwareSymbol == "Fitness.STOP_REALTIME" }
        sendCommand(XiaomiWearProtocol.buildRealTimeStatsEnable(enable))
    }

    // L1 Watchface Mass DataUpload State (0x0055, incrementNonce = false)
    private var pendingUploadWatchfaceID: String?
    private var pendingUploadWatchfaceName: String?
    private var pendingUploadData: Data?
    private var uploadPartsQueue: [Data] = []
    private var uploadTotalParts: Int = 0
    private var uploadSentParts: Int = 0
    private var uploadWaitingAck: Bool = false
    private var uploadSendingChunked: Bool = false
    private var uploadCurrentStream: Data?
    private var uploadChunkPayloadSize: Int = 242
    private var uploadAckTimeoutWorkItem: DispatchWorkItem?

    private static let singlePacketAck = Data([0x00, 0x00, 0x03, 0x00])
    private static let chunkStartAck   = Data([0x00, 0x00, 0x01, 0x01])
    private static let chunkEndAck     = Data([0x00, 0x00, 0x01, 0x00])

    override init() {
        super.init()
        configureRxChannels()
        centralManager = CBCentralManager(
            delegate: self,
            queue: nil,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey: Self.bleRestoreIdentifier,
                CBCentralManagerOptionShowPowerAlertKey: true
            ]
        )
    }

    private func configureRxChannels() {
        // 0x0051 命令通道（握手期允许明文，认证成功后开启强制加密校验）
        commandRxChannel.onWriteAck = { [weak self] ack in
            guard let self, let peripheral = self.activePeripheral, peripheral.state == .connected else { return }
            self.writeAckToCharacteristic(ack, char: self.rxCharacteristic, on: peripheral)
        }
        commandRxChannel.maxWriteLengthProvider = { [weak self] in
            self?.activePeripheral?.maximumWriteValueLength(for: .withoutResponse) ?? 20
        }
        commandRxChannel.onDecryptedMessage = { [weak self] plain, _ in
            guard let self else { return }
            self.recordStableDecryptedMessage()
            self.handleDecryptedWatchCommand(plain)
        }
        commandRxChannel.onAuthFailure = { [weak self] reason in
            guard let self else { return }
            // 握手进行中（含 Step 1 -> Step 2 过渡窗）收到旧会话残余 1Hz 加密包属正常现象，绝不能打断当前握手！
            guard self.connectionPhase != .authenticating else { return }
            if self.sessionKeys == nil {
                self.onLog?(.info, "[FE95/0051] 收到旧会话加密推送，准备握手同步密钥")
                self.scheduleAutoHandshakeIfReady(delay: 0.2)
            } else {
                self.triggerAutoRehandshakeIfNeeded(reason: reason)
            }
        }
        commandRxChannel.onLog = { [weak self] dir, msg in
            self?.onLog?(dir, msg)
        }

        // 0x0053 运动健康原始文件通道（始终强制 AES-CCM）
        activityRxChannel.onWriteAck = { [weak self] ack in
            guard let self, let peripheral = self.activePeripheral, peripheral.state == .connected else { return }
            self.writeAckToCharacteristic(ack, char: self.activityCharacteristic, on: peripheral)
        }
        activityRxChannel.maxWriteLengthProvider = { [weak self] in
            self?.activePeripheral?.maximumWriteValueLength(for: .withoutResponse) ?? 20
        }
        activityRxChannel.onDecryptedMessage = { [weak self] plain, _ in
            guard let self else { return }
            self.recordStableDecryptedMessage()
            self.onActivityDecryptedSlice?(plain, self.sessionEpoch)
        }
        activityRxChannel.onAuthFailure = { [weak self] reason in
            guard let self, self.connectionPhase != .authenticating else { return }
            self.triggerAutoRehandshakeIfNeeded(reason: reason)
        }
        activityRxChannel.onFrameAborted = { [weak self] reason in
            self?.onActivityFrameAborted?(reason)
        }
        activityRxChannel.onLog = { [weak self] dir, msg in
            self?.onLog?(dir, msg)
        }
    }

    // MARK: - Discovery & Auto-Connect (Zero Unbind / Safe for NFC Transit Cards)

    /// P1-19 修复：仅检索小米服务 (`0xFE95`, `0xFDAB`) 避免误抓耳机/其他 BLE 设备，并同步返回已取回候选列表消除异步竞态
    @discardableResult
    func retrieveSystemConnectedWatches(autoConnectIfKeyPresent: Bool = false) -> [DiscoveredWatch] {
        guard centralManager.state == .poweredOn else {
            onLog?(.warn, "系统蓝牙未开启或未授权 (state=\(centralManager.state.rawValue))")
            return []
        }
        let services = [K65UUID.xiaomiService, K65UUID.xiaomiWearService]
        let connected = centralManager.retrieveConnectedPeripherals(withServices: services)
        var results: [DiscoveredWatch] = []
        var preferredID: UUID? = nil

        for p in connected {
            let name = p.name ?? "已连系统设备 (\(p.identifier.uuidString.prefix(6)))"
            peripheralsByID[p.identifier] = p
            let isWatch = name.localizedCaseInsensitiveContains("Redmi Watch")
                || name.localizedCaseInsensitiveContains("Watch")
                || name.localizedCaseInsensitiveContains("Xiaomi")
            if isWatch && preferredID == nil {
                preferredID = p.identifier
            }
            let entry = DiscoveredWatch(
                id: p.identifier,
                name: name,
                rssi: 0,
                advertisesXiaomiService: true,
                advertisesFDAB: true,
                productID: isWatch ? K65UUID.productID : nil,
                macAddress: nil,
                isSystemConnected: true
            )
            results.append(entry)
            upsertDiscovered(entry)
        }

        if !results.isEmpty {
            onLog?(.rx, "已从 iOS 共享 GATT 池零断连取回 \(results.count) 台系统已连小米手表")
            if autoConnectIfKeyPresent,
               !isUserInitiatedDisconnect,
               activePeripheral == nil,
               KeychainStore.loadAuthKey() != nil,
               let targetID = preferredID ?? connected.first?.identifier {
                connect(deviceID: targetID)
            }
        } else {
            onLog?(.info, "系统 GATT 池暂未返回已连小米手表，可点击扫描或确认手表处于蓝牙连接状态")
        }
        return results
    }

    func startScan(xiaomiServiceOnly: Bool = false) {
        guard centralManager.state == .poweredOn else {
            onLog?(.warn, "系统蓝牙未开启或未授权 (state=\(centralManager.state.rawValue))")
            return
        }
        filterXiaomiOnly = xiaomiServiceOnly
        discoveredDevices.removeAll()
        peripheralsByID.removeAll()
        connectionPhase = .scanning

        _ = retrieveSystemConnectedWatches(autoConnectIfKeyPresent: false)

        centralManager.scanForPeripherals(withServices: nil, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: false
        ])
        onLog?(.info, xiaomiServiceOnly
            ? "开始全量扫描并按 ServiceData[FE95/FDAB] 筛选 Redmi Watch 2…"
            : "开始扫描附近全部蓝牙手表设备…")
    }

    func stopScan() {
        centralManager.stopScan()
        if connectionPhase == .scanning {
            if activePeripheral?.state == .connected {
                connectionPhase = isAuthenticated ? .authenticated : .connected
            } else {
                connectionPhase = .demoPreview
            }
        }
    }

    func connect(deviceID: UUID) {
        guard let peripheral = peripheralsByID[deviceID] else {
            onLog?(.warn, "未在扫描列表中找到目标设备")
            return
        }
        isUserInitiatedDisconnect = false
        cancelAutoReconnect()
        isAutoReconnecting = false
        rapidDisconnectStreak = 0
        centralManager.stopScan()
        if let prev = activePeripheral, prev.identifier != peripheral.identifier {
            centralManager.cancelPeripheralConnection(prev)
        }
        activePeripheral = peripheral
        activePeripheral?.delegate = self
        connectedDeviceName = peripheral.name ?? "Redmi Watch 2"
        if let meta = discoveredDevices.first(where: { $0.id == deviceID }) {
            hardwareInfo.macAddress = meta.macAddress ?? hardwareInfo.macAddress
            hardwareInfo.productID = meta.productID ?? hardwareInfo.productID
        }
        connectionPhase = .connecting
        onLog?(.info, "正在连接 \(connectedDeviceName) (\(deviceID.uuidString.prefix(8))…) — 准备订阅 FE95/0051+0052 并自动握手")
        centralManager.connect(peripheral, options: nil)
    }

    func disconnect() {
        isUserInitiatedDisconnect = true
        cancelAutoReconnect()
        isAutoReconnecting = false
        rapidDisconnectStreak = 0
        if let peripheral = activePeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        clearLiveChannels()
        activePeripheral = nil
        connectionPhase = .demoPreview
        onLog?(.info, "已断开蓝牙连接，切换回本地预览模式（手表绑定与 2 张 NFC 交通卡不受影响）")
    }

    func readSafeDeviceInfo() {
        guard let peripheral = activePeripheral, peripheral.state == .connected else {
            onLog?(.warn, "当前未连接手表，无法执行只读特征查询")
            return
        }
        guard !safeReadCharacteristics.isEmpty else {
            peripheral.discoverServices(nil)
            return
        }
        for char in safeReadCharacteristics {
            peripheral.readValue(for: char)
        }
        onLog?(.info, "已发起 \(safeReadCharacteristics.count) 项公开只读查询（180A + FDAB/0001 + FE95/0050）")
    }

    // MARK: - 2-Step miwear-auth Handshake (`1,26` -> `1,27` -> AES-128-CCM)

    func initiateAuthHandshakeIfAvailable(channel: K65WriteChannel? = nil) {
        startEncryptedHandshake(isAutoRecovery: false)
    }

    /// 供用户手动点「同步手表」时打破会话冲突暂停并强制重建加密会话
    func forceManualRehandshake() {
        startEncryptedHandshake(isAutoRecovery: false)
    }

    /// 仅在连续稳定通信（认证满 15 秒且成功解密 >= 3 条业务消息）后才清零冲突退避计数
    private func recordStableDecryptedMessage() {
        guard isAuthenticated else { return }
        cleanRxMessagesInSession += 1
        if let authedAt = sessionAuthenticatedAt,
           Date().timeIntervalSince(authedAt) >= 15.0,
           cleanRxMessagesInSession >= 3 {
            rehandshakeFailureStreak = 0
            rapidDisconnectStreak = 0
            sessionContentionWarning = nil
        }
    }

    private func endAutoReconnectBackgroundTask() {
        if autoReconnectBgTaskID != .invalid {
            let id = autoReconnectBgTaskID
            autoReconnectBgTaskID = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
    }

    private func cancelAutoReconnect() {
        autoReconnectWorkItem?.cancel()
        autoReconnectWorkItem = nil
        endAutoReconnectBackgroundTask()
    }

    private func persistLastPeripheralUUID(_ id: UUID) {
        UserDefaults.standard.set(id.uuidString, forKey: Self.lastPeripheralUUIDKey)
    }

    private func loadLastPeripheralUUID() -> UUID? {
        guard let raw = UserDefaults.standard.string(forKey: Self.lastPeripheralUUIDKey) else { return nil }
        return UUID(uuidString: raw)
    }

    /// 立即向 CoreBluetooth 提交持久低功耗挂起连接（确保 iOS 挂起进程前内核始终持有待连请求）
    private func submitPendingReconnectNow(for peripheral: CBPeripheral, reason: String) {
        cancelAutoReconnect()
        guard !isUserInitiatedDisconnect,
              KeychainStore.loadAuthKey() != nil,
              centralManager.state == .poweredOn else {
            isAutoReconnecting = false
            return
        }
        guard peripheral.state != .connected else {
            isAutoReconnecting = false
            return
        }
        activePeripheral = peripheral
        peripheral.delegate = self
        peripheralsByID[peripheral.identifier] = peripheral
        isAutoReconnecting = true
        connectionPhase = .connecting
        onLog?(.info, reason)
        centralManager.connect(peripheral, options: nil)
    }

    /// 进入后台或后台任务即将到期时，将仍在退避定时中且未触发熔断的自动重连立即转为 CoreBluetooth 持久 connect 请求
    private func flushPendingAutoReconnectForBackground() {
        guard autoReconnectWorkItem != nil,
              rapidDisconnectStreak <= maxRapidAutoReconnectStreak,
              let target = activePeripheral,
              target.state != .connected else {
            return
        }
        submitPendingReconnectNow(
            for: target,
            reason: "[自动重连] 转入后台/防挂起，立即向 CoreBluetooth 挂起持久低功耗重连"
        )
    }

    /// 断连或启动离线时向 CoreBluetooth 挂起零轮询低功耗自动连接（支持有界退避、省电熔断与防挂起失联）
    private func scheduleBackgroundAutoReconnect(for peripheral: CBPeripheral, isRapidFailure: Bool) {
        guard !isUserInitiatedDisconnect,
              KeychainStore.loadAuthKey() != nil,
              centralManager.state == .poweredOn else {
            isAutoReconnecting = false
            return
        }
        cancelAutoReconnect()
        activePeripheral = peripheral
        peripheral.delegate = self
        peripheralsByID[peripheral.identifier] = peripheral

        if isRapidFailure {
            rapidDisconnectStreak += 1
            if rapidDisconnectStreak > maxRapidAutoReconnectStreak {
                isAutoReconnecting = false
                connectionPhase = .disconnected
                onLog?(.warn, "[自动重连] 连续 \(rapidDisconnectStreak) 次短时断连/连接失败，已触发省电熔断暂停自动重连（回到前台或手动连接后恢复）")
                return
            }

            let inBackground = isRealtimeStreamPausedForBackground
                || (Thread.isMainThread && UIApplication.shared.applicationState == .background)
            let delay: TimeInterval = inBackground
                ? min(6.0, 2.0 * Double(rapidDisconnectStreak))
                : min(30.0, 5.0 * Double(rapidDisconnectStreak))
            isAutoReconnecting = true
            connectionPhase = .disconnected
            onLog?(.info, "[自动重连] \(inBackground ? "后台" : "前台")短时断连（第 \(rapidDisconnectStreak)/\(maxRapidAutoReconnectStreak) 次），将在 \(Int(delay)) 秒后挂起低功耗重连")

            let targetID = peripheral.identifier
            autoReconnectBgTaskID = UIApplication.shared.beginBackgroundTask(withName: "GlacierWatch.BLEAutoReconnectDelay") { [weak self] in
                let finish: () -> Void = {
                    guard let self else { return }
                    self.flushPendingAutoReconnectForBackground()
                    self.endAutoReconnectBackgroundTask()
                }
                if Thread.isMainThread {
                    finish()
                } else {
                    DispatchQueue.main.async(execute: finish)
                }
            }
            if inBackground && autoReconnectBgTaskID == .invalid {
                // 极端情况下系统未分配后台缓冲任务时，仍在熔断上限内立即提交持久 connect 避免挂起失联
                submitPendingReconnectNow(
                    for: peripheral,
                    reason: "[自动重连] 后台短时断连（第 \(rapidDisconnectStreak)/\(maxRapidAutoReconnectStreak) 次，无额外后台任务额度），立即挂起持久低功耗重连"
                )
                return
            }

            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                guard !self.isUserInitiatedDisconnect,
                      self.centralManager.state == .poweredOn,
                      self.activePeripheral?.identifier == targetID,
                      self.rapidDisconnectStreak <= self.maxRapidAutoReconnectStreak,
                      peripheral.state != .connected else {
                    self.cancelAutoReconnect()
                    return
                }
                self.submitPendingReconnectNow(
                    for: peripheral,
                    reason: "[自动重连] 已向 iOS 挂起低功耗重连（手表回范围自动恢复）"
                )
            }
            autoReconnectWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            rapidDisconnectStreak = 0
            submitPendingReconnectNow(
                for: peripheral,
                reason: "[自动重连] 手表离开范围或链路中断，已向 iOS 挂起零轮询后台自动重连"
            )
        }
    }

    private func attemptRestoreOrPendingReconnectOnPowerOn() {
        let restored = pendingRestoredPeripherals
        pendingRestoredPeripherals.removeAll()

        if !restored.isEmpty {
            let preferred = restored.first(where: { $0.state == .connected })
                ?? restored.first(where: { $0.state == .connecting })
                ?? restored.first
            if let p = preferred {
                peripheralsByID[p.identifier] = p
                activePeripheral = p
                p.delegate = self
                connectedDeviceName = p.name ?? "Redmi Watch 2"
                isUserInitiatedDisconnect = false
                persistLastPeripheralUUID(p.identifier)
                switch p.state {
                case .connected:
                    cancelAutoReconnect()
                    isAutoReconnecting = false
                    clearLiveChannels()
                    discoveredServiceUUIDs.removeAll()
                    discoveredGATTDetails.removeAll()
                    lastConnectedAt = Date()
                    connectionPhase = .connected
                    onLog?(.rx, "[后台恢复] CoreBluetooth 已接管在线连接：\(connectedDeviceName)，重建特征与加密通道…")
                    p.discoverServices(nil)
                case .connecting:
                    isAutoReconnecting = true
                    connectionPhase = .connecting
                    onLog?(.info, "[后台恢复] 已恢复挂起的后台蓝牙连接请求：\(connectedDeviceName)")
                default:
                    if KeychainStore.loadAuthKey() != nil {
                        scheduleBackgroundAutoReconnect(for: p, isRapidFailure: false)
                    }
                }
                return
            }
        }

        // 常规冷启动：先从系统共享 GATT 池零断连拉起，再兜底挂起上次记住的 K65 外设
        _ = retrieveSystemConnectedWatches(autoConnectIfKeyPresent: true)
        if activePeripheral == nil,
           !isUserInitiatedDisconnect,
           KeychainStore.loadAuthKey() != nil,
           let savedUUID = loadLastPeripheralUUID(),
           let saved = centralManager.retrievePeripherals(withIdentifiers: [savedUUID]).first {
            peripheralsByID[saved.identifier] = saved
            connectedDeviceName = saved.name ?? "Redmi Watch 2"
            onLog?(.info, "[自动重连] 发现上次绑定外设 \(connectedDeviceName)，挂起低功耗自动连接")
            scheduleBackgroundAutoReconnect(for: saved, isRapidFailure: false)
        }
    }

    private func cancelScheduledRehandshake() {
        scheduledRehandshakeWorkItem?.cancel()
        scheduledRehandshakeWorkItem = nil
    }

    private func cancelHandshakeDeadline() {
        handshakeDeadlineWorkItem?.cancel()
        handshakeDeadlineWorkItem = nil
    }

    private func cancelTxQuarantine() {
        txQuarantineWorkItem?.cancel()
        txQuarantineWorkItem = nil
        txQuarantineUntil = nil
        isTxQuarantined = false
    }

    private func enterLateAckQuarantine(duration: TimeInterval = 1.6) {
        let targetUntil = Date().addingTimeInterval(duration)
        if let existing = txQuarantineUntil, existing >= targetUntil, isTxQuarantined {
            return
        }
        txQuarantineUntil = targetUntil
        isTxQuarantined = true
        txQuarantineWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.isTxQuarantined = false
            self.txQuarantineUntil = nil
            self.txQuarantineWorkItem = nil
            self.drainTxQueue()
        }
        txQuarantineWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, targetUntil.timeIntervalSinceNow), execute: work)
    }

    /// 统一清理在途事务：只要该事务曾向 BLE 发包上空（或调用方传入已发包标记），强制进入 1.6s 迟到 ACK 隔离窗口
    private func abandonInFlightTxAndQuarantineIfSent(extraSentFlag: Bool = false) {
        let everSent = extraSentFlag || (inFlightTx?.hasSentAnyPacketToBLE == true)
        if let flight = inFlightTx {
            purgeQueuedWrites(forTxID: flight.txID)
        }
        inFlightTx = nil
        authStep2TxID = nil
        pendingAuthStep2Insert = false
        if everSent {
            enterLateAckQuarantine(duration: 1.6)
        }
    }

    /// R2-05 修复：握手失败/拒绝/业务超时统一状态回收并清零 `pendingPhoneNonce`，迟到挑战绝不能复活已结束握手！
    private func failHandshake(reason: String, hadDispatchedWirePacket: Bool = false) {
        cancelHandshakeDeadline()
        cancelAckTimeout()
        cancelTxHardDeadline()
        abandonInFlightTxAndQuarantineIfSent(extraSentFlag: hadDispatchedWirePacket)
        pendingPhoneNonce = nil
        handshakeStartedAt = nil
        isAwaitingAuthConfirm = false
        isAuthenticated = false
        sessionKeys = nil
        sessionAuthenticatedAt = nil
        cleanRxMessagesInSession = 0
        pendingFrames.removeAll { !$0.requiresEncryption }
        connectionPhase = (activePeripheral?.state == .connected) ? .connected : .disconnected
        onLog?(.warn, "[AUTH] 握手终止：\(reason)")
    }

    private func scheduleHandshakeDeadline(epoch: UInt64, timeout: TimeInterval = 8.0) {
        cancelHandshakeDeadline()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.sessionEpoch == epoch,
                  self.connectionPhase == .authenticating,
                  !self.isAuthenticated else { return }
            self.failHandshake(reason: "握手业务响应超时 (\(Int(timeout))s)，已恢复可重连状态")
        }
        handshakeDeadlineWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    func startEncryptedHandshake(isAutoRecovery: Bool = false) {
        guard let hexKey = KeychainStore.loadAuthKey(),
              let keyData = KeychainStore.hexToData(hexKey),
              keyData.count >= 16 else {
            onLog?(.info, "尚未配置 32 位 Auth Key；请先在「蓝牙配对」页粘贴密钥以启用 AES-128-CCM 加密通道")
            return
        }

        guard let peripheral = activePeripheral,
              peripheral.state == .connected,
              txCharacteristic != nil || channelCharacteristics[.fe95Data0052] != nil else {
            onLog?(.warn, "蓝牙尚未就绪 FE95/0052 通道，待连接完成后将自动发起加密握手")
            return
        }

        cancelScheduledRehandshake()
        cancelHandshakeDeadline()
        cancelAckTimeout()
        cancelTxHardDeadline()
        // R2-03 修复：若本次重握手放弃了已发包上空的旧事务，主动建立 1.6s 迟到 ACK 隔离窗口；同时保留尚未到期的已有隔离窗口
        if let until = txQuarantineUntil, Date() >= until {
            cancelTxQuarantine()
        }
        abandonInFlightTxAndQuarantineIfSent()
        writeBackpressureQueue.removeAll()
        sessionEpoch &+= 1
        let currentEpoch = sessionEpoch
        handshakeStartedAt = Date()
        sessionAuthenticatedAt = nil
        cleanRxMessagesInSession = 0
        commandRxChannel.requireEncryption = false
        commandRxChannel.reset(incrementGeneration: true)
        activityRxChannel.reset(incrementGeneration: true)
        if !isAutoRecovery {
            rehandshakeFailureStreak = 0
            sessionContentionWarning = nil
            onRehandshakeStarted?("手动重握手")
        }

        pendingFrames.removeAll { !$0.requiresEncryption }
        if !pendingFrames.isEmpty {
            let carry = pendingFrames.filter(\.requiresEncryption)
            deferredEncryptedFrames.append(contentsOf: carry)
            pendingFrames.removeAll()
        }

        isAuthenticated = false
        isAwaitingAuthConfirm = false
        sessionKeys = nil
        encryptedIndex = 1
        connectionPhase = .authenticating
        scheduleHandshakeDeadline(epoch: currentEpoch, timeout: 8.0)

        let nonce = XiaomiCrypto.randomNonce(length: 16)
        pendingPhoneNonce = nonce
        let step1 = XiaomiWearProtocol.buildAuthAppVerify(phoneNonce: nonce)
        onLog?(.info, isAutoRecovery
            ? "检测到会话密钥变更，正在自动重新执行 miwear-auth 双向握手…"
            : "开始执行 miwear-auth Step 1 挑战握手 (FE95/0052 -> 1,26)…")

        pendingFrames.insert(step1, at: 0)
        drainTxQueue()
    }

    /// 正常 Nonce 索引接近上限时的主动轮换握手：独立于小米运动健康争抢退避策略，避免 deferred 队列饥饿卡死
    private func startNonceRotationRehandshake() {
        onLog?(.info, "[加密索引轮换] 发送索引已达 \(encryptedIndex)，主动执行密钥轮换握手")
        onRehandshakeStarted?("加密索引轮换")
        startEncryptedHandshake(isAutoRecovery: false)
    }

    /// P1-06 修复：会话争抢指数退避（带到期自动重试调度；达上限时显式失效当前加密会话，待用户手动同步即可重建）
    private func triggerAutoRehandshakeIfNeeded(reason: String) {
        guard KeychainStore.loadAuthKey() != nil else { return }
        if rehandshakeFailureStreak >= maxAutoRehandshakeStreak {
            cancelScheduledRehandshake()
            cancelHandshakeDeadline()
            cancelAckTimeout()
            cancelTxHardDeadline()
            abandonInFlightTxAndQuarantineIfSent()
            handshakeStartedAt = nil
            writeBackpressureQueue.removeAll()
            isAuthenticated = false
            isAwaitingAuthConfirm = false
            sessionKeys = nil
            sessionAuthenticatedAt = nil
            cleanRxMessagesInSession = 0
            if activePeripheral?.state == .connected {
                connectionPhase = .connected
            }
            let msg = "检测到与小米运动健康并发争夺蓝牙加密会话，已暂停自动重握手；请关闭官方 App 后台后手动点「同步手表」"
            if sessionContentionWarning != msg {
                sessionContentionWarning = msg
                onLog?(.warn, "[\(reason)] \(msg)")
                onRehandshakeStarted?("会话冲突已暂停")
            }
            return
        }

        let backoffSeconds: TimeInterval = rehandshakeFailureStreak == 0 ? 3.0 : (rehandshakeFailureStreak == 1 ? 10.0 : 30.0)
        let now = Date()
        let elapsed = now.timeIntervalSince(lastAutoRehandshakeAt)
        if elapsed < backoffSeconds {
            // 未到退避窗口：安排带 epoch 校验的到期自动重试（绝不静默丢弃恢复）
            guard scheduledRehandshakeWorkItem == nil else { return }
            let remaining = max(0.2, backoffSeconds - elapsed)
            let expectedEpoch = sessionEpoch
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.scheduledRehandshakeWorkItem = nil
                guard self.sessionEpoch == expectedEpoch,
                      self.activePeripheral?.state == .connected,
                      self.connectionPhase != .authenticating else { return }
                self.triggerAutoRehandshakeIfNeeded(reason: reason)
            }
            scheduledRehandshakeWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
            return
        }

        cancelScheduledRehandshake()
        lastAutoRehandshakeAt = now
        rehandshakeFailureStreak += 1
        onLog?(.warn, "[\(reason)] 第 \(rehandshakeFailureStreak)/\(maxAutoRehandshakeStreak) 次自动重握手（退避 \(Int(backoffSeconds))s）以恢复加密会话…")
        onRehandshakeStarted?(reason)
        startEncryptedHandshake(isAutoRecovery: true)
    }

    // MARK: - Command Dispatch & L1 Framing (`XiaomiCharacteristicV1`)

    func sendCommand(_ command: K65CommandFrame, channel: K65WriteChannel? = nil) {
        if let explicit = channel, (explicit == .fdabData0003 || explicit == .fdabControl0002) {
            sendRawFrameOnChannel(command, channel: explicit)
            return
        }

        // 若尚未连接，尝试自动零断连取回系统已连手表并将指令放入握手后待发队列
        if activePeripheral == nil || activePeripheral?.state != .connected {
            if command.requiresEncryption && KeychainStore.loadAuthKey() != nil {
                deferredEncryptedFrames.append(command)
                if activePeripheral == nil {
                    _ = retrieveSystemConnectedWatches(autoConnectIfKeyPresent: true)
                }
            }
            onLog?(.tx, "[待连缓存/预览 FE95/0052] \(command.firmwareSymbol) | \(command.summary)")
            return
        }

        guard txCharacteristic != nil || channelCharacteristics[.fe95Data0052] != nil else {
            if command.requiresEncryption {
                deferredEncryptedFrames.append(command)
            }
            return
        }

        if command.requiresEncryption && (!isAuthenticated || sessionKeys == nil) {
            if KeychainStore.loadAuthKey() != nil {
                deferredEncryptedFrames.append(command)
                if connectionPhase != .authenticating {
                    startEncryptedHandshake(isAutoRecovery: false)
                }
                return
            } else {
                onLog?(.warn, "未配置 32 位 Auth Key，无法加密发送：\(command.summary)")
                return
            }
        }

        pendingFrames.append(command)
        drainTxQueue()
    }

    func enqueueCommands(_ commands: [K65CommandFrame]) {
        for cmd in commands {
            sendCommand(cmd)
        }
    }

    func sendRawHex(_ hex: String, channel: K65WriteChannel? = nil) -> Bool {
        guard let data = KeychainStore.hexToData(hex) else {
            onLog?(.warn, "无效十六进制载荷：\(hex)")
            return false
        }
        let target = channel ?? selectedWriteChannel
        let rawFrame = K65CommandFrame(
            summary: "实验室原始载荷 (\(data.count)B -> \(target.shortLabel))",
            firmwareSymbol: "LAB_RAW_WRITE",
            payload: data,
            requiresEncryption: false
        )
        sendRawFrameOnChannel(rawFrame, channel: target)
        return true
    }

    private func sendRawFrameOnChannel(_ command: K65CommandFrame, channel: K65WriteChannel) {
        guard let peripheral = activePeripheral,
              peripheral.state == .connected,
              let char = channelCharacteristics[channel] else {
            onLog?(.tx, "[预览模拟 \(channel.shortLabel)] \(command.summary)")
            return
        }
        let writeType: CBCharacteristicWriteType = char.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        peripheral.writeValue(command.payload, for: char, type: writeType)
        onLog?(.tx, "[RAW \(channel.shortLabel)] \(command.summary) | hex=\(command.payload.hexString)")
    }

    // MARK: - CoreBluetooth Write Backpressure Scheduler (P1-04: 绑定 epoch/txID，实际写出后才启动 ACK 计时)

    private func enqueueBLEWrite(
        _ data: Data,
        for char: CBCharacteristic,
        on peripheral: CBPeripheral,
        isPriorityAck: Bool = false,
        txID: UInt64? = nil,
        startsAckTimeoutContext: String? = nil,
        startsAckTimeoutDelay: TimeInterval? = nil
    ) {
        let writeType: CBCharacteristicWriteType = char.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        let item = QueuedBLEWrite(
            peripheralID: peripheral.identifier,
            epoch: sessionEpoch,
            txID: txID,
            data: data,
            characteristic: char,
            writeType: writeType,
            isPriorityAck: isPriorityAck,
            startsAckTimeoutContext: startsAckTimeoutContext,
            startsAckTimeoutDelay: startsAckTimeoutDelay
        )
        if isPriorityAck {
            // ACK/NACK 优先插入所有非 ACK 普通载荷之前
            if let firstNonAck = writeBackpressureQueue.firstIndex(where: { !$0.isPriorityAck }) {
                writeBackpressureQueue.insert(item, at: firstNonAck)
            } else {
                writeBackpressureQueue.append(item)
            }
        } else {
            writeBackpressureQueue.append(item)
        }
        flushBLEWriteQueue(on: peripheral)
    }

    private func purgeQueuedWrites(forTxID txID: UInt64) {
        writeBackpressureQueue.removeAll { $0.txID == txID }
    }

    private func flushBLEWriteQueue(on peripheral: CBPeripheral) {
        guard peripheral.state == .connected,
              activePeripheral?.identifier == peripheral.identifier else {
            writeBackpressureQueue.removeAll()
            return
        }
        while !writeBackpressureQueue.isEmpty {
            let next = writeBackpressureQueue[0]
            // 清理不属于当前外设、当前会话 epoch 或已被放弃的 TX 事务的过期包，防止串帧与错配 ACK！
            if next.peripheralID != peripheral.identifier || next.epoch != sessionEpoch {
                writeBackpressureQueue.removeFirst()
                continue
            }
            if let itemTxID = next.txID {
                guard let flight = inFlightTx, flight.txID == itemTxID else {
                    writeBackpressureQueue.removeFirst()
                    continue
                }
                // R2-04 修复：恢复可写时先拒绝已超过事务硬截止时间的背压包，绝不发送过期包！
                if Date() >= flight.hardDeadlineAt {
                    failInFlightTx(reason: "背压排队超过事务硬截止时限")
                    return
                }
            }
            if next.writeType == .withoutResponse && !peripheral.canSendWriteWithoutResponse {
                // 等待 peripheralIsReady(toSendWriteWithoutResponse:) 唤醒继续写
                break
            }
            writeBackpressureQueue.removeFirst()
            peripheral.writeValue(next.data, for: next.characteristic, type: next.writeType)
            if let itemTxID = next.txID,
               var flight = inFlightTx,
               flight.txID == itemTxID,
               flight.epoch == sessionEpoch {
                // 单向置 true：只要该事务有任何字节（含首包/起始帧/部分分片）真正写出，即永久记录！
                flight.hasSentAnyPacketToBLE = true
                if let ctx = next.startsAckTimeoutContext,
                   let delay = next.startsAckTimeoutDelay {
                    flight.isStageDispatchedToBLE = true
                    inFlightTx = flight
                    scheduleAckTimeout(forTxID: itemTxID, context: ctx, delay: delay)
                } else {
                    inFlightTx = flight
                }
            }
        }
    }

    private func drainTxQueue() {
        guard !isTxQuarantined else { return }
        guard inFlightTx == nil else { return }
        guard !pendingFrames.isEmpty else { return }
        guard let peripheral = activePeripheral,
              peripheral.state == .connected,
              let txChar = txCharacteristic ?? channelCharacteristics[.fe95Data0052] else {
            pendingFrames.removeAll()
            return
        }

        let cmd = pendingFrames.removeFirst()
        let writeType: CBCharacteristicWriteType = txChar.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        let maxWrite = max(20, min(509, peripheral.maximumWriteValueLength(for: writeType)))

        // 1. 明文单帧（握手 Step 1 & Step 2）：00 00 02 02 + plainProtobuf
        if !cmd.requiresEncryption {
            var packet = Data([0x00, 0x00, 0x02, 0x02])
            packet.append(cmd.payload)
            nextTxID &+= 1
            let txID = nextTxID
            if pendingAuthStep2Insert {
                pendingAuthStep2Insert = false
                authStep2TxID = txID
            }
            let hardDeadline = Date().addingTimeInterval(6.0)
            inFlightTx = InFlightTx(
                txID: txID,
                command: cmd,
                epoch: sessionEpoch,
                wireSinglePacket: packet,
                chunkStartFrame: nil,
                chunkStream: nil,
                chunkPayloadSize: 0,
                stage: .waitingSingleAck,
                retriesRemaining: 1,
                chunkEndRetriesRemaining: 0,
                nackResendBudget: 0,
                hardDeadlineAt: hardDeadline,
                hasSentAnyPacketToBLE: false,
                hadTimeoutRetransmission: false,
                isStageDispatchedToBLE: false
            )
            scheduleTxHardDeadline(forTxID: txID, at: hardDeadline)
            enqueueBLEWrite(
                packet,
                for: txChar,
                on: peripheral,
                txID: txID,
                startsAckTimeoutContext: cmd.summary,
                startsAckTimeoutDelay: 1.5
            )
            onLog?(.tx, "[FE95/0052 明文L1] \(cmd.summary) (\(packet.count)B)")
            return
        }

        // 2. AES-128-CCM 加密业务帧（P1-07: 计数器临近上限时走独立密钥轮换，不受会话冲突退避阻塞）
        guard let keys = sessionKeys else {
            deferredEncryptedFrames.insert(cmd, at: 0)
            return
        }
        if encryptedIndex >= 60_000 {
            deferredEncryptedFrames.insert(cmd, at: 0)
            startNonceRotationRehandshake()
            return
        }

        let idx = encryptedIndex
        guard let encrypted = XiaomiCrypto.encryptPayload(cmd.payload, keys: keys, index: UInt32(idx)) else {
            onLog?(.warn, "AES-128-CCM 加密失败：\(cmd.summary)")
            onCommandDeliveryFailed?(cmd, "AES-128-CCM 加密失败")
            drainTxQueue()
            return
        }
        encryptedIndex &+= 1
        nextTxID &+= 1
        let txID = nextTxID

        if encrypted.count + 6 <= maxWrite {
            var packet = Data([
                0x00, 0x00, 0x02, 0x01,
                UInt8(idx & 0xFF),
                UInt8((idx >> 8) & 0xFF)
            ])
            packet.append(encrypted)
            let hardDeadline = Date().addingTimeInterval(6.0)
            inFlightTx = InFlightTx(
                txID: txID,
                command: cmd,
                epoch: sessionEpoch,
                wireSinglePacket: packet,
                chunkStartFrame: nil,
                chunkStream: nil,
                chunkPayloadSize: 0,
                stage: .waitingSingleAck,
                retriesRemaining: 1,
                chunkEndRetriesRemaining: 0,
                nackResendBudget: 0,
                hardDeadlineAt: hardDeadline,
                hasSentAnyPacketToBLE: false,
                hadTimeoutRetransmission: false,
                isStageDispatchedToBLE: false
            )
            scheduleTxHardDeadline(forTxID: txID, at: hardDeadline)
            enqueueBLEWrite(
                packet,
                for: txChar,
                on: peripheral,
                txID: txID,
                startsAckTimeoutContext: cmd.summary,
                startsAckTimeoutDelay: 1.5
            )
            onLog?(.tx, "[FE95/0052 加密#\(idx)] \(cmd.summary) (\(packet.count)B)")
        } else {
            var stream = Data([UInt8(idx & 0xFF), UInt8((idx >> 8) & 0xFF)])
            stream.append(encrypted)
            let chunkPayloadSize = max(18, maxWrite - 2)
            let totalChunks = UInt16((stream.count + chunkPayloadSize - 1) / chunkPayloadSize)
            let startReq = Data([
                0x00, 0x00, 0x00, 0x01,
                UInt8(totalChunks & 0xFF),
                UInt8((totalChunks >> 8) & 0xFF)
            ])
            let hardDeadline = Date().addingTimeInterval(15.0)
            inFlightTx = InFlightTx(
                txID: txID,
                command: cmd,
                epoch: sessionEpoch,
                wireSinglePacket: nil,
                chunkStartFrame: startReq,
                chunkStream: stream,
                chunkPayloadSize: chunkPayloadSize,
                stage: .waitingChunkStartAck,
                retriesRemaining: 1,
                chunkEndRetriesRemaining: 1,
                nackResendBudget: 5,
                hardDeadlineAt: hardDeadline,
                hasSentAnyPacketToBLE: false,
                hadTimeoutRetransmission: false,
                isStageDispatchedToBLE: false
            )
            scheduleTxHardDeadline(forTxID: txID, at: hardDeadline)
            enqueueBLEWrite(
                startReq,
                for: txChar,
                on: peripheral,
                txID: txID,
                startsAckTimeoutContext: "\(cmd.summary) [分片请求 \(totalChunks)片]",
                startsAckTimeoutDelay: 2.0
            )
            onLog?(.tx, "[FE95/0052 分片起始#\(idx)] \(cmd.summary) (\(stream.count)B / \(totalChunks)片)")
        }
    }

    private func sendTxChunks(indices: [Int]? = nil) {
        guard var flight = inFlightTx,
              flight.epoch == sessionEpoch,
              let stream = flight.chunkStream,
              let peripheral = activePeripheral,
              peripheral.state == .connected,
              let txChar = txCharacteristic ?? channelCharacteristics[.fe95Data0052] else {
            if let old = inFlightTx {
                purgeQueuedWrites(forTxID: old.txID)
            }
            inFlightTx = nil
            drainTxQueue()
            return
        }

        cancelAckTimeout()
        purgeQueuedWrites(forTxID: flight.txID)
        flight.stage = .waitingChunkEndAck
        flight.isStageDispatchedToBLE = false
        inFlightTx = flight

        let chunkSize = flight.chunkPayloadSize
        let totalCount = (stream.count + chunkSize - 1) / chunkSize
        let targetOneBasedIndices = (indices ?? Array(1...max(1, totalCount))).filter { oneBased in
            let z = oneBased - 1
            return z >= 0 && (z * chunkSize) < stream.count
        }
        guard !targetOneBasedIndices.isEmpty else {
            failInFlightTx(reason: "分片索引越界")
            return
        }

        // 仅在最后一片真正提交给 CoreBluetooth 后才标记 isDispatchedToBLE 并启动结束 ACK 超时
        for (pos, oneBased) in targetOneBasedIndices.enumerated() {
            let zeroIdx = oneBased - 1
            let start = zeroIdx * chunkSize
            let end = min(start + chunkSize, stream.count)
            let cU16 = UInt16(oneBased)
            var pkt = Data([UInt8(cU16 & 0xFF), UInt8((cU16 >> 8) & 0xFF)])
            pkt.append(stream.subdata(in: start..<end))
            let isLast = (pos == targetOneBasedIndices.count - 1)
            enqueueBLEWrite(
                pkt,
                for: txChar,
                on: peripheral,
                txID: flight.txID,
                startsAckTimeoutContext: isLast ? "\(flight.command.summary) [分片结束等待 00 00 01 00]" : nil,
                startsAckTimeoutDelay: isLast ? 2.5 : nil
            )
        }
    }

    /// R2-04 修复：独立事务硬截止定时器，覆盖背压排队 + 分片写出 + ACK 等待全生命周期，绝不因背压永久卡死！
    private func scheduleTxHardDeadline(forTxID txID: UInt64, at deadline: Date) {
        cancelTxHardDeadline()
        let expectedEpoch = sessionEpoch
        let remaining = max(0.1, deadline.timeIntervalSinceNow)
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.sessionEpoch == expectedEpoch,
                  let flight = self.inFlightTx,
                  flight.txID == txID else { return }
            self.failInFlightTx(reason: "事务超过硬截止时限（含背压等待）")
        }
        txHardDeadlineWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
    }

    private func cancelTxHardDeadline() {
        txHardDeadlineWorkItem?.cancel()
        txHardDeadlineWorkItem = nil
    }

    private func failInFlightTx(reason: String) {
        cancelAckTimeout()
        cancelTxHardDeadline()
        guard let flight = inFlightTx else { return }
        // R2-03 修复：严格按单向 `hasSentAnyPacketToBLE` 判断是否曾向 BLE 发过包，杜绝重试/分片重发清零标志而绕过迟到 ACK 隔离！
        let everSentOnAir = flight.hasSentAnyPacketToBLE
        let failedCmd = flight.command
        if authStep2TxID == flight.txID {
            authStep2TxID = nil
        }
        purgeQueuedWrites(forTxID: flight.txID)
        inFlightTx = nil
        onLog?(.warn, "[FE95/0052] 命令投递失败（\(reason)）：\(failedCmd.summary)")
        onCommandDeliveryFailed?(failedCmd, reason)

        // R2-05 + R2-03 修复：握手帧失败时回收 `.authenticating` 状态，并若曾发包上空则同样保持 1.6s 迟到 ACK 隔离！
        if !failedCmd.requiresEncryption && connectionPhase == .authenticating {
            failHandshake(reason: "握手帧投递失败(\(reason))", hadDispatchedWirePacket: everSentOnAir)
            return
        }

        // R2-03 修复：若曾写出给 BLE 后失败，进入 1.6s 迟到 ACK 隔离窗口，防止上一事务迟到 ACK 错认下一事务！
        if everSentOnAir {
            enterLateAckQuarantine(duration: 1.6)
        } else {
            drainTxQueue()
        }
    }

    private func scheduleAckTimeout(forTxID txID: UInt64, context: String, delay: TimeInterval) {
        cancelAckTimeout()
        let expectedEpoch = sessionEpoch
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.sessionEpoch == expectedEpoch,
                  var flight = self.inFlightTx,
                  flight.txID == txID else { return }

            guard let peripheral = self.activePeripheral,
                  peripheral.state == .connected,
                  let txChar = self.txCharacteristic ?? self.channelCharacteristics[.fe95Data0052] else {
                self.failInFlightTx(reason: "连接已断开")
                return
            }

            if Date() >= flight.hardDeadlineAt {
                self.failInFlightTx(reason: "超过命令硬截止时限")
                return
            }

            switch flight.stage {
            case .waitingSingleAck:
                if flight.retriesRemaining > 0, let singlePkt = flight.wireSinglePacket {
                    flight.retriesRemaining -= 1
                    flight.hadTimeoutRetransmission = true
                    flight.isStageDispatchedToBLE = false
                    self.purgeQueuedWrites(forTxID: flight.txID)
                    self.inFlightTx = flight
                    self.onLog?(.warn, "L1 单包 ACK 超时，使用原密文重试 1 次：\(context)")
                    self.enqueueBLEWrite(
                        singlePkt,
                        for: txChar,
                        on: peripheral,
                        txID: flight.txID,
                        startsAckTimeoutContext: "\(context) [重试]",
                        startsAckTimeoutDelay: delay
                    )
                    return
                }
                self.failInFlightTx(reason: "单包 ACK 超时 (\(String(format: "%.1f", delay))s)")

            case .waitingChunkStartAck:
                if flight.retriesRemaining > 0, let startFrame = flight.chunkStartFrame {
                    flight.retriesRemaining -= 1
                    flight.hadTimeoutRetransmission = true
                    flight.isStageDispatchedToBLE = false
                    self.purgeQueuedWrites(forTxID: flight.txID)
                    self.inFlightTx = flight
                    self.onLog?(.warn, "L1 分片起始 ACK 超时，使用原密文重试起始请求：\(context)")
                    self.enqueueBLEWrite(
                        startFrame,
                        for: txChar,
                        on: peripheral,
                        txID: flight.txID,
                        startsAckTimeoutContext: "\(context) [起始重试]",
                        startsAckTimeoutDelay: delay
                    )
                    return
                }
                self.failInFlightTx(reason: "分片起始 ACK 超时")

            case .waitingChunkEndAck:
                if flight.chunkEndRetriesRemaining > 0 {
                    flight.chunkEndRetriesRemaining -= 1
                    flight.hadTimeoutRetransmission = true
                    self.inFlightTx = flight
                    self.onLog?(.warn, "L1 分片结束 ACK 超时，重发同密文全部分片 1 次：\(context)")
                    self.sendTxChunks(indices: nil)
                    return
                }
                self.failInFlightTx(reason: "分片结束 ACK 超时")
            }
        }
        ackTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelAckTimeout() {
        ackTimeoutWorkItem?.cancel()
        ackTimeoutWorkItem = nil
    }

    // MARK: - L1 RX State Machine (`0052` ACKs & `0051`/`0053` Dedicated XiaomiV1RxChannel)

    private func handleTxChannelNotification(_ data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return }
        let chunkId = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        guard chunkId == 0 else { return }
        guard var flight = inFlightTx, flight.epoch == sessionEpoch else { return }
        // 拒绝尚未真正写出给 CoreBluetooth 前到达的同阶段迟到 ACK
        guard flight.isStageDispatchedToBLE else {
            onLog?(.info, "[FE95/0052] 忽略背压排队期间到达的迟到 ACK (type=\(bytes[2]), sub=\(bytes[3]))")
            return
        }

        switch bytes[2] {
        case 0x03:
            guard flight.stage == .waitingSingleAck else {
                onLog?(.warn, "[FE95/0052] 忽略非单包阶段的 0x03 响应 (stage=\(flight.stage))")
                return
            }
            cancelAckTimeout()
            if bytes[3] != 0 {
                if flight.retriesRemaining > 0,
                   Date() < flight.hardDeadlineAt,
                   let singlePkt = flight.wireSinglePacket,
                   let peripheral = activePeripheral,
                   peripheral.state == .connected,
                   let txChar = txCharacteristic ?? channelCharacteristics[.fe95Data0052] {
                    flight.retriesRemaining -= 1
                    flight.isStageDispatchedToBLE = false
                    purgeQueuedWrites(forTxID: flight.txID)
                    inFlightTx = flight
                    onLog?(.warn, "[FE95/0052] 收到单包 NACK (code=\(bytes[3]))，原密文重试：\(flight.command.summary)")
                    enqueueBLEWrite(
                        singlePkt,
                        for: txChar,
                        on: peripheral,
                        txID: flight.txID,
                        startsAckTimeoutContext: "\(flight.command.summary) [NACK重试]",
                        startsAckTimeoutDelay: 1.5
                    )
                    return
                }
                failInFlightTx(reason: "单包 NACK code=\(bytes[3])")
                return
            }
            cancelTxHardDeadline()
            let needDupAckDrain = flight.hadTimeoutRetransmission
            if authStep2TxID == flight.txID { authStep2TxID = nil }
            purgeQueuedWrites(forTxID: flight.txID)
            inFlightTx = nil
            if needDupAckDrain {
                // R2-03 修复：曾发生超时重传的事务成功后短暂排空重复 ACK，防止第二个 ACK 误确认下一命令！
                enterLateAckQuarantine(duration: 1.6)
            } else {
                drainTxQueue()
            }

        case 0x01:
            let subtype = bytes[3]
            switch subtype {
            case 0x01:
                guard flight.stage == .waitingChunkStartAck else { return }
                sendTxChunks(indices: nil)
            case 0x00:
                guard flight.stage == .waitingChunkEndAck else { return }
                cancelAckTimeout()
                cancelTxHardDeadline()
                let needDupAckDrain = flight.hadTimeoutRetransmission
                purgeQueuedWrites(forTxID: flight.txID)
                inFlightTx = nil
                if needDupAckDrain {
                    enterLateAckQuarantine(duration: 1.6)
                } else {
                    drainTxQueue()
                }
            case 0x05:
                guard flight.stage == .waitingChunkEndAck else { return }
                if flight.nackResendBudget <= 0 || Date() >= flight.hardDeadlineAt {
                    failInFlightTx(reason: "分片缺片重传次数已达上限或超硬截止时间")
                    return
                }
                var missing: [Int] = []
                var pos = 4
                while pos + 1 < bytes.count {
                    let c = Int(UInt16(bytes[pos]) | (UInt16(bytes[pos + 1]) << 8))
                    missing.append(c)
                    pos += 2
                }
                if !missing.isEmpty {
                    flight.nackResendBudget -= 1
                    inFlightTx = flight
                    onLog?(.info, "[FE95/0052] 重传缺失分片 (\(flight.nackResendBudget) 次预算余量): \(missing)")
                    sendTxChunks(indices: missing)
                }
            default:
                guard flight.stage == .waitingChunkStartAck || flight.stage == .waitingChunkEndAck else { return }
                failInFlightTx(reason: "分片通道异常响应 subtype=\(subtype)")
            }

        default:
            break
        }
    }

    private func handleRxChannelNotification(_ data: Data, on peripheral: CBPeripheral) {
        _ = peripheral
        commandRxChannel.receive(packet: data, sessionKeys: sessionKeys)
    }

    private func handleActivityChannelNotification(_ data: Data, on peripheral: CBPeripheral) {
        _ = peripheral
        activityRxChannel.receive(packet: data, sessionKeys: sessionKeys)
    }

    private func writeAckToCharacteristic(_ ack: Data, char: CBCharacteristic?, on peripheral: CBPeripheral) {
        guard let char else { return }
        enqueueBLEWrite(ack, for: char, on: peripheral, isPriorityAck: true)
    }

    // MARK: - Custom `.bin` Watchface Mass Upload (`4,4` -> `22,0` -> `0xFE95/0x0055`)

    /// 启动自定义 `.bin` 表盘文件刷入（返回 nil 表示已开始，返回字符串表示校验失败原因）
    func startWatchfaceBinaryInstall(data: Data, fallbackName: String) -> String? {
        guard let peripheral = activePeripheral, peripheral.state == .connected, isAuthenticated else {
            return "请先连接 Redmi Watch 2 并完成加密握手"
        }
        guard uploadCharacteristic != nil else {
            return "手表未暴露 FE95/0055 表盘传输通道，请重新连接手表"
        }
        guard watchfaceUploadProgress == nil else {
            return "已有表盘正在刷入中，请等待完成"
        }
        guard let parsed = XiaomiWearProtocol.parseWatchfaceBinary(data, fallbackName: fallbackName) else {
            return "文件不是有效的小米/红米 .bin 表盘包（缺少 5A A5 头部标识）"
        }

        pendingUploadWatchfaceID = parsed.id
        pendingUploadWatchfaceName = parsed.name
        pendingUploadData = data
        uploadPartsQueue.removeAll()
        uploadTotalParts = 0
        uploadSentParts = 0
        uploadWaitingAck = false
        uploadSendingChunked = false
        uploadCurrentStream = nil
        watchfaceUploadProgress = 0.02
        watchfaceUploadStatus = "正在向手表申请刷入「\(parsed.name)」…"
        onLog?(.info, "[表盘安装] 解析成功 id=\(parsed.id) name=\(parsed.name) size=\(data.count)B，发送 (4,4) 准备请求")

        sendCommand(XiaomiWearProtocol.buildWatchfaceInstallPrepare(id: parsed.id, size: data.count))
        return nil
    }

    private func cancelWatchfaceUpload(status: String?) {
        uploadAckTimeoutWorkItem?.cancel()
        uploadAckTimeoutWorkItem = nil
        pendingUploadWatchfaceID = nil
        pendingUploadWatchfaceName = nil
        pendingUploadData = nil
        uploadPartsQueue.removeAll()
        uploadTotalParts = 0
        uploadSentParts = 0
        uploadWaitingAck = false
        uploadSendingChunked = false
        uploadCurrentStream = nil
        watchfaceUploadProgress = nil
        watchfaceUploadStatus = status
    }

    private func beginMassUploadParts(resumePosition: Int, chunkSize: Int) {
        guard let data = pendingUploadData else { return }
        let safeResume = max(0, min(data.count, resumePosition))
        let md5 = XiaomiWearProtocol.md5Digest(data)

        // 对齐 XiaomiDataUploadService.java:136-153: [0x00, type(16), md5(16B), totalSize(u32 LE), slice] + crc32(u32 LE)
        var body = Data([0x00, 16])
        body.append(md5)
        var lenLE = UInt32(data.count).littleEndian
        withUnsafeBytes(of: &lenLE) { body.append(contentsOf: $0) }
        body.append(data.subdata(in: safeResume..<data.count))

        var crcLE = XiaomiWearProtocol.crc32(body).littleEndian
        var payload = body
        withUnsafeBytes(of: &crcLE) { payload.append(contentsOf: $0) }

        let partSize = max(64, chunkSize - 4)
        let totalParts = max(1, (payload.count + partSize - 1) / partSize)
        var parts: [Data] = []
        parts.reserveCapacity(totalParts)

        for i in 0..<totalParts {
            let currentPart = i + 1
            let start = i * partSize
            let end = min(start + partSize, payload.count)
            let totU16 = UInt16(totalParts)
            let curU16 = UInt16(currentPart)
            var part = Data([
                UInt8(totU16 & 0xFF), UInt8((totU16 >> 8) & 0xFF),
                UInt8(curU16 & 0xFF), UInt8((curU16 >> 8) & 0xFF)
            ])
            part.append(payload.subdata(in: start..<end))
            parts.append(part)
        }

        uploadPartsQueue = parts
        uploadTotalParts = totalParts
        uploadSentParts = 0
        uploadWaitingAck = false
        uploadSendingChunked = false
        uploadCurrentStream = nil
        watchfaceUploadProgress = 0.05
        watchfaceUploadStatus = "正在写入表盘 0/\(totalParts)…"
        onLog?(.info, "[0055 上传] 启动分块写入：总长 \(payload.count)B，共 \(totalParts) 块 (chunkSize=\(chunkSize))")
        drainUploadQueue()
    }

    private func drainUploadQueue() {
        guard !uploadWaitingAck && !uploadSendingChunked else { return }
        guard !uploadPartsQueue.isEmpty else { return }
        guard let peripheral = activePeripheral,
              peripheral.state == .connected,
              let uploadChar = uploadCharacteristic,
              let keys = sessionKeys else {
            cancelWatchfaceUpload(status: "蓝牙已断开，表盘写入中断")
            return
        }

        let part = uploadPartsQueue.removeFirst()
        // 对齐 XiaomiBleProtocolV1.java:119 (incrementNonce = false -> 固定使用 index = 0 加密)
        guard let encrypted = XiaomiCrypto.encryptPayload(part, keys: keys, index: 0) else {
            cancelWatchfaceUpload(status: "表盘分块加密失败")
            return
        }

        let maxWrite = max(20, min(244, peripheral.maximumWriteValueLength(for: .withoutResponse)))
        if encrypted.count + 6 <= maxWrite {
            var pkt = Data([0x00, 0x00, 0x02, 0x01, 0x00, 0x00])
            pkt.append(encrypted)
            uploadWaitingAck = true
            scheduleUploadTimeout(delay: 3.0)
            peripheral.writeValue(pkt, for: uploadChar, type: .withoutResponse)
        } else {
            let chunkPayloadSize = max(18, maxWrite - 2)
            let totalChunks = UInt16((encrypted.count + chunkPayloadSize - 1) / chunkPayloadSize)
            uploadCurrentStream = encrypted
            uploadChunkPayloadSize = chunkPayloadSize
            uploadSendingChunked = true
            let startReq = Data([
                0x00, 0x00, 0x00, 0x01,
                UInt8(totalChunks & 0xFF),
                UInt8((totalChunks >> 8) & 0xFF)
            ])
            scheduleUploadTimeout(delay: 3.0)
            peripheral.writeValue(startReq, for: uploadChar, type: .withoutResponse)
        }
    }

    private func sendUploadChunks(indices: [Int]? = nil) {
        guard let stream = uploadCurrentStream,
              let peripheral = activePeripheral,
              peripheral.state == .connected,
              let uploadChar = uploadCharacteristic else {
            cancelWatchfaceUpload(status: "表盘传输中断")
            return
        }
        let chunkSize = uploadChunkPayloadSize
        let totalCount = (stream.count + chunkSize - 1) / chunkSize
        let targetIndices = indices ?? Array(1...max(1, totalCount))
        scheduleUploadTimeout(delay: 4.0)

        for oneBased in targetIndices {
            let zeroIdx = oneBased - 1
            guard zeroIdx >= 0 else { continue }
            let start = zeroIdx * chunkSize
            guard start < stream.count else { continue }
            let end = min(start + chunkSize, stream.count)
            let cU16 = UInt16(oneBased)
            var pkt = Data([UInt8(cU16 & 0xFF), UInt8((cU16 >> 8) & 0xFF)])
            pkt.append(stream.subdata(in: start..<end))
            peripheral.writeValue(pkt, for: uploadChar, type: .withoutResponse)
        }
    }

    private func scheduleUploadTimeout(delay: TimeInterval) {
        uploadAckTimeoutWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.uploadWaitingAck || self.uploadSendingChunked {
                self.onLog?(.warn, "[0055 上传] 等待手表 ACK 超时，已取消本次刷入")
                self.cancelWatchfaceUpload(status: "传输超时，请靠近手表重试")
            }
        }
        uploadAckTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func advanceCompletedUploadPart() {
        uploadAckTimeoutWorkItem?.cancel()
        uploadAckTimeoutWorkItem = nil
        uploadWaitingAck = false
        uploadSendingChunked = false
        uploadCurrentStream = nil
        uploadSentParts += 1

        let ratio = min(0.98, Double(uploadSentParts) / Double(max(1, uploadTotalParts)))
        watchfaceUploadProgress = ratio
        watchfaceUploadStatus = "正在写入表盘 \(uploadSentParts)/\(uploadTotalParts) (\(Int((ratio * 100).rounded()))%)"

        if uploadPartsQueue.isEmpty {
            let installedID = pendingUploadWatchfaceID
            let installedName = pendingUploadWatchfaceName ?? "新表盘"
            watchfaceUploadProgress = 1.0
            watchfaceUploadStatus = "写入完成，手表正在校验安装「\(installedName)」…"
            onLog?(.rx, "[0055 上传] 全部 \(uploadTotalParts) 块发送确认完成，激活表盘 \(installedID ?? "-")")

            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }
                if let wfID = installedID, !wfID.isEmpty {
                    self.sendCommand(XiaomiWearProtocol.buildSetWatchFaceByID(wfID, displayName: installedName))
                }
                self.sendCommand(XiaomiWearProtocol.buildWatchfaceListQuery())
                self.cancelWatchfaceUpload(status: "已刷入并启用「\(installedName)」")
            }
        } else {
            drainUploadQueue()
        }
    }

    private func handleUploadChannelNotification(_ data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return }
        let chunkId = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        guard chunkId == 0 else { return }

        switch bytes[2] {
        case 0x03:
            if bytes[3] == 0 {
                advanceCompletedUploadPart()
            } else {
                onLog?(.warn, "[0055 上传] 收到单块 NACK (code=\(bytes[3]))")
                cancelWatchfaceUpload(status: "手表拒绝写入分块 (code=\(bytes[3]))")
            }
        case 0x01:
            switch bytes[3] {
            case 0x01:
                sendUploadChunks(indices: nil)
            case 0x00:
                advanceCompletedUploadPart()
            case 0x05:
                var missing: [Int] = []
                var pos = 4
                while pos + 1 < bytes.count {
                    missing.append(Int(UInt16(bytes[pos]) | (UInt16(bytes[pos + 1]) << 8)))
                    pos += 2
                }
                if !missing.isEmpty {
                    sendUploadChunks(indices: missing)
                }
            default:
                onLog?(.warn, "[0055 上传] 分片通道 NACK (subtype=\(bytes[3]))")
                cancelWatchfaceUpload(status: "手表分片校验未通过 (code=\(bytes[3]))")
            }
        default:
            break
        }
    }

    // MARK: - Decrypted Command Processing & Auto Full Init

    private func handleDecryptedWatchCommand(_ plainData: Data) {
        onIncomingPayload?(plainData)
        let event = XiaomiWearProtocol.parseIncomingCommand(plainData)

        switch event {
        case .authWatchNonce(let watchNonce, let watchHmac):
            // R2-05 修复：严格校验当前正处于 Step 1 等待挑战阶段，绝不允许超时失效后的迟到挑战复活认证流程！
            guard connectionPhase == .authenticating, !isAuthenticated, !isAwaitingAuthConfirm else {
                onLog?(.info, "[AUTH] 忽略非握手期或重复到达的手表挑战 (phase=\(connectionPhase))")
                return
            }
            guard let hexKey = KeychainStore.loadAuthKey(),
                  let keyData = KeychainStore.hexToData(hexKey),
                  let phoneNonce = pendingPhoneNonce else {
                failHandshake(reason: "收到手表挑战但本地缺少密钥或 Nonce")
                return
            }

            let derived = XiaomiCrypto.deriveSessionKeys(
                authKey: keyData,
                phoneNonce: phoneNonce,
                watchNonce: watchNonce
            )
            guard XiaomiCrypto.verifyWatchHmac(
                keys: derived,
                phoneNonce: phoneNonce,
                watchNonce: watchNonce,
                watchHmac: watchHmac
            ) else {
                failHandshake(reason: "手表 HMAC 校验失败！请确认填入的是当前 Redmi Watch 2 的 32 位 Auth Key")
                onParsedEvent?(event)
                return
            }

            sessionKeys = derived
            guard let step2 = XiaomiWearProtocol.buildAuthAppConfirm(
                keys: derived,
                phoneNonce: phoneNonce,
                watchNonce: watchNonce
            ) else {
                failHandshake(reason: "构造 Step 2 AppConfirm 失败")
                return
            }

            onLog?(.rx, "[AUTH] Step 1 手表 HMAC 验证通过，下发 Step 2 AppConfirm (1,27)…")
            isAwaitingAuthConfirm = true
            pendingAuthStep2Insert = true
            pendingFrames.insert(step2, at: 0)
            drainTxQueue()

        case .authConfirmed(let status):
            // P1-05 + R2-03 修复：严格校验握手状态机与返回码；绝不提前破坏尚未收到 L1 ACK 的 Step 2 传输屏障！
            guard isAwaitingAuthConfirm, sessionKeys != nil else {
                onLog?(.info, "[AUTH] 忽略非预期或重复的 authConfirmed (status=\(status.map(String.init) ?? "nil"))")
                return
            }
            if let st = status, st != 0 && st != 1 {
                failHandshake(reason: "手表拒绝加密认证确认 (status=\(st))")
                return
            }
            cancelHandshakeDeadline()
            handshakeStartedAt = nil
            isAwaitingAuthConfirm = false
            isAuthenticated = true
            sessionAuthenticatedAt = Date()
            cleanRxMessagesInSession = 0
            commandRxChannel.requireEncryption = true
            encryptedIndex = 1
            // 注意：绝不在 authConfirmed 瞬间清零 rehandshakeFailureStreak（需连续稳定通信 >=15s 才清零）；
            // 若 Step 2 的 L1 ACK 尚未返回，保留 inFlightTx 屏障等待其 ACK 自然完成再推进 initSuite，彻底杜绝 Step 2 迟到 ACK 错认初始化命令！
            connectionPhase = .authenticated
            let authedEpoch = sessionEpoch
            onLog?(.rx, "[AUTH] miwear-auth 双向加密认证成功 (status=\(status ?? 1), epoch=\(authedEpoch))！正在初始化通知/表盘/电量…")

            // 1) 先下发轻量级系统查询、通知自动亮屏 (7,7) 与放行通用通知/高德导航 (7,4)、表盘列表 (4,0)、闹钟 (17,0) 与校准时间 (2,3)
            //    已移除 K65 v1.2.253 拒收 (err 1) 的 (2,78) 与 (2,15)！
            let initSuite: [K65CommandFrame] = [
                XiaomiWearProtocol.buildDeviceInfoQuery(),
                XiaomiWearProtocol.buildBatteryQuery(),
                XiaomiWearProtocol.buildScreenOnNotifications(true),
                XiaomiWearProtocol.buildEnableWatchAppType(0, label: "通用通知"),
                XiaomiWearProtocol.buildEnableWatchAppType(19, label: "高德骑行导航"),
                XiaomiWearProtocol.buildWatchfaceListQuery(),
                XiaomiWearProtocol.buildAlarmsQuery(),
                XiaomiWearProtocol.buildQuietModeQuery(),
                XiaomiWearProtocol.buildCurrentTimeSync()
            ]
            pendingFrames.append(contentsOf: initSuite)
            if !deferredEncryptedFrames.isEmpty {
                pendingFrames.append(contentsOf: deferredEncryptedFrames)
                deferredEncryptedFrames.removeAll()
            }
            drainTxQueue()

            // 2) 延迟 0.6s 显式对齐 (8,45)/(8,46) 实时流状态（携带 sessionEpoch 与前后台省电门控；后台恢复连接若表端仍在推送 1Hz 流，显式发送停止！）
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.isAuthenticated, self.sessionEpoch == authedEpoch else { return }
                if self.shouldRealtimeStreamBeActive {
                    self.coalesceRealtimeCommands(enable: true)
                } else {
                    self.coalesceRealtimeCommands(enable: false)
                }
            }

            onAuthenticated?()
            onParsedEvent?(event)

        case .battery(let level, let isCharging):
            if let isCharging {
                hardwareInfo.isCharging = isCharging
            }
            onLog?(.rx, "[电量 2,1] \(level)%\(hardwareInfo.isCharging ? " (充电中)" : "")")
            onParsedEvent?(event)

        case .deviceInfo(let serial, let firmware, let model):
            if !serial.isEmpty { hardwareInfo.serialNumber = serial }
            if !firmware.isEmpty { hardwareInfo.firmwareVersion = firmware }
            if !model.isEmpty { hardwareInfo.modelCode = model }
            let maskedSN = serial.count >= 8 ? "\(serial.prefix(4))…\(serial.suffix(4))" : serial
            onLog?(.rx, "[固件 2,2] model=\(model) fw=\(firmware) sn=\(maskedSN)")
            onParsedEvent?(event)

        case .basicDeviceState(let isCharging, let batteryLevel, let isWorn, _):
            hardwareInfo.isCharging = isCharging
            hardwareInfo.isWorn = isWorn
            onLog?(.rx, "[状态 2,78] 充电=\(isCharging) 佩戴=\(isWorn) 电量=\(batteryLevel.map(String.init) ?? "-")")
            if (batteryLevel ?? 0) <= 0 {
                sendCommand(XiaomiWearProtocol.buildBatteryQuery())
            }
            onParsedEvent?(event)

        case .deviceStateChanged(let chargingState, let wearingState, _):
            if let cs = chargingState { hardwareInfo.isCharging = (cs == 1) }
            if let ws = wearingState { hardwareInfo.isWorn = (ws == 1) }
            onLog?(.rx, "[事件 2,79] 充电状态变更=\(chargingState ?? -1) 佩戴状态=\(wearingState ?? -1)，刷新精确电量")
            sendCommand(XiaomiWearProtocol.buildBatteryQuery())
            onParsedEvent?(event)

        case .watchfaceList(let items):
            installedWatchfaces = items
            let activeName = items.first(where: \.isActive)?.displayTitle ?? "无"
            onLog?(.rx, "[表盘 4,0] 读取到 \(items.count) 款真表表盘（当前激活：\(activeName)）")
            onParsedEvent?(event)

        case .watchfaceSetAck(let ack):
            onLog?(.rx, "[表盘 4,1] 切换真表表盘成功 (ack=\(ack))")
            onParsedEvent?(event)

        case .watchfaceDeleteAck(let ack):
            onLog?(.rx, "[表盘 4,2] 删除用户表盘响应 (ack=\(ack))，刷新表盘列表")
            sendCommand(XiaomiWearProtocol.buildWatchfaceListQuery())
            onParsedEvent?(event)

        case .watchfacePrepareResponse(let st, let expectedSlice):
            onLog?(.rx, "[表盘 4,4] 安装准备回报 status=\(st) slice=\(expectedSlice.map(String.init) ?? "-")")
            if st == 0, pendingUploadData != nil {
                // 经 K65 v1.2.253 (0x0013ee22 / 0x0013d86c) 实证：WearPacket 无 f24 且拒收 type>18 (err 1)，
                // (4,4) 返回 status=0 后 0x0055 MLL 通道已直接就绪（4096B 缓冲），无需发送 (22,0) 直接启动分块写入！
                let effectiveChunk = min(2048, max(256, expectedSlice ?? 2048))
                watchfaceUploadStatus = "手表已就绪，正在通过 0055 通道直写表盘…"
                beginMassUploadParts(resumePosition: 0, chunkSize: effectiveChunk)
            } else if pendingUploadData != nil {
                let reason: String = {
                    switch st {
                    case 2: return "该表盘已安装（重复 ID）"
                    case 3: return "手表存储空间不足，请先删除一个用户表盘"
                    case 4: return "手表电量过低，充电后再试"
                    case 7: return "表盘数量已达上限，请先删除一个用户表盘"
                    default: return "手表拒绝安装 (code=\(st))"
                    }
                }()
                cancelWatchfaceUpload(status: reason)
            }
            onParsedEvent?(event)

        case .dataUploadAck(let errno, let resumePos, let chunkSize):
            onLog?(.rx, "[上传 22,0] errno=\(errno) resume=\(resumePos) chunkSize=\(chunkSize)")
            if pendingUploadData != nil && uploadTotalParts == 0 {
                if errno == 0 {
                    beginMassUploadParts(resumePosition: resumePos, chunkSize: chunkSize)
                } else if errno == 1 {
                    onLog?(.info, "[上传 22,0] 固件不支持 type=22 (errno=1)，回退 0x0055 直接分块写入")
                    beginMassUploadParts(resumePosition: 0, chunkSize: 2048)
                } else {
                    cancelWatchfaceUpload(status: "0055 通道握手被拒 (errno=\(errno))")
                }
            }
            onParsedEvent?(event)

        case .watchfaceInstallResult(let id, let code):
            onLog?(.rx, "[表盘 4,5] 安装最终结果 id=\(id) code=\(code)")
            if code == 2 || code == 3 {
                if !id.isEmpty {
                    sendCommand(XiaomiWearProtocol.buildSetWatchFaceByID(id))
                }
                sendCommand(XiaomiWearProtocol.buildWatchfaceListQuery())
                cancelWatchfaceUpload(status: "表盘安装成功并已激活")
            } else {
                cancelWatchfaceUpload(status: "手表固件校验未通过 (code=\(code)，请确认是 Redmi Watch 2 专用 .bin)")
            }
            onParsedEvent?(event)

        case .quietModeStatus(let enabled, let mode, let status):
            onLog?(.rx, "[勿扰 2,22/23] enabled=\(enabled) mode=\(mode) status=\(status.map(String.init) ?? "-")")
            onParsedEvent?(event)

        case .alarmList(let list):
            onLog?(.rx, "[闹钟 17,0] 读取到 \(list.count) 个真表闹钟")
            onParsedEvent?(event)

        case .alarmActionAck(let sub, let ackId, let status):
            onLog?(.rx, "[闹钟 17,\(sub)] 写入响应 ackId=\(ackId.map(String.init) ?? "-") status=\(status.map(String.init) ?? "-")")
            onParsedEvent?(event)

        case .realTimeStats(let steps, let calories, let heartRate, let standingHours, _, let isWorkout):
            let tag = isWorkout ? "运动实时" : "实时流"
            onLog?(.rx, "[\(tag)] 步数=\(steps ?? -1) 热量=\(calories ?? -1)kcal 心率=\(heartRate ?? -1)bpm 站立=\(standingHours ?? -1)h")
            onParsedEvent?(event)

        case .activityFileList(let subtype, let ids, let status, let isMalformed):
            onLog?(.rx, "[健康清单 8,\(subtype)] 收到 \(ids.count) 份原始文件 ID (status=\(status.map(String.init) ?? "-"), malformed=\(isMalformed))")
            onParsedEvent?(event)

        case .activityFileRequestAck(let status):
            onLog?(.rx, "[健康文件响应 8,3] status=\(status.map(String.init) ?? "0")")
            onParsedEvent?(event)

        case .callControlFromWatch(let subtype):
            onLog?(.rx, "[手表挂断/静音 7,\(subtype)] 用户已在手表屏幕停止寻表提醒")
            onParsedEvent?(event)

        case .ignoredNotificationIconQuery:
            break

        case .findPhoneRequest(let start):
            onLog?(.rx, "[手表找手机 2,17] start=\(start)")
            onParsedEvent?(event)

        case .other(let type, let subtype, let status, let summary):
            onLog?(.rx, "[PB (\(type),\(subtype)) status=\(status.map(String.init) ?? "-")] \(summary)")
            onParsedEvent?(event)
        }
    }

    private func scheduleAutoHandshakeIfReady(delay: TimeInterval = 0.3) {
        guard !autoHandshakeScheduled else { return }
        guard txCharacteristic != nil && rxCharacteristic != nil else { return }
        guard KeychainStore.loadAuthKey() != nil else { return }
        autoHandshakeScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            guard self.activePeripheral?.state == .connected else { return }
            if !self.isAuthenticated && self.connectionPhase != .authenticating {
                self.startEncryptedHandshake(isAutoRecovery: false)
            }
        }
    }

    // MARK: - Cleanup & Helpers

    private func clearLiveChannels() {
        cancelScheduledRehandshake()
        cancelHandshakeDeadline()
        cancelAckTimeout()
        cancelTxHardDeadline()
        cancelTxQuarantine()
        sessionEpoch &+= 1
        authStep2TxID = nil
        pendingAuthStep2Insert = false
        handshakeStartedAt = nil
        sessionAuthenticatedAt = nil
        cleanRxMessagesInSession = 0
        channelCharacteristics.removeAll()
        safeReadCharacteristics.removeAll()
        availableWriteChannels.removeAll()
        hasWriteCharacteristic = false
        txCharacteristic = nil
        rxCharacteristic = nil
        activityCharacteristic = nil
        uploadCharacteristic = nil
        rxNotifyEnabled = false
        txNotifyEnabled = false
        activityChannelState = .notFound
        onActivityChannelReadyChanged?(false)
        autoHandshakeScheduled = false
        isAuthenticated = false
        isAwaitingAuthConfirm = false
        sessionKeys = nil
        pendingPhoneNonce = nil
        encryptedIndex = 1
        pendingFrames.removeAll()
        deferredEncryptedFrames.removeAll()
        inFlightTx = nil
        writeBackpressureQueue.removeAll()
        commandRxChannel.requireEncryption = false
        commandRxChannel.reset(incrementGeneration: true)
        activityRxChannel.reset(incrementGeneration: true)
        cancelWatchfaceUpload(status: nil)
    }

    private func upsertDiscovered(_ entry: DiscoveredWatch) {
        DispatchQueue.main.async {
            if let idx = self.discoveredDevices.firstIndex(where: { $0.id == entry.id }) {
                let prev = self.discoveredDevices[idx]
                var merged = entry
                if prev.isSystemConnected { merged.isSystemConnected = true }
                if merged.macAddress == nil { merged.macAddress = prev.macAddress }
                if merged.productID == nil { merged.productID = prev.productID }
                self.discoveredDevices[idx] = merged
            } else {
                self.discoveredDevices.append(entry)
            }
            self.discoveredDevices.sort { lhs, rhs in
                if lhs.isSystemConnected != rhs.isSystemConnected { return lhs.isSystemConnected }
                if lhs.isK65Matched != rhs.isK65Matched { return lhs.isK65Matched }
                if lhs.advertisesFDAB != rhs.advertisesFDAB { return lhs.advertisesFDAB }
                if lhs.advertisesXiaomiService != rhs.advertisesXiaomiService { return lhs.advertisesXiaomiService }
                return lhs.rssi > rhs.rssi
            }
        }
    }

    private func shortUUID(_ uuid: CBUUID) -> String {
        let s = uuid.uuidString.uppercased()
        if s.hasPrefix("0000") && s.hasSuffix("-0000-1000-8000-00805F9B34FB") {
            let start = s.index(s.startIndex, offsetBy: 4)
            let end = s.index(s.startIndex, offsetBy: 8)
            return String(s[start..<end])
        }
        return s
    }

    private func propertiesDescription(_ props: CBCharacteristicProperties) -> String {
        var list: [String] = []
        if props.contains(.read) { list.append("R") }
        if props.contains(.writeWithoutResponse) { list.append("WNR") }
        if props.contains(.write) { list.append("W") }
        if props.contains(.notify) { list.append("N") }
        if props.contains(.indicate) { list.append("I") }
        return list.joined(separator: ",")
    }
}

// MARK: - CBCentralManagerDelegate

extension WatchBLEManager: CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral]) ?? []
        guard !restored.isEmpty else { return }
        // CoreBluetooth 规范要求在 willRestoreState 返回前同步绑定 delegate，防止紧随其后派发的恢复事件丢失
        for p in restored {
            p.delegate = self
        }
        let storeRestored: () -> Void = {
            for p in restored {
                self.peripheralsByID[p.identifier] = p
            }
            self.pendingRestoredPeripherals = restored
            self.onLog?(.info, "[后台恢复] CoreBluetooth 唤醒并交回 \(restored.count) 台手表状态")
        }
        if Thread.isMainThread {
            storeRestored()
        } else {
            DispatchQueue.main.async(execute: storeRestored)
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        DispatchQueue.main.async {
            self.bluetoothState = central.state
            self.onLog?(.info, "CoreBluetooth 状态: \(self.stateDescription(central.state))")
            if central.state == .poweredOn {
                self.attemptRestoreOrPendingReconnectOnPowerOn()
            } else if central.state == .poweredOff || central.state == .resetting {
                self.cancelAutoReconnect()
                self.isAutoReconnecting = false
                self.rapidDisconnectStreak = 0
                if self.activePeripheral != nil {
                    self.clearLiveChannels()
                    self.activePeripheral = nil
                    self.connectionPhase = .disconnected
                }
            }
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name
            ?? ""
        let advServices = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        let serviceData = (advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data]) ?? [:]

        let fe95Data = serviceData[K65UUID.xiaomiService]
        let fdabData = serviceData[K65UUID.xiaomiWearService]
        let hasFE95 = fe95Data != nil || advServices.contains(K65UUID.xiaomiService)
        let hasFDAB = fdabData != nil || advServices.contains(K65UUID.xiaomiWearService)

        var parsedPID: UInt16? = nil
        var parsedMAC: String? = nil
        if let fe95Data {
            let parsed = XiaomiWearProtocol.parseMiBeaconFE95(fe95Data)
            parsedPID = parsed.productID
            parsedMAC = parsed.macAddress
        }

        let nameLooksXiaomi = localName.localizedCaseInsensitiveContains("redmi")
            || localName.localizedCaseInsensitiveContains("watch")
            || localName.localizedCaseInsensitiveContains("xiaomi")
            || localName.localizedCaseInsensitiveContains("m2102w1")

        let isXiaomiLike = hasFE95 || hasFDAB || parsedPID == K65UUID.productID || nameLooksXiaomi
        if filterXiaomiOnly && !isXiaomiLike {
            return
        }
        if localName.isEmpty && !hasFE95 && !hasFDAB {
            return
        }

        let displayName = localName.isEmpty
            ? (parsedPID == K65UUID.productID ? "Redmi Watch 2 (0x1467)" : "Xiaomi BLE (\(peripheral.identifier.uuidString.prefix(6)))")
            : localName
        peripheralsByID[peripheral.identifier] = peripheral

        let entry = DiscoveredWatch(
            id: peripheral.identifier,
            name: displayName,
            rssi: RSSI.intValue,
            advertisesXiaomiService: hasFE95 || hasFDAB,
            advertisesFDAB: hasFDAB,
            productID: parsedPID,
            macAddress: parsedMAC,
            isSystemConnected: false
        )
        upsertDiscovered(entry)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        DispatchQueue.main.async {
            if self.isUserInitiatedDisconnect {
                central.cancelPeripheralConnection(peripheral)
                return
            }
            if let active = self.activePeripheral, active.identifier != peripheral.identifier {
                central.cancelPeripheralConnection(peripheral)
                return
            }
            guard peripheral.state == .connected else { return }
            self.activePeripheral = peripheral
            peripheral.delegate = self
            self.peripheralsByID[peripheral.identifier] = peripheral
            self.connectedDeviceName = peripheral.name ?? self.connectedDeviceName
            self.persistLastPeripheralUUID(peripheral.identifier)
            self.cancelAutoReconnect()
            self.isAutoReconnecting = false
            self.lastConnectedAt = Date()
            self.clearLiveChannels()
            self.connectionPhase = .connected
            self.discoveredServiceUUIDs.removeAll()
            self.discoveredGATTDetails.removeAll()
            self.onLog?(.rx, "蓝牙连接建立: \(peripheral.name ?? "Redmi Watch 2")，开始发现 FE95 / 180A 服务…")
            peripheral.discoverServices(nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        DispatchQueue.main.async {
            guard self.activePeripheral == nil || self.activePeripheral?.identifier == peripheral.identifier else { return }
            self.clearLiveChannels()
            self.connectionPhase = .disconnected
            self.onLog?(.warn, "连接失败: \(error?.localizedDescription ?? "未知错误")")
            if !self.isUserInitiatedDisconnect {
                self.scheduleBackgroundAutoReconnect(for: peripheral, isRapidFailure: true)
            } else {
                self.cancelAutoReconnect()
                self.isAutoReconnecting = false
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        DispatchQueue.main.async {
            guard self.activePeripheral == nil || self.activePeripheral?.identifier == peripheral.identifier else { return }
            let unexpected = !self.isUserInitiatedDisconnect
            let wasRapid = self.lastConnectedAt.map { Date().timeIntervalSince($0) < 5.0 } ?? false
            self.clearLiveChannels()
            self.onLog?(.warn, "蓝牙已断开: \(error?.localizedDescription ?? "主动断开")")
            if unexpected {
                self.connectionPhase = .disconnected
                self.onUnexpectedDisconnect?(self.connectedDeviceName)
                self.scheduleBackgroundAutoReconnect(for: peripheral, isRapidFailure: wasRapid)
            } else {
                if self.activePeripheral != nil {
                    self.connectionPhase = .disconnected
                }
                self.cancelAutoReconnect()
                self.isAutoReconnecting = false
            }
        }
    }

    private func stateDescription(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: return "已开启"
        case .poweredOff: return "已关闭"
        case .unauthorized: return "未授权"
        case .unsupported: return "设备不支持 BLE"
        case .resetting: return "重置中"
        default: return "未知"
        }
    }
}

// MARK: - CBPeripheralDelegate

extension WatchBLEManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        if let error {
            onLog?(.warn, "发现服务出错: \(error.localizedDescription)")
            return
        }
        guard let services = peripheral.services else { return }
        for svc in services {
            let short = shortUUID(svc.uuid)
            DispatchQueue.main.async {
                if !self.discoveredServiceUUIDs.contains(short) {
                    self.discoveredServiceUUIDs.append(short)
                }
            }
            onLog?(.rx, "GATT Service: 0x\(short)")
            peripheral.discoverCharacteristics(nil, for: svc)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        if let error {
            onLog?(.warn, "发现特征出错 (\(shortUUID(service.uuid))): \(error.localizedDescription)")
            return
        }
        guard let chars = service.characteristics else { return }
        let svcShort = shortUUID(service.uuid)

        for char in chars {
            let charShort = shortUUID(char.uuid)
            let propsText = propertiesDescription(char.properties)
            let detail = "0x\(svcShort) / 0x\(charShort) [\(propsText)]"
            DispatchQueue.main.async {
                if !self.discoveredGATTDetails.contains(detail) {
                    self.discoveredGATTDetails.append(detail)
                }
            }
            onLog?(.rx, "  \(detail)")

            if service.uuid == K65UUID.deviceInfoService {
                let safe180A: Set<CBUUID> = [
                    K65UUID.devInfoManufacturer,
                    K65UUID.devInfoSerialNumber,
                    K65UUID.devInfoFirmwareRev,
                    K65UUID.devInfoHardwareRev
                ]
                if safe180A.contains(char.uuid) && char.properties.contains(.read) {
                    safeReadCharacteristics.append(char)
                    peripheral.readValue(for: char)
                }
                continue
            }

            if service.uuid == K65UUID.xiaomiWearService {
                if char.uuid == K65UUID.wearSDP && char.properties.contains(.read) {
                    safeReadCharacteristics.append(char)
                    peripheral.readValue(for: char)
                } else if char.uuid == K65UUID.wearControl {
                    registerChannel(.fdabControl0002, char: char, on: peripheral)
                } else if char.uuid == K65UUID.wearData {
                    registerChannel(.fdabData0003, char: char, on: peripheral)
                }
                continue
            }

            if service.uuid == K65UUID.xiaomiService {
                switch char.uuid {
                case K65UUID.miVersion:
                    if char.properties.contains(.read) {
                        safeReadCharacteristics.append(char)
                        peripheral.readValue(for: char)
                    }
                case K65UUID.miWearAuthSIG: // 0x0051
                    rxCharacteristic = char
                    registerChannel(.fe95Auth0051, char: char, on: peripheral)
                    if char.isNotifying {
                        rxNotifyEnabled = true
                    }
                case K65UUID.miWearDataSIG: // 0x0052
                    txCharacteristic = char
                    registerChannel(.fe95Data0052, char: char, on: peripheral)
                    if char.isNotifying {
                        txNotifyEnabled = true
                    }
                case K65UUID.miWearActivitySIG: // 0x0053
                    activityCharacteristic = char
                    if char.properties.contains(.notify) {
                        if char.isNotifying {
                            activityChannelState = .ready
                            onLog?(.rx, "FE95/0053 原始健康通道已保持 Notify 就绪态（后台恢复接管）")
                            onActivityChannelReadyChanged?(true)
                        } else {
                            activityChannelState = .subscribing
                            peripheral.setNotifyValue(true, for: char)
                            onLog?(.info, "正在订阅运动健康分片通道: FE95/0053…")
                        }
                    } else {
                        activityChannelState = .failed("FE95/0053 缺少 Notify 属性")
                        onActivityChannelReadyChanged?(false)
                    }
                case K65UUID.miWearUploadSIG: // 0x0055
                    uploadCharacteristic = char
                    if char.properties.contains(.notify) && !char.isNotifying {
                        peripheral.setNotifyValue(true, for: char)
                    }
                default:
                    break
                }
            }
        }

        // CoreBluetooth 后台恢复的已连外设其 Notify 可能原本即为 true，iOS 不会再次触发 didUpdateNotificationStateFor，需立即推进握手！
        if service.uuid == K65UUID.xiaomiService && rxNotifyEnabled && txNotifyEnabled {
            DispatchQueue.main.async {
                self.scheduleAutoHandshakeIfReady(delay: 0.3)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        if let error {
            onLog?(.warn, "订阅 Notify 失败 (\(shortUUID(characteristic.uuid))): \(error.localizedDescription)")
            if characteristic.uuid == K65UUID.miWearActivitySIG {
                DispatchQueue.main.async {
                    self.activityChannelState = .failed(error.localizedDescription)
                    self.onActivityChannelReadyChanged?(false)
                }
            }
            return
        }
        if characteristic.uuid == K65UUID.miWearAuthSIG {
            rxNotifyEnabled = characteristic.isNotifying
        } else if characteristic.uuid == K65UUID.miWearDataSIG {
            txNotifyEnabled = characteristic.isNotifying
        } else if characteristic.uuid == K65UUID.miWearActivitySIG {
            let ready = characteristic.isNotifying
            DispatchQueue.main.async {
                self.activityChannelState = ready ? .ready : .failed("FE95/0053 Notify 未激活")
                self.onLog?(.rx, ready ? "FE95/0053 原始健康通道 Notify 订阅确认就绪" : "FE95/0053 Notify 已关闭")
                self.onActivityChannelReadyChanged?(ready)
            }
        }

        if rxNotifyEnabled && txNotifyEnabled {
            DispatchQueue.main.async {
                self.scheduleAutoHandshakeIfReady(delay: 0.3)
            }
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        let readyID = peripheral.identifier
        let readyEpoch = sessionEpoch
        DispatchQueue.main.async {
            guard self.activePeripheral?.identifier == readyID,
                  peripheral.state == .connected,
                  self.sessionEpoch == readyEpoch else { return }
            self.flushBLEWriteQueue(on: peripheral)
        }
    }

    private func registerChannel(_ channel: K65WriteChannel, char: CBCharacteristic, on peripheral: CBPeripheral) {
        if char.properties.contains(.notify) {
            if char.isNotifying {
                onLog?(.info, "通知通道已保持订阅: \(channel.shortLabel)")
            } else {
                peripheral.setNotifyValue(true, for: char)
                onLog?(.info, "已订阅通知通道: \(channel.shortLabel)")
            }
        }
        if char.properties.contains(.writeWithoutResponse) || char.properties.contains(.write) {
            channelCharacteristics[channel] = char
            DispatchQueue.main.async {
                let ordered = K65WriteChannel.allCases.filter { self.channelCharacteristics[$0] != nil }
                self.availableWriteChannels = ordered
                self.hasWriteCharacteristic = !ordered.isEmpty
                if ordered.contains(.fe95Data0052) {
                    self.selectedWriteChannel = .fe95Data0052
                } else if !ordered.contains(self.selectedWriteChannel), let preferred = ordered.first {
                    self.selectedWriteChannel = preferred
                }
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            onLog?(.warn, "读取/通知出错 (\(shortUUID(characteristic.uuid))): \(error.localizedDescription)")
            return
        }
        guard let value = characteristic.value, !value.isEmpty else { return }
        let svcShort = characteristic.service.map { shortUUID($0.uuid) } ?? "----"
        let charShort = shortUUID(characteristic.uuid)

        if characteristic.service?.uuid == K65UUID.deviceInfoService {
            DispatchQueue.main.async {
                switch characteristic.uuid {
                case K65UUID.devInfoManufacturer:
                    let text = XiaomiWearProtocol.sanitizeDeviceInfoString(value, maxLength: 32)
                    self.hardwareInfo.manufacturer = text
                    self.onLog?(.rx, "[180A/2A29] 厂商: \(text)")
                case K65UUID.devInfoSerialNumber:
                    let sn = XiaomiWearProtocol.sanitizeDeviceInfoString(value, maxLength: 20)
                    let masked = sn.count >= 8 ? "\(sn.prefix(4))…\(sn.suffix(4))" : sn
                    if self.hardwareInfo.serialNumber == nil {
                        self.hardwareInfo.serialNumber = sn
                    }
                    self.onLog?(.rx, "[180A/2A25] SN(安全截断): \(masked)")
                case K65UUID.devInfoFirmwareRev:
                    let ver = XiaomiWearProtocol.sanitizeDeviceInfoString(value, maxLength: 20)
                    self.hardwareInfo.bleStackRevision = ver
                    self.onLog?(.rx, "[180A/2A26] BLE 协议栈: \(ver)")
                case K65UUID.devInfoHardwareRev:
                    let hw = XiaomiWearProtocol.sanitizeDeviceInfoString(value, maxLength: 20)
                    self.hardwareInfo.hardwareRevision = hw
                    self.onLog?(.rx, "[180A/2A27] 硬件版本: \(hw)")
                default:
                    break
                }
            }
            return
        }

        if characteristic.uuid == K65UUID.wearSDP {
            DispatchQueue.main.async {
                self.hardwareInfo.wearSDPHex = value.hexString
                self.onLog?(.rx, "[FDAB/0001] Wear SDP: \(value.hexString)")
            }
            return
        }

        if characteristic.uuid == K65UUID.miVersion {
            DispatchQueue.main.async {
                self.hardwareInfo.miServiceVersionHex = value.hexString
                self.onLog?(.rx, "[FE95/0050] Mi Service 版本: \(value.hexString)")
            }
            return
        }

        if characteristic.service?.uuid == K65UUID.xiaomiService {
            let expectedID = peripheral.identifier
            DispatchQueue.main.async {
                guard self.activePeripheral?.identifier == expectedID else { return }
                switch characteristic.uuid {
                case K65UUID.miWearDataSIG:
                    self.handleTxChannelNotification(value)
                case K65UUID.miWearAuthSIG:
                    self.handleRxChannelNotification(value, on: peripheral)
                case K65UUID.miWearActivitySIG:
                    self.handleActivityChannelNotification(value, on: peripheral)
                case K65UUID.miWearUploadSIG:
                    self.handleUploadChannelNotification(value)
                default:
                    self.onLog?(.rx, "[\(svcShort)/\(charShort)] RAW(\(value.count)B): \(value.hexString)")
                }
            }
            return
        }

        let desc = XiaomiWearProtocol.describeIncomingPacket(value)
        DispatchQueue.main.async {
            self.onLog?(.rx, "[\(svcShort)/\(charShort)] \(desc)")
            self.onIncomingPayload?(value)
        }
    }
}
