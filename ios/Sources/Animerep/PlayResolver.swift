import Foundation

/// 播放解析：把 /app/video/play 返回的 {url: "new-<md5>", parse: Lua 脚本} 解析成真实直链。
/// 完整复现 Lua 脚本逻辑（见 ~/workspace/animerep-api/parse_xianni_ep1.lua）：
/// md5 经 AES 加密 + sign 参数 + X-Goepp 签名头 → GET jx 域名 → playAddr 再 AES 解密 → 拼接改写。
/// 脚本里的 key/域名/签名配置全部从返回的 parse 文本里现取，不硬编码。
enum PlayResolver {
    struct JXResponse: Decodable {
        let code: Int
        let msg: String?
        let data: JXData?
    }

    struct JXData: Decodable {
        let playAddr: [PlayAddr]?
    }

    struct PlayAddr: Decodable {
        let addr: String
        let m3u8FileDomain: String
        let desc: String?
        let title: String?
        let bitrate: Int?
        let width: Int?
        let height: Int?
        let vcodec: String?
    }

    private static func regexFirst(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
            match.numberOfRanges > 1,
            let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }

    static func resolve(source: PlaySource) async throws -> [ResolvedURL] {
        // 切集/离开时父任务取消：立刻抛 CancellationError，
        // 上层据世代号丢弃，不把旧集解析结果盖到新集/报错页。
        try Task.checkCancellation()
        let lua = source.parse
        guard let md5Key = regexFirst(#"MD5_AES_KEY\s*=\s*"([^"]+)""#, in: lua),
            let md5IV = regexFirst(#"MD5_AES_IV\s*=\s*"([^"]+)""#, in: lua),
            let apiEndpoint = regexFirst(#"API_ENDPOINT\s*=\s*"([^"]+)""#, in: lua),
            let authKey = regexFirst(#"API_AUTH_CONFIG\s*=\s*\{[^}]*?KEY\s*=\s*"([^"]+)""#, in: lua),
            let apiAuthKey = regexFirst(#"API_HEADER_AUTH\s*=\s*\{[^}]*?KEY\s*=\s*"([^"]+)""#, in: lua),
            let extraKey = regexFirst(#"EXTRA_KEY\s*=\s*"([^"]+)""#, in: lua),
            let probeKey = regexFirst(#"PROBE_KEY\s*=\s*"([^"]+)""#, in: lua),
            let checkKey = regexFirst(#"CHECK_KEY\s*=\s*"([^"]+)""#, in: lua),
            let authHeaderName = regexFirst(#"HEADER\s*=\s*"([^"]+)""#, in: lua),
            let extraHeaderName = regexFirst(#"EXTRA_HEADER\s*=\s*"([^"]+)""#, in: lua),
            let probeHeaderName = regexFirst(#"PROBE_HEADER\s*=\s*"([^"]+)""#, in: lua),
            let checkHeaderName = regexFirst(#"CHECK_HEADER\s*=\s*"([^"]+)""#, in: lua)
        else { throw APIError.invalidResponse }

        let md5Source: String
        if source.url.hasPrefix("new-") {
            md5Source = String(source.url.dropFirst(4))
        } else {
            md5Source = source.url
        }

        // encrypt_md5_id：随机 4 位前缀 + 反转 md5 + 2 位 guard，AES-128-CBC 加密后 base64。
        let prefix = String(format: "%04d", Int.random(in: 0...9999))
        let scrambled = Array(md5Source.lowercased().reversed())
        let guardStr = String(AnimerepCrypto.md5Hex("\(prefix):\(String(scrambled)):\(md5Key):\(md5IV)").prefix(2))
        var wrapped = scrambled
        wrapped.insert(contentsOf: Array(guardStr), at: min(16, wrapped.count))
        let dataToEncrypt = "\(prefix)-\(String(wrapped))"
        guard let encMd5Data = AnimerepCrypto.aesCBCEncrypt(
            key: Data(md5Key.utf8), iv: Data(md5IV.utf8),
            plaintext: Data(dataToEncrypt.utf8)
        ) else { throw APIError.invalidResponse }
        let encMd5 = encMd5Data.base64EncodedString()

        // generate_auth_params("/", 600, authKey)
        let now = Int(Date().timeIntervalSince1970)
        let expireAt = now + 600
        let rand = AnimerepCrypto.randomAlphanumeric(length: 16)
        let signDigest = AnimerepCrypto.md5Hex("/-\(expireAt)-\(rand)-0-\(authKey)")
        let signValue = "\(expireAt)-\(rand)-0-\(signDigest)"

        // build_client_header × 3
        func buildClientHeader(key: String, bind: [String], expireSeconds: Int?) -> String {
            let nonce = AnimerepCrypto.randomAlphanumeric(length: 20)
            var seed = ["/", encMd5, "sign=\(signValue)"]
            var exp: Int?
            if let expireSeconds {
                exp = Int(Date().timeIntervalSince1970) + expireSeconds
                seed.append(String(exp!))
            }
            seed.append(contentsOf: bind)
            seed.append(nonce)
            seed.append(key)
            let digest = AnimerepCrypto.md5Hex(seed.joined(separator: "|"))
            if let exp { return "v1:\(exp):\(nonce):\(digest)" }
            return "v1:\(nonce):\(digest)"
        }

        let clientAuth = buildClientHeader(key: apiAuthKey, bind: [], expireSeconds: 600)
        let clientExtra = buildClientHeader(key: extraKey, bind: [clientAuth], expireSeconds: nil)
        let clientCheck = buildClientHeader(key: checkKey, bind: [clientAuth, clientExtra], expireSeconds: nil)

        // GET jx 域名：base64 的 md5 参数要做 URL 编码。
        let baseURLString: String
        if let range = apiEndpoint.range(of: "?md5=") {
            baseURLString = String(apiEndpoint[..<range.lowerBound])
        } else {
            baseURLString = apiEndpoint
        }
        var components = URLComponents(string: baseURLString)
        components?.queryItems = [
            URLQueryItem(name: "md5", value: encMd5),
            URLQueryItem(name: "sign", value: signValue),
        ]
        guard let url = components?.url else { throw APIError.invalidResponse }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("keep-alive", forHTTPHeaderField: "Connection")
        request.setValue(clientAuth, forHTTPHeaderField: authHeaderName)
        request.setValue(clientExtra, forHTTPHeaderField: extraHeaderName)
        request.setValue(probeKey, forHTTPHeaderField: probeHeaderName)
        request.setValue(clientCheck, forHTTPHeaderField: checkHeaderName)

        let (data, _) = try await URLSession.shared.data(for: request)
        try Task.checkCancellation()
        let jx = try JSONDecoder().decode(JXResponse.self, from: data)
        guard jx.code == 0, let playAddrs = jx.data?.playAddr else {
            throw APIError.server(code: jx.code, message: jx.msg ?? "解析失败")
        }

        // decrypt_url_field：key=MD5_AES_IV、iv=MD5_AES_KEY（脚本里就是反着传的）。
        func decryptField(_ value: String) -> String {
            guard let raw = Data(base64Encoded: value),
                let plain = AnimerepCrypto.aesCBCDecrypt(
                    key: Data(md5IV.utf8), iv: Data(md5Key.utf8), ciphertext: raw),
                let text = String(data: plain, encoding: .utf8), !text.isEmpty
            else { return value }
            return text
        }

        var results: [ResolvedURL] = []
        for item in playAddrs {
            let addr = decryptField(item.addr)
            let domain = decryptField(item.m3u8FileDomain)
            var playURL: String
            if domain.contains("anixx.r2") {
                playURL = "https://sns-music.xhscdn.com/104002e031m0qe7o84s0m6saf3o"
            } else {
                playURL = domain + addr
                playURL = playURL.replacingOccurrences(of: "play.ddmm.hzhcbkj.cn", with: "m3bkbfdm.hzhcbkj.cn")
                playURL = playURL.replacingOccurrences(of: "new.ddmm.hzhcbkj.cn", with: "m3bkbfdm.hzhcbkj.cn")
                playURL = playURL.replacingOccurrences(of: "bdmov.a.yximgs.com", with: "static.yximgs.com")
            }
            guard playURL.hasPrefix("http://") || playURL.hasPrefix("https://") else { continue }
            // 同 URL 去重：面板不列重复档、失败集合不误伤同地址另一档。
            if results.contains(where: { $0.url == playURL }) { continue }
            let lower = playURL.lowercased()
            let type: String
            if lower.contains(".mp4") { type = "mp4" }
            else if lower.contains(".m3u8") { type = "hls" }
            else if lower.contains(".flv") { type = "flv" }
            else { type = "multi" }
            let name = [item.desc, item.title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            results.append(ResolvedURL(
                url: playURL,
                name: name.isEmpty ? "默认" : name,
                type: type,
                bitrate: item.bitrate,
                width: item.width,
                height: item.height,
                vcodec: item.vcodec
            ))
        }
        // 只记档数/宽度/host，不记直链/token/签名。
        AppLog.log("[resolver] anime addrs=\(results.count) widths=\(results.map { String($0.width ?? -1) }.joined(separator: ",")) host=\(results.first.map { ladderHost($0.url) } ?? "-")")
        return results
    }
}
