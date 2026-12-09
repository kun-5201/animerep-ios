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
    @Published var isResolving = false
    @Published var errorMessage: String?
    /// 进过一次播放（点播/历史续播/切集）后为 true：内嵌播放器据此从
    /// 封面待播态切到播放态，之后不再回封面。
    @Published var hasStarted = false
    @Published var danmuEnabled = true
    @Published var playbackRate: Double = 1.0
    @Published var videoRatio: PlayerRatio = .auto
    /// 提示（自动降清晰度、收藏/下载结果），2 秒自清；两个播放器视图共用。
    @Published var toastMessage: String?

    var preferredQualityName: String?
    var failedQualityIds: Set<UUID> = []
    /// 起播位置只用一次（首次 loadPart 时消费掉）：切集 / 重试 / 换画质
    /// 都从当前进度走，不再回跳到历史那个时间点。
    var pendingStartTime: Double = 0
    var danmuPool: [DanmuItem] = []
    var danmuFetchedWindows: Set<Int> = []
    var danmuFetchedUntil = 0

    private var reportTimer: Timer?
    private var toastTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    init(video: Video) {
        self.video = video
        // 播放器报错 → 自动降清晰度重试（原来是 PlayerView 的 onChange）。
        player.$errorMessage
            .compactMap { $0 }
            .sink { [weak self] _ in self?.handlePlaybackError() }
            .store(in: &cancellables)
    }

    // MARK: - 点播 / 切集

    /// 点播：定好播放源与集数再加载（详情页剧集方块、历史续播、
    /// MineView 下载播放都走这里）。
    func play(group: PlayGroup, part: String, startTime: Double = 0) async {
        self.group = group
        pendingStartTime = startTime
        await loadPart(part)
    }

    func loadPart(_ part: String) async {
        guard let group else { return }
        // 切集前把旧集进度上报一次（30 秒定时 + 退出上报之外，切集也落一条）。
        if !resolved.isEmpty {
            await reportProgress(final: false)
        }
        // 起播位置只消费一次：历史续播的第一集从该时间点起播，
        // 之后切集 / 重试 / 换画质都从头或从当前进度走。
        let resumeFrom = pendingStartTime
        pendingStartTime = 0
        hasStarted = true
        player.pause()
        resolved = []
        selectedQuality = nil
        failedQualityIds = []
        errorMessage = nil
        isResolving = true
        currentPart = part
        danmuPool = []
        danmuFetchedWindows = []
        danmuFetchedUntil = 0
        danmuEngine.reset()
        do {
            // 离线优先：已下载的本集直接播本地文件。
            if let local = downloads.localFile(vid: video.id, part: part) {
                let item = ResolvedURL(
                    url: local.absoluteString, name: "本地下载", type: "mp4",
                    bitrate: nil, width: nil, height: nil)
                resolved = [item]
                selectedQuality = item
                player.load(url: local, startTime: resumeFrom)
                startProgressReporting()
                saveLocalHistory()
                isResolving = false
                return
            }
            let sources = try await api.playSource(vid: video.id, play: group.play, part: part)
            guard let source = sources.first else {
                throw APIError.server(code: 400404, message: "查询无果")
            }
            let urls = try await PlayResolver.resolve(source: source)
            guard let first = urls.first else {
                throw APIError.server(code: 400404, message: "未找到播放地址")
            }
            resolved = urls
            // 默认清晰度：上次手动选的同名优先（没失败过才用）；否则优先 H.264，
            // 再否则优先非 4K（VLC 能软解 hev1 的 4K，但更耗电，默认先给 1080P，
            // 4K 在画质菜单里可选、能播）；最后才用解析顺序第一条。
            let chosen: ResolvedURL
            if let name = preferredQualityName,
               let match = urls.first(where: { $0.name == name }),
               !failedQualityIds.contains(match.id) {
                chosen = match
            } else {
                chosen = bestQuality(from: urls) ?? first
            }
            selectedQuality = chosen
            player.load(urlString: chosen.url, startTime: resumeFrom)
            startProgressReporting()
            saveLocalHistory()
            // 弹幕：先拉 0–600 秒窗口，播到接近末尾时再拉下一段（tick 里判断）。
            danmuFetchedUntil = 600
            await fetchDanmuWindow(start: 0, end: 600)
        } catch {
            errorMessage = error.localizedDescription
        }
        isResolving = false
    }

    /// 切换画质：先取当前进度，再换源，进度保留。
    func switchQuality(_ item: ResolvedURL) async {
        guard selectedQuality?.id != item.id else { return }
        let position = player.currentTime
        preferredQualityName = item.name
        selectedQuality = item
        player.load(urlString: item.url, startTime: position)
    }

    /// 下一集：分集列表里当前集的后一个；没有时不切（横屏下一集按钮置灰）。
    var nextPart: String? {
        guard let group, let index = group.part.firstIndex(of: currentPart),
              index + 1 < group.part.count
        else { return nil }
        return group.part[index + 1]
    }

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
        if let avc = urls.first(where: { $0.isAVC }) { return avc }
        if let non4K = urls.first(where: {
            !$0.name.localizedCaseInsensitiveContains("4K") && !$0.isHEVC
        }) { return non4K }
        if let nonHEVC = urls.first(where: { !$0.isHEVC }) { return nonHEVC }
        return urls.first
    }

    /// 播放失败自动降清晰度：当前清晰度记失败，自动试下一条未失败的；
    /// 都失败才留报错页（不再只显示一个“重试”）。
    private func handlePlaybackError() {
        guard let current = selectedQuality,
              !failedQualityIds.contains(current.id),
              !resolved.isEmpty
        else { return }
        failedQualityIds.insert(current.id)
        if preferredQualityName == current.name { preferredQualityName = nil }
        let remaining = resolved.filter { !failedQualityIds.contains($0.id) }
        guard let next = bestQuality(from: remaining) else { return }
        showToast("当前清晰度无法播放，已切换到\(next.name)")
        Task { await switchQuality(next) }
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
        let seconds = Int(player.currentTime)
        if final { stopProgressReporting() }
        guard seconds > 0, let group else { return }
        await api.reportHistory(
            vid: video.id, play: group.play, part: currentPart, timePoint: seconds)
    }

    private func saveLocalHistory() {
        guard let group else { return }
        LocalHistoryStore.save(LocalHistoryItem(
            vid: video.id,
            name: video.name,
            pic: video.pic,
            play: group.play,
            part: currentPart,
            timePoint: 0,
            updatedAt: Date()
        ))
    }

    /// 停播：离开详情页/关掉下载播放时调——暂停 + 最后上报一次进度。
    func stop() {
        Task { await reportProgress(final: true) }
        stopProgressReporting()
        player.pause()
    }

    func showToast(_ message: String) {
        toastMessage = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled {
                await MainActor.run { self?.toastMessage = nil }
            }
        }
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
            .confirmationDialog("更多", isPresented: $showMore, titleVisibility: .hidden) {
                Button("收藏") { Task { await toggleCollect() } }
                Button("下载本集") { Task { await downloadCurrentPart() } }
                Button("复制标题") {
                    UIPasteboard.general.string = "\(session.video.name) - \(session.currentPart)"
                    session.showToast("已复制标题")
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
            // 提示 toast：画面底部（全屏时留出底部控制条的高度），不挡手势。
            if let toast = session.toastMessage {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.animerepBody(size: AnimerepTokens.size14))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.8), in: Capsule())
                        .padding(.bottom, isLandscape ? 96 : 24)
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
    /// 进度条 + 画中画 + 投屏 + 全屏。画质与选集在全屏的面板里。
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
                // 28×28、12pt：箭头与 15pt 标题的字形同高（字形实测约
                // 16px 高，箭头 12pt 与之同高），垂直中心与标题字形中心
                // 对齐；按钮 frame 保持 28，点按区不动。
                VStack {
                    HStack(spacing: 4) {
                        Button {
                            onClose?()
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 28, height: 28)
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
            return AnyView(
                centerPanel(
                    title: "清晰度",
                    options: session.resolved.map(\.name),
                    currentIndex: session.resolved.firstIndex { $0.id == session.selectedQuality?.id } ?? 0
                ) { index in
                    openPanel = nil
                    Task { await session.switchQuality(session.resolved[index]) }
                }
            )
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

    /// 更多 → 收藏：未登录先弹登录；成功显示服务端原样 message。
    private func toggleCollect() async {
        guard api.isLoggedIn else {
            showLogin = true
            return
        }
        do {
            let message = try await api.toggleCollect(vid: session.video.id)
            session.showToast(message)
        } catch {
            session.showToast(error.localizedDescription)
        }
    }

    /// 更多 → 下载本集：用已解析出的直链；已下载提示，已是流媒体如实提示。
    private func downloadCurrentPart() async {
        guard let item = session.selectedQuality else { return }
        if downloads.isDownloaded(vid: session.video.id, part: session.currentPart) {
            session.showToast("本集已下载")
            return
        }
        guard item.type == "mp4", let url = URL(string: item.url) else {
            session.showToast("该清晰度为流媒体，暂不支持离线下载")
            return
        }
        downloads.download(
            video: session.video, part: session.currentPart, play: session.group?.play ?? "",
            quality: item.name, url: url)
        session.showToast("开始下载")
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
