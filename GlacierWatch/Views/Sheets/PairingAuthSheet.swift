import SwiftUI

struct PairingAuthSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var app: AppState

    @State private var authKeyInput: String = KeychainStore.loadAuthKey() ?? ""
    @State private var xiaomiOnlyScan: Bool = false

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("第一步：iPhone 蓝牙直连（激活 ANCS 通知 / AMS 音乐）")) {
                    Toggle("仅显示广播 0xFE95 的小米设备", isOn: $xiaomiOnlyScan)
                        .tint(GlacierTheme.accentBlue)

                    Button {
                        if app.ble.connectionPhase == .scanning {
                            app.ble.stopScan()
                        } else {
                            app.ble.startScan(xiaomiServiceOnly: xiaomiOnlyScan)
                        }
                    } label: {
                        HStack {
                            Image(systemName: app.ble.connectionPhase == .scanning ? "stop.circle.fill" : "antenna.radiowaves.left.and.right")
                            Text(app.ble.connectionPhase == .scanning ? "停止扫描" : "扫描附近 Redmi Watch 2")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundColor(GlacierTheme.deepBlue)
                    }

                    if app.ble.connectionPhase.isLiveConnected {
                        Button(role: .destructive) {
                            app.ble.disconnect()
                        } label: {
                            Label("断开当前手表连接", systemImage: "xmark.circle")
                        }
                    }

                    if app.ble.discoveredDevices.isEmpty {
                        Text(app.ble.connectionPhase == .scanning ? "正在搜索附近蓝牙设备，请确保手表靠近 iPhone 且未被其他手机占用…" : "点击上方按钮开始扫描周围蓝牙手表")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(app.ble.discoveredDevices) { dev in
                            Button {
                                app.ble.connect(deviceID: dev.id)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(dev.name)
                                                .font(.system(size: 14, weight: .semibold))
                                                .foregroundColor(.primary)
                                            if dev.advertisesXiaomiService {
                                                Text("FE95")
                                                    .font(.system(size: 10, weight: .bold))
                                                    .foregroundColor(GlacierTheme.deepBlue)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Capsule().fill(GlacierTheme.accentBlue.opacity(0.15)))
                                            }
                                        }
                                        Text(dev.id.uuidString.prefix(18) + "…")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Text("\(dev.rssi) dBm")
                                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                }

                Section(
                    header: Text("第二步：32 位本地配对密钥（Auth Key，可选兜底）"),
                    footer: Text("密钥仅保存在本机 iOS Keychain 中，永不上传任何服务器。若直连后手表校验小米绑定态，可用小米 11 从配对日志一次性提取 32 位十六进制 Auth Key 后粘贴于此。")
                ) {
                    TextField("32 位十六进制 Auth Key（不含空格）", text: $authKeyInput)
                        .font(.system(size: 13, design: .monospaced))
                        .autocapitalization(.none)
                        .disableAutocorrection(true)

                    Button {
                        if app.saveAuthKeyAndHandshake(authKeyInput) {
                            dismiss()
                        }
                    } label: {
                        Text("存入 Keychain 并尝试 miwear-auth 握手")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(GlacierTheme.deepBlue)
                    }

                    if KeychainStore.loadAuthKey() != nil {
                        Button(role: .destructive) {
                            KeychainStore.deleteAuthKey()
                            authKeyInput = ""
                            app.showToast("已清除本地保存的 Auth Key", icon: "trash")
                        } label: {
                            Text("清除已保存密钥")
                        }
                    }
                }
            }
            .navigationTitle("配对与本地密钥")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        app.ble.stopScan()
                        dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
