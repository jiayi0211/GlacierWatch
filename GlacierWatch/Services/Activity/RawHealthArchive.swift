import Foundation
import Combine
import CryptoKit

/// 不可变原始健康二进制档案库（`@MainActor` 隔离）：
/// - 永远先于解析完成原子落盘 (`Application Support/GlacierWatch/RawHealthArchive/`)
/// - 以 `fileID(7B hex) + 完整 SHA-256` 作为唯一身份（杜绝 32 位前缀碰撞）
/// - 分离首次归档时间 `fetchedAt` 与最近核验时间 `lastSeenAt`，增量计划与最新副本均以最近核验时间为准
/// - 落盘与 manifest 写入错误显式上抛，损坏 manifest 自动备份并从磁盘孤儿 `.bin` 恢复
/// - 提供严格白名单脱敏导出（绝不导出 SPORTS/GPS/未知类型原始载荷，且受全局字节预算约束）
@MainActor
final class RawHealthArchive: ObservableObject {
    enum ParseStatusKind: String, Codable, Equatable {
        case pending
        case success
        case partial
        case empty
        case unsupportedVersion
        case corrupted
    }

    struct ParseDiagnostic: Codable, Equatable, Sendable {
        var status: ParseStatusKind
        var summary: String
        var errorOffset: Int?
        var updatedAt: Date
    }

    struct Entry: Identifiable, Codable, Equatable, Sendable {
        let id: String // "<fileIDHex>_<fullSha256>"
        let fileIDHex: String
        let timestamp: UInt32
        let timezoneQuarterHours: Int8
        let category: UInt8
        let subtype: UInt8
        let detailType: UInt8
        let version: UInt8
        let humanLabel: String
        let fileName: String
        let byteCount: Int
        let sha256: String
        let crcValid: Bool
        let isEmptyFile: Bool
        let fetchedAt: Date
        var lastSeenAt: Date
        let deviceModel: String?
        let firmwareVersion: String?
        var parseDiagnostic: ParseDiagnostic

        var shortSHA: String { String(sha256.prefix(8)) }

        /// 最近一次确认有效的观测时间（避免同内容重拉后因 `fetchedAt` 不变而永久反复拉取）
        var lastVerifiedAt: Date { max(fetchedAt, lastSeenAt) }

        var fileID: WatchFileID? {
            guard let data = RawHealthArchive.hexToData(fileIDHex) else { return nil }
            return WatchFileID(rawData: data)
        }

        var fileDate: Date {
            Date(timeIntervalSince1970: TimeInterval(timestamp))
        }

        enum CodingKeys: String, CodingKey {
            case id, fileIDHex, timestamp, timezoneQuarterHours, category, subtype, detailType, version
            case humanLabel, fileName, byteCount, sha256, crcValid, isEmptyFile
            case fetchedAt, lastSeenAt, deviceModel, firmwareVersion, parseDiagnostic
        }

        init(
            id: String,
            fileIDHex: String,
            timestamp: UInt32,
            timezoneQuarterHours: Int8,
            category: UInt8,
            subtype: UInt8,
            detailType: UInt8,
            version: UInt8,
            humanLabel: String,
            fileName: String,
            byteCount: Int,
            sha256: String,
            crcValid: Bool,
            isEmptyFile: Bool,
            fetchedAt: Date,
            lastSeenAt: Date,
            deviceModel: String?,
            firmwareVersion: String?,
            parseDiagnostic: ParseDiagnostic
        ) {
            self.id = id
            self.fileIDHex = fileIDHex
            self.timestamp = timestamp
            self.timezoneQuarterHours = timezoneQuarterHours
            self.category = category
            self.subtype = subtype
            self.detailType = detailType
            self.version = version
            self.humanLabel = humanLabel
            self.fileName = fileName
            self.byteCount = byteCount
            self.sha256 = sha256
            self.crcValid = crcValid
            self.isEmptyFile = isEmptyFile
            self.fetchedAt = fetchedAt
            self.lastSeenAt = lastSeenAt
            self.deviceModel = deviceModel
            self.firmwareVersion = firmwareVersion
            self.parseDiagnostic = parseDiagnostic
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            fileIDHex = try c.decode(String.self, forKey: .fileIDHex)
            timestamp = try c.decode(UInt32.self, forKey: .timestamp)
            timezoneQuarterHours = try c.decode(Int8.self, forKey: .timezoneQuarterHours)
            category = try c.decode(UInt8.self, forKey: .category)
            subtype = try c.decode(UInt8.self, forKey: .subtype)
            detailType = try c.decode(UInt8.self, forKey: .detailType)
            version = try c.decode(UInt8.self, forKey: .version)
            humanLabel = try c.decode(String.self, forKey: .humanLabel)
            fileName = try c.decode(String.self, forKey: .fileName)
            byteCount = try c.decode(Int.self, forKey: .byteCount)
            sha256 = try c.decode(String.self, forKey: .sha256)
            crcValid = try c.decode(Bool.self, forKey: .crcValid)
            isEmptyFile = try c.decode(Bool.self, forKey: .isEmptyFile)
            let fetched = try c.decode(Date.self, forKey: .fetchedAt)
            fetchedAt = fetched
            // 兼容旧版 manifest（缺失 lastSeenAt 时平滑回退 fetchedAt，不触发损坏恢复）
            lastSeenAt = try c.decodeIfPresent(Date.self, forKey: .lastSeenAt) ?? fetched
            deviceModel = try c.decodeIfPresent(String.self, forKey: .deviceModel)
            firmwareVersion = try c.decodeIfPresent(String.self, forKey: .firmwareVersion)
            parseDiagnostic = try c.decode(ParseDiagnostic.self, forKey: .parseDiagnostic)
        }
    }

    struct StoreResult: Equatable {
        let entry: Entry
        let isNewSnapshot: Bool
    }

    struct SyncPlan: Equatable {
        let toFetch: [WatchFileID]
        let skippedSettled: [WatchFileID]
    }

    /// 供后台线程读取与精算的纯元数据描述符（主线程零磁盘 I/O！）
    struct ProcessingDescriptor: Sendable {
        let entry: Entry
        let fileURL: URL
        let isLatestForFileID: Bool
    }

    /// 供后台纯值处理的已加载快照项
    struct ProcessingItem: Sendable {
        let entry: Entry
        let rawData: Data
        let isLatestForFileID: Bool
    }

    /// 严格字段白名单脱敏导出结构（绝不序列化 AuthKey / Token / SN / MAC / SPORTS / GPS 原始载荷）
    struct AnonymizedExportBundle: Codable {
        struct ExportedEntryDTO: Codable {
            let shortID: String
            let fileIDHex: String
            let timestamp: UInt32
            let timezoneQuarterHours: Int8
            let category: UInt8
            let subtype: UInt8
            let detailType: UInt8
            let version: UInt8
            let byteCount: Int
            let sha256Prefix16: String
            let crcValid: Bool
            let isEmptyFile: Bool
            let fetchedAt: Date
            let lastSeenAt: Date
            let parseStatus: ParseStatusKind
            let parseErrorOffset: Int?
        }

        struct ExportedItem: Codable {
            let entry: ExportedEntryDTO
            let rawBase64: String?
            let rawOmittedReason: String?
        }

        let schemaVersion: Int
        let exportedAt: Date
        let deviceModel: String
        let firmwareVersion: String
        let totalArchiveEntries: Int
        let exportedItemCount: Int
        let includedRawCount: Int
        let omittedSensitiveOrBudgetCount: Int
        let versionSummary: [String: Int]
        let items: [ExportedItem]
    }

    struct ExportResult {
        let json: String
        let exportedItemCount: Int
        let includedRawCount: Int
        let omittedCount: Int
        let totalEntries: Int
    }

    @Published private(set) var entries: [Entry] = []

    let rootDirectory: URL
    private let manifestURL: URL
    private let fileManager = FileManager.default
    /// 专用串行磁盘 I/O 队列：保证归档落盘与同步计划实体核验绝不阻塞 MainActor / CoreBluetooth 队列
    private let ioQueue = DispatchQueue(label: "com.glacierwatch.rawarchive.io", qos: .userInitiated)
    /// 跨 `await` 的串行 manifest 事务链：保证“读取内存 -> 后台落盘 -> 成功才提交内存”严格 FIFO 互斥，绝不重入交叉
    private var manifestTransactionTail: Task<Void, Never>?
    private static let settleAgeSeconds: TimeInterval = 36 * 3600

    private func runSerializedManifestTransaction<T>(
        _ body: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        let previous = manifestTransactionTail
        let work = Task<T, Error> { @MainActor in
            _ = await previous?.value
            return try await body()
        }
        manifestTransactionTail = Task<Void, Never> {
            _ = try? await work.value
        }
        return try await work.value
    }

    init(directory: URL? = nil) {
        if let directory {
            self.rootDirectory = directory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootDirectory = appSupport
                .appendingPathComponent("GlacierWatch", isDirectory: true)
                .appendingPathComponent("RawHealthArchive", isDirectory: true)
        }
        self.manifestURL = rootDirectory.appendingPathComponent("manifest.json")
        try? ensureDirectory()
        loadManifestOrRecover()
    }

    func loadRawData(for entry: Entry) -> Data? {
        let url = rootDirectory.appendingPathComponent(entry.fileName)
        return try? Data(contentsOf: url)
    }

    func updateParseDiagnostic(entryID: String, diagnostic: ParseDiagnostic) {
        batchUpdateParseDiagnostics([entryID: diagnostic])
    }

    /// 批量更新解析诊断：走统一的跨 `await` 串行 manifest 事务调度器，先后台持久化再提交内存状态
    func batchUpdateParseDiagnostics(_ updates: [String: ParseDiagnostic]) {
        guard !updates.isEmpty else { return }
        let rootDir = rootDirectory
        let manURL = manifestURL
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await self.runSerializedManifestTransaction {
                var nextEntries = self.entries
                var changed = false
                for idx in nextEntries.indices {
                    if let diag = updates[nextEntries[idx].id] {
                        nextEntries[idx].parseDiagnostic = diag
                        changed = true
                    }
                }
                guard changed else { return }
                let snapshotToPersist = nextEntries
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    self.ioQueue.async {
                        do {
                            try Self.writeManifestAtomically(snapshotToPersist, to: manURL, rootDirectory: rootDir)
                            cont.resume(returning: ())
                        } catch {
                            cont.resume(throwing: error)
                        }
                    }
                }
                self.entries = nextEntries
            }
        }
    }

    /// 返回每个 `fileIDHex` 最近核验的一条有效记录（按 `lastVerifiedAt` 决定，兼容 A->B->A 顺序）
    func latestValidEntriesByFileID() -> [Entry] {
        var latestByID: [String: Entry] = [:]
        for entry in entries where entry.crcValid && hasVerifiedBackingFile(entry) {
            if let existing = latestByID[entry.fileIDHex] {
                if entry.lastVerifiedAt > existing.lastVerifiedAt {
                    latestByID[entry.fileIDHex] = entry
                }
            } else {
                latestByID[entry.fileIDHex] = entry
            }
        }
        return latestByID.values.sorted { lhs, rhs in
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
            return lhs.lastVerifiedAt < rhs.lastVerifiedAt
        }
    }

    /// 后台串行归档写入：全流程纳入 `runSerializedManifestTransaction` 跨 `await` 互斥事务，
    /// 在局部副本构造新 `entries` 并完成 `.bin` + `manifest.json` 原子写盘成功后再提交 `self.entries`（绝不提前脏改内存！）
    func storeRawFileAsync(
        _ file: ActivityL2Assembler.CompleteFile,
        deviceModel: String?,
        firmwareVersion: String?,
        fetchedAt: Date = Date()
    ) async throws -> StoreResult {
        try await runSerializedManifestTransaction {
            let rootDir = self.rootDirectory
            let manURL = self.manifestURL
            let cleanModel = Self.sanitizeDeviceField(deviceModel)
            let cleanFW = Self.sanitizeDeviceField(firmwareVersion)
            let existingNamesBySHA: [String: String] = Dictionary(
                self.entries.filter { $0.fileIDHex == file.fileID.hexString }.map { ($0.sha256, $0.fileName) },
                uniquingKeysWith: { first, _ in first }
            )

            // Step 1: 在后台串行队列计算 SHA-256 并原子写入/修复对应 `.bin` 实体
            let prepared: (sha: String, entryID: String, fileName: String) = try await withCheckedThrowingContinuation { cont in
                self.ioQueue.async {
                    do {
                        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
                        let sha = Self.sha256Hex(file.rawData)
                        let entryID = "\(file.fileID.hexString)_\(sha)"
                        let fileName = existingNamesBySHA[sha] ?? "\(file.fileID.hexString)_\(sha.prefix(16)).bin"
                        let fileURL = rootDir.appendingPathComponent(fileName)
                        let diskOK: Bool = {
                            guard let diskRaw = try? Data(contentsOf: fileURL) else { return false }
                            return Self.verifyRawIntegrity(diskRaw, expectedByteCount: file.rawData.count, expectedSHA256: sha)
                        }()
                        if !diskOK {
                            try file.rawData.write(to: fileURL, options: [.atomic])
                        }
                        cont.resume(returning: (sha, entryID, fileName))
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }

            // Step 2: 仅在局部副本 `nextEntries` 上构造合并结果，未落盘前绝不修改 `self.entries`
            var nextEntries = self.entries
            let storeResult: StoreResult
            if let existingIdx = nextEntries.firstIndex(where: { $0.fileIDHex == file.fileID.hexString && $0.sha256 == prepared.sha }) {
                nextEntries[existingIdx].lastSeenAt = max(nextEntries[existingIdx].lastSeenAt, fetchedAt)
                storeResult = StoreResult(entry: nextEntries[existingIdx], isNewSnapshot: false)
            } else {
                let initialDiag = ParseDiagnostic(
                    status: file.isEmptyFile ? .empty : .pending,
                    summary: file.isEmptyFile ? "12B 有效空文件" : "已归档，等待解析",
                    errorOffset: nil,
                    updatedAt: fetchedAt
                )
                let entry = Entry(
                    id: prepared.entryID,
                    fileIDHex: file.fileID.hexString,
                    timestamp: file.fileID.timestamp,
                    timezoneQuarterHours: file.fileID.timezoneQuarterHours,
                    category: file.fileID.category.rawValue,
                    subtype: file.fileID.subtype,
                    detailType: file.fileID.detailType.rawValue,
                    version: file.fileID.version,
                    humanLabel: file.fileID.humanLabel,
                    fileName: prepared.fileName,
                    byteCount: file.rawData.count,
                    sha256: prepared.sha,
                    crcValid: file.crcValid,
                    isEmptyFile: file.isEmptyFile,
                    fetchedAt: fetchedAt,
                    lastSeenAt: fetchedAt,
                    deviceModel: cleanModel,
                    firmwareVersion: cleanFW,
                    parseDiagnostic: initialDiag
                )
                nextEntries.insert(entry, at: 0)
                storeResult = StoreResult(entry: entry, isNewSnapshot: true)
            }

            // Step 3: 后台原子持久化 `manifest.json`，写盘成功后再提交内存 `self.entries`（失败时内存零污染！）
            let manifestSnapshot = nextEntries
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.ioQueue.async {
                    do {
                        try Self.writeManifestAtomically(manifestSnapshot, to: manURL, rootDirectory: rootDir)
                        cont.resume(returning: ())
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }

            self.entries = nextEntries
            return storeResult
        }
    }

    /// R10 修复：后台串行核验磁盘实体完整性并生成增量同步计划（主线程零磁盘读/SHA/CRC 计算！）
    func makeSyncPlanAsync(discoveredIDs: [WatchFileID], now: Date = Date()) async -> SyncPlan {
        let snapshotEntries = entries
        let rootDir = rootDirectory
        return await withCheckedContinuation { cont in
            ioQueue.async {
                let plan = Self.computeSyncPlanOffMain(
                    entries: snapshotEntries,
                    rootDirectory: rootDir,
                    discoveredIDs: discoveredIDs,
                    now: now
                )
                cont.resume(returning: plan)
            }
        }
    }

    private nonisolated static func writeManifestAtomically(_ entries: [Entry], to manifestURL: URL, rootDirectory: URL) throws {
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(entries)
        try data.write(to: manifestURL, options: [.atomic])
    }

    private nonisolated static func computeSyncPlanOffMain(
        entries: [Entry],
        rootDirectory: URL,
        discoveredIDs: [WatchFileID],
        now: Date
    ) -> SyncPlan {
        let dailyDetailTimestamps: [UInt32] = discoveredIDs
            .filter(\.isDailyDetails)
            .map(\.timestamp)
            .sorted()

        var bestVerifiedAtByID: [String: Date] = [:]
        for entry in entries where entry.crcValid {
            let url = rootDirectory.appendingPathComponent(entry.fileName)
            guard let raw = try? Data(contentsOf: url),
                  verifyRawIntegrity(raw, expectedByteCount: entry.byteCount, expectedSHA256: entry.sha256) else {
                continue
            }
            let verifiedAt = entry.lastVerifiedAt
            if let prev = bestVerifiedAtByID[entry.fileIDHex] {
                if verifiedAt > prev { bestVerifiedAtByID[entry.fileIDHex] = verifiedAt }
            } else {
                bestVerifiedAtByID[entry.fileIDHex] = verifiedAt
            }
        }

        var toFetch: [WatchFileID] = []
        var skipped: [WatchFileID] = []

        for fid in discoveredIDs {
            guard let verifiedAt = bestVerifiedAtByID[fid.hexString] else {
                toFetch.append(fid)
                continue
            }

            let fileDate = fid.date
            let age = now.timeIntervalSince(fileDate)
            let settledByAge = age > settleAgeSeconds
            let definitiveByAge = verifiedAt.timeIntervalSince(fileDate) >= settleAgeSeconds

            var settledAndDefinitive = settledByAge && definitiveByAge

            if !settledAndDefinitive && fid.isDailyDetails {
                if let nextTs = dailyDetailTimestamps.first(where: { $0 > fid.timestamp }) {
                    let nextStart = Date(timeIntervalSince1970: TimeInterval(nextTs))
                    if verifiedAt >= nextStart {
                        settledAndDefinitive = true
                    }
                }
            }

            if settledAndDefinitive {
                skipped.append(fid)
            } else {
                toFetch.append(fid)
            }
        }

        return SyncPlan(toFetch: toFetch, skippedSettled: skipped)
    }

    /// R7 + R10 修复：主线程仅传递全部 CRC 有效候选元数据（零读盘）；先在后台核验所有候选实体，再选出最新有效副本并报告损坏项！
    func makeProcessingDescriptors() -> [ProcessingDescriptor] {
        entries
            .filter(\.crcValid)
            .sorted { lhs, rhs in
                if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
                return lhs.lastVerifiedAt < rhs.lastVerifiedAt
            }
            .map { entry in
                ProcessingDescriptor(
                    entry: entry,
                    fileURL: rootDirectory.appendingPathComponent(entry.fileName),
                    isLatestForFileID: false
                )
            }
    }

    struct VerifiedSnapshotBatch: Sendable {
        let items: [ProcessingItem]
        let integrityFailureDiagnostics: [String: ParseDiagnostic]
    }

    /// 在后台线程核验全部候选磁盘实体：损坏副本记入诊断，并仅从已核验通过的实体中选取各 `fileIDHex` 最新副本（自动回退到完好旧副本！）
    nonisolated static func loadVerifiedProcessingItems(from descriptors: [ProcessingDescriptor], now: Date = Date()) -> VerifiedSnapshotBatch {
        var verifiedPairs: [(entry: Entry, raw: Data)] = []
        var failures: [String: ParseDiagnostic] = [:]

        for desc in descriptors {
            if Task.isCancelled { break }
            guard let raw = try? Data(contentsOf: desc.fileURL),
                  verifyRawIntegrity(raw, expectedByteCount: desc.entry.byteCount, expectedSHA256: desc.entry.sha256) else {
                failures[desc.entry.id] = ParseDiagnostic(
                    status: .corrupted,
                    summary: "磁盘原始文件缺失或 SHA-256/CRC-32 完整性校验失败",
                    errorOffset: 0,
                    updatedAt: now
                )
                continue
            }
            verifiedPairs.append((desc.entry, raw))
        }

        var latestByID: [String: Entry] = [:]
        for pair in verifiedPairs {
            let e = pair.entry
            if let existing = latestByID[e.fileIDHex] {
                if e.lastVerifiedAt > existing.lastVerifiedAt {
                    latestByID[e.fileIDHex] = e
                }
            } else {
                latestByID[e.fileIDHex] = e
            }
        }
        let latestIDs = Set(latestByID.values.map(\.id))

        var items: [ProcessingItem] = []
        items.reserveCapacity(verifiedPairs.count)
        for pair in verifiedPairs {
            let isLatest = latestIDs.contains(pair.entry.id)
            let isManual = pair.entry.category == WatchFileID.Category.activity.rawValue
                && pair.entry.subtype == WatchFileID.ActivitySubtype.manualSamples
                && pair.entry.detailType == WatchFileID.DetailType.details.rawValue
            if isLatest || isManual {
                items.append(ProcessingItem(
                    entry: pair.entry,
                    rawData: pair.raw,
                    isLatestForFileID: isLatest
                ))
            }
        }
        return VerifiedSnapshotBatch(items: items, integrityFailureDiagnostics: failures)
    }

    /// 增量同步计划（对齐 `ACTIVITY.md` §2.6 与 Codex 防坑评审）：
    /// - 仅信任磁盘实体存在且 CRC 有效的记录
    /// - 定型判断使用 `lastVerifiedAt`（`max(fetchedAt, lastSeenAt)`），避免同内容复验后无限重复拉取
    /// - 超过 36h 且在文件起点 36h 之后核验过的文件跳过
    /// - `DailyDetails` 仅在存在更晚开始的同类 `DailyDetails` 后继且核验时间不早于后继起始时间（无负宽限）时判定已关闭
    func makeSyncPlan(discoveredIDs: [WatchFileID], now: Date = Date()) -> SyncPlan {
        let dailyDetailTimestamps: [UInt32] = discoveredIDs
            .filter(\.isDailyDetails)
            .map(\.timestamp)
            .sorted()

        var bestVerifiedAtByID: [String: Date] = [:]
        for entry in entries where entry.crcValid && hasVerifiedBackingFile(entry) {
            let verifiedAt = entry.lastVerifiedAt
            if let prev = bestVerifiedAtByID[entry.fileIDHex] {
                if verifiedAt > prev { bestVerifiedAtByID[entry.fileIDHex] = verifiedAt }
            } else {
                bestVerifiedAtByID[entry.fileIDHex] = verifiedAt
            }
        }

        var toFetch: [WatchFileID] = []
        var skipped: [WatchFileID] = []

        for fid in discoveredIDs {
            guard let verifiedAt = bestVerifiedAtByID[fid.hexString] else {
                toFetch.append(fid)
                continue
            }

            let fileDate = fid.date
            let age = now.timeIntervalSince(fileDate)
            let settledByAge = age > Self.settleAgeSeconds
            let definitiveByAge = verifiedAt.timeIntervalSince(fileDate) >= Self.settleAgeSeconds

            var settledAndDefinitive = settledByAge && definitiveByAge

            if !settledAndDefinitive && fid.isDailyDetails {
                if let nextTs = dailyDetailTimestamps.first(where: { $0 > fid.timestamp }) {
                    let nextStart = Date(timeIntervalSince1970: TimeInterval(nextTs))
                    // 严格要求核验时间 >= 后继文件开启时刻（去除负 60 秒宽限，避免仍在增长的文件被提前停拉）
                    if verifiedAt >= nextStart {
                        settledAndDefinitive = true
                    }
                }
            }

            if settledAndDefinitive {
                skipped.append(fid)
            } else {
                toFetch.append(fid)
            }
        }

        return SyncPlan(toFetch: toFetch, skippedSettled: skipped)
    }

    /// 生成严格白名单脱敏诊断 JSON：
    /// - 绝不包含 AuthKey / Token / MAC / 序列号
    /// - 默认仅导出已审查的 ACTIVITY 类型原始载荷，严禁导出 SPORTS / GPS 轨迹或未知类型 raw payload
    /// - 受单文件上限与全局字节预算双重保护
    func exportAnonymizedJSON(
        deviceModel: String?,
        firmwareVersion: String?,
        includeRawPayloadMaxBytes: Int = 64 * 1024,
        maxTotalRawBytes: Int = 1_500_000,
        maxEntries: Int = 80
    ) -> ExportResult {
        var versionSummary: [String: Int] = [:]
        var exportedItems: [AnonymizedExportBundle.ExportedItem] = []
        var usedRawBytes = 0
        var includedRawCount = 0
        var omittedCount = 0

        for entry in entries.prefix(maxEntries) {
            versionSummary[entry.humanLabel, default: 0] += 1
            let dto = AnonymizedExportBundle.ExportedEntryDTO(
                shortID: "\(entry.fileIDHex)_\(entry.shortSHA)",
                fileIDHex: entry.fileIDHex,
                timestamp: entry.timestamp,
                timezoneQuarterHours: entry.timezoneQuarterHours,
                category: entry.category,
                subtype: entry.subtype,
                detailType: entry.detailType,
                version: entry.version,
                byteCount: entry.byteCount,
                sha256Prefix16: String(entry.sha256.prefix(16)),
                crcValid: entry.crcValid,
                isEmptyFile: entry.isEmptyFile,
                fetchedAt: entry.fetchedAt,
                lastSeenAt: entry.lastSeenAt,
                parseStatus: entry.parseDiagnostic.status,
                parseErrorOffset: entry.parseDiagnostic.errorOffset
            )

            let isReviewedActivityType = Self.isReviewedExportableActivity(
                category: entry.category,
                subtype: entry.subtype,
                detailType: entry.detailType,
                version: entry.version
            )

            var b64: String? = nil
            var omitReason: String? = nil

            if !isReviewedActivityType {
                omitReason = "omitted_unreviewed_or_location_sensitive_type"
                omittedCount += 1
            } else if let raw = loadRawData(for: entry) {
                // R12 修复：预算与单文件上限均按实际读取到的字节数核验，不盲信 manifest.byteCount
                if !Self.verifyRawIntegrity(raw, expectedByteCount: entry.byteCount, expectedSHA256: entry.sha256) {
                    omitReason = "omitted_disk_integrity_mismatch"
                    omittedCount += 1
                } else if raw.count > includeRawPayloadMaxBytes {
                    omitReason = "omitted_exceeds_per_file_limit"
                    omittedCount += 1
                } else if usedRawBytes + raw.count > maxTotalRawBytes {
                    omitReason = "omitted_exceeds_global_budget"
                    omittedCount += 1
                } else {
                    b64 = raw.base64EncodedString()
                    usedRawBytes += raw.count
                    includedRawCount += 1
                }
            } else {
                omitReason = "omitted_missing_disk_file"
                omittedCount += 1
            }

            exportedItems.append(.init(entry: dto, rawBase64: b64, rawOmittedReason: omitReason))
        }

        let bundle = AnonymizedExportBundle(
            schemaVersion: 2,
            exportedAt: Date(),
            deviceModel: Self.sanitizeDeviceField(deviceModel) ?? "midr.watch.k65",
            firmwareVersion: Self.sanitizeDeviceField(firmwareVersion) ?? "unknown",
            totalArchiveEntries: entries.count,
            exportedItemCount: exportedItems.count,
            includedRawCount: includedRawCount,
            omittedSensitiveOrBudgetCount: omittedCount,
            versionSummary: versionSummary,
            items: exportedItems
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let jsonStr: String
        if let data = try? encoder.encode(bundle), let str = String(data: data, encoding: .utf8) {
            jsonStr = str
        } else {
            jsonStr = "{}"
        }

        return ExportResult(
            json: jsonStr,
            exportedItemCount: exportedItems.count,
            includedRawCount: includedRawCount,
            omittedCount: omittedCount,
            totalEntries: entries.count
        )
    }

    /// 后台串行清理所有归档文件（走统一的 `runSerializedManifestTransaction` 事务链；若个别磁盘删除失败则保留该条目并返回失败文件名）
    @discardableResult
    func clearAllAsync() async throws -> [String] {
        try await runSerializedManifestTransaction {
            let current = self.entries
            let rootDir = self.rootDirectory
            let manURL = self.manifestURL
            let result: (remaining: [Entry], failedFiles: [String]) = try await withCheckedThrowingContinuation { cont in
                self.ioQueue.async {
                    do {
                        let fm = FileManager.default
                        var remaining: [Entry] = []
                        var failedFiles: [String] = []
                        for entry in current {
                            let url = rootDir.appendingPathComponent(entry.fileName)
                            if fm.fileExists(atPath: url.path) {
                                do {
                                    try fm.removeItem(at: url)
                                } catch {
                                    remaining.append(entry)
                                    failedFiles.append(entry.fileName)
                                }
                            }
                        }
                        try Self.writeManifestAtomically(remaining, to: manURL, rootDirectory: rootDir)
                        cont.resume(returning: (remaining, failedFiles))
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
            self.entries = result.remaining
            return result.failedFiles
        }
    }

    /// R7 修复：校验磁盘实体真实存在、字节数一致、完整 SHA-256 匹配且 CRC-32 通过
    private func hasVerifiedBackingFile(_ entry: Entry) -> Bool {
        let url = rootDirectory.appendingPathComponent(entry.fileName)
        guard let raw = try? Data(contentsOf: url) else { return false }
        return Self.verifyRawIntegrity(raw, expectedByteCount: entry.byteCount, expectedSHA256: entry.sha256)
    }

    nonisolated static func verifyRawIntegrity(_ raw: Data, expectedByteCount: Int, expectedSHA256: String) -> Bool {
        guard raw.count == expectedByteCount, raw.count >= 12 else { return false }
        guard sha256Hex(raw) == expectedSHA256 else { return false }
        guard case .completed(let complete) = ActivityL2Assembler.finalizeRawFile(raw), complete.crcValid else {
            return false
        }
        return true
    }

    private func ensureDirectory() throws {
        try fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    }

    private func loadManifestOrRecover() {
        guard fileManager.fileExists(atPath: manifestURL.path) else {
            entries = recoverOrphanBinFiles(existingIDs: [])
            if !entries.isEmpty { try? saveManifest() }
            return
        }

        do {
            let data = try Data(contentsOf: manifestURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            var decoded = try decoder.decode([Entry].self, from: data)
            let knownFiles = Set(decoded.map(\.fileName))
            let orphans = recoverOrphanBinFiles(existingIDs: knownFiles)
            if !orphans.isEmpty {
                decoded.append(contentsOf: orphans)
                entries = decoded
                try? saveManifest()
            } else {
                entries = decoded
            }
        } catch {
            // 损坏的 manifest 绝不静默清空丢失数据：备份损坏文件并从磁盘 `.bin` 实体重建索引
            let backupName = "manifest.corrupt.\(Int(Date().timeIntervalSince1970)).json"
            let backupURL = rootDirectory.appendingPathComponent(backupName)
            try? fileManager.moveItem(at: manifestURL, to: backupURL)
            entries = recoverOrphanBinFiles(existingIDs: [])
            if !entries.isEmpty {
                try? saveManifest()
            }
        }
    }

    private func recoverOrphanBinFiles(existingIDs knownFileNames: Set<String>) -> [Entry] {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var recovered: [Entry] = []
        for url in urls where url.pathExtension.lowercased() == "bin" {
            let fname = url.lastPathComponent
            guard !knownFileNames.contains(fname),
                  let raw = try? Data(contentsOf: url),
                  case .completed(let complete) = ActivityL2Assembler.finalizeRawFile(raw) else { continue }
            let sha = Self.sha256Hex(complete.rawData)
            let mdate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            let entry = Entry(
                id: "\(complete.fileID.hexString)_\(sha)",
                fileIDHex: complete.fileID.hexString,
                timestamp: complete.fileID.timestamp,
                timezoneQuarterHours: complete.fileID.timezoneQuarterHours,
                category: complete.fileID.category.rawValue,
                subtype: complete.fileID.subtype,
                detailType: complete.fileID.detailType.rawValue,
                version: complete.fileID.version,
                humanLabel: complete.fileID.humanLabel,
                fileName: fname,
                byteCount: complete.rawData.count,
                sha256: sha,
                crcValid: complete.crcValid,
                isEmptyFile: complete.isEmptyFile,
                fetchedAt: mdate,
                lastSeenAt: mdate,
                deviceModel: nil,
                firmwareVersion: nil,
                parseDiagnostic: ParseDiagnostic(
                    status: complete.isEmptyFile ? .empty : .pending,
                    summary: "从磁盘实体自动恢复",
                    errorOffset: nil,
                    updatedAt: Date()
                )
            )
            recovered.append(entry)
        }
        return recovered
    }

    private func saveManifest() throws {
        try ensureDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(entries)
        try data.write(to: manifestURL, options: [.atomic])
    }

    /// R12 修复：严格按已审查的 (category, subtype, detailType, version) 精确白名单放行，绝不包含 GPS/unknown/未知版本
    private static func isReviewedExportableActivity(category: UInt8, subtype: UInt8, detailType: UInt8, version: UInt8) -> Bool {
        guard category == WatchFileID.Category.activity.rawValue else { return false }
        let detDetails = WatchFileID.DetailType.details.rawValue
        let detSummary = WatchFileID.DetailType.summary.rawValue
        switch (subtype, detailType) {
        case (WatchFileID.ActivitySubtype.daily, detDetails):
            return (1...4).contains(version)
        case (WatchFileID.ActivitySubtype.daily, detSummary):
            return (3...5).contains(version)
        case (WatchFileID.ActivitySubtype.sleep, detDetails),
             (WatchFileID.ActivitySubtype.sleep, detSummary):
            return (1...6).contains(version)
        case (WatchFileID.ActivitySubtype.sleepStages, detDetails):
            return version == 2
        case (WatchFileID.ActivitySubtype.manualSamples, detDetails):
            return (1...2).contains(version)
        default:
            return false
        }
    }

    /// 严格清洗型号与固件号字段，仅保留 `[A-Za-z0-9._-]` 并限制长度，防止夹带 SN/MAC/Token
    static func sanitizeDeviceField(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let filtered = String(trimmed.unicodeScalars.filter { allowed.contains($0) }.prefix(32))
        return filtered.isEmpty ? nil : filtered
    }

    nonisolated static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func hexToData(_ hex: String) -> Data? {
        let cleaned = hex.replacingOccurrences(of: " ", with: "")
        guard cleaned.count % 2 == 0 else { return nil }
        var out = Data(capacity: cleaned.count / 2)
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2)
            guard let byte = UInt8(cleaned[idx..<next], radix: 16) else { return nil }
            out.append(byte)
            idx = next
        }
        return out
    }
}
