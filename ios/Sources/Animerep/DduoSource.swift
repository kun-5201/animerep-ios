import CryptoKit
import Foundation

/// 多多影视 ZJ4K 自建真 4K（v1.0.25）：dduotv01.top 的 zijianm3u8 线。
///
/// 实测（2026-12-11，报告 ~/workspace/zhuiju-sites/sweep-20261211/REPORT-4K2K.md
/// 第 1 节）：三部片全是真 4K HEVC——《空枪》3840×1610 24fps、
/// 《南京照相馆》3840×1610 60fps、《疾风劲草》第 1 集 3840×1616 25fps
///（码率按片走，疾风只有 1.45–2.53Mbps，偏薄）。
///
/// 链路（另实现一套，不是 CMS）：搜索/详情接口 + 签名 + protobuf
/// 编解码（手写）+ POST 解码拿 m3u8 + VLC 播 AES-128 HLS。
/// 签名已攻克，不用 WASM（旧注释说 Swift 里实现 WASM 运行时不可行——
/// 现在签名公式直接复现，WASM 不需要了）：
///   sign = SHA256("finger={finger}&id=com.web.player&nonce={32 个 0}
///          &sk={sk}&time={毫秒戳}&v=1")，大写 hex；
///   finger/sk 是当前 WASM 构建里写死的常量，签名只绑时间戳、不绑
///   token/源名（2026-12-11 纯 Node 重建请求实测：POST 回
///   code=1“解码成功”，m3u8 与 WASM 路径逐字节相同；同日 03:5x
///   本机又跑通一次，公式与常量仍有效）。
/// 请求是 212 字节 protobuf：字段 1=token（明文，含 zijian_ 前缀）、
/// 2=源名（zijianm3u8）、3=时间戳毫秒（varint）、4=32 个 ASCII 0、
/// 5=签名、6=com.web.player、7=1。回包也是 protobuf：
/// 字段 1=code（varint，1=成功）、2=msg、3=m3u8 URL。
/// m3u8 是标准 AES-128 HLS（KEY URI + IV 都在 playlist 里），
/// auth_key 按整点过期——必须播前现解、不能缓存。
///
/// 风险：finger/sk 是当前 WASM 构建的常量，站方重编 WASM 就可能换掉；
/// 解码失败/没这部片都回 nil，梯子自动往下一 rung 走，不黑屏、不报错卡死。
/// BB蓝光（BBA）仍是 1920×804 不是 4K，不接。
///
/// 2026-12-22 实测：web-sign 常量已被站方轮换，旧值搜索步直接回
/// 457 INCORRECT_PASSWORD（挡在解析步、与网络无关）；新值取自站方
/// 当前公开 JS bundle（/assets/index-DKA4rxwW.js 里赋给 web-sign
/// 请求头的变量），X-Client/finger/sk 三个常量未变。只换 web-sign
/// 后《空枪》搜索→详情→decode 全通，ffprobe 验真 4K
/// （HEVC 3840×1610 24fps）。
///
/// CO4K 已接入（见 resolveCO4K）：网页端不给解（PLATFORM_NOT_ALLOWED），
/// 改走多多 App 接口（签名头 + AES-128-GCM 加密响应，2026-12-16 实测
/// 不登录、不付费能解韩剧与电影）。韩剧覆盖稀、常只有前几集，缺集/
/// 上游 Not Found 一律回 nil 落回其他线，不能拿最后一集冒充缺的集；
/// 画质未实测（只确认真流），勿称真 4K，按用户要求放 4K 档。
/// 直链 mpd/m3u8 两种都返回（VLC 播），不加 Referer（bilivideo 分片
/// 带 bilibili Referer 反而 403）；auth_key 短时效，每次播前现解、
/// 不缓存。App 签名/密钥常量绑当前 App 版本，站方换包/换证书就失效，
/// 失效时回 nil 自动落下一 rung。
///
/// 流活验证（2026-12-22，ZJ4K/CO4K 共用 validateStream）：解析成功
/// 不等于能播——实测《空枪》《南京照相馆》CO4K decode 都成功，但
/// 清单时好时坏回 402 DEPLOYMENT_DISABLED、清单能拉时首分片也
/// 超时/402/断连，竞速里抢赢把能播线挤掉、用户表现为无法播放 4K；
/// 同日《王牌对王牌第九季》CO4K 清单+首分片都活（分片在腾讯 CDN），
/// ZJ4K《空枪》清单/密钥/首分片都活。所以返回前必须验流：拉清单
/// 头部（Range 限量）认 #EXTM3U/<MPD，再拉首分片（m3u8 首个分片、
/// 主清单先落到子清单；mpd 推导 init/首段，推导不出只认清单不误杀），
/// 死流回 nil 并记 ladderLog 原因，竞速落到能播线。只带 iPhone UA、
/// 不加 Referer，与播放口径一致；清单 Content-Type 不可信（实测
/// 活清单标 image/png、application/x-mpeg），只认 body。
enum DduoSource {
    static let base = "https://dduotv01.top"
    /// ZJ4K decode 域名（2026-12-25 上海国内 IP 实测：网页入口
    /// dduotv01.top 已死，但路线通真 4K——token 改走 App 详情
    /// （appSearch/appDetail），decode 改走 duoduotv.top）。
    private static let decodeBase = "https://duoduotv.top"

    /// 两个头都写死在站方 JS bundle 里，是静态常量；
    /// 缺头时所有接口回 {"code":456,"msg":"INVALID_LOGIN_USER"}，
    /// web-sign 过期（站方轮换）回 457 INCORRECT_PASSWORD
    /// （2026-12-22 实测，换当前 bundle 的值后恢复）。
    private static let webSign = "ddtvf65f3a83d8d9ad6f"
    private static let xClient = "8f3d2a1c7b6e5d4c9a0b1f2e3d4c5b6a"

    /// 签名常量（WASM 里 baked 的）：finger 与 sk。
    private static let finger = "WF-2c064bc5b3400788f31b848849bc3a60f835423ba2dfe69d7ea93974c216e4f2"
    private static let sk = "WEB-50a8e9c84a1dc05669a692ded99a2dac46527229e607a7be15db88dbc59059d1"
    private static let nonce = "00000000000000000000000000000000"
    private static let clientID = "com.web.player"
    private static let sourceName = "zijianm3u8"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config)
    }()

    struct SearchHit {
        let id: String
        let name: String
        let year: String?
    }

    struct Episode {
        let name: String
        let token: String
    }

    /// ZJ4K 解析入口：App 搜索 → App 详情取 zijian 组 token →
    /// POST duoduotv.top 解码拿 m3u8（网页入口已死，见 decodeBase）。
    /// 25 秒封顶；超时/无结果/解码失败都回 nil（梯子继续往下走）。
    /// allowCam=false（默认）时片名带枪版标记的结果不取。
    static func resolve4K(
        title: String, year: String?, partIndex: Int, allowCam: Bool = false
    ) async -> String? {
        await withTimeout(25) {
            let hits = try await appSearch(title: title)
            guard let hit = TitleMatch.pick(
                hits, name: \.name, year: \.year, title: title, videoYear: year,
                allowCam: allowCam)
            else { throw QualityError.notFound }
            let (froms, urls) = try await appDetail(vodId: hit.id)
            ladderLog("zj4k app-token groups=\(froms.joined(separator: ","))")
            guard let zi = froms.firstIndex(of: sourceName), zi < urls.count else {
                throw QualityError.notFound
            }
            let episodes = parseEpisodes(urls[zi])
            guard let ep = episode(episodes, partIndex: partIndex) else {
                throw QualityError.notFound
            }
            // decode 间歇性回“解码失败”（2026-12-18 实测 7 次里 1 次），
            // 重试一次，成功率明显好于直接落下一 rung。
            let playURL: String
            do {
                playURL = try await decode(token: ep.token)
            } catch {
                if Task.isCancelled { throw QualityError.timeout }
                ladderLog("zj4k decode retry")
                try? await Task.sleep(nanoseconds: 500_000_000)
                playURL = try await decode(token: ep.token)
            }
            // 解码成功还要验流活（清单+首分片可拉）才返回，
            // 死流回 nil 落下一 rung，不占竞速名额。
            guard await validateStream(playURL, label: "zj4k") else {
                throw QualityError.notFound
            }
            return playURL
        }
    }

    /// 集号取集：单集（电影）取唯一那集；多集按位置取，越界取最后一集。
    /// 电影的两集是普通话版/粤语版，partIndex 0 取普通话版。
    private static func episode(_ episodes: [Episode], partIndex: Int) -> Episode? {
        guard !episodes.isEmpty else { return nil }
        if episodes.count == 1 { return episodes[0] }
        return episodes[min(partIndex, episodes.count - 1)]
    }

    // MARK: - CO4K（App 接口）

    /// App 接口域名：主 duoduotv.top，请求失败时同路径兜底
    /// dduotv01.top（同后端，实测响应一致）。ZJ4K 网页端仍用 base。
    private static let appBases = ["https://duoduotv.top", "https://dduotv01.top"]
    private static let appID = "com.sunshine.tv"
    private static let appVersionCode = "8"
    private static let appVersionName = "1.6.1"
    private static let co4kSourceName = "CO4K"

    // App 签名/解密常量（绑当前 App 版本，换包需更新）：分片字节
    // 数组 + XOR 混淆，运行时拼装，不明文整串存放。
    private static let appSeed: [UInt8] = [
        0x6D, 0x2A, 0xC4, 0x19, 0x87, 0xF0, 0x35, 0x5B,
        0xA2, 0x0E, 0xD9, 0x64, 0x71, 0xB8, 0x23, 0x9C,
    ]
    private static let appFingerBlob: [[UInt8]] = [
        [0x98, 0xD7, 0x75, 0xAB, 0x66, 0x85, 0x0F, 0x74],
        [0xD8, 0x9C, 0x1B, 0xCB, 0xCE, 0x21, 0x55, 0xCF],
        [0x5D, 0x58, 0x50, 0xAE, 0x5C, 0x06, 0xDA, 0x50],
        [0xFF, 0x3B, 0xBB, 0xF5, 0xBD, 0x61, 0xD4, 0x80],
        [0x5B, 0x74, 0x80, 0x0E, 0x05, 0x50, 0xE8, 0xA6],
        [0xBA, 0x4B, 0xFE, 0x25, 0x13, 0x31, 0x80, 0x5B],
        [0xF8, 0x38, 0xFC, 0x3A, 0xF1, 0x11, 0xB8, 0x80],
        [0x6C, 0xE9, 0xDE, 0x5D, 0x5F, 0xC2, 0xB7, 0x20],
        [0xB3, 0x92, 0x59],
    ]
    private static let appSKBlob: [[UInt8]] = [
        [0x67, 0x25, 0x8A, 0x65, 0xCB, 0x56, 0xA6, 0xA6],
        [0x7E],
    ]
    private static let appKeyBlob: [[UInt8]] = [
        [0xEF, 0xC3, 0x50, 0xDC, 0x09, 0xD4, 0x14, 0x61, 0xF9, 0x90, 0x0C, 0xEA, 0xB4, 0x3A, 0x02, 0xA2],
        [0x1C, 0x37, 0x59, 0x93, 0x36, 0x0B, 0xF9, 0x3B, 0x92, 0x68, 0xDA, 0xFE, 0xE6, 0x07, 0xCA, 0xAF],
        [0x5C, 0x61, 0xBE, 0x65, 0x62, 0x75, 0xF6, 0xCA, 0x8C, 0x25, 0xEF, 0x09, 0x1E, 0x56, 0xA0, 0x48],
        [0xA6, 0x5C, 0xE1, 0x76, 0x91, 0x68, 0x98, 0x95, 0x7A, 0xCF, 0xBB, 0x46, 0x0F, 0xAB, 0xB2, 0x05],
        [0xA3, 0x80, 0x0B, 0x1E, 0xC7, 0x90, 0x49, 0xA1, 0x2B, 0xDC, 0x41, 0xB0, 0x76, 0xF4, 0x5D, 0xE9],
        [0xCE, 0xFD, 0x09, 0xCC, 0xF3, 0xDE, 0x30, 0x7B, 0xCF, 0xB6, 0x1D, 0xAB, 0xA4, 0xC0, 0x14, 0xFD],
        [0x05, 0x26, 0x6A, 0xAB, 0x26, 0x36, 0x35, 0x0B, 0xD0, 0x79, 0x2C, 0xCB, 0xC6, 0x15, 0xD8, 0xBC],
        [0x64, 0x12, 0xBD, 0xB7, 0x59, 0x20, 0xCA, 0xD0, 0xB5, 0x1B, 0xF0, 0x1E, 0xC6, 0x63, 0xF2, 0x51],
        [0x60, 0x4C, 0xCC, 0x4E, 0x84, 0x5B, 0x94, 0xE4, 0x79, 0x1B, 0x8A, 0x7C, 0x25, 0xB7, 0xA1, 0x0D],
        [0x8A, 0xB7, 0xDB, 0x05, 0xB9, 0x9F, 0x66, 0xB5, 0x08, 0xE8, 0x5C, 0x7A, 0x6D, 0x8A, 0x5F, 0x37],
        [0xCD, 0xE3, 0x35, 0xE1, 0xE2, 0xF3, 0x6C, 0x46, 0x1F, 0xA6, 0x61, 0x80, 0x8C, 0xD1, 0x01, 0xFC],
        [0x27, 0xD0, 0x7F, 0xF6, 0x18, 0xE2, 0x12, 0x12, 0xF4, 0x5C, 0x3E, 0xC4, 0x8F, 0x21, 0x30, 0x8F],
        [0x22, 0x0D, 0x8D, 0x95, 0x42, 0x01, 0xC9, 0x24, 0xBD, 0x5E, 0xCC, 0x36, 0xFC, 0x7A, 0xFE, 0x55],
        [0x4F, 0x71, 0x83, 0x4A, 0x78, 0x48, 0xBA, 0xF0, 0x52, 0x28, 0x9E, 0x25, 0x2A, 0x40, 0x90, 0x7D],
        [0x98, 0xA6, 0xFE, 0x39, 0xA9, 0xBB, 0xB4, 0x86, 0x7B, 0xD9, 0xA0, 0x76, 0x79, 0x96, 0x5D, 0x3F],
        [0xED, 0x9C, 0x26, 0x2D, 0xD4, 0xAA, 0x46, 0x54, 0x3A, 0x8F, 0x7A, 0x9E, 0x4F, 0xEB, 0x6B, 0xD8],
        [0xEA, 0xC2, 0x4F, 0xC0, 0x01, 0xD6, 0x01, 0x6B, 0xF9, 0x84, 0x0B, 0xE2, 0xBF, 0x37, 0x20, 0x94],
        [0x09, 0x3D, 0x5C, 0x8B, 0x35, 0x11, 0xE3, 0x31, 0x97, 0x6A, 0xD0, 0xFC, 0xE7, 0x06, 0xCA, 0xAC],
        [0x5E, 0x67, 0xA5, 0x61, 0x67, 0x6F, 0xEA, 0xCA, 0x98, 0x3E, 0xEA, 0x1B, 0x00, 0x54, 0x82, 0x75],
        [0xB6, 0x56, 0xF7, 0x6C, 0x98, 0x64, 0x86, 0x97, 0x72, 0xC8, 0xBF, 0x5B, 0x06, 0xA7, 0xAB, 0x1F],
        [0xBA, 0x8C, 0x10, 0x0E, 0xC3, 0x9B, 0x49, 0xA5, 0x3B, 0xC4, 0x41, 0xA8, 0x78, 0xF0, 0x78, 0xDB],
        [0xD0, 0xF1, 0x1F, 0xD6, 0xF2, 0xC2, 0x32, 0x7B, 0xC1, 0xA9, 0x1C, 0xBE, 0xAA, 0xC5, 0x0A, 0xEF],
        [0x1F, 0x20, 0x6B, 0xA3, 0x29, 0x21, 0x34, 0x00, 0xE4, 0x58, 0x2E, 0xE1, 0xF6, 0x10, 0xC4, 0xA7],
        [0x75, 0x13, 0xB9, 0xAC, 0x51, 0x25, 0xDE, 0xD6, 0xA3, 0x16, 0xF0, 0x18, 0xDD, 0x66, 0xEB, 0x4F],
        [0x76, 0x42, 0xCD, 0x41, 0x83, 0x50, 0x8E, 0xEB, 0x4A, 0x39, 0x8A, 0x56, 0x17, 0xBB, 0xBD, 0x18],
        [0x93, 0xB6, 0xDC, 0x07, 0xB7, 0x99, 0x78, 0xB7, 0x0F, 0xE0, 0x51, 0x7C, 0x6D, 0x87, 0x54, 0x3F],
        [0xD7, 0xED, 0x3E, 0xFB, 0xE5, 0xEC, 0x74, 0x41, 0x3B, 0x99, 0x60, 0xA8, 0xB9, 0xD1, 0x1D, 0xF4],
        [0x2C, 0xD0, 0x60, 0xED, 0x18, 0xE6, 0x19, 0x12, 0xE3, 0x5B, 0x3E, 0xDE, 0x90, 0x2B, 0x2A, 0x85],
        [0x2C, 0x03, 0x85, 0x9C, 0x42, 0x14, 0xD3, 0x2A, 0xB9, 0x5A, 0xCD, 0x14, 0xC3, 0x71, 0xE2, 0x5F],
        [0x4B, 0x7C, 0x81, 0x4F, 0x74, 0x51, 0xB9, 0xF4, 0x57, 0x2F, 0x9A, 0x3E, 0x2E, 0x47, 0x9F, 0x66],
    ]

    /// 还原混淆分片：逐字节 XOR 种子流 + salt + 位置流。
    private static func appUnmask(_ fragments: [[UInt8]], salt: UInt8) -> [UInt8] {
        var out: [UInt8] = []
        var index = 0
        for fragment in fragments {
            for byte in fragment {
                out.append(
                    byte ^ appSeed[index % appSeed.count] ^ salt
                        ^ UInt8(truncatingIfNeeded: index * 29))
                index += 1
            }
        }
        return out
    }

    private static var appFinger: String {
        String(bytes: appUnmask(appFingerBlob, salt: 0xA6), encoding: .utf8) ?? ""
    }

    private static var appSK: String {
        String(bytes: appUnmask(appSKBlob, salt: 0x59), encoding: .utf8) ?? ""
    }

    /// 响应解密密钥：30 把 AES-128 密钥拼成一条混淆流，
    /// 按响应头序号取对应 16 字节。
    private static func appKey(index: Int) -> SymmetricKey? {
        let all = appUnmask(appKeyBlob, salt: 0xC3)
        let start = index * 16
        guard index >= 0, start + 16 <= all.count else { return nil }
        return SymmetricKey(data: Data(all[start..<(start + 16)]))
    }

    /// CO4K 解析入口：App 搜索 → 详情取 CO4K 组 → 该集 token →
    /// App 解码拿直链（mpd/m3u8 都返回，VLC 播）。约 40 秒封顶；
    /// 无 CO4K 组/缺集/Not Found/解码失败都回 nil（梯子继续往下走）。
    /// auth_key 短时效，每次调用现解、不缓存。
    /// allowCam=false（默认）时片名带枪版标记的结果不取。
    static func resolveCO4K(
        title: String, year: String?, partIndex: Int, allowCam: Bool = false
    ) async -> String? {
        await withTimeout(40) {
            let hits = try await appSearch(title: title)
            guard let hit = TitleMatch.pick(
                hits, name: \.name, year: \.year, title: title, videoYear: year,
                allowCam: allowCam)
            else { throw QualityError.notFound }
            let (froms, urls) = try await appDetail(vodId: hit.id)
            guard let ci = froms.firstIndex(of: co4kSourceName), ci < urls.count else {
                throw QualityError.notFound
            }
            let episodes = parseCO4KEpisodes(urls[ci])
            guard let ep = co4kEpisode(episodes, partIndex: partIndex) else {
                throw QualityError.notFound
            }
            let playURL = try await appDecode(token: ep.token)
            // CO4K 保留但必须验流活（2026-12-25 实测《仙逆》真 4K、
            // 《空枪》只有 720P，档名照旧标 4K 档不冒充实测分辨率；
            // 2026-12-22 流已死却抢赢竞速）：死流回 nil 落到能播线。
            guard await validateStream(playURL, label: "co4k") else {
                throw QualityError.notFound
            }
            return playURL
        }
    }

    /// CO4K 集号取集：先按集名里的集号数字匹配（「第N期/集/话」，
    /// 排除加更/特辑/发布会等非正片条目），匹配不到再按位置取。
    /// 2026-12-18 实测《王牌对王牌第九季》CO4K 组顺序是
    /// 发布会→第1期→第1期加更→第2期…共 27 条，按位置取
    /// partIndex=0 拿到的是发布会、越往后错得越多。
    /// partIndex 超出且无集号匹配回 nil（CO4K 常只有前几集，
    /// 不能拿最后一集冒充缺的集，落回其他线）；单集且集名不是
    /// 「第N集」式（电影正片/语言版）取唯一那集。
    private static func co4kEpisode(_ episodes: [Episode], partIndex: Int) -> Episode? {
        guard partIndex >= 0, !episodes.isEmpty else { return nil }
        let want = partIndex + 1
        let numbered = episodes.compactMap { ep -> (Int, Episode)? in
            guard let n = episodeNumber(in: ep.name) else { return nil }
            return (n, ep)
        }
        if !numbered.isEmpty {
            // 同集号多条（正片+加更同号）取不带非正片标记的那条。
            let hits = numbered.filter { $0.0 == want }.map(\.1)
            if let hit = hits.first(where: { !isNonMainName($0.name) }) ?? hits.first {
                return hit
            }
            return nil
        }
        if partIndex < episodes.count { return episodes[partIndex] }
        if episodes.count == 1, !isEpisodicName(episodes[0].name) {
            return episodes[0]
        }
        return nil
    }

    /// 集名里的集号：「20250829第1期」→1、「第12集」→12；没有回 nil。
    private static func episodeNumber(in name: String) -> Int? {
        guard let match = firstMatch(pattern: #"第\s*(\d+)\s*[期集话]"#, in: name)
        else { return nil }
        return Int(match)
    }

    /// 非正片条目标记（加更/特辑/发布会等），同集号时排在正片后面。
    private static func isNonMainName(_ name: String) -> Bool {
        ["加更", "特辑", "发布会", "花絮", "预告", "番外", "七天乐", "纯享", "幕后"]
            .contains { name.contains($0) }
    }

    /// 集名是否「第N集」式（剧集单集不能当电影唯一集冒充后面集数）。
    private static func isEpisodicName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("第") && trimmed.contains("集")
    }

    /// CO4K 组分集：每集是 `集名$token`，`#` 分集；token 原样保留
    ///（不像 zijian 组有固定前缀，不做前缀过滤）。
    private static func parseCO4KEpisodes(_ group: String) -> [Episode] {
        group.components(separatedBy: "#").compactMap { part in
            let pieces = part.split(separator: "$", maxSplits: 1, omittingEmptySubsequences: false)
            guard pieces.count == 2 else { return nil }
            let token = String(pieces[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { return nil }
            return Episode(name: String(pieces[0]), token: token)
        }
    }

    /// GET /api.php/app/search/index?wd=&page=1&limit=10 → data 数组
    ///（vod_id/vod_name/vod_year…，vod_id 可能是数字）。
    private static func appSearch(title: String) async throws -> [SearchHit] {
        let top = try await appGET(
            path: "/api.php/app/search/index",
            query: [("wd", title), ("page", "1"), ("limit", "10")])
        guard let code = appCode(top), code == 1 || code == 200,
            let items = appDataItems(top)
        else { throw QualityError.invalidResponse }
        return items.compactMap { item in
            guard let id = qualityStringValue(item["vod_id"]),
                let name = item["vod_name"] as? String, !name.isEmpty
            else { return nil }
            return SearchHit(id: id, name: name, year: qualityStringValue(item["vod_year"]))
        }
    }

    /// GET /api.php/app/vod/get_detail?vod_id= → data[0].vod_play_from /
    /// vod_play_url，`$$$` 分组，与网页端同格式。
    private static func appDetail(vodId: String) async throws -> ([String], [String]) {
        let top = try await appGET(
            path: "/api.php/app/vod/get_detail",
            query: [("vod_id", vodId)])
        guard let code = appCode(top), code == 1 || code == 200,
            let first = appDataItems(top)?.first,
            let from = first["vod_play_from"] as? String,
            let playURL = first["vod_play_url"] as? String
        else { throw QualityError.invalidResponse }
        return (
            from.components(separatedBy: "$$$"),
            playURL.components(separatedBy: "$$$")
        )
    }

    /// GET /api.php/app/decode/url/?url=<token>&vodFrom=CO4K&_t=<毫秒戳>
    ///（路径尾斜杠照 App 原样）→ code=1 且 data 是 http 直链才返回；
    /// code=0 Not Found（上游无源）回抛，入口转 nil 落回其他线。
    private static func appDecode(token: String) async throws -> String {
        let top = try await appGET(
            path: "/api.php/app/decode/url/",
            query: [
                ("url", token),
                ("vodFrom", co4kSourceName),
                ("_t", String(Int(Date().timeIntervalSince1970 * 1000))),
            ])
        guard appCode(top) == 1,
            let playURL = top["data"] as? String,
            playURL.hasPrefix("http://") || playURL.hasPrefix("https://")
        else { throw QualityError.notFound }
        return playURL
    }

    /// App 接口 GET：带签名头，响应按 mcg821-a 序号 AES-128-GCM
    /// 解密 JSON（无序号头则尝试明文 JSON）。主域名请求/解密失败时
    /// 同路径兜底另一域名；拿到合法 JSON（哪怕 code=0）就直接返回，
    /// 不再兜底重试。
    private static func appGET(
        path: String, query: [(String, String)]
    ) async throws -> [String: Any] {
        for base in appBases {
            guard let url = appURL(base: base, path: path, query: query) else { continue }
            var request = URLRequest(
                url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            for (field, value) in appHeaders() {
                request.setValue(value, forHTTPHeaderField: field)
            }
            guard let (data, response) = try? await session.data(for: request),
                let http = response as? HTTPURLResponse,
                (200..<300).contains(http.statusCode),
                let top = appDecryptJSON(data: data, response: http)
            else { continue }
            return top
        }
        throw QualityError.invalidResponse
    }

    /// 查询串严格百分号编码（token/片名里的 +、/、= 等都编码，
    /// 避免服务端把 + 解成空格之类的问题）。
    private static func appURL(
        base: String, path: String, query: [(String, String)]
    ) -> URL? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let encoded = query.map { pair in
            let key = pair.0.addingPercentEncoding(withAllowedCharacters: allowed) ?? pair.0
            let value = pair.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? pair.1
            return "\(key)=\(value)"
        }.joined(separator: "&")
        return URL(string: base + path + "?" + encoded)
    }

    /// App 签名头（每请求现生成）：nonce = SHA256(随机 UUID) hex
    /// 前 8 大写 + 8 位随机数字；sign = SHA256("finger=…&id=…&
    /// nonce=…&sk=…&time=…&v=8") 大写 hex。device-id/brand/model
    /// 填随机/unknown 即可（实测无设备校验），不登录不带 token。
    private static func appHeaders() -> [(String, String)] {
        let timeMs = Int(Date().timeIntervalSince1970 * 1000)
        let deviceID = UUID().uuidString.lowercased()
        let nonceHead = SHA256.hash(data: Data(deviceID.utf8))
            .prefix(4).map { String(format: "%02X", $0) }.joined()
        let nonceTail = (0..<8).map { _ in String(Int.random(in: 0...9)) }.joined()
        let nonce = nonceHead + nonceTail
        let plain =
            "finger=\(appFinger)&id=\(appID)&nonce=\(nonce)&sk=\(appSK)"
            + "&time=\(timeMs)&v=\(appVersionCode)"
        let sign = SHA256.hash(data: Data(plain.utf8))
            .map { String(format: "%02X", $0) }.joined()
        return [
            ("x-aid", appID),
            ("x-ave", appVersionCode),
            ("x-time", String(timeMs)),
            ("x-nonc", nonce),
            ("x-sign", sign),
            ("x-device-id", deviceID),
            ("x-device-brand", "unknown"),
            ("x-device-model", "unknown"),
            ("x-update-id", "embedded"),
            ("x-avn", appVersionName),
            ("Accept", "application/json"),
            ("User-Agent", "okhttp/4.12.0"),
        ]
    }

    /// 响应解密：头 mcg821-a 是密钥序号（0..29，服务端随机选），
    /// body 前 12 字节 IV、尾 16 字节 GCM tag、中间密文，明文 JSON；
    /// 无序号头则尝试明文 JSON。失败回 nil（调用方兜底另一域名）。
    private static func appDecryptJSON(
        data: Data, response: HTTPURLResponse
    ) -> [String: Any]? {
        let plain: Data
        if let indexText = response.value(forHTTPHeaderField: "mcg821-a") {
            guard let index = Int(indexText.trimmingCharacters(in: .whitespaces)),
                let key = appKey(index: index),
                data.count > 12 + 16,
                let nonce = try? AES.GCM.Nonce(data: data.prefix(12)),
                let box = try? AES.GCM.SealedBox(
                    nonce: nonce,
                    ciphertext: data.dropFirst(12).dropLast(16),
                    tag: data.suffix(16)),
                let opened = try? AES.GCM.open(box, using: key)
            else { return nil }
            plain = opened
        } else {
            plain = data
        }
        return (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any]
    }

    /// JSON code 可能是数字也可能是字符串，统一转 Int。
    private static func appCode(_ top: [String: Any]) -> Int? {
        if let number = top["code"] as? NSNumber { return number.intValue }
        if let text = top["code"] as? String { return Int(text) }
        return nil
    }

    /// data 可能是数组（搜索/详情实测形态），也兜底单字典形态。
    private static func appDataItems(_ top: [String: Any]) -> [[String: Any]]? {
        if let items = top["data"] as? [[String: Any]] { return items }
        if let item = top["data"] as? [String: Any] { return [item] }
        return nil
    }

    /// zijian 组分集：每集是 `第N集$zijian_<token>`（电影是
    /// `普通话版$zijian_<token>#粤语版$zijian_<token>`）。
    private static func parseEpisodes(_ group: String) -> [Episode] {
        group.components(separatedBy: "#").compactMap { part in
            let pieces = part.split(separator: "$", maxSplits: 1, omittingEmptySubsequences: false)
            guard pieces.count == 2 else { return nil }
            let token = String(pieces[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard token.hasPrefix("zijian_") else { return nil }
            return Episode(name: String(pieces[0]), token: token)
        }
    }

    /// POST duoduotv.top/api.php/web/decode/url
    /// （application/x-protobuf）→ protobuf {code:1, msg:"解码成功",
    /// data: m3u8 URL}。token 来自 App 详情 zijian 组。
    private static func decode(token: String) async throws -> String {
        let timeMs = Int(Date().timeIntervalSince1970 * 1000)
        let body = buildDecodeRequest(token: token, timeMs: timeMs)
        guard let url = URL(string: decodeBase + "/api.php/web/decode/url") else {
            throw QualityError.invalidResponse
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/x-protobuf", forHTTPHeaderField: "Content-Type")
        request.setValue(webSign, forHTTPHeaderField: "web-sign")
        request.setValue(xClient, forHTTPHeaderField: "X-Client")
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
            let playURL = parseDecodeResponse(data), playURL.hasPrefix("http")
        else { throw QualityError.invalidResponse }
        return playURL
    }

    /// 签名：SHA256("finger={finger}&id=com.web.player&nonce={32 个 0}
    /// &sk={sk}&time={毫秒戳}&v=1")，大写 hex。只绑时间戳，不绑 token/源名。
    private static func sign(timeMs: Int) -> String {
        let plain = "finger=\(finger)&id=\(clientID)&nonce=\(nonce)&sk=\(sk)&time=\(timeMs)&v=1"
        return SHA256.hash(data: Data(plain.utf8)).map { String(format: "%02X", $0) }.joined()
    }

    // MARK: - 流活验证（ZJ4K/CO4K 共用）

    /// 探活 UA 与橘子探活同口径；不加 Referer（CO4K bilivideo
    /// 分片带 Referer 反而 403，播放也不带）。
    private static let probeUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    private struct HeadFetch {
        let status: Int
        let contentType: String
        let data: Data
        let finalURL: URL
    }

    private enum HeadResult {
        case ok(HeadFetch)
        case fail(String)
    }

    /// 返回前验流活：12 秒封顶，死流记 ladderLog 原因回 false，
    /// 调用方回 nil 让竞速落到能播线。活流只多两次限量请求
    /// （清单头部 + 首分片头 1KB），不下整段。
    private static func validateStream(_ urlString: String, label: String) async -> Bool {
        let started = Date()
        let alive = await withTimeout(12) { await streamAlive(urlString, label: label) }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        if alive == true {
            ladderLog("\(label) stream alive host=\(ladderHost(urlString)) \(ms)ms")
            return true
        }
        if alive == nil {
            ladderLog(
                "\(label) stream dead reason=validate-timeout host=\(ladderHost(urlString)) \(ms)ms")
        }
        return false
    }

    private static func streamAlive(_ urlString: String, label: String) async -> Bool {
        guard let url = probeURL(urlString) else {
            ladderLog("\(label) stream dead reason=bad-url host=\(ladderHost(urlString))")
            return false
        }
        switch await fetchHead(url, rangeEnd: 65_535, cap: 65_536) {
        case .fail(let reason):
            ladderLog("\(label) stream dead reason=manifest-\(reason) host=\(ladderHost(urlString))")
            return false
        case .ok(let head):
            guard (200..<300).contains(head.status) else {
                ladderLog(
                    "\(label) stream dead reason=manifest-http-\(head.status) host=\(ladderHost(urlString))")
                return false
            }
            var text = String(data: head.data, encoding: .utf8) ?? ""
            if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("#EXTM3U") || text.contains("#EXTINF") {
                return await hlsAlive(
                    playlist: text, baseURL: head.finalURL, label: label, depth: 0)
            }
            if text.prefix(1024).contains("<MPD") {
                return await mpdAlive(mpd: text, baseURL: head.finalURL, label: label)
            }
            // 不是清单但是直链媒体（MP4/TS 头）也算活，不误杀。
            if looksLikeDirectMedia(head.data) { return true }
            ladderLog(
                "\(label) stream dead reason=manifest-not-playlist ct=\(head.contentType) host=\(ladderHost(urlString))")
            return false
        }
    }

    /// HLS 验活：主清单先落到第一个子清单，再拉首分片头 1KB。
    /// 清单能拉不算活（2026-12-22 CO4K 清单活、分片死实测），
    /// 必须分片也回 2xx 非空非错误页。
    private static func hlsAlive(
        playlist: String, baseURL: URL, label: String, depth: Int
    ) async -> Bool {
        let lines = playlist.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let firstURI = lines.first { !$0.isEmpty && !$0.hasPrefix("#") }
        if playlist.contains("#EXT-X-STREAM-INF"), depth == 0 {
            guard let firstURI, let variantURL = resolveURL(firstURI, base: baseURL) else {
                ladderLog("\(label) stream dead reason=master-no-variant host=\(baseURL.host ?? "?")")
                return false
            }
            switch await fetchHead(variantURL, rangeEnd: 65_535, cap: 65_536) {
            case .fail(let reason):
                ladderLog("\(label) stream dead reason=variant-\(reason) host=\(variantURL.host ?? "?")")
                return false
            case .ok(let head):
                guard (200..<300).contains(head.status),
                    let text = String(data: head.data, encoding: .utf8),
                    text.contains("#EXTM3U") || text.contains("#EXTINF")
                else {
                    ladderLog(
                        "\(label) stream dead reason=variant-http-\(head.status) host=\(variantURL.host ?? "?")")
                    return false
                }
                return await hlsAlive(
                    playlist: text, baseURL: head.finalURL, label: label, depth: depth + 1)
            }
        }
        // 首分片；没有分片行时退到 EXT-X-MAP 的 init 段。
        let segmentURI = firstURI
            ?? firstMatch(pattern: #"#EXT-X-MAP:[^\n]*URI="([^"]+)""#, in: playlist)
        guard let segmentURI, let segmentURL = resolveURL(segmentURI, base: baseURL) else {
            ladderLog("\(label) stream dead reason=empty-playlist host=\(baseURL.host ?? "?")")
            return false
        }
        return await probeSegment(segmentURL, label: label)
    }

    /// DASH 验活：推导 init/首段并探活；推导不出（$Time$ 模板、
    /// 清单头部截断等）只认清单本身，不误杀活流。
    private static func mpdAlive(mpd: String, baseURL: URL, label: String) async -> Bool {
        guard let segmentURL = mpdFirstSegmentURL(mpd: mpd, baseURL: baseURL) else {
            ladderLog("\(label) mpd segment underivable, manifest only host=\(baseURL.host ?? "?")")
            return true
        }
        return await probeSegment(segmentURL, label: label)
    }

    /// mpd 首段 URL：SegmentURL 直给优先；否则 SegmentTemplate 的
    /// initialization（无则 media）代入首个 Representation 的
    /// id/bandwidth 与 startNumber。还有未代入的 $…$ 回 nil。
    private static func mpdFirstSegmentURL(mpd: String, baseURL: URL) -> URL? {
        var base = baseURL
        if let baseText = firstMatch(pattern: #"<BaseURL>([^<]+)</BaseURL>"#, in: mpd)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            let resolved = resolveURL(xmlUnescape(baseText), base: baseURL)
        {
            base = resolved
        }
        if let media = firstMatch(pattern: #"<SegmentURL[^>]*\bmedia="([^"]+)""#, in: mpd) {
            return resolveURL(xmlUnescape(media), base: base)
        }
        guard let templateAttrs = firstMatch(pattern: #"<SegmentTemplate([^>]*)>"#, in: mpd),
            let template = xmlAttr("initialization", in: templateAttrs)
                ?? xmlAttr("media", in: templateAttrs)
        else { return nil }
        var segment = xmlUnescape(template)
        let representationAttrs = firstMatch(pattern: #"<Representation([^>]*)>"#, in: mpd) ?? ""
        if let id = xmlAttr("id", in: representationAttrs) {
            segment = segment.replacingOccurrences(of: "$RepresentationID$", with: id)
        }
        if let bandwidth = xmlAttr("bandwidth", in: representationAttrs) {
            segment = segment.replacingOccurrences(of: "$Bandwidth$", with: bandwidth)
        }
        let startNumber = Int(xmlAttr("startNumber", in: templateAttrs) ?? "") ?? 1
        // $Number%05d$ 式带格式代入，再代普通 $Number$。
        if let format = firstMatch(pattern: #"\$Number%0(\d+)d\$"#, in: segment),
            let width = Int(format)
        {
            let padded = String(format: "%0\(width)d", startNumber)
            segment = segment.replacingOccurrences(
                of: "$Number%0\(format)d$", with: padded)
        }
        segment = segment.replacingOccurrences(of: "$Number$", with: String(startNumber))
        segment = segment.replacingOccurrences(of: "$$", with: "$")
        guard !segment.contains("$") else { return nil }
        return resolveURL(segment, base: base)
    }

    private static func xmlAttr(_ name: String, in attrs: String) -> String? {
        firstMatch(pattern: "\\b\(name)=\"([^\"]*)\"", in: attrs)
    }

    private static func xmlUnescape(_ text: String) -> String {
        text.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }

    /// 首分片探活：Range 只取头 1KB（无 Range 拉整段会被大分片/
    /// 截断误判，2026-12-22 ZJ4K 首分片 5.5MB 实测）。2xx + 非空 +
    /// 不是 HTML/纯文本错误页才算活；AES 加密分片是任意字节，
    /// 不能按 TS 同步字节判。
    private static func probeSegment(_ url: URL, label: String) async -> Bool {
        switch await fetchHead(url, rangeEnd: 1023, cap: 1024) {
        case .fail(let reason):
            ladderLog("\(label) stream dead reason=segment-\(reason) host=\(url.host ?? "?")")
            return false
        case .ok(let head):
            guard (200..<300).contains(head.status) else {
                ladderLog(
                    "\(label) stream dead reason=segment-http-\(head.status) host=\(url.host ?? "?")")
                return false
            }
            guard !head.data.isEmpty else {
                ladderLog("\(label) stream dead reason=segment-empty host=\(url.host ?? "?")")
                return false
            }
            guard !isErrorBody(head.data, contentType: head.contentType) else {
                ladderLog(
                    "\(label) stream dead reason=segment-error-body ct=\(head.contentType) host=\(url.host ?? "?")")
                return false
            }
            return true
        }
    }

    /// 错误页识别：HTML 一律死；text/plain 且全是可打印 ASCII
    /// （如 "Payment required"）死。分片标成 text/plain 但 body
    /// 是二进制的不误杀。
    private static func isErrorBody(_ data: Data, contentType: String) -> Bool {
        let type = contentType.lowercased()
        if type.contains("text/html") { return true }
        let head = String(data: data.prefix(64), encoding: .utf8)?.lowercased() ?? ""
        if head.hasPrefix("<!doctype") || head.hasPrefix("<html") { return true }
        if type.contains("text/plain"),
            data.allSatisfy({ $0 == 0x09 || $0 == 0x0A || $0 == 0x0D || ($0 >= 0x20 && $0 <= 0x7E) })
        {
            return true
        }
        return false
    }

    private static func looksLikeDirectMedia(_ data: Data) -> Bool {
        if data.first == 0x47 { return true }  // MPEG-TS
        if data.count >= 8, data[4...7].elementsEqual(Data("ftyp".utf8)) { return true }
        if data.starts(with: Data("ID3".utf8)) { return true }
        return false
    }

    /// 限量 GET 头部：Range + 读满 cap 就停（服务端不理 Range 时
    /// 也不会把整份清单/整段下下来）。已读到数据后中途截断不判死，
    /// 头部够判断了；一字节没读到就失败才算 fail。单请求 5 秒。
    private static func fetchHead(_ url: URL, rangeEnd: Int, cap: Int) async -> HeadResult {
        var request = URLRequest(
            url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.setValue("bytes=0-\(rangeEnd)", forHTTPHeaderField: "Range")
        request.setValue(probeUserAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { return .fail("no-http") }
            var data = Data()
            data.reserveCapacity(min(cap, 65_536))
            do {
                for try await byte in bytes {
                    data.append(byte)
                    if data.count >= cap { break }
                }
            } catch {
                if data.isEmpty { return .fail(errorReason(error)) }
            }
            return .ok(
                HeadFetch(
                    status: http.statusCode,
                    contentType: http.value(forHTTPHeaderField: "Content-Type") ?? "",
                    data: data,
                    finalURL: http.url ?? url))
        } catch {
            return .fail(errorReason(error))
        }
    }

    private static func errorReason(_ error: Error) -> String {
        if error is CancellationError { return "cancelled" }
        if let urlError = error as? URLError {
            return urlError.code == .timedOut ? "timeout" : "urlerror-\(urlError.code.rawValue)"
        }
        return "error"
    }

    private static func probeURL(_ urlString: String) -> URL? {
        if let url = URL(string: urlString), url.scheme != nil, url.host != nil {
            return url
        }
        guard
            let encoded = urlString.addingPercentEncoding(
                withAllowedCharacters: .urlQueryAllowed)
        else { return nil }
        return URL(string: encoded)
    }

    private static func resolveURL(_ string: String, base: URL) -> URL? {
        if let url = URL(string: string, relativeTo: base)?.absoluteURL,
            url.scheme != nil, url.host != nil
        {
            return url
        }
        guard
            let encoded = string.addingPercentEncoding(
                withAllowedCharacters: .urlQueryAllowed)
        else { return nil }
        return URL(string: encoded, relativeTo: base)?.absoluteURL
    }

    // MARK: - protobuf（手写，请求 212 字节；只用到 varint 与 length-delimited）

    private static func varint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        repeat {
            var b = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { b |= 0x80 }
            out.append(b)
        } while v != 0
        return out
    }

    private static func lengthField(_ number: Int, _ string: String) -> Data {
        var out = Data()
        out.append(UInt8((number << 3) | 2))
        let bytes = Data(string.utf8)
        out.append(varint(UInt64(bytes.count)))
        out.append(bytes)
        return out
    }

    private static func varintField(_ number: Int, _ value: UInt64) -> Data {
        var out = Data()
        out.append(UInt8((number << 3) | 0))
        out.append(varint(value))
        return out
    }

    /// 请求：字段 1=token、2=源名、3=时间戳毫秒、4=32 个 0、5=签名、
    /// 6=com.web.player、7=1。
    private static func buildDecodeRequest(token: String, timeMs: Int) -> Data {
        var out = Data()
        out.append(lengthField(1, token))
        out.append(lengthField(2, sourceName))
        out.append(varintField(3, UInt64(timeMs)))
        out.append(lengthField(4, nonce))
        out.append(lengthField(5, sign(timeMs: timeMs)))
        out.append(lengthField(6, clientID))
        out.append(varintField(7, 1))
        return out
    }

    /// 回包：字段 1=code（varint，1=成功）、2=msg、3=m3u8 URL。
    private static func parseDecodeResponse(_ data: Data) -> String? {
        var code: UInt64?
        var playURL: String?
        var index = data.startIndex
        func readVarint() -> UInt64? {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while index < data.endIndex {
                let byte = data[index]
                index = data.index(after: index)
                value |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return value }
                shift += 7
                if shift >= 64 { return nil }
            }
            return nil
        }
        while index < data.endIndex {
            guard let key = readVarint() else { return nil }
            let number = Int(key >> 3)
            let wire = key & 7
            switch wire {
            case 0:
                guard let value = readVarint() else { return nil }
                if number == 1 { code = value }
            case 2:
                guard let length = readVarint(),
                    length <= UInt64(data.endIndex - index)
                else { return nil }
                let end = data.index(index, offsetBy: Int(length))
                if number == 3 {
                    playURL = String(data: data[index..<end], encoding: .utf8)
                }
                index = end
            default:
                return nil
            }
        }
        guard code == 1, let url = playURL, !url.isEmpty else { return nil }
        return url
    }
}
