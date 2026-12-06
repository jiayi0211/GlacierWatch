import SwiftUI

#if ENABLE_PROTOCOL_LAB
struct ProtocolLabSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var app: AppState

    @State private var rawHexInput: String = "080210021a020801"

    var body: some View {
        NavigationView {
            List {
                Section(
                    header: Text("T-01 睡眠分期枚举动态映射表"),
                    footer: Text("说明：K65 固件仅打印 sleep_stage:%d，表内原始数值尚未经真机样本实证。拿到 T-01 样本对齐云端后，可在此直接修正整数映射并勾选“已真机校验”，无需重新编译。")
                ) {
                    Stepper("深度睡眠 (asleepDeep) = raw \(app.stageMapping.deepRawValue)", value: $app.stageMapping.deepRawValue, in: 0...15)
                    Stepper("核心睡眠 (asleepCore) = raw \(app.stageMapping.coreRawValue)", value: $app.stageMapping.coreRawValue, in: 0...15)
                    Stepper("快速眼动 (asleepREM) = raw \(app.stageMapping.remRawValue)", value: $app.stageMapping.remRawValue, in: 0...15)
                    Stepper("清醒 (awake) = raw \(app.stageMapping.awakeRawValue)", value: $app.stageMapping.awakeRawValue, in: 0...15)
                    Toggle("已完成真机样本逐段校验", isOn: $app.stageMapping.isHardwareVerified)
                        .tint(GlacierTheme.okGreen)
                }

                Section(
                    header: Text("K65 双通道实测与原始 HEX 帧注入"),
                    footer: Text("已按实机 GATT 强制走 .withoutResponse 写入；支持在 0xFDAB (0003/0002) 与 0xFE95 (0051/0052) 之间实时切换目标通道，并完整记录每条回包所属通道与 HEX。")
                ) {
                    Picker("目标写入通道", selection: Binding(
                        get: { app.ble.selectedWriteChannel },
                        set: { app.ble.selectedWriteChannel = $0 }
                    )) {
                        ForEach(K65WriteChannel.allCases) { ch in
                            let live = app.ble.availableWriteChannels.contains(ch)
                            Text(live ? "● \(ch.displayName)" : ch.displayName)
                                .tag(ch)
                        }
                    }
                    .font(.system(size: 12.5))

                    Button {
                        app.ble.readSafeDeviceInfo()
                    } label: {
                        Label("安全只读：重读 180A / FDAB-0001 / FE95-0050", systemImage: "doc.text.magnifyingglass")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(GlacierTheme.mint)
                    }

                    Button {
                        app.ble.initiateAuthHandshakeIfAvailable(channel: app.ble.selectedWriteChannel)
                    } label: {
                        Label("向 \(app.ble.selectedWriteChannel.shortLabel) 发起 miwear-auth 握手", systemImage: "key.radiowaves.forward.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(GlacierTheme.appleIndigo)
                    }

                    TextField("输入十六进制载荷（例如 080210021a020801）", text: $rawHexInput)
                        .font(.system(size: 12.5, design: .monospaced))
                        .autocapitalization(.none)
                        .disableAutocorrection(true)

                    Button {
                        app.sendLabRawHex(rawHexInput, channel: app.ble.selectedWriteChannel)
                    } label: {
                        Label("写入 \(app.ble.selectedWriteChannel.shortLabel) (WNR)", systemImage: "paperplane.fill")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(GlacierTheme.deepBlue)
                    }
                }

                if !app.ble.discoveredGATTDetails.isEmpty {
                    Section(header: Text("已枚举的真机 GATT 表（共 \(app.ble.discoveredGATTDetails.count) 项）")) {
                        ForEach(app.ble.discoveredGATTDetails, id: \.self) { row in
                            Text(row)
                                .font(.system(size: 11.5, design: .monospaced))
                        }
                    }
                }

                Section(header: HStack {
                    Text("实时协议与 HealthKit 日志（共 \(app.logs.count) 条）")
                    Spacer()
                    Button("复制全部") {
                        app.copyAllLogsToClipboard()
                    }
                    .font(.system(size: 11.5, weight: .bold))
                }) {
                    if app.logs.isEmpty {
                        Text("暂无日志").foregroundColor(.secondary)
                    } else {
                        ForEach(app.logs.prefix(60)) { entry in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(entry.timeString)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundColor(.secondary)
                                    Text(entry.direction.rawValue)
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundColor(colorForDirection(entry.direction))
                                }
                                Text(entry.message)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundColor(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle("协议与抓包实验室")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("清空日志") { app.logs.removeAll() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func colorForDirection(_ dir: BLELogEntry.Direction) -> Color {
        switch dir {
        case .tx: return GlacierTheme.accentBlue
        case .rx: return GlacierTheme.okGreen
        case .info: return .secondary
        case .warn: return .orange
        }
    }
}
#endif
