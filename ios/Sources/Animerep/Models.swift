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

struct ResolvedURL: Identifiable {
    let id = UUID()
    let url: String
    let name: String
    let type: String
    let bitrate: Int?
    let width: Int?
    let height: Int?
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
