import CryptoKit
import Foundation

/// 好好看 hhkan2 两条线（韩剧兜底，用户定放 4K 档）：
/// 超清2 网页路（v1.0.28，resolve4K）+ dujia1 极速蓝光
/// App 接口路（resolveApp4K，本次接入）。
///
/// 画质按用户要求未实测分档：不管实测如何都放 4K 档（洛雪、
/// ZJ4K 之后），这是用户定的。dujia1 实测与超清2 指向同一
/// /1920/ 文件，画质未实测、勿称真 4K；仍按用户要求放 4K 档。
///
/// 超清2 链路（全是网页 HTML，没有签名接口）：
///   搜索：GET / 取隐藏字段 t → GET /search?k={片名}&t={t}
///         （不带 t 搜不到结果）→ 解析 /detail/{id}.html + 标题/年份；
///   详情：GET /detail/{id}.html → 取线路组 41 的选集链接
///         /play/{id}-41-{集id}.html（按 data-index 排序）；
///   播放：GET 选集页 → HTML 里 playSource.src 就是带签名的 m3u8
///         直链（路径含 /1920/），无 Referer 校验、证书有效，
///         播放器可直接播；302 跳到 CDN 节点由播放器自己跟。
///
/// dujia1 链路（App 接口，即网页线路组 35“4K”线，网页端
/// src 为空、仅供 APP 观看，故走 App 接口）：
///   片名复用上面的网页搜索拿 vodId（网页 id 与 App id 相同，
///   App 搜索接口未通）→ TXT 查 logic 线（失败回退候选线，
///   appInit 的 urls.logic 刷新线路）→ detail 找
///   siteId=dujia1 取 episodeVodId → episodes 按集取
///   episodeId → episodePlayUrl 现解 m3u8（签名直链有时效，
///   须播前现解；episodes 内嵌 playUrls 作兜底）。
///   请求签名与响应解密照 App 拦截器复现；deviceId /
///   deviceCreatedAt 首次生成后持久化存手机。
///
/// cdndefend 验证（网页路）：全站先回 HTTP 850 挑战页（JS SHA1
/// 工作量证明：找 i 使 SHA1(种子+i) 的第 n1、n1+1 字节等于
/// 目标值，n1 是种子首位十六进制数），解出后带
/// cdndefend_js_cookie 重请求即过。种子与出口 IP 绑定——请求
/// 必须同 IP（App 在用户手机上天然同 IP，且 URLSession 复用
/// 连接），换 IP 带旧 cookie 仍回 850。这里在 Swift 里复现
/// PoW（期望约 6.5 万次 SHA1，毫秒级），不需要浏览器。
/// 任一路解不出/超时/没这部片都回 nil，梯子自动往下一
/// rung 走，不黑屏、不报错卡死。
enum HhkanSource {
    static let base = "https://www.hhkan2.com"

    /// 超清2 的线路组号（详情页选集链接 /play/{id}-41-{集id}.html）。
    /// “4K”线是组 35，网页端仅供 APP、src 为空，改走 App
    /// 接口 dujia1（见 resolveApp4K）。
    private static let sourceGroup = "41"

    private static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 "
        + "Mobile/15E148 Safari/604.1"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 25
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        return URLSession(configuration: config)
    }()

    /// 已解出的 cdndefend cookie（与出口 IP 绑定，换网后失效，
    /// 失效时请求会再回 850，重新解一次即可）。并发写无害。
    private static var defendCookie: String?

    struct SearchHit {
        let id: String
        let name: String
        let year: String?
    }

    /// 解析入口：搜索 → 详情取超清2 选集 → 播放页取 m3u8。
    /// 30 秒封顶；超时/无结果/解析失败都回 nil（梯子继续往下走）。
    static func resolve4K(
        title: String, year: String?, partIndex: Int, allowCam: Bool = false
    ) async -> String? {
        await withTimeout(40) {
            let hits = try await search(title: title)
            guard let hit = TitleMatch.pick(
                hits, name: \.name, year: \.year, title: title, videoYear: year,
                allowCam: allowCam)
            else { throw QualityError.notFound }
            let episodeIDs = try await detailEpisodes(vodId: hit.id)
            guard !episodeIDs.isEmpty else { throw QualityError.notFound }
            let episodeID = episodeIDs[min(max(partIndex, 0), episodeIDs.count - 1)]
            return try await playURL(vodId: hit.id, episodeID: episodeID)
        }
    }

    // MARK: - 搜索 / 详情 / 播放页

    /// GET / 取搜索隐藏字段 t，再 GET /search?k=&t= 解析结果。
    /// 结果项：<a href="/detail/{id}.html" class="search-result-item">
    /// 内含 <div class="title">片名</div> 与 tags 首个 span 年份。
    private static func search(title: String) async throws -> [SearchHit] {
        let home = try await getHTML("/")
        guard let token = firstMatch(
            pattern: #"name="t"\s+value="([^"]+)""#, in: home)
        else { throw QualityError.invalidResponse }
        // t 是 base64（含 + / =），必须严格百分号编码，
        // 否则 + 会被服务端当空格解、搜索失效。
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard let encodedTitle = title.addingPercentEncoding(withAllowedCharacters: allowed),
            let encodedToken = token.addingPercentEncoding(withAllowedCharacters: allowed)
        else { throw QualityError.invalidResponse }
        let html = try await getHTML("/search?k=\(encodedTitle)&t=\(encodedToken)")
        let pattern =
            #"<a href="/detail/(\d+)\.html" class="search-result-item">[\s\S]*?<div class="title">([^<]+)</div>[\s\S]*?<div class="tags">\s*<span>(\d{4})</span>"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            throw QualityError.invalidResponse
        }
        let range = NSRange(html.startIndex..., in: html)
        var seen = Set<String>()
        return regex.matches(in: html, range: range).compactMap { match in
            guard match.numberOfRanges > 3,
                let idRange = Range(match.range(at: 1), in: html),
                let nameRange = Range(match.range(at: 2), in: html),
                let yearRange = Range(match.range(at: 3), in: html)
            else { return nil }
            let id = String(html[idRange])
            guard seen.insert(id).inserted else { return nil }
            let name = String(html[nameRange])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            return SearchHit(id: id, name: name, year: String(html[yearRange]))
        }
    }

    /// GET /detail/{id}.html → 超清2（组 41）选集 id 列表，
    /// 按 data-index 升序（没有 data-index 时按页面顺序），去重。
    private static func detailEpisodes(vodId: String) async throws -> [String] {
        let html = try await getHTML("/detail/\(vodId).html")
        let pattern =
            #"href="/play/\#(vodId)-\#(sourceGroup)-(\d+)\.html"[^>]*data-index="(\d+)""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            throw QualityError.invalidResponse
        }
        let range = NSRange(html.startIndex..., in: html)
        var indexed: [(index: Int, order: Int, id: String)] = []
        var seen = Set<String>()
        for (order, match) in regex.matches(in: html, range: range).enumerated() {
            guard match.numberOfRanges > 1,
                let idRange = Range(match.range(at: 1), in: html)
            else { continue }
            let id = String(html[idRange])
            guard seen.insert(id).inserted else { continue }
            var index = order + 1
            if match.numberOfRanges > 2, match.range(at: 2).location != NSNotFound,
                let indexRange = Range(match.range(at: 2), in: html),
                let parsed = Int(html[indexRange])
            {
                index = parsed
            }
            indexed.append((index: index, order: order, id: id))
        }
        return indexed
            .sorted { ($0.index, $0.order) < ($1.index, $1.order) }
            .map(\.id)
    }

    /// GET /play/{id}-41-{集id}.html → playSource.src 的 m3u8 直链。
    private static func playURL(vodId: String, episodeID: String) async throws -> String {
        let html = try await getHTML("/play/\(vodId)-\(sourceGroup)-\(episodeID).html")
        guard let src = firstMatch(
            pattern: #"src:\s*"(https?://[^"]+\.m3u8[^"]*)""#, in: html)
        else { throw QualityError.notFound }
        return src
    }

    // MARK: - 带 cdndefend 过盾的 GET

    /// GET HTML：先带已解 cookie 请求；回 850 挑战页就现解 PoW、
    /// 带新 cookie 重请求一次（同 session 复用连接、同出口 IP）。
    private static func getHTML(_ path: String) async throws -> String {
        let urlString = path.hasPrefix("http") ? path : base + path
        guard let url = URL(string: urlString) else {
            throw QualityError.invalidResponse
        }
        var (status, html) = try await fetch(url)
        if status == 850 || html.contains("cdndefend") {
            guard let cookie = solveDefend(challengeHTML: html) else {
                throw QualityError.invalidResponse
            }
            defendCookie = cookie
            // 浏览器脚本是 800ms 后刷新；照此节奏重请求。
            try? await Task.sleep(nanoseconds: 850_000_000)
            (status, html) = try await fetch(url)
        }
        guard (200..<300).contains(status), !html.isEmpty else {
            throw QualityError.invalidResponse
        }
        return html
    }

    private static func fetch(_ url: URL) async throws -> (Int, String) {
        var request = URLRequest(
            url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        if let cookie = defendCookie {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw QualityError.invalidResponse
        }
        return (http.statusCode, String(data: data, encoding: .utf8) ?? "")
    }

    /// 解 cdndefend PoW：挑战页数组里有 40 位 hex 种子与
    /// “cdndefend_js_cookie=” 前缀（顺序经混淆旋转，不靠位置取）；
    /// 目标字节从 `===0x..&&...===0x..` 里解析（现为 0xb0、0x0b）。
    /// 找 i 使 SHA1(种子+i) 第 n1、n1+1 字节等于目标
    ///（n1 = 种子首位十六进制数），cookie = 前缀 + 种子 + i。
    private static func solveDefend(challengeHTML: String) -> String? {
        guard let seed = firstMatch(
            pattern: #"'([0-9A-Fa-f]{40})'"#, in: challengeHTML),
            let firstDigit = seed.first, let n1 = Int(String(firstDigit), radix: 16)
        else { return nil }
        var targetA: UInt8 = 0xb0
        var targetB: UInt8 = 0x0b
        if let pair = allMatches(
            pattern: #"===0x([0-9a-fA-F]+)&&\S*?===0x([0-9a-fA-F]+)"#,
            in: challengeHTML).first,
            let parsedA = UInt8(pair.0, radix: 16),
            let parsedB = UInt8(pair.1, radix: 16)
        {
            targetA = parsedA
            targetB = parsedB
        }
        // 期望约 6.5 万次；上限放宽到 200 万，超了当解不出回落。
        for i in 0..<2_000_000 {
            let digest = Insecure.SHA1.hash(data: Data("\(seed)\(i)".utf8))
            let bytes = Array(digest)
            if bytes[n1] == targetA && bytes[n1 + 1] == targetB {
                return "cdndefend_js_cookie=\(seed)\(i)"
            }
        }
        return nil
    }

    // MARK: - App 接口 dujia1（极速蓝光）

    /// App 接口的线路标识：detail playSources 里 siteId 为此值
    /// 的那条就是极速蓝光（网页组 35“4K”线）。只认这一条，
    /// 递归查找时其他 site 的子树整棵跳过，不误取。
    private static let appSiteId = "dujia1"

    private static let apiSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 12
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        return URLSession(configuration: config)
    }()

    /// 解析入口（App 路）：网页搜索拿 vodId → logic 线 →
    /// detail/episodes/episodePlayUrl 现解 m3u8。
    /// 约 35 秒封顶；超时/无结果/解析失败都回 nil（梯子继续
    /// 往下走，超清2 网页路 resolve4K 不受影响）。
    static func resolveApp4K(
        title: String, year: String?, partIndex: Int, allowCam: Bool = false
    ) async -> String? {
        await withTimeout(45) {
            let hits = try await search(title: title)
            guard let hit = TitleMatch.pick(
                hits, name: \.name, year: \.year, title: title, videoYear: year,
                allowCam: allowCam)
            else { throw QualityError.notFound }
            return try await resolveAppViaHosts(vodId: hit.id, partIndex: partIndex)
        }
    }

    private struct AppEpisode {
        let id: String
        let embeddedURLs: [String]
    }

    /// 逐条 logic 线尝试：先在某条线上 appInit 成功一次
    /// （初始化 + 收集 urls.logic 刷新线路，刷新出的线排到
    /// 待试队列前面供后续/当前重试），再走 detail 全链。
    /// 数据层面的“没有”（无 dujia1、集数越界）直接失败，
    /// 不换线重试；线路层面的失败（连不上/签名/解密）换
    /// 下一条线，最多试 6 条，总时长由外层超时封顶。
    private static func resolveAppViaHosts(vodId: String, partIndex: Int) async throws -> String {
        var hosts = await logicHosts()
        var index = 0
        var attempts = 0
        var initialized = false
        while index < hosts.count && attempts < 6 {
            let host = hosts[index]
            index += 1
            attempts += 1
            if !initialized,
                let refreshed = try? await appInitLogicHosts(host: host)
            {
                initialized = true
                if !refreshed.isEmpty {
                    cacheLogicHosts(refreshed)
                    let fresh = refreshed.filter { !hosts.contains($0) }
                    hosts.insert(contentsOf: fresh, at: index)
                }
            }
            do {
                return try await resolveAppViaHost(
                    host: host, vodId: vodId, partIndex: partIndex)
            } catch QualityError.notFound {
                throw QualityError.notFound
            } catch {
                continue
            }
        }
        throw QualityError.invalidResponse
    }

    /// 单条 logic 线全链：detail 找 dujia1 → episodes 取集 →
    /// episodePlayUrl 现解（优先），内嵌 playUrls 兜底。
    private static func resolveAppViaHost(
        host: String, vodId: String, partIndex: Int
    ) async throws -> String {
        let detail = try await apiGET(
            host: host, path: "/v2/vod/detail.capi", params: [("vodId", vodId)])
        guard let source = dujiaSource(in: detail) else {
            throw QualityError.notFound
        }
        var episodes: [AppEpisode] = []
        var episodesRequestFailed = false
        if let episodeVodId = stringValue(
            source, keys: ["episodeVodId", "episode_vod_id", "episodeVodID"])
        {
            do {
                let episodesJSON = try await apiGET(
                    host: host, path: "/v2/vod/episodes.capi",
                    params: [
                        ("vodId", vodId), ("siteId", appSiteId),
                        ("episodeVodId", episodeVodId),
                    ])
                episodes = extractEpisodes(from: episodesJSON)
            } catch {
                episodesRequestFailed = true
            }
        }
        // detail 选中源可能内嵌选集+playUrls，episodes 接口
        // 拿不到时用它兜底。
        if episodes.isEmpty {
            episodes = extractEpisodes(from: source)
        }
        guard !episodes.isEmpty else {
            // 接口请求本身失败时换线还有机会；数据里确实
            // 没有选集则直接失败。
            throw episodesRequestFailed
                ? QualityError.invalidResponse : QualityError.notFound
        }
        let episode: AppEpisode
        if episodes.count == 1 {
            // 单集（电影）取唯一集。
            episode = episodes[0]
        } else {
            // 多集越界直接失败，不拿最后一集冒充。
            let wanted = max(partIndex, 0)
            guard wanted < episodes.count else { throw QualityError.notFound }
            episode = episodes[wanted]
        }
        if let playJSON = try? await apiGET(
            host: host, path: "/vod/episodePlayUrl",
            params: [
                ("vodId", vodId), ("siteId", appSiteId),
                ("episodeId", episode.id),
            ]),
            let url = findPlayURL(in: playJSON)
        {
            return url
        }
        if let url = preferredPlayURL(episode.embeddedURLs) {
            return url
        }
        throw QualityError.invalidResponse
    }

    // MARK: - logic 线：TXT 查询 / 候选回退 / appInit 刷新

    /// logic 线队列：TXT 现查优先，其次上次 appInit 缓存，
    /// 最后内置候选；去重，域名线排在 IP:port 线前面
    /// （IP 线证书多半对不上，留作最后尝试）。
    private static func logicHosts() async -> [String] {
        var hosts = await txtLogicHosts()
        hosts.append(contentsOf: cachedLogicHosts())
        hosts.append(contentsOf: fallbackLogicHosts())
        return orderedUniqueHosts(hosts)
    }

    private static func orderedUniqueHosts(_ hosts: [String]) -> [String] {
        var seen = Set<String>()
        let unique = hosts.filter { seen.insert($0).inserted }
        return unique.filter { !$0.contains(":") }
            + unique.filter { $0.contains(":") }
    }

    /// 三个 TXT 名并行查（dns.alidns.com DoH JSON），每行
    /// base64 后 AES-256-CBC 解密得 LineItem 逗号字段
    /// （id,名称,logicHost,cacheHost），取 logicHost。
    /// 全失败回空数组，调用方回退候选线。
    private static func txtLogicHosts() async -> [String] {
        let names = txtNames()
        return await withTaskGroup(of: (Int, [String]).self) { group in
            for (offset, name) in names.enumerated() {
                group.addTask { (offset, await HhkanSource.txtHosts(name: name)) }
            }
            var byIndex: [Int: [String]] = [:]
            for await (offset, hosts) in group {
                byIndex[offset] = hosts
            }
            return names.indices.flatMap { byIndex[$0] ?? [] }
        }
    }

    private static func txtHosts(name: String) async -> [String] {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "dns.alidns.com"
        components.path = "/resolve"
        components.queryItems = [
            URLQueryItem(name: "name", value: name),
            URLQueryItem(name: "type", value: "TXT"),
        ]
        guard let url = components.url else { return [] }
        var request = URLRequest(
            url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        request.setValue("application/dns-json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await apiSession.data(for: request),
            let http = response as? HTTPURLResponse,
            (200..<300).contains(http.statusCode),
            let json = try? JSONSerialization.jsonObject(with: data),
            let root = json as? [String: Any],
            let answers = root["Answer"] as? [Any]
        else { return [] }
        return answers.compactMap { answer in
            guard let dict = answer as? [String: Any],
                qualityStringValue(dict["type"]) == nil
                    || qualityStringValue(dict["type"]) == "16",
                let text = dict["data"] as? String
            else { return nil }
            return decodeLineHost(text)
        }
    }

    /// TXT 一行 → logicHost：去引号拼分片、补 base64 填充、
    /// 解密、逗号字段取第 3 个并校验主机名形态。
    private static func decodeLineHost(_ text: String) -> String? {
        let quoted = text.components(separatedBy: "\"")
        let joined = quoted.count >= 3
            ? stride(from: 1, to: quoted.count, by: 2).map { quoted[$0] }.joined()
            : text.trimmingCharacters(in: .whitespacesAndNewlines)
        var b64 = joined.filter { !$0.isWhitespace }
        while b64.count % 4 != 0 { b64 += "=" }
        guard let cipher = Data(base64Encoded: b64), cipher.count % 16 == 0,
            let plain = AnimerepCrypto.aesCBCDecrypt(
                key: unmask(decodeKeyParts, decodeKeyMask),
                iv: unmask(decodeIVParts, decodeIVMask),
                ciphertext: cipher),
            let line = String(data: plain, encoding: .utf8)
        else { return nil }
        let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard fields.count >= 3 else { return nil }
        return normalizeHost(fields[2])
    }

    /// appInit：初始化并收集 urls.logic 刷新线路。
    private static func appInitLogicHosts(host: String) async throws -> [String] {
        let json = try await apiGET(
            host: host, path: "/v4/config/appInit.capi", params: [])
        return extractLogicHosts(from: json)
    }

    /// 递归找 logic/logicHosts 等键下的主机列表（元素可以是
    /// 字符串，也可以是带 url/host/domain 的字典）。
    private static func extractLogicHosts(from any: Any) -> [String] {
        var hosts: [String] = []
        collectLogicHosts(any, depth: 0, into: &hosts)
        return orderedUniqueHosts(hosts)
    }

    private static func collectLogicHosts(
        _ any: Any, depth: Int, into hosts: inout [String]
    ) {
        guard depth <= 12 else { return }
        if let dict = any as? [String: Any] {
            for (key, value) in dict {
                if ["logic", "logicHosts", "logicUrls", "logicList"].contains(key) {
                    collectHostValues(value, into: &hosts)
                }
                collectLogicHosts(value, depth: depth + 1, into: &hosts)
            }
        } else if let array = any as? [Any] {
            for element in array {
                collectLogicHosts(element, depth: depth + 1, into: &hosts)
            }
        }
    }

    private static func collectHostValues(_ any: Any, into hosts: inout [String]) {
        if let text = any as? String {
            // 可能是整行逗号字段，也可能是单个主机/URL。
            let fields = text.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let candidate = fields.count >= 3 ? fields[2] : text
            if let host = normalizeHost(candidate) {
                hosts.append(host)
            }
        } else if let dict = any as? [String: Any] {
            for key in ["url", "host", "domain", "address", "logicHost"] {
                if let text = dict[key] as? String,
                    let host = normalizeHost(text)
                {
                    hosts.append(host)
                    break
                }
            }
        } else if let array = any as? [Any] {
            for element in array {
                collectHostValues(element, into: &hosts)
            }
        }
    }

    /// 主机名归一化+校验：剥 scheme/路径/尾点，小写；
    /// 只认含点、字符合法、端口为数字的形态。
    private static func normalizeHost(_ raw: String) -> String? {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for prefix in ["https://", "http://", "//"] where host.hasPrefix(prefix) {
            host = String(host.dropFirst(prefix.count))
        }
        if let slash = host.firstIndex(of: "/") {
            host = String(host[..<slash])
        }
        while host.hasSuffix(".") { host = String(host.dropLast()) }
        guard host.contains("."), !host.hasPrefix("."), !host.hasPrefix("-")
        else { return nil }
        let allowed = CharacterSet.alphanumerics
            .union(CharacterSet(charactersIn: ".-:"))
        guard host.unicodeScalars.allSatisfy({ allowed.contains($0) })
        else { return nil }
        if let colon = host.lastIndex(of: ":") {
            let port = host[host.index(after: colon)...]
            guard !port.isEmpty, port.allSatisfy({ $0.isNumber }),
                !host[..<colon].contains(":")
            else { return nil }
        }
        return host
    }

    // appInit 刷新出的线路缓存（跨调用复用，TXT 查不到时
    // 仍有线可用）；只存主机名，不存任何密钥。
    private static let hostsLock = NSLock()
    private static var cachedHostsStorage: [String] =
        UserDefaults.standard.stringArray(forKey: "hhkan.app.logicHosts") ?? []

    private static func cachedLogicHosts() -> [String] {
        hostsLock.lock()
        defer { hostsLock.unlock() }
        return cachedHostsStorage
    }

    private static func cacheLogicHosts(_ hosts: [String]) {
        hostsLock.lock()
        defer { hostsLock.unlock() }
        var merged = hosts
        for host in cachedHostsStorage where !merged.contains(host) {
            merged.append(host)
        }
        cachedHostsStorage = Array(orderedUniqueHosts(merged).prefix(12))
        UserDefaults.standard.set(
            cachedHostsStorage, forKey: "hhkan.app.logicHosts")
    }

    // MARK: - 签名请求 / 响应解密

    /// 设备标识：deviceId 为 16 位 hex、deviceCreatedAt 为
    /// 首次生成时的毫秒时间戳，生成后持久化（签名要带，
    /// 每次现编会被服务端当新设备）。
    private static func deviceIdentity() -> (id: String, created: String) {
        let defaults = UserDefaults.standard
        var id = defaults.string(forKey: "hhkan.app.deviceId") ?? ""
        if !(id.count == 16 && id.allSatisfy({ $0.isHexDigit })) {
            id = String(
                UUID().uuidString.replacingOccurrences(of: "-", with: "")
                    .lowercased().prefix(16))
            defaults.set(id, forKey: "hhkan.app.deviceId")
        }
        var created = defaults.string(forKey: "hhkan.app.deviceCreatedAt") ?? ""
        if Int64(created) == nil {
            created = String(Int64(Date().timeIntervalSince1970 * 1000))
            defaults.set(created, forKey: "hhkan.app.deviceCreatedAt")
        }
        return (id: id, created: created)
    }

    /// 签名 GET：头照 App 拦截器（缺头回 header error）；
    /// sign = HMAC-SHA1(签名串) 小写 hex，签名串为
    /// "get|{path}|{query}|{ts}|{headers}|"（尾部空段保留），
    /// query/headers 均为参数按名排序 k=v 以 & 连接，
    /// headers 只含实际发送的 deviceCreatedAt/deviceId/
    /// appId/st（未登录不发 userId，签名里整项省略）。
    /// 响应 body 为 raw AES-256-CBC 密文，解密后是 JSON；
    /// 若本身已是明文 JSON 则直接解析。
    private static func apiGET(
        host: String, path: String, params: [(String, String)]
    ) async throws -> Any {
        let identity = deviceIdentity()
        let ts = String(Int64(Date().timeIntervalSince1970 * 1000))
        let sortedParams = params.sorted { $0.0 < $1.0 }
        let queryPart = sortedParams.map { "\($0.0)=\($0.1)" }
            .joined(separator: "&")
        let signedHeaders = [
            ("appId", "hkan"), ("deviceCreatedAt", identity.created),
            ("deviceId", identity.id), ("st", "2"),
        ].sorted { $0.0 < $1.0 }
        let headersPart = signedHeaders.map { "\($0.0)=\($0.1)" }
            .joined(separator: "&")
        let signString = "get|\(path)|\(queryPart)|\(ts)|\(headersPart)|"
        let sign = hmacSHA1Hex(
            key: unmask(signKeyParts, signKeyMask), message: signString)

        var components = URLComponents()
        components.scheme = "https"
        if let colon = host.lastIndex(of: ":"),
            let port = Int(host[host.index(after: colon)...])
        {
            components.host = String(host[..<colon])
            components.port = port
        } else {
            components.host = host
        }
        components.path = path
        if !sortedParams.isEmpty {
            components.queryItems = sortedParams.map {
                URLQueryItem(name: $0.0, value: $0.1)
            }
        }
        guard let url = components.url else {
            throw QualityError.invalidResponse
        }
        var request = URLRequest(
            url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 7)
        let headers: [(String, String)] = [
            ("User-Agent", "okhttp/4.9.0"), ("appId", "hkan"),
            ("os", "android"), ("apiVer", "v2"), ("appVersion", "3.3.5"),
            ("package", "com.hhk.hh13"), ("deviceId", identity.id),
            ("channelId", "c300000"), ("st", "2"), ("X-CDN", "1"),
            ("X-DEVICE", identity.id), ("deviceInfo", "android"),
            ("x-d-video", "0"), ("deviceCreatedAt", identity.created),
            ("ts", ts), ("sign", sign),
        ]
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        let (data, response) = try await apiSession.data(for: request)
        guard let http = response as? HTTPURLResponse,
            (200..<300).contains(http.statusCode), !data.isEmpty
        else { throw QualityError.invalidResponse }
        let json = try parseAPIJSON(data)
        if isAPIError(json) { throw QualityError.invalidResponse }
        return json
    }

    private static func parseAPIJSON(_ data: Data) throws -> Any {
        if let json = try? JSONSerialization.jsonObject(
            with: data, options: [.allowFragments])
        {
            return json
        }
        guard data.count % 16 == 0,
            let plain = AnimerepCrypto.aesCBCDecrypt(
                key: unmask(apiKeyParts, apiKeyMask),
                iv: unmask(apiIVParts, apiIVMask),
                ciphertext: data),
            let json = try? JSONSerialization.jsonObject(
                with: plain, options: [.allowFragments])
        else { throw QualityError.invalidResponse }
        return json
    }

    /// 业务错误识别：顶层 code 为 4xx 类（如签名/头错误、
    /// 请重新初始化）或 msg 明示错误时当线路失败处理，
    /// 换线重试，而不是误判成“没有这部片”。
    private static func isAPIError(_ json: Any) -> Bool {
        guard let dict = json as? [String: Any] else { return false }
        if let codeText = qualityStringValue(dict["code"]),
            let code = Int(codeText), code >= 400
        {
            return true
        }
        let message = (dict["msg"] as? String) ?? (dict["message"] as? String) ?? ""
        return message.contains("sign error") || message.contains("header error")
            || message.contains("重新初始化")
    }

    private static func hmacSHA1Hex(key: Data, message: String) -> String {
        let code = HMAC<Insecure.SHA1>.authenticationCode(
            for: Data(message.utf8), using: SymmetricKey(data: key))
        var bytes: [UInt8] = []
        code.withUnsafeBytes { bytes.append(contentsOf: $0) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - JSON 健壮查找（字段层级以实测为准、其余递归兜底）

    private static func stringValue(
        _ dict: [String: Any], keys: [String]
    ) -> String? {
        for key in keys {
            if let value = qualityStringValue(dict[key])?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !value.isEmpty
            {
                return value
            }
        }
        return nil
    }

    private static func siteId(of dict: [String: Any]) -> String? {
        stringValue(dict, keys: ["siteId", "site_id", "siteID"])?.lowercased()
    }

    /// detail 里找 siteId=dujia1 的 playSource 字典；
    /// 优先带 episodeVodId 的那个。
    private static func dujiaSource(in json: Any) -> [String: Any]? {
        var dicts: [[String: Any]] = []
        collectDicts(json, depth: 0, into: &dicts)
        let matches = dicts.filter { siteId(of: $0) == appSiteId }
        // 集字典也可能带 siteId，按“像线路源”的程度选：
        // 带 episodeVodId 最优先，其次带选集/线路名。
        func sourceScore(_ dict: [String: Any]) -> Int {
            var score = 0
            if stringValue(
                dict, keys: ["episodeVodId", "episode_vod_id", "episodeVodID"])
                != nil
            {
                score += 4
            }
            if dict["episodes"] != nil || dict["episodeList"] != nil {
                score += 2
            }
            if dict["name"] != nil || dict["tips"] != nil { score += 1 }
            return score
        }
        return matches.max { sourceScore($0) < sourceScore($1) }
    }

    private static func collectDicts(
        _ any: Any, depth: Int, into dicts: inout [[String: Any]]
    ) {
        guard depth <= 12 else { return }
        if let dict = any as? [String: Any] {
            dicts.append(dict)
            for value in dict.values {
                collectDicts(value, depth: depth + 1, into: &dicts)
            }
        } else if let array = any as? [Any] {
            for element in array {
                collectDicts(element, depth: depth + 1, into: &dicts)
            }
        }
    }

    /// 从 episodes 响应（或 detail 内嵌源）里提取选集列表：
    /// 递归找“字典数组”候选（元素带集 id，且带播放信息/
    /// 集号/集名，或挂在 episodes/list 等键下），按得分选
    /// 最像选集的那组；其他 site 的子树整棵跳过。
    /// 集号齐全时按集号排序，否则保持服务端顺序。
    private static func extractEpisodes(from json: Any) -> [AppEpisode] {
        var candidates: [(dicts: [[String: Any]], keyBonus: Int)] = []
        collectEpisodeArrays(
            json, siteContext: nil, parentKey: nil, depth: 0, into: &candidates)
        var best: [AppEpisode] = []
        var bestScore = -1
        for candidate in candidates {
            let episodes = episodesFromDicts(candidate.dicts)
            guard !episodes.isEmpty else { continue }
            let playInfoCount = candidate.dicts.filter { hasPlayInfo($0) }.count
            let score = episodes.count * 10 + playInfoCount * 3 + candidate.keyBonus
            if score > bestScore {
                bestScore = score
                best = episodes
            }
        }
        return best
    }

    private static func collectEpisodeArrays(
        _ any: Any, siteContext: String?, parentKey: String?, depth: Int,
        into candidates: inout [(dicts: [[String: Any]], keyBonus: Int)]
    ) {
        guard depth <= 12 else { return }
        if let dict = any as? [String: Any] {
            let context = siteId(of: dict) ?? siteContext
            if let context, context != appSiteId { return }
            for (key, value) in dict {
                collectEpisodeArrays(
                    value, siteContext: context, parentKey: key,
                    depth: depth + 1, into: &candidates)
            }
        } else if let array = any as? [Any] {
            let dicts = array.compactMap { $0 as? [String: Any] }
            // playUrls 是播放地址列表、playSources 是线路列表，
            // 都不是选集，不能当候选（单集时尤其容易误取）。
            let nonEpisodeKeys = [
                "playUrls", "urls", "playUrl", "playSources",
                "sources", "playSource", "sites",
            ]
            if !dicts.isEmpty, dicts.count == array.count,
                !(parentKey.map { nonEpisodeKeys.contains($0) } ?? false),
                dicts.allSatisfy({ episodeIdValue($0) != nil }),
                dicts.allSatisfy({
                    siteId(of: $0) == nil || siteId(of: $0) == appSiteId
                })
            {
                let episodeKeys = [
                    "episodes", "episodeList", "episode_list", "list",
                    "items", "data", "records",
                ]
                let keyBonus = parentKey.map {
                    episodeKeys.contains($0) ? 5 : 0
                } ?? 0
                if keyBonus > 0 || dicts.contains(where: { isEpisodeDict($0) }) {
                    candidates.append((dicts: dicts, keyBonus: keyBonus))
                }
            }
            for element in array {
                collectEpisodeArrays(
                    element, siteContext: siteContext, parentKey: parentKey,
                    depth: depth + 1, into: &candidates)
            }
        }
    }

    private static func episodeIdValue(_ dict: [String: Any]) -> String? {
        // 带 episodeVodId 的是线路源字典，不是集。
        guard dict["episodeVodId"] == nil else { return nil }
        return stringValue(dict, keys: ["episodeId", "episode_id", "id"])
    }

    private static func hasPlayInfo(_ dict: [String: Any]) -> Bool {
        ["playUrls", "playUrl", "play_url", "url", "urls", "src"]
            .contains { dict[$0] != nil }
    }

    private static func isEpisodeDict(_ dict: [String: Any]) -> Bool {
        guard episodeIdValue(dict) != nil else { return false }
        if dict["episodeId"] != nil || dict["episode_id"] != nil { return true }
        if hasPlayInfo(dict) || episodeIndexValue(dict) != nil { return true }
        let name = stringValue(dict, keys: ["name", "title"]) ?? ""
        return name.contains("集") || Int(name) != nil
            || name.uppercased().hasPrefix("EP")
    }

    private static func episodeIndexValue(_ dict: [String: Any]) -> Int? {
        for key in [
            "index", "episodeIndex", "episode_index", "number",
            "episodeNumber", "episode_number", "sort", "seq",
        ] {
            if let text = qualityStringValue(dict[key]), let value = Int(text) {
                return value
            }
        }
        let name = stringValue(dict, keys: ["name", "title"]) ?? ""
        if let digits = firstMatch(pattern: #"第(\d+)集"#, in: name) {
            return Int(digits)
        }
        return nil
    }

    private static func episodesFromDicts(_ dicts: [[String: Any]]) -> [AppEpisode] {
        var seen = Set<String>()
        var rows: [(episode: AppEpisode, index: Int?, order: Int)] = []
        for (order, dict) in dicts.enumerated() {
            guard let id = episodeIdValue(dict), seen.insert(id).inserted
            else { continue }
            var urls: [String] = []
            collectPlayURLs(dict, siteContext: nil, depth: 0, into: &urls)
            rows.append((
                episode: AppEpisode(id: id, embeddedURLs: urls),
                index: episodeIndexValue(dict), order: order))
        }
        if rows.count > 1, rows.allSatisfy({ $0.index != nil }) {
            rows.sort {
                (($0.index ?? 0), $0.order) < (($1.index ?? 0), $1.order)
            }
        }
        return rows.map(\.episode)
    }

    /// episodePlayUrl 响应（PlayUrlItem 列表）里找播放地址。
    private static func findPlayURL(in json: Any) -> String? {
        var urls: [String] = []
        collectPlayURLs(json, siteContext: nil, depth: 0, into: &urls)
        return preferredPlayURL(urls)
    }

    /// 递归收集 url/playUrl/playUrls 等键下的 http 地址；
    /// 其他 site 的子树整棵跳过。
    private static func collectPlayURLs(
        _ any: Any, siteContext: String?, depth: Int, into urls: inout [String]
    ) {
        guard depth <= 12 else { return }
        let urlKeys = [
            "url", "playUrl", "play_url", "src", "address", "link",
            "href", "m3u8", "playUrls", "urls",
        ]
        if let dict = any as? [String: Any] {
            let context = siteId(of: dict) ?? siteContext
            if let context, context != appSiteId { return }
            for (key, value) in dict {
                if urlKeys.contains(key) {
                    collectURLStrings(value, depth: depth + 1, into: &urls)
                } else {
                    collectPlayURLs(
                        value, siteContext: context, depth: depth + 1,
                        into: &urls)
                }
            }
        } else if let array = any as? [Any] {
            for element in array {
                collectPlayURLs(
                    element, siteContext: siteContext, depth: depth + 1,
                    into: &urls)
            }
        }
    }

    private static func collectURLStrings(
        _ any: Any, depth: Int, into urls: inout [String]
    ) {
        guard depth <= 12 else { return }
        if let text = any as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
                urls.append(trimmed)
            } else if trimmed.hasPrefix("//") {
                urls.append("https:" + trimmed)
            }
        } else if let array = any as? [Any] {
            for element in array {
                collectURLStrings(element, depth: depth + 1, into: &urls)
            }
        } else if let dict = any as? [String: Any] {
            collectPlayURLs(dict, siteContext: nil, depth: depth + 1, into: &urls)
        }
    }

    /// 多个地址时优先 /1920/ 的 m3u8（实测形态），其次任意
    /// m3u8，最后任意 http 地址。
    private static func preferredPlayURL(_ urls: [String]) -> String? {
        var seen = Set<String>()
        let unique = urls.filter { seen.insert($0).inserted }
        // 非 m3u8 兜底时排除图片后缀，避免把封面 url 当播放地址。
        let playable = unique.filter { url in
            let lower = url.lowercased()
            return ![".jpg", ".jpeg", ".png", ".webp", ".gif"]
                .contains { lower.contains($0) }
        }
        return playable.first { $0.contains(".m3u8") && $0.contains("/1920/") }
            ?? playable.first { $0.contains(".m3u8") }
            ?? playable.first
    }

    // MARK: - 分片混淆数据（运行时拼装，不明文整串）

    private static func unmask(_ parts: [[UInt8]], _ mask: UInt8) -> Data {
        Data(parts.flatMap { $0 }.map { $0 ^ mask })
    }

    private static func unmaskString(_ parts: [[UInt8]], _ mask: UInt8) -> String {
        String(data: unmask(parts, mask), encoding: .utf8) ?? ""
    }

    private static func fallbackLogicHosts() -> [String] {
        logicCandidateParts.map { unmaskString($0, logicCandidateMask) }
            .compactMap { normalizeHost($0) }
    }

    private static func txtNames() -> [String] {
        txtNameParts.map { unmaskString($0, txtNameMask) }
            .filter { !$0.isEmpty }
    }

    private static let decodeKeyMask: UInt8 = 0x5a
    private static let decodeKeyParts: [[UInt8]] = [
        [0x3c, 0x6a, 0x39],
        [0x63, 0x38, 0x38, 0x6d, 0x68, 0x63],
        [0x39, 0x63, 0x69, 0x63],
        [0x3b, 0x69, 0x6f, 0x6a, 0x38, 0x6f, 0x3f],
        [0x6f, 0x6c, 0x6a, 0x6e, 0x63, 0x3c, 0x3e],
        [0x6f, 0x6c, 0x68, 0x3c, 0x39],
    ]
    private static let decodeIVMask: UInt8 = 0xa6
    private static let decodeIVParts: [[UInt8]] = [
        [0xc2, 0x9f, 0x90, 0xc4, 0x94, 0x97],
        [0x94, 0x95, 0x95, 0x9e],
        [0xc3, 0xc5, 0x91, 0x91, 0x93, 0xc5],
    ]
    private static let apiKeyMask: UInt8 = 0x3c
    private static let apiKeyParts: [[UInt8]] = [
        [0x5d, 0x45, 0x48, 0x09, 0x4b],
        [0x45, 0x09, 0x5d],
        [0x5a, 0x4b, 0x51, 0x4b, 0x4e, 0x4c, 0x5e],
        [0x0d, 0x05, 0x57],
        [0x05, 0x4f, 0x0f, 0x4c, 0x4f, 0x44],
        [0x0f, 0x58, 0x45, 0x51, 0x45, 0x58, 0x0c],
        [0x52],
    ]
    private static let apiIVMask: UInt8 = 0xc3
    private static let apiIVParts: [[UInt8]] = [
        [0xa1, 0xf0, 0xb7, 0xf3, 0xf5, 0xfa, 0xaa],
        [0xa9, 0xba, 0xf4, 0xb3, 0xaa, 0xb1],
        [0xb4, 0xf3, 0xa9],
    ]
    private static let signKeyMask: UInt8 = 0x69
    private static let signKeyParts: [[UInt8]] = [
        [0x02, 0x1a, 0x0e],
        [0x0e, 0x1a, 0x1b, 0x5d, 0x1d, 0x19],
        [0x5f, 0x0d, 0x00, 0x0f, 0x0d, 0x06, 0x58],
        [0x0a, 0x5a, 0x00, 0x04, 0x51, 0x0f],
        [0x18, 0x0d, 0x5a, 0x0e],
    ]
    private static let logicCandidateMask: UInt8 = 0x96
    private static let logicCandidateParts: [[[UInt8]]] = [
        [
            [0xe0, 0xfa, 0xf9, 0xf1, 0xff, 0xf5, 0xb8],
            [0xec, 0xe1, 0xe2, 0xfa, 0xec],
            [0xf5, 0xfe, 0xb8, 0xf5],
            [0xf8],
        ],
        [
            [0xe0, 0xfa, 0xf9, 0xf1, 0xff, 0xf5],
            [0xb8, 0xef, 0xe1, 0xee, 0xe0, 0xec],
            [0xff, 0xb8, 0xf5, 0xf8],
        ],
        [
            [0xe0, 0xfa, 0xf9, 0xf1, 0xff, 0xf5, 0xb8],
            [0xe7, 0xef, 0xe4, 0xf0, 0xe2, 0xfb, 0xb8],
            [0xf5, 0xf8],
        ],
        [
            [0xe0, 0xfa, 0xf9],
            [0xf1, 0xff, 0xf5],
            [0xb8, 0xe7, 0xe0],
            [0xf0, 0xff, 0xf5, 0xb8, 0xf5, 0xf9],
            [0xfb],
        ],
        [
            [0xe0, 0xfa, 0xf9, 0xf1, 0xff, 0xf5, 0xb8],
            [0xfb, 0xfc, 0xe4, 0xfa],
            [0xff, 0xf8, 0xb8, 0xf5, 0xf8],
        ],
        [
            [0xe0, 0xfa, 0xf9, 0xf1, 0xff, 0xf5],
            [0xb8, 0xe5, 0xfe],
            [0xfd, 0xfc, 0xf4, 0xf2, 0xb8],
            [0xf5, 0xf9, 0xfb],
        ],
    ]
    private static let txtNameMask: UInt8 = 0x2d
    private static let txtNameParts: [[[UInt8]]] = [
        [
            [0x5b, 0x03, 0x49],
            [0x5e, 0x40, 0x42, 0x5b, 0x44, 0x48, 0x1f],
            [0x1d, 0x1c, 0x14],
            [0x03, 0x59, 0x5b],
        ],
        [
            [0x5b, 0x03, 0x46, 0x48, 0x46, 0x48, 0x49],
            [0x45, 0x03, 0x4e, 0x42],
            [0x40],
        ],
        [
            [0x5b, 0x03, 0x49, 0x49, 0x58],
            [0x5e, 0x45, 0x48, 0x03],
            [0x4e, 0x42, 0x40],
        ],
    ]

}
