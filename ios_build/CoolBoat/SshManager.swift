import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import CryptoKit

/// 谝寒船 SSH 连接模块（基于 Apple 官方 SwiftNIOSSH）
/// 支持密码认证、ed25519 / ECDSA(P-256/P-384/P-521) 私钥认证、单条命令与交互式 PTY 终端。
final class SshManager {
    static let shared = SshManager()

    // MARK: - 错误类型

    enum SshFailure: Error, LocalizedError {
        case invalidHost
        case authUnsupported
        case authFailed(String)
        case connectTimeout
        case notConnected
        case invalidPrivateKey(String)
        case execFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidHost: return "主机地址或端口无效"
            case .authUnsupported: return "服务器不支持当前的认证方式"
            case .authFailed(let m): return "认证失败：\(m)"
            case .connectTimeout: return "连接超时"
            case .notConnected: return "尚未连接服务器"
            case .invalidPrivateKey(let m): return "私钥解析失败：\(m)"
            case .execFailed(let m): return "执行失败：\(m)"
            }
        }
    }

    // MARK: - 主机配置

    struct HostConfig {
        var id: String
        var name: String
        var host: String
        var port: Int
        var user: String
        var auth: String
        var password: String
        var privateKey: String
        var passphrase: String
        var remember: Bool
        var hasPassword: Bool
        var hasKey: Bool

        var key: String { "\(host):\(port)" }
    }

    // MARK: - 属性

    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
    private let stateLock = NSLock()
    private var rootChannel: Channel?
    private var childChannel: Channel?
    private var activeConfig: HostConfig?
    private var savedHosts: [[String: Any]] = []
    private var inMemoryCredentials: [String: [String: String]] = [:]
    private var knownHostKeys: [String: String] = [:]

    /// 交互终端 / 命令的实时输出回调（主线程调用）
    var outputHandler: ((String) -> Void)?

    private let hostsKey = "coolboat.ssh.hosts.v1"
    private let knownKey = "coolboat.ssh.knownhosts.v1"
    private let credKey = "coolboat.ssh.credentials.v1"

    private init() {
        savedHosts = (UserDefaults.standard.array(forKey: hostsKey) as? [[String: Any]]) ?? []
        knownHostKeys = (UserDefaults.standard.dictionary(forKey: knownKey) as? [String: String]) ?? [:]
        if let stored = UserDefaults.standard.dictionary(forKey: credKey) as? [String: [String: String]] {
            inMemoryCredentials = stored
        }
    }

    deinit {
        try? group.syncShutdownGracefully()
    }

    // MARK: - 主机管理

    func hosts() -> [[String: Any]] {
        stateLock.lock(); defer { stateLock.unlock() }
        return savedHosts.map { h in
            var out = h
            let id = h["id"] as? String ?? ""
            let creds = inMemoryCredentials[id] ?? [:]
            out["hasPassword"] = !(creds["password"] ?? "").isEmpty
            out["hasKey"] = !(creds["privateKey"] ?? "").isEmpty
            out.removeValue(forKey: "password")
            out.removeValue(forKey: "privateKey")
            out.removeValue(forKey: "passphrase")
            return out
        }
    }

    @discardableResult
    func saveHost(_ p: [String: Any]) -> [String: Any] {
        stateLock.lock(); defer { stateLock.unlock() }
        let id = (p["id"] as? String ?? "").isEmpty ? UUID().uuidString : (p["id"] as! String)
        var item: [String: Any] = [
            "id": id,
            "name": p["name"] as? String ?? "",
            "host": p["host"] as? String ?? "",
            "port": p["port"] as? Int ?? 22,
            "user": p["user"] as? String ?? "root",
            "auth": p["auth"] as? String ?? "password",
            "remember": p["remember"] as? Bool ?? false
        ]
        let password = p["password"] as? String ?? ""
        let privateKey = p["privateKey"] as? String ?? ""
        let passphrase = p["passphrase"] as? String ?? ""
        let remember = item["remember"] as! Bool

        if remember {
            var creds = inMemoryCredentials
            if !password.isEmpty || !privateKey.isEmpty {
                creds[id] = ["password": password, "privateKey": privateKey, "passphrase": passphrase]
                UserDefaults.standard.set(creds, forKey: credKey)
                inMemoryCredentials = creds
            } else {
                // 勾选记住且未重新填写凭据时保留已存凭据
            }
        } else {
            var creds = inMemoryCredentials
            creds.removeValue(forKey: id)
            UserDefaults.standard.set(creds, forKey: credKey)
            inMemoryCredentials = creds
        }
        item["hasPassword"] = !password.isEmpty || !(inMemoryCredentials[id]?["password"] ?? "").isEmpty
        item["hasKey"] = !privateKey.isEmpty || !(inMemoryCredentials[id]?["privateKey"] ?? "").isEmpty

        if let idx = savedHosts.firstIndex(where: { ($0["id"] as? String) == id }) {
            savedHosts[idx] = item
        } else {
            savedHosts.append(item)
        }
        UserDefaults.standard.set(savedHosts, forKey: hostsKey)
        return ["ok": true, "id": id]
    }

    @discardableResult
    func deleteHost(id: String) -> [String: Any] {
        stateLock.lock(); defer { stateLock.unlock() }
        savedHosts.removeAll { ($0["id"] as? String) == id }
        UserDefaults.standard.set(savedHosts, forKey: hostsKey)
        var creds = inMemoryCredentials
        creds.removeValue(forKey: id)
        UserDefaults.standard.set(creds, forKey: credKey)
        inMemoryCredentials = creds
        return ["ok": true]
    }

    // MARK: - 连接状态

    func status() -> [String: Any] {
        stateLock.lock(); defer { stateLock.unlock() }
        let cfg = activeConfig
        let on = rootChannel?.isActive ?? false
        return ["ok": true, "connected": on,
                "user": cfg?.user ?? "", "host": cfg?.host ?? "", "port": cfg?.port ?? 22]
    }

    private func configFrom(_ p: [String: Any]) -> HostConfig {
        let id = p["id"] as? String ?? ""
        let host = (p["host"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let port = max(1, min(65535, p["port"] as? Int ?? 22))
        let user = (p["user"] as? String ?? "root").trimmingCharacters(in: .whitespacesAndNewlines)
        let remember = p["remember"] as? Bool ?? false
        let stored = inMemoryCredentials[id] ?? [:]
        let password = (p["password"] as? String ?? "").isEmpty ? (stored["password"] ?? "") : (p["password"] as! String)
        let privateKey = (p["privateKey"] as? String ?? "").isEmpty ? (stored["privateKey"] ?? "") : (p["privateKey"] as! String)
        let passphrase = (p["passphrase"] as? String ?? "").isEmpty ? (stored["passphrase"] ?? "") : (p["passphrase"] as! String)
        return HostConfig(id: id, name: p["name"] as? String ?? "", host: host, port: port,
                          user: user, auth: p["auth"] as? String ?? "password",
                          password: password, privateKey: privateKey, passphrase: passphrase,
                          remember: remember,
                          hasPassword: !password.isEmpty, hasKey: !privateKey.isEmpty)
    }

    // MARK: - 建立连接

    func connect(_ p: [String: Any]) -> [String: Any] {
        disconnect()
        let cfg = configFrom(p)
        guard !cfg.host.isEmpty else { return ["ok": false, "error": "请填写主机地址"] }

        var key: NIOSSHPrivateKey?
        if cfg.auth == "key" {
            guard !cfg.privateKey.isEmpty else { return ["ok": false, "error": "请填写私钥内容"] }
            do {
                key = try parsePrivateKey(cfg.privateKey, passphrase: cfg.passphrase)
            } catch {
                return ["ok": false, "error": error.localizedDescription]
            }
        }

        let authDelegate = ClientAuthDelegate(username: cfg.user, password: cfg.password, privateKey: key)
        let hostDelegate = HostKeyDelegate(manager: self, config: cfg)
        let sshConfig = SSHClientConfiguration(userAuthDelegate: authDelegate, serverAuthDelegate: hostDelegate)
        let authPromise = group.next().makePromise(of: Void.self)
        let waitHandler = AuthWaitHandler(promise: authPromise)

        let bootstrap = ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let ssh = NIOSSHHandler(role: .client(sshConfig),
                                            allocator: channel.allocator,
                                            inboundChildChannelInitializer: nil)
                    try channel.pipeline.syncOperations.addHandler(ssh)
                    try channel.pipeline.syncOperations.addHandler(waitHandler)
                }
            }
            .connectTimeout(TimeAmount.seconds(12))

        do {
            let ch = try bootstrap.connect(host: cfg.host, port: cfg.port)
                .flatMap { _ in authPromise.futureResult }
                .wait()
            stateLock.lock()
            rootChannel = ch
            activeConfig = cfg
            stateLock.unlock()
            ch.closeFuture.whenComplete { [weak self] _ in
                guard let self = self else { return }
                self.stateLock.lock()
                if self.rootChannel === ch {
                    self.rootChannel = nil
                    self.childChannel = nil
                    self.activeConfig = nil
                }
                self.stateLock.unlock()
            }
            let fp = knownHostKeys[cfg.key] ?? "未知"
            emit("[主机密钥指纹] \(fp)\n")
            return ["ok": true, "user": cfg.user, "host": cfg.host, "port": cfg.port]
        } catch let err as SshFailure {
            return ["ok": false, "error": err.localizedDescription]
        } catch {
            return ["ok": false, "error": "连接失败：\(error.localizedDescription)"]
        }
    }

    func disconnect() {
        stateLock.lock()
        let child = childChannel
        let root = rootChannel
        childChannel = nil
        rootChannel = nil
        activeConfig = nil
        stateLock.unlock()
        child?.close(promise: nil)
        root?.close(promise: nil)
    }

    func emit(_ text: String) {
        DispatchQueue.main.async { [weak self] in self?.outputHandler?(text) }
    }

    // MARK: - 单条命令执行

    func exec(_ p: [String: Any]) -> [String: Any] {
        stateLock.lock()
        guard let root = rootChannel, root.isActive else {
            stateLock.unlock()
            return ["ok": false, "error": SshFailure.notConnected.localizedDescription]
        }
        childChannel?.close(promise: nil)
        childChannel = nil
        stateLock.unlock()

        let command = p["command"] as? String ?? ""
        let timeout = min(120.0, max(2.0, p["timeout"] as? Double ?? 25.0))
        let doneLock = NSLock()
        var finished = false
        var stdout = ""
        var stderr = ""
        var exitCode: Int?
        var execError: String?
        var session: Channel?
        let sem = DispatchSemaphore(value: 0)

        func finish(_ err: String?) {
            doneLock.lock()
            guard !finished else { doneLock.unlock(); return }
            finished = true
            execError = err
            doneLock.unlock()
            session?.close(promise: nil)
            sem.signal()
        }

        let handler = ExecHandler(command: command,
                                  onOutput: { text, isErr in
                                      doneLock.lock()
                                      if isErr { stderr += text } else { stdout += text }
                                      doneLock.unlock()
                                      self.emit(text)
                                  },
                                  onExit: { code in
                                      exitCode = code
                                      finish(nil)
                                  },
                                  onFail: { msg in finish(msg) })

        let promise = root.eventLoop.makePromise(of: Channel.self)
        root.eventLoop.execute {
            guard let ssh = try? root.pipeline.syncOperations.handler(type: NIOSSHHandler.self) else {
                finish("SSH 通道不可用")
                return
            }
            ssh.createChannel(promise) { child, channelType in
                guard channelType == .session else {
                    return child.eventLoop.makeFailedFuture(SshFailure.execFailed("无效的通道类型"))
                }
                return child.eventLoop.makeCompletedFuture {
                    try child.pipeline.syncOperations.addHandler(handler)
                }
            }
        }

        promise.futureResult.whenFailure { err in finish(err.localizedDescription) }
        if sem.wait(timeout: .now() + .milliseconds(Int(timeout * 1000))) == .timedOut {
            finish("命令执行超时")
        }
        doneLock.lock()
        let result: [String: Any] = [
            "ok": execError == nil,
            "output": stdout,
            "error": stderr.isEmpty ? (execError ?? "") : stderr,
            "exit": exitCode ?? -1
        ]
        doneLock.unlock()
        return result
    }

    // MARK: - 交互终端

    func openShell(_ p: [String: Any]) -> [String: Any] {
        stateLock.lock()
        guard let root = rootChannel, root.isActive else {
            stateLock.unlock()
            return ["ok": false, "error": SshFailure.notConnected.localizedDescription]
        }
        childChannel?.close(promise: nil)
        childChannel = nil
        stateLock.unlock()

        let cols = min(300, max(20, p["cols"] as? Int ?? 80))
        let rows = min(100, max(10, p["rows"] as? Int ?? 24))
        let sem = DispatchSemaphore(value: 0)
        var opened = false
        var errText = ""
        var session: Channel?

        let handler = ShellHandler(cols: cols, rows: rows,
                                   onOutput: { text in self.emit(text) },
                                   onClose: {
                                       self.stateLock.lock()
                                       if self.childChannel === session { self.childChannel = nil }
                                       self.stateLock.unlock()
                                       self.emit("[终端已关闭]\r\n")
                                   })
        let promise = root.eventLoop.makePromise(of: Channel.self)
        root.eventLoop.execute {
            guard let ssh = try? root.pipeline.syncOperations.handler(type: NIOSSHHandler.self) else {
                errText = "SSH 通道不可用"; sem.signal(); return
            }
            ssh.createChannel(promise) { child, channelType in
                guard channelType == .session else {
                    return child.eventLoop.makeFailedFuture(SshFailure.execFailed("无效的通道类型"))
                }
                return child.eventLoop.makeCompletedFuture {
                    try child.pipeline.syncOperations.addHandler(handler)
                }
            }
        }
        promise.futureResult.whenSuccess { ch in
            session = ch
            opened = true
            sem.signal()
        }
        promise.futureResult.whenFailure { err in
            errText = err.localizedDescription
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + .seconds(12))
        if opened {
            stateLock.lock()
            childChannel = session
            stateLock.unlock()
            return ["ok": true]
        }
        return ["ok": false, "error": errText.isEmpty ? "打开终端超时" : errText]
    }

    func sendInput(_ p: [String: Any]) -> [String: Any] {
        stateLock.lock()
        let child = childChannel
        stateLock.unlock()
        guard let child = child, child.isActive else {
            return ["ok": false, "error": SshFailure.notConnected.localizedDescription]
        }
        let text = p["text"] as? String ?? ""
        child.eventLoop.execute {
            var buf = child.allocator.buffer(capacity: text.utf8.count)
            buf.writeString(text)
            child.writeAndFlush(buf, promise: nil)
        }
        return ["ok": true]
    }

    // MARK: - WebView 命令分发

    func handle(cmd: String, payload: String) -> (String, String) {
        var p: [String: Any] = [:]
        if let data = payload.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            p = obj
        }
        let cb = p["_cb"] as? String ?? ""
        let result: [String: Any]
        switch cmd {
        case "hosts": result = ["ok": true, "hosts": hosts()]
        case "save": result = saveHost(p)
        case "delete": result = deleteHost(id: p["id"] as? String ?? "")
        case "status": result = status()
        case "connect": result = connect(p)
        case "disconnect": disconnect(); result = ["ok": true]
        case "exec": result = exec(p)
        case "shell": result = openShell(p)
        case "input": result = sendInput(p)
        default: result = ["ok": false, "error": "未知操作：\(cmd)"]
        }
        return (cb, SshManager.json(result))
    }

    static func json(_ obj: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
              let text = String(data: data, encoding: .utf8) else { return "{\"ok\":false}" }
        return text
    }

    // MARK: - 私钥解析（ed25519 / ECDSA P-256/P-384/P-521）

    private func parsePrivateKey(_ pem: String, passphrase: String) throws -> NIOSSHPrivateKey {
        let body = pem.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.contains("BEGIN ENCRYPTED PRIVATE KEY") || body.contains("Proc-Type: 4,ENCRYPTED") {
            throw SshFailure.invalidPrivateKey("iOS 不支持加密私钥，请使用密码登录或未加密的 ed25519 / ECDSA 私钥")
        }
        if body.contains("BEGIN OPENSSH PRIVATE KEY") {
            guard let raw = Data(base64Encoded: pemBody(body)) else {
                throw SshFailure.invalidPrivateKey("OpenSSH 私钥 base64 无效")
            }
            return try parseOpenSSHKey(raw)
        }
        guard let raw = Data(base64Encoded: pemBody(body)) else {
            throw SshFailure.invalidPrivateKey("PEM base64 无效")
        }
        if body.contains("BEGIN PRIVATE KEY") {
            return try parsePKCS8(raw)
        }
        if body.contains("BEGIN EC PRIVATE KEY") {
            return try parseSEC1(raw)
        }
        throw SshFailure.invalidPrivateKey("仅支持 OPENSSH / PKCS#8 / EC PRIVATE KEY 格式")
    }

    private func pemBody(_ pem: String) -> String {
        pem.components(separatedBy: "-----").filter { part in
            !part.contains("BEGIN") && !part.contains("END") && !part.isEmpty
        }.joined().filter { !$0.isWhitespace && !$0.isNewline }
    }

    private func parseOpenSSHKey(_ raw: Data) throws -> NIOSSHPrivateKey {
        let magic = Array("openssh-key-v1\0".utf8)
        guard raw.count > magic.count, Array(raw.prefix(magic.count)) == magic else {
            throw SshFailure.invalidPrivateKey("不是有效的 OpenSSH 私钥")
        }
        var cur = magic.count
        func readString() -> [UInt8]? {
            guard cur + 4 <= raw.count else { return nil }
            let len = Int(raw[cur]) << 24 | Int(raw[cur + 1]) << 16 | Int(raw[cur + 2]) << 8 | Int(raw[cur + 3])
            cur += 4
            guard len >= 0, cur + len <= raw.count else { return nil }
            let out = Array(raw[cur..<(cur + len)])
            cur += len
            return out
        }
        guard let cipher = readString(), let _ = readString(), let _ = readString() else {
            throw SshFailure.invalidPrivateKey("OpenSSH 私钥头部损坏")
        }
        if String(decoding: cipher, as: UTF8.self) != "none" {
            throw SshFailure.invalidPrivateKey("暂不支持带口令加密的 OpenSSH 私钥，请使用密码登录")
        }
        guard cur + 4 <= raw.count else { throw SshFailure.invalidPrivateKey("OpenSSH 私钥数据不完整") }
        cur += 4  // number of keys
        guard let _ = readString(), let priv = readString() else {
            throw SshFailure.invalidPrivateKey("OpenSSH 私钥区损坏")
        }
        // priv: checkint1, checkint2, string keytype, string pub, string priv(seed+pub), ...
        var p = 8
        guard p + 4 <= priv.count else { throw SshFailure.invalidPrivateKey("私钥区过短") }
        func readPrivString() -> [UInt8]? {
            guard p + 4 <= priv.count else { return nil }
            let len = Int(priv[p]) << 24 | Int(priv[p + 1]) << 16 | Int(priv[p + 2]) << 8 | Int(priv[p + 3])
            p += 4
            guard len >= 0, p + len <= priv.count else { return nil }
            let out = Array(priv[p..<(p + len)])
            p += len
            return out
        }
        guard let type = readPrivString(), let _ = readPrivString(), let secret = readPrivString() else {
            throw SshFailure.invalidPrivateKey("OpenSSH 私钥字段缺失")
        }
        if String(decoding: type, as: UTF8.self) == "ssh-ed25519", secret.count >= 32 {
            return try ed25519(Array(secret.prefix(32)))
        }
        throw SshFailure.invalidPrivateKey("OpenSSH 私钥仅支持 ssh-ed25519 类型")
    }

    private func parsePKCS8(_ raw: Data) throws -> NIOSSHPrivateKey {
        var der = DERReader(Array(raw))
        guard let (_, seq) = der.readTLV(), seq.tag == 0x30 else {
            throw SshFailure.invalidPrivateKey("PKCS#8 结构错误")
        }
        var outer = DERReader(seq.value)
        guard let (_, _) = outer.readTLV(),          // version INTEGER
              let (_, algSeq) = outer.readTLV(), algSeq.tag == 0x30,
              let (_, keyOctets) = outer.readTLV(), keyOctets.tag == 0x04 else {
            throw SshFailure.invalidPrivateKey("PKCS#8 字段缺失")
        }
        var alg = DERReader(algSeq.value)
        guard let (_, oid) = alg.readTLV(), oid.tag == 0x06 else {
            throw SshFailure.invalidPrivateKey("PKCS#8 算法 OID 缺失")
        }
        if oid.value == [0x2b, 0x65, 0x70] {  // 1.3.101.112 Ed25519
            var inner = DERReader(keyOctets.value)
            guard let (_, seed) = inner.readTLV(), seed.tag == 0x04, seed.value.count == 32 else {
                throw SshFailure.invalidPrivateKey("Ed25519 种子长度错误")
            }
            return try ed25519(seed.value)
        }
        if oid.value == [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01],  // ecPublicKey
           let (_, curveOid) = alg.readTLV(), curveOid.tag == 0x06 {
            return try curveFromOID(curveOid.value, sec1: keyOctets.value)
        }
        throw SshFailure.invalidPrivateKey("不支持的 PKCS#8 密钥算法（仅支持 Ed25519 / ECDSA）")
    }

    private func parseSEC1(_ raw: Data) throws -> NIOSSHPrivateKey {
        var der = DERReader(Array(raw))
        guard let (_, seq) = der.readTLV(), seq.tag == 0x30 else {
            throw SshFailure.invalidPrivateKey("SEC1 结构错误")
        }
        var body = DERReader(seq.value)
        guard let (_, _) = body.readTLV(),
              let (_, scalar) = body.readTLV(), scalar.tag == 0x04 else {
            throw SshFailure.invalidPrivateKey("SEC1 字段缺失")
        }
        // 读取 [0] curve OID
        var curve: [UInt8] = []
        while let (tag, val) = body.readTLV() {
            if tag == 0xa0 {
                var ctx = DERReader(val)
                if let (_, oid) = ctx.readTLV(), oid.tag == 0x06 { curve = oid.value }
                break
            }
        }
        guard !curve.isEmpty else { throw SshFailure.invalidPrivateKey("无法确定 ECDSA 曲线") }
        return try curveFromOID(curve, sec1: scalar.value)
    }

    private func curveFromOID(_ oid: [UInt8], sec1: [UInt8]) throws -> NIOSSHPrivateKey {
        switch oid {
        case [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07]: // prime256v1
            return .init(p256Key: try P256.Signing.PrivateKey(rawRepresentation: sec1))
        case [0x2b, 0x81, 0x04, 0x00, 0x22]:                     // secp384r1
            return .init(p384Key: try P384.Signing.PrivateKey(rawRepresentation: sec1))
        case [0x2b, 0x81, 0x04, 0x00, 0x23]:                     // secp521r1
            return .init(p521Key: try P521.Signing.PrivateKey(rawRepresentation: sec1))
        default:
            throw SshFailure.invalidPrivateKey("不支持的 ECDSA 曲线（仅支持 P-256/P-384/P-521）")
        }
    }

    private func ed25519(_ seed: [UInt8]) throws -> NIOSSHPrivateKey {
        .init(ed25519Key: try Curve25519.Signing.PrivateKey(rawRepresentation: seed))
    }

    private struct DERReader {
        let bytes: [UInt8]
        var offset = 0
        mutating func readTLV() -> (tag: UInt8, value: [UInt8])? {
            guard offset < bytes.count else { return nil }
            let tag = bytes[offset]; offset += 1
            guard offset < bytes.count else { return nil }
            var len = Int(bytes[offset]); offset += 1
            if len & 0x80 != 0 {
                let n = len & 0x7f
                guard n > 0, n <= 4, offset + n <= bytes.count else { return nil }
                len = 0
                for _ in 0..<n { len = (len << 8) | Int(bytes[offset]); offset += 1 }
            }
            guard len >= 0, offset + len <= bytes.count else { return nil }
            let value = Array(bytes[offset..<(offset + len)])
            offset += len
            return (tag, value)
        }
    }

    // MARK: - NIOSSH 委托与管道 Handler

    private final class ClientAuthDelegate: NIOSSHClientUserAuthenticationDelegate {
        let username: String
        let password: String
        let privateKey: NIOSSHPrivateKey?

        init(username: String, password: String, privateKey: NIOSSHPrivateKey?) {
            self.username = username
            self.password = password
            self.privateKey = privateKey
        }

        func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                    nextChallengePromise: EventLoopPromise) {
            if let key = privateKey, availableMethods.contains(.publicKey) {
                nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(
                    username: username, serviceName: "ssh-connection",
                    offer: .privateKey(.init(privateKey: key))))
            } else if availableMethods.contains(.password) {
                nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(
                    username: username, serviceName: "ssh-connection",
                    offer: .password(.init(password: password))))
            } else {
                nextChallengePromise.fail(SshFailure.authUnsupported)
            }
        }
    }

    private final class HostKeyDelegate: NIOSSHClientServerAuthenticationDelegate {
        weak var manager: SshManager?
        let config: HostConfig
        init(manager: SshManager, config: HostConfig) {
            self.manager = manager
            self.config = config
        }

        func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise) {
            let desc = String(reflecting: hostKey)
            let digest = SHA256.hash(data: Data(desc.utf8))
            let fp = "SHA256:" + digest.map { String(format: "%02x", $0) }.joined()
            if let manager = manager {
                manager.stateLock.lock()
                let old = manager.knownHostKeys[config.key]
                if old == nil {
                    manager.knownHostKeys[config.key] = fp
                    UserDefaults.standard.set(manager.knownHostKeys, forKey: manager.knownKey)
                }
                manager.stateLock.unlock()
                if let old = old, old != fp {
                    manager.emit("[警告] 主机密钥与上次不同：\(fp)\r\n")
                }
            }
            validationCompletePromise.succeed(())
        }
    }

    private final class AuthWaitHandler: ChannelDuplexHandler {
        typealias InboundIn = ByteBuffer
        typealias InboundOut = Never
        typealias OutboundIn = Never
        typealias OutboundOut = ByteBuffer

        private let promise: EventLoopPromise<Void>
        private let lock = NSLock()
        private var done = false

        init(promise: EventLoopPromise<Void>) { self.promise = promise }

        private func succeedOnce() {
            lock.lock()
            guard !done else { lock.unlock(); return }
            done = true
            lock.unlock()
            promise.succeed(())
        }

        private func failOnce(_ error: Error) {
            lock.lock()
            guard !done else { lock.unlock(); return }
            done = true
            lock.unlock()
            promise.fail(error)
        }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            if event is UserAuthSuccessEvent {
                succeedOnce()
            } else {
                context.fireUserInboundEventTriggered(event)
            }
        }

        func errorCaught(context: ChannelHandlerContext, error: Error) {
            failOnce(error)
            context.close(promise: nil)
        }

        func channelInactive(context: ChannelHandlerContext) {
            failOnce(SshFailure.authFailed("连接被远端关闭"))
            context.fireChannelInactive()
        }
    }

    private final class ExecHandler: ChannelDuplexHandler {
        typealias InboundIn = SSHChannelData
        typealias InboundOut = ByteBuffer
        typealias OutboundIn = ByteBuffer
        typealias OutboundOut = SSHChannelData

        private let command: String
        private let onOutput: (String, Bool) -> Void
        private let onExit: (Int?) -> Void
        private let onFail: (String) -> Void
        private let lock = NSLock()
        private var done = false

        init(command: String,
             onOutput: @escaping (String, Bool) -> Void,
             onExit: @escaping (Int?) -> Void,
             onFail: @escaping (String) -> Void) {
            self.command = command
            self.onOutput = onOutput
            self.onExit = onExit
            self.onFail = onFail
        }

        func handlerAdded(context: ChannelHandlerContext) {
            context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { _ in }
        }

        func channelActive(context: ChannelHandlerContext) {
            let req = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)
            context.triggerUserOutboundEvent(req).whenFailure { [weak self] err in
                self?.finishFail(err.localizedDescription)
            }
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let msg = unwrapInboundIn(data)
            guard case .byteBuffer(let bb) = msg.data else { return }
            guard let text = bb.getString(at: bb.readerIndex, length: bb.readableBytes) else { return }
            onOutput(text, msg.type == .stdErr)
        }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            switch event {
            case let e as SSHChannelRequestEvent.ExitStatus:
                markDone()
                onExit(e.exitStatus)
            case let e as SSHChannelRequestEvent.ExitSignal:
                markDone()
                onOutput("[信号退出] \(e.signalName) \(e.errorMessage)\r\n", true)
                onExit(1)
            default:
                context.fireUserInboundEventTriggered(event)
            }
        }

        func channelInactive(context: ChannelHandlerContext) {
            if markDone() { onExit(nil) }
            context.fireChannelInactive()
        }

        func errorCaught(context: ChannelHandlerContext, error: Error) {
            finishFail(error.localizedDescription)
            context.close(promise: nil)
        }

        private func markDone() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !done else { return false }
            done = true
            return true
        }

        private func finishFail(_ message: String) {
            if markDone() { onFail(message) }
        }
    }

    private final class ShellHandler: ChannelDuplexHandler {
        typealias InboundIn = SSHChannelData
        typealias InboundOut = ByteBuffer
        typealias OutboundIn = ByteBuffer
        typealias OutboundOut = SSHChannelData

        private let cols: Int
        private let rows: Int
        private let onOutput: (String) -> Void
        private let onClose: () -> Void
        private let lock = NSLock()
        private var closed = false

        init(cols: Int, rows: Int, onOutput: @escaping (String) -> Void, onClose: @escaping () -> Void) {
            self.cols = cols
            self.rows = rows
            self.onOutput = onOutput
            self.onClose = onClose
        }

        func handlerAdded(context: ChannelHandlerContext) {
            context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { _ in }
        }

        func channelActive(context: ChannelHandlerContext) {
            let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
                wantReply: true, term: "xterm-256color",
                terminalCharacterWidth: cols, terminalRowHeight: rows,
                terminalPixelWidth: 0, terminalPixelHeight: 0,
                terminalModes: SSHTerminalModes([:]))
            context.triggerUserOutboundEvent(pty).whenFailure { _ in }
            context.triggerUserOutboundEvent(SSHChannelRequestEvent.ShellRequest(wantReply: true))
                .whenFailure { _ in context.close(promise: nil) }
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let msg = unwrapInboundIn(data)
            guard case .byteBuffer(let bb) = msg.data else { return }
            if let text = bb.getString(at: bb.readerIndex, length: bb.readableBytes) {
                onOutput(text)
            }
        }

        func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise?) {
            let bb = unwrapOutboundIn(data)
            context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(bb))), promise: promise)
        }

        func channelInactive(context: ChannelHandlerContext) {
            lock.lock()
            let first = !closed
            closed = true
            lock.unlock()
            if first { onClose() }
            context.fireChannelInactive()
        }

        func errorCaught(context: ChannelHandlerContext, error: Error) {
            onOutput("\r\n[终端错误] \(error.localizedDescription)\r\n")
            context.close(promise: nil)
        }
    }
}
