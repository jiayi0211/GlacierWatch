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
                                .fill(app.healthDataSource == .demoPreview ? Color.secondary : GlacierTheme.opticalBlue)
                                .frame(width: 5.5, height: 5.5)
                            Text(app.healthDataSource.descriptionText)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                            Spacer()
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
                        app.triggerAppleHealthRead()
                    } label: {
                        Label(app.isReadingHealthKit ? "读取…" : "读健康", systemImage: "heart.text.square")
                            .foregroundColor(app.healthDataSource == .appleHealthHistory ? GlacierTheme.opticalBlue : .primary)
                    }
                    .disabled(app.isReadingHealthKit)

                    Button {
                        app.syncFullHealthToHealthKit()
                    } label: {
                        Label(app.isSyncingHealthKit ? "同步…" : "写健康", systemImage: "arrow.triangle.2.circlepath")
                            .foregroundColor(.primary)
                    }
                    .disabled(app.isSyncingHealthKit)
                }
            }
        }
    }

    // MARK: - 1. 睡眠评分与夜间架构

    private var sleepSection: some View {
        let night = app.activeSleepNight
        let sb = night.scoreBreakdown

        return VStack(spacing: 13) {
            // 1.1 Sleep Score 60-Tick Optical Dial Instrument (Zero duplicate score numbers)
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 16) {
                    DampedTickDialView(
                        progress: Double(sb.totalScore) / 100.0,
                        valueText: "\(sb.totalScore)",
                        labelText: "SLEEP SCORE",
                        accent: GlacierTheme.opticalBlue,
                        size: 118
                    )

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(sb.gradeText)
                                .font(.title3.weight(.semibold))
                                .foregroundColor(.primary)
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
                            factorLine(dot: GlacierTheme.coral, label: "夜间中断", score: sb.interruptionScore, max: sb.interruptionMax)
                        }
                    }
                }

                Divider().opacity(0.45)

                Text(sb.commentary)
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            .skyGlassCard(cornerRadius: 22, padding: 16)

            // 1.2 Sleep Stages Optical Ribbon Timeline
            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .firstTextBaseline) {
                    Text("睡眠分期轨迹")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                    Spacer()
                    Text(night.formattedDuration)
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                    #if ENABLE_PROTOCOL_LAB
                    if !app.stageMapping.isHardwareVerified {
                        Button("校准") { app.showLabSheet = true }
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(GlacierTheme.opticalBlue)
                    }
                    #endif
                }

                AppleSleepRibbonChartView(night: night, selectedSegment: $selectedSegment)
            }
            .glacierCard(cornerRadius: 22, padding: 16)

            // 1.3 Nocturnal Heart Rate & Respiratory Rate Precision Range Capsules
            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .firstTextBaseline) {
                    Text("夜间心率区间")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(night.sleepMinHR)–\(night.sleepMaxHR) bpm")
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(.primary)
                }
                RangeCapsulesChartView(
                    buckets: night.sleepHeartRateBuckets,
                    minDomain: 52,
                    maxDomain: 88,
                    colorProvider: { _ in GlacierTheme.opticalBlue },
                    axisStart: "00:30",
                    axisEnd: "07:26"
                )
            }
            .glacierCard(cornerRadius: 20, padding: 15)

            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .firstTextBaseline) {
                    Text("夜间呼吸频率")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(night.respMin)–\(night.respMax) 次/分")
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(.primary)
                }
                RangeCapsulesChartView(
                    buckets: night.respiratoryBuckets,
                    minDomain: 10,
                    maxDomain: 21,
                    colorProvider: { _ in GlacierTheme.opticalCyan },
                    axisStart: "00:30",
                    axisEnd: "07:26"
                )
            }
            .glacierCard(cornerRadius: 20, padding: 15)

            // 1.4 Bedtime Consistency & 7-Day Average
            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .firstTextBaseline) {
                    Text("就寝规律与 7 日均值")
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
                        Text("昨晚就寝")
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
                    Text("\(bb.currentLevel)")
                        .font(.system(size: 40, weight: .light))
                        .monospacedDigit()
                    Text("/ 100")
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                    Spacer()
                    HStack(spacing: 14) {
                        deltaStat(label: "充电", value: "+\(bb.chargedPoints)", tint: GlacierTheme.mint)
                        deltaStat(label: "消耗", value: "-\(bb.drainedPoints)", tint: .primary)
                        deltaStat(label: "晨峰", value: "\(bb.morningPeak)", tint: .primary)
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
                        progress: Double(rec.recoveryPercent) / 100.0,
                        valueText: "\(rec.recoveryPercent)%",
                        labelText: "RECOVERY",
                        accent: GlacierTheme.opticalBlue,
                        size: 112
                    )

                    VStack(alignment: .leading, spacing: 6) {
                        Text(rec.zone.shortLabel)
                            .font(.headline.weight(.semibold))
                        Text(rec.coachAdvice)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("建议负荷 \(String(format: "%.1f", rec.targetStrainLow))–\(String(format: "%.1f", rec.targetStrainHigh))")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(GlacierTheme.opticalBlue)
                    }
                }

                VernierRulerScaleView(
                    normalizedPosition: strainNorm,
                    readoutText: String(format: "STRAIN %.1f / 21.0", rec.currentStrain),
                    leftTickLabel: "0.0 休整",
                    centerTickLabel: String(format: "%.1f–%.1f 目标", rec.targetStrainLow, rec.targetStrainHigh),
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
                    Text(s.hrvBaselineDeltaPercent >= 0 ? "+\(s.hrvBaselineDeltaPercent)% 较基线" : "\(s.hrvBaselineDeltaPercent)% 较基线")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(GlacierTheme.mint)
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
                    dotOffsets: [0.3, 0.1, 0.4, -0.1, -0.3, -0.45],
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
                    Text("均值 \(s.averageStress) · \(s.gradeText)")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundColor(.secondary)
                }

                RangeCapsulesChartView(
                    buckets: s.allDayBuckets,
                    minDomain: 12,
                    maxDomain: 68,
                    colorProvider: { v in v >= 55 ? GlacierTheme.coral : (v >= 38 ? GlacierTheme.opticalBlue : GlacierTheme.opticalCyan) },
                    axisStart: "00:00",
                    axisEnd: "23:59"
                )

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

        // Map 5 real anomaly checks into optical radar coordinates (healthy ~0.78–0.92, outlier dips to ~0.36)
        let radarLabels = radar.checks.prefix(5).map { shortAxisLabel($0.name) }
        let radarValues = radar.checks.prefix(5).enumerated().map { idx, item -> Double in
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
                    Text("7日 \(Int(load.acute7DayLoad)) · 基线 \(Int(load.chronic28DayBaseline))")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(.secondary)
                }

                ActivityDotMatrixView(intensities: matrix, columns: 14, accent: GlacierTheme.opticalBlue)

                VernierRulerScaleView(
                    normalizedPosition: normACWR,
                    readoutText: String(format: "ACWR %.2f · %@", load.acwrRatio, load.statusLabel),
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
                            .fill(radar.flaggedCount == 0 ? GlacierTheme.mint : GlacierTheme.heartRed)
                            .frame(width: 5.5, height: 5.5)
                        Text(radar.flaggedCount == 0 ? "5/5 正常" : "\(radar.flaggedCount) 项偏离")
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
                                .fill(item.isOutlier ? GlacierTheme.heartRed : GlacierTheme.mint)
                                .frame(width: 6, height: 6)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.name)
                                    .font(.footnote.weight(.medium))
                                Text("基线 \(item.baselineText)")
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
                    Text("VO₂ \(String(format: "%.1f", snap.vo2Max))")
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
                vitalSpecRow(title: "睡眠呼吸频率", sub: "区间 \(app.activeSleepNight.respMin)–\(app.activeSleepNight.respMax) 次/分", value: String(format: "%.1f 次/分", app.activeSleepNight.averageRespRate))
                Divider().opacity(0.40)
                vitalSpecRow(
                    title: "最近运动 · \(snap.latestWorkout.title)",
                    sub: "\(snap.todaySteps) 步 · \(snap.activeCalories) kcal · 站立 \(snap.standHours)/\(snap.standGoal) 小时",
                    value: "\(snap.latestWorkout.distanceKmText) km"
                )
            }
            .glacierCard(cornerRadius: 22, padding: 16)
        }
    }

    // MARK: - Quiet Reusable Helpers

    private func factorLine(dot: Color, label: String, score: Int, max: Int) -> some View {
        HStack(spacing: 7) {
            Circle().fill(dot).frame(width: 5.5, height: 5.5)
            Text(label)
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
            Text("\(score)")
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

    private func shortAxisLabel(_ raw: String) -> String {
        if raw.contains("心率") { return "静息心率" }
        if raw.contains("HRV") { return "HRV" }
        if raw.contains("呼吸") { return "呼吸频率" }
        if raw.contains("血氧") || raw.contains("SpO") { return "血氧" }
        if raw.contains("睡眠") { return "睡眠连续" }
        return String(raw.prefix(4))
    }

    private func build28DayIntensities(from load: TrainingLoadSummary) -> [Double] {
        let baseline = max(120.0, load.chronic28DayBaseline)
        let peakRef = max(baseline * 1.45, (load.daily7Loads.max() ?? baseline) * 1.08)
        let recent = load.daily7Loads.map { min(1.0, max(0.08, $0 / peakRef)) }
        let baseNorm = min(0.85, max(0.18, baseline / peakRef))
        let pattern: [Double] = [0.72, 0.94, 0.85, 0.48, 1.04, 0.90, 0.58,
                                 0.80, 0.96, 0.62, 0.88, 1.08, 0.76, 0.45,
                                 0.84, 0.92, 0.70, 0.98, 1.02, 0.66, 0.82]
        let prior21 = pattern.map { min(1.0, max(0.08, baseNorm * $0)) }
        let tail7 = recent.count >= 7 ? Array(recent.suffix(7)) : (Array(repeating: baseNorm, count: max(0, 7 - recent.count)) + recent)
        return prior21 + tail7
    }
}
