import CommonCrypto
import CryptoKit
import Foundation
import Security

/// 加密工具：AES-CBC（CommonCrypto，CryptoKit 没有 CBC）、RSA PKCS#1 v1.5（Security）、MD5（CryptoKit）。
///
/// v1.0.1 教训：真机搜索报「响应解密失败」，密钥与响应经 Python 逐项证实无误，
/// 问题在 Swift 的 SecKey 链上——SecKeyCreateWithData 在 iOS 上对 PKCS#8 私钥不可靠
/// （原版密钥本就是 PKCS#1 PEM，v1.0.0 转 PKCS#8“适配 iOS”反而埋了雷）。
/// 所以私钥加载走三路兜底（PKCS#8 直载 → 剥壳取 PKCS#1 再试 → SecItemAdd 导入），
/// apiDecrypt 抛带步骤名的错，真机报错能直接定位到哪一步。
enum CryptoError: LocalizedError {
    case invalidPayload
    case keyLoadFailed
    case rsaDecryptFailed
    case aesDecryptFailed
    case invalidUTF8

    var errorDescription: String? {
        switch self {
        case .invalidPayload: return "响应解密失败（载荷格式）"
        case .keyLoadFailed: return "响应解密失败（私钥加载）"
        case .rsaDecryptFailed: return "响应解密失败（RSA 解密）"
        case .aesDecryptFailed: return "响应解密失败（AES 解密）"
        case .invalidUTF8: return "响应解密失败（文本解码）"
        }
    }
}

enum AnimerepCrypto {
    // MARK: - AES-CBC

    static func aesCBCEncrypt(key: Data, iv: Data, plaintext: Data) -> Data? {
        crypt(operation: CCOperation(kCCEncrypt), key: key, iv: iv, data: plaintext)
    }

    static func aesCBCDecrypt(key: Data, iv: Data, ciphertext: Data) -> Data? {
        crypt(operation: CCOperation(kCCDecrypt), key: key, iv: iv, data: ciphertext)
    }

    private static func crypt(operation: CCOperation, key: Data, iv: Data, data: Data) -> Data? {
        var out = Data(count: data.count + kCCBlockSizeAES128)
        let outCapacity = out.count
        var outLength = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { dataPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            operation,
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress, key.count,
                            ivPtr.baseAddress,
                            dataPtr.baseAddress, data.count,
                            outPtr.baseAddress, outCapacity,
                            &outLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = outLength
        return out
    }

    // MARK: - RSA PKCS#1 v1.5

    static func rsaPublicKey() -> SecKey? {
        guard let der = Data(base64Encoded: AnimerepSecrets.sendKeySPKIBase64) else { return nil }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: 2048,
        ]
        return SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil)
    }

    private static var cachedPrivateKey: SecKey?
    private static let keyCacheLock = NSLock()

    /// 三路兜底加载 RSA 私钥（结果缓存）：
    /// 1. PKCS#8 DER 直接 SecKeyCreateWithData；2. 剥掉 PKCS#8 外壳取内层 PKCS#1 DER 再试；
    /// 3. SecItemAdd 导入进钥匙串后取回。任一路成功即返回。
    static func rsaPrivateKey() -> SecKey? {
        keyCacheLock.lock()
        defer { keyCacheLock.unlock() }
        if let cached = cachedPrivateKey { return cached }
        guard let der = Data(base64Encoded: AnimerepSecrets.receiveKeyPKCS8Base64) else { return nil }
        let key = privateKeyFromDER(der)
            ?? pkcs1DER(fromPKCS8: der).flatMap { privateKeyFromDER($0) }
            ?? privateKeyViaKeychain(der)
        if let key { cachedPrivateKey = key }
        return key
    }

    private static func privateKeyFromDER(_ der: Data) -> SecKey? {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 2048,
        ]
        return SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil)
    }

    /// 从 PKCS#8 DER 里剥出内层 PKCS#1 RSAPrivateKey DER。
    /// PKCS#8 = SEQUENCE { INTEGER 0, SEQUENCE { OID rsaEncryption, NULL }, OCTET STRING <PKCS#1> }。
    static func pkcs1DER(fromPKCS8 der: Data) -> Data? {
        var offset = 0
        func readLength(_ data: Data, _ offset: inout Int) -> Int? {
            guard offset < data.count else { return nil }
            let first = Int(data[offset])
            offset += 1
            if first < 0x80 { return first }
            let count = first & 0x7F
            guard count > 0, count <= 4, offset + count <= data.count else { return nil }
            var length = 0
            for _ in 0..<count {
                length = (length << 8) | Int(data[offset])
                offset += 1
            }
            return length
        }
        func readTLV(_ data: Data, _ offset: inout Int) -> (tag: UInt8, content: Data)? {
            guard offset < data.count else { return nil }
            let tag = data[offset]
            offset += 1
            guard let length = readLength(data, &offset),
                offset + length <= data.count
            else { return nil }
            let content = data.subdata(in: offset..<(offset + length))
            offset += length
            return (tag, content)
        }
        guard let outer = readTLV(der, &offset), outer.tag == 0x30 else { return nil }
        var inner = 0
        let innerData = outer.content
        guard let version = readTLV(innerData, &inner), version.tag == 0x02 else { return nil }
        guard let algorithm = readTLV(innerData, &inner), algorithm.tag == 0x30 else { return nil }
        guard let octetString = readTLV(innerData, &inner), octetString.tag == 0x04 else { return nil }
        return octetString.content
    }

    /// 经钥匙串导入 PKCS#8 私钥后取回 SecKey（同一 tag 已存在时直接复用）。
    private static func privateKeyViaKeychain(_ der: Data) -> SecKey? {
        let tag = Data("com.kun5201.animerep.receiveKey".utf8)
        let base: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
        ]
        var query = base
        query[kSecReturnRef as String] = true
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
            let item = item, CFGetTypeID(item) == SecKeyGetTypeID()
        {
            return (item as! SecKey)
        }
        var add = base
        add[kSecValueData as String] = der
        add[kSecReturnRef as String] = true
        var added: CFTypeRef?
        guard SecItemAdd(add as CFDictionary, &added) == errSecSuccess,
            let added = added, CFGetTypeID(added) == SecKeyGetTypeID()
        else { return nil }
        return (added as! SecKey)
    }

    static func rsaEncryptPKCS1(_ data: Data, with key: SecKey) -> Data? {
        SecKeyCreateEncryptedData(key, .rsaEncryptionPKCS1, data as CFData, nil) as Data?
    }

    static func rsaDecryptPKCS1(_ data: Data, with key: SecKey) -> Data? {
        SecKeyCreateDecryptedData(key, .rsaEncryptionPKCS1, data as CFData, nil) as Data?
    }

    // MARK: - apiEncrypt / apiDecrypt（与原版 Dart 实现同构）

    /// 随机 16 字符 R；AES-128-CBC(key=R, iv=reverse(R)) 加密明文；R 再用 send_key RSA 加密。
    /// 返回 "<rsa_b64>.<aes_b64>"。
    static func apiEncrypt(_ plaintext: String) -> String? {
        let alphabet = Array("AaBbCcDdEeFfGgHhIiJjKkLlMmNnOoPpQqRrSsTtUuVvWwXxYyZz1234567890")
        let r = String((0..<16).map { _ in alphabet[Int.random(in: 0..<alphabet.count)] })
        guard
            let aes = aesCBCEncrypt(
                key: Data(r.utf8), iv: Data(String(r.reversed()).utf8),
                plaintext: Data(plaintext.utf8)
            ),
            let pub = rsaPublicKey(),
            let rsa = rsaEncryptPKCS1(Data(r.utf8), with: pub)
        else { return nil }
        return rsa.base64EncodedString() + "." + aes.base64EncodedString()
    }

    /// 响应解密：receive_key 解出 R，再 AES-128-CBC 解密。失败时抛带步骤名的错，不再只返回 nil。
    static func apiDecrypt(_ payload: String) throws -> String {
        let parts = payload.split(separator: ".", maxSplits: 1)
        guard parts.count == 2,
            let rsaData = Data(base64Encoded: String(parts[0])),
            let aesData = Data(base64Encoded: String(parts[1]))
        else { throw CryptoError.invalidPayload }
        guard let priv = rsaPrivateKey() else { throw CryptoError.keyLoadFailed }
        guard let rData = rsaDecryptPKCS1(rsaData, with: priv) else { throw CryptoError.rsaDecryptFailed }
        guard let r = String(data: rData, encoding: .utf8) else { throw CryptoError.invalidUTF8 }
        guard let plain = aesCBCDecrypt(
            key: Data(r.utf8), iv: Data(String(r.reversed()).utf8),
            ciphertext: aesData
        ) else { throw CryptoError.aesDecryptFailed }
        guard let text = String(data: plain, encoding: .utf8) else { throw CryptoError.invalidUTF8 }
        return text
    }

    // MARK: - MD5 / 随机串

    static func md5Hex(_ string: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(string.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func randomAlphanumeric(length: Int) -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        return String((0..<length).map { _ in chars[Int.random(in: 0..<chars.count)] })
    }
}
