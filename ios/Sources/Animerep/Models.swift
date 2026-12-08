import Foundation

// MARK: - 服务端信封

struct GEnvelope<T: Decodable>: Decodable {
    let code: Int
    let message: String?
    let data: T?
}

// MARK: - 视频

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
    let gold: Int?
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
    let gold: Int?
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
    let stars: Int?
    let ischarge: Int?
    let gold: Int?
    let danmu_count: Int?
    let parts: [PlayGroup]?
    let iscollect: Int?
    let comment_total: Int?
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

    /// 显式初始化器（vcodec 缺省为 nil）。id 用默认 UUID()。
    init(url: String, name: String, type: String, bitrate: Int?, width: Int?, height: Int?, vcodec: String? = nil) {
        self.url = url
        self.name = name
        self.type = type
        self.bitrate = bitrate
        self.width = width
        self.height = height
        self.vcodec = vcodec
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
    let gold: Int?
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
    var videoId: Int { vid ?? video?.id ?? 0 }
    var videoName: String { video?.name ?? "" }
    var videoPic: String? { video?.pic }
}

/// 本地历史（未登录时用）。
struct LocalHistoryItem: Codable, Identifiable {
    var id: Int { vid }
    let vid: Int
    let name: String
    let pic: String?
    let play: String
    let part: String
    let timePoint: Int
    let updatedAt: Date
}
