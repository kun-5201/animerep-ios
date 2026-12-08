import SwiftUI

/// 详情页：按用户发的原版详情页截图改版，设计语言按 lizikun 的 token 来
/// （字号/圆角级数、唯一 accent 红 #EA3E3C、serif 大标题；深色页用同一套
/// token 的深色映射）。页面结构按原版截图：大居中海报 + 中央播放按钮、
/// 简介/评论 tab、标题 + 红色评分、元信息、反馈/下载/收藏/分享、
/// 剧集数字方块、热门推荐、底部发送弹幕条。
/// 没有 VIP 横幅（用户 2026-12-08 10:15 定：详情页里不要这个窗口）。
/// 状态栏用系统自带的，不画假的时间/信号/电池。
struct DetailView: View {
    let video: Video
    // v1.0.4：从历史记录点进来时带的参数——默认选中历史记的那一集
    //（initialPart / initialPlay），autoPlay 时进页就从 resumeTime 处续播。
    // 平常入口（首页/搜索/推荐）四个参数全是默认值，行为不变。
    let initialPart: String? = nil
    let initialPlay: String? = nil
    let resumeTime: Double = 0
    let autoPlay: Bool = false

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
    }

    @StateObject private var api = APIClient.shared
    @StateObject private var downloads = DownloadStore.shared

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
    @State private var showFullContent = false
    @State private var recommendations: [Video] = []
    @State private var selectedPlay: PlaySelection?
    @State private var showFeedback = false
    @State private var showLogin = false
    @State private var showShare = false
    @State private var danmuText = ""
    @State private var toast: String?
    @State private var toastTask: Task<Void, Never>?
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
        ZStack(alignment: .bottom) {
            bg.ignoresSafeArea()
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        posterSection
                        tabRow
                        if selectedTab == 0 {
                            introSection
                        } else {
                            commentsSection
                        }
                    }
                    .padding(.bottom, 16)
                }
                danmuBar
            }
            if let toast {
                Text(toast)
                    .font(.animerepBody(size: AnimerepTokens.size14))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.8), in: Capsule())
                    .padding(.bottom, 72)
            }
        }
        .preferredColorScheme(.dark)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(bg, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .task { await loadDetail() }
        .fullScreenCover(item: $selectedPlay) { selection in
            PlayerView(
                video: video,
                detail: detail,
                group: selection.group,
                part: selection.part,
                startTime: selection.startTime
            )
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
        .onChange(of: downloads.lastError) { error in
            if let error { showToast(error) }
        }
    }

    // MARK: - 海报 + 播放按钮

    private var posterSection: some View {
        HStack {
            Spacer()
            ZStack(alignment: .center) {
                CoverImage(urlString: video.pic, aspect: 3.0 / 4.0)
                    .frame(width: 220)
                    .clipShape(RoundedRectangle(cornerRadius: AnimerepTokens.radius20))
                    .shadow(color: .black.opacity(0.5), radius: 16, x: 0, y: 8)
                Button {
                    playSelected()
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 64, height: 64)
                        .glassAccentCircle()
                        .shadow(color: accent.opacity(0.5), radius: 12, x: 0, y: 4)
                }
                .buttonStyle(.plain)
                .disabled(currentGroup == nil)
            }
            Spacer()
        }
        .padding(.top, 8)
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
            if let content = detail?.content, !content.isEmpty {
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
                ErrorBanner(message: errorMessage)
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
        return Group {
            if !items.isEmpty {
                Text(items.joined(separator: " / "))
                    .font(.animerepBody(size: AnimerepTokens.size14))
                    .foregroundColor(text2)
                    .lineLimit(2)
                    .padding(.horizontal)
            }
        }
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
                if let continu = detail?.continu, !continu.isEmpty {
                    Text(continu)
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
                Text("暂无评论")
                    .font(.animerepBody(size: AnimerepTokens.size14))
                    .foregroundColor(text2)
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
                if let pic = comment.pic_url, let url = URL(string: pic) {
                    AsyncImage(url: url) { phase in
                        if case .success(let image) = phase {
                            image.resizable().scaledToFill()
                        } else {
                            Image(systemName: "person.crop.circle.fill")
                                .foregroundColor(text3)
                        }
                    }
                } else {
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

    private func playSelected(startTime: Double = 0) {
        guard let group = currentGroup, let part = currentPart else { return }
        selectedPart = part
        selectedPlay = PlaySelection(group: group, part: part, startTime: startTime)
    }

    private func toggleCollect() async {
        guard api.isLoggedIn else {
            showLogin = true
            return
        }
        isCollecting = true
        do {
            let message = try await api.toggleCollect(vid: video.id)
            showToast(message)
            // 重新拉详情，拿服务端真实的 iscollect 状态。
            if let data = try? await api.videoDetail(id: video.id) {
                detail = data
            }
        } catch {
            showToast(error.localizedDescription)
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
                showToast("查询无果")
                return
            }
            let urls = try await PlayResolver.resolve(source: source)
            // 只下 MP4 直链；HLS 是流媒体分片，不做离线下载，如实提示。
            guard let target = urls.first(where: { $0.type == "mp4" }),
                let url = URL(string: target.url)
            else {
                showToast("该清晰度为流媒体，暂不支持离线下载")
                return
            }
            downloads.download(video: video, part: part, play: group.play, quality: target.name, url: url)
        } catch {
            showToast(error.localizedDescription)
        }
    }

    private func loadComments(page: Int) async {
        commentsLoading = true
        do {
            let data = try await api.comments(vid: video.id, limit: 20, page: page)
            if page == 1 {
                comments = data.items
            } else {
                comments.append(contentsOf: data.items)
            }
            commentTotal = data.total
            commentPage = page
            commentsLoaded = true
        } catch {
            if page == 1 {
                comments = []
            }
            showToast(error.localizedDescription)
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
            // 详情页没有正在播的位置，time_point 传 0。
            let message = try await api.sendDanmu(
                vid: video.id, play: group.play, part: part, content: content, timePoint: 0)
            danmuText = ""
            showToast(message)
        } catch {
            showToast(error.localizedDescription)
        }
    }

    private func showToast(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled {
                toast = nil
            }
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

struct PlaySelection: Identifiable {
    let id = UUID()
    let group: PlayGroup
    let part: String
    /// 起播位置（秒）：历史续播用；平常点播为 0，从头播。
    let startTime: Double

    init(group: PlayGroup, part: String, startTime: Double = 0) {
        self.group = group
        self.part = part
        self.startTime = startTime
    }
}
