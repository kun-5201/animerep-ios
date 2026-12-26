import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

/// 画质优先取片（v1.0.24）：电影电视剧不再固定死一个源播，
/// 而是每次按实际能拿到的最高画质取：
/// 4K（洛雪TV：B站 4096×1716、无名4K QQ 3840×1610）→ 1080P
/// （789 QQ 1920×804、CMS 直链 1920×800 档、其他内置 CMS 源
/// 同标题）→ 解析回落（937 解析、默认解析/麒麟兜底）；
/// 取不到高画质才回落，全部试完才报“没有可播的线路”。
/// v1.0.23：影视只留 4K 和 1080P，720P 不要，不列、不自动播、
/// 不回落；没有 4K 也没有 1080P 才报没有可播线路。
/// v1.0.24：75 条 CMS 全删，只留截图“普通线路”里的 4 条
/// （魔都、电影天堂、360资源、ikun）+ 自营巨量 1 条；
/// 片库、简云两级删掉；新增无名4K（QQ 真 4K）、789（QQ 1080P）、
/// 937 解析；闪电（要 RSA-OAEP+AES-GCM 加密 POST + 浏览器指纹，
/// 未实测通）与无名（只到分享页、已验线仅 540P，低于 1080P 底线）
/// 不接；臻享、蓝光、洛雪备用、麒麟 mv83mv2y、洛雪聚合、m1907
/// 实测不可用，不接。注意：limi 里的“麒麟” rung 是默认解析
/// svip.qlplayer.cyou，不是截图上的“麒麟”按钮（mv83mv2y）。
///
/// v1.0.25：滑块加自动解（先自动、失败换新题最多 3 次、再失败弹
/// v1.0.23 的手动页）；电影电视剧首页列表不动布局，只修电视剧
/// 分类根节点（见 LibreTVSource.resolveCategoryIDs）；多多 ZJ4K
/// 自建真 4K 进 4K 梯队（见 DduoSource，签名已攻克、不用 WASM）；
/// 内置 CMS 从 5 条加到 11 条（见 LibreTVSource.builtInSources）。
///
/// v1.0.28：好好看 hhkan2 超清2 进 4K 梯队（洛雪、ZJ4K 之后，
/// 韩剧兜底；用户定放 4K 档、不按画质实测分档）。
/// v1.0.29：统一接入三条新接口——多多 CO4K（App 接口，韩剧覆盖
/// 稀、常缺集，缺集自动落回）、好好看极速蓝光 dujia1（App 接口，
/// 实测与超清2 同 /1920/ 文件，画质未实测勿称真 4K，仍按用户
/// 要求放 4K 档，排超清2 网页路之前）。看看鸭 rc 线 2026-12-25
/// 实测已消失，整条删除（不再探查、不进面板）。
///
/// 动漫走动漫共和国那路不变（这里只管电影电视剧）。
/// 源名/源地址只在内部流转（换线、历史续播路由用），界面上不显示。

enum QualityError: Error {
    case notFound
    case invalidResponse
    case timeout
}

/// 带超时的异步执行：超时或抛错都返回 nil，调用方当“这路不通”继续回落。
/// 必须真超时：旧版用 withThrowingTaskGroup，超时抛错后 group 作用域
/// 还要等被 cancel 的子任务真正结束才返回——子任务若不响应取消
/// （不查 Task.isCancelled 的循环、continuation 等待），超时形同虚设，
/// 梯子会被一条 rung 卡住不落回。现在用 continuation 竞速，
/// 先到者胜，超时立刻返回并取消 operation（它若不响应取消，
/// 只在后台自生自灭，不再挡梯子）。
private final class TimeoutBox<T>: @unchecked Sendable {
    let lock = NSLock()
    var continuation: CheckedContinuation<T?, Never>?
    var finished = false
    var result: T?
    var operationTask: Task<Void, Never>?
    var timerTask: Task<Void, Never>?
    func finish(_ value: T?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        result = value
        let cont = continuation
        continuation = nil
        let op = operationTask
        let timer = timerTask
        lock.unlock()
        op?.cancel()
        timer?.cancel()
        cont?.resume(returning: value)
    }
}

func withTimeout<T>(_ seconds: Double, _ operation: @escaping () async throws -> T) async -> T? {
    let box = TimeoutBox<T>()
    // H5 真取消：父任务取消时立刻 finish 并取消 operation 子任务，
    // 不等超时（旧版父取消后 continuation 还挂到超时才返回，
    // 切集后旧探查继续占网络/回写）。
    return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
        box.lock.lock()
        if box.finished {
            // 取消在 continuation 设置前已 finish：立刻恢复，不挂死。
            let value = box.result
            box.lock.unlock()
            continuation.resume(returning: value)
            return
        }
        box.continuation = continuation
        box.lock.unlock()
        // v1.0.40 防卡死：detached 后台跑，旧版 Task{} 继承调用方
        // 主线程，解析/正则/解密全挤主线程，探查期间界面卡死。
        let op = Task.detached(priority: .utility) {
            let value = try? await operation()
            box.finish(value)
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            box.finish(nil)
        }
        box.lock.lock()
        box.operationTask = op
        box.timerTask = timer
        let alreadyFinished = box.finished
        box.lock.unlock()
        if alreadyFinished {
            op.cancel()
            timer.cancel()
        }
        }
    } onCancel: {
        box.finish(nil)
    }
}

/// 枪版过滤（v1.0.23）：自动取片不播枪版。
///
/// 匹配规则（只认标记，不认单个字）：
/// - “枪版”“抢版”“抢先版”按词组匹配：《空枪》这种只带“枪”字的正常片名
///   不含“枪版”二字，不受影响；“抢版”是枪版的另一种叫法，和“抢先版”
///   并列，都算枪版类；
/// - “HDTS”“HDTC”直接匹配；
/// - “CAM”“TS”“TC”只认独立标记（前后都不是英文字母）：
///   “CAM版”“TS-720P”“[TC]”算枪版，“Cameron”“Camera”“BTC”
///   这种嵌在英文单词里的不算。
enum CamFilter {
    static func isCam(_ text: String) -> Bool {
        if text.contains("枪版") || text.contains("抢版") || text.contains("抢先版") { return true }
        let upper = text.uppercased()
        if upper.contains("HDTS") || upper.contains("HDTC") { return true }
        return hasToken(upper, token: "CAM")
            || hasToken(upper, token: "TS")
            || hasToken(upper, token: "TC")
    }

    /// 独立标记：token 前后都不是 A-Z（中文/数字/符号/边界都算分隔）。
    private static func hasToken(_ upper: String, token: String) -> Bool {
        var searchFrom = upper.startIndex
        while let range = upper.range(of: token, range: searchFrom..<upper.endIndex) {
            let beforeOK = range.lowerBound == upper.startIndex
                || !upper[upper.index(before: range.lowerBound)].isLetter
            let afterOK = range.upperBound == upper.endIndex
                || !upper[range.upperBound].isLetter
            if beforeOK && afterOK { return true }
            searchFrom = range.upperBound
        }
        return false
    }
}

/// 标题匹配：精确匹配优先（同名多条时优先同年份），其次前缀匹配；
/// 解说/预告/花絮类排除（同名不同内容，播错比播不了更糟）。
/// allowCam=false（默认）时枪版标题也排除：片名/备注里带枪版标记的
/// 候选不进自动播放；allowCam=true 只在“只剩枪版”的探查里用。
enum TitleMatch {
    static func normalized(_ s: String) -> String {
        // 精确匹配前的归一化：去空白/标点/书名号、全半角统一、
        // 英文小写——《仙逆》与“仙逆”、全角冒号与半角冒号这类
        // 写法差异不该让精确命中落空（落空就只剩前缀匹配，
        // 容易命中剧场版/同名异片）。
        let stripped = s.lowercased().filter { ch in
            !ch.isWhitespace
                && !"：:·・-—_《》「」『』()（）[]【】〈〉,.，。!！?？'\"“”‘’/\\|".contains(ch)
        }
        return stripped
    }

    static func isExcluded(_ name: String) -> Bool {
        name.contains("解说") || name.contains("预告") || name.contains("花絮")
            || name.contains("抢先") || name.contains("速看")
    }

    static func pick<T>(
        _ items: [T], name: (T) -> String, year: (T) -> String?,
        title: String, videoYear: String?,
        allowCam: Bool = false,
        remarks: (T) -> String? = { _ in nil }
    ) -> T? {
        let target = normalized(title)
        guard !target.isEmpty else { return nil }
        let candidates = items.filter {
            !isExcluded(name($0))
                && (allowCam || (!CamFilter.isCam(name($0)) && !CamFilter.isCam(remarks($0) ?? "")))
        }
        let exact = candidates.filter { normalized(name($0)) == target }
        if let y = videoYear, !y.isEmpty,
            let sameYear = exact.first(where: { year($0) == y })
        {
            return sameYear
        }
        if let first = exact.first { return first }
        return candidates.first { normalized(name($0)).hasPrefix(target) }
    }

    /// 同名候选按优先顺序全列（同年最前）：调用方逐条看详情，
    /// 第一条没有可用组时还能试下一条，不被第一条堵死。
    static func ordered<T>(
        _ items: [T], name: (T) -> String, year: (T) -> String?,
        title: String, videoYear: String?,
        allowCam: Bool = false,
        remarks: (T) -> String? = { _ in nil }
    ) -> [T] {
        let target = normalized(title)
        guard !target.isEmpty else { return [] }
        let candidates = items.filter {
            !isExcluded(name($0))
                && (allowCam || (!CamFilter.isCam(name($0)) && !CamFilter.isCam(remarks($0) ?? "")))
        }
        var exact = candidates.filter { normalized(name($0)) == target }
        if let y = videoYear, !y.isEmpty {
            exact.sort { (year($0) == y) && (year($1) != y) }
        }
        if !exact.isEmpty { return exact }
        return candidates.filter { normalized(name($0)).hasPrefix(target) }
    }
}

/// 小工具：JSON 里的值可能是数字也可能是字符串，都转成字符串。
func qualityStringValue(_ value: Any?) -> String? {
    switch value {
    case let s as String:
        return s.isEmpty ? nil : s
    case let n as NSNumber:
        return n.stringValue
    default:
        return nil
    }
}

/// HTML 里按正则取第一组；没匹配到返回 nil。
func firstMatch(pattern: String, in text: String) -> String? {
    guard let regex = try? NSRegularExpression(pattern: pattern),
        let match = regex.firstMatch(
            in: text, range: NSRange(text.startIndex..., in: text)),
        match.numberOfRanges > 1,
        let range = Range(match.range(at: 1), in: text)
    else { return nil }
    return String(text[range])
}

/// HTML 里按正则取全部匹配（每条的第 1、2 组）。
func allMatches(pattern: String, in text: String) -> [(String, String)] {
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
    let range = NSRange(text.startIndex..., in: text)
    return regex.matches(in: text, range: range).compactMap { match in
        guard match.numberOfRanges > 2,
            let r1 = Range(match.range(at: 1), in: text),
            let r2 = Range(match.range(at: 2), in: text)
        else { return nil }
        return (String(text[r1]), String(text[r2]))
    }
}

// MARK: - 洛雪TV 真 4K（B站 4096×1716 + 无名4K QQ 3840×1610）

/// 洛雪TV（tv.lxyy.club）官方解析路：PoW 人机验证 → session →
/// 详情拿每集 playback_grant → json-player 拿 authorization →
/// POST json-parse 拿 DASH 直链。纯 HTTP、无登录；解析出的地址约
/// 2 小时有效，须播前现解析、不能缓存。
///
/// 实测（2026-12-10，本机 curl，《空枪》Bilibili 粤语版）：
/// MPD 在 hc.fuyingapi.top/bz/4KCache/，video_120 4096×1716
/// H.264 24fps 5.68Mbps，视频轨 6.83GB。VLC 可直接播 .mpd。
struct LxyyAttempt {
    /// 解析出的播放地址（Bilibili DASH mpd，优先；其次 QQ/优酷 m3u8）。
    let playbackURL: String?
    /// 各平台原地址（json-parse 失败时留给麒麟 rung 用）。
    let platformURLs: [String]
}

enum LxyySource {
    static let base = "https://tv.lxyy.club"
    private static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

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
        let url: String
        let grant: String
    }

    /// gate/session 串行闸：789 拆独立 job 后与洛雪 4K 并行，
    /// ensureAccess 必须串行，免得两路同时 runGate/startSession
    /// 互相覆盖 cookie/session。解析本身仍并行。
    private actor AccessGate {
        private var busy = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func acquire() async {
            if !busy { busy = true; return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            if waiters.isEmpty { busy = false }
            else { waiters.removeFirst().resume() }
        }
    }
    private static let accessGate = AccessGate()

    /// 4K 解析入口：先过 gate（滑块时按需弹验证页——这一步
    /// 不进 20 秒超时，用户滑滑块的时间不算在解析超时里），
    /// 再 20 秒封顶做搜索/详情/解析；超时/无结果都回 nil（梯子继续往下走）。
    /// allowCam=false（默认）时片名带枪版标记的结果不取。
    /// allowSliderPrompt=true 只在自动梯子（用户正等着播）时传，
    /// 画质面板后台刷新不弹验证页。
    static func resolve4K(
        title: String, year: String?, partIndex: Int, allowCam: Bool = false,
        allowSliderPrompt: Bool = false
    ) async -> LxyyAttempt? {
        guard await ensureAccess(
            allowSliderPrompt: allowSliderPrompt,
            verificationKey: allowSliderPrompt ? "\(title)|\(partIndex)" : nil)
        else { return nil }
        return await withTimeout(25) {
            let hits = try await search(title: title)
            // 同名多条时逐条看详情，取第一条有 bilibili/qq/youku 组的
            //（2026-12-18 实测《王牌对王牌第九季》第一条只有爱奇艺组、
            // 第二条有 QQ 组 3840×2160，只取第一条就够不着 4K）。
            let ordered = TitleMatch.ordered(
                hits, name: \.name, year: \.year, title: title, videoYear: year,
                allowCam: allowCam)
            guard !ordered.isEmpty else { throw QualityError.notFound }
            var groups: [String: [Episode]] = [:]
            var platformURLs: [String] = []
            for hit in ordered.prefix(3) {
                let detailGroups = try await detail(id: hit.id)
                var urls: [String] = []
                for group in ["bilibili", "qq", "youku", "qiyi"] {
                    if let ep = episode(detailGroups[group], partIndex: partIndex) {
                        urls.append(ep.url)
                    }
                }
                if groups.isEmpty {
                    groups = detailGroups
                    platformURLs = urls
                }
                let hasParseGroup = ["bilibili", "qq", "youku"].contains {
                    episode(detailGroups[$0], partIndex: partIndex) != nil
                }
                if hasParseGroup {
                    groups = detailGroups
                    platformURLs = urls
                    break
                }
            }
            // 路由顺序按实测死活排（2026-12-18 晚复测）：
            // QQ official_musbpyqz 活（《空枪》3840×1610、《仙逆》
            // 3840×1632 HEVC）先试；B站 musbpyqz 活（4096×1716）
            // 但 player 耗时波动大，封顶 6 秒；QQ official_mx0bc9vn
            // 两部 parse 均 502 已死，垫底封顶 5 秒——它排第一时
            // 固定吃满 8 秒封顶，7 秒竞速预算内洛雪结构性出不来，
            // 用户看到的就是“没有 4K”。优酷 player 403 同样垫底。
            // 爱奇艺没有对应的 json 路由，地址留给麒麟 rung。
            for (group, route, cap) in [
                ("qq", "official_musbpyqz", 8.0),
                ("bilibili", "official_musbpyqz", 6.0),
                ("qq", "official_mx0bc9vn", 5.0),
                ("youku", "official_mxc8lzvc", 5.0),
            ] {
                guard let ep = episode(groups[group], partIndex: partIndex) else { continue }
                if let url = await withTimeout(cap, { try await parseEpisode(ep, route: route) }) {
                    return LxyyAttempt(playbackURL: url, platformURLs: platformURLs)
                }
                ladderLog("lxyy route \(group) nil")
            }
            // 解析全失败：平台地址留给麒麟 rung，播放地址空着。
            guard !platformURLs.isEmpty else { throw QualityError.notFound }
            return LxyyAttempt(playbackURL: nil, platformURLs: platformURLs)
        }
    }

    /// 789 解析（QQ 1080P，route official_mwieue15）：与洛雪4K
    /// 同一套流程（gate→session→grant→json-player→json-parse），
    /// 只解析 QQ 组。实测《空枪》QQ：腾讯 CDN m3u8，
    /// H.264 1920×804 24fps 约 1.34Mbps。B站那条是原生 MP4 直链
    /// （云速网盘，直拉 403 播不了），不试。
    /// gate 出滑块时 allowSliderPrompt=true 才弹验证页。
    static func resolve789(
        title: String, year: String?, partIndex: Int, allowCam: Bool = false,
        allowSliderPrompt: Bool = false
    ) async -> String? {
        guard await ensureAccess(
            allowSliderPrompt: allowSliderPrompt,
            verificationKey: allowSliderPrompt ? "789|\(title)|\(partIndex)" : nil)
        else { return nil }
        return await withTimeout(20) {
            let hits = try await search(title: title)
            guard let hit = TitleMatch.pick(
                hits, name: \.name, year: \.year, title: title, videoYear: year,
                allowCam: allowCam)
            else { throw QualityError.notFound }
            let groups = try await detail(id: hit.id)
            guard let ep = episode(groups["qq"], partIndex: partIndex) else {
                throw QualityError.notFound
            }
            return try await parseEpisode(ep, route: "official_mwieue15")
        }
    }

    /// 平台原地址（不解析直链）：gate + 搜索 + 详情，
    /// 返回各平台（bilibili/qq/youku/qiyi）该集的原地址，
    /// 供 937 解析与麒麟 rung 用。解析直链失败时也调它补地址。
    static func platformURLs(
        title: String, year: String?, partIndex: Int, allowCam: Bool = false
    ) async -> [String] {
        guard await ensureAccess() else { return [] }
        return await withTimeout(20) {
            let hits = try await search(title: title)
            guard let hit = TitleMatch.pick(
                hits, name: \.name, year: \.year, title: title, videoYear: year,
                allowCam: allowCam)
            else { throw QualityError.notFound }
            let groups = try await detail(id: hit.id)
            var urls: [String] = []
            for group in ["bilibili", "qq", "youku", "qiyi"] {
                if let ep = episode(groups[group], partIndex: partIndex) {
                    urls.append(ep.url)
                }
            }
            guard !urls.isEmpty else { throw QualityError.notFound }
            return urls
        } ?? []
    }

    /// 集号取集：单集（电影）取唯一那集；多集按位置取，越界取最后一集。
    private static func episode(_ episodes: [Episode]?, partIndex: Int) -> Episode? {
        guard let episodes, !episodes.isEmpty else { return nil }
        if episodes.count == 1 { return episodes[0] }
        return episodes[min(partIndex, episodes.count - 1)]
    }

    // MARK: 人机验证 + session

    private static func hasValidGateCookies() -> Bool {
        // M12：只认 mv_res_human（72h 人机验证 cookie）。旧版认
        // mv_res_ 前缀，GET 拿题发的 mv_res_sid/vid 也算过 gate，
        // 没验证就去拿 session/解析，整条洛雪线假死。
        hasHumanCookie()
    }

    /// 先过 gate（已有 72h cookie 时跳过）再拿 session；都通才返回 true。
    /// gate 出滑块时：allowSliderPrompt=true（自动梯子、用户正等着播）
    /// 才弹验证页让用户手动滑；画质面板后台刷新不弹，直接回 false。
    /// 用户滑完后 WK 里的 72h Cookie 已抄到共享库，再确认一次。
    private static func ensureAccess(
        allowSliderPrompt: Bool = false, verificationKey: String? = nil
    ) async -> Bool {
        if Task.isCancelled { return false }
        // gate/session 串行（789 独立 job 与 4K 并行不打架），
        // 但滑块等待不占闸：用户滑滑块期间另一路能先过 gate/session，
        // 不然拆 789 独立 job 被滑块堵死。
        await accessGate.acquire()
        let gateOK: Bool
        var sliderNeeded = false
        if hasValidGateCookies() {
            gateOK = true
        } else {
            switch await runGate() {
            case .verified:
                gateOK = true
            case .sliderNeeded:
                gateOK = false
                sliderNeeded = true
            case .failed:
                gateOK = false
            }
        }
        if gateOK {
            let ok = await startSession()
            await accessGate.release()
            return ok
        }
        await accessGate.release()
        guard sliderNeeded, allowSliderPrompt, let key = verificationKey,
              await LxyyGateCoordinator.shared.requestVerification(key: key)
        else { return false }
        if Task.isCancelled { return false }
        await accessGate.acquire()
        let ok = hasValidGateCookies() ? await startSession() : false
        await accessGate.release()
        return ok
    }

    /// gate 结果：verified（已有 72h cookie 或 PoW 解出或滑块自动解出）、
    /// sliderNeeded（站方出了滑块模式，自动解 3 次都失败，只能用户手动滑）、
    /// failed（网络/解析失败）。
    private enum GateResult {
        case verified
        case sliderNeeded
        case failed
    }

    /// GET turnstile_gate.php 取 PoW 挑战 → 解 SHA256(salt:nonce)
    /// 前 bits 位为 0 → POST 回去换 72h cookie。mode 是 slider
    ///（滑块验证）时先走自动解（v1.0.25：拿新题 → 定位缺口 →
    /// 拟人轨迹提交，失败换新题最多重提 3 次）；自动解 3 次都失败
    /// 才回 sliderNeeded，由调用方决定是否弹验证页让用户手动滑。
    private static func runGate() async -> GateResult {
        guard let url = URL(string: base + "/turnstile_gate.php") else { return .failed }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(base + "/", forHTTPHeaderField: "Referer")
        guard let (data, response) = try? await session.data(for: request),
            let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
            let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return .failed }
        let payload = (top["data"] as? [String: Any]) ?? top
        if (payload["verified"] as? Bool) == true { return .verified }
        guard (payload["mode"] as? String) == "pow" else {
            // 不是 pow：slider 模式先走自动解，自动失败再报 sliderNeeded，
            // 其他未知 mode 当失败处理。
            if (payload["mode"] as? String) == "slider",
               await solveSliderAutomatically() {
                return .verified
            }
            return (payload["mode"] as? String) == "slider" ? .sliderNeeded : .failed
        }
        guard let challenge = payload["challenge"] as? [String: Any],
            let id = challenge["id"] as? String,
            let salt = challenge["salt"] as? String,
            let sig = challenge["sig"] as? String
        else { return .failed }
        let bits = challenge["bits"] as? Int ?? 14
        guard let solved = solvePoW(salt: salt, bits: bits) else { return .failed }
        var post = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        post.httpMethod = "POST"
        post.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        post.setValue(base + "/", forHTTPHeaderField: "Referer")
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "mode": "pow", "id": id, "sig": sig,
            "nonce": solved.nonce, "elapsed_ms": solved.ms,
        ]
        post.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (postData, postResponse) = try? await session.data(for: post),
            let postHTTP = postResponse as? HTTPURLResponse,
            (200..<300).contains(postHTTP.statusCode),
            let postTop = try? JSONSerialization.jsonObject(with: postData) as? [String: Any]
        else { return .failed }
        let postPayload = (postTop["data"] as? [String: Any]) ?? postTop
        return (postPayload["verified"] as? Bool) == true ? .verified : .failed
    }

    /// 解 PoW：找 nonce 使 SHA256(salt + ":" + nonce) 前 bits 位为 0。
    /// bits=14 时期望约 16384 次哈希，本机实测 24–71ms。
    private static func solvePoW(salt: String, bits: Int) -> (nonce: Int, ms: Int)? {
        guard let prefix = (salt + ":").data(using: .utf8) else { return nil }
        let shift = 32 - max(12, min(22, bits))
        let start = Date()
        var nonce = 0
        while nonce < 1_000_000 {
            var data = prefix
            data.append(String(nonce).data(using: .utf8)!)
            let digest = SHA256.hash(data: data)
            let bytes = [UInt8](digest.prefix(4))
            let word = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16)
                | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
            if (word >> shift) == 0 {
                return (nonce, max(1, Int(Date().timeIntervalSince(start) * 1000)))
            }
            nonce += 1
        }
        return nil
    }

    // MARK: - 滑块自动解（v1.0.25）

    /// 72h 人机验证 cookie 是否在共享 cookie 库里（自动解成功后服务端发的
    /// mv_res_human）。注意不能只查 hasValidGateCookies()——GET 拿题时发的
    /// mv_res_sid/vid 也带 mv_res_ 前缀，POST 失败时它们也在，不能当成功标志。
    private static func hasHumanCookie() -> Bool {
        guard let url = URL(string: base + "/") else { return false }
        let cookies = HTTPCookieStorage.shared.cookies(for: url) ?? []
        return cookies.contains {
            $0.name == "mv_res_human"
                && ($0.expiresDate == nil || $0.expiresDate! > Date())
        }
    }

    /// 撞上滑块时先走自动解：拿新题 → 定位缺口 → 拟人轨迹提交；
    /// 失败换新题重提，最多 3 次；3 次都失败返回 false，
    /// 调用方再弹 v1.0.23 的手动滑块页（手动方案不删）。
    /// 只在确实需要 4K 且撞上滑块时才调（runGate 的 slider 分支），
    /// 不提前批量刷题；每次尝试都拿新题（题目一次提交即作废，
    /// 失败不能原题重提）。算法照实测报告
    /// ~/workspace/lxyy/slider-auto-check/REPORT.md：
    /// 11 次提交过 10 次，正常算法 6/6 全过，容差 +5 到 +8。
    private static func solveSliderAutomatically() async -> Bool {
        for _ in 0..<3 {
            if await solveSliderOnce() { return true }
        }
        return false
    }

    private static func solveSliderOnce() async -> Bool {
        guard let challenge = await fetchSliderChallenge(),
              let x = detectSliderGap(bgData: challenge.bgData, pieceData: challenge.pieceData)
        else { return false }
        // 提交前停 0.5–1s，更像人手；题有效期 181 秒，余量充足。
        try? await Task.sleep(nanoseconds: UInt64.random(in: 500_000_000...1_000_000_000))
        let durationMs = Int.random(in: 900...2000)
        let trail = humanTrail(finalKnobPx: x, durationMs: durationMs)
        guard await submitSlider(
            challenge: challenge, x: x, durationMs: durationMs, trail: trail)
        else { return false }
        // POST 回 verified:true 还不够：确认 72h cookie 真落进共享库了。
        return hasHumanCookie()
    }

    private struct SliderChallenge {
        let id: String
        let sig: String
        let bgData: Data
        let pieceData: Data
    }

    /// 拿滑块题：GET /turnstile_gate.php?mode=slider 可强制出题。
    /// 回包是顶层字段 {success, verified, mode:"slider",
    /// challenge:{id, sig, exp, width:300, height:150, piece_width:54,
    /// bg, piece}}；bg 是 300×150 JPEG data URL，piece 是 54×150 RGBA PNG。
    /// exp 有效期只有 181 秒，拿题后立即算立即提。
    /// 和提交共用同一个 URLSession（cookie 自动带上：GET 会发
    /// mv_res_sid + mv_res_vid，POST 必须带它们，不然回 403）。
    private static func fetchSliderChallenge() async -> SliderChallenge? {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        guard let url = URL(string: base + "/turnstile_gate.php?mode=slider&_=\(stamp)") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(base + "/", forHTTPHeaderField: "Referer")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")
        request.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
        request.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let payload = (top["data"] as? [String: Any]) ?? top
        guard (payload["mode"] as? String) == "slider",
              let challenge = payload["challenge"] as? [String: Any],
              let id = challenge["id"] as? String,
              let sig = challenge["sig"] as? String,
              let bgString = challenge["bg"] as? String,
              let pieceString = challenge["piece"] as? String,
              let bgData = dataFromDataURL(bgString),
              let pieceData = dataFromDataURL(pieceString)
        else { return nil }
        if let exp = challenge["exp"] as? NSNumber,
           Date().timeIntervalSince1970 > exp.doubleValue { return nil }
        return SliderChallenge(id: id, sig: sig, bgData: bgData, pieceData: pieceData)
    }

    private static func dataFromDataURL(_ string: String) -> Data? {
        if let comma = string.firstIndex(of: ",") {
            return Data(base64Encoded: String(string[string.index(after: comma)...]))
        }
        return Data(base64Encoded: string)
    }

    /// 提交：POST /turnstile_gate.php，
    /// {mode:"slider", id, sig, x, duration_ms, trail}，x 是逻辑坐标
    ///（300 宽下的 piece 左缘）。成功回 verified:true，
    /// 服务端发 72h cookie mv_res_human。
    private static func submitSlider(
        challenge: SliderChallenge, x: Int, durationMs: Int, trail: [[Int]]
    ) async -> Bool {
        guard let url = URL(string: base + "/turnstile_gate.php") else { return false }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(base + "/", forHTTPHeaderField: "Referer")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")
        request.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
        request.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
        let body: [String: Any] = [
            "mode": "slider", "id": challenge.id, "sig": challenge.sig,
            "x": Double(x), "duration_ms": durationMs, "trail": trail,
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        let payload = (top["data"] as? [String: Any]) ?? top
        return (payload["verified"] as? Bool) == true
    }

    /// 拟人拖动轨迹：45–75 点、缓动（easeInOutCubic）+ y 抖动 ±2、
    /// 尾段微调；总时长 900–2000ms。服务端目前基本不查轨迹，
    /// 但留拟人轨迹防以后加严。点格式 [knob_px, dy, dt_ms]，
    /// 首点 [0, dy, 0]，末点 x = 目标、dt = 总时长。
    private static func humanTrail(finalKnobPx: Int, durationMs: Int) -> [[Int]] {
        let n = Int.random(in: 45...75)
        var dts = (0..<n).map { _ in Int.random(in: 8...30) }
        let total = dts.reduce(0, +)
        let scale = Double(durationMs) / Double(max(1, total))
        dts = dts.map { max(5, Int(Double($0) * scale)) }
        var points: [[Int]] = []
        var t = 0
        for k in 0...n {
            let f = Double(k) / Double(n)
            let e: Double
            if f < 0.5 {
                e = 4 * f * f * f
            } else {
                e = 1 - pow(-2 * f + 2, 3) / 2
            }
            var x = Double(finalKnobPx) * e
            if f > 0.92 { x += Double.random(in: -1.5...0.5) }
            x = max(0, min(Double(finalKnobPx) + 1, x))
            let dy = Int.random(in: -2...2)
            t += k < n ? dts[k] : 0
            points.append([Int(round(x)), dy, t])
        }
        points[points.count - 1][0] = finalKnobPx
        points[points.count - 1][2] = durationMs
        return points
    }

    /// 缺口定位（照实测报告的算法，离线 7 样本 + 线上 11 次提交验证过）：
    /// piece alpha 掩码定 y（缺口的 y 就是 piece 不透明区的 y），x 在
    /// 0–(bg宽-piece宽) 扫，分数 = 归一化边缘对齐 + 归一化内部深色占比，
    /// 取最高。RGB 模板匹配已证伪（缺口里是深色不是原图），不要走那条路。
    /// 返回逻辑坐标 x（300 宽下的 piece 左缘）。
    private static func detectSliderGap(bgData: Data, pieceData: Data) -> Int? {
        guard let bgImage = cgImage(from: bgData),
              let pieceImage = cgImage(from: pieceData),
              let bg = rgbaPixels(of: bgImage),
              let piece = rgbaPixels(of: pieceImage)
        else { return nil }
        let bgW = bg.width, bgH = bg.height
        let pieceW = piece.width, pieceH = piece.height
        guard bgW > pieceW, bgH > 0, pieceW >= 20, pieceH > 0 else { return nil }
        // piece alpha 掩码 + y 范围（alpha > 10 算不透明）。
        var mask = [Bool](repeating: false, count: pieceW * pieceH)
        var y0 = pieceH, y1 = -1
        for y in 0..<pieceH {
            for x in 0..<pieceW {
                if piece.pixels[(y * pieceW + x) * 4 + 3] > 10 {
                    mask[y * pieceW + x] = true
                    y0 = min(y0, y)
                    y1 = max(y1, y)
                }
            }
        }
        guard y1 >= y0 else { return nil }
        let maskH = y1 - y0 + 1
        // 背景灰度梯度幅值 + 深色掩码（缺口是深色拼图洞 + 白色描边）。
        var grad = [Float](repeating: 0, count: bgW * bgH)
        var dark = [Bool](repeating: false, count: bgW * bgH)
        func gray(_ x: Int, _ y: Int) -> Float {
            let i = (y * bgW + x) * 4
            return (Float(bg.pixels[i]) + Float(bg.pixels[i + 1]) + Float(bg.pixels[i + 2])) / 3
        }
        for y in 0..<bgH {
            for x in 0..<bgW {
                let i = (y * bgW + x) * 4
                let r = bg.pixels[i], g = bg.pixels[i + 1], b = bg.pixels[i + 2]
                dark[y * bgW + x] = r < 60 && g < 80 && b < 110 && b >= r
                let xm = max(0, x - 1), xp = min(bgW - 1, x + 1)
                let ym = max(0, y - 1), yp = min(bgH - 1, y + 1)
                let gx = (gray(xp, y) - gray(xm, y)) / 2
                let gy = (gray(x, yp) - gray(x, ym)) / 2
                grad[y * bgW + x] = (gx * gx + gy * gy).squareRoot()
            }
        }
        // 边界环（1px）与内缩 2px 的内部；腐蚀用 4 邻域，边界置 false。
        func erode(_ m: [Bool], _ w: Int, _ h: Int, times: Int) -> [Bool] {
            var cur = m
            for _ in 0..<times {
                var next = [Bool](repeating: false, count: w * h)
                for y in 1..<(h - 1) {
                    for x in 1..<(w - 1) {
                        let i = y * w + x
                        next[i] = cur[i] && cur[i - w] && cur[i + w] && cur[i - 1] && cur[i + 1]
                    }
                }
                cur = next
            }
            return cur
        }
        let maskRows = (0..<maskH).flatMap { dy in
            (0..<pieceW).map { mask[(y0 + dy) * pieceW + $0] }
        }
        let boundary = zip(maskRows, erode(maskRows, pieceW, maskH, times: 1)).map { $0.0 && !$0.1 }
        let interior = erode(maskRows, pieceW, maskH, times: 2)
        let maxX = bgW - pieceW
        var edgeScores = [Float](repeating: 0, count: maxX + 1)
        var intScores = [Float](repeating: 0, count: maxX + 1)
        let boundaryCount = max(1, boundary.filter { $0 }.count)
        let interiorCount = max(1, interior.filter { $0 }.count)
        for x in 0...maxX {
            var edgeSum: Float = 0
            var intSum: Float = 0
            for dy in 0..<maskH {
                for dx in 0..<pieceW {
                    let mi = dy * pieceW + dx
                    if boundary[mi] { edgeSum += grad[(y0 + dy) * bgW + x + dx] }
                    if interior[mi], dark[(y0 + dy) * bgW + x + dx] { intSum += 1 }
                }
            }
            edgeScores[x] = edgeSum / Float(boundaryCount)
            intScores[x] = intSum / Float(interiorCount)
        }
        func normalize(_ a: [Float]) -> [Float] {
            guard let lo = a.min(), let hi = a.max(), hi > lo else {
                return [Float](repeating: 0, count: a.count)
            }
            return a.map { ($0 - lo) / (hi - lo) }
        }
        let combined = zip(normalize(edgeScores), normalize(intScores)).map { $0.0 + $0.1 }
        guard let best = combined.enumerated().max(by: { $0.element < $1.element }) else { return nil }
        return best.offset
    }

    private static func cgImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        return image
    }

    /// 解成 RGBA8 像素（byteOrder32Big + premultipliedLast → 内存顺序 R,G,B,A）。
    /// piece 只用 alpha 通道；bg 只用 RGB。
    private static func rgbaPixels(of image: CGImage) -> (width: Int, height: Int, pixels: [UInt8])? {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo)
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (width, height, pixels)
    }

    /// POST /api/playback-session.php {} → {success:true, csrf}。
    private static func startSession() async -> Bool {
        guard let url = URL(string: base + "/api/playback-session.php") else { return false }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(base + "/", forHTTPHeaderField: "Referer")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = "{}".data(using: .utf8)
        guard let (data, response) = try? await session.data(for: request),
            let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
            let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return (top["success"] as? Bool) == true
    }

    // MARK: 搜索 / 详情 / 解析

    /// GET /api/proxy.php?action=search&wd=&page=1 → results；
    /// 只要 qilin（官采蓝光）源的结果。
    private static func search(title: String) async throws -> [SearchHit] {
        guard var components = URLComponents(string: base + "/api/proxy.php") else {
            throw QualityError.invalidResponse
        }
        components.queryItems = [
            URLQueryItem(name: "action", value: "search"),
            URLQueryItem(name: "wd", value: title),
            URLQueryItem(name: "page", value: "1"),
        ]
        guard let url = components.url else { throw QualityError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(base + "/", forHTTPHeaderField: "Referer")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
            let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            (top["success"] as? Bool) == true,
            let results = top["results"] as? [[String: Any]]
        else { throw QualityError.invalidResponse }
        return results.compactMap { item in
            guard (item["source"] as? String) == "qilin",
                let id = qualityStringValue(item["id"]),
                let name = item["name"] as? String, !name.isEmpty
            else { return nil }
            return SearchHit(id: id, name: name, year: qualityStringValue(item["year"]))
        }
    }

    /// GET /api/proxy.php?action=detail&source=qilin&id= →
    /// details[0].episodes：每组 {group, episodes:[{name, url, playback_grant}]}。
    /// 没过 gate + session 时详情不带 grant，调方保证先过 gate。
    private static func detail(id: String) async throws -> [String: [Episode]] {
        guard var components = URLComponents(string: base + "/api/proxy.php") else {
            throw QualityError.invalidResponse
        }
        components.queryItems = [
            URLQueryItem(name: "action", value: "detail"),
            URLQueryItem(name: "source", value: "qilin"),
            URLQueryItem(name: "id", value: id),
        ]
        guard let url = components.url else { throw QualityError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(base + "/", forHTTPHeaderField: "Referer")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
            let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            (top["success"] as? Bool) == true,
            let details = top["details"] as? [[String: Any]],
            let first = details.first,
            let groups = first["episodes"] as? [[String: Any]]
        else { throw QualityError.invalidResponse }
        var out: [String: [Episode]] = [:]
        for group in groups {
            guard let name = group["group"] as? String,
                let eps = group["episodes"] as? [[String: Any]]
            else { continue }
            out[name] = eps.compactMap { ep in
                guard let epName = ep["name"] as? String,
                    let epURL = ep["url"] as? String,
                    let grant = ep["playback_grant"] as? String,
                    !grant.isEmpty
                else { return nil }
                return Episode(name: epName, url: epURL, grant: grant)
            }
        }
        return out
    }

    /// json-player 拿 data-authorization → POST json-parse 拿直链。
    private static func parseEpisode(_ ep: Episode, route: String) async throws -> String {
        guard var components = URLComponents(string: base + "/json-player.php") else {
            throw QualityError.invalidResponse
        }
        components.queryItems = [
            URLQueryItem(name: "route", value: route),
            URLQueryItem(name: "url", value: ep.url),
            URLQueryItem(name: "source", value: "qilin"),
            URLQueryItem(name: "grant", value: ep.grant),
        ]
        guard let url = components.url else { throw QualityError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(base + "/", forHTTPHeaderField: "Referer")
        let (htmlData, htmlResponse) = try await session.data(for: request)
        guard let htmlHTTP = htmlResponse as? HTTPURLResponse,
            (200..<300).contains(htmlHTTP.statusCode),
            let html = String(data: htmlData, encoding: .utf8),
            let authorization = firstMatch(pattern: #"data-authorization="([^"]+)""#, in: html),
            !authorization.isEmpty
        else { throw QualityError.invalidResponse }
        guard let parseURL = URL(string: base + "/api/json-parse.php") else {
            throw QualityError.invalidResponse
        }
        var post = URLRequest(url: parseURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        post.httpMethod = "POST"
        post.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        post.setValue(base + "/", forHTTPHeaderField: "Referer")
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "route": route, "url": ep.url,
            "source": "qilin", "authorization": authorization,
        ]
        post.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: post)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
            let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            (top["success"] as? Bool) == true,
            let playURL = top["url"] as? String, playURL.hasPrefix("http")
        else { throw QualityError.invalidResponse }
        return playURL
    }
}

// MARK: - 937 解析（平台地址 → CMS 直链）

/// 937 解析（jx.937937.online）：纯 GET API，无登录、无 gate。
/// GET /api.php?action=resolve&url=<平台地址> → {status:"ready",
/// stream_url}，一次回 CMS 直链（实测《空枪》回电影天堂直链）。
/// 本质是平台地址翻译成 CMS 直链，画质就是 CMS 那档（约 1080P）；
/// dytt 链本机 403（CDN 按区域拦），手机待验。
enum Parse937Resolver {
    static let base = "https://jx.937937.online"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config)
    }()

    /// 逐个试平台原地址，返回第一条解析出的直链。
    static func resolve(platformURLs: [String]) async -> String? {
        for platformURL in platformURLs {
            if let url = await resolveOne(platformURL: platformURL) {
                return url
            }
        }
        return nil
    }

    private static func resolveOne(platformURL: String) async -> String? {
        await withTimeout(12) {
            guard var components = URLComponents(string: base + "/api.php") else {
                throw QualityError.invalidResponse
            }
            components.queryItems = [
                URLQueryItem(name: "action", value: "resolve"),
                URLQueryItem(name: "url", value: platformURL),
            ]
            guard let url = components.url else { throw QualityError.invalidResponse }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            request.setValue(
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36",
                forHTTPHeaderField: "User-Agent")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                (top["status"] as? String) == "ready",
                let streamURL = top["stream_url"] as? String, streamURL.hasPrefix("http")
            else { throw QualityError.invalidResponse }
            return streamURL
        }
    }
}

// MARK: - 麒麟解析（最后一 rung）

/// 麒麟解析（svip.qlplayer.cyou）：取播放器页拿 apiToken（192 字符，
/// 单次有效）+ cookie → GET api/resolve.php?token= 拿 m3u8。
/// 实测《空枪》1920×804（0.76Mbps）；只放最后当兜底。
enum QilinResolver {
    static let base = "https://svip.qlplayer.cyou"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config)
    }()

    static func resolve(platformURL: String) async -> String? {
        await withTimeout(14) {
            guard let token = try await fetchToken(platformURL: platformURL) else {
                throw QualityError.notFound
            }
            return try await fetchResolvedURL(token: token)
        }
    }

    /// GET /?url=<平台地址> → 播放器页 HTML 里的 apiToken: "…"。
    private static func fetchToken(platformURL: String) async throws -> String? {
        guard var components = URLComponents(string: base + "/") else {
            throw QualityError.invalidResponse
        }
        components.queryItems = [URLQueryItem(name: "url", value: platformURL)]
        guard let url = components.url else { throw QualityError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue(
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
            let html = String(data: data, encoding: .utf8)
        else { throw QualityError.invalidResponse }
        return firstMatch(pattern: #"apiToken:\s*"([^"]+)""#, in: html)
    }

    /// GET /api/resolve.php?token=（须带播放器页 cookie，同一 session
    /// 自动带）→ {code:200, url}。
    private static func fetchResolvedURL(token: String) async throws -> String {
        guard var components = URLComponents(string: base + "/api/resolve.php") else {
            throw QualityError.invalidResponse
        }
        components.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = components.url else { throw QualityError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue(
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
            let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            (top["code"] as? Int) == 200,
            let playURL = top["url"] as? String, playURL.hasPrefix("http")
        else { throw QualityError.invalidResponse }
        return playURL
    }
}

// MARK: - 梯子竞速与日志

/// 梯子日志：只记 rung、耗时、结果、直链 host，不记完整直链/token/cookie。
func ladderLog(_ message: String) {
    AppLog.log("[ladder] " + message)
}

func ladderHost(_ url: String) -> String {
    URLComponents(string: url)?.host ?? "?"
}

/// 一条 rung 的竞速结果：rank 越小画质越高（梯子顺序）。
struct RankedCandidate {
    let rank: Int
    let candidate: JuziResolved
}

/// 并行竞速多条 rung，总预算 deadline 秒：
/// - 预算内拿到候选后，若还在跑的 rung 排名都不比它高，立刻返回，
///   不等慢 rung；若有更高排名还在跑，等它成功或预算到期，
///   到期用已拿到的最高候选；
/// - 预算到期一条都没拿到返回 nil，调用方落回已知直链/下一档；
/// - 返回时取消其余 rung（不响应取消的只在后台跑，不挡返回）。
/// 旧版串行逐 rung 等：洛雪20+ZJ25+CO28+极速35+超清30+789/20，
/// 到已知能播的 CMS 直链前最坏等两分多钟，黑屏转圈就是这么来的。
func raceCandidates(
    deadline: Double,
    jobs: [(rank: Int, name: String, operation: () async -> RankedCandidate?)],
    onLate: ((JuziResolved) -> Void)? = nil,
    returnFirstNon4K: Bool = false
) async -> JuziResolved? {
    guard !jobs.isEmpty else { return nil }
    final class Box: @unchecked Sendable {
        let lock = NSLock()
        var continuation: CheckedContinuation<JuziResolved?, Never>?
        var finished = false
        var pendingRanks: [Int] = []
        var best: RankedCandidate?
        var tasks: [Task<Void, Never>] = []
        var timerTask: Task<Void, Never>?
        var onLate: ((JuziResolved) -> Void)?
        var returnFirstNon4K = false
        var cancelled = false
        var finishedValue: JuziResolved?
        func finishLocked() -> (CheckedContinuation<JuziResolved?, Never>?, JuziResolved?,
                                  [Task<Void, Never>], Task<Void, Never>?)? {
            guard !finished else { return nil }
            finished = true
            finishedValue = cancelled ? nil : best?.candidate
            let cont = continuation
            continuation = nil
            return (cont, finishedValue, tasks, timerTask)
        }
        func complete(jobRank: Int, result: RankedCandidate?) {
            lock.lock()
            if finished {
                if cancelled { lock.unlock(); return }
                // 竞速已返回（先播直链/低档），慢 rung 后解析出的候选
                // 交给 onLate 进画质面板/自动升档，不再取消丢弃——
                // 旧版到期取消任务，预算外 4K 永远进不了面板。
                let late = onLate
                lock.unlock()
                if let result {
                    ladderLog("late rung source=\(result.candidate.source) label=\(result.candidate.qualityLabel) host=\(ladderHost(result.candidate.url)) onLate=\(late != nil)")
                    late?(result.candidate)
                }
                return
            }
            if let idx = pendingRanks.firstIndex(of: jobRank) {
                pendingRanks.remove(at: idx)
            }
            if let result, best == nil || result.rank < best!.rank {
                best = result
            }
            var payload: (CheckedContinuation<JuziResolved?, Never>?, JuziResolved?,
                          [Task<Void, Never>], Task<Void, Never>?)?
            if let best {
                // 已拿到 4K 档就立刻返回：还在跑的更高 rank 同样是 4K 档，
                // 等它只是白等满预算（ZJ4K 1.8 秒就好、洛雪慢时旧版等满 7 秒）。
                // 还在跑的都不比已拿到的高（或全跑完了）也不等。
                // M6 无直链竞速：拿到非 4K 能播线即返回，不等更高
                // rank 的慢线（手动选线口径：默认能播线起播，4K/更好
                // 的线只进面板）。4K 竞速（returnFirstNon4K=false）
                // 仍按旧规则等更高 rank/预算。
                if (returnFirstNon4K && best.candidate.qualityLabel != "4K")
                    || best.candidate.sourceCN == "4K"
                    || pendingRanks.isEmpty
                    || best.rank <= (pendingRanks.min() ?? Int.max) {
                    payload = finishLocked()
                }
            } else if pendingRanks.isEmpty {
                payload = finishLocked()
            }
            let keepRunning = onLate != nil
            lock.unlock()
            if let payload {
                if !keepRunning { payload.2.forEach { $0.cancel() } }
                payload.3?.cancel()
                payload.0?.resume(returning: payload.1)
            }
        }
        func expire() {
            lock.lock()
            let payload = finishLocked()
            let keepRunning = onLate != nil
            lock.unlock()
            if let payload {
                if !keepRunning { payload.2.forEach { $0.cancel() } }
                payload.0?.resume(returning: payload.1)
            }
        }
        /// H5 真取消：父任务取消时取消全部子 job + 定时器，
        /// 迟到结果不再走 onLate（切集后旧集候选不进新集面板）。
        func cancelAll() {
            lock.lock()
            cancelled = true
            onLate = nil
            let payload = finishLocked()
            let allTasks = tasks
            let timer = timerTask
            lock.unlock()
            allTasks.forEach { $0.cancel() }
            timer?.cancel()
            payload?.0?.resume(returning: nil)
        }
    }
    let box = Box()
    box.onLate = onLate
    box.returnFirstNon4K = returnFirstNon4K
    box.pendingRanks = jobs.map(\.rank)
    let started = Date()
    return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
        box.lock.lock()
        if box.finished {
            let value = box.finishedValue
            box.lock.unlock()
            continuation.resume(returning: value)
            return
        }
        box.continuation = continuation
        box.lock.unlock()
        var tasks: [Task<Void, Never>] = []
        for job in jobs {
            tasks.append(Task.detached(priority: .utility) {
                let result = await job.operation()
                let elapsed = String(format: "%.1f", Date().timeIntervalSince(started))
                if let result {
                    ladderLog("rung \(job.name) ok \(elapsed)s source=\(result.candidate.source) label=\(result.candidate.qualityLabel) host=\(ladderHost(result.candidate.url))")
                } else {
                    ladderLog("rung \(job.name) nil \(elapsed)s")
                }
                box.complete(jobRank: job.rank, result: result)
            })
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
            guard !Task.isCancelled else { return }
            ladderLog("race deadline \(deadline)s reached")
            box.expire()
        }
        box.lock.lock()
        box.tasks = tasks
        box.timerTask = timer
        let alreadyFinished = box.finished
        box.lock.unlock()
        if alreadyFinished {
            if onLate == nil { tasks.forEach { $0.cancel() } }
            timer.cancel()
        }
        }
    } onCancel: {
        box.cancelAll()
    }
}

/// 并行收集全部 rung（画质面板用），总预算 deadline 秒，
/// 到期用已收集到的，不等最慢那条。
func collectCandidates(
    deadline: Double,
    jobs: [() async -> JuziResolved?],
    onFound: ((JuziResolved) -> Void)? = nil
) async -> [JuziResolved] {
    guard !jobs.isEmpty else { return [] }
    final class Box: @unchecked Sendable {
        let lock = NSLock()
        var continuation: CheckedContinuation<[JuziResolved], Never>?
        var finished = false
        var pending = 0
        var onFound: ((JuziResolved) -> Void)?
        var found: [JuziResolved] = []
        var tasks: [Task<Void, Never>] = []
        var timerTask: Task<Void, Never>?
        var cancelled = false
        var finishedValue: [JuziResolved] = []
        func finishLocked() -> (CheckedContinuation<[JuziResolved], Never>?,
                                  [JuziResolved], [Task<Void, Never>],
                                  Task<Void, Never>?)? {
            guard !finished else { return nil }
            finished = true
            finishedValue = cancelled ? [] : found
            let cont = continuation
            continuation = nil
            return (cont, finishedValue, tasks, timerTask)
        }
        func complete(_ result: JuziResolved?) {
            lock.lock()
            let wasFinished = finished
            pending -= 1
            if let result, !wasFinished { found.append(result) }
            let notify = cancelled ? nil : onFound
            lock.unlock()
            if let result {
                ladderLog("collect \(wasFinished ? "late" : "found") source=\(result.source) label=\(result.qualityLabel) host=\(ladderHost(result.url))")
                notify?(result)
            }
            lock.lock()
            let payload = (!wasFinished && pending <= 0) ? finishLocked() : nil
            let keepRunning = onFound != nil
            lock.unlock()
            if let payload {
                if !keepRunning { payload.2.forEach { $0.cancel() } }
                payload.3?.cancel()
                payload.0?.resume(returning: payload.1)
            }
        }
        func expire() {
            lock.lock()
            let payload = finishLocked()
            let keepRunning = onFound != nil
            lock.unlock()
            if let payload {
                // 有 onFound 时到期不取消慢 rung：迟到的 4K 还要
                // 进面板/自动升档，取消了就永远不显示（v1.0.38）。
                if !keepRunning { payload.2.forEach { $0.cancel() } }
                payload.0?.resume(returning: payload.1)
            }
        }
        /// H5 真取消：取消全部子 job，迟到结果不再 onFound。
        func cancelAll() {
            lock.lock()
            cancelled = true
            onFound = nil
            let payload = finishLocked()
            let allTasks = tasks
            let timer = timerTask
            lock.unlock()
            allTasks.forEach { $0.cancel() }
            timer?.cancel()
            payload?.0?.resume(returning: [])
        }
    }
    let box = Box()
    box.onFound = onFound
    box.pending = jobs.count
    return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
        box.lock.lock()
        if box.finished {
            let value = box.finishedValue
            box.lock.unlock()
            continuation.resume(returning: value)
            return
        }
        box.continuation = continuation
        box.lock.unlock()
        var tasks: [Task<Void, Never>] = []
        for job in jobs {
            tasks.append(Task.detached(priority: .utility) {
                box.complete(await job())
            })
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
            guard !Task.isCancelled else { return }
            box.expire()
        }
        box.lock.lock()
        box.tasks = tasks
        box.timerTask = timer
        let alreadyFinished = box.finished
        box.lock.unlock()
        if alreadyFinished {
            if onFound == nil { tasks.forEach { $0.cancel() } }
            timer.cancel()
        }
        }
    } onCancel: {
        box.cancelAll()
    }
}

// MARK: - 画质梯子

/// 画质梯子（CMS 路点播用）：按画质从高到低，每次返回下一个能解析出的
/// 候选（JuziResolved，复用会话现有的解析器 + 看门狗 + 换线机制）。
/// excluding 是已试过且播不了的 rung id——播失败的 rung 记进失败集合，
/// 换线时跳过它、试下一 rung；解析失败的 rung 当次直接跳过。
enum QualityLadder {
    static let lxyyID = "lxyy-4k"
    static let dduoID = "dduo-zj4k"
    static let dduoCO4KID = "dduo-co4k"
    static let hhkanAppID = "hhkan-app-4k"
    static let lxyy789ID = "lxyy-789"
    static let cmsDirectID = "cms-direct"
    static let hhkanID = "hhkan-4k"
    static let parse937ID = "parse-937"
    static let qilinID = "qilin"

    static func cmsOtherID(_ sourceID: String) -> String { "cms-" + sourceID }

    /// 梯子排名：越小画质越高。竞速时按它决定等不等慢 rung。
    /// 橘子默认路的线也排进来（4K-3 与梯子 4K 同档、蓝光 1080P 档），
    /// 迟到升档/面板排序共用同一把尺。
    static func rank(of source: String) -> Int {
        switch source {
        case lxyyID: return 0
        case dduoID: return 1
        case dduoCO4KID: return 2
        case "newxfyun": return 3
        case hhkanAppID: return 3
        case hhkanID: return 4
        case lxyy789ID: return 5
        case cmsDirectID: return 6
        case "vod_1080": return 6
        case parse937ID: return 8
        case qilinID: return 9
        default: return source.hasPrefix("cms-") ? 7 : 7
        }
    }

    /// 4K rung 集合：播失败后不永久排除——面板探查允许重探
    /// （新解析的地址可能已恢复），只是不自动升回刚死的那条。
    static func is4KRung(_ source: String) -> Bool {
        // 橘子 4K-3（newxfyun）2026-12-25 实测只回 token 不回直链，
        // 已停用，不再算 4K rung（旧失败集合里残留也无妨）。
        [lxyyID, dduoID, dduoCO4KID, hhkanAppID, hhkanID]
            .contains(source)
    }

    /// 选线面板显示的路线名（用户 2026-12-20 定可手动选线，
    /// 面板逐条列路线；好好看两条实测 1080，档名照实标）。
    static func routeName(for source: String, sourceCN: String = "") -> String {
        switch source {
        case lxyyID: return "洛雪"
        case dduoID: return "多多 ZJ4K"
        case dduoCO4KID: return "多多 CO4K"
        case hhkanAppID: return "好好看极速蓝光"
        case hhkanID: return "好好看超清2"
        case lxyy789ID: return "洛雪 789"
        case cmsDirectID: return "CMS 直链"
        case parse937ID: return "937 解析"
        case qilinID: return "麒麟解析"
        case "newxfyun": return "橘子 4K-3"
        case "vod_1080": return "橘子蓝光"
        default:
            if source.hasPrefix("cms-") {
                let id = String(source.dropFirst(4))
                return LibreTVSource.builtInSources.first { $0.id == id }?.name ?? "其他 CMS"
            }
            return sourceCN.isEmpty ? source : JuziLineName.display(for: sourceCN)
        }
    }

    /// 选线面板固定路线目录（影视梯子）：解析中/不可用也列出来，
    /// 不编假线——状态由探查结果决定。橘子自家线解析到才追加。
    static let panelCatalog: [(id: String, name: String, label: String)] = [
        (lxyyID, "洛雪", "4K"),
        (dduoID, "多多 ZJ4K", "4K"),
        (dduoCO4KID, "多多 CO4K", "4K"),
        (hhkanAppID, "好好看极速蓝光", "1080P"),
        (hhkanID, "好好看超清2", "1080P"),
        (lxyy789ID, "洛雪 789", "1080P"),
        (cmsDirectID, "CMS 直链", "1080P"),
        (parse937ID, "937 解析", "1080P"),
        (qilinID, "麒麟解析", "1080P"),
    ]

    /// 高画质 rung 竞速任务组（洛雪 4K 与 789 拆独立 job 并行，
    /// gate/session 由 LxyySource.accessGate 串行；其余各 rung 并行）。
    /// 旧版同任务串行：无直链竞速把 rank0 的整 job 滤掉时 789
    /// 跟着被滤、永远够不着（M2）。
    /// allowSliderPrompt 只在没有已知直链可落回时才开：
    /// 有直链时撞滑块不弹页挡播放，自动解不过就落回直链。
    private static func highQualityJobs(
        title: String, year: String?, partIndex: Int,
        excluding: Set<String>, allowCam: Bool, allowSliderPrompt: Bool
    ) -> [(rank: Int, name: String, operation: () async -> RankedCandidate?)] {
        var jobs: [(rank: Int, name: String, operation: () async -> RankedCandidate?)] = []
        if !excluding.contains(lxyyID) {
            jobs.append((rank: 0, name: "lxyy", operation: {
                guard let attempt = await LxyySource.resolve4K(
                    title: title, year: year, partIndex: partIndex,
                    allowCam: allowCam, allowSliderPrompt: allowSliderPrompt),
                    let url = attempt.playbackURL
                else { return nil }
                return RankedCandidate(
                    rank: 0,
                    candidate: JuziResolved(
                        url: url, source: lxyyID, sourceCN: "4K", is4K: true))
            }))
        }
        if !excluding.contains(lxyy789ID) {
            jobs.append((rank: 5, name: "lxyy789", operation: {
                guard let url = await LxyySource.resolve789(
                    title: title, year: year, partIndex: partIndex,
                    allowCam: allowCam, allowSliderPrompt: allowSliderPrompt)
                else { return nil }
                return RankedCandidate(
                    rank: 5,
                    candidate: JuziResolved(
                        url: url, source: lxyy789ID, sourceCN: "1080P", is4K: false))
            }))
        }
        if !excluding.contains(dduoID) {
            jobs.append((rank: 1, name: "zj4k", operation: {
                guard let url = await DduoSource.resolve4K(
                    title: title, year: year, partIndex: partIndex, allowCam: allowCam)
                else { return nil }
                return RankedCandidate(
                    rank: 1,
                    candidate: JuziResolved(
                        url: url, source: dduoID, sourceCN: "4K", is4K: true))
            }))
        }
        if !excluding.contains(dduoCO4KID) {
            jobs.append((rank: 2, name: "co4k", operation: {
                guard let url = await DduoSource.resolveCO4K(
                    title: title, year: year, partIndex: partIndex, allowCam: allowCam)
                else { return nil }
                return RankedCandidate(
                    rank: 2,
                    candidate: JuziResolved(
                        url: url, source: dduoCO4KID, sourceCN: "4K", is4K: true))
            }))
        }
        if !excluding.contains(hhkanAppID) {
            jobs.append((rank: 3, name: "hhkan-app", operation: {
                guard let url = await HhkanSource.resolveApp4K(
                    title: title, year: year, partIndex: partIndex, allowCam: allowCam)
                else { return nil }
                return RankedCandidate(
                    rank: 3,
                    candidate: JuziResolved(
                        url: url, source: hhkanAppID, sourceCN: "1080P", is4K: false))
            }))
        }
        if !excluding.contains(hhkanID) {
            jobs.append((rank: 4, name: "hhkan-web", operation: {
                guard let url = await HhkanSource.resolve4K(
                    title: title, year: year, partIndex: partIndex, allowCam: allowCam)
                else { return nil }
                return RankedCandidate(
                    rank: 4,
                    candidate: JuziResolved(
                        url: url, source: hhkanID, sourceCN: "1080P", is4K: false))
            }))
        }
        return jobs
    }

    /// 下一个候选（竞速版，v1.0.31）：
    /// - 有已知 CMS 直链时：高画质 rung 并行竞速 10 秒（换线重试 5 秒），
    ///   预算内拿到最高画质就播它，拿不到立刻播直链——不再串行
    ///   等每条 rung 的 20–35 秒超时（最坏两分多钟黑屏转圈）。
    /// - 没有直链（直链已播失败/枪版跳过）时：非 4K 能播线并行竞速
    ///   15 秒、拿到即返回（M6）；仍没有再补平台地址试 937/麒麟
    ///   12 秒（慢线垫底）。看看鸭 rc 已删线。
    /// 画质顺序不变（洛雪→ZJ4K→CO4K→极速蓝光→超清2→789→直链→
    /// 其他 CMS→937→麒麟），只是慢 rung 不再挡起播：
    /// 预算外才解析出的 4K 会出现在画质面板里，可手动切。
    static func nextCMSCandidate(
        title: String, year: String?, partIndex: Int,
        directEpisodes: [LibreTVEpisode], currentSourceID: String?,
        excluding: Set<String>, allowCam: Bool = false,
        onLateCandidate: ((JuziResolved) -> Void)? = nil
    ) async -> JuziResolved? {
        let direct: JuziResolved? = {
            guard !excluding.contains(cmsDirectID), partIndex < directEpisodes.count,
                  allowCam || (!CamFilter.isCam(title)
                      && !CamFilter.isCam(directEpisodes[partIndex].name))
            else { return nil }
            return JuziResolved(
                url: directEpisodes[partIndex].url,
                source: cmsDirectID, sourceCN: "1080P", is4K: false)
        }()
        ladderLog("next title=\(title) part=\(partIndex) excluding=\(excluding.sorted().joined(separator: ",")) direct=\(direct != nil)")

        if let direct {
            // v1.0.43 手动选线（用户定）：默认播能播的 CMS 直链，
            // 不竞速、不自动升档；其他路线后台探查只进选线面板，
            // 用户点哪条播哪条。旧版竞速抢 4K 起播，4K 线真机
            // 播不了/卡顿又被看门狗换线，用户看到的就是播不了。
            ladderLog("manual-mode default cms-direct host=\(ladderHost(direct.url))")
            return direct
        }

        // 没有已知直链：全部 rung 并行竞速，滑块可弹（没得落回）。
        var jobs = highQualityJobs(
            title: title, year: year, partIndex: partIndex,
            excluding: excluding, allowCam: allowCam, allowSliderPrompt: true)
        for source in LibreTVSource.fallbackSources(excludingCurrent: currentSourceID).prefix(4) {
            let rung = cmsOtherID(source.id)
            if excluding.contains(rung) { continue }
            jobs.append((rank: 7, name: rung, operation: {
                guard let url = await LibreTVSource.resolveEpisodeURL(
                    title: title, year: year, partIndex: partIndex, source: source,
                    allowCam: allowCam)
                else { return nil }
                return RankedCandidate(
                    rank: 7,
                    candidate: JuziResolved(
                        url: url, source: rung, sourceCN: "1080P", is4K: false))
            }))
        }
        // 手动选线：没直链时也先找能播的非 4K 线起播，4K 只进面板
        // 手动选。rank 0-2 是 4K rung（洛雪/ZJ/CO），其余（含拆出
        // 的 789 rank5、好好看 1080）都是能播线；拿到非 4K 即返回。
        let playableJobs = jobs.filter { $0.rank >= 3 }
        if let winner = await raceCandidates(
            deadline: 15, jobs: playableJobs, onLate: onLateCandidate,
            returnFirstNon4K: true) {
            ladderLog("winner \(winner.source) host=\(ladderHost(winner.url))")
            return winner
        }

        // 937 / 麒麟：需要平台原地址，补取一次（8 秒封顶）再竞速。
        if excluding.contains(parse937ID), excluding.contains(qilinID) {
            ladderLog("no candidate")
            return nil
        }
        let platformURLs = await withTimeout(8) {
            await LxyySource.platformURLs(
                title: title, year: year, partIndex: partIndex, allowCam: allowCam)
        } ?? []
        guard !platformURLs.isEmpty else {
            ladderLog("no candidate (no platform urls)")
            return nil
        }
        var parseJobs: [(rank: Int, name: String, operation: () async -> RankedCandidate?)] = []
        if !excluding.contains(parse937ID) {
            parseJobs.append((rank: 8, name: "parse937", operation: {
                guard let url = await Parse937Resolver.resolve(platformURLs: platformURLs)
                else { return nil }
                return RankedCandidate(
                    rank: 8,
                    candidate: JuziResolved(
                        url: url, source: parse937ID, sourceCN: "1080P", is4K: false))
            }))
        }
        if !excluding.contains(qilinID) {
            parseJobs.append((rank: 9, name: "qilin", operation: {
                for platformURL in platformURLs {
                    if let url = await QilinResolver.resolve(platformURL: platformURL) {
                        return RankedCandidate(
                            rank: 9,
                            candidate: JuziResolved(
                                url: url, source: qilinID, sourceCN: "1080P", is4K: false))
                    }
                }
                return nil
            }))
        }
        let winner = await raceCandidates(
            deadline: 12, jobs: parseJobs, onLate: onLateCandidate,
            returnFirstNon4K: true)
        ladderLog(winner.map { "winner \($0.source) host=\(ladderHost($0.url))" } ?? "no candidate")
        return winner
    }

    /// 画质面板用：并行解析全部 rung（总预算 40 秒后台跑、逐档 onFound 发布，
    /// 到期用已拿到的；慢线 CO4K/好好看常要 12–20 秒，20 秒封顶会把 4K 截掉），
    /// 返回每档实际能拿到的候选（按梯子顺序排，同画质只留第一个）。
    /// 枪版不进这里（allowCam=false）；播失败的 rung（excluding 里）
    /// 也不列。937/麒麟慢线垫底也进面板可选。
    static func allCandidates(
        title: String, year: String?, partIndex: Int,
        directEpisodes: [LibreTVEpisode], currentSourceID: String?,
        excluding: Set<String>,
        onFound: ((JuziResolved) -> Void)? = nil
    ) async -> [JuziResolved] {
        let directIsCam = CamFilter.isCam(title)
            || (partIndex < directEpisodes.count
                && CamFilter.isCam(directEpisodes[partIndex].name))
        var jobs: [() async -> JuziResolved?] = []
        for job in highQualityJobs(
            title: title, year: year, partIndex: partIndex,
            excluding: excluding, allowCam: false, allowSliderPrompt: false)
        {
            jobs.append { await job.operation()?.candidate }
        }
        // 全部内置 CMS 源都进选线面板探查（用户定全部接入），并行跑。
        for source in LibreTVSource.fallbackSources(excludingCurrent: currentSourceID) {
            let rung = cmsOtherID(source.id)
            if excluding.contains(rung) { continue }
            jobs.append {
                guard let url = await LibreTVSource.resolveEpisodeURL(
                    title: title, year: year, partIndex: partIndex, source: source)
                else { return nil }
                return JuziResolved(url: url, source: rung, sourceCN: "1080P", is4K: false)
            }
        }
        var ordered = await collectCandidates(deadline: 40, jobs: jobs, onFound: onFound)
        if !excluding.contains(cmsDirectID), !directIsCam, partIndex < directEpisodes.count {
            ordered.append(JuziResolved(
                url: directEpisodes[partIndex].url,
                source: cmsDirectID, sourceCN: "1080P", is4K: false))
        }
        ordered.sort { rank(of: $0.source) < rank(of: $1.source) }
        // 选线面板逐条列路线（v1.0.39）：同档多条线都保留，
        // 不再同画质只留第一个——旧版面板只有 4K/1080P 两档，
        // 用户选不了路线。只按 rung id 去重。
        var seenIDs = Set<String>()
        var deduped: [JuziResolved] = []
        for item in ordered where seenIDs.insert(item.source).inserted {
            deduped.append(item)
        }
        // 789 已拆独立 job 并行探查；这里只作兜底：job 没探到时
        // 再补解析一次（gate cookie 已热），面板能选 789。
        if deduped.contains(where: { $0.source == lxyyID }),
           !deduped.contains(where: { $0.source == lxyy789ID }),
           !excluding.contains(lxyy789ID),
           let url = await LxyySource.resolve789(
               title: title, year: year, partIndex: partIndex,
               allowCam: false, allowSliderPrompt: false)
        {
            let item = JuziResolved(
                url: url, source: lxyy789ID, sourceCN: "1080P", is4K: false)
            deduped.append(item)
            onFound?(item)
        }
        // 937/麒麟也进面板可选（慢线垫底）：并行收集全部，
        // 逐条 onFound 发布。看看鸭已删线。
        do {
            let platformURLs = await withTimeout(8) {
                await LxyySource.platformURLs(
                    title: title, year: year, partIndex: partIndex)
            } ?? []
            var fallbackJobs: [() async -> JuziResolved?] = []
            if !excluding.contains(parse937ID), !platformURLs.isEmpty,
               !deduped.contains(where: { $0.source == parse937ID }) {
                fallbackJobs.append {
                    guard let url = await Parse937Resolver.resolve(
                        platformURLs: platformURLs)
                    else { return nil }
                    return JuziResolved(
                        url: url, source: parse937ID, sourceCN: "1080P", is4K: false)
                }
            }
            if !excluding.contains(qilinID), !platformURLs.isEmpty,
               !deduped.contains(where: { $0.source == qilinID }) {
                fallbackJobs.append {
                    for platformURL in platformURLs {
                        if let url = await QilinResolver.resolve(platformURL: platformURL) {
                            return JuziResolved(
                                url: url, source: qilinID, sourceCN: "1080P", is4K: false)
                        }
                    }
                    return nil
                }
            }
            let fallback = await collectCandidates(deadline: 12, jobs: fallbackJobs, onFound: onFound)
            for item in fallback where seenIDs.insert(item.source).inserted {
                deduped.append(item)
            }
        }
        deduped.sort { rank(of: $0.source) < rank(of: $1.source) }
        ladderLog("allCandidates \(deduped.map(\.source).joined(separator: ","))")
        return deduped
    }

    /// 只剩枪版时的探查：自动梯子全灭（allowCam=false 时）才调，
    /// 返回第一条枪版候选（sourceCN 标“枪版”），供画质面板标明、
    /// 让用户自己决定播不播；找不到回 nil（界面照实报没有可播线路）。
    /// 顺序：当前详情本身 → 其他 CMS 源。
    static func camOnlyCandidate(
        title: String, year: String?, partIndex: Int,
        directEpisodes: [LibreTVEpisode], currentSourceID: String?
    ) async -> JuziResolved? {
        if partIndex < directEpisodes.count,
           CamFilter.isCam(title) || CamFilter.isCam(directEpisodes[partIndex].name)
        {
            return JuziResolved(
                url: directEpisodes[partIndex].url,
                source: cmsDirectID, sourceCN: "枪版", is4K: false)
        }
        for source in LibreTVSource.fallbackSources(excludingCurrent: currentSourceID).prefix(4) {
            if let url = await LibreTVSource.resolveEpisodeURL(
                title: title, year: year, partIndex: partIndex, source: source,
                allowCam: true, onlyCam: true)
            {
                return JuziResolved(
                    url: url, source: cmsOtherID(source.id), sourceCN: "枪版", is4K: false)
            }
        }
        return nil
    }

    /// Juzi 路（默认路）的前置 4K：线路选“自动”时先竞速高画质 rung
    ///（10 秒预算），没有再走 Juzi 自己的线路（含 4K-3）；
    /// 手动选了线的尊重用户选择。撞滑块不弹页挡播放（有 Juzi 线落回）。
    /// onLate 必须传：预算外迟到的 4K 进面板/自动升档，旧版没传
    /// 直接取消丢弃，橘子默认路永远等不到迟到 4K（v1.0.38 修）。
    static func lxyyCandidate(
        title: String, year: String?, partIndex: Int,
        excluding: Set<String> = [],
        onLate: ((JuziResolved) -> Void)? = nil
    ) async -> JuziResolved? {
        var excluded = excluding
        excluded.insert(lxyy789ID)
        let jobs = highQualityJobs(
            title: title, year: year, partIndex: partIndex,
            excluding: excluded, allowCam: false, allowSliderPrompt: false)
        ladderLog("lxyyCandidate title=\(title) part=\(partIndex) excluding=\(excluded.sorted().joined(separator: ",")) onLate=\(onLate != nil)")
        return await raceCandidates(deadline: 10, jobs: jobs, onLate: onLate)
    }

    /// 橘子默认路画质面板探查：梯子高画质 rung 与橘子自家线路
    /// 并行解析，逐档 onFound 发布（迟到也发）；返回已收集到的。
    /// 手动选线时不探梯子（尊重用户选择），只列橘子线路。
    static func juziAllCandidates(
        detail: JuziDetail, episode: Int,
        title: String, year: String?, partIndex: Int,
        choice: JuziLineChoice, excluding: Set<String>,
        onFound: ((JuziResolved) -> Void)? = nil
    ) async -> [JuziResolved] {
        ladderLog("juziAllCandidates title=\(title) ep=\(episode) excluding=\(excluding.sorted().joined(separator: ","))")
        async let ladderCollected: [JuziResolved] = {
            guard choice == .auto else { return [] }
            let excluded = excluding
            let jobs = highQualityJobs(
                title: title, year: year, partIndex: partIndex,
                excluding: excluded, allowCam: false, allowSliderPrompt: false
            ).map { job in
                { await job.operation()?.candidate }
            }
            return await collectCandidates(deadline: 40, jobs: jobs, onFound: onFound)
        }()
        let juziCandidates = await JuziSource.resolveEpisodeCandidates(
            detail: detail, episode: episode,
            preferredLine: choice, excluding: excluding)
        for candidate in juziCandidates { onFound?(candidate) }
        var ordered = juziCandidates + (await ladderCollected)
        // 789 独立 job 没探到时补解析一次供面板选线（兜底）。
        if choice == .auto,
           ordered.contains(where: { $0.source == lxyyID }),
           !ordered.contains(where: { $0.source == lxyy789ID }),
           !excluding.contains(lxyy789ID),
           let url = await LxyySource.resolve789(
               title: title, year: year, partIndex: partIndex,
               allowCam: false, allowSliderPrompt: false)
        {
            let item = JuziResolved(
                url: url, source: lxyy789ID, sourceCN: "1080P", is4K: false)
            ordered.append(item)
            onFound?(item)
        }
        var seenIDs = Set<String>()
        ordered = ordered.filter { seenIDs.insert($0.source).inserted }
        ordered.sort { rank(of: $0.source) < rank(of: $1.source) }
        ladderLog("juziAllCandidates done \(ordered.map(\.source).joined(separator: ","))")
        return ordered
    }
}
