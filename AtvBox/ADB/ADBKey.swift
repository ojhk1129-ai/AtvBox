import CryptoKit
import Foundation
import Security

/// ADB 身份密钥（RSA-2048）。
///
/// 钥匙存在 App 自己的文件里（Application Support/adbkey.p8，PKCS#8 DER），
/// 不走系统钥匙串：LiveContainer 里钥匙串不可靠，钥匙造出来了也签不了名，
/// 第一次连就一直报“签名失败”。盒子只认这一把钥匙，电视上点一次“允许”
/// 以后就不用再点；换钥匙后电视会再弹一次授权框，点允许就行。
/// 公钥格式是 ADB 专用的 524 字节结构（AOSP libcrypto_utils/android_pubkey.c），
/// base64 后加 " atvbox@ios"，见 androidPubkeyBlob。
enum ADBKeyError: Error, LocalizedError {
    case generateFailed(OSStatus)
    case keyNotFound
    case publicKeyFailed
    case signFailed(OSStatus)
    case badPublicKey

    var errorDescription: String? {
        switch self {
        case .generateFailed(let s): return "生成密钥失败（\(s)）"
        case .keyNotFound: return "找不到密钥"
        case .publicKeyFailed: return "读取公钥失败"
        case .signFailed(let s): return "签名失败（\(s)）"
        case .badPublicKey: return "公钥格式不对"
        }
    }
}

final class ADBKeyManager {
    static let shared = ADBKeyManager()

    private var cachedPrivateKey: SecKey?

    /// 私钥文件：Application Support/adbkey.p8。
    private var keyFileURL: URL? {
        guard let dir = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return dir.appendingPathComponent("adbkey.p8")
    }

    /// 从 CFError 里取真正的 OSStatus。
    /// 注意：CFError 不能直接 as? OSStatus 转（永远是 nil，以前报错
    /// 才一直显示 -1，真实原因全被盖住了），必须用 CFErrorGetCode。
    private func status(from error: Unmanaged<CFError>?) -> OSStatus {
        guard let cfError = error?.takeRetainedValue() else { return -1 }
        return OSStatus(CFErrorGetCode(cfError))
    }

    /// 钥匙备份在 UserDefaults 里的键。
    private static let backupDefaultsKey = "com.atvbox.adbkey.b64"

    /// 从 DER 数据里导一把私钥，导不进返回 nil。
    /// 两种写法都试一次：有的系统版本带 kSecAttrKeySizeInBits 导不进，
    /// 去掉就能导；导不进钥匙就存不住，下次启动会换一把，电视又要弹授权框。
    private func importKey(_ data: Data) -> SecKey? {
        guard !data.isEmpty else { return nil }
        var error: Unmanaged<CFError>?
        let base: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
        ]
        var withSize = base
        withSize[kSecAttrKeySizeInBits as String] = 2048
        if let key = SecKeyCreateWithData(data as CFData, withSize as CFDictionary, &error) {
            return key
        }
        return SecKeyCreateWithData(data as CFData, base as CFDictionary, &error)
    }

    /// 取出或生成私钥：先读文件里的，没有就新生成一把并存文件。
    func privateKey() throws -> SecKey {
        if let key = cachedPrivateKey { return key }

        // 1. 文件里有就导进来。
        if let url = keyFileURL,
           let data = try? Data(contentsOf: url),
           let key = importKey(data) {
            cachedPrivateKey = key
            return key
        }
        // 文件坏了就删掉，重新生成一把（不然每次启动都卡在这）。
        if let url = keyFileURL { try? FileManager.default.removeItem(at: url) }

        // 1b. 文件没有或写不进去时，试试 UserDefaults 里备份的那把。
        // 钥匙丢了电视就再弹一次授权框，所以多存一份更稳。
        if let b64 = UserDefaults.standard.string(forKey: Self.backupDefaultsKey),
           let data = Data(base64Encoded: b64),
           let key = importKey(data) {
            cachedPrivateKey = key
            return key
        }

        // 2. 新生成一把（不进钥匙串，只放内存）。
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
            kSecAttrIsPermanent as String: false,
            kSecAttrIsExtractable as String: true,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, &error) else {
            throw ADBKeyError.generateFailed(status(from: error))
        }
        cachedPrivateKey = key

        // 3. 导出私钥存起来，下次启动直接用同一把（盒子认得，不用重新授权）。
        // 两边都存：文件和 UserDefaults 各一份，互为备份——有的环境写文件会失败。
        // 注意 UserDefaults 那份不能绑在文件后面：文件路径拿不到时也要存，
        // 不然钥匙丢了，下次启动会换一把，电视又要弹授权框。
        // 导出失败也不影响这次连接，只是下次启动会换一把，电视再弹一次授权框。
        if let exported = SecKeyCopyExternalRepresentation(key, &error) {
            let data = exported as Data
            UserDefaults.standard.set(
                data.base64EncodedString(),
                forKey: Self.backupDefaultsKey)
            if let url = keyFileURL {
                let dir = url.deletingLastPathComponent()
                try? FileManager.default.createDirectory(
                    at: dir, withIntermediateDirectories: true)
                try? data.write(to: url, options: .atomic)
            }
        }
        return key
    }

    /// 钥匙指纹：公钥 SHA-256 的前 8 位，用来确认钥匙有没有换。
    /// 显示在详情页最下面——两次打开指纹一样，说明钥匙存住了，电视就不会再弹授权框。
    var keyFingerprint: String {
        guard let pub = try? publicKeyString() else { return "未知" }
        let hash = SHA256.hash(data: Data(pub.utf8))
        return hash.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// 用 SHA1 + PKCS#1 v1.5 给 20 字节的 token 签名。
    func sign(token: Data) throws -> Data {
        let key = try privateKey()
        var error: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(
            key, .rsaSignatureDigestPKCS1v15SHA1, token as CFData, &error) else {
            throw ADBKeyError.signFailed(status(from: error))
        }
        return sig as Data
    }

    /// ADB 格式的公钥字符串。
    func publicKeyString() throws -> String {
        let priv = try privateKey()
        guard let pub = SecKeyCopyPublicKey(priv) else { throw ADBKeyError.publicKeyFailed }
        var error: Unmanaged<CFError>?
        guard let ext = SecKeyCopyExternalRepresentation(pub, &error) else {
            throw ADBKeyError.publicKeyFailed
        }
        let der = ext as Data
        let (modulus, exponent) = try parseRSAPublicKeyDER(der)
        let blob = try androidPubkeyBlob(modulusBE: modulus, exponent: exponent)
        return blob.base64EncodedString() + " atvbox@ios"
    }

    /// 按 AOSP android_pubkey_encode 的格式编码公钥（共 524 字节）：
    ///   modulus_size_words(4, =64) + n0inv(4) + modulus(256, 小端)
    ///   + rr(256, 小端, R^2 mod N) + exponent(4)
    /// 以前只发了“长度 + 大端模数 + 指数”，盒子授权时不校验格式，
    /// 点“一律允许”也把它存进了 adb_keys，可下次连接盒子要用这把公钥
    /// 验签名时解析失败，验不过，就又弹授权框——这就是每次都要点允许的原因。
    private func androidPubkeyBlob(modulusBE: Data, exponent: UInt32) throws -> Data {
        let words = 64
        let size = words * 4
        var mod = [UInt8](modulusBE)
        while mod.count > size, mod.first == 0 { mod.removeFirst() }
        guard mod.count <= size else { throw ADBKeyError.badPublicKey }
        if mod.count < size {
            mod = [UInt8](repeating: 0, count: size - mod.count) + mod
        }
        // 模数拆成小端 32 位字：n[0] 是最低位的字。
        var n = [UInt32](repeating: 0, count: words)
        for i in 0..<words {
            let b = size - 4 * (i + 1)
            n[i] = (UInt32(mod[b]) << 24) | (UInt32(mod[b + 1]) << 16)
                | (UInt32(mod[b + 2]) << 8) | UInt32(mod[b + 3])
        }
        guard n[0] & 1 == 1 else { throw ADBKeyError.badPublicKey }

        // n0inv = -1 / n[0] mod 2^32（牛顿迭代，每次精度翻倍，5 次够 32 位）。
        var inv: UInt32 = 1
        for _ in 0..<5 { inv = inv &* (2 &- n[0] &* inv) }
        let n0inv: UInt32 = 0 &- inv

        // rr = 2^4096 mod n：从 1 开始连续乘 2 共 4096 次，每次超过 n 就减 n。
        var r = [UInt32](repeating: 0, count: words + 1)
        r[0] = 1
        for _ in 0..<(2 * size * 8) {
            var carry: UInt32 = 0
            for i in 0...words {
                let v = r[i]
                r[i] = (v << 1) | carry
                carry = v >> 31
            }
            // 比较 r >= n
            var geq = true
            if r[words] == 0 {
                for i in stride(from: words - 1, through: 0, by: -1) {
                    if r[i] != n[i] { geq = r[i] > n[i]; break }
                }
            }
            if geq {
                var borrow: Int64 = 0
                for i in 0...words {
                    let ni: Int64 = i < words ? Int64(n[i]) : 0
                    var diff = Int64(r[i]) - ni - borrow
                    if diff < 0 {
                        diff += 0x1_0000_0000
                        borrow = 1
                    } else {
                        borrow = 0
                    }
                    r[i] = UInt32(diff)
                }
            }
        }

        var blob = Data()
        blob.appendLE(UInt32(words))
        blob.appendLE(n0inv)
        for i in 0..<words { blob.appendLE(n[i]) }
        for i in 0..<words { blob.appendLE(r[i]) }
        blob.appendLE(exponent)
        return blob
    }

    /// 解析 RSA 公钥 DER（PKCS#1 的 RSAPublicKey；也兼容 X.509 SPKI 包装）。
    private func parseRSAPublicKeyDER(_ der: Data) throws -> (modulus: Data, exponent: UInt32) {
        var bytes = [UInt8](der)
        var pos = 0

        func readLength() throws -> Int {
            guard pos < bytes.count else { throw ADBKeyError.badPublicKey }
            let b = Int(bytes[pos]); pos += 1
            if b & 0x80 == 0 { return b }
            let n = b & 0x7f
            guard n > 0 && n <= 4 && pos + n <= bytes.count else { throw ADBKeyError.badPublicKey }
            var len = 0
            for _ in 0..<n { len = (len << 8) | Int(bytes[pos]); pos += 1 }
            return len
        }
        func readTLV() throws -> (tag: UInt8, content: [UInt8]) {
            guard pos < bytes.count else { throw ADBKeyError.badPublicKey }
            let tag = bytes[pos]; pos += 1
            let len = try readLength()
            guard pos + len <= bytes.count else { throw ADBKeyError.badPublicKey }
            let content = Array(bytes[pos..<(pos + len)])
            pos += len
            return (tag, content)
        }

        // 最外层 SEQUENCE
        let (topTag, topContent) = try readTLV()
        guard topTag == 0x30 else { throw ADBKeyError.badPublicKey }
        var inner = topContent
        var innerPos = 0

        // 如果是 SPKI（第一个元素是算法 SEQUENCE，第二个是 BIT STRING），先解包。
        func peekTag(_ data: [UInt8], _ p: Int) -> UInt8? {
            guard p < data.count else { return nil }
            return data[p]
        }
        if peekTag(inner, innerPos) == 0x30 {
            // 可能是 SPKI：跳过算法 SEQUENCE，再读 BIT STRING
            bytes = inner; pos = innerPos
            _ = try readTLV() // 算法
            let (bitTag, bitContent) = try readTLV()
            guard bitTag == 0x03, !bitContent.isEmpty else { throw ADBKeyError.badPublicKey }
            // BIT STRING 第一个字节是未用位数（0），后面就是 RSAPublicKey DER
            inner = Array(bitContent.dropFirst())
            innerPos = 0
        }

        bytes = inner; pos = innerPos
        let (modTag, modBytes) = try readTLV()
        let (expTag, expBytes) = try readTLV()
        guard modTag == 0x02, expTag == 0x02 else { throw ADBKeyError.badPublicKey }

        // INTEGER 可能带一个前导 0x00（保证正数），去掉它。
        var modulus = modBytes
        if modulus.first == 0x00 { modulus.removeFirst() }
        var exponent: UInt32 = 0
        for b in expBytes { exponent = (exponent << 8) | UInt32(b) }
        return (Data(modulus), exponent)
    }
}
