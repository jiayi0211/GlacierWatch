import Foundation
import Combine

/// L2 活动文件重组器：接收 `0x0053` 解密后的 `[total u16 LE][num u16 LE (1-based)][slice]` 明文片段，
/// 支持首片前乱序缓存、幂等重复识别（返回 `madeProgress` 避免无限续期）、冲突中止与 IEEE 802.3 CRC-32 校验。
struct ActivityL2Assembler {
    struct CompleteFile: Equatable {
        let fileID: WatchFileID
        let padByte: UInt8
        let rawData: Data
        let body: Data
        let crcExpected: UInt32
        let crcComputed: UInt32
        let crcValid: Bool
        let isEmptyFile: Bool
        let chunkCount: Int
    }

    enum Outcome: Equatable {
        case incomplete(received: Int, total: Int, madeProgress: Bool)
        case completed(CompleteFile)
        case failed(String)
    }

    static let maxL2Chunks: Int = 1024
    static let maxFileBytes: Int = 2 * 1024 * 1024

    private var expectedTotal: Int = 0
    private var chunks: [Int: Data] = [:]
    private var totalBytes: Int = 0

    mutating func reset() {
        expectedTotal = 0
        chunks.removeAll(keepingCapacity: false)
        totalBytes = 0
    }

    var isInProgress: Bool {
        expectedTotal > 0
    }

    mutating func addDecryptedSlice(_ data: Data) -> Outcome {
        let b = [UInt8](data)
        guard b.count >= 4 else {
            reset()
            return .failed("L2 分片头不足 4 字节 (\(b.count)B)")
        }
        let total = Int(UInt16(b[0]) | (UInt16(b[1]) << 8))
        let num = Int(UInt16(b[2]) | (UInt16(b[3]) << 8))
        let slice = Data(b[4..<b.count])

        guard total >= 1, total <= Self.maxL2Chunks else {
            reset()
            return .failed("L2 分片总数越界 (total=\(total))")
        }
        guard num >= 1, num <= total else {
            reset()
            return .failed("L2 分片序号非法 (num=\(num)/total=\(total))")
        }

        // 支持任意合法分片先到达（含首片前乱序），在上限内暂存并等待 1...total 全部收齐
        if expectedTotal == 0 {
            expectedTotal = total
            chunks.removeAll(keepingCapacity: true)
            totalBytes = 0
        } else if total != expectedTotal {
            let prevTotal = expectedTotal
            reset()
            return .failed("L2 分片总数中途跳变 (\(prevTotal) -> \(total))")
        }

        if let existing = chunks[num] {
            if existing == slice {
                // 同 num 同内容幂等忽略，madeProgress = false（禁止刷新无进展超时！）
                return .incomplete(received: chunks.count, total: expectedTotal, madeProgress: false)
            } else {
                // 同 num 不同内容判冲突中止
                reset()
                return .failed("L2 分片冲突: num=\(num) 内容不一致")
            }
        }

        let nextTotalBytes = totalBytes + slice.count
        guard nextTotalBytes <= Self.maxFileBytes else {
            reset()
            return .failed("L2 文件体积超出安全上限 (\(nextTotalBytes)B)")
        }

        chunks[num] = slice
        totalBytes = nextTotalBytes

        if chunks.count < expectedTotal {
            return .incomplete(received: chunks.count, total: expectedTotal, madeProgress: true)
        }

        // 所有 1...expectedTotal 分片到齐，按序重组
        var assembled = Data(capacity: totalBytes)
        for i in 1...expectedTotal {
            guard let part = chunks[i] else {
                reset()
                return .failed("L2 重组缺片 #\(i)")
            }
            assembled.append(part)
        }
        let count = expectedTotal
        reset()
        return Self.finalizeRawFile(assembled, chunkCount: count)
    }

    /// 校验已重组的完整原始文件 `id(7) | pad(1) | body | crc32(4)`（允许 12 字节且 CRC 正确的空文件，不假设零起始索引）
    static func finalizeRawFile(_ raw: Data, chunkCount: Int = 1) -> Outcome {
        let bytes = [UInt8](raw)
        guard bytes.count >= 12 else {
            return .failed("原始文件过短 (\(bytes.count)B < 12B)")
        }
        let idBytes = Data(bytes[0..<7])
        guard let fileID = WatchFileID(rawData: idBytes) else {
            return .failed("无法解析文件头 7B FileID")
        }
        let padByte = bytes[7]
        let crcStart = bytes.count - 4
        let normalizedRaw = Data(bytes)
        let payloadForCRC = Data(bytes[0..<crcStart])
        let crcExpected = UInt32(bytes[crcStart])
            | (UInt32(bytes[crcStart + 1]) << 8)
            | (UInt32(bytes[crcStart + 2]) << 16)
            | (UInt32(bytes[crcStart + 3]) << 24)
        let crcComputed = Self.fastCRC32(payloadForCRC)
        let crcValid = (crcComputed == crcExpected)
        let body = bytes.count > 12 ? Data(bytes[8..<crcStart]) : Data()
        let isEmpty = (bytes.count == 12 && crcValid)

        return .completed(CompleteFile(
            fileID: fileID,
            padByte: padByte,
            rawData: normalizedRaw,
            body: body,
            crcExpected: crcExpected,
            crcComputed: crcComputed,
            crcValid: crcValid,
            isEmptyFile: isEmpty,
            chunkCount: chunkCount
        ))
    }

    /// 标准 IEEE 802.3 / ISO-HDLC CRC-32（查表加速，`"123456789"` -> `0xCBF43926`）
    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    static func fastCRC32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = crc32Table[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}

/// 串行文件拉取状态机（`@MainActor` 严格串行隔离）：
/// 1) 暂停 `(8,45)` 1Hz 实时流（由 BLE 集中管理暂停态，防止同步期间被其他入口重开）
/// 2) 发 `(8,1)` 今日列表 -> 收齐后再发 `(8,2)` 历史列表（区分合法空列表与畸形/错误清单并支持重试）
/// 3) 依据 `RawHealthArchive` 增量策略跳过已定型历史文件
/// 4) 仅在 `.downloading` 且存在 `currentTarget` 时接收 L2 分片，单文件 8s 无新进展超时 + 45s 硬总时限，重试同步清理 L1 与 L2
/// 5) 严格禁止发送 `(8,5)` 删除表内文件
@MainActor
final class XiaomiActivityTransferCoordinator: ObservableObject {
    enum Phase: Equatable {
        case idle
        case listingToday
        case listingPast
        case listingTodayFull
        case planning
        case downloading(current: Int, total: Int, label: String)
        case persisting(current: Int, total: Int, label: String)
        case completed(SyncReport)
        case failed(String)

        var isRunning: Bool {
            switch self {
            case .listingToday, .listingPast, .listingTodayFull, .planning, .downloading, .persisting:
                return true
            default:
                return false
            }
        }

        var isDownloading: Bool {
            if case .downloading = self { return true }
            return false
        }

        var statusText: String {
            switch self {
            case .idle:
                return "待命"
            case .listingToday:
                return "正在获取今日健康文件清单 (8,1)…"
            case .listingPast:
                return "正在获取历史健康文件清单 (8,2)…"
            case .listingTodayFull:
                return "正在补查今日全量健康清单 (8,1 full=1)…"
            case .planning:
                return "正在校验本地归档并计算增量同步计划…"
            case .downloading(let cur, let total, let label):
                return "正在拉取 \(cur)/\(total)：\(label)"
            case .persisting(let cur, let total, let label):
                return "正在校验落盘 \(cur)/\(total)：\(label)"
            case .completed(let r):
                if r.isPartialFailure {
                    return "部分完成：新存 \(r.newlyStoredSnapshots) · 复验 \(r.verifiedExistingSnapshots) · 未取得 \(r.skippedOrFailedFiles.count) · 落盘失败 \(r.storageFailures)"
                }
                return "同步完成：新存 \(r.newlyStoredSnapshots) · 复验 \(r.verifiedExistingSnapshots) · 跳过已定型 \(r.skippedSettled)"
            case .failed(let msg):
                return "拉取中止：\(msg)"
            }
        }
    }

    struct SyncReport: Equatable {
        let transferID: UInt64
        let sessionGeneration: UInt64?
        let discoveredCount: Int
        let requestedCount: Int
        let skippedSettled: Int
        let newlyStoredSnapshots: Int
        let verifiedExistingSnapshots: Int
        let emptyFiles: Int
        let crcFailures: Int
        let timeouts: Int
        let storageFailures: Int
        let listFailures: Int
        let skippedOrFailedFiles: [WatchFileID]
        let savedFileIDs: [WatchFileID]
        let discoveredFileIDs: [WatchFileID]
        let finishedAt: Date

        var savedFiles: Int { newlyStoredSnapshots + verifiedExistingSnapshots }

        var isPartialFailure: Bool {
            storageFailures > 0 || !skippedOrFailedFiles.isEmpty || listFailures > 0
        }
    }

    @Published private(set) var phase: Phase = .idle

    var onSendCommand: ((K65CommandFrame) -> Void)?
    var onResetL1Channel: (() -> Void)?
    var onRealtimeStreamPauseChanged: ((Bool) -> Void)?
    var onLog: ((BLELogEntry.Direction, String) -> Void)?
    var onSyncFinished: ((SyncReport) -> Void)?

    private weak var activeArchive: RawHealthArchive?
    private var deviceModel: String?
    private var firmwareVersion: String?
    private var pausedRealtimeForCurrentSync: Bool = false
    private var expectedSessionGeneration: UInt64?

    private var todayIDs: [WatchFileID] = []
    private var pastIDs: [WatchFileID] = []
    private var todayFullIDs: [WatchFileID] = []
    private var discoveredFileIDs: [WatchFileID] = []
    private var listRetryCount: Int = 0
    private var listFailuresCount: Int = 0
    private var queue: [WatchFileID] = []
    private var currentTarget: WatchFileID?
    private var currentRetryCount: Int = 0
    private var totalPlannedCount: Int = 0
    private var skippedSettledCount: Int = 0
    private var discoveredTotalCount: Int = 0

    private var newlyStoredCount: Int = 0
    private var verifiedExistingCount: Int = 0
    private var emptyFilesCount: Int = 0
    private var crcFailuresCount: Int = 0
    private var timeoutsCount: Int = 0
    private var storageFailuresCount: Int = 0
    private var skippedOrFailedFiles: [WatchFileID] = []
    private var savedFileIDs: [WatchFileID] = []

    private var assembler = ActivityL2Assembler()
    private var stepTimer: DispatchWorkItem?
    private var fileHardDeadlineTimer: DispatchWorkItem?
    private var generation: UInt64 = 0
    private var currentAttemptID: UInt64 = 0
    private var syncWaiters: [UUID: CheckedContinuation<SyncReport?, Never>] = [:]

    private let listTimeoutSeconds: TimeInterval = 6.0
    private let fullListFallbackTimeoutSeconds: TimeInterval = 4.0
    private let fileNoProgressTimeoutSeconds: TimeInterval = 8.0
    private let fileHardDeadlineSeconds: TimeInterval = 45.0
    private let maxFileRetries: Int = 1
    private let maxListRetries: Int = 1

    func startSync(
        archive: RawHealthArchive,
        deviceModel: String?,
        firmwareVersion: String?,
        sessionGeneration: UInt64? = nil,
        pauseRealtimeStream: Bool = true
    ) {
        if phase.isRunning {
            onLog?(.info, "[0053同步] 已有进行中的原始文件拉取任务，忽略重复触发")
            return
        }

        generation &+= 1
        activeArchive = archive
        self.deviceModel = deviceModel
        self.firmwareVersion = firmwareVersion
        self.expectedSessionGeneration = sessionGeneration
        self.pausedRealtimeForCurrentSync = pauseRealtimeStream

        todayIDs.removeAll()
        pastIDs.removeAll()
        todayFullIDs.removeAll()
        discoveredFileIDs.removeAll()
        listRetryCount = 0
        listFailuresCount = 0
        queue.removeAll()
        currentTarget = nil
        currentRetryCount = 0
        totalPlannedCount = 0
        skippedSettledCount = 0
        discoveredTotalCount = 0
        newlyStoredCount = 0
        verifiedExistingCount = 0
        emptyFilesCount = 0
        crcFailuresCount = 0
        timeoutsCount = 0
        storageFailuresCount = 0
        skippedOrFailedFiles.removeAll()
        savedFileIDs.removeAll()
        assembler.reset()
        onResetL1Channel?()

        if pauseRealtimeStream {
            onRealtimeStreamPauseChanged?(true)
        }

        onLog?(.info, "[0053同步] 开始无损拉取 K65 原始健康文件（永不发 (8,5) 删表内数据）")
        requestTodayList()
    }

    /// 可等待的完整 0053 同步入口（复用进行中任务，支持调用者任务取消时立即安全清理 waiter）
    func syncAsync(
        archive: RawHealthArchive,
        deviceModel: String?,
        firmwareVersion: String?,
        sessionGeneration: UInt64? = nil,
        pauseRealtimeStream: Bool = true
    ) async -> SyncReport? {
        if Task.isCancelled { return nil }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if Task.isCancelled {
                    cont.resume(returning: nil)
                    return
                }
                syncWaiters[waiterID] = cont
                if !phase.isRunning {
                    startSync(
                        archive: archive,
                        deviceModel: deviceModel,
                        firmwareVersion: firmwareVersion,
                        sessionGeneration: sessionGeneration,
                        pauseRealtimeStream: pauseRealtimeStream
                    )
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if let cont = self?.syncWaiters.removeValue(forKey: waiterID) {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    private func resolveSyncWaiters(with report: SyncReport?) {
        guard !syncWaiters.isEmpty else { return }
        let waiters = Array(syncWaiters.values)
        syncWaiters.removeAll()
        for w in waiters {
            w.resume(returning: report)
        }
    }

    func handleFileRequestAck(status: Int?) {
        guard phase.isDownloading, let target = currentTarget else { return }
        guard let st = status, st != 0 else { return }
        onLog?(.warn, "[0053同步] 手表拒绝 (8,3) 文件请求 \(target.humanLabel) (status=\(st))")
        retryOrSkipCurrent(reason: "手表拒绝文件请求 status=\(st)")
    }

    func handleL1FrameAborted(reason: String) {
        guard phase.isDownloading, currentTarget != nil else { return }
        onLog?(.warn, "[0053同步] L1 0053 分片帧中止：\(reason)，立即进入重试/切换")
        retryOrSkipCurrent(reason: "L1 帧中止(\(reason))")
    }

    func cancel(reason: String? = nil) {
        let wasRunning = phase.isRunning
        cancelAllTimers()
        generation &+= 1
        currentAttemptID &+= 1
        assembler.reset()
        onResetL1Channel?()
        queue.removeAll()
        currentTarget = nil
        if wasRunning {
            releaseRealtimePauseIfNeeded()
            if let reason {
                phase = .failed(reason)
                onLog?(.warn, "[0053同步] 已中止：\(reason)")
            } else {
                phase = .idle
            }
        }
        resolveSyncWaiters(with: nil)
    }

    func handleFileListResponse(subtype: Int, ids: [WatchFileID], status: Int? = nil, isMalformed: Bool = false) {
        guard phase.isRunning else { return }
        let hasProtocolError = isMalformed || ((status ?? 0) != 0)

        if subtype == 1 && phase == .listingToday {
            cancelStepTimer()
            if hasProtocolError {
                onLog?(.warn, "[0053同步] (8,1) 今日清单异常 (status=\(status.map(String.init) ?? "nil"), malformed=\(isMalformed))")
                if listRetryCount < maxListRetries {
                    listRetryCount += 1
                    onLog?(.info, "[0053同步] 重试获取 (8,1) 今日清单 (第 \(listRetryCount) 次)")
                    sendTodayListQuery()
                } else {
                    listFailuresCount += 1
                    listRetryCount = 0
                    requestPastList()
                }
                return
            }
            todayIDs = ids
            listRetryCount = 0
            onLog?(.rx, "[0053同步] (8,1) 今日清单返回 \(ids.count) 份文件")
            requestPastList()
        } else if subtype == 2 && phase == .listingPast {
            cancelStepTimer()
            if hasProtocolError {
                onLog?(.warn, "[0053同步] (8,2) 历史清单异常 (status=\(status.map(String.init) ?? "nil"), malformed=\(isMalformed))")
                if listRetryCount < maxListRetries {
                    listRetryCount += 1
                    onLog?(.info, "[0053同步] 重试获取 (8,2) 历史清单 (第 \(listRetryCount) 次)")
                    sendPastListQuery()
                } else {
                    listFailuresCount += 1
                    listRetryCount = 0
                    maybeProbeFullTodayOrBeginDownloads()
                }
                return
            }
            pastIDs = ids
            listRetryCount = 0
            onLog?(.rx, "[0053同步] (8,2) 历史清单返回 \(ids.count) 份文件")
            maybeProbeFullTodayOrBeginDownloads()
        } else if subtype == 1 && phase == .listingTodayFull {
            cancelStepTimer()
            if hasProtocolError {
                onLog?(.info, "[0053同步] (8,1 full=1) 补查返回异常 (status=\(status.map(String.init) ?? "nil"), malformed=\(isMalformed))，按已有清单继续")
            } else {
                todayFullIDs = ids
                onLog?(.rx, "[0053同步] (8,1 full=1) 补查返回 \(ids.count) 份文件")
            }
            beginQueuedDownloads()
        }
    }

    func handleDecryptedActivitySlice(_ plainSlice: Data, sessionGeneration: UInt64? = nil) {
        // 严格会话代次与下载阶段门控：非 `.downloading` 或无 `currentTarget` 时绝不触碰定时器或推进同步
        if let expected = expectedSessionGeneration, let incoming = sessionGeneration, incoming != expected {
            onLog?(.warn, "[0053同步] 忽略过期蓝牙会话代次 (\(incoming) != \(expected)) 的 0053 分片")
            return
        }
        guard phase.isDownloading, let requested = currentTarget else {
            onLog?(.warn, "[0053同步] 当前非下载阶段 (\(phase.statusText))，忽略非预期 0053 分片 (\(plainSlice.count)B)")
            return
        }

        let outcome = assembler.addDecryptedSlice(plainSlice)
        switch outcome {
        case .incomplete(let received, let total, let madeProgress):
            // 只有真正产生新的唯一分片进展时才刷新 8 秒无进展定时器（重复分片绝不续期！）
            if madeProgress {
                armFileNoProgressTimeout(for: requested)
                if received == 1 || received == total {
                    onLog?(.rx, "[0053同步] L2 接收分片 \(received)/\(total) (\(plainSlice.count)B)")
                }
            }

        case .failed(let reason):
            onLog?(.warn, "[0053同步] L2 重组失败：\(reason)")
            retryOrSkipCurrent(reason: reason)

        case .completed(let file):
            let isTargetMatch = (requested == file.fileID)
            if !isTargetMatch {
                onLog?(.warn, "[0053同步] 文件头 FileID (\(file.fileID.hexString)) 与请求 (\(requested.hexString)) 不一致，按文件自身 ID 归档")
            }
            if file.padByte != 0 {
                onLog?(.info, "[0053同步] 文件 \(file.fileID.hexString) pad=0x\(String(format: "%02X", file.padByte)) (非 0，已保留)")
            }

            if !file.crcValid {
                crcFailuresCount += 1
                onLog?(.warn, String(
                    format: "[0053同步] CRC-32 校验失败 (%@): expected=0x%08X computed=0x%08X",
                    file.fileID.hexString, file.crcExpected, file.crcComputed
                ))
                if isTargetMatch {
                    retryOrSkipCurrent(reason: "CRC 校验失败")
                }
                return
            }

            if file.isEmptyFile {
                emptyFilesCount += 1
            }

            if isTargetMatch {
                cancelAllTimers()
                let idx = max(1, totalPlannedCount - queue.count)
                phase = .persisting(current: idx, total: totalPlannedCount, label: requested.humanLabel)
            }

            let opGen = generation
            let opAttempt = currentAttemptID
            let targetSnapshot = requested
            let archiveRef = activeArchive
            let devModel = deviceModel
            let fwVer = firmwareVersion

            // R10 + P1-09/P1-10 修复：带 (generation, attemptID) 双重校验的后台持久化；非目标旁路文件仅归档，不从计划队列移除
            Task { @MainActor [weak self] in
                guard let self else { return }
                var storedOK = true
                if let archive = archiveRef {
                    do {
                        let stored = try await archive.storeRawFileAsync(
                            file,
                            deviceModel: devModel,
                            firmwareVersion: fwVer
                        )
                        guard self.generation == opGen else { return }
                        if stored.isNewSnapshot {
                            self.newlyStoredCount += 1
                        } else {
                            self.verifiedExistingCount += 1
                        }
                        self.savedFileIDs.append(file.fileID)
                        let tag = isTargetMatch ? (stored.isNewSnapshot ? "新快照" : "已复验") : "旁路归档"
                        self.onLog?(.rx, "[0053同步] 已无损归档(\(tag)) \(file.fileID.humanLabel) (\(file.rawData.count)B, CRC OK\(file.isEmptyFile ? ", 空文件" : ""))")
                    } catch {
                        guard self.generation == opGen else { return }
                        storedOK = false
                        self.storageFailuresCount += 1
                        self.onLog?(.warn, "[0053同步] 原始文件落盘失败：\(error.localizedDescription)")
                    }
                }

                guard self.generation == opGen else { return }
                if isTargetMatch {
                    guard self.currentAttemptID == opAttempt, self.currentTarget == targetSnapshot else { return }
                    if storedOK {
                        self.currentTarget = nil
                        self.currentRetryCount = 0
                        self.requestNextFile()
                    } else {
                        self.retryOrSkipCurrent(reason: "原始文件落盘失败")
                    }
                }
            }
        }
    }

    private func requestTodayList() {
        phase = .listingToday
        listRetryCount = 0
        sendTodayListQuery()
    }

    private func sendTodayListQuery() {
        onSendCommand?(XiaomiWearProtocol.buildActivityFetchToday(forceFull: false))
        armStepTimer(seconds: listTimeoutSeconds) { [weak self] in
            guard let self, self.phase == .listingToday else { return }
            self.onLog?(.warn, "[0053同步] (8,1) 今日清单响应超时")
            if self.listRetryCount < self.maxListRetries {
                self.listRetryCount += 1
                self.sendTodayListQuery()
            } else {
                self.listFailuresCount += 1
                self.listRetryCount = 0
                self.requestPastList()
            }
        }
    }

    private func requestPastList() {
        phase = .listingPast
        listRetryCount = 0
        sendPastListQuery()
    }

    private func sendPastListQuery() {
        onSendCommand?(XiaomiWearProtocol.buildActivityFetchPast())
        armStepTimer(seconds: listTimeoutSeconds) { [weak self] in
            guard let self, self.phase == .listingPast else { return }
            self.onLog?(.warn, "[0053同步] (8,2) 历史清单响应超时")
            if self.listRetryCount < self.maxListRetries {
                self.listRetryCount += 1
                self.sendPastListQuery()
            } else {
                self.listFailuresCount += 1
                self.listRetryCount = 0
                self.maybeProbeFullTodayOrBeginDownloads()
            }
        }
    }

    /// 若 `(8,1 full=0)` 与 `(8,2)` 均未发现任何睡眠文件，追加一次只读 `(8,1 full=1)` 补查（绝不发送 (8,5) 删表！）
    private func maybeProbeFullTodayOrBeginDownloads() {
        let initialCombined = todayIDs + pastIDs
        let hasSleepCandidate = initialCombined.contains { fid in
            fid.isSleepDetails || fid.isSleepStages || (fid.category == .activity && fid.subtype == WatchFileID.ActivitySubtype.sleepStages)
        }
        if hasSleepCandidate {
            beginQueuedDownloads()
            return
        }
        phase = .listingTodayFull
        listRetryCount = 0
        onLog?(.info, "[0053同步] 常规清单暂未包含睡眠文件，尝试只读补查 (8,1 full=1)…")
        onSendCommand?(XiaomiWearProtocol.buildActivityFetchToday(forceFull: true))
        armStepTimer(seconds: fullListFallbackTimeoutSeconds) { [weak self] in
            guard let self, self.phase == .listingTodayFull else { return }
            self.onLog?(.info, "[0053同步] (8,1 full=1) 补查无响应，按已有清单继续")
            self.beginQueuedDownloads()
        }
    }

    private func beginQueuedDownloads() {
        guard phase == .listingPast || phase == .listingToday || phase == .listingTodayFull else { return }
        phase = .planning
        var uniqueMap: [Data: WatchFileID] = [:]
        for fid in todayIDs + todayFullIDs + pastIDs {
            uniqueMap[fid.rawData] = fid
        }
        let mergedSorted = uniqueMap.values.sorted()
        discoveredFileIDs = mergedSorted
        discoveredTotalCount = mergedSorted.count
        if !mergedSorted.isEmpty {
            let breakdown = Self.summarizeDiscoveredFileIDs(mergedSorted)
            onLog?(.info, "[0053同步] 发现文件明细：\(breakdown)")
        }

        let opGen = generation
        let archiveRef = activeArchive
        // R10 + P1-09 修复：前置切换 .planning 阻断重复 (8,2) 重入，在后台核验磁盘并计算增量计划
        Task { @MainActor [weak self] in
            guard let self else { return }
            let plan: RawHealthArchive.SyncPlan
            if let archive = archiveRef {
                plan = await archive.makeSyncPlanAsync(discoveredIDs: mergedSorted, now: Date())
            } else {
                plan = RawHealthArchive.SyncPlan(toFetch: mergedSorted, skippedSettled: [])
            }
            guard self.generation == opGen, self.phase == .planning else { return }
            self.queue = plan.toFetch
            self.totalPlannedCount = self.queue.count
            self.skippedSettledCount = plan.skippedSettled.count
            self.onLog?(.info, "[0053同步] 清单合并共 \(self.discoveredTotalCount) 份：待拉取 \(self.totalPlannedCount) 份，跳过已定型 \(self.skippedSettledCount) 份")
            self.requestNextFile()
        }
    }

    private func requestNextFile() {
        cancelAllTimers()
        assembler.reset()
        onResetL1Channel?()
        guard !queue.isEmpty else {
            finishSuccessfully()
            return
        }
        let next = queue.removeFirst()
        currentAttemptID &+= 1
        currentTarget = next
        currentRetryCount = 0
        let index = max(1, totalPlannedCount - queue.count)
        phase = .downloading(current: index, total: totalPlannedCount, label: next.humanLabel)
        onSendCommand?(XiaomiWearProtocol.buildActivityFileRequest(fileID: next))
        armFileNoProgressTimeout(for: next)
        armFileHardDeadline(for: next)
    }

    private func armFileNoProgressTimeout(for target: WatchFileID) {
        armStepTimer(seconds: fileNoProgressTimeoutSeconds) { [weak self] in
            guard let self, self.currentTarget == target else { return }
            self.timeoutsCount += 1
            self.onLog?(.warn, "[0053同步] 文件 \(target.humanLabel) (\(target.hexString)) 8 秒无新进展超时")
            self.retryOrSkipCurrent(reason: "无进展超时")
        }
    }

    private func armFileHardDeadline(for target: WatchFileID) {
        cancelHardDeadlineTimer()
        let gen = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen, self.currentTarget == target else { return }
            self.timeoutsCount += 1
            self.onLog?(.warn, "[0053同步] 文件 \(target.humanLabel) (\(target.hexString)) 超过整文件 45 秒硬上限")
            self.retryOrSkipCurrent(reason: "超过总耗时上限")
        }
        fileHardDeadlineTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + fileHardDeadlineSeconds, execute: item)
    }

    private func retryOrSkipCurrent(reason: String) {
        cancelAllTimers()
        assembler.reset()
        onResetL1Channel?()
        guard let target = currentTarget else {
            return
        }
        if currentRetryCount < maxFileRetries {
            currentRetryCount += 1
            currentAttemptID &+= 1
            let index = max(1, totalPlannedCount - queue.count)
            phase = .downloading(current: index, total: totalPlannedCount, label: target.humanLabel)
            onLog?(.info, "[0053同步] 重试拉取 \(target.humanLabel) (第 \(currentRetryCount) 次，原因：\(reason))")
            onSendCommand?(XiaomiWearProtocol.buildActivityFileRequest(fileID: target))
            armFileNoProgressTimeout(for: target)
            armFileHardDeadline(for: target)
        } else {
            onLog?(.warn, "[0053同步] 跳过未取得文件 \(target.humanLabel) (\(target.hexString))")
            skippedOrFailedFiles.append(target)
            currentTarget = nil
            currentRetryCount = 0
            requestNextFile()
        }
    }

    private func finishSuccessfully() {
        cancelAllTimers()
        releaseRealtimePauseIfNeeded()
        let report = SyncReport(
            transferID: generation,
            sessionGeneration: expectedSessionGeneration,
            discoveredCount: discoveredTotalCount,
            requestedCount: totalPlannedCount,
            skippedSettled: skippedSettledCount,
            newlyStoredSnapshots: newlyStoredCount,
            verifiedExistingSnapshots: verifiedExistingCount,
            emptyFiles: emptyFilesCount,
            crcFailures: crcFailuresCount,
            timeouts: timeoutsCount,
            storageFailures: storageFailuresCount,
            listFailures: listFailuresCount,
            skippedOrFailedFiles: skippedOrFailedFiles,
            savedFileIDs: savedFileIDs,
            discoveredFileIDs: discoveredFileIDs,
            finishedAt: Date()
        )
        let hadLiveWaiters = !syncWaiters.isEmpty
        phase = .completed(report)
        let statusTag = report.isPartialFailure ? "部分完成" : "完成"
        onLog?(.info, "[0053同步] \(statusTag)：发现 \(report.discoveredCount) 份，新存 \(report.newlyStoredSnapshots) / 复验 \(report.verifiedExistingSnapshots)，跳过已定型 \(report.skippedSettled)，未取得 \(report.skippedOrFailedFiles.count)，落盘失败 \(report.storageFailures)")
        resolveSyncWaiters(with: report)
        // 若有活跃 async 等待者，先让出一次主队列轮次供其通过 transferID 认领唯一收尾权；
        // 若所有等待者均已取消（或为独立 startSync），onSyncFinished 兜底认领，保证每个 transferID 严格有且仅有 1 个收尾执行者！
        if hadLiveWaiters {
            DispatchQueue.main.async { [weak self] in
                self?.onSyncFinished?(report)
            }
        } else {
            onSyncFinished?(report)
        }
    }

    static func summarizeDiscoveredFileIDs(_ ids: [WatchFileID]) -> String {
        guard !ids.isEmpty else { return "无文件 (0 份)" }
        var counts: [String: Int] = [:]
        var order: [String] = []
        for fid in ids {
            let label = fid.humanLabel
            if counts[label] == nil {
                order.append(label)
            }
            counts[label, default: 0] += 1
        }
        return order.map { "\($0)×\(counts[$0] ?? 1)" }.joined(separator: " · ")
    }

    private func releaseRealtimePauseIfNeeded() {
        guard pausedRealtimeForCurrentSync else { return }
        pausedRealtimeForCurrentSync = false
        onRealtimeStreamPauseChanged?(false)
    }

    private func armStepTimer(seconds: TimeInterval, action: @escaping () -> Void) {
        cancelStepTimer()
        let gen = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen else { return }
            action()
        }
        stepTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func cancelStepTimer() {
        stepTimer?.cancel()
        stepTimer = nil
    }

    private func cancelHardDeadlineTimer() {
        fileHardDeadlineTimer?.cancel()
        fileHardDeadlineTimer = nil
    }

    private func cancelAllTimers() {
        cancelStepTimer()
        cancelHardDeadlineTimer()
    }
}
