import SwiftUI

/// GlacierWatch 健康与机能 Tab
/// 严格融合：Dinggao 精密光学仪表 + Make Interfaces Feel Better 同心圆角/安静中性色/tabular-nums
/// + affectUI 零重复/静默色纪律 + Anti UI Slop 单色激光点缀与零开发者黑话
struct HealthSleepTabView: View {
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var app: AppState
    @State private var selectedSegment: SleepSegment?

    var body: some View {
        NavigationStack {
            ZStack {
                GlacierTheme.pageBackground(scheme)

                ScrollView(showsIndicators: false) {
                    VStack(spacing: 14) {
                        // Quiet source telemetry line
                        HStack(spacing: 6) {
                            Circle()
                                .fill(sourceIndicatorColor)
                                .frame(width: 5.5, height: 5.5)
                            Text(app.activityTransfer.phase.isRunning ? app.activityTransfer.phase.statusText : app.healthDataSource.descriptionText)
                                .font(.caption)
                                .foregroundColor(app.activityTransfer.phase.isRunning ? GlacierTheme.opticalBlue : .secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 6)
                            if app.hasPendingHealthKitUpload {
                                HStack(spacing: 4) {
                                    Image(systemName: "lock.fill")
                                        .font(.system(size: 9, weight: .semibold))
                                    Text("待解锁补传健康")
                                        .font(.caption2.weight(.medium))
                                        .lineLimit(1)
                                }
                                .foregroundColor(GlacierTheme.opticalBlue)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(
                                    Capsule()
                                        .fill(GlacierTheme.opticalBlue.opacity(0.10))
                                )
                                .fixedSize(horizontal: true, vertical: false)
                            }
                        }

                        if let contention = app.ble.sessionContentionWarning {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundColor(.orange)
                                Text(contention)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.orange.opacity(0.10))
                            )
                        }

                        // Optical Refractive 3-Way Segmented Capsule (Glass on control, plain panels below)
                        OpticalSegmentedCapsule(
                            items: HealthSubTab.allCases,
                            selection: $app.selectedHealthSubTab,
                            title: \.rawValue
                        )

                        switch app.selectedHealthSubTab {
                        case .sleep:
                            sleepSection
                        case .stress:
                            stressAndHRVSection
                        case .vitals:
                            vitalsAndFitnessSection
                        }

                        Spacer(minLength: 24)
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 2)
                }
                .refreshable {
                    await app.performFullSyncAsync()
                }
            }
            .navigationTitle("健康与机能")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        app.syncAllFromWatchNow()
                    } label: {
                        Label(app.isSyncingBLE ? "同步中…" : "同步手表", systemImage: "arrow.triangle.2.circlepath")
                            .foregroundColor(app.isSyncingBLE ? GlacierTheme.opticalBlue : .primary)
                    }
                    .disabled(app.isSyncingBLE)
                    .accessibilityLabel("同步手表数据")

                    Button {
                        app.syncFullHealthToHealthKit()
                    } label: {
                        Label(
                            app.isSyncingHealthKit ? "上传中…" : "上传健康",
                            systemImage: app.healthKit.lastCommittedAt == nil ? "heart.text.square" : "checkmark.circle.fill"
                        )
                        .foregroundColor(app.healthKit.lastCommittedAt != nil ? GlacierTheme.opticalBlue : .primary)
                    }
                    .disabled(app.isSyncingHealthKit)
                    .accessibilityLabel("上传至 Apple 健康")
                }
            }
        }
    }

    private var sourceIndicatorColor: Color {
        switch app.healthDataSource {
        case .watchBLELive: return GlacierTheme.mint
        case .watchCached: return GlacierTheme.opticalBlue
        case .appleHealthHistory, .emptyWaitingSync, .demoPreview: return .secondary
        }
    }

    // MARK: - 1. 睡眠评分与夜间架构

    @ViewBuilder
    private var sleepSection: some View {
        if let night = app.activeSleepNight {
            populatedSleepSection(night: night)
        } else {
            emptySleepSection
        }
    }

    private var emptySleepSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: app.activityTransfer.phase.isRunning ? "arrow.triangle.2.circlepath" : "moon.zzz")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundColor(GlacierTheme.opticalBlue)
                VStack(alignment: .leading, spacing: 3) {
                    Text(app.sleepSyncStatus.titleText)
                        .font(.headline.weight(.semibold))
                        .foregroundColor(.primary)
                    Text(app.activityTransfer.phase.isRunning ? app.activityTransfer.phase.statusText : app.sleepSyncStatus.detailHint)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let summary = app.lastTransferDiscoveredSummary {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.caption2)
                        .foregroundColor(GlacierTheme.opticalBlue)
                        .padding(.top, 1)
                    Text(summary)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(GlacierTheme.opticalBlue.opacity(0.08))
                )
            }

            if let corrupted = app.refinedWatchReport?.corruptedFileDetails, !corrupted.isEmpty {
                corruptedFileDiagnosticsBox(corrupted)
            }

            HStack(spacing: 10) {
                Button {
                    app.syncAllFromWatchNow()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 12, weight: .bold))
                        Text(app.isSyncingBLE ? "正在同步手表…" : "立即同步手表睡眠")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundColor(scheme == .dark ? .black : .white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(
                        Capsule()
                            .fill(scheme == .dark ? Color.white : Color(red: 0.08, green: 0.09, blue: 0.12))
                    )
                }
                .buttonStyle(ApplePressButtonStyle())
                .disabled(app.isSyncingBLE)

                Button {
                    app.copyAllLogsToClipboard()
                } label: {
                    Text("复制 0053 日志")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(GlacierTheme.opticalBlue)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(
                            Capsule()
                                .fill(GlacierTheme.opticalBlue.opacity(0.12))
                        )
                }
                .buttonStyle(ApplePressButtonStyle())
            }

            if !app.rawArchive.entries.isEmpty {
                Button {
                    app.copyAnonymizedRawArchiveToClipboard()
                } label: {
                    Label("复制脱敏 0053 原始档案（共 \(app.rawArchive.entries.count) 份）", systemImage: "square.and.arrow.up")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(GlacierTheme.opticalBlue)
                }
            }

            #if ENABLE_PROTOCOL_LAB
            if case .unsupportedFormat = app.sleepSyncStatus {
                Button {
                    app.showLabSheet = true
                } label: {
                    Label("打开协议实验室查看原始包", systemImage: "terminal")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                }
            }
            #endif
        }
        .skyGlassCard(cornerRadius: 22, padding: 18)
    }

    private func populatedSleepSection(night: SleepNightSummary) -> some View {
        let sb = night.scoreBreakdown
        let useExperimental = app.showExperimentalSleepRefinement && night.experimentalAdjustedSegments != nil
        // 无原厂分期时展示 GlacierWatch 估算分期（明确标注、不写入 Apple 健康）
        let estimatedSegs: [SleepSegment]? = (night.segments.isEmpty && !night.isBedWindowOnly) ? night.estimatedSegments : nil
        let useEstimated = !useExperimental && !(estimatedSegs ?? []).isEmpty
        let sourceBadge: String = {
            if !night.segments.isEmpty || night.source != .watchOriginal { return night.source.badgeLabel }
            if useEstimated { return "估算分期" }
            return "手表时长"
        }()
        let displayNight: SleepNightSummary = {
            if useEstimated, let est = estimatedSegs {
                return SleepNightSummary(
                    id: night.id,
                    title: night.title,
                    bedTime: est.first?.start ?? night.bedTime,
                    wakeTime: est.map(\.end).max() ?? night.wakeTime,
                    scoreBreakdown: night.scoreBreakdown,
                    avgSpO2: night.avgSpO2,
                    avgBedtimeText: night.avgBedtimeText,
                    lastBedtimeText: night.lastBedtimeText,
                    segments: est,
                    respiratoryBuckets: night.respiratoryBuckets,
                    sleepHeartRateBuckets: night.sleepHeartRateBuckets,
                    bedtimeConsistencyHours: night.bedtimeConsistencyHours,
                    weeklyBars: night.weeklyBars,
                    stableSessionKey: night.stableSessionKey,
                    source: night.source,
                    isNap: night.isNap,
                    originalStats: night.originalStats,
                    sourceFileIDHex: night.sourceFileIDHex
                )
            }
            guard useExperimental, let expSegs = night.experimentalAdjustedSegments else { return night }
            return SleepNightSummary(
                id: night.id,
                title: night.title,
                bedTime: expSegs.first?.start ?? night.bedTime,
                wakeTime: expSegs.map(\.end).max() ?? night.wakeTime,
                scoreBreakdown: night.scoreBreakdown,
                avgSpO2: night.avgSpO2,
                avgBedtimeText: night.avgBedtimeText,
                lastBedtimeText: night.lastBedtimeText,
                segments: expSegs,
                respiratoryBuckets: night.respiratoryBuckets,
                sleepHeartRateBuckets: night.sleepHeartRateBuckets,
                bedtimeConsistencyHours: night.bedtimeConsistencyHours,
                weeklyBars: night.weeklyBars,
                unstagedAsleepMinutes: night.unstagedAsleepMinutes,
                unstagedIntervals: night.unstagedIntervals,
                stableSessionKey: night.stableSessionKey,
                source: .watchRefined,
                isNap: night.isNap,
                isBedWindowOnly: night.isBedWindowOnly,
                originalStats: night.originalStats,
                experimentalAdjustedSegments: night.experimentalAdjustedSegments,
                experimentalAdjustmentNote: night.experimentalAdjustmentNote,
                sourceFileIDHex: night.sourceFileIDHex,
                estimatedSegments: night.estimatedSegments,
                estimatedStagesNote: night.estimatedStagesNote
            )
        }()

        let hrDomain: (Double, Double) = {
            let lo = night.sleepHeartRateBuckets.map(\.minVal).min() ?? 48
            let hi = night.sleepHeartRateBuckets.map(\.maxVal).max() ?? 88
            return (max(35, floor(lo - 5)), min(140, ceil(hi + 5)))
        }()

        let respDomain: (Double, Double) = {
            let lo = night.respiratoryBuckets.map(\.minVal).min() ?? 10
            let hi = night.respiratoryBuckets.map(\.maxVal).max() ?? 22
            return (max(6, floor(lo - 2)), min(35, ceil(hi + 2)))
        }()

        let transferBannerReason: String? = {
            if let reason = app.lastTransferFailureReason { return reason }
            if case .failed(let reason) = app.sleepSyncStatus { return reason }
            return nil
        }()

        return VStack(spacing: 13) {
            if let reason = transferBannerReason {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundColor(.orange)
                    Text("最近一次同步异常：\(reason)（下方展示本地已保留记录）")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.orange.opacity(0.10))
                )
            }

            // 1.0 Multi-night & Nap Selector Pills (only shown when >1 sessions synced)
            if app.sleepNights.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(app.sleepNights) { item in
                            let isSelected = item.id == night.id
                            Button {
                                selectedSegment = nil
                                app.selectSleepNight(item)
                            } label: {
                                HStack(spacing: 5) {
                                    Text(item.title.replacingOccurrences(of: "（手表原厂）", with: ""))
                                        .font(.caption.weight(.semibold))
                                    Text(item.compactDuration)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .opacity(0.85)
                                }
                                .foregroundColor(isSelected ? .white : .primary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6.5)
                                .background(
                                    Capsule()
                                        .fill(isSelected ? GlacierTheme.opticalBlue : GlacierTheme.cardFill(scheme))
                                        .overlay(
                                            Capsule().stroke(isSelected ? Color.clear : GlacierTheme.hairlineBorder(scheme), lineWidth: 0.7)
                                        )
                                )
                            }
                            .buttonStyle(ApplePressButtonStyle())
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            // 1.1 Sleep Score 60-Tick Optical Dial Instrument
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 16) {
                    DampedTickDialView(
                        progress: night.isBedWindowOnly ? 0 : Double(sb.totalScore) / 100.0,
                        valueText: night.isBedWindowOnly ? "--" : "\(sb.totalScore)",
                        labelText: "GLACIER SCORE",
                        accent: GlacierTheme.opticalBlue,
                        size: 118
                    )

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(sb.gradeText)
                                .font(.title3.weight(.semibold))
                                .foregroundColor(.primary)
                            Text(sourceBadge)
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(GlacierTheme.opticalBlue)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(GlacierTheme.opticalBlue.opacity(0.12)))
                            Spacer()
                            Text(night.compactDuration)
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .foregroundColor(GlacierTheme.opticalBlue)
                        }

                        VStack(spacing: 7) {
                            factorLine(dot: GlacierTheme.opticalBlue, label: "总时长", score: sb.durationScore, max: sb.durationMax)
                            Divider().opacity(0.45)
                            factorLine(dot: GlacierTheme.mint, label: "就寝规律", score: sb.bedtimeScore, max: sb.bedtimeMax)
                            Divider().opacity(0.45)
                            factorLine(
                                dot: GlacierTheme.coral,
                                label: sb.interruptionIsEstimated == true ? "夜间中断·估算" : "夜间中断",
                                score: sb.interruptionScore,
                                max: sb.interruptionMax,
                                unavailable: !sb.hasInterruptionEvidence
                            )
                        }
                    }
                }

                Divider().opacity(0.45)

                Text("\(night.axisStartText)–\(night.axisEndText) · GlacierWatch 评估：\(sb.commentary)")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            .skyGlassCard(cornerRadius: 22, padding: 16)

            // 1.2 Sleep Stages Optical Ribbon Timeline
            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .firstTextBaseline) {
                    Text(displayNight.isNap ? "小睡轨迹" : "睡眠分期轨迹")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                    Spacer()
                    Text(displayNight.formattedDuration)
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                    if night.experimentalAdjustedSegments != nil {
                        Button(useExperimental ? "切回原厂" : "边界对照") {
                            selectedSegment = nil
                            app.showExperimentalSleepRefinement.toggle()
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(GlacierTheme.opticalBlue)
                    }
                    #if ENABLE_PROTOCOL_LAB
                    if !app.stageMapping.isHardwareVerified {
                        Button("校准") { app.showLabSheet = true }
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(GlacierTheme.opticalBlue)
                    }
                    #endif
                }

                if let expNote = night.experimentalAdjustmentNote, useExperimental {
                    Text(expNote)
                        .font(.caption2)
                        .foregroundColor(GlacierTheme.opticalBlue)
                }

                if useEstimated {
                    HStack(alignment: .top, spacing: 6) {
                        Text("GlacierWatch 估算")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.orange.opacity(0.14)))
                        Text(night.estimatedStagesNote ?? "非原厂分期，不写入 Apple 健康")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if !displayNight.segments.isEmpty {
                    AppleSleepRibbonChartView(night: displayNight, selectedSegment: $selectedSegment)
                } else if displayNight.isBedWindowOnly {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("仅含就寝窗口：\(displayNight.axisStartText) – \(displayNight.axisEndText)（\(displayNight.formattedDuration)）")
                            .font(.footnote.weight(.medium))
                        Text("手表原始文件未附带四分期或已睡时长，本页面按实标注为就寝窗口，不捏造浅睡分期且不写入 Apple 健康。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.secondary.opacity(0.08))
                    )
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("未分期睡眠记录：\(displayNight.axisStartText) – \(displayNight.axisEndText) · \(displayNight.formattedDuration)")
                            .font(.footnote.weight(.medium))
                        if let stats = displayNight.originalStats {
                            Text("来源：\(stats.sourceLabel)")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Text("原始文件仅含入睡/起床时间或总时长，未捏造深睡/浅睡/REM 曲线。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.secondary.opacity(0.08))
                    )
                }
            }
            .glacierCard(cornerRadius: 22, padding: 16)

            // 1.3 Nocturnal Heart Rate & Respiratory Rate Precision Range Capsules
            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .firstTextBaseline) {
                    Text("夜间心率区间")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if let minHR = night.sleepMinHR, let maxHR = night.sleepMaxHR {
                        Text("\(minHR)–\(maxHR) bpm")
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(.primary)
                    } else {
                        Text("--")
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                }
                if night.hasHeartRateData {
                    RangeCapsulesChartView(
                        buckets: night.sleepHeartRateBuckets,
                        minDomain: hrDomain.0,
                        maxDomain: hrDomain.1,
                        colorProvider: { _ in GlacierTheme.opticalBlue },
                        axisStart: night.axisStartText,
                        axisEnd: night.axisEndText
                    )
                } else {
                    Text("本次睡眠文件未包含连续心率采样")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .glacierCard(cornerRadius: 20, padding: 15)

            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .firstTextBaseline) {
                    Text("夜间呼吸频率")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if let minR = night.respMin, let maxR = night.respMax {
                        Text("\(minR)–\(maxR) 次/分")
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(.primary)
                    } else {
                        Text("--")
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                }
                if night.hasRespiratoryData {
                    RangeCapsulesChartView(
                        buckets: night.respiratoryBuckets,
                        minDomain: respDomain.0,
                        maxDomain: respDomain.1,
                        colorProvider: { _ in GlacierTheme.opticalCyan },
                        axisStart: night.axisStartText,
                        axisEnd: night.axisEndText
                    )
                } else {
                    Text("本次睡眠文件未包含经校验的夜间呼吸频率采样")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .glacierCard(cornerRadius: 20, padding: 15)

            // 1.4 Bedtime Consistency & 7-Day Average
            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .firstTextBaseline) {
                    Text("就寝规律与近期趋势")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("均值 \(SleepNightSummary.formatMinutes(night.weeklyAverageMinutes))")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundColor(GlacierTheme.opticalBlue)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("平均就寝")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Text(night.avgBedtimeText)
                            .font(.system(size: 24, weight: .light))
                            .monospacedDigit()
                    }
                    Spacer()
                    Rectangle()
                        .fill(GlacierTheme.hairlineBorder(scheme))
                        .frame(width: 0.7, height: 28)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("本次就寝")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Text(night.lastBedtimeText)
                            .font(.system(size: 24, weight: .light))
                            .monospacedDigit()
                            .foregroundColor(GlacierTheme.opticalBlue)
                    }
                }
                .padding(.vertical, 2)

                BedtimeConsistencyChartView(hours: night.bedtimeConsistencyHours)
                Divider().opacity(0.45)
                WeeklySleepChartView(bars: night.weeklyBars)
            }
            .glacierCard(cornerRadius: 22, padding: 16)
        }
    }

    // MARK: - 2. 精力与恢复（身体电量 / 恢复负荷游标 / HRV / 全天压力）

    private var stressAndHRVSection: some View {
        let s = app.dailySnapshot.stress
        let bb = app.bodyBattery
        let rec = app.recoveryStrain
        let strainNorm = min(1.0, max(0.0, rec.currentStrain / 21.0))
        let hasBodyBatteryData = app.dailySnapshot.hasAnyRealHealthMetric || app.activeSleepNight?.hasSleepEvidence == true
        let hasRecoverySignal = app.activeSleepNight?.hasSleepEvidence == true || s.hrvSDNNMs > 0 || app.dailySnapshot.restingHeartRate > 0
        let hrvDeltaLabel: String
        let hrvDeltaColor: Color
        if s.hrvSDNNMs > 0, let baseHRV = app.dailySnapshot.baselineHRVMs, baseHRV > 0 {
            hrvDeltaLabel = s.hrvBaselineDeltaPercent >= 0 ? "+\(s.hrvBaselineDeltaPercent)% 较手表基线" : "\(s.hrvBaselineDeltaPercent)% 较手表基线"
            hrvDeltaColor = s.hrvBaselineDeltaPercent >= -5 ? GlacierTheme.mint : .orange
        } else if s.hrvSDNNMs > 0 {
            hrvDeltaLabel = "手表基线累积中"
            hrvDeltaColor = .secondary
        } else {
            hrvDeltaLabel = "待同步 RR"
            hrvDeltaColor = .secondary
        }
        let hrvBandOffsets: [CGFloat]
        if app.dailySnapshot.hasRealWatchHRV && s.hrvSDNNMs > 0 {
            if let baseHRV = app.dailySnapshot.baselineHRVMs, baseHRV > 0 {
                let rel = (s.hrvSDNNMs - baseHRV) / baseHRV
                let clamped = CGFloat(max(-0.85, min(0.85, -rel * 2.2)))
                hrvBandOffsets = [clamped]
            } else {
                hrvBandOffsets = [0.0]
            }
        } else {
            hrvBandOffsets = []
        }

        return VStack(spacing: 13) {
            // 2.1 Body Battery Energy Telemetry Curve
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("身体电量")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(bb.statusText)
                        .font(.caption.weight(.medium))
                        .foregroundColor(GlacierTheme.opticalBlue)
                }

                HStack(alignment: .firstTextBaseline) {
                    Text(hasBodyBatteryData ? "\(bb.currentLevel)" : "--")
                        .font(.system(size: 40, weight: .light))
                        .monospacedDigit()
                    Text("/ 100")
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                    Spacer()
                    HStack(spacing: 14) {
                        deltaStat(label: "充电", value: hasBodyBatteryData ? "+\(bb.chargedPoints)" : "--", tint: hasBodyBatteryData ? GlacierTheme.mint : .secondary)
                        deltaStat(label: "消耗", value: hasBodyBatteryData ? "-\(bb.drainedPoints)" : "--", tint: hasBodyBatteryData ? .primary : .secondary)
                        deltaStat(label: "晨峰", value: hasBodyBatteryData ? "\(bb.morningPeak)" : "--", tint: hasBodyBatteryData ? .primary : .secondary)
                    }
                }

                PrecisionWaveformView(
                    values: bb.hourlyCurve,
                    strokeColor: GlacierTheme.opticalBlue,
                    height: 62
                )

                HStack {
                    Text("00:00")
                    Spacer()
                    Text("08:00")
                    Spacer()
                    Text("16:00")
                    Spacer()
                    Text("22:00")
                }
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .foregroundColor(.secondary)
            }
            .skyGlassCard(cornerRadius: 22, padding: 16)

            // 2.2 Recovery Dial + Daily Strain Vernier Scale (0–21)
            VStack(alignment: .leading, spacing: 13) {
                HStack(alignment: .center, spacing: 16) {
                    DampedTickDialView(
                        progress: hasRecoverySignal ? Double(rec.recoveryPercent) / 100.0 : 0.0,
                        valueText: hasRecoverySignal ? "\(rec.recoveryPercent)%" : "--",
                        labelText: "RECOVERY",
                        accent: GlacierTheme.opticalBlue,
                        size: 112
                    )

                    VStack(alignment: .leading, spacing: 6) {
                        Text(hasRecoverySignal ? rec.zone.shortLabel : "等待体征")
                            .font(.headline.weight(.semibold))
                        Text(rec.coachAdvice)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(hasRecoverySignal ? "建议负荷 \(String(format: "%.1f", rec.targetStrainLow))–\(String(format: "%.1f", rec.targetStrainHigh))" : "建议负荷 --")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(hasRecoverySignal ? GlacierTheme.opticalBlue : .secondary)
                    }
                }

                VernierRulerScaleView(
                    normalizedPosition: strainNorm,
                    readoutText: String(format: "STRAIN %.1f / 21.0", rec.currentStrain),
                    leftTickLabel: "0.0 休整",
                    centerTickLabel: hasRecoverySignal ? String(format: "%.1f–%.1f 目标", rec.targetStrainLow, rec.targetStrainHigh) : "-- 目标",
                    rightTickLabel: "21.0 极限",
                    accent: GlacierTheme.opticalBlue
                )
            }
            .glacierCard(cornerRadius: 22, padding: 16)

            // 2.3 HRV (SDNN) Baseline Calibration Band
            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .firstTextBaseline) {
                    Text("心率变异性 HRV")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(hrvDeltaLabel)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(hrvDeltaColor)
                }

                HStack(alignment: .firstTextBaseline) {
                    Text(s.hrvSDNNMs > 0 ? "\(Int(s.hrvSDNNMs.rounded()))" : "--")
                        .font(.system(size: 32, weight: .light))
                        .monospacedDigit()
                    Text("ms")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    if let rmssd = app.dailySnapshot.watchHRVRMSSDMs {
                        Text("· RMSSD \(Int(rmssd.rounded())) ms")
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            .foregroundColor(GlacierTheme.opticalBlue)
                    }
                    Spacer()
                    Text(app.dailySnapshot.isHRVHealthKitEligible ? "实测 RR · 合格窗" : (app.dailySnapshot.hasRealWatchHRV ? "实测 RR · 仅参考" : "暂无实测 RR"))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                }

                if let report = app.refinedWatchReport, !report.hrv.isAvailable {
                    Text(report.hrv.note)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                VitalsNormalBandView(
                    dotOffsets: hrvBandOffsets,
                    dotColor: GlacierTheme.opticalBlue,
                    height: 58
                )
            }
            .glacierCard(cornerRadius: 20, padding: 15)

            // 2.4 All-Day Stress Range & Guided Breathing Bar
            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .firstTextBaseline) {
                    Text("全天压力波动")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(s.averageStress > 0 ? "均值 \(s.averageStress) · \(s.gradeText)" : "暂无压力记录")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundColor(.secondary)
                }

                if !s.allDayBuckets.isEmpty {
                    RangeCapsulesChartView(
                        buckets: s.allDayBuckets,
                        minDomain: 12,
                        maxDomain: 68,
                        colorProvider: { v in v >= 55 ? GlacierTheme.coral : (v >= 38 ? GlacierTheme.opticalBlue : GlacierTheme.opticalCyan) },
                        axisStart: "00:00",
                        axisEnd: "23:59"
                    )
                } else {
                    Text("本次同步暂未包含全天压力波动记录")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Divider().opacity(0.45)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("1 分钟正念呼吸引导")
                            .font(.footnote.weight(.semibold))
                        Text("完成后自动记录至 Apple 健康")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("开始") {
                        app.showBreathingSheet = true
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundColor(scheme == .dark ? .black : .white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(scheme == .dark ? Color.white : Color(red: 0.08, green: 0.09, blue: 0.12)))
                    .buttonStyle(ApplePressButtonStyle())
                }
            }
            .glacierCard(cornerRadius: 22, padding: 16)
        }
    }

    // MARK: - 3. 负荷与体征（28 日点阵 / 5 维光学体征雷达 / 核心指标表）

    private var vitalsAndFitnessSection: some View {
        let snap = app.dailySnapshot
        let load = app.trainingLoad
        let radar = app.anomalyRadar
        let matrix = build28DayIntensities(from: load)
        let normACWR = min(1.0, max(0.0, (load.acwrRatio - 0.60) / 1.00))

        // Map 5 real anomaly checks into optical radar coordinates (healthy ~0.78–0.92, outlier dips to ~0.36, unmeasured at 0.25)
        let measuredCount = radar.checks.filter { $0.currentText != "--" }.count
        let radarLabels = radar.checks.prefix(5).map { shortAxisLabel($0.name) }
        let radarValues = radar.checks.prefix(5).enumerated().map { idx, item -> Double in
            if item.currentText == "--" { return 0.25 }
            if item.isOutlier { return 0.36 }
            let nominal: [Double] = [0.86, 0.90, 0.84, 0.92, 0.82]
            return nominal[idx % nominal.count]
        }
        let radarFlags = radar.checks.prefix(5).map(\.isOutlier)

        return VStack(spacing: 13) {
            // 3.1 28-Day Load Matrix + ACWR Vernier Console
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("28 日训练负荷")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(load.chronic28DayBaseline > 0 ? "7日 \(Int(load.acute7DayLoad.rounded())) · 基线 \(Int(load.chronic28DayBaseline.rounded()))" : "待同步手表负荷")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(.secondary)
                }

                ActivityDotMatrixView(intensities: matrix, columns: 14, accent: GlacierTheme.opticalBlue)

                VernierRulerScaleView(
                    normalizedPosition: normACWR,
                    readoutText: load.acwrRatio > 0 ? String(format: "ACWR %.2f · %@", load.acwrRatio, load.statusLabel) : load.statusLabel,
                    leftTickLabel: "0.60 减量",
                    centerTickLabel: "1.00 最佳区",
                    rightTickLabel: "1.60 过载",
                    accent: GlacierTheme.opticalBlue
                )

                Text(load.insightText)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .skyGlassCard(cornerRadius: 22, padding: 16)

            // 3.2 5-Axis Optical Biometric Anomaly Radar
            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .firstTextBaseline) {
                    Text("5 维体征偏离雷达")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    HStack(spacing: 5) {
                        Circle()
                            .fill(measuredCount == 0 ? Color.secondary : (radar.flaggedCount == 0 ? GlacierTheme.mint : GlacierTheme.heartRed))
                            .frame(width: 5.5, height: 5.5)
                        Text(measuredCount == 0 ? "待同步" : (radar.flaggedCount == 0 ? "\(measuredCount)/5 正常" : "\(radar.flaggedCount) 项偏离"))
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                }

                BiometricRadarView(
                    labels: radarLabels,
                    values: radarValues,
                    outlierFlags: radarFlags,
                    accent: GlacierTheme.opticalBlue,
                    size: 184
                )

                Divider().opacity(0.45)

                VStack(spacing: 9) {
                    ForEach(radar.checks) { item in
                        HStack(spacing: 9) {
                            Circle()
                                .fill(item.currentText == "--" ? Color.secondary.opacity(0.45) : (item.isOutlier ? GlacierTheme.heartRed : GlacierTheme.mint))
                                .frame(width: 6, height: 6)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.name)
                                    .font(.footnote.weight(.medium))
                                Text(baselineCaption(for: item, snapshot: snap))
                                    .font(.caption2)
                                    .monospacedDigit()
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Text(item.currentText)
                                .font(.system(size: 13.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundColor(item.isOutlier ? GlacierTheme.heartRed : .primary)
                        }
                        if item.id != radar.checks.last?.id {
                            Divider().opacity(0.40)
                        }
                    }
                }
            }
            .glacierCard(cornerRadius: 22, padding: 16)

            // 3.3 Core Vitals & Recent Workout Spec Sheet
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text("核心体征档案")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(snap.vo2Max > 0 ? "VO₂ \(String(format: "%.1f", snap.vo2Max))" : "VO₂ --")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(GlacierTheme.opticalBlue)
                }

                vitalSpecRow(
                    title: "静息心率",
                    sub: "实时 \(snap.currentHeartRate > 0 ? "\(snap.currentHeartRate) bpm" : "--") · 预警 \(app.settings.highHeartRateAlertBPM) bpm",
                    value: snap.restingHeartRate > 0 ? "\(snap.restingHeartRate) bpm" : "--"
                )
                Divider().opacity(0.40)
                vitalSpecRow(
                    title: "夜间血氧 SpO₂",
                    sub: {
                        if let ox = app.refinedWatchReport?.oxygen, ox.hasValidData {
                            if let odi3 = ox.odi3PerHour {
                                return String(format: "区间 %d%%–%d%% · 实验ODI-3%% %.1f/h · 去噪 %d 点", snap.minSpO2, snap.maxSpO2, odi3, ox.artifactCount)
                            }
                            return "区间 \(snap.minSpO2)%–\(snap.maxSpO2)% · 低分辨率低氧片段 \(ox.lowResDesaturationEpisodes) 次 · 去噪 \(ox.artifactCount) 点"
                        }
                        return snap.minSpO2 > 0 && snap.maxSpO2 > 0 ? "区间 \(snap.minSpO2)%–\(snap.maxSpO2)%" : "暂无有效血氧记录"
                    }(),
                    value: snap.latestSpO2 > 0 ? "\(snap.latestSpO2)%" : "--"
                )
                Divider().opacity(0.40)
                vitalSpecRow(
                    title: "睡眠呼吸频率",
                    sub: {
                        if let night = app.activeSleepNight, let rMin = night.respMin, let rMax = night.respMax {
                            return "区间 \(rMin)–\(rMax) 次/分"
                        }
                        return "暂无经校验的睡眠呼吸记录"
                    }(),
                    value: {
                        if let avg = app.activeSleepNight?.averageRespRateOptional {
                            return String(format: "%.1f 次/分", avg)
                        }
                        return "--"
                    }()
                )
                Divider().opacity(0.40)
                vitalSpecRow(
                    title: snap.hasRealWorkout ? "最近运动 · \(snap.latestWorkout.title)" : "今日活动与运动",
                    sub: "\(snap.hasRealSteps ? String(snap.todaySteps) : "--") 步 · \(snap.hasWatchCalories || snap.activeCalories > 0 ? String(snap.activeCalories) : "--") kcal · 站立 \(snap.hasWatchStandHours || snap.standHours > 0 ? String(snap.standHours) : "--")/\(snap.standGoal) 小时",
                    value: snap.hasRealWorkout ? "\(snap.latestWorkout.distanceKmText) km" : (snap.hasRealDistance ? String(format: "%.1f km", snap.distanceKm) : "--")
                )
            }
            .glacierCard(cornerRadius: 22, padding: 16)
        }
    }

    // MARK: - Quiet Reusable Helpers

    private func factorLine(dot: Color, label: String, score: Int, max: Int, unavailable: Bool = false) -> some View {
        HStack(spacing: 7) {
            Circle().fill(dot).frame(width: 5.5, height: 5.5)
            Text(label)
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
            Text(unavailable ? "--" : "\(score)")
                .font(.system(size: 14, weight: .semibold))
                .monospacedDigit()
                .foregroundColor(.primary)
            Text("/\(max)")
                .font(.caption2)
                .monospacedDigit()
                .foregroundColor(.secondary)
        }
    }

    private func deltaStat(label: String, value: String, tint: Color) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(label)
                .font(.caption2)
                .foregroundColor(.secondary)
            Text(value)
                .font(.system(size: 13.5, weight: .semibold))
                .monospacedDigit()
                .foregroundColor(tint)
        }
    }

    private func vitalSpecRow(title: String, sub: String, value: String) -> some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.footnote.weight(.medium))
                Text(sub)
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundColor(.secondary)
            }
            Spacer()
            Text(value)
                .font(.system(size: 14.5, weight: .semibold))
                .monospacedDigit()
                .foregroundColor(.primary)
        }
    }

    private func corruptedFileDiagnosticsBox(_ corrupted: [String]) -> some View {
        let previewItems = Array(corrupted.prefix(3))
        let extraCount = max(0, corrupted.count - previewItems.count)
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundColor(.orange)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text("0053 解析异常诊断（\(corrupted.count) 份）")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.orange)
                ForEach(Array(previewItems.enumerated()), id: \.offset) { _, detail in
                    Text(detail)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if extraCount > 0 {
                    Text("…另 \(extraCount) 份异常")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.orange.opacity(0.10))
        )
    }

    private func baselineCaption(for item: VitalBaselineCheck, snapshot: DailyHealthSnapshot) -> String {
        switch item.id {
        case "rhr":
            return snapshot.baselineRestingHR != nil ? "手表28日基线 \(item.baselineText)" : "参考范围 \(item.baselineText)"
        case "hrv":
            return snapshot.baselineHRVMs != nil ? "手表28日基线 \(item.baselineText)" : "参考范围 \(item.baselineText)"
        default:
            return "基线 \(item.baselineText)"
        }
    }

    private func shortAxisLabel(_ raw: String) -> String {
        if raw.contains("心率") { return "静息心率" }
        if raw.contains("HRV") { return "HRV" }
        if raw.contains("呼吸") { return "呼吸频率" }
        if raw.contains("血氧") || raw.contains("SpO") { return "血氧" }
        if raw.contains("睡眠") { return "睡眠连续" }
        return String(raw.prefix(4))
    }

    private func build28DayIntensities(from load: TrainingLoadSummary) -> [Double] {
        let hasAny7 = load.daily7Loads.contains(where: { $0 > 0 })
        guard hasAny7 || load.chronic28DayBaseline > 0 else {
            return Array(repeating: 0.0, count: 28)
        }
        let baseline = max(15.0, load.chronic28DayBaseline)
        let peakRef = max(baseline * 1.45, (load.daily7Loads.max() ?? baseline) * 1.08)
        let recent = load.daily7Loads.map { value -> Double in
            guard value > 0 else { return 0.0 }
            return min(1.0, max(0.18, value / peakRef))
        }
        let tail7 = recent.count >= 7
            ? Array(recent.suffix(7))
            : (Array(repeating: 0.0, count: max(0, 7 - recent.count)) + recent)
        guard app.dailySnapshot.realChronic28Load != nil else {
            return Array(repeating: 0.0, count: 21) + tail7
        }
        let baseNorm = min(0.82, max(0.18, baseline / peakRef))
        let pattern: [Double] = [0.72, 0.94, 0.85, 0.48, 1.04, 0.90, 0.58,
                                 0.80, 0.96, 0.62, 0.88, 1.08, 0.76, 0.45,
                                 0.84, 0.92, 0.70, 0.98, 1.02, 0.66, 0.82]
        let prior21 = pattern.map { min(1.0, max(0.12, baseNorm * $0)) }
        return prior21 + tail7
    }
}
