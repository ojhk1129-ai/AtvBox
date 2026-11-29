import SwiftUI
import UIKit

/// 设备详情：连接状态、装 APK、应用列表、打开/卸载、重启、截图。
struct DeviceDetailView: View {
    let device: TVDevice

    @EnvironmentObject private var store: DeviceStore

    @State private var connection: ADBConnection?
    @State private var statusText = "正在连接…"
    @State private var isConnected = false
    @State private var isConnecting = true
    @State private var errorMessage: String?

    @State private var apps: [InstalledApp] = []
    @State private var isLoadingApps = false

    @State private var installProgress = ""
    @State private var isInstalling = false
    @State private var installResult = ""
    @State private var showingInstallResult = false

    @State private var appToUninstall: InstalledApp?
    @State private var showingUninstallConfirm = false
    @State private var isSavingScreenshot = false
    @State private var textToSend = ""
    @State private var isSendingText = false
    @State private var notice = ""
    @State private var showingNotice = false

    var body: some View {
        List {
            // 状态
            Section {
                HStack {
                    Text("状态")
                    Spacer()
                    if isConnecting {
                        ProgressView()
                    } else {
                        Text(isConnected ? "已连接" : "未连接")
                            .fontWeight(.semibold)
                            .foregroundColor(isConnected ? .green : .red)
                    }
                }
                HStack {
                    Text("设备")
                    Spacer()
                    Text(device.name)
                        .foregroundColor(.secondary)
                }
                HStack {
                    Text("IP 地址")
                    Spacer()
                    Text(device.host)
                        .foregroundColor(.secondary)
                }
                if let error = errorMessage {
                    Text(error)
                        .foregroundColor(.red)
                        .font(.subheadline)
                } else {
                    Text(statusText)
                        .foregroundColor(.secondary)
                        .font(.subheadline)
                }
            }

            // 操作
            Section("操作") {
                Button(action: pickAPKFile) {
                    Label("安装 APK", systemImage: "square.and.arrow.down")
                }
                .disabled(!isConnected || isInstalling)

                if isInstalling {
                    HStack {
                        ProgressView()
                        Text(installProgress.isEmpty ? "正在处理…" : installProgress)
                            .foregroundColor(.secondary)
                    }
                }

                Button(action: takeScreenshot) {
                    Label("电视截图", systemImage: "camera")
                }
                .disabled(!isConnected || isSavingScreenshot)

                Button(action: rebootBox) {
                    Label("重启盒子", systemImage: "arrow.clockwise")
                }
                .disabled(!isConnected)

                Button(action: refreshAppsAction) {
                    Label("刷新应用列表", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(!isConnected || isLoadingApps)
            }

            // 发送文字到电视
            Section("发送文字到电视") {
                HStack {
                    TextField("输入要发到电视上的文字", text: $textToSend)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button("发送") { sendTextToTV() }
                        .disabled(!isConnected || textToSend.isEmpty || isSendingText)
                }
                Text("先在电视上点开要输入的地方（比如搜索框），再点发送。英文、数字一般都能发；中文要看电视输入法支不支持。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }

            // 已装应用
            Section("已装应用（第三方）") {
                if isLoadingApps {
                    HStack {
                        ProgressView()
                        Text("正在读取…")
                            .foregroundColor(.secondary)
                    }
                } else if apps.isEmpty {
                    Text("没有找到第三方应用。")
                        .foregroundColor(.secondary)
                } else {
                    ForEach(apps) { app in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.displayName)
                                    .font(.subheadline)
                                    .lineLimit(2)
                            }
                            Spacer()
                            Button("打开") { launchApp(app) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            Button("卸载") {
                                appToUninstall = app
                                showingUninstallConfirm = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(.red)
                        }
                    }
                }
            }

            Section {
                Text("第一次连接时，电视上会弹出“允许 USB 调试吗？”的窗口，请在电视上点“允许”。之后再连就不用点了。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
        .navigationTitle(device.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if isConnected {
                    Button("断开") { disconnect() }
                } else if !isConnecting {
                    Button("重连") { connect() }
                }
            }
        }
        .alert("安装结果", isPresented: $showingInstallResult) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(installResult)
        }
        .alert("卸载应用？", isPresented: $showingUninstallConfirm) {
            Button("取消", role: .cancel) {}
            Button("卸载", role: .destructive) {
                if let app = appToUninstall {
                    uninstallApp(app)
                }
            }
        } message: {
            Text("确定要从盒子上卸载 \(appToUninstall?.displayName ?? "") 吗？")
        }
        .alert("提示", isPresented: $showingNotice) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(notice)
        }
        .onAppear {
            connect()
        }
        .onDisappear {
            disconnect()
        }
    }

    // MARK: - 连接

    private func connect() {
        isConnecting = true
        isConnected = false
        errorMessage = nil
        statusText = "正在连接…"
        let conn = ADBConnection(host: device.host)
        connection = conn
        Task {
            do {
                try await conn.connect()
                await MainActor.run {
                    isConnected = true
                    isConnecting = false
                    statusText = "已连接到 \(conn.deviceName)"
                    store.markConnected(device)
                }
                await refreshApps()
            } catch {
                await MainActor.run {
                    isConnected = false
                    isConnecting = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func disconnect() {
        connection?.disconnect()
        connection = nil
        isConnected = false
        isConnecting = false
    }

    // MARK: - 应用列表

    private func refreshApps() async {
        guard let conn = connection, isConnected else { return }
        await MainActor.run { isLoadingApps = true }
        do {
            let packages = try await conn.listApps()
            await MainActor.run {
                apps = packages.map { InstalledApp(packageName: $0, label: nil) }
                isLoadingApps = false
            }
        } catch {
            await MainActor.run {
                isLoadingApps = false
                errorMessage = error.localizedDescription
            }
        }
    }

    private func refreshAppsAction() {
        Task { await refreshApps() }
    }

    private func launchApp(_ app: InstalledApp) {
        guard let conn = connection else { return }
        Task {
            do {
                try await conn.launch(package: app.packageName)
                await MainActor.run { showNotice("已在电视上打开 \(app.displayName)") }
            } catch {
                await MainActor.run { showNotice("打开失败：\(error.localizedDescription)") }
            }
        }
    }

    private func uninstallApp(_ app: InstalledApp) {
        guard let conn = connection else { return }
        Task {
            do {
                let out = try await conn.uninstall(package: app.packageName)
                await MainActor.run {
                    if out.contains("Success") {
                        apps.removeAll { $0.packageName == app.packageName }
                        showNotice("已卸载 \(app.displayName)")
                    } else {
                        showNotice("卸载失败：\(out)")
                    }
                }
            } catch {
                await MainActor.run { showNotice("卸载失败：\(error.localizedDescription)") }
            }
        }
    }

    // MARK: - 发送文字

    private func sendTextToTV() {
        guard let conn = connection else { return }
        let text = textToSend
        guard !text.isEmpty else { return }
        isSendingText = true
        Task {
            do {
                _ = try await conn.sendText(text)
                await MainActor.run {
                    isSendingText = false
                    textToSend = ""
                    showNotice("已发送到电视")
                }
            } catch {
                await MainActor.run {
                    isSendingText = false
                    showNotice("发送失败：\(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - 安装 APK

    private func pickAPKFile() {
        DocumentPickerBridge.pickAPK { result in
            switch result {
            case .success(let url):
                installAPK(from: url)
            case .failure(let error):
                // 用户取消不提示，其他错误提示一下。
                if let pickerError = error as? DocumentPickerError,
                   pickerError == .cancelled {
                    return
                }
                showNotice("选择文件失败：\(error.localizedDescription)")
            }
        }
    }

    private func installAPK(from url: URL) {
        guard let conn = connection else { return }
        isInstalling = true
        installProgress = "正在上传到盒子…"
        // DocumentPickerBridge 用 asCopy: true，url 已是沙盒 tmp 里的副本，
        // 直接读，不用安全作用域。
        Task {
            do {
                let out = try await conn.install(apkURL: url)
                await MainActor.run {
                    isInstalling = false
                    installResult = "安装成功 ✅\n\(out)"
                    showingInstallResult = true
                }
                try? FileManager.default.removeItem(at: url)
                await refreshApps()
            } catch {
                await MainActor.run {
                    isInstalling = false
                    installResult = "安装失败 ❌\n\(error.localizedDescription)"
                    showingInstallResult = true
                }
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: - 截图与重启

    private func takeScreenshot() {
        guard let conn = connection else { return }
        isSavingScreenshot = true
        Task {
            do {
                let png = try await conn.screenshot()
                await MainActor.run {
                    if let image = UIImage(data: png) {
                        UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
                        showNotice("截图已保存到相册")
                    } else {
                        showNotice("截图失败：图片数据不对")
                    }
                    isSavingScreenshot = false
                }
            } catch {
                await MainActor.run {
                    isSavingScreenshot = false
                    showNotice("截图失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func rebootBox() {
        guard let conn = connection else { return }
        Task {
            do {
                try await conn.reboot()
                await MainActor.run { showNotice("盒子正在重启") }
            } catch {
                await MainActor.run { showNotice("重启失败：\(error.localizedDescription)") }
            }
        }
    }

    private func showNotice(_ text: String) {
        notice = text
        showingNotice = true
    }
}
