import CommonCrypto
import CryptoKit
import Foundation
import Security

/// 橘子（橘汁 TV v3.0.2.7，com.exxammpea.a1）私有接口客户端。
///
/// 从 ~/workspace/juzishipin/juzi_client.py 移植，签名流程与反编译结果一致：
/// 1. 密钥交换 POST /api/v5/find/app/zone（RSARequest，sign = 一级公钥 RSA
///    加密“毫秒时间戳 + 随机串”），回包 RSAPublic 五段按 fakePos=3 拼出二级公钥。
/// 2. 每请求 publicParams 头：sig = 二级公钥 RSA 加密“时间戳 + 随机串 + vApp”，
///    sig2/sig3 = AES-256-ECB(safeSecretKey，“时间戳 + 随机串”) base64 的前 8 / 其余。
/// 3. 搜索/详情/解析走 POST + SecureRequest 加密体：query 串 + 时间戳经
///    AES-256-ECB(safeCode) 加密，分两段放进 SecureRequest protobuf 里发。
///
/// safeCode 派生（ResponseDecodeManager.initSafeSecretKey）：
/// sig = MD5(签名证书 DER，大写) + "######" + SHA1(证书 DER，大写) + "~~~~~~"
///   + 包名 + ">>>+++" + versionCode；再经 MaxEncryptor 密钥链 AES 加密、Base64，
///   取前后 16 字符大写。证书取自官方 APK 内 META-INF/CERT.RSA 的 DER，
///   以 base64 嵌在这里、运行时算出 safeCode——**不硬编码 safeCode 本身**，
///   换签名证书就失效（这是橘子服务端的绑定，不是我们加的限制）。
/// safeSecretKey 同样不硬编码明文：只嵌密文，运行时经 MaxEncryptor 解密链解出。
///
/// 4K：自建4K-3（newxfyun）曾实测 3840x1632 HEVC 25fps 真 4K，
/// 但 2026-12-25 上海国内 IP 实测只回 xfy token、不再回直链，
/// 该线已停用（不解析、不进面板、不默认播）；NN蓝光（vod_1080）
/// 保留作 1080P 兜底/默认线。
/// 苹果 AVFoundation 全栈拒收 hev1，只能靠 VLC 软解（和动漫共和国 162 集
/// 4K 同一处理）。本文件只负责调接口拿播放地址，播放一律走 PlayerSession
/// 的直连模式（VLC），不用 AVPlayer、不走 /app/video/play、不拉弹幕、
/// 不上报服务端历史。
enum JuziSource {
    static let host = "https://gdsaj.hzhcbkj.cn"
    private static let vApp = "3027"
    private static let vName = "3.0.2.7"
    private static let pkg = "com.exxammpea.a1"
    private static let appName = "橘汁"

    /// 一级公钥（SPKI DER base64，classes.dex / RSARequest 用）。
    private static let firstLevelPublicBase64 =
        "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQCr8SzZhjYy+rsya1K09t8d2K50pWFoBkgUqMpKOiW+3IEVKd4eTdvg9RSOjQ82kypL6R9BnsmrS1V8s4PVDwjQbUtYhTPPC9Hz16qY7rpD6m0d2vr09/UpWQ5uOy9PR0QTrsioveZ+DIe9jc3C+zBCu/kZSY/R8stwJoiitki3gwIDAQAB"
    /// MaxEncryptor 静态密钥（classes.dex，Lcom/maxapp/tv/utils/MaxEncryptor）。
    private static let key1 = "AWSS@E"
    private static let key2 = "11GK2w"
    private static let key3 = "e32144"
    private static let key4 = "AAA112"
    private static let key5 = "LO&hil"
    private static let key6 = "U*Yjgt"
    private static let maxEncryptKey = "UITB)F"
    private static let aesUtlA = "Md1khdaF"  // Lcom/hive/utils/encrypt/AESUtl;->a
    /// safeSecretKey 密文（ResponseDecodeManager.initSafeSecretKey 的入参）：
    /// 经 getDecryptInfo 解出明文（与 app.config.aeskey 一致），明文不写进代码。
    private static let safeSecretKeyCipher =
        "YT7MFs7DrSmwAwmTKbAK47GUyZpcPaaBswKoP9ex7XMCz8trus8GdDpBt80GqAk2"
    private static let fakePos = 3

    /// 官方 APK 签名证书 DER（META-INF/CERT.RSA 里的 PKCS#7 解出的 X.509 证书，
    /// base64）。只嵌证书本身；safeCode 每次运行时从它算出来。
    private static let certDERBase64 =
        "MIIDJDCCAgygAwIBAgIKWU0AAAAAALCI5TANBgkqhkiG9w0BAQsFADAfMQsw" +
        "CQYDVQQGEwJDTjEQMA4GA1UEAwwHeGluY3VuejAgFw0yNTA1MTUxNzIwMTRa" +
        "GA8yMDUwMDUxNjE3MjAxNFowHzELMAkGA1UEBhMCQ04xEDAOBgNVBAMMB3hp" +
        "bmN1bnowggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQCRmjvXu7qq" +
        "aJJ6rpDFRu3gw9gMZ7OTwx4weZRpTPKNV3ipmf8xx6XslWt9jzBflah5Bu+u" +
        "XcayksrKdJEtrux6LQJ+/H+B8fyE65TzypqmOTSMGRgTGS3XNAwQKfZLM+Ok" +
        "tUmLp6SSXGu1zLBsEgJrmEOM4i7pPZAq/lhGahK6XWst85Pt+wx9xRuQJUgR" +
        "uDJMKx0+9XzGW4K64i2QWjQdi+Dw7IHchLC+25hzUMyq+bSIDXexJqVBILN6" +
        "eDUfNy18xJFyuqZ+AbEoVxuj2y5bKSklLp3boLFB6WYVRwerVVyRkRTrXWBI" +
        "sjNVHN0Q7iyNU5GnRjVgp3dG1jx8h4FxAgMBAAGjYDBeMAwGA1UdEwEB/wQC" +
        "MAAwHwYDVR0jBBgwFoAUwNOlDWp0f/uGQ0vcpNnSn7Mp7agwHQYDVR0OBBYE" +
        "FMDTpQ1qdH/7hkNL3KTZ0p+zKe2oMA4GA1UdDwEB/wQEAwIHgDANBgkqhkiG" +
        "9w0BAQsFAAOCAQEAP9vnl5mqGVBrlJc7VQ56cqlNtNK4SPC45qGYxSfayzku" +
        "A4GRhIVRdtkS7c9ZT64v78+mMy0GEDZFTccfdNkGkyQCjPlTtlmZPahZQ2nd" +
        "LpMZSEWpG+PNn+1QJg3pDWjjaClRFXBTF1xkdU6otLxDZ292UglhWvNJ4faP" +
        "k2VUOQT1+d5IoWhRt9+Ah/vcDwYtYHxKmzkyJbgFo+1UA08QHofeqyHqBsSm" +
        "OB47LVvp7JHcbb7AZGaRYIKdVUJ3/q5CVnDrMDz1uqe3jIXu33budZ3WI8PP" +
        "j7Qrkmuamj6k5zCBKS4fXF3lpL82e81yY3ROSW8WqMZxwO+iy5hTKQ6RDw=="

    /// 已停用线路：4K-3 只回 token 不回直链（2026-12-25 实测）。
    static let disabledSources: Set<String> = ["newxfyun"]

    /// 默认优先的线路：NN蓝光（1080P，保留兜底）→ 神话蓝光
    /// → OO蓝光 → 自建4K-4（~500MB 的 MP4 文件）→ 自营蓝光-1。
    /// 4K-3 已停用不在表里。zijianm3u8 / PAN1 / PAN2 / pylg
    /// 解析回的不是 URL（不透明 token 或腾讯 vid），不在候选里。
    static let preferredLineOrder = ["vod_1080", "qsvip", "zy1080_01", "tocyyds", "KZNB"]

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    // MARK: - 内存缓存（二级公钥 / safeCode / safeSecretKey / 详情）

    private static let cacheLock = NSLock()
    private static var cachedSecondLevelPub: String?
    private static var cachedSafeCode: String?
    private static var cachedSafeSecretKey: String?
    private static var cachedDetails: [Int: JuziDetail] = [:]

    static func clearCache() {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        cachedSecondLevelPub = nil
        cachedSafeCode = nil
        cachedSafeSecretKey = nil
        cachedDetails = [:]
    }

    // MARK: - 基础工具（与 Python 客户端同构）

    private static let charset = Array("1234567890ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")

    /// NetSecurityParamsHelper.d(n)：n-1 个不重复字符 + "="。
    private static func randStr(_ n: Int) -> String {
        var out: [Character] = []
        while out.count < n - 1 {
            let c = charset[Int.random(in: 0..<charset.count)]
            if !out.contains(c) { out.append(c) }
        }
        out.append("=")
        return String(out)
    }

    /// Java Uri.encode：只留字母数字与 _-!.~'()*，其余按 UTF-8 字节 %XX（大写）。
    private static func uriEncode(_ string: String) -> String {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-!.~'()*")
        var result = ""
        for byte in string.utf8 {
            let scalar = Unicode.Scalar(byte)
            if allowed.contains(Character(scalar)) {
                result.append(Character(scalar))
            } else {
                result += String(format: "%%%02X", byte)
            }
        }
        return result
    }

    /// Java URLEncoder.encode（quote_plus）：只留字母数字与 _.-~，空格变 "+"。
    private static func quotePlus(_ string: String) -> String {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-~")
        var result = ""
        for byte in string.utf8 {
            let scalar = Unicode.Scalar(byte)
            if byte == 0x20 {
                result += "+"
            } else if allowed.contains(Character(scalar)) {
                result.append(Character(scalar))
            } else {
                result += String(format: "%%%02X", byte)
            }
        }
        return result
    }

    private static func md5HexUpper(_ data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02X", $0) }.joined()
    }

    private static func sha1HexUpper(_ data: Data) -> String {
        Insecure.SHA1.hash(data: data).map { String(format: "%02X", $0) }.joined()
    }

    // MARK: - AES-256-ECB（CommonCrypto；CryptoKit 没有 ECB）

    private static func aesECB(
        operation: CCOperation, key: String, data: Data
    ) -> Data? {
        let keyData = Data(key.utf8)
        guard keyData.count == 32 else { return nil }
        var out = Data(count: data.count + kCCBlockSizeAES128)
        let outCapacity = out.count
        var outLength = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { dataPtr in
                keyData.withUnsafeBytes { keyPtr in
                    CCCrypt(
                        operation,
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding | kCCOptionECBMode),
                        keyPtr.baseAddress, keyData.count,
                        nil,
                        dataPtr.baseAddress, data.count,
                        outPtr.baseAddress, outCapacity,
                        &outLength
                    )
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = outLength
        return out
    }

    /// AESUtl.e：AES-256-ECB + PKCS7，明文 UTF-8，结果 base64。
    private static func aesEncryptB64(key: String, plaintext: String) -> String? {
        guard let encrypted = aesECB(
            operation: CCOperation(kCCEncrypt), key: key,
            data: Data(plaintext.utf8)
        ) else { return nil }
        return encrypted.base64EncodedString()
    }

    /// AESUtl.c/b：base64 解码后 AES-256-ECB 解密，结果 UTF-8 文本。
    private static func aesDecryptB64(key: String, b64: String) -> Data? {
        guard let cipher = Data(base64Encoded: b64) else { return nil }
        return aesECB(operation: CCOperation(kCCDecrypt), key: key, data: cipher)
    }

    // MARK: - RSA PKCS#1 v1.5（Security；密钥是 1024 位 SPKI DER）

    private static func rsaPublicKey(fromBase64 base64: String) -> SecKey? {
        guard let der = Data(base64Encoded: base64) else { return nil }
        let withSize: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: 1024,
        ]
        if let key = SecKeyCreateWithData(der as CFData, withSize as CFDictionary, nil) {
            return key
        }
        let noSize: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        return SecKeyCreateWithData(der as CFData, noSize as CFDictionary, nil)
    }

    private static func rsaEncryptB64(publicBase64: String, plaintext: String) -> String? {
        guard let key = rsaPublicKey(fromBase64: publicBase64),
            let encrypted = SecKeyCreateEncryptedData(
                key, .rsaEncryptionPKCS1, Data(plaintext.utf8) as CFData, nil
            ) as Data?
        else { return nil }
        return encrypted.base64EncodedString()
    }

    // MARK: - MaxEncryptor 解密链 / safeSecretKey / safeCode（运行时派生）

    /// MaxEncryptor.getDecryptInfo：四层密钥置换最终等价于
    /// key = KEY1+KEY4+KEY6+MAX_ENCRYPTKEY+AESUtl.a，AES-256-ECB 解密。
    private static func maxDecryptInfo(_ ciphertext: String) -> String? {
        let key = key1 + key4 + key6 + maxEncryptKey + aesUtlA
        guard let plain = aesDecryptB64(key: key, b64: ciphertext) else { return nil }
        return String(data: plain, encoding: .utf8)
    }

    /// safeSecretKey：密文运行时解密（明文不写进代码），结果缓存。
    static func safeSecretKey() throws -> String {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached = cachedSafeSecretKey { return cached }
        guard let key = maxDecryptInfo(safeSecretKeyCipher) else {
            throw JuziError.cryptoFailed
        }
        cachedSafeSecretKey = key
        return key
    }

    /// safeCode：从签名证书 DER 现算（ResponseDecodeManager.initSafeSecretKey）：
    /// sig = MD5(证书) + "######" + SHA1(证书) + "~~~~~~" + 包名 + ">>>+++" + 3027；
    /// aeskey_final = KEY2+KEY3+KEY5+MAX_ENCRYPTKEY+AESUtl.a；
    /// enc = AES(signature) 的 base64 再 base64，取前后 16 字符大写。
    static func safeCode() throws -> String {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached = cachedSafeCode { return cached }
        guard let der = Data(base64Encoded: certDERBase64) else {
            throw JuziError.certLoadFailed
        }
        let sig = md5HexUpper(der) + "######" + sha1HexUpper(der)
            + "~~~~~~" + pkg + ">>>+++" + vApp
        let aeskeyFinal = key2 + key3 + key5 + maxEncryptKey + aesUtlA
        guard let enc = aesEncryptB64(key: aeskeyFinal, plaintext: sig) else {
            throw JuziError.cryptoFailed
        }
        let b64 = Data(enc.utf8).base64EncodedString()
        guard b64.count >= 32 else { throw JuziError.cryptoFailed }
        let code = String(b64.prefix(16)).uppercased()
            + String(b64.suffix(16)).uppercased()
        cachedSafeCode = code
        return code
    }

    // MARK: - publicParams 头

    private static func publicParams(secondLevelPub: String?) throws -> String {
        var params: [String: Any] = [
            "plat": uriEncode("tv"),
            "vOs": uriEncode("11"),
            "_vOsCode": uriEncode("30"),
            "vApp": uriEncode(vApp),
            "vName": uriEncode(vName),
            "pkg": uriEncode(pkg),
            "appName": uriEncode(appName),
            "mac": uriEncode("02:00:00:00:00:00"),
            "model": uriEncode("AFTKA"),
            "brand": uriEncode("Amazon"),
            "facturer": uriEncode("Amazon"),
            "udid": uriEncode("a1b2c3d4e5f60718293a4b5c6d7e8f90"),
            "uuid": uriEncode("123e4567-e89b-12d3-a456-426614174000"),
            "chid": uriEncode("1001"),
            "androidID": uriEncode("a1b2c3d4e5f60718"),
            "resolution": uriEncode("1920x1080"),
            "density": uriEncode("1.5"),
            "dpi": uriEncode("240"),
            "net": uriEncode("wifi"),
            "carrier": uriEncode(""),
            "cpu": uriEncode("arm64-v8a"),
            "abid": uriEncode("arm64-v8a"),
            "cpuId": uriEncode(""),
            "device": uriEncode("0"),
            "lang": uriEncode("zh"),
            "country": uriEncode("CN"),
            "test_timestamp": Int(Date().timeIntervalSince1970 * 1000),
            "young": 0,
        ]
        if let secondLevelPub {
            let ts = Int(Date().timeIntervalSince1970 * 1000)
            let r = randStr(16)
            guard let sig = rsaEncryptB64(
                publicBase64: secondLevelPub, plaintext: "\(ts)\(r)\(vApp)"
            ) else { throw JuziError.cryptoFailed }
            let secret = try safeSecretKey()
            guard let aes = aesEncryptB64(key: secret, plaintext: "\(ts)\(r)") else {
                throw JuziError.cryptoFailed
            }
            params["timestamp"] = ts
            params["random_str"] = r
            params["sig"] = sig
            params["sig2"] = String(aes.prefix(8))
            params["sig3"] = String(aes.dropFirst(8))
        }
        let data = try JSONSerialization.data(withJSONObject: params, options: [])
        guard let json = String(data: data, encoding: .utf8) else {
            throw JuziError.cryptoFailed
        }
        return json
    }

    // MARK: - 极简 protobuf 编解码（只够 ApiResult / RSARequest / SecureRequest 用）

    private enum PBValue {
        case int(UInt64)
        case bytes(Data)
    }

    private static func pbVarint(_ value: UInt64) -> Data {
        var data = Data()
        var v = value
        while true {
            let b = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 {
                data.append(b | 0x80)
            } else {
                data.append(b)
                return data
            }
        }
    }

    private static func pbTag(field: Int, wireType: Int) -> Data {
        pbVarint(UInt64((field << 3) | wireType))
    }

    private static func pbBytesField(_ field: Int, _ data: Data) -> Data {
        var out = pbTag(field: field, wireType: 2)
        out.append(pbVarint(UInt64(data.count)))
        out.append(data)
        return out
    }

    private static func pbBytesField(_ field: Int, _ string: String) -> Data {
        pbBytesField(field, Data(string.utf8))
    }

    private static func pbVarintField(_ field: Int, _ value: UInt64) -> Data {
        var out = pbTag(field: field, wireType: 0)
        out.append(pbVarint(value))
        return out
    }

    private static func pbParse(_ data: Data) -> [Int: [PBValue]] {
        var out: [Int: [PBValue]] = [:]
        var index = 0
        func readVarint() -> UInt64? {
            var shift = 0
            var value: UInt64 = 0
            while index < data.count {
                let b = data[index]
                index += 1
                value |= UInt64(b & 0x7F) << shift
                shift += 7
                if b < 0x80 { return value }
            }
            return nil
        }
        while index < data.count {
            guard let tag = readVarint() else { break }
            let field = Int(tag >> 3)
            let wireType = Int(tag & 7)
            switch wireType {
            case 0:
                guard let v = readVarint() else { return out }
                out[field, default: []].append(.int(v))
            case 2:
                guard let length = readVarint(),
                    index + Int(length) <= data.count
                else { return out }
                let bytes = data.subdata(in: index..<(index + Int(length)))
                index += Int(length)
                out[field, default: []].append(.bytes(bytes))
            case 5:
                guard index + 4 <= data.count else { return out }
                out[field, default: []].append(.bytes(data.subdata(in: index..<(index + 4))))
                index += 4
            case 1:
                guard index + 8 <= data.count else { return out }
                out[field, default: []].append(.bytes(data.subdata(in: index..<(index + 8))))
                index += 8
            default:
                return out
            }
        }
        return out
    }

    private static func pbInt(_ message: [Int: [PBValue]], _ field: Int) -> Int? {
        guard let value = message[field]?.first else { return nil }
        if case let .int(v) = value { return Int(v) }
        return nil
    }

    private static func pbString(_ message: [Int: [PBValue]], _ field: Int) -> String? {
        guard let value = message[field]?.first else { return nil }
        if case let .bytes(data) = value {
            return String(data: data, encoding: .utf8)
        }
        return nil
    }

    private static func pbBytes(_ message: [Int: [PBValue]], _ field: Int) -> Data? {
        guard let value = message[field]?.first else { return nil }
        if case let .bytes(data) = value { return data }
        return nil
    }

    private static func pbMessages(_ message: [Int: [PBValue]], _ field: Int) -> [[Int: [PBValue]]] {
        guard let values = message[field] else { return [] }
        return values.compactMap { value in
            guard case let .bytes(data) = value else { return nil }
            return pbParse(data)
        }
    }

    // MARK: - 通用请求

    private static func postProto(
        path: String, body: Data, secondLevelPub: String?
    ) async throws -> (status: Int, data: Data) {
        var request = URLRequest(
            url: URL(string: host + path)!,
            cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue(try publicParams(secondLevelPub: secondLevelPub), forHTTPHeaderField: "publicParams")
        request.setValue("application/x-protobuf", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw JuziError.invalidResponse
            }
            return (http.statusCode, data)
        } catch let error as JuziError {
            throw error
        } catch {
            throw JuziError.network(error)
        }
    }

    /// ApiResult 解析：field 1 = code，field 2 = msg，field 3 = data。
    private static func apiResult(from data: Data) throws -> (code: Int, message: String, payload: Data?) {
        let message = pbParse(data)
        guard let code = pbInt(message, 1) else { throw JuziError.invalidResponse }
        return (
            code,
            pbString(message, 2) ?? "",
            pbBytes(message, 3)
        )
    }

    /// ResponseDecodeManager.decodeResponseData：data 是 base64 文本的 UTF-8，
    /// 先 safeCode 解、再 safeSecretKey 解，最后按 protobuf 解析。
    private static func decodeResponseData(_ data: Data) -> [Int: [PBValue]]? {
        guard let txt = String(data: data, encoding: .utf8),
            let code = try? safeCode(),
            let step1 = aesDecryptB64(key: code, b64: txt),
            let step1Str = String(data: step1, encoding: .utf8),
            let secret = try? safeSecretKey(),
            let step2 = aesDecryptB64(key: secret, b64: step1Str)
        else { return nil }
        return pbParse(step2)
    }

    private static func parseDataMessage(_ data: Data) -> [Int: [PBValue]]? {
        let message = pbParse(data)
        if !message.isEmpty { return message }
        return decodeResponseData(data)
    }

    // MARK: - 密钥交换

    /// POST /api/v5/find/app/zone，返回二级公钥（内存缓存）。
    /// 失败抛错，不静默用旧值。
    static func secondLevelPublicKey() async throws -> String {
        cacheLock.lock()
        let cached = cachedSecondLevelPub
        cacheLock.unlock()
        if let cached { return cached }
        let ts = Int(Date().timeIntervalSince1970 * 1000)
        let r = randStr(16)
        guard let sign = rsaEncryptB64(
            publicBase64: firstLevelPublicBase64, plaintext: "\(ts)\(r)"
        ) else { throw JuziError.cryptoFailed }
        var body = Data()
        body.append(pbVarintField(1, UInt64(ts)))
        body.append(pbBytesField(2, sign))
        body.append(pbBytesField(3, randStr(16)))
        body.append(pbBytesField(4, r))
        body.append(pbBytesField(5, randStr(16)))
        let (status, raw) = try await postProto(
            path: "/api/v5/find/app/zone", body: body, secondLevelPub: nil)
        guard (200..<300).contains(status) else { throw JuziError.invalidResponse }
        let result = try apiResult(from: raw)
        guard result.code == 200, let payload = result.payload else {
            throw JuziError.api(code: result.code, message: result.message)
        }
        let rsaPub = pbParse(payload)
        var parts: [String] = []
        for field in 1...5 {
            parts.append(pbString(rsaPub, field) ?? "")
        }
        // fakePos=3：跳过第 3 段，拼其余四段。
        let second = parts[0] + parts[1] + parts[3] + parts[4]
        guard !second.isEmpty, rsaPublicKey(fromBase64: second) != nil else {
            throw JuziError.keyExchangeFailed
        }
        cacheLock.lock()
        cachedSecondLevelPub = second
        cacheLock.unlock()
        return second
    }

    private static func refreshKeyExchange() {
        cacheLock.lock()
        cachedSecondLevelPub = nil
        cacheLock.unlock()
    }

    // MARK: - SecureRequest

    /// NetSecurityParamsHelper.h：ts + 8 位 random_str + 20 位 aes_fakestr；
    /// enc = AES(safeCode, query + ts)；combined = random_str + enc；
    /// aes_encrypt1 取前 20 位、aes_encrypt2 取剩余。
    private static func secureRequestBody(query: String) throws -> Data {
        let ts = Int(Date().timeIntervalSince1970 * 1000)
        let r = randStr(8)
        let fake = randStr(20)
        let code = try safeCode()
        guard let enc = aesEncryptB64(key: code, plaintext: query + "\(ts)") else {
            throw JuziError.cryptoFailed
        }
        let combined = r + enc
        var body = Data()
        body.append(pbBytesField(1, String(combined.prefix(20))))
        body.append(pbBytesField(2, String(combined.dropFirst(20))))
        body.append(pbBytesField(3, fake))
        body.append(pbVarintField(4, UInt64(ts)))
        body.append(pbBytesField(5, r))
        return body
    }

    /// POST SecureRequest 到 /api/proto/v5/*，返回 ApiResult 的 data 消息。
    /// code 100001（时间戳过期）时重跑一次密钥交换再试一次；
    /// 网络失败时换新时间戳重试最多 3 次（服务端有时会中途断连）。
    private static func securePost(path: String, query: String) async throws -> [Int: [PBValue]] {
        let second = try await secondLevelPublicKey()
        var lastError: Error?
        for attempt in 0..<3 {
            do {
                let body = try secureRequestBody(query: query)
                var request = URLRequest(
                    url: URL(string: host + path)!,
                    cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
                request.httpMethod = "POST"
                request.setValue(try publicParams(secondLevelPub: second), forHTTPHeaderField: "publicParams")
                request.setValue("application/x-protobuf", forHTTPHeaderField: "Content-Type")
                request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                request.setValue("close", forHTTPHeaderField: "Connection")
                request.httpBody = body
                let (raw, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse,
                    (200..<300).contains(http.statusCode)
                else { throw JuziError.invalidResponse }
                let result = try apiResult(from: raw)
                if result.code == 100001 {
                    // 时间戳过期：二级公钥可能已换，重跑密钥交换再试一次。
                    refreshKeyExchange()
                    let retrySecond = try await secondLevelPublicKey()
                    let retryBody = try secureRequestBody(query: query)
                    var retry = URLRequest(
                        url: URL(string: host + path)!,
                        cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
                    retry.httpMethod = "POST"
                    retry.setValue(try publicParams(secondLevelPub: retrySecond), forHTTPHeaderField: "publicParams")
                    retry.setValue("application/x-protobuf", forHTTPHeaderField: "Content-Type")
                    retry.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                    retry.setValue("close", forHTTPHeaderField: "Connection")
                    retry.httpBody = retryBody
                    let (retryRaw, retryResponse) = try await session.data(for: retry)
                    guard let retryHTTP = retryResponse as? HTTPURLResponse,
                        (200..<300).contains(retryHTTP.statusCode)
                    else { throw JuziError.invalidResponse }
                    let retryResult = try apiResult(from: retryRaw)
                    guard retryResult.code == 200, let payload = retryResult.payload,
                        let message = parseDataMessage(payload)
                    else {
                        throw JuziError.api(code: retryResult.code, message: retryResult.message)
                    }
                    return message
                }
                guard result.code == 200, let payload = result.payload,
                    let message = parseDataMessage(payload)
                else {
                    throw JuziError.api(code: result.code, message: result.message)
                }
                return message
            } catch let error as JuziError {
                // 业务错（code 非 200 / 100001 已处理）不重试，直接抛。
                throw error
            } catch {
                lastError = error
                if attempt < 2 {
                    try? await Task.sleep(nanoseconds: UInt64(5 * (attempt + 1)) * 1_000_000_000)
                    continue
                }
            }
        }
        throw JuziError.network(lastError ?? JuziError.invalidResponse)
    }

    // MARK: - 搜索

    /// 搜索：query = searchKeys=关键词&page=页&pagesize=24（LinkedHashMap 顺序，
    /// 关键词不做 URL 编码，直接拼进 query 串再整体 AES 加密）。
    static func search(keyword: String, page: Int = 1) async throws -> (total: Int, items: [JuziVideo]) {
        let key = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return (0, []) }
        let query = "searchKeys=\(key)&page=\(page)&pagesize=24"
        let message = try await securePost(path: "/api/proto/v5/drama/search", query: query)
        let total = pbInt(message, 16) ?? 0
        let items = pbMessages(message, 1).compactMap { bean -> JuziVideo? in
            guard let id = pbInt(bean, 3),
                let name = pbString(bean, 5), !name.isEmpty
            else { return nil }
            // 封面在字段 2 里，是嵌套消息：先内层解析再取字段 2 的干净 URL。
            // 直接把原始串当 URL 会带上 0x12 长度前缀，URL(string:) 建不出来。
            var cover: String?
            if let coverBytes = pbBytes(bean, 2) {
                cover = pbString(pbParse(coverBytes), 2)
            }
            return JuziVideo(
                dramaId: id,
                name: name,
                area: pbString(bean, 1),
                year: pbInt(bean, 14),
                remark: pbString(bean, 13),
                actor: pbString(bean, 12),
                director: pbString(bean, 7),
                brief: pbString(bean, 4),
                cover: cover,
                cateType: pbInt(bean, 9))
        }
        return (total, items)
    }

    // MARK: - 分类列表

    /// 分类浏览：POST /api/proto/v5/drama/category，query = page=页&pagesize=20。
    /// 不带分类参数时服务端回全部片子的分页（total 约 28 万），
    /// 每条与搜索结果同一形状（含封面字段 2、分类字段 9）。
    static func categoryList(page: Int = 1) async throws -> (total: Int, items: [JuziVideo]) {
        let query = "page=\(page)&pagesize=20"
        let message = try await securePost(path: "/api/proto/v5/drama/category", query: query)
        let total = pbInt(message, 16) ?? 0
        let items = pbMessages(message, 1).compactMap { bean -> JuziVideo? in
            guard let id = pbInt(bean, 3),
                let name = pbString(bean, 5), !name.isEmpty
            else { return nil }
            var cover: String?
            if let coverBytes = pbBytes(bean, 2),
                let url = pbString(pbParse(coverBytes), 2)
            {
                cover = url
            }
            return JuziVideo(
                dramaId: id,
                name: name,
                area: pbString(bean, 1),
                year: pbInt(bean, 14),
                remark: pbString(bean, 13),
                actor: pbString(bean, 12),
                director: pbString(bean, 7),
                brief: pbString(bean, 4),
                cover: cover,
                cateType: pbInt(bean, 9))
        }
        return (total, items)
    }

    /// 某分类的列表：服务端分类接口不接受分类参数，只回全部片子的分页，
    /// 这里按服务端给的分类字段（cateType）本地过滤：
    /// 电影 = 20，电视剧 = 21（实测：电影、电视剧、动漫、短剧分别为
    /// 20、21、23、24）。从 startingAt 页开始拉，最多拉 5 页，
    /// 凑够 20 条就停，返回（本页条目，下次接着拉的服务端页码）。
    static func categoryVideos(
        for category: LibreTVCategory, startingAt serverPage: Int, want: Int = 20
    ) async throws -> (items: [JuziVideo], nextServerPage: Int) {
        let wanted = category == .movie ? 20 : 21
        var collected: [JuziVideo] = []
        var seen = Set<Int>()
        var page = max(1, serverPage)
        let lastPage = page + 4
        while collected.count < want, page <= lastPage {
            let (_, items) = try await categoryList(page: page)
            if items.isEmpty { break }
            for item in items where item.cateType == wanted {
                if seen.insert(item.dramaId).inserted {
                    collected.append(item)
                }
            }
            page += 1
        }
        return (Array(collected.prefix(want)), page)
    }

    /// Netflix 目录：没有分类字段可过滤（电影=20、电视剧=21 里没有 Netflix），
    /// 按关键词 “Netflix”搜，电影和电视剧都在里面。实测 total 33：
    /// 怪奇物语、王国、纸牌屋、赛博朋克边缘跑手等都在；但源站自己的标签
    /// 不全（比如鱿鱼游戏就没有 Netflix 标签），搜不到的只能按片名搜，
    /// 这里不编假数据、不写死片单。
    /// 返回（本页条目，有没有下一页）：搜索接口 pagesize 是 24。
    static func netflixVideos(page: Int) async throws -> (items: [JuziVideo], hasMore: Bool) {
        let (total, items) = try await search(keyword: "Netflix", page: max(1, page))
        var seen = Set<Int>()
        let unique = items.filter { seen.insert($0.dramaId).inserted }
        return (unique, page * 24 < total)
    }

    // MARK: - 详情

    /// 详情：query = id=剧集 id。响应约 300KB，服务端有时中途断连，
    /// securePost 的重试会换新时间戳重发。结果按剧集 id 缓存到内存。
    static func detail(dramaId: Int) async throws -> JuziDetail {
        cacheLock.lock()
        let cached = cachedDetails[dramaId]
        cacheLock.unlock()
        if let cached { return cached }
        let message = try await securePost(
            path: "/api/proto/v5/drama/getDetail", query: "id=\(dramaId)")
        let videos = pbMessages(message, 29).compactMap { raw -> JuziLineVideo? in
            guard let episode = pbInt(raw, 13),
                let source = pbString(raw, 9), !source.isEmpty,
                let path = pbString(raw, 4), !path.isEmpty
            else { return nil }
            return JuziLineVideo(
                episode: episode,
                title: pbString(raw, 2) ?? "\(episode)",
                source: source,
                sourceCN: pbString(raw, 10) ?? source,
                path: path,
                format: pbString(raw, 7) ?? "")
        }
        let detail = JuziDetail(
            dramaId: pbInt(message, 4) ?? dramaId,
            name: pbString(message, 9) ?? "",
            intro: pbString(message, 6),
            brief: pbString(message, 7),
            actor: pbString(message, 25),
            director: pbString(message, 12),
            remark: pbString(message, 26),
            year: pbInt(message, 18),
            isEnd: pbInt(message, 27) ?? 0,
            videos: videos)
        cacheLock.lock()
        cachedDetails[dramaId] = detail
        cacheLock.unlock()
        return detail
    }

    // MARK: - 解析

    /// 解析：query = vodPlayFrom=线路&playUrl=URL 编码后的分集 path。
    /// 回 play_url（直链 m3u8 / MP4 文件地址）；不是 URL 的 token/vid 直接返回 nil，
    /// 调用方按线路优先级换下一条，不把 token 当地址播。
    static func parse(source: String, path: String) async throws -> JuziParsed? {
        let query = "vodPlayFrom=" + source + "&playUrl=" + quotePlus(path)
        let message = try await securePost(path: "/api/proto/v5/videoUsableUrl", query: query)
        guard let playURL = pbString(message, 1), !playURL.isEmpty else { return nil }
        var headers: [String: String] = [:]
        for kv in pbMessages(message, 6) {
            if let k = pbString(kv, 1), let v = pbString(kv, 2) {
                headers[k] = v
            }
        }
        return JuziParsed(
            playURL: playURL,
            fitMode: pbInt(message, 2) ?? 0,
            timeout: pbInt(message, 4) ?? 0,
            headers: headers,
            message: pbString(message, 9) ?? "")
    }

    // MARK: - 选集解析（默认优先 4K-3，失败自动换线；token 过期重跑解析）

    /// 探活：解析出的地址在交给播放器之前先验证能不能拉到流。
    /// 先 HEAD（带解析返回的请求头），HEAD 拿不到时退回 Range GET
    /// 只取前 1KB。只接受 2xx 且 Content-Type 是 m3u8 / 视频的，
    /// 网页 HTML、403、404、断连一律不接受——解析成功不等于能播。
    /// 注意：有的站把 m3u8 的 Content-Type 标错（实测 4K-3 那条 HEAD
    /// 回 image/png，但 body 开头就是 #EXTM3U，是真能播的播放列表），
    /// 所以 HEAD 上类型不对时不要直接判死，退到 GET 再看 body：
    /// body 是播放列表 / MP4 / TS 才算活，HTML / 真图片才算死。
    static func probeURL(_ urlString: String, headers: [String: String]) async -> Bool {
        guard let url = sanitizedURL(urlString) else { return false }
        for method in ["HEAD", "GET"] {
            var request = URLRequest(
                url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
            request.httpMethod = method
            if method == "GET" {
                request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
            }
            for (key, value) in headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
            request.setValue(
                "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
                forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse,
                    (200..<300).contains(http.statusCode)
                else { continue }
                let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                if type.contains("mpegurl") || type.contains("video/")
                    || type.contains("octet-stream")
                {
                    return true
                }
                if type.isEmpty { return true }
                // 类型不对：HEAD 没 body，看不出名堂，退到 GET 再闻 body；
                // GET 有 body 了，按内容判（播放列表 / MP4 / TS 算活）。
                if method == "HEAD" { continue }
                return looksLikePlayableBody(data)
            } catch {
                continue
            }
        }
        return false
    }

    /// GET 到的 body 是不是能播的内容：m3u8 播放列表、MP4 文件头、TS 流
    /// 都算活；HTML 错误页、真 PNG 图片都算死。
    private static func looksLikePlayableBody(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        if data.starts(with: Data("#EXTM3U".utf8)) { return true }
        if let text = String(data: data.prefix(1024), encoding: .utf8),
            text.contains("#EXTINF")
        {
            return true
        }
        // MP4：4 字节长度后是 "ftyp"。
        if data.count >= 8, data[4...7].elementsEqual(Data("ftyp".utf8)) {
            return true
        }
        // MPEG-TS：以 0x47 同步字节开头（或前 1KB 里有成串的同步字节）。
        if data.first == 0x47 { return true }
        return false
    }

    /// 探活用 URL：地址里可能含中文等未编码字符（比如 B 蓝光的
    /// “…/第01集/index.m3u8”），URL(string:) 建不出来时用
    /// URLComponents 编一次 path 再建。
    private static func sanitizedURL(_ urlString: String) -> URL? {
        if let url = URL(string: urlString), url.scheme != nil, url.host != nil {
            return url
        }
        guard var components = URLComponents(string: urlString) else { return nil }
        components.percentEncodedPath = components.path
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? components.path
        return components.url
    }

    /// 某集按线路优先级逐条解析，直到拿到能拉到流的直链为止。
    /// excluding 是已试过且播不了的线路（解析失败、探活失败、播放失败都会
    /// 记进来），换线时不再试同一条。候选范围是该集全部线路：
    /// 先按默认顺序试，默认顺序里没有的线路再按详情顺序补上，
    /// 解析回 token / 非 URL 的跳过，不把 token 当地址播。
    /// 解析地址有时效，播之前现解析、不缓存 play_url。
    ///
    /// 探活只是参考，不是死刑（build 21，见《王国》）：
    /// 实测这几家 CDN 会按 IP 拦（zy1080_01 对本机出口 IP 直接回 403
    /// "the source ip is forbidden"，且播放地址里就签着请求方 IP；
    /// qsvip 从本机连 TLS 握手就超时），而同一条地址在用户手机上
    /// （国内移动网络、签着手机 IP）是能播的——橘子播放器就是这么
    /// 播起来的，它根本不预先探活，直接播。所以探活全灭时不要直接
    /// 回 nil，而是把按优先级排第一条解析出的 http 直链交出去，
    /// 让 VLC 试；真播不起来有 10 秒看门狗 + retryDirectLine 换线，
    /// 全部试完才报“没有可播的线路”。只有一条 http 直链都解析不
    /// 出来时才回 nil。
    /// 某集全部线路并行解析出的候选（按线路优先级排，枪版不进）。
    /// 只解析不探活：画质面板列档、resolveEpisode 选线都用它。
    static func resolveEpisodeCandidates(
        detail: JuziDetail, episode: Int,
        preferredLine: JuziLineChoice = .auto,
        excluding: Set<String> = []
    ) async -> [JuziResolved] {
        let lines = detail.videos.filter { $0.episode == episode }
        guard !lines.isEmpty else { return [] }
        var order = preferredLineOrder
        if case let .line(source) = preferredLine, !disabledSources.contains(source) {
            order.removeAll { $0 == source }
            order.insert(source, at: 0)
        }
        for line in lines where !order.contains(line.source) {
            order.append(line.source)
        }
        // 各线并行解析，收齐 http 直链候选（按 order 排好）。
        // 旧版逐条串行：2026-12-18 实测《仙逆》第1集 11 条线
        // 每条 3.6–11.7 秒、合计 96 秒才进入探活，4K-3 明明
        // 第一条 10 秒就解析好了也要等其余全解析完，用户体感
        // 就是长时间没 4K。并行后总耗时约等于最慢一条。
        let wanted: [(rank: Int, line: JuziLineVideo)] = order.enumerated().compactMap {
            rank, source in
            guard !excluding.contains(source),
                !disabledSources.contains(source),
                let line = lines.first(where: { $0.source == source }),
                // 枪版不过自动取片：线路名带枪版标记的跳过（v1.0.23）。
                !CamFilter.isCam(line.sourceCN)
            else { return nil }
            return (rank, line)
        }
        var collected: [(rank: Int, resolved: JuziResolved)] = []
        await withTaskGroup(of: (Int, JuziResolved)?.self) { group in
            for (rank, line) in wanted {
                group.addTask {
                    guard let parsed = try? await parse(source: line.source, path: line.path),
                        parsed.playURL.hasPrefix("http://")
                            || parsed.playURL.hasPrefix("https://")
                    else {
                        ladderLog("juzi candidate \(line.source) parse nil")
                        return nil
                    }
                    ladderLog("juzi candidate \(line.source) label=\(line.sourceCN) host=\(ladderHost(parsed.playURL))")
                    return (rank, JuziResolved(
                        url: parsed.playURL,
                        source: line.source,
                        sourceCN: line.sourceCN,
                        is4K: line.sourceCN.contains("4K"),
                        headers: parsed.headers))
                }
            }
            for await item in group {
                if let item { collected.append(item) }
            }
        }
        let candidates = collected.sorted { $0.rank < $1.rank }.map { $0.resolved }
        ladderLog("juzi candidates ep=\(episode) count=\(candidates.count) sources=\(candidates.map(\.source).joined(separator: ","))")
        return candidates
    }

    /// 只解析指定一条线（动漫 4K 升档 exclusive 用）：不解析其他线、
    /// 不被其他线的探活结果挤掉；探活只记日志不判死——CDN 按 IP
    /// 拦探活是常态（见 resolveEpisode 注释），解析出直链就交出去，
    /// 真播不了有看门狗/回落兜底。旧版动漫升档走 resolveEpisode
    /// 全线解析+探活，1080 线探活先过就把已解析的 4K 吞了。
    static func resolveLine(
        detail: JuziDetail, episode: Int, source: String
    ) async -> JuziResolved? {
        if disabledSources.contains(source) {
            ladderLog("juzi line \(source) ep=\(episode) disabled (token-only)")
            return nil
        }
        guard let line = detail.videos.first(where: {
            $0.episode == episode && $0.source == source
        }) else {
            ladderLog("juzi line \(source) ep=\(episode) not in detail")
            return nil
        }
        guard let parsed = try? await parse(source: line.source, path: line.path),
            parsed.playURL.hasPrefix("http://") || parsed.playURL.hasPrefix("https://")
        else {
            ladderLog("juzi line \(source) ep=\(episode) parse nil")
            return nil
        }
        let alive = await probeURL(parsed.playURL, headers: parsed.headers)
        ladderLog("juzi line \(source) ep=\(episode) probe=\(alive) host=\(ladderHost(parsed.playURL))")
        return JuziResolved(
            url: parsed.playURL,
            source: line.source,
            sourceCN: line.sourceCN,
            is4K: line.sourceCN.contains("4K"),
            headers: parsed.headers)
    }

    static func resolveEpisode(
        detail: JuziDetail, episode: Int,
        preferredLine: JuziLineChoice = .auto,
        excluding: Set<String> = []
    ) async -> JuziResolved? {
        let candidates = await resolveEpisodeCandidates(
            detail: detail, episode: episode,
            preferredLine: preferredLine, excluding: excluding)
        guard let top = candidates.first else { return nil }
        // 手动选线（用户在详情页明确选的线，停用线除外）：直接播它，
        // 探活失败也不让位——探活会被 CDN 按 IP 误杀（《王国》教训）。
        // 真播不起来有看门狗 + retryDirectLine 带着失败集合换线。
        if case let .line(source) = preferredLine,
           !disabledSources.contains(source) {
            ladderLog("juzi pick manual line \(top.source) ep=\(episode)")
            return top
        }
        // M2 回落漏一：自动模式只剩 4K 线时报错（回 nil，上层报
        // “没有可播的线路”），不自动播 4K——手动选线口径是默认
        // 能播线、不自动升档；旧版 only-4k 直接播等于默认抢 4K。
        if candidates.allSatisfy({ $0.is4K || $0.qualityLabel == "4K" }) {
            ladderLog("juzi only-4k auto reject ep=\(episode) sources=\(candidates.map(\.source).joined(separator: ","))")
            return nil
        }
        // 其余情况：并行探活，探活通过里优先级最高的先播；
        // 全灭也别判死，把第一条候选交出去让 VLC 试。
        let probeResults = await withTimeout(10) { () async -> [String: Bool] in
            var results: [String: Bool] = [:]
            await withTaskGroup(of: (String, Bool).self) { group in
                for candidate in candidates {
                    group.addTask {
                        (candidate.source,
                         await probeURL(candidate.url, headers: candidate.headers))
                    }
                }
                for await (source, alive) in group {
                    results[source] = alive
                }
            }
            return results
        } ?? [:]
        for candidate in candidates where !candidate.is4K && candidate.qualityLabel != "4K" {
            let alive = probeResults[candidate.source] ?? false
            ladderLog("juzi probe \(candidate.source) alive=\(alive)")
            if alive { return candidate }
        }
        guard let fallback = candidates.first(where: {
            !$0.is4K && $0.qualityLabel != "4K"
        }) else {
            ladderLog("juzi probe all dead, only-4k reject ep=\(episode)")
            return nil
        }
        ladderLog("juzi probe all dead, fallback \(fallback.source)")
        return fallback
    }

    /// 用缓存的详情（没有就先拉详情）解析某集；详情页切集、重播时调。
    static func resolveEpisodeURL(
        dramaId: Int, episode: Int,
        preferredLine: JuziLineChoice = .auto,
        excluding: Set<String> = []
    ) async -> JuziResolved? {
        guard let detail = try? await detail(dramaId: dramaId) else { return nil }
        return await resolveEpisode(detail: detail, episode: episode, preferredLine: preferredLine, excluding: excluding)
    }

    /// 集名 "第12集" → 12（详情页切集时把选中的集名转回集号）。
    static func episodeNumber(fromName name: String) -> Int? {
        let digits = name.filter(\.isNumber)
        return Int(digits)
    }

    /// 集号 → 集名（详情页选集网格用；0 集按数据原样叫“第0集”，不编名字）。
    static func episodeName(_ episode: Int) -> String {
        "第\(episode)集"
    }
}

// MARK: - 模型

/// 搜索/分类结果里的一部片子（drama id 是 Int）。
struct JuziVideo: Identifiable, Hashable {
    let dramaId: Int
    let name: String
    let area: String?
    let year: Int?
    let remark: String?
    let actor: String?
    let director: String?
    let brief: String?
    /// 封面：搜索结果字段 2（嵌套消息，内层字段 2 是干净 URL）。
    let cover: String?
    /// 服务端给的分类字段（字段 9）：电影 20、电视剧 21、动漫 23、短剧 24。
    let cateType: Int?

    var id: Int { dramaId }

    /// 转现有 LibreTVVideo（只为复用搜索结果卡与详情页跳转，
    /// provider 标 .juzi，详情页据此走另一套接口、不走 CMS）。
    func toLibreTVVideo() -> LibreTVVideo {
        LibreTVVideo(
            vodId: "\(dramaId)",
            name: name,
            pic: cover,
            year: year.map(String.init),
            area: area,
            typeName: nil,
            remarks: remark,
            provider: .juzi,
            cateType: cateType)
    }
}

/// 橘子详情：片子信息 + 全部线路的分集（每集多条线路）。
struct JuziDetail {
    let dramaId: Int
    let name: String
    let intro: String?
    let brief: String?
    let actor: String?
    let director: String?
    let remark: String?
    let year: Int?
    let isEnd: Int
    let videos: [JuziLineVideo]

    /// 去重后的集号（升序）。
    var episodes: [Int] {
        Array(Set(videos.map(\.episode))).sorted()
    }

    /// 某集的全部线路。
    func lines(for episode: Int) -> [JuziLineVideo] {
        videos.filter { $0.episode == episode }
    }
}

/// 详情里的一条线路分集：集号 + 线路 + 解析用的 path。
struct JuziLineVideo: Hashable {
    let episode: Int
    let title: String
    let source: String
    let sourceCN: String
    let path: String
    let format: String
}

/// 解析结果：播放地址 + 服务端建议的请求头。
struct JuziParsed {
    let playURL: String
    let fitMode: Int
    let timeout: Int
    let headers: [String: String]
    let message: String
}

/// 某集解析成功的线路：直链 + 线路名（详情页显示“正在播：…”用）。
struct JuziResolved {
    let url: String
    let source: String
    let sourceCN: String
    /// 是否 4K 线：只有 newxfyun（4K-3）第 1 集实测过 3840x1632，
    /// 其他集未验证；这里只标记线路身份，不宣称每集都是 4K。
    let is4K: Bool
    /// 解析返回的请求头（Referer/User-Agent 等）：播直链、拉清单
    /// 算时长时要带上，丢了会被 CDN 拒（v1.0.38 前解析完就扔了）。
    var headers: [String: String] = [:]

    /// 画质档位名（面板/自动升档判断用）：4K 线与梯子 4K rung 是
    /// “4K”，梯子已标好的档名原样，其余橘子线路按 1080P 档列。
    var qualityLabel: String {
        if is4K || sourceCN == "4K" { return "4K" }
        if sourceCN == "1080P" || sourceCN == "720P" || sourceCN == "枪版" {
            return sourceCN
        }
        return "1080P"
    }

    /// 界面显示的线路名：不带来源字样（“自建4K-3”→“4K-3”，
    /// “NN蓝光”→“蓝光”，其余线路名按服务端原样显示）。
    var displayLineName: String {
        JuziLineName.display(for: sourceCN) + (is4K ? " · 4K" : "")
    }
}

/// 线路名的界面显示：去掉来源相关的前缀/叫法，其余按原样。
enum JuziLineName {
    static func display(for sourceCN: String) -> String {
        if sourceCN.hasPrefix("自建") {
            return String(sourceCN.dropFirst("自建".count))
        }
        if sourceCN == "NN蓝光" { return "蓝光" }
        return sourceCN
    }
}

/// 详情页手动选线：自动（按默认顺序换线）或指定某条线先试。
enum JuziLineChoice: Hashable {
    case auto
    case line(String)

    var displayName: String {
        switch self {
        case .auto: return "自动"
        case let .line(source):
            switch source {
            case "newxfyun": return "4K-3"
            case "vod_1080": return "蓝光"
            default: return JuziLineName.display(for: source)
            }
        }
    }
}

enum JuziError: LocalizedError {
    case network(Error)
    case invalidResponse
    case api(code: Int, message: String)
    case keyExchangeFailed
    case certLoadFailed
    case cryptoFailed
    case noPlayableLine

    var errorDescription: String? {
        switch self {
        case .network(let error): return error.localizedDescription
        case .invalidResponse: return "影视源返回异常"
        case .api(let code, let message):
            return message.isEmpty ? "影视源返回异常（\(code)）" : message
        case .keyExchangeFailed: return "密钥交换失败"
        case .certLoadFailed: return "签名证书加载失败"
        case .cryptoFailed: return "签名计算失败"
        case .noPlayableLine: return "该集没有可播的线路，换条线路或稍后重试"
        }
    }
}
