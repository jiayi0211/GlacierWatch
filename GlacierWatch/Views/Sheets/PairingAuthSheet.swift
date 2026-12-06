import SwiftUI

struct PairingAuthSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var app: AppState

    @State private var authKeyInput: String = KeychainStore.loadAuthKey() ?? ""
    @State private var xiaomiOnlyScan: Bool = true

    var body: some View {
        NavigationView {
            List {
                Section(
                    header: Text("第一步：零断连取回或扫描 Redmi Watch 2"),
                    footer: Text("手表已连在系统蓝牙时不会发广播：直接点「取回系统已连手表」即可从 iOS 共享 GATT 池零断连接入，绝不解绑，2 张 NFC 交通卡 100% 安全。")
                ) {
                    Button {
                        let count = app.ble.retrieveSystemConnectedWatches()
                        if count > 0 {
                            app.showToast("已取回 \(count) 台系统已连设备，点击下方即可连接", icon: "checkmark.circle.fill")
                        } else {
                            app.showToast("未发现系统已连手表，可点击下方扫描", icon: "info.circle")
                        }
                    } label: {
                        HStack {
                            Image(systemName: "link.circle.fill")
                            Text("一键取回 iPhone 系统已连手表（保交通卡）")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundColor(GlacierTheme.mint)
                    }

                    Toggle("仅显示小米 / K65 (0xFE95/0xFDAB) 设备", isOn: $xiaomiOnlyScan)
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
                            Text(app.ble.connectionPhase == .scanning ? "停止扫描" : "全量前台扫描附近 Redmi Watch 2")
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
                        Text(app.ble.connectionPhase == .scanning ? "正在全量扫描（兼容 K65 空 ServiceUUIDs 广播）…" : "点上方「一键取回」或「扫描」发现手表")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(app.ble.discoveredDevices) { dev in
                            Button {
                                app.ble.connect(deviceID: dev.id)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 5) {
                                            Text(dev.name)
                                                .font(.system(size: 14, weight: .semibold))
                                                .foregroundColor(.primary)
                                            if dev.isSystemConnected {
                                                badge("已连系统", color: GlacierTheme.mint)
                                            }
                                            if dev.isK65Matched {
                                                badge("K65", color: GlacierTheme.appleIndigo)
                                            }
                                            if dev.advertisesFDAB {
                                                badge("FDAB", color: GlacierTheme.deepBlue)
                                            } else if dev.advertisesXiaomiService {
                                                badge("FE95", color: GlacierTheme.deepBlue)
                                            }
                                        }
                                        Text(dev.macAddress ?? (String(dev.id.uuidString.prefix(18)) + "…"))
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Text(dev.isSystemConnected ? "已配对" : "\(dev.rssi) dBm")
                                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                        .foregroundColor(dev.isSystemConnected ? GlacierTheme.mint : .secondary)
                                }
                            }
                        }
                    }
                }

                if app.ble.hardwareInfo.hasAnyInfo {
                    Section(header: Text("已读取的真机硬件信息（0x180A / SDP 只读）")) {
                        if let mfg = app.ble.hardwareInfo.manufacturer {
                            infoRow("制造商", mfg)
                        }
                        if let bleVer = app.ble.hardwareInfo.bleStackRevision {
                            infoRow("BLE 协议栈", bleVer)
                        }
                        if let hw = app.ble.hardwareInfo.hardwareRevision {
                            infoRow("硬件版本", hw)
                        }
                        if let sn = app.ble.hardwareInfo.serialNumber, !sn.isEmpty {
                            let masked = sn.count >= 8 ? "\(sn.prefix(4))••••\(sn.suffix(4))" : sn
                            infoRow("序列号 (安全截断)", masked)
                        }
                        if let mac = app.ble.hardwareInfo.macAddress {
                            infoRow("MAC 地址", mac)
                        }
                        if let sdp = app.ble.hardwareInfo.wearSDPHex {
                            infoRow("FDAB/0001 SDP", sdp)
                        }
                        if let miVer = app.ble.hardwareInfo.miServiceVersionHex {
                            infoRow("FE95/0050 版本", miVer)
                        }
                    }
                }

                Section(
                    header: Text("第二步：32 位本地配对密钥（Auth Key）"),
                    footer: Text("填入从小米云端提取的 32 位十六进制 token（仅存本机 iOS Keychain，永不上传任何服务器）。连表默认保持 100% 只读枚举，点击下方按钮或进入「协议实验室」可手动触发指定通道的 miwear-auth 握手。")
                ) {
                    TextField("32 位十六进制 Auth Key（不含空格）", text: $authKeyInput)
                        .font(.system(size: 13, design: .monospaced))
                        .autocapitalization(.none)
                        .disableAutocorrection(true)

                    Button {
                        if KeychainStore.saveAuthKey(authKeyInput) {
                            app.appendLog(.info, "Auth Key 已安全写入本机 Keychain（未自动发包）")
                            app.showToast("32 位密钥已存入本机 Keychain", icon: "key.fill")
                        } else {
                            app.showToast("请输入有效的 32 位十六进制密钥", icon: "exclamationmark.triangle.fill")
                        }
                    } label: {
                        Text("仅存入 Keychain（安全只读，不发包）")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(GlacierTheme.deepBlue)
                    }

                    Button {
                        if app.saveAuthKeyAndHandshake(authKeyInput) {
                            dismiss()
                        }
                    } label: {
                        Text("存入并向当前通道（\(app.ble.selectedWriteChannel.shortLabel)）发起握手")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(GlacierTheme.appleIndigo)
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
            .onAppear {
                if app.ble.discoveredDevices.isEmpty {
                    _ = app.ble.retrieveSystemConnectedWatches()
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .bold))
            .foregroundColor(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(color.opacity(0.14)))
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(.system(size: 12.5)).foregroundColor(.secondary)
            Spacer()
            Text(value).font(.system(size: 12, weight: .semibold, design: .monospaced))
        }
    }
}
