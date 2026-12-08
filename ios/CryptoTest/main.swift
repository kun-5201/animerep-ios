import Foundation

// 加密自测（CI 硬门槛，不过不发包）：
// 1. 用 Crypto.swift + AnimerepSecrets.swift 解一段 Python 客户端录好的真实加密搜索响应，
//    结果必须和预期 JSON 完全一致；
// 2. apiEncrypt / apiDecrypt 自身往返一致。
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
// 逐项诊断 encrypt 链：哪一步返回 nil / 抛错就打印出来，不猜。
let sampleData = Data(sample.utf8)
let aesOK = AnimerepCrypto.aesCBCEncrypt(key: Data("0123456789abcdef".utf8), iv: Data("fedcba9876543210".utf8), plaintext: sampleData) != nil
print("diag: aesCBCEncrypt " + (aesOK ? "OK" : "nil"))
let pub = AnimerepCrypto.rsaPublicKey()
print("diag: rsaPublicKey " + (pub == nil ? "nil" : "OK"))
if let pub {
    let rsaOK = AnimerepCrypto.rsaEncryptPKCS1(Data("0123456789abcdef".utf8), with: pub) != nil
    print("diag: rsaEncryptPKCS1 " + (rsaOK ? "OK" : "nil"))
}
guard let enc = AnimerepCrypto.apiEncrypt(sample) else {
    print("FAIL: apiEncrypt returned nil")
    exit(1)
}
do {
    let dec = try AnimerepCrypto.apiDecrypt(enc)
    guard dec == sample else {
        print("FAIL: round-trip decrypted but differs")
        print("expected: \(sample)")
        print("got: \(dec)")
        exit(1)
    }
} catch {
    print("FAIL: apiDecrypt of round-trip threw: \(error.localizedDescription)")
    exit(1)
}
print("PASS: apiEncrypt/apiDecrypt round-trip")

// PKCS#8 剥壳：内层 PKCS#1 DER 必须能剥出来且以 SEQUENCE 开头
let pkcs8 = Data(base64Encoded: AnimerepSecrets.receiveKeyPKCS8Base64)!
guard let pkcs1 = AnimerepCrypto.pkcs1DER(fromPKCS8: pkcs8), pkcs1.first == 0x30 else {
    print("FAIL: PKCS#8 -> PKCS#1 unwrap failed")
    exit(1)
}
print("PASS: PKCS#8 unwrap yields PKCS#1 DER (\(pkcs1.count) bytes)")

print("ALL CRYPTO TESTS PASSED")
