import SwiftUI

/// 播放器：WKWebView 加载内置 HTML5 播放页（player.html，<video> 原生 controls）。
/// 解析链路不变（PlayResolver），只换呈现层；画质切换走 JS 换 src 并保留进度。
struct PlayerView: View {
    let video: Video
    let detail: VideoDetail?
    let group: PlayGroup
    let part: String

    @Environment(\.dismiss) private var dismiss
    @StateObject private var api = APIClient.shared
    @StateObject private var webPlayer = WebPlayerController()

    @State private var resolved: [ResolvedURL] = []
    @State private var selectedQuality: ResolvedURL?
    @State private var preferredQualityName: String?
    @State private var currentPart: String
    @State private var isResolving = true
    @State private var errorMessage: String?
    @State private var reportTimer: Timer?

    // 横屏：播放页自定义控制条的接线与状态。
    @State private var isLandscape = false
    @State private var showShare = false
    @State private var showMore = false
    @State private var showLogin = false
    @State private var playerToast: String?
    @State private var toastTask: Task<Void, Never>?
    @State private var qualityById: [String: ResolvedURL] = [:]
    @State private var danmuFetchedWindows: Set<Int> = []
    @StateObject private var downloads = DownloadStore.shared

    init(video: Video, detail: VideoDetail?, group: PlayGroup, part: String) {
        self.video = video
        self.detail = detail
        self.group = group
        self.part = part
        self._currentPart = State(initialValue: part)
    }

    var body: some View {
        GeometryReader { proxy in
            NavigationStack {
                VStack(spacing: 0) {
                    playerArea
                    // 横屏全屏播：只留播放页（自定义控制条在页内），分集栏与导航栏都藏掉。
                    if !isLandscape {
                        episodeBar
                    }
                }
                .navigationTitle("\(video.name) \(currentPart)")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(isLandscape ? .hidden : .visible, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                    }
                }
                .task { await loadPart(currentPart) }
                .onDisappear {
                    Task { await reportProgress(final: true) }
                }
                .onAppear {
                    isLandscape = proxy.size.width > proxy.size.height
                    webPlayer.onError = { message in
                        errorMessage = message
                    }
                    webPlayer.onBack = { dismiss() }
                    webPlayer.onShare = { showShare = true }
                    webPlayer.onMore = { showMore = true }
                    webPlayer.onNext = { Task { await playNextPart() } }
                    webPlayer.onSelectPart = { part in Task { await loadPart(part) } }
                    webPlayer.onSelectQuality = { id in Task { await switchQuality(byId: id) } }
                    webPlayer.onNeedDanmu = { start, end, completion in
                        Task { await fetchDanmuWindow(start: start, end: end, completion: completion) }
                    }
                }
                .onChange(of: proxy.size) { size in
                    isLandscape = size.width > size.height
                }
                .sheet(isPresented: $showShare) {
                    ShareSheet(activityItems: ["\(video.name) - \(currentPart) - 动漫共和国"])
                }
                .sheet(isPresented: $showLogin) {
                    LoginView()
                }
                .confirmationDialog("更多", isPresented: $showMore, titleVisibility: .hidden) {
                    Button("收藏") { Task { await toggleCollect() } }
                    Button("下载本集") { Task { await downloadCurrentPart() } }
                    Button("复制标题") {
                        UIPasteboard.general.string = "\(video.name) - \(currentPart)"
                        showPlayerToast("已复制标题")
                    }
                    Button("取消", role: .cancel) {}
                }
                .overlay(alignment: .bottom) {
                    if let playerToast {
                        Text(playerToast)
                            .font(.animerepBody(size: AnimerepTokens.size14))
                            .foregroundColor(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(Color.black.opacity(0.8), in: Capsule())
                            .padding(.bottom, isLandscape ? 96 : 24)
                    }
                }
            }
            .statusBar(hidden: isLandscape)
        }
    }

    /// 下一集：分集列表里当前集的后一个；没有时不切（播放页会把下一集按钮置灰）。
    private var nextPart: String? {
        guard let index = group.part.firstIndex(of: currentPart),
            index + 1 < group.part.count
        else { return nil }
        return group.part[index + 1]
    }

    private func playNextPart() async {
        guard let next = nextPart else { return }
        await loadPart(next)
    }

    private var playerArea: some View {
        ZStack {
            Color.black
            WebPlayerView(controller: webPlayer)
                .opacity(isResolving || errorMessage != nil ? 0 : 1)
            if isResolving {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white)
            } else if let errorMessage {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                    Button("重试") {
                        Task { await loadPart(currentPart) }
                    }
                    .fontWeight(.semibold)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .glassButton()
                }
            }
        }
        .frame(
            maxWidth: .infinity,
            maxHeight: isLandscape ? .infinity : nil
        )
        .aspectRatio(isLandscape ? nil : 16.0 / 9.0, contentMode: .fit)
        .background(Color.black)
        .ignoresSafeArea(edges: isLandscape ? .all : [])
    }

    private var episodeBar: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(group.play_zh ?? group.play)
                    .font(.headline)
                Spacer()
                // 画质菜单：全部解析出的清晰度；只有一个时也只显示当前这一个，不编假数据。
                if !resolved.isEmpty {
                    Menu {
                        ForEach(resolved) { item in
                            Button {
                                Task { await switchQuality(item) }
                            } label: {
                                if selectedQuality?.id == item.id {
                                    Label(item.displayName, systemImage: "checkmark")
                                } else {
                                    Text(item.displayName)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "gearshape")
                            Text(selectedQuality?.name ?? "画质")
                                .lineLimit(1)
                        }
                        .font(.caption)
                        .fontWeight(.semibold)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .glassPill()
                    }
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(group.part, id: \.self) { item in
                        Button {
                            guard item != currentPart else { return }
                            Task { await loadPart(item) }
                        } label: {
                            Text(item)
                                .font(.subheadline)
                                .fontWeight(item == currentPart ? .semibold : .regular)
                                .foregroundColor(item == currentPart ? .white : .primary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .glassChipTinted(
                                    item == currentPart
                                        ? Color.accentColor : Color(white: 0.12))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding()
        .glassCard()
        .padding()
    }

    private func loadPart(_ part: String) async {
        // 切集前把旧集进度上报一次（30 秒定时 + 退出上报之外，切集也落一条）。
        if !resolved.isEmpty {
            await reportProgress(final: false)
        }
        webPlayer.pause()
        resolved = []
        selectedQuality = nil
        errorMessage = nil
        isResolving = true
        currentPart = part
        danmuFetchedWindows = []
        do {
            // 离线优先：已下载的本集直接播本地文件。
            if let local = DownloadStore.shared.localFile(vid: video.id, part: part) {
                let item = ResolvedURL(
                    url: local.absoluteString, name: "本地下载", type: "mp4",
                    bitrate: nil, width: nil, height: nil)
                resolved = [item]
                selectedQuality = item
                syncPlayerChrome(urls: [item], chosen: item)
                webPlayer.load(url: local.absoluteString, startTime: 0)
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
            // 记住上次选的清晰度名，换集后同名优先，否则播第一个。
            let chosen = preferredQualityName.flatMap { name in urls.first { $0.name == name } } ?? first
            selectedQuality = chosen
            syncPlayerChrome(urls: urls, chosen: chosen)
            webPlayer.load(url: chosen.url, startTime: 0)
            startProgressReporting()
            saveLocalHistory()
        } catch {
            errorMessage = error.localizedDescription
        }
        isResolving = false
    }

    /// 把当前集的信息推给播放页：横屏标题、分集列表、清晰度列表、下一集有无。
    private func syncPlayerChrome(urls: [ResolvedURL], chosen: ResolvedURL) {
        qualityById = Dictionary(uniqueKeysWithValues: urls.map { ($0.id.uuidString, $0) })
        webPlayer.setTitle("\(video.name) - \(currentPart)")
        webPlayer.setParts(group.part, current: currentPart)
        webPlayer.setQualities(
            urls.map { (id: $0.id.uuidString, name: $0.name) },
            currentId: chosen.id.uuidString)
        webPlayer.setHasNext(nextPart != nil)
    }

    /// 切换画质：先取当前进度，再换 src，进度保留。
    private func switchQuality(_ item: ResolvedURL) async {
        guard selectedQuality?.id != item.id else { return }
        let position = await currentTimeSeconds()
        preferredQualityName = item.name
        selectedQuality = item
        webPlayer.setQualities(
            resolved.map { (id: $0.id.uuidString, name: $0.name) },
            currentId: item.id.uuidString)
        webPlayer.load(url: item.url, startTime: position)
    }

    /// 横屏清晰度面板点选：按 id 找回 ResolvedURL 再切。
    private func switchQuality(byId id: String) async {
        guard let item = qualityById[id] else { return }
        await switchQuality(item)
    }

    /// 弹幕窗口拉取：播放页播到接近已拉窗口末尾时会要下一段 600 秒；同一窗口只拉一次，
    /// 失败静默（弹幕是点缀，拉不到不打断播放、不弹错）。
    private func fetchDanmuWindow(
        start: Int, end: Int, completion: @escaping ([DanmuItem]) -> Void
    ) async {
        guard !danmuFetchedWindows.contains(start) else {
            completion([])
            return
        }
        danmuFetchedWindows.insert(start)
        do {
            let data = try await api.danmuList(
                vid: video.id, play: group.play, part: currentPart,
                startTimePoint: start, endTimePoint: end)
            completion(data.items)
        } catch {
            completion([])
        }
    }

    /// 更多 → 收藏：未登录先弹登录；成功显示服务端原样 message。
    private func toggleCollect() async {
        guard api.isLoggedIn else {
            showLogin = true
            return
        }
        do {
            let message = try await api.toggleCollect(vid: video.id)
            showPlayerToast(message)
        } catch {
            showPlayerToast(error.localizedDescription)
        }
    }

    /// 更多 → 下载本集：用已解析出的直链；已下载提示，已是流媒体如实提示。
    private func downloadCurrentPart() async {
        guard let item = selectedQuality else { return }
        if downloads.isDownloaded(vid: video.id, part: currentPart) {
            showPlayerToast("本集已下载")
            return
        }
        guard item.type == "mp4", let url = URL(string: item.url) else {
            showPlayerToast("该清晰度为流媒体，暂不支持离线下载")
            return
        }
        downloads.download(
            video: video, part: currentPart, play: group.play, quality: item.name, url: url)
        showPlayerToast("开始下载")
    }

    private func showPlayerToast(_ message: String) {
        playerToast = message
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled {
                playerToast = nil
            }
        }
    }

    private func currentTimeSeconds() async -> Double {
        await withCheckedContinuation { continuation in
            webPlayer.currentTime { seconds in
                continuation.resume(returning: seconds)
            }
        }
    }

    private func startProgressReporting() {
        stopProgressReporting()
        let timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            Task { await reportProgress(final: false) }
        }
        reportTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopProgressReporting() {
        reportTimer?.invalidate()
        reportTimer = nil
    }

    private func reportProgress(final: Bool) async {
        let seconds = Int(await currentTimeSeconds())
        if final { stopProgressReporting() }
        guard seconds > 0 else { return }
        await api.reportHistory(
            vid: video.id, play: group.play, part: currentPart, timePoint: seconds)
    }

    private func saveLocalHistory() {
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
}
