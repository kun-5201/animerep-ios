import Foundation

// 加密自测（CI 硬门槛，不过不发包）：
// 1. 用 Crypto.swift + AnimerepSecrets.swift 解一段 Python 客户端录好的真实加密搜索响应，
//    结果必须和预期 JSON 完全一致；
// 2. apiEncrypt 输出结构校验（两段 base64、RSA 段 256 字节、AES 段为 16 的倍数）。
//    不做加解密往返：send_key 与 receive_key 是两对不同的密钥，往返在协议上不成立。
// 用法：cryptotest <fixture> <expected>
guard CommandLine.arguments.count == 3 else {
    print("FAIL: usage: cryptotest <fixture> <expected>")
    exit(2)
}
let fixturePath = CommandLine.arguments[1]
let expectedPath = CommandLine.arguments[2]

let payload: String
let expected: String
do {
    payload = try String(contentsOfFile: fixturePath, encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    expected = try String(contentsOfFile: expectedPath, encoding: .utf8)
} catch {
    print("FAIL: cannot read fixture files: \(error)")
    exit(2)
}

do {
    let plain = try AnimerepCrypto.apiDecrypt(payload)
    guard plain == expected else {
        print("FAIL: decrypted JSON does not match expected")
        print("expected prefix: \(expected.prefix(200))")
        print("got prefix: \(plain.prefix(200))")
        exit(1)
    }
    print("PASS: recorded response decrypts to expected JSON (\(plain.count) chars)")
} catch {
    print("FAIL: apiDecrypt threw: \(error.localizedDescription)")
    exit(1)
}

let sample = "{\"hello\":\"world\",\"n\":42}"
// apiEncrypt 输出结构校验。注意：send_key 与 receive_key 是两对不同的 RSA 密钥
// （前者只加密请求、后者只解密响应；Python 已证实两者模数不同），所以
// apiEncrypt -> apiDecrypt 自身往返在协议上就不成立，不能这样测——
// 往返失败（响应解密失败/文本解码）是测试设计错了，不是 App 的 bug。
// 这里只校验结构：两段 base64、RSA 段 256 字节、AES 段为 16 的倍数且非空。
guard let enc = AnimerepCrypto.apiEncrypt(sample) else {
    print("FAIL: apiEncrypt returned nil")
    exit(1)
}
let encParts = enc.split(separator: ".")
guard encParts.count == 2,
    let rsaPart = Data(base64Encoded: String(encParts[0])),
    let aesPart = Data(base64Encoded: String(encParts[1])),
    rsaPart.count == 256, aesPart.count % 16 == 0, aesPart.count > 0
else {
    print("FAIL: apiEncrypt output malformed: \(enc.prefix(80))")
    exit(1)
}
print("PASS: apiEncrypt output well-formed (rsa 256 bytes, aes \(aesPart.count) bytes)")

// PKCS#8 剥壳：内层 PKCS#1 DER 必须能剥出来且以 SEQUENCE 开头
let pkcs8 = Data(base64Encoded: AnimerepSecrets.receiveKeyPKCS8Base64)!
guard let pkcs1 = AnimerepCrypto.pkcs1DER(fromPKCS8: pkcs8), pkcs1.first == 0x30 else {
    print("FAIL: PKCS#8 -> PKCS#1 unwrap failed")
    exit(1)
}
print("PASS: PKCS#8 unwrap yields PKCS#1 DER (\(pkcs1.count) bytes)")

print("ALL CRYPTO TESTS PASSED")
