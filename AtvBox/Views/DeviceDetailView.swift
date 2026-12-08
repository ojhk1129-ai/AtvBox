import Combine
import SwiftUI
import UIKit

/// 设备详情：连接状态（断线自动重连）、装 APK（选文件，带百分比）、
/// 扫一扫（扫电视上的二维码，打开传文字页面）、发送文字到电视、重启盒子。
struct DeviceDetailView: View {
    let device: TVDevice

    @EnvironmentObject private var store: DeviceStore
    @Environment(\.scenePhase) private var scenePhase

    @State private var connection: ADBConnection?
    @State private var statusText = "正在连接…"
    @State private var isConnected = false
    @State private var isConnecting = true
    @State private var errorMessage: String?

    /// 连上过一次（用来区分“从来没连上”和“连上后断了”，只有后者才自动重连）。
    @State private var wasConnected = false
    /// 用户主动点的“断开”/离开页面：不断线重连。
    @State private var userDisconnected = false
    @State private var reconnectAttempts = 0
    private let maxReconnectAttempts = 5
    /// 上次连接是卡在电视授权上（没点允许/超时）：别再循环重连，
    /// 不然每次重连都要等 60 秒握手超时，界面一直转圈。
    @State private var authFailed = false
    /// 切后台时申请的后台时间，回前台时还掉。
    @State private var backgroundHolder = BackgroundTaskHolder()

    @State private var installPercent: Double?
    @State private var installProgress = ""
    @State private var isInstalling = false
    @State private var installResult = ""
    @State private var showingInstallResult = false
    @State private var showingScanner = false
    @State private var showingRemote = false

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

                Button(action: { showingScanner = true }) {
                    Label("扫一扫", systemImage: "qrcode.viewfinder")
                }
                .disabled(!isConnected || isInstalling)

                if isInstalling {
                    VStack(alignment: .leading, spacing: 6) {
                        if let percent = installPercent {
                            ProgressView(value: percent)
                        } else {
                            ProgressView()
                        }
                        Text(installProgress.isEmpty ? "正在处理…" : installProgress)
                            .foregroundColor(.secondary)
                    }
                }

                Button(action: rebootBox) {
                    Label("重启盒子", systemImage: "arrow.clockwise")
                }
                .disabled(!isConnected)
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

            Section {
                Text("第一次连接时，电视上会弹出“允许 USB 调试吗？”的窗口，请在电视上点“允许”。之后再连就不用点了（重装 App 会换钥匙，要再点一次）。打开 App 会自动连上次的盒子。\n\n扫一扫：电视上显示二维码时（比如传文字页面），扫一下就在系统浏览器里打开那个页面，粘贴文字点发送，中文也能发到电视上。遥控器：从屏幕左边往右滑，或者点左边的小标签，就能拉出来；半透明的，点外面或往左拉就收回去。\n\n钥匙指纹：\(ADBKeyManager.shared.keyFingerprint)（两次打开一样，说明钥匙存住了）")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
        .navigationTitle(device.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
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
        .alert("提示", isPresented: $showingNotice) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(notice)
        }
        .sheet(isPresented: $showingScanner) {
            QRScannerView(
                onFound: { code in
                    showingScanner = false
                    handleScannedLink(code)
                },
                onCancel: { showingScanner = false }
            )
        }
        // 遥控器：从左边滑出来的半透明面板，点外面或往左拉就收回去。
        // 打开方式：从屏幕左边缘往右滑，或者点左边的小标签。
        .overlay(alignment: .leading) {
            if showingRemote {
                ZStack(alignment: .leading) {
                    Color.black.opacity(0.3)
                        .ignoresSafeArea()
                        .onTapGesture { withAnimation { showingRemote = false } }
                    RemoteControlView(connection: connection) {
                        withAnimation { showingRemote = false }
                    }
                    .transition(.move(edge: .leading))
                    .gesture(
                        DragGesture()
                            .onEnded { value in
                                if value.translation.width < -80 {
                                    withAnimation { showingRemote = false }
                                }
                            }
                    )
                }
            }
        }
        // 左边缘往右滑，拉出遥控器。
        .overlay(alignment: .leading) {
            if !showingRemote && isConnected {
                Color.clear
                    .frame(width: 20)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture()
                            .onEnded { value in
                                if value.translation.width > 60 {
                                    withAnimation { showingRemote = true }
                                }
                            }
                    )
            }
        }
        // 左边的小标签：点一下拉出遥控器。
        .overlay(alignment: .leading) {
            if !showingRemote && isConnected {
                Button(action: { withAnimation { showingRemote = true } }) {
                    VStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                        Text("遥控器")
                    }
                    .font(.caption)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 6)
                    .background(Color.black.opacity(0.55))
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: showingRemote)
        .onReceive(NotificationCenter.default.publisher(
            for: ADBConnection.didDisconnectNotification)) { note in
            // 只理当前这条连接的断开；旧连接（重连时换下来的）断了不管，
            // 不然旧连接的通知会把正在进行的新连接打断。
            guard let conn = note.object as? ADBConnection, conn === connection else { return }
            handleDisconnect()
        }
        .onAppear {
            connect()
        }
        .onDisappear {
            disconnect()
        }
        // 切后台不断开：申请后台时间让连接多撑一会儿。iOS 不允许普通 App
        // 在后台一直挂着网络，后台久了 socket 可能被系统收走——回到前台时
        // 先悄悄 ping 一下盒子，还活着就照常用；死了就后台静默重连，
        // 界面保持原样，不用手动点断开/重连。
        .onChange(of: scenePhase) { newPhase in
            switch newPhase {
            case .background:
                if isConnected { backgroundHolder.begin() }
            case .active:
                backgroundHolder.end()
                resumeFromBackground()
            default:
                break
            }
        }
    }

    /// 回到前台：连着就 ping 一下（3 秒内没回就当已断，静默重连）；
    /// 本来就断了就直接重连。
    private func resumeFromBackground() {
        guard !userDisconnected else { return }
        if isConnected, let conn = connection {
            Task {
                let alive: Bool
                do {
                    let out = try await withTimeout(seconds: 3) {
                        try await conn.shell("echo atvbox_ping", timeout: 3)
                    }
                    alive = out.contains("atvbox_ping")
                } catch {
                    alive = false
                }
                await MainActor.run {
                    guard !alive, connection === conn, !userDisconnected else { return }
                    reconnectAttempts = 0
                    authFailed = false
                    connect(reconnecting: true, silent: true)
                }
            }
        } else if wasConnected, !isConnecting {
            reconnectAttempts = 0
            authFailed = false
            connect(reconnecting: true, silent: true)
        }
    }

    // MARK: - 连接与自动重连

    /// silent：回前台的静默重连，界面不显示“断了”，连上前按钮先禁用。
    private func connect(reconnecting: Bool = false, silent: Bool = false) {
        isConnecting = true
        isConnected = false
        userDisconnected = false
        authFailed = false
        errorMessage = nil
        statusText = silent ? "正在恢复连接…" : (reconnecting ? "连接断了，正在重连…" : "正在连接…")
        let conn = ADBConnection(host: device.host)
        // 换下旧连接（可能是卡住的半截连接），先置空再关，它的断开通知会被忽略。
        let old = connection
        connection = conn
        old?.disconnect()
        Task {
            do {
                try await conn.connect()
                await MainActor.run {
                    // 期间用户点了断开/又发起了新连接：这条作废。
                    guard connection === conn else {
                        conn.disconnect()
                        return
                    }
                    isConnected = true
                    isConnecting = false
                    wasConnected = true
                    reconnectAttempts = 0
                    authFailed = false
                    statusText = "已连接到 \(conn.deviceName)"
                    store.markConnected(device)
                }
            } catch {
                await MainActor.run {
                    guard connection === conn else { return }
                    isConnected = false
                    isConnecting = false
                    // 卡在电视授权上：别再自动重连（每次重连都要等 60 秒握手超时，
                    // 界面一直转圈），直接告诉用户去电视上点允许。
                    if case ADBError.authTimeout = error {
                        authFailed = true
                        errorMessage = "请在电视上点“允许 USB 调试”，并勾上“一律允许”，下次就不用再点了"
                    } else if case ADBError.authFailed = error {
                        authFailed = true
                        errorMessage = "授权失败，请在电视上点“允许 USB 调试”，并勾上“一律允许”"
                    } else if reconnecting, wasConnected, !userDisconnected {
                        // 重连失败（比如 WiFi 刚恢复）：按退避规则再试几次。
                        handleDisconnect()
                    } else {
                        errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    private func disconnect() {
        userDisconnected = true
        let old = connection
        connection = nil
        old?.disconnect()
        isConnected = false
        isConnecting = false
    }

    /// 连接断开的通知：只有“连上过、不是主动断开”才自动重连，
    /// 最多 5 次，每次隔 2 秒；5 次都失败就停下来让用户点重连。
    /// 卡在电视授权上（authFailed）不重连：每次重连都要等 60 秒握手超时，
    /// 界面一直转圈，等用户去电视上点了允许再手动重连。
    private func handleDisconnect() {
        guard wasConnected, !userDisconnected, !authFailed else { return }
        // 之前这里没把 isConnected 置成 false：2 秒后的
        // “guard !isConnected” 直接 return，永远不重连，界面一直转圈，
        // 右上角还显示“断开”——得手动点断开才行。就是这个 bug。
        isConnected = false
        guard reconnectAttempts < maxReconnectAttempts else {
            isConnecting = false
            errorMessage = "连接已断开，请点重连"
            return
        }
        reconnectAttempts += 1
        isConnecting = true
        statusText = "连接断了，正在重连…"
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await MainActor.run {
                guard !userDisconnected, !isConnected else { return }
                connect(reconnecting: true)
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

    // MARK: - 安装 APK（选文件）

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
        installPercent = 0
        installProgress = "正在上传 0%"
        // 安装期间不让手机自动锁屏：锁屏后 App 被挂起，socket 卡住，
        // 电视装好了手机也收不到结果，会一直显示“正在安装…”。
        UIApplication.shared.isIdleTimerDisabled = true
        // 万一用户切走，向系统多要一点后台时间把当前这步做完。
        let bg = BackgroundTaskHolder()
        bg.begin()
        Task {
            await performInstall(fileURL: url, connection: conn)
            await MainActor.run {
                UIApplication.shared.isIdleTimerDisabled = false
                bg.end()
            }
        }
    }

    /// 真正跑安装：上传带百分比，传完 pm install，完事删临时文件。
    private func performInstall(fileURL: URL, connection conn: ADBConnection) async {
        do {
            let out = try await conn.install(apkURL: fileURL) { p in
                Task { @MainActor in
                    installPercent = p
                    installProgress = p >= 1.0 ? "正在安装…" : "正在上传 \(Int(p * 100))%"
                }
            }
            await MainActor.run {
                isInstalling = false
                installPercent = nil
                installResult = "安装成功 ✅\n\(out)"
                showingInstallResult = true
            }
        } catch {
            await MainActor.run {
                isInstalling = false
                installPercent = nil
                installResult = "安装失败 ❌\n\(error.localizedDescription)"
                showingInstallResult = true
            }
        }
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: - 扫一扫（扫电视上的二维码，打开传文字页面）

    /// 扫到的码就是电视上显示的那个上传页面的链接（比如 http://10.0.2.15:9978/），
    /// 直接用系统浏览器打开，粘贴文字点发送就行，中文也能发。
    /// 注意：不是扫 APK 下载链接——之前理解错了，已改掉。
    private func handleScannedLink(_ code: String) {
        let link = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: link),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            showNotice("这个二维码里不是链接")
            return
        }
        UIApplication.shared.open(url, options: [:]) { ok in
            if !ok {
                showNotice("打不开这个链接")
            }
        }
    }

    // MARK: - 重启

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

/// 包一层后台任务 id：闭包里直接改捕获的 var 在并发代码里会编译报错。
/// 只在主线程用。
final class BackgroundTaskHolder: @unchecked Sendable {
    private var id: UIBackgroundTaskIdentifier = .invalid

    func begin() {
        guard id == .invalid else { return }
        id = UIApplication.shared.beginBackgroundTask(withName: "atvbox") { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
