import Foundation
import Network

/// ADB 连接层错误，描述都是中文，直接显示给用户。
enum ADBError: Error, LocalizedError {
    case notConnected
    case connectionFailed(String)
    case authFailed
    case authTimeout
    case streamFailed(String)
    case timeout
    case installFailed(String)

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "未连接到设备"
        case .connectionFailed(let message):
            return "连接失败：\(message)"
        case .authFailed:
            return "授权失败，请在电视上允许 USB 调试授权"
        case .authTimeout:
            return "等待授权超时：请在电视上允许 USB 调试授权，然后重试"
        case .streamFailed(let message):
            return "操作失败：\(message)"
        case .timeout:
            return "操作超时"
        case .installFailed(let message):
            return "安装失败：\(message)"
        }
    }
}

/// 带超时的异步执行：超时后抛 ADBError.timeout。
func withTimeout<T>(seconds: TimeInterval, onTimeout: (@Sendable () -> Void)? = nil,
                   operation: @Sendable @escaping () async throws -> T) async throws -> T {
    // 不能用 TaskGroup 实现：TaskGroup 退出前要等所有子任务结束，
    // 而 operation 里卡在 withCheckedThrowingContinuation（等 TCP 就绪、
    // 等读数据）时根本不响应取消，超时就永远不返回——切后台回来
    // 一直转圈“正在重连…”就是这个。这里谁先到用谁，超时直接返回，
    // 再用 onTimeout 把卡住的连接关掉，让残留的子任务自己收尾。
    let race = TimeoutRace<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            race.setContinuation(cont)
            let work = Task {
                do {
                    let value = try await operation()
                    race.finish(.success(value))
                } catch {
                    race.finish(.failure(error))
                }
            }
            race.setWork(work)
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if race.finish(.failure(ADBError.timeout)) {
                    work.cancel()
                    onTimeout?()
                }
            }
        }
    } onCancel: {
        if race.finish(.failure(CancellationError())) {
            race.cancelWork()
            onTimeout?()
        }
    }
}

/// withTimeout 的“谁先到”裁判：只让第一个结果 resume。
final class TimeoutRace<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var pending: Result<T, Error>?
    private var done = false
    private var work: Task<Void, Never>?

    func setContinuation(_ cont: CheckedContinuation<T, Error>) {
        lock.lock()
        if let result = pending {
            pending = nil
            lock.unlock()
            cont.resume(with: result)
            return
        }
        continuation = cont
        lock.unlock()
    }

    func setWork(_ task: Task<Void, Never>) {
        lock.lock(); work = task; lock.unlock()
    }

    func cancelWork() {
        lock.lock(); let w = work; lock.unlock()
        w?.cancel()
    }

    /// 返回 true 表示这次是第一个结果。
    @discardableResult
    func finish(_ result: Result<T, Error>) -> Bool {
        lock.lock()
        guard !done else { lock.unlock(); return false }
        done = true
        if let cont = continuation {
            continuation = nil
            lock.unlock()
            cont.resume(with: result)
        } else {
            // 取消比 continuation 先到：先存着，setContinuation 时再交出去。
            pending = result
            lock.unlock()
        }
        return true
    }
}

/// 线程安全的输出收集盒：shell 的读任务和超时任务都要碰它，
/// 读任务往里加，超时后主流程从里面取已经收到的输出。
final class CollectedData: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()
    func append(_ chunk: Data) {
        lock.lock(); data.append(chunk); lock.unlock()
    }
    var string: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

/// 一条 ADB 流（对应一个 OPEN 出去的通道，如 shell: 或 sync:）。
/// 数据按 maxData 切块发 WRTE，每块等对方 OKAY 回执再发下一块。
final class ADBStream: @unchecked Sendable {
    let localId: UInt32
    var remoteId: UInt32 = 0
    private weak var connection: ADBConnection?
    private let lock = NSLock()
    private var chunks: [Data] = []
    private var chunkWaiters: [CheckedContinuation<Data?, Error>] = []
    private var ackWaiters: [CheckedContinuation<Void, Error>] = []
    private var isClosed = false

    init(localId: UInt32, connection: ADBConnection) {
        self.localId = localId
        self.connection = connection
    }

    /// 发数据：按对方协商的包大小切块发，每块等到 OKAY 回执再发下一块。
    /// ADB 协议（没协商 delayed-ack 时）规定：一个 WRTE 没收到 OKAY 前
    /// 不能再发下一个。以前一次连发 5 块/8 块，老盒子的 adbd 会乱，
    /// 上传偶尔卡死不动；一块一等（v7 的做法）是协议要求，最稳。
    /// 注意 OKAY 可能比等它的任务先到，所以收到的回执要数着
    /// （pendingAcks），不能像以前那样没人等就直接丢掉。
    func write(_ data: Data) async throws {
        let maxChunk = Int(min(ADB.maxData, connection?.peerMaxData ?? ADB.maxData))
        let window = 1
        var offset = 0
        var inFlight = 0
        while offset < data.count {
            let n = min(maxChunk, data.count - offset)
            let chunk = Data(data[offset..<(offset + n)])
            guard let conn = connection else { throw ADBError.notConnected }
            try await conn.sendMessage(ADBMessage(
                command: ADB.aWrte, arg0: localId, arg1: remoteId, data: chunk))
            inFlight += 1
            offset += n
            if inFlight >= window {
                try await waitAck()
                inFlight -= 1
            }
        }
        while inFlight > 0 {
            try await waitAck()
            inFlight -= 1
        }
    }

    private var pendingAcks = 0

    private func waitAck() async throws {
        lock.lock()
        if isClosed { lock.unlock(); throw ADBError.streamFailed("流已关闭") }
        if pendingAcks > 0 {
            pendingAcks -= 1
            lock.unlock()
            return
        }
        lock.unlock()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            lock.lock()
            if isClosed {
                lock.unlock()
                cont.resume(throwing: ADBError.streamFailed("流已关闭"))
                return
            }
            if pendingAcks > 0 {
                pendingAcks -= 1
                lock.unlock()
                cont.resume()
                return
            }
            ackWaiters.append(cont)
            lock.unlock()
        }
    }

    /// 对方确认收到一个 WRTE 块。没人等就先数着，等的人来了直接扣掉。
    func ackReceived() {
        lock.lock()
        if !ackWaiters.isEmpty {
            let cont = ackWaiters.removeFirst()
            lock.unlock()
            cont.resume()
            return
        }
        pendingAcks += 1
        lock.unlock()
    }

    /// 收到对方发来的一个数据块。
    func deliver(_ data: Data) {
        lock.lock()
        chunks.append(data)
        if let waiter = chunkWaiters.first {
            chunkWaiters.removeFirst()
            let chunk = chunks.removeFirst()
            lock.unlock()
            waiter.resume(returning: chunk)
            return
        }
        lock.unlock()
    }

    /// 取下一个数据块；流关闭且无剩余数据时返回 nil。
    func readChunk() async throws -> Data? {
        lock.lock()
        if !chunks.isEmpty {
            let chunk = chunks.removeFirst()
            lock.unlock()
            return chunk
        }
        if isClosed {
            lock.unlock()
            return nil
        }
        lock.unlock()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
            lock.lock()
            if !chunks.isEmpty {
                let chunk = chunks.removeFirst()
                lock.unlock()
                cont.resume(returning: chunk)
                return
            }
            if isClosed {
                lock.unlock()
                cont.resume(returning: nil)
                return
            }
            chunkWaiters.append(cont)
            lock.unlock()
        }
    }

    /// 读满 n 个字节（供 sync 协议按帧读取用）。
    func readExactly(_ count: Int) async throws -> Data {
        var out = Data()
        while out.count < count {
            guard let chunk = try await readChunk() else {
                throw ADBError.streamFailed("流已关闭")
            }
            let need = count - out.count
            if chunk.count <= need {
                out.append(chunk)
            } else {
                out.append(chunk.prefix(need))
                lock.lock()
                chunks.insert(Data(chunk.suffix(chunk.count - need)), at: 0)
                lock.unlock()
            }
        }
        return out
    }

    /// 对方发来 CLSE，或连接断开时调用。
    func closeStream() {
        lock.lock()
        guard !isClosed else { lock.unlock(); return }
        isClosed = true
        let cws = chunkWaiters; chunkWaiters.removeAll()
        let aws = ackWaiters; ackWaiters.removeAll()
        lock.unlock()
        for w in cws { w.resume(returning: nil) }
        for w in aws { w.resume(throwing: ADBError.streamFailed("流已关闭")) }
    }

    /// 主动关闭流：发 CLSE。
    func close() async {
        lock.lock()
        let alreadyClosed = isClosed
        lock.unlock()
        if !alreadyClosed, let conn = connection {
            try? await conn.sendMessage(ADBMessage(
                command: ADB.aClse, arg0: localId, arg1: remoteId, data: Data()))
        }
        closeStream()
        connection?.removeStream(localId)
    }
}

/// ADB 客户端：TCP 连盒子 5555 端口，握手认证后可执行 shell、传文件、装应用。
final class ADBConnection: @unchecked Sendable {
    let host: String
    let port: UInt16 = 5555

    var deviceName: String { deviceModel ?? host }

    private let queue = DispatchQueue(label: "com.atvbox.adb")
    private let lock = NSLock()
    private var connection: NWConnection?
    private var nextLocalId: UInt32 = 1
    private var buffer = Data()
    private var closed = false
    private var readyContinuation: CheckedContinuation<Void, Error>?

    private struct ReadWaiter {
        let count: Int
        let continuation: CheckedContinuation<Data, Error>
    }
    private var readWaiters: [ReadWaiter] = []
    private var streams: [UInt32: ADBStream] = [:]
    private var pendingOpen: [UInt32: CheckedContinuation<UInt32, Error>] = [:]
    private var dispatchTask: Task<Void, Never>?

    private var _deviceModel: String?
    var deviceModel: String? {
        lock.lock(); defer { lock.unlock() }
        return _deviceModel
    }
    /// 盒子在 CNXN 里报的单包最大长度（arg1）。老盒子一般是 4096，
    /// 发 WRTE 不能超过它，不然盒子直接关流。
    var peerMaxData: UInt32 = ADB.maxData
    private var _isConnected = false
    var isConnected: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isConnected
    }

    init(host: String) {
        self.host = host
    }

    // MARK: - 连接与握手

    /// 连接并完成握手。盒子没认过这把钥匙时，电视上会弹出授权框，
    /// 用户要在电视上点“允许”，握手整体最多等 handshakeTimeout 秒。
    func connect(handshakeTimeout: TimeInterval = 60) async throws {
        lock.lock()
        guard !closed else { lock.unlock(); throw ADBError.notConnected }
        lock.unlock()

        let nwConn = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port)!,
            using: .tcp)
        connection = nwConn

        // 等 TCP 就绪（最多 10 秒）。
        do {
        try await withTimeout(seconds: 10, onTimeout: { [weak self] in
            self?.resolveReady(.failure(ADBError.timeout))
            nwConn.cancel()
        }) {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.lock.lock()
                self.readyContinuation = cont
                self.lock.unlock()
                nwConn.stateUpdateHandler = { [weak self] state in
                    guard let self = self else { return }
                    switch state {
                    case .ready:
                        self.resolveReady(.success(()))
                    case .failed(let error):
                        self.resolveReady(.failure(ADBError.connectionFailed(error.localizedDescription)))
                    case .cancelled:
                        self.resolveReady(.failure(ADBError.connectionFailed("连接已取消")))
                    case .waiting(let error):
                        // 刚从后台回来、WiFi 还没恢复时会进 waiting，
                        // 不报错也不就绪；直接当失败，交给页面过几秒再重连。
                        self.resolveReady(.failure(ADBError.connectionFailed(error.localizedDescription)))
                    default:
                        break
                    }
                }
                nwConn.start(queue: self.queue)
            }
        }
        } catch {
            disconnect()
            throw error
        }

        startPump()

        do {
            try await withTimeout(seconds: handshakeTimeout, onTimeout: { [weak self] in
                // 关掉连接，卡在 readMessage 里的等待会被 connectionClosed 唤醒。
                self?.disconnect()
            }) {
                try await self.performHandshake()
            }
        } catch {
            disconnect()
            if case ADBError.timeout = error { throw ADBError.authTimeout }
            throw error
        }

        lock.lock()
        _isConnected = true
        lock.unlock()

        dispatchTask = Task { [weak self] in
            guard let self = self else { return }
            await self.dispatchLoop()
        }
    }

    private func resolveReady(_ result: Result<Void, Error>) {
        lock.lock()
        guard let cont = readyContinuation else { lock.unlock(); return }
        readyContinuation = nil
        lock.unlock()
        switch result {
        case .success: cont.resume()
        case .failure(let error): cont.resume(throwing: error)
        }
    }

    /// 握手：发 CNXN，等对方 CNXN（可能先经过 AUTH 挑战）。
    private func performHandshake() async throws {
        try await sendMessage(ADBMessage(
            command: ADB.aCnxn, arg0: ADB.version, arg1: ADB.maxData,
            data: "host::".adbCString))
        var sentSignature = false
        var sentPublicKey = false
        while true {
            let msg = try await readMessage()
            switch msg.command {
            case ADB.aCnxn:
                if msg.arg1 != 0 { peerMaxData = msg.arg1 }
                parseBanner(msg.data)
                return
            case ADB.aAuth where msg.arg0 == ADB.authToken:
                let token = msg.data
                if !sentSignature {
                    sentSignature = true
                    let sig = try ADBKeyManager.shared.sign(token: token)
                    try await sendMessage(ADBMessage(
                        command: ADB.aAuth, arg0: ADB.authSignature, arg1: 0, data: sig))
                } else if !sentPublicKey {
                    sentPublicKey = true
                    let pub = try ADBKeyManager.shared.publicKeyString()
                    try await sendMessage(ADBMessage(
                        command: ADB.aAuth, arg0: ADB.authRSAPublicKey, arg1: 0,
                        data: pub.adbCString))
                } else {
                    // 发过公钥后盒子又发 token：这是在验我们到底有没有
                    // 这把钥匙的私钥——验过了，盒子才把钥匙存进授权列表，
                    // 下次连就不用再弹授权框。v8 以前这里什么都不回，
                    // 盒子验不到，钥匙就存不进去：指纹没变也照弹，
                    // 电视上点允许也只管当次连接。所以这里再签一次发回去。
                    let sig = try ADBKeyManager.shared.sign(token: token)
                    try await sendMessage(ADBMessage(
                        command: ADB.aAuth, arg0: ADB.authSignature, arg1: 0, data: sig))
                }
                // 发完还在要 token：说明在等电视上点允许，继续等，外层超时兜底。
            default:
                continue
            }
        }
    }

    /// CNXN 的 banner 形如 device::ro.product.name=X;ro.product.model=MagicBox_M17;…
    private func parseBanner(_ data: Data) {
        guard let banner = String(data: data, encoding: .utf8) else { return }
        for part in banner.split(separator: ";") {
            if part.hasPrefix("ro.product.model=") {
                let model = String(part.dropFirst("ro.product.model=".count))
                lock.lock()
                _deviceModel = model
                lock.unlock()
                return
            }
        }
    }

    /// 断开连接，清理所有等待中的读写和流。
    func disconnect() {
        dispatchTask?.cancel()
        dispatchTask = nil
        connection?.cancel()
        connectionClosed(error: ADBError.connectionFailed("连接已关闭"))
    }

    // MARK: - 底层收发

    private func startPump() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                self.pumpDidReceive(data)
            }
            if let error = error {
                self.connectionClosed(error: ADBError.connectionFailed(error.localizedDescription))
                return
            }
            if isComplete {
                self.connectionClosed(error: ADBError.connectionFailed("连接已关闭"))
                return
            }
            self.startPump()
        }
    }

    private func pumpDidReceive(_ data: Data) {
        lock.lock()
        buffer.append(data)
        while let first = readWaiters.first, buffer.count >= first.count {
            readWaiters.removeFirst()
            let out = Data(buffer.prefix(first.count))
            buffer.removeFirst(first.count)
            lock.unlock()
            first.continuation.resume(returning: out)
            lock.lock()
        }
        lock.unlock()
    }

    private var cleanupDone = false

    /// 连接断开时发的通知（盒子断了、手机切后台断了都会发），
    /// 详情页收到后自动重连。主动点“断开”时页面会先立 flag，
    /// 靠 wasConnected / userDisconnected 区分，不会误重连。
    static let didDisconnectNotification = Notification.Name("ADBConnectionDidDisconnect")

    private func connectionClosed(error: Error) {
        lock.lock()
        guard !cleanupDone else { lock.unlock(); return }
        cleanupDone = true
        closed = true
        let wasUp = _isConnected
        _isConnected = false
        let waiters = readWaiters; readWaiters.removeAll()
        let opens = pendingOpen; pendingOpen.removeAll()
        let allStreams = streams; streams.removeAll()
        lock.unlock()
        for w in waiters { w.continuation.resume(throwing: error) }
        for (_, cont) in opens { cont.resume(throwing: error) }
        for (_, stream) in allStreams { stream.closeStream() }
        // 只有真正连上过的连接断了才发通知；连接/握手失败由 connect() 抛错，
        // 页面自己处理，不然失败一次就多触发一轮重连，互相打架。
        if wasUp {
            NotificationCenter.default.post(name: Self.didDisconnectNotification, object: self)
        }
    }

    private func readExactly(_ count: Int) async throws -> Data {
        lock.lock()
        if buffer.count >= count {
            let out = Data(buffer.prefix(count))
            buffer.removeFirst(count)
            lock.unlock()
            return out
        }
        if closed {
            lock.unlock()
            throw ADBError.connectionFailed("连接已关闭")
        }
        lock.unlock()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            lock.lock()
            if buffer.count >= count {
                let out = Data(buffer.prefix(count))
                buffer.removeFirst(count)
                lock.unlock()
                cont.resume(returning: out)
                return
            }
            if closed {
                lock.unlock()
                cont.resume(throwing: ADBError.connectionFailed("连接已关闭"))
                return
            }
            readWaiters.append(ReadWaiter(count: count, continuation: cont))
            lock.unlock()
        }
    }

    private func readMessage() async throws -> ADBMessage {
        let header = try await readExactly(24)
        let command = header.uint32LE(at: 0)
        let arg0 = header.uint32LE(at: 4)
        let arg1 = header.uint32LE(at: 8)
        let length = header.uint32LE(at: 12)
        let checksum = header.uint32LE(at: 16)
        let magic = header.uint32LE(at: 20)
        guard magic == (command ^ 0xffffffff) else {
            throw ADBError.streamFailed("消息校验失败")
        }
        guard length <= 16 * 1024 * 1024 else {
            throw ADBError.streamFailed("消息过大")
        }
        let payload = length > 0 ? try await readExactly(Int(length)) : Data()
        var sum: UInt32 = 0
        for b in payload { sum &+= UInt32(b) }
        guard sum == checksum else {
            throw ADBError.streamFailed("数据校验失败")
        }
        return ADBMessage(command: command, arg0: arg0, arg1: arg1, data: payload)
    }

    func sendMessage(_ message: ADBMessage) async throws {
        guard let conn = connection else { throw ADBError.notConnected }
        let data = message.encoded()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error = error {
                    cont.resume(throwing: ADBError.connectionFailed(error.localizedDescription))
                } else {
                    cont.resume()
                }
            })
        }
    }

    // MARK: - 消息分发

    private func dispatchLoop() async {
        while true {
            do {
                let msg = try await readMessage()
                dispatch(msg)
            } catch {
                connectionClosed(error: error)
                return
            }
        }
    }

    private func dispatch(_ msg: ADBMessage) {
        switch msg.command {
        case ADB.aOkay:
            // 先看是不是 OPEN 的回执，再看是不是 WRTE 的回执。
            lock.lock()
            if let cont = pendingOpen.removeValue(forKey: msg.arg1) {
                lock.unlock()
                cont.resume(returning: msg.arg0)
                return
            }
            let stream = streams[msg.arg1]
            lock.unlock()
            stream?.ackReceived()
        case ADB.aWrte:
            lock.lock()
            let stream = streams[msg.arg1]
            lock.unlock()
            stream?.deliver(msg.data)
            // 收到对方的 WRTE 要回一个 OKAY（协议规定），不然对方发满
            // 一个窗口就停了，大输出会卡住。OKAY 的 arg0 是我们这边的
            // 流 id（msg.arg1），arg1 是对方的流 id（msg.arg0）。
            Task { [weak self] in
                try? await self?.sendMessage(ADBMessage(
                    command: ADB.aOkay, arg0: msg.arg1, arg1: msg.arg0, data: Data()))
            }
        case ADB.aClse:
            lock.lock()
            if let cont = pendingOpen.removeValue(forKey: msg.arg1) {
                lock.unlock()
                cont.resume(throwing: ADBError.streamFailed("设备拒绝打开通道"))
                return
            }
            let stream = streams.removeValue(forKey: msg.arg1)
            lock.unlock()
            stream?.closeStream()
        default:
            break
        }
    }

    func removeStream(_ localId: UInt32) {
        lock.lock()
        streams.removeValue(forKey: localId)
        lock.unlock()
    }

    // MARK: - 流

    func open(_ destination: String) async throws -> ADBStream {
        lock.lock()
        guard !closed, connection != nil else {
            lock.unlock()
            throw ADBError.notConnected
        }
        let localId = nextLocalId
        nextLocalId &+= 1
        lock.unlock()

        let stream = ADBStream(localId: localId, connection: self)
        lock.lock()
        streams[localId] = stream
        lock.unlock()

        do {
            let remoteId: UInt32 = try await withTimeout(seconds: 15, onTimeout: { [weak self] in
                guard let self = self else { return }
                self.lock.lock()
                let c = self.pendingOpen.removeValue(forKey: localId)
                self.lock.unlock()
                c?.resume(throwing: ADBError.timeout)
            }) {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt32, Error>) in
                    self.lock.lock()
                    self.pendingOpen[localId] = cont
                    self.lock.unlock()
                    Task {
                        do {
                            try await self.sendMessage(ADBMessage(
                                command: ADB.aOpen, arg0: localId, arg1: 0,
                                data: destination.adbCString))
                        } catch {
                            self.lock.lock()
                            if let c = self.pendingOpen.removeValue(forKey: localId) {
                                self.lock.unlock()
                                c.resume(throwing: error)
                            } else {
                                self.lock.unlock()
                            }
                        }
                    }
                }
            }
            stream.remoteId = remoteId
            return stream
        } catch {
            lock.lock()
            streams.removeValue(forKey: localId)
            lock.unlock()
            throw error
        }
    }

    // MARK: - 高层操作

    /// 在盒子上执行一条 shell 命令，返回全部输出。
    /// 有的盒子执行完迟迟不关流（比如 pm install 装完也不回），
    /// 光等关流会一直卡住，所以：
    /// - stopWhen：输出一满足条件就停，不等盒子关流；
    /// - timeout：超过时间还没完就自己关流，返回已收到的输出。
    /// 注意：不能用 withTimeout 包着读——读卡在 readChunk 里时，
    /// 超时任务取消不掉它（任务组会一直等那个读完），超时就永远不触发，
    /// 界面一直转圈。实测过：旧写法 8 秒都没返回。所以这里超时任务
    /// 直接关流，关流会把卡住的读放出来（closeStream 会恢复等待者）。
    /// 外面的任务被取消时（比如安装时轮询先拿到了结果），也直接关流，
    /// 不然卡在 readChunk 里的读永远不返回，外面的任务组也就一直等着。
    func shell(_ command: String, timeout: TimeInterval = 30, stopWhen: ((String) -> Bool)? = nil) async throws -> String {
        let stream = try await open("shell:\(command)")
        let collected = CollectedData()
        try await withTaskCancellationHandler {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while let chunk = try await stream.readChunk() {
                    collected.append(chunk)
                    if let stop = stopWhen, stop(collected.string) {
                        break
                    }
                }
            }
            group.addTask {
                do {
                    try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    await stream.close()
                } catch {
                    // 读完了才被取消，不用管。
                }
            }
            do {
                _ = try await group.next()
            } catch {
                group.cancelAll()
                throw error
            }
            group.cancelAll()
        }
        } onCancel: {
            Task { await stream.close() }
        }
        // 读完（或 stopWhen 满足提前停）后把流关掉，别让盒子那边一直挂着。
        await stream.close()
        return collected.string
    }

    /// 把文字发到电视上：在电视上先点开要输入的地方（比如搜索框），再发。
    /// 走 `input text`：空格写成 %s，% 写成 %%，再用单引号包起来防 shell 解释。
    /// 英文、数字、符号一般都能发；中文要看电视输入法支不支持。
    func sendText(_ text: String) async throws -> String {
        let escaped = text
            .replacingOccurrences(of: "%", with: "%%")
            .replacingOccurrences(of: " ", with: "%s")
            .replacingOccurrences(of: "'", with: "'\\''")
        return try await shell("input text '\(escaped)'", timeout: 10)
    }

    /// 按一下遥控器按键（方向、确定、返回、主页、菜单、音量、电源）。
    /// Android keyevent 码：上 19、下 20、左 21、右 22、确定 23、
    /// 返回 4、主页 3、菜单 82、音量+ 24、音量- 25、静音 164、电源 26。
    func sendKeyEvent(_ code: Int) async throws {
        _ = try await shell("input keyevent \(code)", timeout: 10)
    }

    /// 列出盒子里第三方安装的应用包名。
    func listApps() async throws -> [String] {
        let out = try await shell("pm list packages -3")
        return out.split(separator: "\n").compactMap { line -> String? in
            let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard s.hasPrefix("package:") else { return nil }
            return String(s.dropFirst("package:".count))
        }
    }

    /// 安装 APK：先传到盒子 /data/local/tmp/，再 pm install。
    /// progress：上传进度 0...1（传完后装包那步不计在内）。
    ///
    /// 为什么电视装好了手机还一直显示“正在安装…”：以前只靠 pm install
    /// 那条 shell 流把 “Success” 送回来，这条流一出问题（盒子不回、
    /// 手机锁屏/切后台时 socket 卡住）就只能干等 600 秒超时。
    /// 现在 pm install 的输出同时写进盒子上的日志文件，另外每 3 秒用
    /// 一条新的短命令读一次日志。两边谁先看到 Success/Failure/结束标记
    /// 就算装完，马上返回，另一边自动取消。
    /// 盒子上的文件名固定为 atvbox_install.apk：原文件名带空格、括号、
    /// 中文时，不加引号的 pm install 命令会被 shell 拆开而失败。
    func install(apkURL: URL, progress: ((Double) -> Void)? = nil) async throws -> String {
        let remotePath = "/data/local/tmp/atvbox_install.apk"
        let logPath = "/data/local/tmp/atvbox_install.log"
        try await push(localURL: apkURL, remotePath: remotePath, progress: progress)

        let doneMarker = "ATVBOX_EXIT="
        let isFinished: @Sendable (String) -> Bool = {
            $0.contains("Success") || $0.contains("Failure") || $0.contains(doneMarker)
        }
        let installCommand = "rm -f \(logPath); pm install -r \(remotePath) > \(logPath) 2>&1; "
            + "echo \(doneMarker)$? >> \(logPath); cat \(logPath)"

        let out: String = try await withThrowingTaskGroup(of: String?.self) { group in
            // 1. 真正装包的那条流（最多等 600 秒：这盒子装大包很慢）。
            group.addTask {
                try await self.shell(installCommand, timeout: 600, stopWhen: isFinished)
            }
            // 2. 每 3 秒读一次日志兜底；连接断了就不读了。
            group.addTask {
                let deadline = Date().addingTimeInterval(600)
                while Date() < deadline {
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                    if let log = try? await self.shell("cat \(logPath) 2>/dev/null", timeout: 8),
                       isFinished(log) {
                        return log
                    }
                    if !self.isConnected { return nil }
                }
                return nil
            }
            var best = ""
            for try await result in group {
                guard let result = result else { continue }
                if isFinished(result) { best = result; break }
                if best.isEmpty { best = result }
            }
            group.cancelAll()
            return best
        }

        // 清理盒子上的临时文件：不等它回，后台慢慢删，删不掉也不影响。
        Task { _ = try? await self.shell("rm -f \(remotePath) \(logPath)", timeout: 10) }

        let text = out.replacingOccurrences(of: "\(doneMarker)0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if out.contains("Success") || (out.contains("\(doneMarker)0") && !out.contains("Failure")) {
            return text.isEmpty ? "Success" : text
        }
        if out.contains("Failure") || out.contains(doneMarker) {
            throw ADBError.installFailed(text.isEmpty ? "未知错误" : text)
        }
        if !isConnected {
            throw ADBError.installFailed("安装过程中和盒子的连接断了，请在电视上看一下是否已经装好")
        }
        throw ADBError.installFailed("电视上可能已经装好了，但手机没收到安装完成的回执，请在电视上检查一下")
    }

    /// 卸载应用。
    func uninstall(package: String) async throws -> String {
        try await shell("pm uninstall \(package)")
    }

    /// 在电视上打开应用。
    func launch(package: String) async throws {
        _ = try await shell("monkey -p \(package) -c android.intent.category.LAUNCHER 1")
    }

    /// 重启盒子。
    func reboot() async throws {
        _ = try await shell("reboot", timeout: 10)
    }

    /// 电视截图，返回 PNG 数据。
    func screenshot() async throws -> Data {
        let out = try await shell("screencap -p | base64")
        let cleaned = out.filter { !$0.isWhitespace }
        guard let data = Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters),
              !data.isEmpty else {
            throw ADBError.streamFailed("截图失败")
        }
        return data
    }

    // MARK: - sync 协议（传文件）

    /// 一条 sync 消息：id(4) + 长度LE(4) + 内容。
    private func syncMessage(id: String, payload: Data) -> Data {
        var out = Data(id.utf8)
        out.appendLE(UInt32(payload.count))
        out.append(payload)
        return out
    }

    private func le32(_ value: UInt32) -> Data {
        var d = Data()
        d.appendLE(value)
        return d
    }

    /// 读一条 sync 回包：id(4) + 长度LE(4) + 内容。
    private func readSyncResponse(from stream: ADBStream) async throws -> (id: String, message: String) {
        let header = try await stream.readExactly(8)
        let id = String(decoding: header.prefix(4), as: UTF8.self)
        let length = header.uint32LE(at: 4)
        guard length <= 1024 * 1024 else {
            throw ADBError.streamFailed("回包过大")
        }
        let payload = length > 0 ? try await stream.readExactly(Int(length)) : Data()
        return (id, String(decoding: payload, as: UTF8.self))
    }

    /// 把本地文件推到盒子上。progress：已传比例 0...1。
    private func push(localURL: URL, remotePath: String, progress: ((Double) -> Void)? = nil) async throws {
        let data = try Data(contentsOf: localURL)
        let stream = try await open("sync:")
        do {
            // SEND：内容是“路径,十进制权限”（AOSP SYNC.TXT：路径和权限
            // 用最后一个逗号隔开，权限是十进制的完整 mode，如 0100644=33188）。
            // 以前发的是路径 + 4 字节二进制 mode、没有逗号，盒子解析失败
            // 直接关流，后面读写就报“流已关闭”。
            let sendPayload = Data("\(remotePath),33188".utf8)
            try await stream.write(syncMessage(id: "SEND", payload: sendPayload))
            // DATA：分块传。
            var offset = 0
            while offset < data.count {
                let end = min(offset + 65536, data.count)
                try await stream.write(syncMessage(id: "DATA", payload: data[offset..<end]))
                offset = end
                progress?(Double(offset) / Double(data.count))
            }
            // DONE：内容 = 文件总大小。
            try await stream.write(syncMessage(id: "DONE", payload: le32(UInt32(data.count))))
            let resp = try await readSyncResponse(from: stream)
            guard resp.id == "OKAY" else {
                throw ADBError.streamFailed(resp.message.isEmpty ? "推送文件失败" : resp.message)
            }
        } catch {
            await stream.close()
            throw error
        }
        await stream.close()
    }
}
