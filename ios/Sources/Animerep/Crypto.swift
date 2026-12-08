import CommonCrypto
import CryptoKit
import Foundation
import Security

/// 加密工具：AES-CBC（CommonCrypto，CryptoKit 没有 CBC）、RSA PKCS#1 v1.5（Security）、MD5（CryptoKit）。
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

    static func rsaPrivateKey() -> SecKey? {
        guard let der = Data(base64Encoded: AnimerepSecrets.receiveKeyPKCS8Base64) else { return nil }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 2048,
        ]
        return SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil)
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

    /// 响应解密：receive_key 解出 R，再 AES-128-CBC 解密。
    static func apiDecrypt(_ payload: String) -> String? {
        let parts = payload.split(separator: ".", maxSplits: 1)
        guard parts.count == 2,
            let rsaData = Data(base64Encoded: String(parts[0])),
            let aesData = Data(base64Encoded: String(parts[1])),
            let priv = rsaPrivateKey(),
            let rData = rsaDecryptPKCS1(rsaData, with: priv),
            let r = String(data: rData, encoding: .utf8),
            let plain = aesCBCDecrypt(
                key: Data(r.utf8), iv: Data(String(r.reversed()).utf8),
                ciphertext: aesData
            ),
            let text = String(data: plain, encoding: .utf8)
        else { return nil }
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
