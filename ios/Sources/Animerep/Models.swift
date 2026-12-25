import Foundation

// MARK: - 服务端信封

struct GEnvelope<T: Decodable>: Decodable {
    let code: Int
    let message: String?
    let data: T?
}

// MARK: - 视频

/// continu 原始串解析成角标文字：服务端给的是 "170|周日18:40更" 这类
/// 内部格式（集数|更新时间），直接显示会把 |# 原始串露给用户。
/// 规则：首段是纯数字 → 「更新至N集」（已完结 →「全N集」）；
/// 已是「更新至N集/全N集/完结」等成品文案 → 只取首段；
/// 其余取第一个非空段并去掉 |# 分隔符；解析不出回 nil（不显示角标）。
func continuBadgeText(_ raw: String?, total: Int? = nil, isend: Int? = nil) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let segments = trimmed
        .split(whereSeparator: { $0 == "|" || $0 == "#" })
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
    guard let first = segments.first else { return nil }
    if let count = Int(first), count > 0 {
        return isend == 1 ? "全\(count)集" : "更新至\(count)集"
    }
    // 首段带集数文案（如「更新至12集」「第12集」）：原样用首段。
    if first.contains("集") || first.contains("完结") || first.contains("更新") {
        return first
    }
    // 首段只是更新时间（如「周日18:40更」）且没有集数：有 total 就用
    // total 拼集数，没有就显示这段更新时间，不露分隔符。
    if let total, total > 0 {
        return isend == 1 ? "全\(total)集" : "更新至\(total)集"
    }
    return first
}

struct Video: Decodable, Identifiable, Hashable {
    let id: Int
    let cid: Int?
    let name: String
    let ename: String?
    let area: String?
    let year: String?
    let continu: String?
    let total: Int?
    let isend: Int?
    let pic: String?
    let type: String?
    let content: String?
    let actor: String?
    let director: String?
    let hits: Int?
    let updated_at: String?
    let ischarge: Int?
    let gold: Double?

    /// 卡片角标：continu 解析成「更新至N集」，不露 |# 原始串。
    var continuBadge: String? {
        continuBadgeText(continu, total: total, isend: isend)
    }
}

struct VideoListData: Decodable {
    let total: Int
    let items: [Video]
}

struct Banner: Decodable, Identifiable {
    let id: Int
    let pid: Int?
    let oid: Int?
    let vid: Int
    let img: String
    let vname: String
    let continu: String?
    let content: String?
    let gold: Double?

    var continuBadge: String? { continuBadgeText(continu) }
}

struct Channel: Decodable, Identifiable {
    let id: Int
    let name: String
    let types: [String]?
    let years: [String]?
    let areas: [String]?
    let oid: Int?
    let pid: Int?
}

// MARK: - 详情

struct PlayGroup: Decodable {
    let play: String
    let play_zh: String?
    let single_clarity_display: Int?
    let oid: Int?
    let part: [String]
}

struct VideoDetail: Decodable {
    let id: Int
    let name: String
    let ename: String?
    let title: String?
    let area: String?
    let year: String?
    let continu: String?
    let total: Int?
    let isend: Int?
    let pic: String?
    let type: String?
    let content: String?
    let actor: String?
    let director: String?
    let hits: Int?
    let stars: Double?
    let ischarge: Int?
    let gold: Double?
    let danmu_count: Int?
    let parts: [PlayGroup]?
    let iscollect: Int?
    let comment_total: Int?

    /// 剧集行右侧文案：continu 解析成「更新至N集」，不露 |# 原始串。
    var continuBadge: String? {
        continuBadgeText(continu, total: total, isend: isend)
    }
}

// MARK: - 播放源

struct PlaySource: Decodable {
    let play: String
    let play_zh: String?
    let single_clarity_display: Int?
    let part: String
    let auto_play: Int?
    let url: String
    let parse: String
}

struct ResolvedURL: Identifiable, Hashable {
    let id = UUID()
    let url: String
    let name: String
    let type: String
    let bitrate: Int?
    let width: Int?
    let height: Int?
    /// 解析服务返回的编码名（jx playAddr 的 vcodec 字段；可能为空，见 162 集诊断）。
    /// 注意：这里不能写 `= nil` 默认值——Swift 里带默认值的 let 在 init 里
    /// 不可再赋值（“may only be initialized once”），memberwise 初始化器
    /// 也因此不接受 vcodec 参数（run 48000116513 的 extra argument 就是
    /// 这么来的）；所以 vcodec 无默认值，由下面显式 init 赋值。
    let vcodec: String?
    /// 播放直链需要的请求头（橘子 4K-3 等解析返回的 Referer/UA）：
    /// 手动切回这一档时也要带上，不能只在自动升档那一次有。
    let headers: [String: String]
    /// 选线面板显示的路线名（动漫共和国/橘子 4K-3/洛雪等）。
    let routeName: String

    /// 显式初始化器（vcodec/headers 缺省为空）。id 用默认 UUID()。
    init(url: String, name: String, type: String, bitrate: Int?, width: Int?, height: Int?, vcodec: String? = nil, headers: [String: String] = [:], routeName: String = "") {
        self.url = url
        self.name = name
        self.type = type
        self.bitrate = bitrate
        self.width = width
        self.height = height
        self.vcodec = vcodec
        self.headers = headers
        self.routeName = routeName
    }

    /// 编码是 H.264/AVC（苹果全平台通播）。vcodec 为空时不判断，返回 false。
    var isAVC: Bool {
        guard let value = vcodec?.lowercased() else { return false }
        return value.contains("avc") || value.contains("h264") || value.contains("h.264")
            || value.contains("x264")
    }

    /// 编码是 HEVC/H.265。注意：HEVC 本身苹果能播，但源站 ffmpeg 默认写的是
    /// hev1 样本入口（不是 hvc1），AVFoundation 直接拒收（162 集 4K 的教训）。
    var isHEVC: Bool {
        guard let value = vcodec?.lowercased() else { return false }
        return value.contains("hevc") || value.contains("hev") || value.contains("h265")
            || value.contains("h.265") || value.contains("x265")
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: ResolvedURL, rhs: ResolvedURL) -> Bool {
        lhs.id == rhs.id
    }

    /// 清晰度显示名：名 + 分辨率（有才加）；码率只在合理范围（100–20000，单位按 kbps 计）
    /// 内才显示，超出范围不显示、不编。
    var displayName: String {
        var parts = [name]
        if let width, let height {
            parts.append("\(width)×\(height)")
        }
        if let bitrate, (100...20000).contains(bitrate) {
            if bitrate >= 1000 {
                parts.append(String(format: "%.1f Mbps", Double(bitrate) / 1000.0))
            } else {
                parts.append("\(bitrate) kbps")
            }
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 评论

struct CommentListData: Decodable {
    let total: Int
    let items: [CommentItem]
}

struct CommentItem: Decodable, Identifiable {
    let id: Int
    let created_at: String?
    let uid: Int?
    let pic_url: String?
    let uname: String?
    let comments: String?
    let islike: Bool?
    let isvip: Bool?
    let hits: Int?
    let istop: Int?
}

// MARK: - 弹幕

/// 弹幕列表：GET /app/danmu?vid&play&part&start_time_point&end_time_point（免登录，
/// 2026-12-08 实测通过）。content 是内层 JSON 字符串：{"color": ARGB整数, "content": "…"}。
struct DanmuListData: Decodable {
    let items: [DanmuItem]
    let total: Int?
    let count: Int?
}

struct DanmuItem: Decodable, Identifiable {
    let id: Int
    let uid: Int?
    let time_point: Int
    let content: String

    /// 内层 JSON 里的弹幕文字；解析失败时原样显示 content。
    var text: String {
        guard let data = content.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let inner = obj["content"] as? String
        else { return content }
        return inner
    }

    /// 内层 JSON 里的颜色（ARGB 整数，如 4294967295=白、4294967040=黄）；解析失败回白色。
    var cssColor: String {
        guard let data = content.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return "#FFFFFF" }
        let argb: UInt32
        if let n = obj["color"] as? UInt32 {
            argb = n
        } else if let n = obj["color"] as? Int {
            argb = UInt32(bitPattern: Int32(n))
        } else if let n = obj["color"] as? NSNumber {
            argb = n.uint32Value
        } else {
            return "#FFFFFF"
        }
        let a = CGFloat((argb >> 24) & 0xFF) / 255
        let r = (argb >> 16) & 0xFF
        let g = (argb >> 8) & 0xFF
        let b = argb & 0xFF
        if a >= 0.99 {
            return String(format: "#%02X%02X%02X", r, g, b)
        }
        return String(format: "rgba(%d,%d,%d,%.2f)", r, g, b, a)
    }
}

// MARK: - 用户

struct UserInfo: Decodable {
    let id: Int?
    let nickname: String?
    let name: String?
    let email: String?
    let phone: String?
    let avatar: String?
    let picture: String?
    let gold: Double?
    let vip: Int?

    var displayName: String {
        nickname ?? name ?? email ?? phone ?? "用户"
    }
}

// MARK: - 历史

/// 服务端历史条目的字段形态未完全确认（未拿真账号实测），全部 optional 容错解码。
struct HistoryItem: Decodable, Identifiable {
    let id: Int?
    let vid: Int?
    let play: String?
    let part: String?
    let time_point: Int?
    let created_at: String?
    let updated_at: String?
    let video: Video?

    var itemId: Int { id ?? vid ?? 0 }
    /// 列表行身份：服务端 id 有就用它；没有时用 vid+集+时间拼，
    /// 同一部片多集/多条记录不撞 id（旧版只用 itemId 会重复）。
    var historyRowKey: String {
        if let id { return "srv-\(id)" }
        return "srv-\(videoId)|\(part ?? "")|\(updated_at ?? created_at ?? "")"
    }
    var videoId: Int { vid ?? video?.id ?? 0 }
    var videoName: String { video?.name ?? "" }
    var videoPic: String? { video?.pic }
}

/// 本地历史（未登录时用）。
struct LocalHistoryItem: Codable, Identifiable {
    /// 列表身份用去重键，不用 vid：影视 vodId 可能非数字/与动漫 vid
    /// 撞号，同一部片不同集 vid 也相同，用 vid 当 id 会让 ForEach
    /// 把多行认成同一行（重复 id、行复用错乱）。
    var id: String { historyKey }
    let vid: Int
    let name: String
    let pic: String?
    let play: String
    let part: String
    let timePoint: Int
    let updatedAt: Date
    /// 影视（直连）才有：提供方（"juzi"/"cms"）、源站字符串 id、
    /// 类型名、分类字段。动漫（旧数据）全是 nil。
    /// 历史页点按靠它们判断：影视回影视详情续播，动漫回动漫详情。
    /// 必须是 var：let 带默认值时合成 Decodable 不解码它（编译警告），
    /// 存盘的历史读回来会丢 provider，历史页就认不出影视。
    var providerRaw: String? = nil
    var vodId: String? = nil
    var typeName: String? = nil
    var cateType: Int? = nil
    /// 影视（直连）才有：这条是用哪个源播的（管理页显示名，如“魔都”）
    /// 和源地址（续播时详情必须走同一源拿，不同源的 vod_id 可能撞号）。
    /// 动漫（旧数据）全是 nil；历史行里显示源名。
    var sourceName: String? = nil
    var sourceBaseURL: String? = nil

    /// 显式 init：带默认值的属性不进合成 memberwise init，
    /// 不写这个 PlayerView 直连分支的 11 参调用编不过。
    init(
        vid: Int, name: String, pic: String?, play: String, part: String,
        timePoint: Int, updatedAt: Date,
        providerRaw: String? = nil, vodId: String? = nil,
        typeName: String? = nil, cateType: Int? = nil,
        sourceName: String? = nil, sourceBaseURL: String? = nil
    ) {
        self.vid = vid
        self.name = name
        self.pic = pic
        self.play = play
        self.part = part
        self.timePoint = timePoint
        self.updatedAt = updatedAt
        self.providerRaw = providerRaw
        self.vodId = vodId
        self.typeName = typeName
        self.cateType = cateType
        self.sourceName = sourceName
        self.sourceBaseURL = sourceBaseURL
    }

    /// 去重键：同一部片同一集只留最新一条。动漫（旧数据）按 vid 认，
    /// 影视按 provider + vodId 认（CMS 的 vodId 可能是非数字字符串）。
    var historyKey: String {
        let provider = providerRaw ?? "animerep"
        let id = vodId ?? "\(vid)"
        return "\(provider)|\(id)|\(part)"
    }

    /// 是不是影视（直连）历史：provider 是 juzi/cms 的就是。
    var isLibreTV: Bool {
        providerRaw == "juzi" || providerRaw == "cms"
    }
}

/// 简介剥 HTML 标签（v1.0.32）：CMS 的 vod_content、默认路 intro/brief、
/// 动漫共和国 content 都可能带 <p>…</p>、<br> 等原始标签，直接 Text 显示
/// 会把标签露出来。渲染前统一剥：<br>/<p> 等块级标签转换行，其余标签删掉，
/// 常见实体解码，连续空行收成一行。剥完为空回 nil，界面就不显示简介。
func stripHTMLTags(_ raw: String?) -> String? {
    guard let raw, !raw.isEmpty else { return nil }
    var text = raw
    // 块级/换行标签先转换行，再删其余标签。
    text = text.replacingOccurrences(
        of: "(?i)<\\s*br\\s*/?\\s*>", with: "\n", options: .regularExpression)
    text = text.replacingOccurrences(
        of: "(?i)</\\s*(p|div|li|tr|h[1-6])\\s*>", with: "\n", options: .regularExpression)
    text = text.replacingOccurrences(
        of: "<[^>]+>", with: "", options: .regularExpression)
    // 常见实体（顺序：&amp; 最后，避免二次解码）。
    let entities: [(String, String)] = [
        ("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"),
        ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"),
        ("&amp;", "&"),
    ]
    for (entity, replacement) in entities {
        text = text.replacingOccurrences(of: entity, with: replacement)
    }
    // 每行去首尾空白，连续空行收成一行。
    var lines: [String] = []
    for line in text.components(separatedBy: .newlines) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            if let last = lines.last, !last.isEmpty { lines.append("") }
        } else {
            lines.append(trimmed)
        }
    }
    while lines.first?.isEmpty == true { lines.removeFirst() }
    while lines.last?.isEmpty == true { lines.removeLast() }
    let result = lines.joined(separator: "\n")
    return result.isEmpty ? nil : result
}
