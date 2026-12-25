import Combine
import SwiftUI

/// 详情页：按用户发的原版详情页截图改版，设计语言按 lizikun 的 token 来
/// （字号/圆角级数、唯一 accent 红 #EA3E3C、serif 大标题；深色页用同一套
/// token 的深色映射）。页面结构按原版：顶部内嵌播放器（v1.0.5 起，
/// 原来是海报 + 中央播放按钮、点播跳单独全屏页）、简介/评论 tab、
/// 标题 + 红色评分、元信息、反馈/下载/收藏/分享、剧集数字方块、
/// 热门推荐、底部发送弹幕条。
/// 没有 VIP 横幅（用户 2026-12-08 10:15 定：详情页里不要这个窗口）。
/// 状态栏用系统自带的，不画假的时间/信号/电池。
struct DetailView: View {
    let video: Video
    // v1.0.4：从历史记录点进来时带的参数——默认选中历史记的那一集
    //（initialPart / initialPlay），autoPlay 时进页就从 resumeTime 处续播。
    // 平常入口（首页/搜索/推荐）四个参数全是默认值，行为不变。
    let initialPart: String?
    let initialPlay: String?
    let resumeTime: Double
    let autoPlay: Bool

    // 显式 init：结构体带默认值属性的 memberwise init 在跨文件调用时
    // 不可靠（CI 曾报 extra arguments），这里写死四个历史参数，
    // 平常入口 DetailView(video:) 行为不变。
    init(
        video: Video,
        initialPart: String? = nil,
        initialPlay: String? = nil,
        resumeTime: Double = 0,
        autoPlay: Bool = false
    ) {
        self.video = video
        self.initialPart = initialPart
        self.initialPlay = initialPlay
        self.resumeTime = resumeTime
        self.autoPlay = autoPlay
        self._playerSession = StateObject(wrappedValue: PlayerSession(video: video))
    }

    @StateObject private var api = APIClient.shared
    @StateObject private var downloads = DownloadStore.shared
    /// v1.0.5：内嵌播放器与全屏播放器共用的播放会话（同一个 VLCPlayer、
    /// 同一份解析结果），全屏进出不重建、不重新解析、不丢进度。
    @StateObject private var playerSession: PlayerSession
    /// 全屏状态（原版 isFullScreenProvider 的做法：全屏是一个状态，
    /// 不是跳新页面；同一个播放器留在详情页里，只是尺寸 + 方向变了）。
    @State private var isPlayerFullscreen = false

    @State private var detail: VideoDetail?
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var selectedGroup: PlayGroup?
    @State private var selectedPart: String?
    @State private var selectedTab = 0 // 0 简介，1 评论
    @State private var comments: [CommentItem] = []
    @State private var commentTotal = 0
    @State private var commentPage = 1
    @State private var commentsLoading = false
    @State private var commentsLoaded = false
    @State private var commentsFailed = false
    @State private var showFullContent = false
    @State private var recommendations: [Video] = []
    /// 起播前估算的资源大小文字（v1.0.32）：后台解析默认线路估算；
    /// 起播后显示会话里当前在播资源的大小，拿不到显示“—”。
    @State private var prePlaySizeText: String?
    @State private var showFeedback = false
    @State private var showLogin = false
    @State private var showShare = false
    @State private var danmuText = ""
    @State private var isCollecting = false

    private let bg = AnimerepTokens.darkBackground
    private let card = AnimerepTokens.darkCard
    private let text = AnimerepTokens.darkText
    private let text2 = AnimerepTokens.darkText2
    private let text3 = AnimerepTokens.darkText3
    private let accent = AnimerepTokens.accent

    private var groups: [PlayGroup] { detail?.parts ?? [] }

    private var currentGroup: PlayGroup? {
        selectedGroup ?? groups.first
    }

    private var currentPart: String? {
        selectedPart ?? currentGroup?.part.first
    }

    /// 评分：详情接口只有 stars（1–5 的整数）；原版截图里同一位置显示 10.0，
    /// 5 星对应 10.0，所以按 stars × 2 显示为 10 分制一位小数（仙逆 stars=4 → 8.0）。
    private var scoreText: String? {
        guard let stars = detail?.stars else { return nil }
        return String(format: "%.1f", Double(stars) * 2)
    }

    private var isCollected: Bool {
        detail?.iscollect == 1
    }

    var body: some View {
        GeometryReader { screen in
            let size = screen.size
            // v1.0.10：播放器帧由 PlayerView 自己按窗口坐标算（全屏 =
            // 当前真窗口；内嵌 = 本内容区顶部 16:9），这里只传内容区的
            // 窗口原点。
            let globalOrigin = screen.frame(in: .global).origin
            ZStack(alignment: .bottom) {
                bg.ignoresSafeArea()
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            // 内嵌播放器固定在页面顶部（不再随 ScrollView 滚动）：
                            // 全屏是同一播放器的状态切换，画面不换容器，
                            // 播放器必须一直挂在同一个位置。
                            Color.clear.frame(height: size.width * 9 / 16)
                            tabRow
                            if selectedTab == 0 {
                                introSection
                            } else {
                                commentsSection
                            }
                        }
                        .padding(.bottom, 16)
                    }
                    if !isPlayerFullscreen {
                        danmuBar
                    }
                }
                // 唯一的播放器：一直挂在这里；全屏只是状态 + 真转方向，
                // 不建新页面、不重新接 drawable、不重建播放器。
                // v1.0.8：真转方向（OrientationLock），v1.0.6/v1.0.7 的软件
                // 旋转已删——它没真正盖满屏，详情页的剧集方块会从旁边漏出来
                // （用户 06:32 截图）。
                // v1.0.10：帧由 PlayerView 按窗口坐标自己算（见上）。
                PlayerView(
                    session: playerSession,
                    isFullscreen: isPlayerFullscreen,
                    screenSize: size,
                    hostGlobalOrigin: globalOrigin,
                    safeAreaInsets: screen.safeAreaInsets,
                    onPlayTapped: { playSelected() },
                    onRequestFullscreen: { enterFullscreen() },
                    onClose: { exitFullscreen() }
                )
                .ignoresSafeArea()
                .zIndex(isPlayerFullscreen ? 100 : 0)
            }
        }
        .preferredColorScheme(.dark)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(bg, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        // 全屏时藏导航栏 + 标签栏 + 状态栏，画面盖到屏幕边缘。
        .toolbar(isPlayerFullscreen ? .hidden : .visible, for: .navigationBar)
        .toolbar(isPlayerFullscreen ? .hidden : .visible, for: .tabBar)
        .statusBar(hidden: isPlayerFullscreen)
        .task { await loadDetail() }
        .onAppear {
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        }
        .onDisappear {
            // 离开详情页停播（暂停 + 最后上报一次进度）。
            // 全屏是同一页面的状态，不触发 onDisappear，播放不断。
            // 但左边缘右滑可能在全屏时触发导航返回（已知限制）：这时详情页
            // 走了，全屏方向锁必须复位回竖屏，别留在横屏。
            if isPlayerFullscreen {
                OrientationLock.shared.exitFullscreen()
            }
            playerSession.stop()
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            // 全屏时跟随设备物理方向翻转画面（方向锁定只锁界面旋转，
            // 不锁物理方向上报，所以锁定开着也能翻）。
            if isPlayerFullscreen {
                OrientationLock.shared.followPhysicalOrientation()
            }
        }
        .onChange(of: playerSession.currentPart) { part in
            // 全屏选集面板里切集：会话的当前集回写到详情页的选中集，
            // 剧集方块的高亮跟着走。
            if !part.isEmpty {
                selectedPart = part
            }
        }
        .sheet(isPresented: $showLogin) {
            LoginView()
        }
        .sheet(isPresented: $showFeedback) {
            FeedbackQRView()
        }
        .sheet(isPresented: $showShare) {
            ShareSheet(activityItems: ["\(video.name) - 动漫共和国"])
        }
    }

    // MARK: - 顶部播放器（v1.0.8：全屏改真转方向，按原版做法）

    /// 点按全屏：先让方向锁切横屏并按物理方向转过去，再置全屏状态
    ///（isPlayerFullscreen）——播放器尺寸跟着界面一起变，全屏盖满；
    /// 不调软件旋转，方向锁定开着也能放大（原版 setPreferredOrientations
    /// 的做法：进全屏限定横屏、出全屏恢复竖屏）。
    private func enterFullscreen() {
        OrientationLock.shared.enterFullscreen()
        withAnimation(.easeInOut(duration: 0.3)) {
            isPlayerFullscreen = true
        }
    }

    /// 全屏返回：方向锁回竖屏并转回去，取消全屏状态回内嵌竖屏，
    /// 播放不中断、进度不丢。
    private func exitFullscreen() {
        OrientationLock.shared.exitFullscreen()
        withAnimation(.easeInOut(duration: 0.3)) {
            isPlayerFullscreen = false
        }
    }

    // MARK: - 简介 / 评论 tab

    private var tabRow: some View {
        HStack(spacing: 24) {
            tabButton(title: "简介", index: 0)
            tabButton(title: "评论 \(commentTotal > 0 ? String(commentTotal) : "")", index: 1)
            Spacer()
            Button {
                selectTab(1)
            } label: {
                Image(systemName: "text.bubble")
                    .font(.system(size: 18))
                    .foregroundColor(text2)
                    .frame(width: 36, height: 36)
                    .glassIconButton()
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal)
    }

    private func tabButton(title: String, index: Int) -> some View {
        let selected = selectedTab == index
        return Button {
            selectTab(index)
        } label: {
            VStack(spacing: 6) {
                Text(title)
                    .font(.animerepBody(size: AnimerepTokens.size16, weight: selected ? .semibold : .regular))
                    .foregroundColor(selected ? text : text2)
                Rectangle()
                    .fill(selected ? accent : Color.clear)
                    .frame(height: 2)
            }
        }
        .buttonStyle(.plain)
    }

    private func selectTab(_ index: Int) {
        selectedTab = index
        if index == 1, !commentsLoaded {
            Task { await loadComments(page: 1) }
        }
    }

    // MARK: - 简介 tab

    private var introSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            titleRow
            metaRow
            actionRow
            episodeSection
            // 简介可能带 <p>…</p> 原始标签，渲染前剥掉（v1.0.32）。
            if let content = stripHTMLTags(detail?.content), !content.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("简介")
                        .font(.animerepDisplay(size: AnimerepTokens.size20, weight: .semibold))
                        .foregroundColor(text)
                    Text(content)
                        .font(.animerepBody(size: AnimerepTokens.size14))
                        .foregroundColor(text2)
                        .lineLimit(showFullContent ? nil : 3)
                }
                .padding(.horizontal)
            }
            recommendationsSection
            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding()
            } else if let errorMessage {
                ErrorBanner(message: errorMessage) {
                    Task { await loadDetail() }
                }
            }
        }
    }

    private var titleRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(video.name)
                .font(.animerepDisplay(size: AnimerepTokens.size25, weight: .bold))
                .foregroundColor(text)
                .lineLimit(2)
            if let score = scoreText {
                Text(score)
                    .font(.animerepDisplay(size: AnimerepTokens.size20, weight: .bold))
                    .foregroundColor(accent)
            }
            Spacer()
        }
        .padding(.horizontal)
    }

    private var metaRow: some View {
        let items = [
            detail?.year, detail?.area, detail?.type,
        ].compactMap { $0 }.filter { !$0.isEmpty }
        return VStack(alignment: .leading, spacing: 4) {
            if !items.isEmpty {
                Text(items.joined(separator: " / "))
                    .font(.animerepBody(size: AnimerepTokens.size14))
                    .foregroundColor(text2)
                    .lineLimit(2)
            }
            // 资源大小只在详情页元信息区显示（v1.0.32，用户定）：
            // 起播前默认线路估算，起播后当前在播资源，拿不到“—”。
            if detail != nil {
                Text("资源大小 \(playerSession.currentResourceSizeText ?? prePlaySizeText ?? "—")")
                    .font(.animerepBody(size: AnimerepTokens.size14))
                    .foregroundColor(text2)
            }
        }
        .padding(.horizontal)
    }

    private var actionRow: some View {
        HStack(spacing: 0) {
            actionButton(icon: "exclamationmark.bubble", label: "反馈") {
                // 点反馈直接解码群二维码跳 QQ 申请入群（不需登录）；
                // 解不出链接或没装 QQ 时弹二维码页兜底（见 FeedbackQQ.swift）。
                if !FeedbackQQ.tryOpenJoin() {
                    showFeedback = true
                }
            }
            actionButton(icon: downloadIcon, label: downloadLabel) {
                Task { await downloadCurrentPart() }
            }
            actionButton(
                icon: isCollected ? "star.fill" : "star", label: isCollected ? "已收藏" : "收藏"
            ) {
                Task { await toggleCollect() }
            }
            .disabled(isCollecting)
            actionButton(icon: "square.and.arrow.up", label: "分享") {
                showShare = true
            }
        }
        .padding(.horizontal)
    }

    private func actionButton(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 22))
                Text(label)
                    .font(.animerepBody(size: AnimerepTokens.size13))
                    .lineLimit(1)
            }
            .foregroundColor(accent)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .glassPill()
        }
        .buttonStyle(.plain)
    }

    private var downloadIcon: String {
        guard let part = currentPart else { return "arrow.down.circle" }
        if downloads.isDownloaded(vid: video.id, part: part) { return "checkmark.circle.fill" }
        return "arrow.down.circle"
    }

    private var downloadLabel: String {
        guard let part = currentPart else { return "下载" }
        if downloads.isDownloaded(vid: video.id, part: part) { return "已下载" }
        if downloads.isDownloading(vid: video.id, part: part) {
            let pct = Int(downloads.progressFor(vid: video.id, part: part) * 100)
            return "下载中 \(pct)%"
        }
        return "下载"
    }

    // MARK: - 剧集

    private var episodeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("剧集")
                    .font(.animerepDisplay(size: AnimerepTokens.size20, weight: .semibold))
                    .foregroundColor(text)
                Button("查看视频详情 >") {
                    showFullContent.toggle()
                }
                .font(.animerepBody(size: AnimerepTokens.size13))
                .foregroundColor(text2)
                .buttonStyle(.plain)
                Spacer()
                if let badge = detail?.continuBadge {
                    Text(badge)
                        .font(.animerepBody(size: AnimerepTokens.size13))
                        .foregroundColor(text2)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal)
            if groups.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(groups, id: \.play) { group in
                            let selected = currentGroup?.play == group.play
                            Button {
                                selectedGroup = group
                                selectedPart = group.part.first
                            } label: {
                                Text(group.play_zh ?? group.play)
                                    .font(.animerepBody(size: AnimerepTokens.size14, weight: selected ? .semibold : .regular))
                                    .foregroundColor(selected ? .white : text2)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .glassChipTinted(selected ? accent : card)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }
            }
            if let parts = currentGroup?.part, !parts.isEmpty {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5),
                    spacing: 8
                ) {
                    ForEach(parts, id: \.self) { part in
                        let selected = selectedPart == part || (selectedPart == nil && part == parts.first)
                        Button {
                            selectedPart = part
                            playSelected()
                        } label: {
                            Text(episodeNumber(part))
                                .font(.animerepMono(size: AnimerepTokens.size16, weight: .semibold))
                                .foregroundColor(selected ? accent : text)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .glassChipTinted(
                                    selected ? accent.opacity(0.25) : card, cornerRadius: AnimerepTokens.radius10
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: AnimerepTokens.radius10)
                                        .stroke(selected ? accent : Color.clear, lineWidth: 1.5)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    /// “第01集”→“1”；取不出数字时原样显示。
    private func episodeNumber(_ part: String) -> String {
        let digits = part.filter { $0.isNumber }
        if let number = Int(digits) {
            return String(number)
        }
        return part
    }

    // MARK: - 热门推荐

    private var recommendationsSection: some View {
        Group {
            if !recommendations.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text("热门推荐")
                        .font(.animerepDisplay(size: AnimerepTokens.size20, weight: .semibold))
                        .foregroundColor(text)
                        .padding(.horizontal)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(recommendations) { rec in
                                NavigationLink(value: rec) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        CoverImage(urlString: rec.pic, aspect: 3.0 / 4.0)
                                            .frame(width: 110)
                                            .clipShape(RoundedRectangle(cornerRadius: AnimerepTokens.radius14))
                                        Text(rec.name)
                                            .font(.animerepBody(size: AnimerepTokens.size13, weight: .medium))
                                            .foregroundColor(text)
                                            .lineLimit(1)
                                            .frame(width: 110, alignment: .leading)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal)
                    }
                }
            }
        }
    }

    // MARK: - 评论 tab

    private var commentsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            if commentsLoading, comments.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding()
            } else if comments.isEmpty {
                VStack(spacing: 10) {
                    Text(commentsFailed ? "评论加载失败" : "暂无评论")
                        .font(.animerepBody(size: AnimerepTokens.size14))
                        .foregroundColor(text2)
                    if commentsFailed {
                        Button("重试") { Task { await loadComments(page: 1) } }
                            .font(.animerepBody(size: AnimerepTokens.size14, weight: .semibold))
                            .foregroundColor(accent)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 24)
            } else {
                ForEach(comments) { comment in
                    commentRow(comment)
                    Divider()
                        .background(text3.opacity(0.25))
                        .padding(.leading, 58)
                }
                if comments.count < commentTotal {
                    Button {
                        Task { await loadComments(page: commentPage + 1) }
                    } label: {
                        Text(commentsLoading ? "加载中..." : "加载更多")
                            .font(.animerepBody(size: AnimerepTokens.size14))
                            .foregroundColor(accent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .glassPill()
                            .padding(.horizontal)
                    }
                    .buttonStyle(.plain)
                    .disabled(commentsLoading)
                }
            }
        }
    }

    private func commentRow(_ comment: CommentItem) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Color(white: 0.2)
                // v1.0.7：走图片缓存 + 降采样（36pt 头像不用解原图）。
                CachedImage(urlString: comment.pic_url, targetWidth: 36) {
                    Image(systemName: "person.crop.circle.fill")
                        .foregroundColor(text3)
                }
            }
            .frame(width: 36, height: 36)
            .clipShape(Circle())
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(comment.uname ?? "用户")
                        .font(.animerepBody(size: AnimerepTokens.size13, weight: .semibold))
                        .foregroundColor(text)
                        .lineLimit(1)
                    if comment.isvip == true {
                        Text("VIP")
                            .font(.animerepBody(size: 10, weight: .bold))
                            .foregroundColor(.yellow)
                    }
                    Spacer()
                    if let created = comment.created_at {
                        Text(String(created.prefix(10)))
                            .font(.animerepBody(size: AnimerepTokens.size12))
                            .foregroundColor(text3)
                    }
                }
                if let body = comment.comments, !body.isEmpty {
                    Text(body)
                        .font(.animerepBody(size: AnimerepTokens.size14))
                        .foregroundColor(text)
                }
                HStack(spacing: 4) {
                    Image(systemName: "hand.thumbsup")
                    Text("\(comment.hits ?? 0)")
                }
                .font(.animerepBody(size: AnimerepTokens.size12))
                .foregroundColor(text3)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
    }

    // MARK: - 底部发送弹幕条

    private var danmuBar: some View {
        HStack(spacing: 10) {
            TextField("发送弹幕...", text: $danmuText)
                .font(.animerepBody(size: AnimerepTokens.size15))
                .foregroundColor(text)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(card, in: RoundedRectangle(cornerRadius: 20))
            Button {
                Task { await sendDanmu() }
            } label: {
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 40, height: 40)
                    .glassAccentCircle()
            }
            .buttonStyle(.plain)
            .disabled(danmuText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .opacity(danmuText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.5 : 1)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(bg)
    }

    // MARK: - 行为

    private func loadDetail() async {
        isLoading = true
        errorMessage = nil
        do {
            let data = try await api.videoDetail(id: video.id)
            detail = data
            commentTotal = data.comment_total ?? 0
            // 从历史点进来：优先匹配历史记的 play 源里含那一集的组，
            // 其次任意含那一集的组；找不到（如下架）才回默认第一集。
            if let initialPart {
                let group = data.parts?.first {
                    $0.play == initialPlay && $0.part.contains(initialPart)
                } ?? data.parts?.first { $0.part.contains(initialPart) }
                if let group {
                    selectedGroup = group
                    selectedPart = initialPart
                }
            }
            if selectedGroup == nil {
                selectedGroup = data.parts?.first
            }
            if selectedPart == nil {
                selectedPart = data.parts?.first?.part.first
            }
            if autoPlay, selectedPart == initialPart, initialPart != nil {
                playSelected(startTime: resumeTime)
            } else {
                // 起播前估算资源大小（后台跑，不卡页面；自动续播时
                // 会话起播后自己会算，不重复解析）。
                refreshPrePlaySize()
            }
            await loadRecommendations()
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    /// 热门推荐：详情接口没有相关推荐字段，用同频道列表补（排除当前这部）。
    private func loadRecommendations() async {
        do {
            let data = try await api.videoList(channel: video.cid, limit: 10, page: 1)
            recommendations = data.items.filter { $0.id != video.id }
        } catch {
            recommendations = []
        }
    }

    /// 起播前资源大小估算：后台解析当前集默认线路（和点播同一套
    /// playSource + PlayResolver，默认清晰度偏好也一致：H.264 优先、
    /// 非 4K 次之），拿默认那档地址估算。失败只写日志、显示“—”，
    /// 不弹错、不挡点播；点播时照常重新解析，不复用这里的地址。
    private func refreshPrePlaySize() {
        guard let group = currentGroup, let part = currentPart else { return }
        // 已下载的本集直接用本地文件大小，不用解析。
        if let local = downloads.localFile(vid: video.id, part: part) {
            let url = local.absoluteString
            Task {
                let info = await ResourceSize.size(for: url)
                await MainActor.run { prePlaySizeText = info?.displayText }
            }
            return
        }
        let vid = video.id
        Task {
            do {
                let sources = try await api.playSource(vid: vid, play: group.play, part: part)
                guard let source = sources.first else { return }
                let urls = try await PlayResolver.resolve(source: source)
                let chosen = urls.first(where: { $0.isAVC })
                    ?? urls.first(where: {
                        !$0.name.localizedCaseInsensitiveContains("4K") && !$0.isHEVC
                    })
                    ?? urls.first(where: { !$0.isHEVC })
                    ?? urls.first
                guard let chosen else { return }
                let info = await ResourceSize.size(
                    for: chosen.url, bitrateKbps: chosen.bitrate)
                await MainActor.run {
                    // 期间切了集/已起播：不盖会话的当前大小。
                    guard currentPart == part,
                          playerSession.currentResourceSizeText == nil
                    else { return }
                    prePlaySizeText = info?.displayText
                }
            } catch {
                AppLog.log("[size] anime preplay resolve fail=\(error.localizedDescription)")
            }
        }
    }

    /// 点播：在内嵌播放器里播，停留在详情页，不跳页。
    private func playSelected(startTime: Double = 0) {
        guard let group = currentGroup, let part = currentPart else { return }
        selectedPart = part
        Task { await playerSession.play(group: group, part: part, startTime: startTime) }
    }

    private func toggleCollect() async {
        guard api.isLoggedIn else {
            showLogin = true
            return
        }
        isCollecting = true
        do {
            _ = try await api.toggleCollect(vid: video.id)
            // 重新拉详情，拿服务端真实的 iscollect 状态。
            if let data = try? await api.videoDetail(id: video.id) {
                detail = data
            }
        } catch APIError.loginExpired {
            showLogin = true
        } catch {
            AppLog.log("[detail] collect fail: \(error.localizedDescription)")
        }
        isCollecting = false
    }

    private func downloadCurrentPart() async {
        guard let group = currentGroup, let part = currentPart else { return }
        if downloads.isDownloaded(vid: video.id, part: part) {
            playSelected()
            return
        }
        do {
            let sources = try await api.playSource(vid: video.id, play: group.play, part: part)
            guard let source = sources.first else {
                return
            }
            let urls = try await PlayResolver.resolve(source: source)
            // 只下 MP4 直链；HLS 是流媒体分片，不做离线下载，如实提示。
            guard let target = urls.first(where: { $0.type == "mp4" }),
                let url = URL(string: target.url)
            else {
                return
            }
            downloads.download(video: video, part: part, play: group.play, quality: target.name, url: url)
        } catch {
        }
    }

    private func loadComments(page: Int) async {
        guard !commentsLoading else { return }
        commentsLoading = true
        do {
            let data = try await api.comments(vid: video.id, limit: 20, page: page)
            if page == 1 {
                comments = data.items
            } else {
                var seen = Set(comments.map(\.id))
                comments.append(
                    contentsOf: data.items.filter { seen.insert($0.id).inserted })
            }
            commentTotal = data.total
            commentPage = page
            commentsLoaded = true
            commentsFailed = false
        } catch {
            // 第一页失败出重试（不误报暂无评论）；翻页失败保留已显示，
            // 页码不推进，点加载更多重试同一页。
            if page == 1 {
                comments = []
                commentsFailed = true
            }
            AppLog.log("[detail] comments fail page=\(page): \(error.localizedDescription)")
        }
        commentsLoading = false
    }

    private func sendDanmu() async {
        let content = danmuText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }
        guard api.isLoggedIn else {
            showLogin = true
            return
        }
        guard let group = currentGroup, let part = currentPart else { return }
        do {
            // 内嵌播时用当前播放位置（没播时为 0）。
            let timePoint = playerSession.player.isPlaying
                ? Int(playerSession.player.currentTime) : 0
            _ = try await api.sendDanmu(
                vid: video.id, play: group.play, part: part, content: content, timePoint: timePoint)
            danmuText = ""
        } catch APIError.loginExpired {
            showLogin = true
        } catch {
            // 发送失败保留输入内容，用户可直接重试。
            AppLog.log("[detail] danmu fail: \(error.localizedDescription)")
        }
    }
}

/// 系统分享：片名 + 应用名，不编链接。
struct ShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}


