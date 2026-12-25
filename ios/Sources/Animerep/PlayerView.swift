import Combine
import SwiftUI

/// 播放会话：VLC 引擎 + 解析/画质/弹幕/历史上报的全部状态与逻辑。
///
/// v1.0.5 从 PlayerView 里抽出来，由 DetailView 持有（@StateObject）：
/// 内嵌播放器与全屏播放器是同一个会话的两个视图——同一个 VLCPlayer、
/// 同一份解析结果，全屏进出不重建播放器、不重新解析、不丢进度。
/// MineView 的下载播放也用它（单独一个会话，全屏播，关掉即停）。
final class PlayerSession: ObservableObject {
    /// 当前这部视频（建会话时定，不变）。
    let video: Video
    /// 当前播放源（点播/切集时定）。
    @Published var group: PlayGroup?
    /// 当前集：DetailView 的 selectedPart 与它双向同步——详情页剧集方块
    /// 点按改 selectedPart 再调 play()；全屏选集面板里切集改这里，
    /// DetailView 监听 currentPart 回写 selectedPart。
    @Published var currentPart: String = ""

    let player = VLCPlayer()
    let danmuEngine = DanmuEngine()
    private let api = APIClient.shared
    private let downloads = DownloadStore.shared

    @Published var resolved: [ResolvedURL] = []
    @Published var selectedQuality: ResolvedURL?
    /// 当前在播资源的估算大小文字（v1.0.32）：只供详情页元信息区显示，
    /// 画质面板和播放页不加。nil = 还没算出/拿不到，详情页显示“—”。
    @Published var currentResourceSizeText: String?
    @Published var isResolving = false
    @Published var errorMessage: String?
    /// 全程停滞提示（H4）：进度停滞时横幅提示，不占 errorMessage
    /// （那会换成报错页藏控制条）；进度恢复自动清。
    @Published var stallMessage: String?
    /// 进过一次播放（点播/历史续播/切集）后为 true：内嵌播放器据此从
    /// 封面待播态切到播放态，之后不再回封面。
    @Published var hasStarted = false
    @Published var danmuEnabled = true
    @Published var playbackRate: Double = 1.0
    @Published var videoRatio: PlayerRatio = .auto

    var preferredQualityName: String?
    var failedQualityIds: Set<UUID> = []
    /// 起播位置只用一次（首次 loadPart 时消费掉）：切集 / 重试 / 换画质
    /// 都从当前进度走，不再回跳到历史那个时间点。
    var pendingStartTime: Double = 0
    var danmuPool: [DanmuItem] = []
    var danmuFetchedWindows: Set<Int> = []
    var danmuFetchedUntil = 0

    private var reportTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    /// 已离开详情页停播：异步解析/换线回来时靠它和世代号丢弃结果，
    /// 不在用户已经离开后又起播（返回后声音还在）。重新点播清掉。
    private var isStopped = false
    private var sessionGeneration = 0

    init(video: Video) {
        self.video = video
        // 播放器报错 → 自动降清晰度重试（原来是 PlayerView 的 onChange）。
        player.$errorMessage
            .compactMap { $0 }
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.handlePlaybackError() }
            }
            .store(in: &cancellables)
    }

    // MARK: - 点播 / 切集

    /// 点播：定好播放源与集数再加载（详情页剧集方块、历史续播、
    /// MineView 下载播放都走这里）。
    @MainActor
    func play(group: PlayGroup, part: String, startTime: Double = 0) async {
        self.group = group
        pendingStartTime = startTime
        await loadPart(part)
    }

    // MARK: - 影视源直连（LibreTV 个人版）

    /// 直连分集地址（已是 m3u8 直链）：不走 /app/video/play 解析、
    /// 不拉弹幕、不上报服务端历史；本机历史照写（saveLocalHistory）。
    /// 只在用户自己填了源、从影视搜索/目录点播时用；
    /// 动漫共和国原有链路不受影响。
    private var directURLsByPart: [String: String] = [:]
    /// 直连模式（PlayerView 据此藏起“收藏/下载”——影视源的片子不在
    /// 动漫共和国体系里，那两个按钮调动漫接口只会报错）。
    var isDirectMode = false
    /// 默认路已解析出的分集地址（含线路名）：token 有时效，
    /// 换线重试时要知道缓存地址属于哪条线路，才能把它记进失败集合。
    private var juziResolvedByPart: [String: JuziResolved] = [:]

    /// 直连点播：episodes 是详情里解析出的（集名，分集直链）。
    @MainActor
    func playDirect(episodes: [LibreTVEpisode], part: String) async {
        guard !episodes.isEmpty else { return }
        juziEpisodeResolver = nil
        juziResolvedByPart = [:]
        juziDetailContext = nil
        isQualityLadderMode = false
        onlyCamAvailable = false
        directQualityOptions = []
        group = PlayGroup(
            play: "libretv-direct", play_zh: "影视源",
            single_clarity_display: nil, oid: nil, part: episodes.map(\.name))
        var map: [String: String] = [:]
        for episode in episodes where map[episode.name] == nil {
            map[episode.name] = episode.url
        }
        directURLsByPart = map
        isDirectMode = true
        await loadPart(part)
    }

    /// 画质优先点播（v1.0.21，CMS 路）：不再固定播详情里那条直链，
    /// 而是按 4K → 1080P 的梯子取片（v1.0.23 起 720P 不要），
    /// 每次取当前能拿到的最高画质；取不到高画质才回落，
    /// 全部试完才报“没有可播的线路”。
    /// 复用现有的解析器 + 看门狗 + 换线机制：梯子就是
    /// juziEpisodeResolver，每 rung 一个内部 id（播不了记进失败集合，
    /// 换线时跳过已试 rung、试下一 rung）；直链缓存先留空，
    /// 让梯子从第一 rung 开始试（loadPart 里直链 map 为空时才调解析器）。
    /// 切集时 loadPart 直接调同一个解析器，集名换算集号在闭包里现算。
    @MainActor
    func playBestQuality(
        episodes: [LibreTVEpisode], part: String,
        title: String, year: String?, video: LibreTVVideo
    ) async {
        guard !episodes.isEmpty else { return }
        juziEpisodeResolver = nil
        juziResolvedByPart = [:]
        juziDetailContext = nil
        directVideo = video
        group = PlayGroup(
            play: "libretv-direct", play_zh: "影视源",
            single_clarity_display: nil, oid: nil, part: episodes.map(\.name))
        directURLsByPart = [:]
        isDirectMode = true
        isQualityLadderMode = true
        ladderEpisodes = episodes
        ladderTitle = title
        ladderYear = year
        ladderSourceID = video.source?.id
        cancelQualityProbe()
        anime4KTask?.cancel()
        anime4KTask = nil
        qualityOptionsLoadedForPart = nil
        qualityProbeLastAt = [:]
        manualQualitySwitchPart = nil
        failedResetDoneForPart = nil
        onlyCamAvailable = false
        directQualityOptions = []
        let currentSourceID = video.source?.id
        juziEpisodeResolver = { [weak self] partName, excluding in
            let partIndex = episodes.firstIndex(where: { $0.name == partName }) ?? 0
            return await QualityLadder.nextCMSCandidate(
                title: title, year: year, partIndex: partIndex,
                directEpisodes: episodes, currentSourceID: currentSourceID,
                excluding: excluding,
                onLateCandidate: { candidate in
                    Task { @MainActor [weak self] in
                        await self?.handleLateCandidate(candidate, part: partName)
                    }
                })
        }
        await loadPart(part)
    }

    /// 默认路直连点播：分集地址不在 map 里（token 有时效，每集现解析），
    /// 切集/重播时走 juziEpisodeResolver 实时解析，解析出的地址缓存进 map。
    /// 与 playDirect 同样走 VLC 直连，不走 /app/video/play、不拉弹幕、
    /// 不上报服务端历史；本机历史照写。4K 是 HEVC 3840x1632，苹果全栈拒收，只靠 VLC 软解
    ///（和动漫共和国 162 集 4K 同一处理）；不要改成 AVPlayer。
    ///
    /// resolver 的第二个参数是已试过且播不了的线路集合：解析时跳过它们，
    /// 换线不再试同一条死线。返回解析成功的线路（含地址与线路名）。
    /// 详情页是哪个影视（LibreTVVideo）：直连写本机历史时用，
    /// 历史页点按靠它回影视详情续播，不走动漫共和国详情。
    var directVideo: LibreTVVideo?
    var juziEpisodeResolver: ((String, Set<String>) async -> JuziResolved?)?
    /// 橘子默认路上下文（v1.0.38 进梯子模式后画质面板探查用）：
    /// 详情 + 选线 + 是否电影；CMS 路为 nil。
    private var juziDetailContext: (detail: JuziDetail, choice: JuziLineChoice, isMovie: Bool)?
    /// 当前在播的线路（换线重试时把它记进失败集合）。
    var juziCurrentSource: String?
    /// 本集已试过且播不了的线路（解析失败、探活失败、播放失败都记进来）。
    var juziFailedSources: Set<String> = []
    /// 直连换线时通知详情页更新“正在播”的线路名。
    var onDirectLineChanged: ((JuziResolved) -> Void)?
    /// load 世代：看门狗只认最新一次 load，旧的超时不触发换线。
    private var loadGeneration = 0
    /// 换线进行中：VLC 报错与看门狗可能同时触发换线，
    /// 不挡住的话第二次会把刚换上的新线路误记失败、直接跳过。
    private var retryInProgress = false
    /// 换线进行中又来报错/判死：排队一次，不丢弃（M3 保证）。
    private var retryQueued = false

    // MARK: - 画质选择（v1.0.23，CMS 画质梯子模式）

    /// 画质梯子模式（playBestQuality）：播放器“清晰度”面板列真实可播的
    /// 档位（后台并行解析各 rung，同画质只留第一个），枪版不自动进。
    var isQualityLadderMode = false
    /// 梯子上下文（刷新画质选项用）：点播时那集的分集、标题、年份、源。
    private var ladderEpisodes: [LibreTVEpisode] = []
    private var ladderTitle = ""
    private var ladderYear: String?
    private var ladderSourceID: String?

    /// 画质面板里的一档：label 是 4K / 1080P，枪版那档 label 是“枪版”。
    struct DirectQualityOption: Identifiable, Hashable {
        /// rung id（换线失败集合里记的就是它）。
        let id: String
        /// 路线名（洛雪/橘子 4K-3/CMS 直链…）：选线面板逐条列。
        var routeName: String = ""
        let label: String
        let url: String
        let isCam: Bool
        /// 解析返回的请求头（橘子线），切到这一档时带给 VLC。
        var headers: [String: String] = [:]
        /// 这一档刚播失败过：面板标记（不永久移除，重探/手点可重试）。
        var isFailed: Bool = false
    }

    /// 是否有画质档位入口（竖屏/更多菜单用）：梯子模式或动漫多档。
    var hasQualityEntry: Bool {
        // 动漫也常驻入口：面板列动漫共和国/橘子/洛雪三线状态，
        // 4K 还没探到时也能进面板看解析中/不可用。
        isQualityLadderMode || !isDirectMode
    }

    /// 选线面板每条路线的资源大小（option id → 显示文案）：
    /// 复用 ResourceSize 异步估算，真实值不带约、估算带约、
    /// 拿不到“—”；没算完显示“计算中”。缓存复用不重复请求。
    @Published var routeSizeText: [String: String] = [:]
    /// 本集画质探查是否已跑完一轮（面板区分解析中/不可用）。
    @Published var qualityProbeDone = false
    /// 动漫 4K 线状态（lxyy-4k → loading/available/unavailable；橘子 4K-3 已停用）。
    @Published var animeRouteStates: [String: String] = [:]
    /// 手动选线前的原线：手动选的线播失败时自动回落它保进度。
    private var previousManualOption: DirectQualityOption?
    /// 动漫手动切档前的原档（同上，动漫路）。
    private var previousManualAnime: ResolvedURL?
    /// 画质探查世代：取消/重探时 +1，旧探查回调据此丢弃（H5/H6）。
    private var qualityProbeGeneration = 0

    /// 大小文案待发布队列：攒 300ms 一次发布，避免 12 条路线
    /// 逐条写 @Published 触发整页重绘（v1.0.40 防卡死）。
    /// H1/H2：队列项带 generation+part+url，切集清队列且回调
    /// 三重校验，旧集大小/选项不盖新集（旧版只按 id，旧集回调
    /// 把新集同 id 路线大小写成旧集的）。
    private struct PendingRouteSize {
        let text: String
        let generation: Int
        let part: String
        let url: String
    }
    private var pendingRouteSizes: [String: PendingRouteSize] = [:]
    private var routeSizeRequested: Set<String> = []
    private var routeSizeTasks: [String: Task<Void, Never>] = [:]

    /// 切集/停播清面板待发布队列与大小请求（H1/H2）。
    @MainActor
    private func clearPanelQueues() {
        pendingMergeOptions = [:]
        pendingRouteSizes = [:]
        routeSizeRequested = []
        for task in routeSizeTasks.values { task.cancel() }
        routeSizeTasks = [:]
    }

    /// 异步算一条路线的资源大小填进面板（不卡面板/播放）。
    /// 只在打开选线面板时调（fetchAllRouteSizes，M9），
    /// 起播/探查不算大小抢带宽。
    @MainActor
    func fetchRouteSize(id: String, url: String, headers: [String: String] = [:]) {
        let generation = sessionGeneration
        let part = currentPart
        let requestKey = "\(generation)|\(part)|\(id)|\(url)"
        if routeSizeText[id] != nil || routeSizeRequested.contains(requestKey) { return }
        routeSizeRequested.insert(requestKey)
        pendingRouteSizes[id] = PendingRouteSize(
            text: "计算中", generation: generation, part: part, url: url)
        schedulePanelFlush()
        let duration = player.duration
        routeSizeTasks[requestKey] = Task.detached(priority: .utility) { [weak self] in
            let info = await ResourceSize.size(
                for: url, durationHint: duration, headers: headers)
            await MainActor.run {
                guard let self else { return }
                self.routeSizeTasks.removeValue(forKey: requestKey)
                guard self.sessionGeneration == generation,
                      self.currentPart == part else {
                    ladderLog("route size drop stale id=\(id) part=\(part) current=\(self.currentPart)")
                    return
                }
                // url 校验：同 id 路线已被新地址替换时旧大小不落。
                let urlStillCurrent =
                    self.directQualityOptions.contains { $0.id == id && $0.url == url }
                    || self.resolved.contains { $0.url == url }
                    || self.selectedQuality?.url == url
                guard urlStillCurrent else {
                    ladderLog("route size drop url-mismatch id=\(id)")
                    return
                }
                self.pendingRouteSizes[id] = PendingRouteSize(
                    text: info?.displayText ?? "—",
                    generation: generation, part: part, url: url)
                self.schedulePanelFlush()
                ladderLog("route size id=\(id) text=\(info?.displayText ?? "nil")")
            }
        }
    }

    /// 打开选线面板时才算各路线大小（不与播放抢带宽，M9）。
    @MainActor
    func fetchAllRouteSizes() {
        for option in directQualityOptions {
            fetchRouteSize(id: option.id, url: option.url, headers: option.headers)
        }
        for item in resolved {
            let rowID = item.routeName == "洛雪" ? "lxyy-4k" : "anime-" + item.url
            fetchRouteSize(id: rowID, url: item.url, headers: item.headers)
        }
    }

    /// 面板状态节流发布：merge/大小结果先攒队列，300ms 合并发布一次。
    private struct PendingMerge {
        let option: DirectQualityOption
        let generation: Int
        let part: String
    }
    private var pendingMergeOptions: [String: PendingMerge] = [:]
    private var panelFlushScheduled = false
    /// merge flush 日志节流（v1.0.45）：探查期每条路线到货都 flush
    /// 一次，旧版一条 flush 一条带全 panel 列表的长日志刷屏；
    /// 现在 2 秒最多一条、只记 count（发布逻辑不变）。
    private var lastMergeFlushLogDate = Date.distantPast
    private func schedulePanelFlush() {
        guard !panelFlushScheduled else { return }
        panelFlushScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            self?.flushPanelUpdates()
        }
    }
    /// 立即发布攒着的面板更新（探查收尾判 4K、切线前调）。
    /// H1/H2：发布前按 generation+part 过滤，旧集队列项丢弃记日志。
    @MainActor
    func flushPanelUpdates() {
        panelFlushScheduled = false
        if !pendingRouteSizes.isEmpty {
            for (id, pending) in pendingRouteSizes {
                guard pending.generation == sessionGeneration,
                      pending.part == currentPart else {
                    ladderLog("route size flush drop stale id=\(id) part=\(pending.part) current=\(currentPart)")
                    continue
                }
                routeSizeText[id] = pending.text
            }
            pendingRouteSizes = [:]
        }
        guard !pendingMergeOptions.isEmpty else { return }
        let incoming = pendingMergeOptions.values.compactMap { pending -> DirectQualityOption? in
            guard pending.generation == sessionGeneration,
                  pending.part == currentPart else {
                ladderLog("merge flush drop stale id=\(pending.option.id) part=\(pending.part) current=\(currentPart)")
                return nil
            }
            return pending.option
        }
        pendingMergeOptions = [:]
        guard !incoming.isEmpty else { return }
        var options = directQualityOptions
        for option in incoming {
            options.removeAll { $0.id == option.id }
            if !option.isCam { options.removeAll { $0.isCam } }
            options.append(option)
        }
        if incoming.contains(where: { !$0.isCam }), onlyCamAvailable {
            onlyCamAvailable = false
        }
        directQualityOptions = options.sorted {
            QualityLadder.rank(of: $0.id) < QualityLadder.rank(of: $1.id)
        }
        if Date().timeIntervalSince(lastMergeFlushLogDate) >= 2 {
            lastMergeFlushLogDate = Date()
            ladderLog("merge flush count=\(incoming.count) panelCount=\(directQualityOptions.count)")
        }
        // v1.0.43：大小计算不在探查时抢带宽（12 条路线逐条拉清单
        // 与播放分片抢网是卡顿来源之一），打开选线面板才算。
    }

    @Published var directQualityOptions: [DirectQualityOption] = []
    @Published var directQualityLoading = false
    /// 只剩枪版：自动梯子全灭、探查只找到枪版。界面如实报“暂无非枪版线路”，
    /// 画质面板里把枪版那条标明、让用户自己决定播不播，不自动播。
    @Published var onlyCamAvailable = false
    /// 已取过画质选项的（标题|集名）：切集才重新取；同一集不再重复解析。
    private var qualityOptionsLoadedForPart: String?
    /// 没探到 4K 时的探查冷却（key→上次探查时间）：不置 loaded
    /// 标记（旧版置了永不重探），但 45 秒内不重复全量探查。
    private var qualityProbeLastAt: [String: Date] = [:]
    private var qualityOptionsTask: Task<Void, Never>?
    /// 失败集合重置只做一次/集（防换线死循环，见 retryDirectLine）。
    private var failedResetDoneForPart: String?
    /// 用户手动切过画质的集：迟到 4K 只进面板、不再自动升档抢方向盘。
    private var manualQualitySwitchPart: String?

    /// 取消画质探查并复位 loading（H5/H6）：世代 +1 使旧回调
    /// 全部丢弃，子任务真取消，directQualityLoading 立刻复位
    /// （旧版取消后 loading 永远 true，面板一直“解析中”）。
    @MainActor
    private func cancelQualityProbe() {
        qualityProbeGeneration += 1
        qualityOptionsTask?.cancel()
        qualityOptionsTask = nil
        directQualityLoading = false
    }

    /// 探查子任务取消收尾：仍是当前探查才复位 loading，
    /// 已被新探查取代时不碰新探查的 loading（H6）。
    @MainActor
    private func resetProbeLoadingIfCurrent(_ probeGeneration: Int) {
        guard qualityProbeGeneration == probeGeneration else { return }
        directQualityLoading = false
        qualityOptionsTask = nil
        ladderLog("quality probe cancelled loading-reset gen=\(probeGeneration)")
    }

    /// 刷新当前集的画质选项（后台并行解析各 rung，逐档发布并自动
    /// 升档；普通档一位都没有时再探查枪版）。起播后、切集后、打开
    /// 画质面板时调；探到 4K 才置 loaded 标记，没探到不置（旧版
    /// 没探到也置、永不重探，慢线 4K 永远不显示），只记 45 秒冷却；
    /// 切集时旧任务取消、旧集结果不盖新集。force 跳过冷却/loaded
    ///（换线后、用户手动打开面板时）。
    @MainActor
    func refreshDirectQualityOptions(force: Bool = false) async {
        guard isQualityLadderMode, !ladderTitle.isEmpty else {
            ladderLog("quality probe skip not-ladder titleEmpty=\(ladderTitle.isEmpty)")
            return
        }
        let part = currentPart
        let generation = sessionGeneration
        let key = ladderTitle + "|" + part
        if !force {
            if qualityOptionsLoadedForPart == key {
                ladderLog("quality probe skip loaded key=\(key)")
                return
            }
            if let last = qualityProbeLastAt[key],
               Date().timeIntervalSince(last) < 45 {
                ladderLog("quality probe skip cooldown key=\(key)")
                return
            }
        }
        ladderLog("quality probe start key=\(key) force=\(force) current=\(juziCurrentSource ?? "-")")
        qualityProbeLastAt[key] = Date()
        // M8 快照参数：detached 探查只读快照，不在后台线程读
        // session 可变状态（旧版直接读 ladderEpisodes/failedSources
        // 等，与主线程写并发）。回写一律 MainActor + 世代校验。
        let snapshotEpisodes = ladderEpisodes
        let snapshotTitle = ladderTitle
        let snapshotYear = ladderYear
        let snapshotSourceID = ladderSourceID
        let snapshotContext = juziDetailContext
        let snapshotCurrent = juziCurrentSource
        let snapshotCached = juziResolvedByPart[part]
        let snapshotOptions = directQualityOptions
        // 播失败的 4K rung 允许重探（不永久排除），其余失败 rung 跳过。
        let excluding = juziFailedSources.filter { !QualityLadder.is4KRung($0) }
        qualityOptionsTask?.cancel()
        qualityProbeGeneration += 1
        let probeGeneration = qualityProbeGeneration
        let probeStarted = Date()
        // v1.0.40：探查 detached 后台跑，不继承主线程。
        let task = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await MainActor.run {
                guard self.qualityProbeGeneration == probeGeneration else { return }
                self.directQualityLoading = true
                self.qualityProbeDone = false
            }
            if Task.isCancelled {
                await self.resetProbeLoadingIfCurrent(probeGeneration)
                return
            }
            let partIndex = snapshotEpisodes.firstIndex(where: { $0.name == part }) ?? 0
            let onFound: (JuziResolved) -> Void = { [weak self] item in
                Task { @MainActor [weak self] in
                    guard let self, self.currentPart == part,
                          self.sessionGeneration == generation,
                          self.qualityProbeGeneration == probeGeneration else { return }
                    // 探查找到的档和迟到候选同一处理：进面板 +
                    // 当前档更低时自动升（旧版只合并菜单不自动升，
                    // 探到 4K 也不会切过去，用户看到没 4K）。
                    await self.handleLateCandidate(item, part: part)
                }
            }
            let candidates: [JuziResolved]
            if let context = snapshotContext {
                let episode = JuziSource.episodeNumber(fromName: part) ?? 1
                candidates = await QualityLadder.juziAllCandidates(
                    detail: context.detail, episode: episode,
                    title: snapshotTitle, year: snapshotYear,
                    partIndex: context.isMovie ? 0 : max(0, episode - 1),
                    choice: context.choice, excluding: excluding,
                    onFound: onFound)
            } else {
                candidates = await QualityLadder.allCandidates(
                    title: snapshotTitle, year: snapshotYear, partIndex: partIndex,
                    directEpisodes: snapshotEpisodes, currentSourceID: snapshotSourceID,
                    excluding: excluding, onFound: onFound)
            }
            if Task.isCancelled {
                await self.resetProbeLoadingIfCurrent(probeGeneration)
                return
            }
            var options = candidates.map { item in
                DirectQualityOption(
                    id: item.source,
                    routeName: QualityLadder.routeName(for: item.source, sourceCN: item.sourceCN),
                    label: item.qualityLabel,
                    url: item.url, isCam: false, headers: item.headers)
            }
            // 当前在播的那 rung 要在选项里（比如麒麟兜底播起来时，面板里
            // 没有它那档会找不到当前画质）；没有就按缓存地址补一条。
            if let current = snapshotCurrent,
               !options.contains(where: { $0.id == current }),
               let cached = snapshotCached
            {
                options.append(DirectQualityOption(
                    id: current,
                    routeName: QualityLadder.routeName(for: current, sourceCN: cached.sourceCN),
                    label: cached.qualityLabel, url: cached.url,
                    isCam: cached.sourceCN == "枪版", headers: cached.headers))
            }
            var camFound: DirectQualityOption?
            let hasNonCam = options.contains { !$0.isCam }
                || snapshotOptions.contains { !$0.isCam }
            if !hasNonCam, snapshotContext == nil {
                if let cam = await QualityLadder.camOnlyCandidate(
                    title: snapshotTitle, year: snapshotYear, partIndex: partIndex,
                    directEpisodes: snapshotEpisodes, currentSourceID: snapshotSourceID)
                {
                    camFound = DirectQualityOption(
                        id: cam.source,
                        routeName: QualityLadder.routeName(for: cam.source, sourceCN: cam.sourceCN),
                        label: "枪版", url: cam.url, isCam: true)
                }
                if Task.isCancelled {
                    await self.resetProbeLoadingIfCurrent(probeGeneration)
                    return
                }
            }
            await MainActor.run {
                // 切集/取消了：旧集的结果不盖新集，loading 由
                // cancelQualityProbe/新探查负责复位。
                guard self.currentPart == part,
                      self.sessionGeneration == generation,
                      self.qualityProbeGeneration == probeGeneration else { return }
                for option in options { self.mergeQualityOption(option) }
                self.flushPanelUpdates()
                // 枪版只合并、不覆盖：探查期间迟到 4K 已进面板时，
                // 旧版直接把面板换成只有枪版，迟到 4K 被抹掉。
                let hasNonCamNow = self.directQualityOptions.contains { !$0.isCam }
                if let camFound, !hasNonCamNow {
                    self.mergeQualityOption(camFound)
                    self.onlyCamAvailable = true
                    if self.errorMessage != nil {
                        self.errorMessage = "该集暂无非枪版线路"
                    }
                } else {
                    self.onlyCamAvailable = false
                }
                let has4K = self.directQualityOptions.contains { $0.label == "4K" }
                if has4K {
                    self.qualityOptionsLoadedForPart = key
                }
                ladderLog("[perf] quality probe took \(String(format: "%.1f", Date().timeIntervalSince(probeStarted)))s")
                ladderLog("quality probe done key=\(key) options=\(self.directQualityOptions.map(\.id).joined(separator: ",")) has4K=\(has4K) loaded=\(has4K)")
                self.directQualityLoading = false
                self.qualityProbeDone = true
                self.qualityOptionsTask = nil
            }
        }
        qualityOptionsTask = task
        await task.value
    }

    /// 竞速预算外迟到/探查找到的候选（慢线 4K 常见）：进画质面板；
    /// 当前播的档比它低、用户没手动切过画质时自动升档（保进度）。
    /// 旧版竞速到期直接取消慢 rung，4K 解析出来也被丢掉，面板里没有、
    /// 也不会自动切，用户看到的就是“4K 路线都没了”。
    /// 守卫拒绝都记原因，日志能直接看出卡在哪一步。
    @MainActor
    func handleLateCandidate(_ candidate: JuziResolved, part: String) async {
        guard isQualityLadderMode else {
            ladderLog("late reject not-ladder source=\(candidate.source)")
            return
        }
        guard !isStopped else {
            ladderLog("late reject stopped source=\(candidate.source)")
            return
        }
        guard currentPart == part else {
            ladderLog("late reject part-mismatch source=\(candidate.source) part=\(part) current=\(currentPart)")
            return
        }
        ladderLog("late candidate source=\(candidate.source) label=\(candidate.qualityLabel) host=\(ladderHost(candidate.url))")
        mergeQualityOption(DirectQualityOption(
            id: candidate.source,
            routeName: QualityLadder.routeName(for: candidate.source, sourceCN: candidate.sourceCN),
            label: candidate.qualityLabel,
            url: candidate.url, isCam: false, headers: candidate.headers))
        // v1.0.43 手动选线（用户定）：探查/迟到候选只进选线面板，
        // 不自动升档、不自动切换；用户点哪条播哪条。
        ladderLog("late menu-only manual-mode source=\(candidate.source) label=\(candidate.qualityLabel)")
    }

    /// 面板选项合并：逐条路线都留（同档多线可选，v1.0.39），
    /// 同 rung 更新地址，按 rank 排。非枪版进来时把枪版档撤掉；
    /// 失败过的档标记 isFailed 不移除。合并后异步算资源大小。
    @MainActor
    func mergeQualityOption(_ option: DirectQualityOption) {
        var option = option
        if option.routeName.isEmpty {
            option.routeName = QualityLadder.routeName(for: option.id)
        }
        option.isFailed = juziFailedSources.contains(option.id)
        if option.isCam, directQualityOptions.contains(where: { !$0.isCam })
            || pendingMergeOptions.values.contains(where: { !$0.option.isCam }) {
            ladderLog("merge skip cam (non-cam exists) id=\(option.id)")
            return
        }
        // v1.0.40：攒队列节流发布，不逐条写 @Published 重绘整页。
        pendingMergeOptions[option.id] = PendingMerge(
            option: option, generation: sessionGeneration, part: currentPart)
        ladderLog("merge option id=\(option.id) label=\(option.label) failed=\(option.isFailed) queued")
        schedulePanelFlush()
    }

    /// 手动切画质（画质面板点按）：换 VLC 地址，尽量保持当前播放位置；
    /// 播不了时走原有换线（失败 rung 记进失败集合，自动试下一 rung）。
    /// 手点失败过的档 = 明确重试，清掉它的失败标记。
    @MainActor
    func switchDirectQuality(_ option: DirectQualityOption, manual: Bool = true) async {
        guard isQualityLadderMode else { return }
        // M3 同线失败可重试：当前线已失败/报错时手点同一条重新
        // load（旧版 juziCurrentSource 相同直接 return，死线点
        // 不动只能切集）。正常播放中点当前线仍是 no-op。
        let sameLineRetry = juziCurrentSource == option.id
            && (option.isFailed || juziFailedSources.contains(option.id)
                || errorMessage != nil || player.errorMessage != nil)
        guard juziCurrentSource != option.id || sameLineRetry else { return }
        if manual {
            manualQualitySwitchPart = currentPart
            juziFailedSources.remove(option.id)
            // 记住原线：手动选的线播失败时自动回落它保进度（M3 保证）。
            // 原线不在面板选项里时（CMS 直链未探到等）用缓存解析
            // 结果构造，不让 previousManualOption 落空。
            if !sameLineRetry, let current = juziCurrentSource, current != option.id {
                if let prev = directQualityOptions.first(where: { $0.id == current }) {
                    previousManualOption = prev
                } else if let cached = juziResolvedByPart[currentPart],
                          cached.source == current {
                    previousManualOption = DirectQualityOption(
                        id: current,
                        routeName: QualityLadder.routeName(
                            for: current, sourceCN: cached.sourceCN),
                        label: cached.qualityLabel, url: cached.url,
                        isCam: cached.sourceCN == "枪版", headers: cached.headers)
                } else if let selected = selectedQuality {
                    previousManualOption = DirectQualityOption(
                        id: current,
                        routeName: QualityLadder.routeName(for: current),
                        label: selected.name, url: selected.url,
                        isCam: false, headers: selected.headers)
                }
            }
            ladderLog("manual select route=\(option.id) name=\(option.routeName) label=\(option.label) sameRetry=\(sameLineRetry) prev=\(previousManualOption?.id ?? "-")")
        }
        if !directQualityOptions.contains(where: { $0.id == option.id }) {
            mergeQualityOption(option)
        }
        let position = player.effectivePosition
        let wasPaused = player.isPaused
        juziCurrentSource = option.id
        errorMessage = nil
        stallMessage = nil
        let item = ResolvedURL(
            url: option.url, name: option.label, type: "hls",
            bitrate: nil, width: option.label == "4K" ? 3840 : nil,
            height: nil, headers: option.headers)
        resolved = [item]
        selectedQuality = item
        directURLsByPart[currentPart] = option.url
        let line = JuziResolved(
            url: option.url, source: option.id, sourceCN: option.label,
            is4K: option.label == "4K", headers: option.headers)
        juziResolvedByPart[currentPart] = line
        onDirectLineChanged?(line)
        // 面板里这一档的失败标记清掉（正在重试它）。
        directQualityOptions = directQualityOptions.map { existing in
            var copy = existing
            if copy.id == option.id { copy.isFailed = false }
            return copy
        }
        loadGeneration += 1
        ladderLog("switch quality to \(option.id) label=\(option.label) manual=\(manual) pos=\(String(format: "%.1f", position)) paused=\(wasPaused)")
        player.load(urlString: option.url, startTime: position, headers: option.headers,
                    timeout: option.label == "4K" ? 30 : 15,
                    part: currentPart, source: option.id, startPaused: wasPaused)
        refreshCurrentResourceSize()
        isResolving = false
        startStallMonitor(
            generation: loadGeneration, part: currentPart,
            is4K: option.label == "4K", startPosition: position)
    }

    /// 只剩枪版时用户自己点“播放枪版”：和手动切画质同一路，
    /// 只是这一档是枪版（用户明确点的，不算自动播枪版）。
    @MainActor
    func playCamOption(_ option: DirectQualityOption) async {
        await switchDirectQuality(option)
    }

    /// 默认路点播（橘子）：episodes 是全部集名，part 是当前集。
    /// v1.0.38 起进梯子模式：和 CMS 路同一套画质面板/迟到升档/
    /// 看门狗换线——旧版不进梯子，迟到 4K 没面板可进、切集 resolver
    /// 也不再试梯子，橘子路 4K 显示全靠起播那一次竞速。
    /// resolver：选线“自动”时先竞速梯子 4K（10 秒，迟到走 onLate
    /// 进面板自动升），没有再走橘子自家线路（含 4K-3，4K 线优先
    /// 不被探活吞）；手动选线尊重用户选择。切集/换线都走同一
    /// resolver，每集都重新试梯子。
    @MainActor
    func playJuzi(
        episodes: [String], part: String,
        title: String, year: String?, isMovie: Bool,
        detail: JuziDetail, choice: JuziLineChoice
    ) async {
        guard !episodes.isEmpty else { return }
        juziFailedSources = []
        juziCurrentSource = nil
        juziResolvedByPart = [:]
        juziDetailContext = (detail, choice, isMovie)
        isQualityLadderMode = true
        ladderEpisodes = []
        ladderTitle = title
        ladderYear = year
        ladderSourceID = nil
        cancelQualityProbe()
        anime4KTask?.cancel()
        anime4KTask = nil
        qualityOptionsLoadedForPart = nil
        qualityProbeLastAt = [:]
        manualQualitySwitchPart = nil
        failedResetDoneForPart = nil
        onlyCamAvailable = false
        directQualityOptions = []
        group = PlayGroup(
            play: "juzi-4k", play_zh: "影视",
            single_clarity_display: nil, oid: nil, part: episodes)
        directURLsByPart = [:]
        isDirectMode = true
        juziEpisodeResolver = { [weak self] partName, excluding in
            guard let episode = JuziSource.episodeNumber(fromName: partName)
            else { return nil }
            // v1.0.43 手动选线：默认走橘子自家能播线起播，
            // 梯子 4K 只后台探查进面板，不竞速抢起播、不自动升档。
            // 电影可能被拆成第 1/2/3 集：首播时逐集试，第一个能
            // 解析出线路的就播（换线重试时只试当前集）。
            let candidates = (isMovie && excluding.isEmpty)
                ? detail.episodes : [episode]
            for candidate in candidates {
                if let hit = await JuziSource.resolveEpisode(
                    detail: detail, episode: candidate,
                    preferredLine: choice, excluding: excluding)
                {
                    ladderLog("juzi resolver line \(hit.source) label=\(hit.qualityLabel) part=\(partName)")
                    return hit
                }
            }
            ladderLog("juzi resolver none part=\(partName) excluding=\(excluding.sorted().joined(separator: ","))")
            return nil
        }
        await loadPart(part)
    }

    @MainActor
    func loadPart(_ part: String) async {
        guard let group else { return }
        isStopped = false
        sessionGeneration += 1
        let generation = sessionGeneration
        // 切集前把旧集进度上报一次（30 秒定时 + 退出上报之外，切集也落一条）。
        // 直连模式不上报服务端历史（见 reportProgress）。
        if !isDirectMode, !resolved.isEmpty {
            await reportProgress(final: false)
            guard generation == sessionGeneration, !isStopped else { return }
        }
        // 起播位置只消费一次：历史续播的第一集从该时间点起播，
        // 之后切集 / 重试 / 换画质都从头或从当前进度走。
        let resumeFrom = pendingStartTime
        pendingStartTime = 0
        hasStarted = true
        player.pause()
        resolved = []
        selectedQuality = nil
        currentResourceSizeText = nil
        failedQualityIds = []
        juziFailedSources = []
        juziCurrentSource = nil
        manualQualitySwitchPart = nil
        // 切集清旧集画质面板/标记：旧版不清，上一集的 4K 档留到
        // 新集面板里、loaded 标记还挡着新集探查（v1.0.38）。
        directQualityOptions = []
        routeSizeText = [:]
        qualityProbeDone = false
        animeRouteStates = [:]
        previousManualOption = nil
        previousManualAnime = nil
        stallMessage = nil
        // H1/H2 切集清 pendingMerge/pendingRouteSizes/routeSizeRequested。
        clearPanelQueues()
        onlyCamAvailable = false
        qualityOptionsLoadedForPart = nil
        cancelQualityProbe()
        anime4KTask?.cancel()
        anime4KTask = nil
        errorMessage = nil
        isResolving = true
        currentPart = part
        danmuPool = []
        danmuFetchedWindows = []
        danmuFetchedUntil = 0
        danmuEngine.reset()
        do {
            // 直连模式：分集地址就是现成的直链，直接播，不解析、不拉弹幕。
            // 默认路模式：map 里没有时走 juziEpisodeResolver 实时解析
            //（token 有时效，每集现解析）；解析失败留报错，不回落动漫接口。
            if isDirectMode {
                // 梯子模式每次 loadPart 都重新走 resolver 试梯子：
                // 旧版切集回来命中缓存直链，resolver 不再试梯子，
                // 上次的 1080 就一直播下去、4K 永不重试。
                if isQualityLadderMode {
                    directURLsByPart.removeValue(forKey: part)
                    juziResolvedByPart.removeValue(forKey: part)
                }
                var directURL = directURLsByPart[part]
                var directSource: String?
                // 清晰度按钮显示真实档位（4K / 1080P），不再是“默认”。
                var directLabel: String?
                if let cached = juziResolvedByPart[part] {
                    directURL = cached.url
                    directSource = cached.source
                    directLabel = cached.sourceCN
                }
                if directURL == nil, let resolver = juziEpisodeResolver {
                    let resolvedLine = await resolver(part, juziFailedSources)
                    // 解析期间用户已离开详情页：丢弃结果，不起播。
                    guard generation == sessionGeneration, !isStopped else { return }
                    if let resolved = resolvedLine {
                        directURL = resolved.url
                        directSource = resolved.source
                        directLabel = resolved.sourceCN
                        directURLsByPart[part] = resolved.url
                        juziResolvedByPart[part] = resolved
                    }
                }
                if let directURL {
                    let cachedLine = juziResolvedByPart[part]
                    let label = cachedLine?.qualityLabel ?? directLabel ?? "默认"
                    let item = ResolvedURL(
                        url: directURL, name: label, type: "hls",
                        bitrate: nil, width: label == "4K" ? 3840 : nil,
                        height: nil, headers: cachedLine?.headers ?? [:])
                    resolved = [item]
                    selectedQuality = item
                    juziCurrentSource = directSource
                    if let cachedLine { onDirectLineChanged?(cachedLine) }
                    loadGeneration += 1
                    AppLog.log("[player] load part=\(part) source=\(directSource ?? "-") label=\(label) pos=\(String(format: "%.1f", resumeFrom)) host=\(ladderHost(directURL))")
                    player.load(urlString: directURL, startTime: resumeFrom,
                                headers: cachedLine?.headers ?? [:],
                                timeout: label == "4K" ? 30 : 15,
                                part: part, source: directSource ?? "-")
                    refreshCurrentResourceSize()
                    isResolving = false
                    // 直连都启动全程停滞监控：CMS 路 directSource 是 nil，
                    // 但拉不到流时一样会卡黑屏，一样要换线/报错。
                    startStallMonitor(
                        generation: loadGeneration, part: part,
                        is4K: label == "4K", startPosition: resumeFrom)
                    // 直连也写本机历史：播过的电影/电视剧要在历史页里出现，
                    // 点历史能回影视详情续播；只写本机，不上报服务端。
                    saveLocalHistory()
                    startLocalHistoryReporting()
                    triggerQualityRefresh()
                    return
                }
                if juziEpisodeResolver != nil {
                    throw JuziError.noPlayableLine
                }
            }
            // 离线优先：已下载的本集直接播本地文件。
            if let local = downloads.localFile(vid: video.id, part: part) {
                let item = ResolvedURL(
                    url: local.absoluteString, name: "本地下载", type: "mp4",
                    bitrate: nil, width: nil, height: nil)
                resolved = [item]
                selectedQuality = item
                loadGeneration += 1
                player.load(url: local, startTime: resumeFrom,
                            part: part, source: "local")
                startStallMonitor(
                    generation: loadGeneration, part: part,
                    is4K: false, startPosition: resumeFrom)
                refreshCurrentResourceSize()
                startProgressReporting()
                saveLocalHistory()
                isResolving = false
                return
            }
            let sources = try await api.playSource(vid: video.id, play: group.play, part: part)
            guard generation == sessionGeneration, !isStopped else { return }
            guard let source = sources.first else {
                throw APIError.server(code: 400404, message: "查询无果")
            }
            let urls = try await PlayResolver.resolve(source: source)
            guard generation == sessionGeneration, !isStopped else { return }
            guard let first = urls.first else {
                throw APIError.server(code: 400404, message: "未找到播放地址")
            }
            resolved = urls.map { item in
                item.routeName.isEmpty
                    ? ResolvedURL(url: item.url, name: item.name, type: item.type,
                                  bitrate: item.bitrate, width: item.width,
                                  height: item.height, vcodec: item.vcodec,
                                  headers: item.headers, routeName: "动漫共和国")
                    : item
            }
            // M9：各档大小只在打开选线面板时算（fetchAllRouteSizes），
            // 起播不算抢带宽。
            // 默认清晰度：上次手动选的同名优先（没失败过才用）；否则优先 H.264，
            // 再否则优先非 4K（VLC 能软解 hev1 的 4K，但更耗电，默认先给 1080P，
            // 4K 在画质菜单里可选、能播）；最后才用解析顺序第一条。
            let chosen: ResolvedURL
            // M1 动漫默认不自动选 4K：preferred 命中真/疑似 4K
            // 也不用（旧版手动选过 4K 后每集默认 4K）。
            if let name = preferredQualityName,
               let match = urls.first(where: { $0.name == name }),
               !isLikely4K(match),
               !failedQualityIds.contains(match.id) {
                chosen = match
            } else {
                chosen = bestQuality(from: urls) ?? first
            }
            selectedQuality = resolved.first(where: { $0.url == chosen.url }) ?? chosen
            loadGeneration += 1
            AppLog.log("[player] load part=\(part) source=anime name=\(chosen.name) width=\(chosen.width ?? -1) pos=\(String(format: "%.1f", resumeFrom)) host=\(ladderHost(chosen.url))")
            player.load(urlString: chosen.url, startTime: resumeFrom,
                        headers: chosen.headers,
                        timeout: isLikely4K(chosen) ? 30 : 15,
                        part: part, source: "anime")
            startStallMonitor(
                generation: loadGeneration, part: part,
                is4K: isLikely4K(chosen), startPosition: resumeFrom)
            refreshCurrentResourceSize()
            // 动漫共和国官方档名带“4K”但实测流只有 1920 宽（假 4K
            // 标签，2026-12-18 实测）：旧版看档名含 4K 就不试升档，
            // 升档被假标签抑制。改看真实宽度：<3840（或宽度未知）
            // 就后台试 4K 线，拿到自动升档（保进度），拿不到继续播。
            if (chosen.width ?? 0) < 3840 {
                ladderLog("anime4k trigger part=\(part) chosen=\(chosen.name) width=\(chosen.width ?? -1)")
                startAnime4KUpgrade(part: part, generation: generation)
            } else {
                ladderLog("anime4k skip already-true-4k part=\(part) width=\(chosen.width ?? -1)")
            }
            startProgressReporting()
            saveLocalHistory()
            // 弹幕：先拉 0–600 秒窗口，播到接近末尾时再拉下一段（tick 里判断）。
            danmuFetchedUntil = 600
            await fetchDanmuWindow(start: 0, end: 600)
        } catch {
            // 切集/离开后的旧解析错误不盖新集；取消不报错。
            if generation == sessionGeneration, !isStopped,
               !(error is CancellationError) {
                errorMessage = error.localizedDescription
                AppLog.log("[player] loadPart error part=\(part) err=\(error.localizedDescription)")
            } else {
                ladderLog("loadPart error dropped stale/cancelled part=\(part)")
            }
        }
        // 梯子模式：起播/切集/换线后，后台刷新画质选项（同一集只取一次）。
        triggerQualityRefresh()
        isResolving = false
    }

    /// 梯子模式才刷新画质选项（其他模式不用，后台跑、不挡播放）。
    /// 起播后稍等就探：进度 >3 秒立刻探；一直播不起来（进度不动/
    /// 报错）最多等约 6 秒也探——旧版等 currentTime>3、40 秒超时
    /// 直接放弃，播不顺时画质面板永远是空的、4K 永不探。
    private var qualityTriggerInFlight: Set<String> = []
    @MainActor
    private func triggerQualityRefresh(force: Bool = false) {
        guard isQualityLadderMode else {
            ladderLog("quality trigger skip not-ladder")
            return
        }
        let part = currentPart
        // v1.0.40：同集触发去重，起播/切集/换线连调不重复探查。
        let triggerKey = ladderTitle + "|" + part
        if !force, qualityTriggerInFlight.contains(triggerKey) {
            ladderLog("quality trigger skip duplicate key=\(triggerKey)")
            return
        }
        qualityTriggerInFlight.insert(triggerKey)
        ladderLog("quality trigger part=\(part) force=\(force)")
        Task { @MainActor [weak self] in
            defer { self?.qualityTriggerInFlight.remove(triggerKey) }
            for tick in 0..<12 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !self.isStopped, self.currentPart == part else {
                    ladderLog("quality trigger abort part changed/stopped")
                    return
                }
                if self.player.currentTime > 8 || self.errorMessage != nil
                    || tick == 11 {
                    ladderLog("quality trigger fire part=\(part) t=\(String(format: "%.1f", self.player.currentTime)) tick=\(tick)")
                    await self.refreshDirectQualityOptions(force: force)
                    return
                }
            }
        }
    }

    /// 切换画质：先取当前进度，再换源，进度保留。
    /// manual=false 是自动回落（播失败降档）：不写手动偏好、
    /// 不置手动标记——旧版回落也写，之后迟到/重探的 4K 被
    /// “用户手动切过”挡住永不自动升（v1.0.38）。
    /// 是否真/疑似 4K：宽度 >=3840，或宽度未知且档名含 4K
    /// （M2：width nil + 名字含 4K 的档回落时排除，不能当 1080
    /// 兜底；官方假 4K 宽度 1920 不在此列，照常可播）。
    private func isLikely4K(_ item: ResolvedURL) -> Bool {
        if (item.width ?? 0) >= 3840 { return true }
        return item.width == nil
            && item.name.localizedCaseInsensitiveContains("4K")
    }

    @MainActor
    func switchQuality(_ item: ResolvedURL, manual: Bool = true) async {
        // M3 同档失败可重试（同 switchDirectQuality）。
        let sameRetry = selectedQuality?.id == item.id
            && (failedQualityIds.contains(item.id)
                || errorMessage != nil || player.errorMessage != nil)
        guard selectedQuality?.id != item.id || sameRetry else { return }
        let position = player.effectivePosition
        let wasPaused = player.isPaused
        if manual {
            manualQualitySwitchPart = currentPart
            // M1：preferred 只记非 4K，手动选过 4K 不让下一集
            // 默认自动选 4K（动漫默认不自动选 4K）。
            if !isLikely4K(item) {
                preferredQualityName = item.name
            }
            failedQualityIds.remove(item.id)
            if !sameRetry, let current = selectedQuality, current.id != item.id {
                previousManualAnime = current
            }
        }
        selectedQuality = item
        errorMessage = nil
        stallMessage = nil
        loadGeneration += 1
        ladderLog("switchQuality name=\(item.name) width=\(item.width ?? -1) manual=\(manual) pos=\(String(format: "%.1f", position)) paused=\(wasPaused) sameRetry=\(sameRetry)")
        player.load(urlString: item.url, startTime: position, headers: item.headers,
                    timeout: isLikely4K(item) ? 30 : 15,
                    part: currentPart, source: item.routeName, startPaused: wasPaused)
        refreshCurrentResourceSize()
        // H4 动漫路接入全程停滞检测（旧版只有直连看门狗）。
        startStallMonitor(
            generation: loadGeneration, part: currentPart,
            is4K: isLikely4K(item), startPosition: position)
    }

    // MARK: - 动漫 4K 升档（v1.0.34）

    private var anime4KTask: Task<Void, Never>?

    /// 动漫 4K 候选：exactMatch = 橘子标题归一化精确命中清单
    /// （集号/标题双对齐），时长拿不到时可放行；洛雪可能前缀
    /// 命中异片，必须时长可比对才升。
    private struct Anime4KCandidate {
        let url: String
        let source: String
        let headers: [String: String]
        let exactMatch: Bool
    }

    /// 动漫点播后后台探洛雪 QQ 真 4K（2026-12-25 实测通）：
    /// 橘子 4K-3 只回 token 已停用，不再探。探到只进选线面板，
    /// 不自动升档（手动选线口径）；时长明确不符进面板标明可手选，
    /// 时长拿不到不进（洛雪可能前缀命中异片）。
    private var anime4KInFlightKey: String?
    @MainActor
    private func startAnime4KUpgrade(part: String, generation: Int) {
        // 同集同世代去重（日志里 ep171 曾连触发三遍并发挤网络）。
        let key = "\(video.id)|\(part)|\(generation)"
        if anime4KInFlightKey == key {
            ladderLog("anime4k skip duplicate part=\(part)")
            return
        }
        anime4KInFlightKey = key
        anime4KTask?.cancel()
        // M8 快照：detached 只读 title/year/part/generation。
        let title = video.name
        let year = video.year
        animeRouteStates = ["lxyy-4k": "loading"]
        anime4KTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            guard let episode = Self.animeEpisodeNumber(part) else {
                ladderLog("anime4k skip no-episode-number part=\(part)")
                await MainActor.run {
                    if self.sessionGeneration == generation, self.currentPart == part {
                        self.animeRouteStates["lxyy-4k"] = "unavailable"
                    }
                }
                return
            }
            ladderLog("anime4k start title=\(title) ep=\(episode) part=\(part)")
            let attempt = await withTimeout(25) {
                await LxyySource.resolve4K(
                    title: title, year: year, partIndex: episode - 1,
                    allowCam: false, allowSliderPrompt: false)
            } ?? nil
            if Task.isCancelled {
                ladderLog("anime4k cancelled part=\(part)")
                return
            }
            ladderLog("anime4k lxyy stage result=\(attempt?.playbackURL != nil)")
            guard let url = attempt?.playbackURL else {
                await MainActor.run {
                    if self.sessionGeneration == generation, self.currentPart == part {
                        self.animeRouteStates["lxyy-4k"] = "unavailable"
                    }
                }
                return
            }
            let candidate = Anime4KCandidate(
                url: url, source: "lxyy-4k", headers: [:], exactMatch: false)
            let adopted = await self.tryAnime4KCandidate(
                candidate, title: title, episode: episode,
                part: part, generation: generation)
            await MainActor.run {
                if self.sessionGeneration == generation, self.currentPart == part {
                    self.animeRouteStates["lxyy-4k"] = adopted ? "available" : "unavailable"
                }
            }
            ladderLog("anime4k done adopted=\(adopted) title=\(title) ep=\(episode)")
        }
    }

    /// 验一个动漫 4K 候选：时长明确不符才拒；验过进菜单 +
    /// （没手动切过时）自动升档保进度。返回是否已采用。
    private func tryAnime4KCandidate(
        _ candidate: Anime4KCandidate, title: String, episode: Int,
        part: String, generation: Int
    ) async -> Bool {
        var currentDuration = 0.0
        for _ in 0..<6 {
            currentDuration = await MainActor.run { self.player.duration }
            if currentDuration > 60 { break }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        let candidateDuration = await Self.playlistDuration(
            candidate.url, headers: candidate.headers)
        let ratio: Double? = {
            guard let candidateDuration, currentDuration > 60 else { return nil }
            return abs(candidateDuration - currentDuration) / currentDuration
        }()
        ladderLog("anime4k duration source=\(candidate.source) cur=\(Int(currentDuration)) cand=\(candidateDuration.map { String(Int($0)) } ?? "nil") ratio=\(ratio.map { String(format: "%.3f", $0) } ?? "nil") exact=\(candidate.exactMatch)")
        // 精确命中（标题+集号双对齐）的候选时长差放宽到 25%：
        // 《仙逆》第1集橘子 1301s vs 洛雪/官方 1546s 差 18.8%
        // （剪辑版不同），12% 一刀切把真 4K 全拒了。非精确命中
        // 仍 12% 防异片。被拒的候选也进菜单可手动选，不消失。
        let ratioLimit = candidate.exactMatch ? 0.25 : 0.12
        if let ratio, ratio > ratioLimit {
            ladderLog("anime4k reject duration-mismatch source=\(candidate.source) ep=\(episode) ratio=\(String(format: "%.3f", ratio)) limit=\(ratioLimit) menu-only")
            // H3：时长不符分支同样加守卫（旧版无守卫直接 insert，
            // 切集后旧集 4K 候选进新集 resolved 面板）。
            if Task.isCancelled { return false }
            await MainActor.run {
                guard !self.isStopped, !self.isDirectMode,
                      self.currentPart == part,
                      generation == self.sessionGeneration else {
                    ladderLog("anime4k reject guard duration-mismatch-stale part=\(part) current=\(self.currentPart)")
                    return
                }
                let item = ResolvedURL(
                    url: candidate.url, name: "4K", type: "hls",
                    bitrate: nil, width: 3840, height: nil,
                    headers: candidate.headers,
                    routeName: QualityLadder.routeName(for: candidate.source))
                if !self.resolved.contains(where: { $0.url == candidate.url }) {
                    self.resolved.insert(item, at: 0)
                }
            }
            return false
        }
        if ratio == nil, !candidate.exactMatch {
            // 洛雪拿不到可比对时长：可能前缀命中异片，宁可不升，
            // 落另一路（橘子精确命中不受此限）。
            ladderLog("anime4k reject duration-unknown source=\(candidate.source) ep=\(episode)")
            return false
        }
        return await MainActor.run {
            guard !self.isStopped else {
                ladderLog("anime4k reject guard stopped")
                return false
            }
            guard self.currentPart == part, generation == self.sessionGeneration else {
                ladderLog("anime4k reject guard part/generation part=\(part) current=\(self.currentPart)")
                return false
            }
            guard !self.isDirectMode else {
                ladderLog("anime4k reject guard direct-mode")
                return false
            }
            let already4K = (self.selectedQuality?.width ?? 0) >= 3840
            let item = ResolvedURL(
                url: candidate.url, name: "4K", type: "hls",
                bitrate: nil, width: 3840, height: nil,
                headers: candidate.headers,
                routeName: QualityLadder.routeName(for: candidate.source))
            if !self.resolved.contains(where: { $0.url == candidate.url }) {
                self.resolved.insert(item, at: 0)
            }
            // M9：大小只在打开选线面板时算，这里不算。
            if already4K {
                ladderLog("anime4k menu-only already-4k source=\(candidate.source)")
                return true
            }
            // v1.0.43 手动选线：动漫 4K 只进选线面板，不自动升档。
            ladderLog("anime4k menu-only manual-mode source=\(candidate.source) title=\(title) ep=\(episode) host=\(ladderHost(candidate.url))")
            return true
        }
    }

    /// 集名解析（放宽形态）：第N集/第N话/第N回/第N期、EP12、E12、
    /// 12集、纯数字都认；PV/预告/特别篇不试 4K。
    private static func animeEpisodeNumber(_ part: String) -> Int? {
        let text = part.trimmingCharacters(in: .whitespaces)
        if text.contains("PV") || text.contains("预告") || text.contains("特别") {
            return nil
        }
        let patterns = [
            #"第\s*(\d+)\s*[集话回期]"#,
            #"(?i)EP\s*(\d+)"#,
            #"(?i)^E\s*(\d+)$"#,
            #"^(\d+)\s*[集话回期]$"#,
            #"^(\d+)$"#,
        ]
        for pattern in patterns {
            if let value = firstMatch(pattern: pattern, in: text),
               let number = Int(value) {
                return number
            }
        }
        return nil
    }

    /// 清单总时长：HLS EXTINF 求和（master 取第一个子清单）；
    /// DASH mpd 解析 mediaPresentationDuration（洛雪 QQ/B站是 mpd，
    /// 没有 EXTINF，旧版一律拿不到时长把候选拒了）。
    /// 带解析返回的 headers；mpd 只拉前 1MB（时长属性在头部）。
    private static func playlistDuration(
        _ urlString: String, headers: [String: String] = [:]
    ) async -> Double? {
        var current = urlString
        for _ in 0..<3 {
            guard let url = URL(string: current) else { return nil }
            var request = URLRequest(url: url)
            request.timeoutInterval = 10
            for (key, value) in headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
            let isMPD = current.lowercased().contains(".mpd")
            if isMPD {
                request.setValue("bytes=0-1048575", forHTTPHeaderField: "Range")
            }
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  data.count <= 2_097_152,
                  let text = String(data: data, encoding: .utf8)
            else { return nil }
            if isMPD || text.contains("<MPD") {
                if let raw = firstMatch(
                    pattern: #"mediaPresentationDuration="([^"]+)""#, in: text),
                   let seconds = iso8601Duration(raw)
                {
                    return seconds
                }
                return nil
            }
            if text.contains("#EXT-X-STREAM-INF") {
                guard let line = text.split(separator: "\n").first(where: {
                    !$0.hasPrefix("#") && !$0.trimmingCharacters(in: .whitespaces).isEmpty
                }) else { return nil }
                let child = line.trimmingCharacters(in: .whitespaces)
                current = URL(string: child, relativeTo: url)?.absoluteString ?? child
                continue
            }
            var total = 0.0
            for line in text.split(separator: "\n") where line.hasPrefix("#EXTINF:") {
                let value = line.dropFirst("#EXTINF:".count).split(separator: ",").first
                total += Double(value ?? "") ?? 0
            }
            return total > 0 ? total : nil
        }
        return nil
    }

    /// ISO8601 时长（PT1H2M3.5S / P1DT2H）→ 秒。
    private static func iso8601Duration(_ raw: String) -> Double? {
        var total = 0.0
        var matched = false
        for (pattern, factor) in [
            (#"(\d+(?:\.\d+)?)D"#, 86400.0),
            (#"(\d+(?:\.\d+)?)H"#, 3600.0),
            (#"(\d+(?:\.\d+)?)M"#, 60.0),
            (#"(\d+(?:\.\d+)?)S"#, 1.0),
        ] {
            if let value = firstMatch(pattern: pattern, in: raw),
               let number = Double(value) {
                total += number * factor
                matched = true
            }
        }
        return matched && total > 0 ? total : nil
    }

    /// 异步算当前在播资源的大小（详情页元信息区显示用），不阻塞起播；
    /// 结果按 URL 缓存在 ResourceSize 里，同一集切画质回来不重复请求。
    /// 算的时候已经切集/换线了就丢弃，不把旧集大小盖到新集上。
    @MainActor
    func refreshCurrentResourceSize() {
        guard let item = selectedQuality else { return }
        let url = item.url
        let bitrate = item.bitrate
        let headers = item.headers
        let duration = player.duration
        let generation = sessionGeneration
        let part = currentPart
        Task { [weak self] in
            let info = await ResourceSize.size(
                for: url, bitrateKbps: bitrate, durationHint: duration,
                headers: headers)
            await MainActor.run {
                guard let self, self.selectedQuality?.url == url,
                      self.sessionGeneration == generation,
                      self.currentPart == part else { return }
                self.currentResourceSizeText = info?.displayText
            }
        }
    }

    /// 下一集：分集列表里当前集的后一个；没有时不切（横屏下一集按钮置灰）。
    var nextPart: String? {
        guard let group, let index = group.part.firstIndex(of: currentPart),
              index + 1 < group.part.count
        else { return nil }
        return group.part[index + 1]
    }

    @MainActor
    func playNextPart() async {
        guard let next = nextPart else { return }
        await loadPart(next)
    }

    /// 当前清晰度之外的另一条真实清晰度（未失败过的才提供，没有不显示、不编）。
    var alternateQuality: ResolvedURL? {
        resolved.first { $0.id != selectedQuality?.id && !failedQualityIds.contains($0.id) }
    }

    /// 默认/降级选清晰度：H.264 优先；vcodec 为空时按名字判断，
    /// 4K 靠后（VLC 虽能软解 hev1 的 4K，但更耗电，默认先给 1080P；
    /// 4K 在画质菜单里可选、能播——v1.0.4 前 AVFoundation 拒收 hev1，162 集教训）；
    /// 再否则用解析顺序第一条。
    private func bestQuality(from urls: [ResolvedURL]) -> ResolvedURL? {
        // M1/M2：先排除真/疑似 4K（width>=3840 或 width nil 且
        // 档名含 4K），非 4K 里再 AVC 优先；只剩 4K 才用 4K
        // （动漫官方只有 4K 档时不报错、照播，用户可在面板看）。
        let non4K = urls.filter { !isLikely4K($0) }
        if let avc = non4K.first(where: { $0.isAVC }) { return avc }
        if let pick = non4K.first(where: { !$0.isHEVC }) { return pick }
        if let pick = non4K.first { return pick }
        if let avc = urls.first(where: { $0.isAVC }) { return avc }
        return urls.first
    }

    /// 播放失败自动降清晰度：当前清晰度记失败，自动试下一条未失败的；
    /// 都失败才留报错页（不再只显示一个“重试”）。
    /// 直连模式没有多清晰度：当前线路记失败，带着已试线路集合重新解析
    /// 下一条换线；全部线路试完才留“没有可播的线路”报错。
    @MainActor
    private func handlePlaybackError() {
        // 已离开详情页：不再自动换线/降清晰度把播放拉起来。
        guard !isStopped else { return }
        AppLog.log("[player] playback error source=\(juziCurrentSource ?? selectedQuality?.routeName ?? "-") part=\(currentPart) t=\(String(format: "%.1f", player.currentTime)) vlcSource=\(player.lastErrorSource ?? "-")")
        // 直连模式：有解析器就换线，没解析器（CMS 路）也进
        // retryDirectLine，由它直接报“没有可播的线路”，不静默。
        if isDirectMode {
            Task { await retryDirectLine() }
            return
        }
        guard let current = selectedQuality, !resolved.isEmpty else { return }
        // 已记失败的当前档再报错（同档重试又死）：仍要回落，
        // 不能因 failed 集合含它就静默卡报错页。
        failedQualityIds.insert(current.id)
        if preferredQualityName == current.name { preferredQualityName = nil }
        // 自动回落不清手动标记的旧问题反过来：回落本身不写手动
        // 偏好（switchQuality manual=false），且清掉手动标记，
        // 之后重探/迟到的 4K 还能自动升回来。
        manualQualitySwitchPart = nil
        // M3 手动线死回原线保证（动漫）：原档优先回落，哪怕它
        // 曾被记失败也清掉重试一次（回落后 prev 清空防循环）。
        if let prev = previousManualAnime, prev.id != current.id {
            previousManualAnime = nil
            failedQualityIds.remove(prev.id)
            ladderLog("anime manual failed=\(current.name) fallback prev=\(prev.name) pos=\(String(format: "%.1f", player.effectivePosition))")
            Task { @MainActor in await switchQuality(prev, manual: false) }
            return
        }
        let remaining = resolved.filter { !failedQualityIds.contains($0.id) }
        // 手动选线：播失败只自动回落非 4K 能播线（M2 含 width
        // nil+档名 4K 排除），不自动切 4K；只剩 4K 时留报错，
        // 用户在选线面板自己选。
        let non4KRemaining = remaining.filter { !isLikely4K($0) }
        guard let next = bestQuality(from: non4KRemaining) else {
            ladderLog("anime fallback none non4k-remaining=0 current=\(current.name)")
            return
        }
        ladderLog("anime fallback from=\(current.name) to=\(next.name) pos=\(String(format: "%.1f", player.effectivePosition))")
        Task { @MainActor in await switchQuality(next, manual: false) }
    }

    /// 直连换线：当前线路记失败，删掉本集缓存的死地址，重新解析下一条。
    /// 解析出新线路就直接播并更新“正在播”；没有可播的线路才报错。
    /// 切集竞态：解析是异步的，回来时先复核集数和 loadGeneration，
    /// 切集了就丢弃旧集的结果，不盖掉新集、不报错到新集上。
    /// 没有可换的线路（CMS 路，或失败线路名未知）：直接报错，不静默 return。
    @MainActor
    private func retryDirectLine() async {
        guard isDirectMode, !isStopped else { return }
        if retryInProgress {
            retryQueued = true
            ladderLog("retry queued (in-progress) part=\(currentPart)")
            return
        }
        retryInProgress = true
        await retryDirectLineCore()
        retryInProgress = false
        if retryQueued, !isStopped {
            retryQueued = false
            ladderLog("retry queued run part=\(currentPart)")
            await retryDirectLine()
        }
    }

    @MainActor
    private func retryDirectLineCore() async {
        let part = currentPart
        let generation = loadGeneration
        // 回落保进度：旧版换线从 0 秒重播，看门狗判死 4K 后
        // 进度全丢。记下当前进度，新线从这里续。
        let position = player.effectivePosition
        let wasPaused = player.isPaused
        let failed = juziCurrentSource
        AppLog.log("[player] retry line failed=\(failed ?? "-") part=\(part) gen=\(generation) pos=\(String(format: "%.1f", position))")
        if let failed {
            juziFailedSources.insert(failed)
            // 失败档从面板移除（重探会带标记重新进面板，不永久排除）；
            // 手动切的档死了，清手动标记，自动升档重新放行——旧版
            // 标记残留，之后迟到 4K 全被挡（v1.0.38）。
            // 失败线留在面板标（失败），用户还能手点重试。
            directQualityOptions = directQualityOptions.map { existing in
                var copy = existing
                if copy.id == failed { copy.isFailed = true }
                return copy
            }
            // 手动选的线死了：先自动回落选线前的原线保进度，
            // 手动标记保留（自动升档不抢）；原线也死了才走换线。
            // M3 保证：原线哪怕曾记失败也清掉重试一次（prev 已
            // 清空，原线再死走正常换线不循环）。
            if let prev = previousManualOption, prev.id != failed {
                previousManualOption = nil
                juziFailedSources.remove(prev.id)
                ladderLog("manual route failed=\(failed) fallback prev=\(prev.id) pos=\(String(format: "%.1f", position)) paused=\(wasPaused)")
                isResolving = false
                await switchDirectQuality(prev, manual: false)
                return
            }
            manualQualitySwitchPart = nil
            directURLsByPart.removeValue(forKey: part)
            juziResolvedByPart.removeValue(forKey: part)
        }
        isResolving = true
        errorMessage = nil
        var next: JuziResolved?
        if let resolver = juziEpisodeResolver {
            next = await resolver(part, juziFailedSources)
            if next == nil, juziFailedSources.count > 1,
               failedResetDoneForPart != part {
                // 全部 rung 都被失败集合排除时重置一次（只排除刚死
                // 的那条，其余给新鲜解析机会），防 4K rung 被一次
                // 判死永久排除；每集只重置一次防换线死循环。
                failedResetDoneForPart = part
                let excluding: Set<String> = failed.map { [$0] } ?? []
                ladderLog("retry reset failed set part=\(part) excluding=\(excluding.sorted().joined(separator: ","))")
                juziFailedSources = excluding
                next = await resolver(part, excluding)
            }
        }
        if next == nil {
            // 解析器没给新线：用面板里已探到的非枪版档兜底，
            // 4K 档优先（按 rank），不降 1080 就放弃。
            if let option = directQualityOptions
                .filter({ !$0.isCam && $0.label != "4K" && !juziFailedSources.contains($0.id) })
                .sorted(by: { QualityLadder.rank(of: $0.id) < QualityLadder.rank(of: $1.id) }).first {
                ladderLog("retry fallback panel option \(option.id)")
                next = JuziResolved(
                    url: option.url, source: option.id,
                    sourceCN: option.label, is4K: option.label == "4K",
                    headers: option.headers)
            }
        }
        guard let next else {
            guard currentPart == part, loadGeneration == generation else { return }
            isResolving = false
            stallMessage = nil
            errorMessage = "该集没有可播的线路，换条线路或稍后重试"
            // 没线可播也探一次画质：迟到/重探的 4K 找到后
            // handleLateCandidate 会直接播起来。
            triggerQualityRefresh(force: true)
            return
        }
        // 解析回来时集数变了：丢弃旧集的结果，不盖掉新集。
        guard currentPart == part, loadGeneration == generation else { return }
        juziCurrentSource = next.source
        onDirectLineChanged?(next)
        loadDirectURL(next, startTime: position, startPaused: wasPaused)
        // 换线后重探画质（4K 可能刚恢复/迟到），不被 loaded 挡。
        triggerQualityRefresh(force: true)
    }

    /// 直连换线后直接播新地址（不走 loadPart，不清失败集合）。
    @MainActor
    private func loadDirectURL(
        _ line: JuziResolved, startTime: Double = 0, startPaused: Bool = false
    ) {
        let urlString = line.url
        juziFailedSources.remove(line.source)
        juziResolvedByPart[currentPart] = line
        directURLsByPart[currentPart] = urlString
        let item = ResolvedURL(
            url: urlString, name: line.qualityLabel, type: "hls",
            bitrate: nil, width: line.qualityLabel == "4K" ? 3840 : nil,
            height: nil, headers: line.headers)
        resolved = [item]
        selectedQuality = item
        loadGeneration += 1
        stallMessage = nil
        errorMessage = nil
        ladderLog("loadDirectURL source=\(line.source) label=\(line.qualityLabel) pos=\(String(format: "%.1f", startTime)) host=\(ladderHost(urlString))")
        player.load(urlString: urlString, startTime: startTime, headers: line.headers,
                    timeout: line.qualityLabel == "4K" ? 30 : 15,
                    part: currentPart, source: line.source, startPaused: startPaused)
        refreshCurrentResourceSize()
        isResolving = false
        startStallMonitor(
            generation: loadGeneration, part: currentPart,
            is4K: line.qualityLabel == "4K", startPosition: startTime)
    }

    /// 全程停滞监控（H4，直连+动漫共用，按真实进度判，不看
    /// isPlaying 标志）：load 后每 2 秒查一次，直到切集/切线/
    /// 停播（generation/part 变化即退出）。
    /// - 起播判死：非 4K 12 秒进度还贴着起点、4K 25 秒（起播慢
    ///   放宽，别误杀能播的 4K）→ 直连换线（手动线先回原线）、
    ///   动漫回落（手动档先回原档）。
    /// - 全程停滞：播起来后进度停滞满 15 秒（4K 20 秒）且非
    ///   暂停/后台 → 记 stall 日志 + 横幅提示；停滞满 30 秒
    ///   （4K 40 秒）判死回落换线保进度（v1.0.46，旧版只提示）。
    ///   手动线起播就死（推进 <3 秒）走判死回原线。
    /// - 成功清 prev（M3）：进度越过起点 +3 秒证明新线能播，
    ///   清 previousManualOption/Anime，之后死不再回旧线。
    /// 用户暂停/退后台不判死、不计停滞（lastAdvance 顺延）。
    @MainActor
    private func startStallMonitor(
        generation: Int, part: String, is4K: Bool, startPosition: Double
    ) {
        let deadAfter = is4K ? 25.0 : 12.0
        let stallWarnAfter = is4K ? 20.0 : 15.0
        let stallFallbackAfter = is4K ? 40.0 : 30.0
        Task { @MainActor [weak self] in
            var maxTime = startPosition
            var lastAdvance = Date()
            var activeSeconds = 0.0
            var stallWarned = false
            var successCleared = false
            while true {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, self.loadGeneration == generation,
                      self.currentPart == part, !self.isStopped
                else { return }
                if self.player.isPaused
                    || UIApplication.shared.applicationState != .active {
                    lastAdvance = Date()
                    continue
                }
                if self.errorMessage != nil || self.player.errorMessage != nil {
                    // 报错已由 handlePlaybackError 处理，监控退出
                    // 免得与换线重复触发。
                    return
                }
                activeSeconds += 2
                let now = self.player.currentTime
                if now > maxTime + 0.25 {
                    maxTime = now
                    lastAdvance = Date()
                    if stallWarned {
                        stallWarned = false
                        self.stallMessage = nil
                        AppLog.log("[player] stall recovered part=\(part) t=\(String(format: "%.1f", now))")
                    }
                }
                // 成功清 prev 要出帧+推进：光 time 空转跳变（seek 后
                // 卡缓冲 time 贴着目标/慢慢爬）不算播起来，清了 prev
                // 回落就没原线了（v1.0.45）。
                if !successCleared, maxTime > startPosition + 3,
                   self.player.hasFirstFrame {
                    successCleared = true
                    if self.previousManualOption != nil
                        || self.previousManualAnime != nil {
                        ladderLog("manual route success clear prev part=\(part) t=\(String(format: "%.1f", now))")
                    }
                    self.previousManualOption = nil
                    self.previousManualAnime = nil
                }
                let stalled = Date().timeIntervalSince(lastAdvance)
                let advanced = maxTime - startPosition
                // 起播判死：还没真正播起来——推进 <3 秒，或一直没
                // 出帧（seek 到远处 time 跳过去了但画面没出、卡缓冲，
                // 旧版只看推进，time 空转爬过 3 秒就逃过判死，
                // 2026-12-25 洛雪 4K pos=2423.7 日志，v1.0.45 修）。
                if (advanced < 3 || !self.player.hasFirstFrame),
                   activeSeconds >= deadAfter {
                    AppLog.log("[player] stall dead-start part=\(part) source=\(self.juziCurrentSource ?? self.selectedQuality?.routeName ?? "-") maxTime=\(String(format: "%.1f", maxTime)) start=\(String(format: "%.1f", startPosition)) active=\(Int(activeSeconds))s is4K=\(is4K) firstFrame=\(self.player.hasFirstFrame) pos=\(String(format: "%.1f", self.player.effectivePosition))")
                    self.stallMessage = "当前线路加载失败，正在切换…"
                    if self.isDirectMode {
                        await self.retryDirectLine()
                    } else {
                        self.handlePlaybackError()
                    }
                    return
                }
                // 全程停滞提示（播起来之后）。
                if advanced >= 3, stalled >= stallWarnAfter, !stallWarned {
                    stallWarned = true
                    self.stallMessage = "播放卡住了，可在选线里换条线路"
                    AppLog.log("[player] stall warn part=\(part) source=\(self.juziCurrentSource ?? self.selectedQuality?.routeName ?? "-") t=\(String(format: "%.1f", now)) stalled=\(Int(stalled))s is4K=\(is4K)")
                }
                // 停滞超时回落（v1.0.46）：旧版只每 30/40 秒重新
                // 提示一次、永远不换线——缓冲 99%/已缓存 14 秒
                // 卡住不动就是这么挂着的（2026-12-26《火旺》）。
                // VLC 层 buffer-kick 踢不活、停滞满 stallFallbackAfter
                // 就判死回落：直连换线、动漫回落非 4K 能播线，
                // 都保进度（effectivePosition）。回落后新监控接管，
                // 本监控退出防重复触发。
                if advanced >= 3, stalled >= stallFallbackAfter {
                    AppLog.log("[player] stall persist-fallback part=\(part) t=\(String(format: "%.1f", now)) stalled=\(Int(stalled))s pos=\(String(format: "%.1f", self.player.effectivePosition))")
                    self.stallMessage = "当前线路卡住了，正在切换…"
                    if self.isDirectMode {
                        await self.retryDirectLine()
                    } else {
                        self.handlePlaybackError()
                    }
                    return
                }
            }
        }
    }

    // MARK: - 弹幕

    /// 弹幕窗口拉取：同一窗口只拉一次，失败静默（弹幕是点缀，拉不到不打断播放、不弹错）。
    func fetchDanmuWindow(start: Int, end: Int) async {
        guard !danmuFetchedWindows.contains(start) else { return }
        danmuFetchedWindows.insert(start)
        guard let group else { return }
        do {
            let data = try await api.danmuList(
                vid: video.id, play: group.play, part: currentPart,
                startTimePoint: start, endTimePoint: end)
            let known = Set(danmuPool.map(\.id))
            danmuPool.append(contentsOf: data.items.filter { !known.contains($0.id) })
            danmuPool.sort { $0.time_point < $1.time_point }
        } catch {
            // 失败静默
        }
    }

    /// 每 0.3 秒调一次（全屏视图的定时器）：把时间点到了的弹幕放上轨道；
    /// 快播到已拉窗口末尾时拉下一段 600 秒窗口。
    func tickDanmu(now: Double, width: CGFloat) {
        danmuEngine.tick(now: now, pool: danmuPool, width: width, enabled: danmuEnabled)
        if danmuFetchedUntil > 0, now > Double(danmuFetchedUntil) - 60 {
            let start = danmuFetchedUntil
            danmuFetchedUntil += 600
            Task { await fetchDanmuWindow(start: start, end: start + 600) }
        }
    }

    // MARK: - 历史上报 / 本机历史

    private func startProgressReporting() {
        stopProgressReporting()
        let timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { await self?.reportProgress(final: false) }
        }
        reportTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopProgressReporting() {
        reportTimer?.invalidate()
        reportTimer = nil
    }

    func reportProgress(final: Bool) async {
        // 直连模式：不上报服务端历史（影视源的片子不在动漫共和国体系里）。
        guard !isDirectMode else { return }
        let seconds = Int(player.currentTime)
        if final { stopProgressReporting() }
        guard seconds > 0, let group else { return }
        await api.reportHistory(
            vid: video.id, play: group.play, part: currentPart, timePoint: seconds)
    }

    /// 本机历史定时落点（直连用）：每 30 秒把当前进度写进本机历史，
    /// 历史页“看到 x:xx”才准，点历史续播才有位置。动漫走服务端上报，
    /// 不用这个定时器；直连不上报服务端，只靠它更新时间点。
    private var localHistoryTimer: Timer?

    private func startLocalHistoryReporting() {
        stopLocalHistoryReporting()
        let timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.saveLocalHistory()
        }
        localHistoryTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopLocalHistoryReporting() {
        localHistoryTimer?.invalidate()
        localHistoryTimer = nil
    }

    private func saveLocalHistory() {
        guard let group else { return }
        // 直连（影视）也写本机历史：directVideo 有就按影视存
        //（provider + vodId 字符串，历史页点按靠它们回影视详情续播）；
        // 没有就是动漫，按原来的 Video 存。只写本机，不上报服务端。
        if let direct = directVideo {
            LocalHistoryStore.save(LocalHistoryItem(
                vid: direct.numericID,
                name: direct.name,
                pic: direct.pic,
                play: group.play,
                part: currentPart,
                timePoint: Int(player.currentTime),
                updatedAt: Date(),
                providerRaw: direct.provider.rawValue,
                vodId: direct.vodId,
                typeName: direct.typeName,
                cateType: direct.cateType,
                sourceName: direct.source?.name,
                sourceBaseURL: direct.source?.baseURL
            ))
            return
        }
        LocalHistoryStore.save(LocalHistoryItem(
            vid: video.id,
            name: video.name,
            pic: video.pic,
            play: group.play,
            part: currentPart,
            timePoint: Int(player.currentTime),
            updatedAt: Date()
        ))
    }

    /// 停播：离开详情页/关掉下载播放时调——真正停播释放 + 最后上报一次进度。
    /// 只 pause 不够（libvlc pause 是切换语义，缓冲中停不干净，返回后
    /// 声音还在）；世代号 +1 让在途的异步解析/换线回来时丢弃结果，
    /// 不在用户离开后又起播。全屏进出不走这里（同一页面状态），不断播。
    @MainActor
    func stop() {
        AppLog.log("[player] stop part=\(currentPart) source=\(juziCurrentSource ?? "-")")
        isStopped = true
        sessionGeneration += 1
        loadGeneration += 1
        // H5/H6/H1：探查真取消+loading 复位、面板队列清、停滞提示清。
        cancelQualityProbe()
        pendingMergeOptions = [:]
        pendingRouteSizes = [:]
        routeSizeRequested = []
        for task in routeSizeTasks.values { task.cancel() }
        routeSizeTasks = [:]
        stallMessage = nil
        previousManualOption = nil
        previousManualAnime = nil
        anime4KTask?.cancel()
        anime4KTask = nil
        // 直连：退出时把最后进度落进本机历史（定时器 30 秒一记，
        // 刚播几秒就退出的话，退出这一记才有时间点）。
        if isDirectMode {
            saveLocalHistory()
            stopLocalHistoryReporting()
        }
        Task { await reportProgress(final: true) }
        stopProgressReporting()
        player.stopPlayback()
        isResolving = false
    }

}

/// 播放器呈现层（MobileVLCKit，v1.0.4 起；v1.0.8 改成原版全屏做法）。
///
/// 只有一个形态、一个画面：PlayerView 在详情页里只挂一份，全屏只是
/// 状态（isFullscreen）——同个 PlayerSession、同个 VLCPlayer、同个
/// drawable 容器。进全屏时不建新页面、不重新接 drawable、不重建播放器，
/// 只是真正转方向（OrientationLock：AppDelegate mask 切横屏 +
/// UIDevice.setValue 强制转方向，方向锁定开着也能转）；出全屏转回竖屏。
/// 全屏帧就是横屏后的真窗口尺寸，画面盖满屏幕，控制层全盖在视频上面。
/// v1.0.6/v1.0.7 的软件旋转 ±90° 已删——它没真正盖满屏，详情页的剧集
/// 方块会从旁边漏出来（用户 06:32 截图：视频只有 2090×1206，右侧漏出
/// 26–35 号方块）。首页轮播仍走 AVPlayer，不动。
struct PlayerView: View {
    @ObservedObject var session: PlayerSession
    @ObservedObject private var player: VLCPlayer
    @StateObject private var api = APIClient.shared
    @StateObject private var downloads = DownloadStore.shared
    /// 洛雪TV 滑块验证协调器（单例）：gate 出滑块时梯子把它置 true，
    /// 这里弹出验证页。内嵌与全屏是同一 PlayerView 实例切
    /// isFullscreen，只挂这一个 sheet，不会重复弹。
    @ObservedObject private var gateCoordinator = LxyyGateCoordinator.shared

    /// 全屏状态（详情页 isPlayerFullscreen；MineView 下载播放恒为 true）。
    let isFullscreen: Bool
    /// 父级 GeometryReader 给的尺寸（详情页内容区 / MineView 全屏 cover）；
    /// 父级 GeometryReader 给的尺寸：内嵌时是竖屏内容区尺寸；全屏时是
    /// 横屏安全区尺寸——不是真窗口尺寸（NavigationStack 里 GeometryReader
    /// 给的是安全区尺寸，横屏灵动岛一侧约 59pt），全屏帧不能直接用它
    /// （v1.0.8 真机：画框短了一截、右边漏出详情页底色）。
    let screenSize: CGSize
    /// 内嵌时宿主内容区左上角的窗口坐标（详情页 GeometryReader 的
    /// frame(in: .global).origin）。v1.0.10：播放器帧一律按窗口坐标算，
    /// 再用播放器自己的 global 原点换算成本地坐标——不再依赖宿主坐标系
    /// 与 .ignoresSafeArea() 之后的坐标系一致（v1.0.9 两者差了安全区：
    /// 全屏画框左移约 59pt，内嵌画框顶到导航栏底下、和占位错开）。
    let hostGlobalOrigin: CGPoint?
    /// 父级 GeometryReader 的安全区（横屏时灵动岛一侧、Home Indicator 一侧），
    /// 全屏控制层按它留边；内嵌时不用。
    let safeAreaInsets: EdgeInsets
    /// 独立全屏播放（MineView 下载）进页就播的集；详情页内嵌不走这里，
    /// 详情页自己调 session.play()。
    let initialPlay: (group: PlayGroup, part: String, startTime: Double)?
    /// 独立全屏播放关掉时停播；详情页全屏关掉不断播（回内嵌继续播）。
    let stopOnDisappear: Bool
    /// 内嵌待播封面的中央播放键点按（详情页 playSelected）。
    let onPlayTapped: (() -> Void)?
    /// 内嵌迷你控制层的全屏按钮点按（详情页进全屏）。
    let onRequestFullscreen: (() -> Void)?
    /// 全屏返回点按（详情页回内嵌；MineView 关掉播放）。
    let onClose: (() -> Void)?

    // 控制层状态（横屏自定义控制条 + 竖屏迷你控制条共用）。
    @State private var barsVisible = true
    @State private var hideBarsTask: Task<Void, Never>?
    @State private var locked = false
    @State private var openPanel: PlayerPanel?
    /// 全屏横滑 seek：拖动中的目标时间（秒），nil = 没在拖；
    /// seekStartTime 是拖动开始时的当前时间（拖动量从它起算）。
    @State private var seekPreview: Double?
    @State private var seekStartTime: Double = 0
    /// 全屏选集分段 tab（集数超 50 时）：当前分段下标；打开面板时定位到
    /// 当前集所在分段，点 tab 切换分段（原版 VerticalTabs）。
    @State private var partSegment = 0
    @State private var showShare = false
    @State private var showMore = false
    @State private var showLogin = false
    @State private var danmuTimer = Timer.publish(every: 0.3, on: .main, in: .common).autoconnect()

    private let rates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    init(
        session: PlayerSession,
        isFullscreen: Bool,
        screenSize: CGSize,
        hostGlobalOrigin: CGPoint? = nil,
        safeAreaInsets: EdgeInsets = EdgeInsets(),
        initialPlay: (group: PlayGroup, part: String, startTime: Double)? = nil,
        stopOnDisappear: Bool = false,
        onPlayTapped: (() -> Void)? = nil,
        onRequestFullscreen: (() -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.session = session
        self._player = ObservedObject(wrappedValue: session.player)
        self.isFullscreen = isFullscreen
        self.screenSize = screenSize
        self.hostGlobalOrigin = hostGlobalOrigin
        self.safeAreaInsets = safeAreaInsets
        self.initialPlay = initialPlay
        self.stopOnDisappear = stopOnDisappear
        self.onPlayTapped = onPlayTapped
        self.onRequestFullscreen = onRequestFullscreen
        self.onClose = onClose
    }

    /// 横屏 = 全屏（真转方向后，全屏时界面就是横屏）。
    private var isLandscape: Bool { isFullscreen }
    /// 播放器帧尺寸：全屏 = 当前真窗口尺寸（转方向后就是横屏窗口，
    /// 转之前那一瞬间是竖屏窗口——照样盖满，不会漏底色）；
    /// 内嵌 = 内容区宽 × 16:9。
    private var frameSize: CGSize {
        if isFullscreen { return Self.currentWindowSize() }
        return CGSize(width: screenSize.width, height: screenSize.width * 9 / 16)
    }
    /// 播放器帧左上角的窗口坐标：全屏贴窗口原点；内嵌贴宿主内容区顶部
    ///（与详情页 ScrollView 顶部的 16:9 占位重合）。
    private var originInWindow: CGPoint? {
        if isFullscreen { return .zero }
        return hostGlobalOrigin
    }

    /// 当前 key window 的尺寸（全屏帧唯一来源）。
    static func currentWindowSize() -> CGSize {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        if let key = windows.first(where: { $0.isKeyWindow }) ?? windows.first {
            return key.bounds.size
        }
        return UIScreen.main.bounds.size
    }

    var body: some View {
        GeometryReader { local in
            let size = frameSize
            let localOrigin = local.frame(in: .global).origin
            // 窗口坐标 → 本地坐标；没有窗口原点（内嵌且宿主没传）时
            // 退回旧行为：贴本地顶部、水平居中。
            let center: CGPoint = {
                if let o = originInWindow {
                    return CGPoint(x: o.x + size.width / 2 - localOrigin.x,
                                   y: o.y + size.height / 2 - localOrigin.y)
                }
                return CGPoint(x: local.size.width / 2, y: size.height / 2)
            }()
            playerArea(containerWidth: size.width)
                .frame(width: size.width, height: size.height)
                .position(x: center.x, y: center.y)
        }
            .onAppear {
                applyVideoRatio()
                if let initialPlay, !session.hasStarted {
                    Task {
                        await session.play(
                            group: initialPlay.group, part: initialPlay.part,
                            startTime: initialPlay.startTime)
                    }
                }
            }
            .onChange(of: isFullscreen) { fullscreen in
                // 进出全屏：比例按横屏铺满 / 竖屏等比重算；回内嵌时解锁、
                // 关面板、显示控制条。
                applyVideoRatio()
                if fullscreen {
                    resetHideBarsTimer()
                } else {
                    locked = false
                    openPanel = nil
                    barsVisible = true
                    hideBarsTask?.cancel()
                }
            }
            .onChange(of: player.isPlaying) { playing in
                if playing {
                    resetHideBarsTimer()
                } else {
                    hideBarsTask?.cancel()
                    barsVisible = true
                }
            }
            .onReceive(danmuTimer) { _ in
                // 弹幕：全屏 + 开着 + 正在播时，按当前时间放弹幕上轨道；
                // 快播到已拉窗口末尾时拉下一段 600 秒窗口（tickDanmu 里判断）。
                guard isFullscreen, session.danmuEnabled, player.isPlaying else { return }
                session.tickDanmu(now: player.currentTime, width: frameSize.width)
            }
            .onDisappear {
                if stopOnDisappear {
                    session.stop()
                }
            }
            .sheet(isPresented: $showShare) {
                ShareSheet(activityItems: ["\(session.video.name) - \(session.currentPart) - 动漫共和国"])
            }
            .sheet(isPresented: $showLogin) {
                LoginView()
            }
            .sheet(isPresented: $gateCoordinator.isVerificationPresented) {
                LxyyVerificationView()
            }
            .confirmationDialog("更多", isPresented: $showMore, titleVisibility: .hidden) {
                // 直连模式（影视源）藏起收藏/下载：那两个调动漫共和国接口，
                // 影视源的片子不在那个体系里，只会报错。
                // 源不显示：更多菜单里没有“当前源”这一行。
                if !session.isDirectMode {
                    Button("收藏") { Task { await toggleCollect() } }
                    Button("下载本集") { Task { await downloadCurrentPart() } }
                }
                // 画质入口：梯子模式（影视含橘子路）或动漫多档时，
                // 更多菜单里也有，点开是画质面板并强制重探一次。
                if session.hasQualityEntry {
                    Button("画质") {
                        openPanel = .quality
                        Task { await session.refreshDirectQualityOptions(force: true) }
                    }
                }
                Button("复制标题") {
                    UIPasteboard.general.string = "\(session.video.name) - \(session.currentPart)"
                }
                Button("取消", role: .cancel) {}
            }
    }

    // MARK: - 播放区（两个形态共用）

    private func playerArea(containerWidth: CGFloat) -> some View {
        ZStack {
            Color.black
            VLCDrawableView(player: player)
                // v1.0.12：VLC 的画面视图是 UIKit 视图，会把点按吃掉（libvlc 的
                // iOS 画面层自带点按识别），外层 SwiftUI 的 onTapGesture 收不到
                // ——全屏点画面控制条出不来。画面层一律不参与点按。
                .allowsHitTesting(false)
            // 弹幕层（只全屏横屏）：盖在画面上，不挡手势。
            if isLandscape, session.danmuEnabled {
                DanmuOverlayView(engine: session.danmuEngine, width: containerWidth)
            }
            // 点按层：盖在画面/弹幕上面、控制层下面。点空白处切换控制条显隐
            //（控制条上的按钮在它上面，优先响应）。
            // v1.0.14：上面再挂一个横滑 seek 手势（与点按共存）：轻点仍切换
            // 控制条显隐，滑动 10pt 以上才算拖动；只认横向，竖滑不管。
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { handlePlayerTap() }
                .gesture(
                    DragGesture(minimumDistance: 10)
                        .onChanged { value in
                            handleSeekDragChanged(value, width: containerWidth)
                        }
                        .onEnded { _ in handleSeekDragEnded() }
                )
            if !session.hasStarted {
                idleCover
            } else if session.isResolving {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white)
            } else if let message = session.errorMessage ?? player.errorMessage {
                errorView(message: message)
            } else if isLandscape {
                landscapeControls
            } else {
                portraitControls
            }
            // 中央缓冲提示（v1.0.45）：转圈下显示缓冲百分比/
            // 已缓存秒数（估算）；只订阅进度对象，内嵌/全屏都显示，
            // 不带动全页重算。报错/解析中不叠（各有自己的提示）。
            if session.hasStarted, !session.isResolving,
               session.errorMessage == nil, player.errorMessage == nil {
                BufferingOverlayView(progress: player.progress)
            }
            // 全程停滞提示横幅（H4）：不挡手势，进度恢复自动消失。
            if let stall = session.stallMessage, session.errorMessage == nil {
                VStack {
                    Text(stall)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.75), in: Capsule())
                        .padding(.top, 12)
                    Spacer()
                }
                .allowsHitTesting(false)
            }
            // 横滑 seek 提示：拖动时居中显示目标时间 + 变化量，松手才 seek；
            // 不挡手势。
            if let seekPreview {
                VStack {
                    Spacer()
                    HStack(spacing: 10) {
                        Text(seekDeltaText(target: seekPreview))
                            .foregroundColor(AnimerepTokens.accent)
                        Text("\(formatPlayerTime(seekPreview)) / \(formatPlayerTime(player.progress.duration))")
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .background(Color.black.opacity(0.8), in: Capsule())
                    Spacer()
                }
                .allowsHitTesting(false)
            }
        }
    }

    /// 未播：封面 + 中央播放键（点播在详情页里内嵌播，不跳页）。
    private var idleCover: some View {
        ZStack(alignment: .center) {
            CoverImage(urlString: session.video.pic, aspect: 16.0 / 9.0)
            Button {
                onPlayTapped?()
            } label: {
                Image(systemName: "play.fill")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 64, height: 64)
                    .glassAccentCircle()
                    .shadow(color: AnimerepTokens.accent.opacity(0.5), radius: 12, x: 0, y: 4)
            }
            .buttonStyle(.plain)
        }
    }

    /// 报错页：重试 + 有别的清晰度时提供“换个清晰度试试”（真实解析出的另一条，
    /// 不编）。加载失败不静默、不只留一个重试。
    private func errorView(message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundColor(.secondary)
            Text(message)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            HStack(spacing: 12) {
                Button("重试") {
                    Task { await session.loadPart(session.currentPart) }
                }
                .fontWeight(.semibold)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .glassButton()
                if let alternate = session.alternateQuality {
                    Button("换\(alternate.name)试试") {
                        Task { await session.switchQuality(alternate) }
                    }
                    .fontWeight(.semibold)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .glassButton()
                }
                // 只剩枪版：不自动播，按钮上明写“枪版”，用户自己点才播。
                if session.onlyCamAvailable,
                   let cam = session.directQualityOptions.first(where: { $0.isCam })
                {
                    Button("播放枪版") {
                        Task { await session.playCamOption(cam) }
                    }
                    .fontWeight(.semibold)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .glassButton()
                }
            }
        }
    }

    /// 点画面：锁定中不响应；面板开着时先关面板；否则切换控制条显隐。
    private func handlePlayerTap() {
        if !session.hasStarted { return }
        if locked { return }
        if openPanel != nil {
            openPanel = nil
            barsVisible = true
            resetHideBarsTimer()
        } else {
            barsVisible.toggle()
            if barsVisible {
                resetHideBarsTimer()
            } else {
                hideBarsTask?.cancel()
            }
        }
    }

    /// 全屏横滑 seek（v1.0.14）：只在全屏、已起播、未锁定时生效；内嵌
    /// 不动。横向划满一屏 = 整个视频时长（按比例换算，短视频不会一下
    /// 划过头）；拖动中只更新提示、不 seek，松手才跳到目标时间。
    private func handleSeekDragChanged(_ value: DragGesture.Value, width: CGFloat) {
        guard isFullscreen, session.hasStarted, !locked,
              player.progress.duration > 0, width > 0 else { return }
        // 只认横向：竖向滑动不做任何事（不做亮度/音量）。
        guard abs(value.translation.width) > abs(value.translation.height) else { return }
        if seekPreview == nil {
            seekStartTime = player.progress.currentTime
            barsVisible = true
        }
        let duration = player.progress.duration
        let delta = Double(value.translation.width / width) * duration
        seekPreview = min(max(seekStartTime + delta, 0), duration)
        resetHideBarsTimer()
    }

    private func handleSeekDragEnded() {
        guard let target = seekPreview else { return }
        seekPreview = nil
        player.seek(to: target)
        resetHideBarsTimer()
    }

    /// 横滑 seek 提示里的变化量，如 +00:15 / -00:10。
    private func seekDeltaText(target: Double) -> String {
        let delta = target - seekStartTime
        let sign = delta >= 0 ? "+" : "-"
        return "\(sign)\(formatPlayerTime(abs(delta)))"
    }

    // MARK: - 竖屏迷你控制层

    /// 竖屏：点画面切换显隐；暂停时中央显示大播放键；底部是播放/暂停 + 时间 +
    /// 进度条 + 画质 + 画中画 + 投屏 + 全屏（v1.0.38 竖屏加画质
    /// 入口，照现有控制层样式；选集仍在全屏面板里）。
    private var portraitControls: some View {
        ZStack {
            if !player.isPlaying || barsVisible {
                Button {
                    player.togglePlay()
                    resetHideBarsTimer()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 28))
                        .foregroundColor(.white)
                        .frame(width: 64, height: 64)
                        .glassIconButton()
                }
                .buttonStyle(.plain)
            }
            if barsVisible {
                VStack {
                    Spacer()
                    HStack(spacing: 4) {
                        PlayerSeekBar(player: player)
                        if session.hasQualityEntry {
                            Button {
                                if openPanel == .quality {
                                    openPanel = nil
                                } else {
                                    openPanel = .quality
                                    Task {
                                        await session.refreshDirectQualityOptions(force: true)
                                    }
                                }
                            } label: {
                                Text(session.selectedQuality?.name ?? "清晰度")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 4)
                                    .frame(height: 32)
                            }
                            .buttonStyle(.plain)
                        }
                        if player.isPiPSupported {
                            Button {
                                player.startPiP()
                            } label: {
                                Image(systemName: "pip")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(width: 32, height: 32)
                            }
                            .buttonStyle(.plain)
                        }
                        AirPlayButton()
                            .frame(width: 32, height: 32)
                        if let onRequestFullscreen {
                            Button {
                                onRequestFullscreen()
                            } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(width: 32, height: 32)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                    .background(
                        LinearGradient(
                            colors: [Color.black.opacity(0), Color.black.opacity(0.6)],
                            startPoint: .top, endPoint: .bottom)
                    )
                }
            }
            // 竖屏画质面板（与横屏同一面板）。
            if openPanel == .quality, barsVisible {
                panelView(.quality)
            }
        }
    }

    // MARK: - 横屏自定义控制层

    /// 横屏：顶部返回 + 标题 + 投屏/分享/更多；底部进度条 + 播放/下一集/时间/
    /// 弹幕/比例/倍速/清晰度/选集；右侧中部锁屏；3.5 秒无操作自动藏条。
    private var landscapeControls: some View {
        ZStack {
            if barsVisible, !locked {
                // 顶部栏：返回键在左端，随控制条一起显隐（v1.0.14：常驻
                // 覆盖层已删，改回跟原版一样藏在顶栏里；3.5 秒藏条时它
                // 跟着藏，点画面叫出控制条时它跟着出来）。返回键无圆底、
                // 无玻璃效果，只留白色 chevron（顶栏黑渐变罩保证可读）；
                // v1.0.23：点按区 44×44（iOS 最小点按尺寸）、图标 17pt，
                // 比原来大一圈；按钮在 HStack 里垂直居中，图标中心与
                // 标题字形中心对齐。
                VStack {
                    HStack(spacing: 4) {
                        Button {
                            onClose?()
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        Text("\(session.video.name) - \(session.currentPart)")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        Spacer()
                        AirPlayButton()
                            .frame(width: 44, height: 34)
                        Button {
                            showShare = true
                            resetHideBarsTimer()
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 44, height: 34)
                        }
                        .buttonStyle(.plain)
                        Button {
                            showMore = true
                            resetHideBarsTimer()
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 44, height: 34)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.leading, max(10, safeAreaInsets.leading))
                    .padding(.trailing, max(10, safeAreaInsets.trailing))
                    .padding(.top, max(8, safeAreaInsets.top))
                    .background(
                        LinearGradient(
                            colors: [Color.black.opacity(0.55), Color.black.opacity(0)],
                            startPoint: .top, endPoint: .bottom)
                    )
                    Spacer()
                }
                // 底部栏：进度条 + 按钮行。
                VStack {
                    Spacer()
                    VStack(spacing: 4) {
                        SeekSlider(player: player)
                            .padding(.leading, max(14, safeAreaInsets.leading))
                            .padding(.trailing, max(14, safeAreaInsets.trailing))
                        HStack(spacing: 2) {
                            Button {
                                player.togglePlay()
                                resetHideBarsTimer()
                            } label: {
                                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 18, weight: .semibold))
                            }
                            .frame(width: 44, height: 34)
                            Button {
                                Task { await session.playNextPart() }
                            } label: {
                                Image(systemName: "forward.end.fill")
                                    .font(.system(size: 18, weight: .semibold))
                            }
                            .frame(width: 44, height: 34)
                            .opacity(session.nextPart == nil ? 0.35 : 1)
                            .disabled(session.nextPart == nil)
                            // v1.0.7：时间文字只订阅进度对象，不带动全页重算。
                            PlayerTimeLabel(progress: player.progress)
                                .padding(.horizontal, 6)
                            Spacer()
                            controlTextButton(
                                title: "弹幕", active: session.danmuEnabled
                            ) {
                                session.danmuEnabled.toggle()
                                resetHideBarsTimer()
                            }
                            controlTextButton(
                                title: session.videoRatio == .auto ? "比例" : session.videoRatio.rawValue,
                                active: false
                            ) {
                                togglePanel(.ratio)
                            }
                            controlTextButton(
                                title: session.playbackRate == 1.0 ? "倍速" : "\(session.playbackRate.clean)x",
                                active: false
                            ) {
                                togglePanel(.rate)
                            }
                            controlTextButton(
                                title: session.selectedQuality?.name ?? "清晰度", active: false
                            ) {
                                togglePanel(.quality)
                            }
                            controlTextButton(title: "选集", active: false) {
                                togglePanel(.parts)
                            }
                        }
                        .foregroundColor(.white)
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.leading, max(10, safeAreaInsets.leading))
                        .padding(.trailing, max(10, safeAreaInsets.trailing))
                    }
                    .padding(.bottom, max(8, safeAreaInsets.bottom))
                    .background(
                        LinearGradient(
                            colors: [Color.black.opacity(0), Color.black.opacity(0.6)],
                            startPoint: .top, endPoint: .bottom)
                    )
                }
                // 锁屏按钮：右侧中部。
                HStack {
                    Spacer()
                    Button {
                        locked = true
                        openPanel = nil
                        hideBarsTask?.cancel()
                    } label: {
                        Image(systemName: "lock")
                            .font(.system(size: 20))
                            .foregroundColor(.white)
                            .frame(width: 44, height: 44)
                            .glassIconButton()
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, max(12, safeAreaInsets.trailing))
                }
            }
            // 已锁定：中央提示，点按解锁。
            if locked {
                Button {
                    locked = false
                    barsVisible = true
                    resetHideBarsTimer()
                } label: {
                    Text("已锁定 · 点按解锁")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 12)
                        .glassPill()
                }
                .buttonStyle(.plain)
            }
            // 功能面板（控制条显示时才开）。
            if let openPanel, barsVisible, !locked {
                panelView(openPanel)
            }
        }
    }

    private func controlTextButton(
        title: String, active: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .foregroundColor(active ? AnimerepTokens.accent : .white)
                .padding(.horizontal, 8)
                .frame(height: 34)
        }
        .buttonStyle(.plain)
    }

    /// 按当前状态算出实际生效的画面比例并应用：自动在全屏横屏铺满、
    /// 内嵌竖屏等比；手动拉伸/裁剪不受方向影响。进出全屏、容器尺寸变化、
    /// 手动选模式时都走这里，不要只在初始化时算一次。
    /// v1.0.8 真转方向后，全屏时界面就是横屏，isLandscape = isFullscreen。
    private func applyVideoRatio() {
        player.setVideoRatio(session.videoRatio, isLandscape: isLandscape)
    }

    private func togglePanel(_ panel: PlayerPanel) {
        if openPanel == panel {
            openPanel = nil
            resetHideBarsTimer()
        } else {
            if panel == .parts {
                // 打开选集时定位到当前集所在分段（原版打开即在当前集那一段）。
                let parts = session.group?.part ?? []
                if let index = parts.firstIndex(of: session.currentPart) {
                    partSegment = index / 50
                }
            }
            openPanel = panel
            hideBarsTask?.cancel()
        }
    }

    private func closePanel() {
        openPanel = nil
        resetHideBarsTimer()
    }

    /// 全屏选集（原版 FullScreenPartSelector 一比一）：
    /// 平时不出现；点“选集”才出现，盖在视频右侧、宽 = 屏宽一半，不占位、
    /// 不挤视频；集数超 50 时左侧分段 tab（1-50、51-100…）+ 右侧集列表，
    /// 50 集以内直接列表；当前集红色高亮；点集切集不断播（loadPart 只换
    /// 源，播放器不重建）；点面板外面（左侧透明区）关掉；关掉后视频仍铺满。
    private var fullscreenPartSelector: some View {
        let parts = session.group?.part ?? []
        let pageSize = 50
        let segmentCount = max(1, (parts.count + pageSize - 1) / pageSize)
        let segmentParts: [String] = {
            guard !parts.isEmpty else { return [] }
            let start = min(partSegment * pageSize, parts.count - 1)
            let end = min(start + pageSize, parts.count)
            return Array(parts[start..<end])
        }()
        return HStack(spacing: 0) {
            // 左侧透明区：点按关面板（原版外层 GestureDetector）。
            Color.black.opacity(0.001)
                .contentShape(Rectangle())
                .onTapGesture { closePanel() }
            VStack(alignment: .leading, spacing: 0) {
                Text("选集")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(AnimerepTokens.accent)
                    .padding(.leading, 14)
                    .padding(.trailing, max(14, safeAreaInsets.trailing))
                    .padding(.top, 12)
                    .padding(.bottom, 8)
                if segmentCount > 1 {
                    HStack(alignment: .top, spacing: 0) {
                        // 左侧分段 tab（原版 style2 的 VerticalTabs）。
                        ScrollView {
                            VStack(spacing: 4) {
                                ForEach(0..<segmentCount, id: \.self) { index in
                                    let start = index * pageSize + 1
                                    let end = min((index + 1) * pageSize, parts.count)
                                    Button {
                                        partSegment = index
                                    } label: {
                                        Text("\(start)-\(end)")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundColor(
                                                partSegment == index
                                                    ? AnimerepTokens.accent
                                                    : Color.white.opacity(0.75))
                                            .frame(width: 64, height: 36)
                                            .background(
                                                RoundedRectangle(cornerRadius: 8)
                                                    .fill(
                                                        partSegment == index
                                                            ? AnimerepTokens.accent.opacity(0.2)
                                                            : Color.clear)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .frame(width: 72)
                        partGrid(parts: segmentParts, columns: 4)
                    }
                } else {
                    // 50 集以内直接列表（原版 style1）。
                    partGrid(parts: parts, columns: 5)
                }
            }
            .frame(width: frameSize.width / 2)
            .frame(maxHeight: .infinity)
            .background(Color.black.opacity(0.85))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 选集网格：当前集红色文字 + 红框；点集切集不断播，面板随即关掉。
    /// 打开时滚到当前集。
    private func partGrid(parts: [String], columns: Int) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns),
                    spacing: 8
                ) {
                    ForEach(parts, id: \.self) { item in
                        Button {
                            guard item != session.currentPart else { return }
                            closePanel()
                            Task { await session.loadPart(item) }
                        } label: {
                            Text(item)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(
                                    item == session.currentPart
                                        ? AnimerepTokens.accent
                                        : Color.white.opacity(0.92))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(
                                    RoundedRectangle(cornerRadius: 10)
                                        .fill(Color.white.opacity(0.12))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10)
                                        .stroke(
                                            item == session.currentPart
                                                ? AnimerepTokens.accent
                                                : Color.clear,
                                            lineWidth: 1.5)
                                )
                        }
                        .buttonStyle(.plain)
                        .id(item)
                    }
                }
                .padding(.top, 12)
                .padding(.bottom, 12)
                .padding(.leading, 12)
                .padding(.trailing, max(12, safeAreaInsets.trailing))
            }
            .onAppear {
                proxy.scrollTo(session.currentPart, anchor: .center)
            }
        }
    }

    /// 功能面板：选集是原版 FullScreenPartSelector（盖在视频右侧、宽 =
    /// 屏宽一半）；清晰度/倍速/比例是居中面板。
    private func panelView(_ panel: PlayerPanel) -> some View {
        switch panel {
        case .parts:
            return AnyView(fullscreenPartSelector)
        case .quality:
            // 梯子模式（影视）：画质面板列后台并行解析出的真实档位，
            // 不是动漫那套解析出的多清晰度列表。
            if session.isDirectMode && session.isQualityLadderMode {
                return AnyView(directQualityPanel)
            }
            return AnyView(animeRoutePanel)
        case .rate:
            return AnyView(
                centerPanel(
                    title: "播放速度",
                    options: rates.map { $0.clean },
                    currentIndex: rates.firstIndex(of: session.playbackRate) ?? 2
                ) { index in
                    session.playbackRate = rates[index]
                    player.setRate(session.playbackRate)
                    openPanel = nil
                    resetHideBarsTimer()
                }
            )
        case .ratio:
            return AnyView(
                centerPanel(
                    title: "视频比例",
                    options: PlayerRatio.allCases.map(\.rawValue),
                    currentIndex: PlayerRatio.allCases.firstIndex(of: session.videoRatio) ?? 0
                ) { index in
                    session.videoRatio = PlayerRatio.allCases[index]
                    applyVideoRatio()
                    openPanel = nil
                    resetHideBarsTimer()
                }
            )
        }
    }

    /// 选线面板一行：路线名 + 画质档 + 资源大小 + 状态。
    private struct RouteRow: Identifiable {
        let id: String
        let routeName: String
        let label: String
        let sizeText: String
        let state: String  // available/loading/unavailable/failed
        let isCurrent: Bool
        let option: PlayerSession.DirectQualityOption?
    }

    private func routeRowView(_ row: RouteRow, onTap: @escaping () -> Void) -> some View {
        Button(action: onTap) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.routeName)
                        .font(.system(size: 15, weight: row.isCurrent ? .bold : .regular))
                        .foregroundColor(row.isCurrent ? AnimerepTokens.accent : Color.white.opacity(0.92))
                    Text(row.state == "loading" ? "解析中…"
                         : row.state == "unavailable" ? "不可用"
                         : row.state == "failed" ? "播放失败，可重试"
                         : "资源大小 \(row.sizeText)")
                        .font(.system(size: 12))
                        .foregroundColor(Color.white.opacity(0.6))
                }
                Spacer()
                Text(row.label)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(row.isCurrent ? AnimerepTokens.accent : Color.white.opacity(0.85))
                if row.isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(AnimerepTokens.accent)
                } else if row.state == "loading" {
                    ProgressView().progressViewStyle(.circular).tint(.white)
                        .scaleEffect(0.7)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 10)
                .fill(Color.white.opacity(row.state == "unavailable" ? 0.05 : 0.12)))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .stroke(row.isCurrent ? AnimerepTokens.accent : Color.clear, lineWidth: 1.5))
            .opacity(row.state == "unavailable" ? 0.55 : 1)
        }
        .buttonStyle(.plain)
        .disabled(row.state == "loading" || row.state == "unavailable")
    }

    /// 影视选线面板：固定路线目录逐条列（解析中/不可用如实标），
    /// 解析到的其他线（橘子自家线、其他 CMS）追加；点一条立即
    /// 切线保进度，手动选后自动升档不抢，切集恢复自动。
    private var directQualityPanel: some View {
        let options = session.directQualityOptions
        var rows: [RouteRow] = QualityLadder.panelCatalog.map { entry in
            if let option = options.first(where: { $0.id == entry.id }) {
                return RouteRow(
                    id: entry.id, routeName: entry.name, label: option.label,
                    sizeText: session.routeSizeText[entry.id] ?? "计算中",
                    state: option.isFailed ? "failed" : "available",
                    isCurrent: session.juziCurrentSource == entry.id,
                    option: option)
            }
            let probing = session.directQualityLoading || !session.qualityProbeDone
            return RouteRow(
                id: entry.id, routeName: entry.name, label: entry.label,
                sizeText: "—",
                state: probing ? "loading" : "unavailable",
                isCurrent: session.juziCurrentSource == entry.id,
                option: nil)
        }
        for option in options where !QualityLadder.panelCatalog.contains(where: { $0.id == option.id }) {
            rows.append(RouteRow(
                id: option.id,
                routeName: option.routeName.isEmpty
                    ? QualityLadder.routeName(for: option.id) : option.routeName,
                label: option.label,
                sizeText: session.routeSizeText[option.id] ?? "计算中",
                state: option.isFailed ? "failed" : "available",
                isCurrent: session.juziCurrentSource == option.id,
                option: option))
        }
        rows.sort {
            QualityLadder.rank(of: $0.id) < QualityLadder.rank(of: $1.id)
        }
        return VStack(spacing: 12) {
            Text("选线")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(AnimerepTokens.accent)
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(rows) { row in
                        routeRowView(row) {
                            guard let option = row.option else { return }
                            openPanel = nil
                            Task { await session.switchDirectQuality(option) }
                        }
                    }
                }
            }
            .frame(maxHeight: 420)
        }
        .padding(14)
        .frame(minWidth: 300, maxWidth: 420)
        .glassCard(cornerRadius: 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .onAppear {
            session.fetchAllRouteSizes()
            Task { await session.refreshDirectQualityOptions() }
        }
    }

    /// 动漫选线面板：动漫共和国各档 + 洛雪 4K（橘子 4K-3 已停用），
    /// 每条标档位和资源大小；4K 线解析中/不可用如实标。
    /// 官方假 4K 标签按真实宽度标 1080P，不冒充。
    private var animeRoutePanel: some View {
        var rows: [RouteRow] = []
        var seenAnime4K = Set<String>()
        for item in session.resolved {
            let isUpgrade = item.routeName == "洛雪"
            let rowID = isUpgrade ? "lxyy-4k" : "anime-" + item.url
            if isUpgrade { seenAnime4K.insert(rowID) }
            let label = (item.width ?? 0) >= 3840 ? "4K"
                : item.name.contains("4K") ? "1080P" : item.name
            rows.append(RouteRow(
                id: rowID,
                routeName: item.routeName.isEmpty ? "动漫共和国" : item.routeName,
                label: label,
                sizeText: session.routeSizeText[rowID] ?? "计算中",
                state: session.failedQualityIds.contains(item.id) ? "failed" : "available",
                isCurrent: session.selectedQuality?.url == item.url,
                option: nil))
        }
        for entry in [("lxyy-4k", "洛雪")] {
            if seenAnime4K.contains(entry.0) { continue }
            let state = session.animeRouteStates[entry.0] ?? "loading"
            rows.append(RouteRow(
                id: entry.0, routeName: entry.1, label: "4K",
                sizeText: "—", state: state, isCurrent: false, option: nil))
        }
        // 4K 线排前面，官方档随后。
        rows.sort { a, b in
            let rank: (RouteRow) -> Int = { $0.label == "4K" ? 0 : 1 }
            return rank(a) < rank(b)
        }
        return VStack(spacing: 12) {
            Text("选线")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(AnimerepTokens.accent)
            if rows.isEmpty {
                Text("正在获取线路…")
                    .font(.system(size: 15))
                    .foregroundColor(Color.white.opacity(0.75))
                    .padding(.vertical, 10)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(rows) { row in
                            routeRowView(row) {
                                guard let item = session.resolved.first(where: {
                                    ("anime-" + $0.url) == row.id
                                        || ($0.routeName == "洛雪" && row.id == "lxyy-4k")
                                }) else { return }
                                openPanel = nil
                                Task { await session.switchQuality(item) }
                            }
                        }
                    }
                }
                .frame(maxHeight: 420)
            }
        }
        .padding(14)
        .frame(minWidth: 300, maxWidth: 420)
        .glassCard(cornerRadius: 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .onAppear { session.fetchAllRouteSizes() }
    }

    private func centerPanel(
        title: String, options: [String], currentIndex: Int,
        onPick: @escaping (Int) -> Void
    ) -> some View {
        VStack(spacing: 12) {
            Text(title)
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(AnimerepTokens.accent)
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 88), spacing: 10)], spacing: 10
            ) {
                ForEach(options.indices, id: \.self) { index in
                    Button {
                        onPick(index)
                    } label: {
                        Text(options[index])
                            .font(.system(size: 15))
                            .foregroundColor(
                                index == currentIndex ? AnimerepTokens.accent : Color.white.opacity(0.92))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(Color.white.opacity(0.12))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(
                                        index == currentIndex ? AnimerepTokens.accent : Color.clear,
                                        lineWidth: 1.5)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .frame(minWidth: 300, maxWidth: 420)
        .glassCard(cornerRadius: 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    /// 3.5 秒无操作自动藏条（面板开着时不藏，关面板后重新计时）。
    private func resetHideBarsTimer() {
        hideBarsTask?.cancel()
        guard isLandscape, !locked, player.isPlaying else { return }
        hideBarsTask = Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if !Task.isCancelled {
                await MainActor.run {
                    if openPanel == nil {
                        barsVisible = false
                    }
                }
            }
        }
    }

    // MARK: - 更多（收藏 / 下载）

    /// 更多 → 收藏：未登录先弹登录；成功/失败都不给提示（收藏态按服务端刷新）。
    private func toggleCollect() async {
        guard api.isLoggedIn else {
            showLogin = true
            return
        }
        do {
            _ = try await api.toggleCollect(vid: session.video.id)
        } catch {
        }
    }

    /// 更多 → 下载本集：用已解析出的直链；已下载、流媒体不支持下载时直接返回，不给提示。
    private func downloadCurrentPart() async {
        guard let item = session.selectedQuality else { return }
        if downloads.isDownloaded(vid: session.video.id, part: session.currentPart) {
            return
        }
        guard item.type == "mp4", let url = URL(string: item.url) else {
            return
        }
        downloads.download(
            video: session.video, part: session.currentPart, play: session.group?.play ?? "",
            quality: item.name, url: url)
    }
}

/// 横屏功能面板：选集 / 清晰度 / 倍速 / 比例。
private enum PlayerPanel: Hashable {
    case parts
    case quality
    case rate
    case ratio
}

extension Double {
    /// 倍速显示：1.0 → "1"，1.25 → "1.25"（去掉无意义的尾零）。
    var clean: String {
        if self == Double(Int(self)) {
            return String(Int(self))
        }
        return String(format: "%g", self)
    }
}
