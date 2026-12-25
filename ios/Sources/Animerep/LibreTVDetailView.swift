import SwiftUI

/// 影视源详情页（个人版）：只展示 CMS 源给的信息 + 选集 + 现有 VLC 播放。
///
/// 不走动漫共和国的详情/收藏/下载/弹幕/历史接口：播放用 PlayerSession 的
/// 画质优先模式（playBestQuality），按 4K → 1080P 的梯子取片（v1.0.23 起
/// 720P 不要）；电影只有一集也能播（“播放”按钮 + 一格选集）。
/// 播放器形态与 DetailView 同一套（内嵌 PlayerView + 真转方向全屏）。
struct LibreTVDetailView: View {
    let video: LibreTVVideo
    /// 历史续播用：进页默认选中的集、续播时间点、进页自动播。
    /// 只在历史页点按本机影视历史时传；首页/搜索进详情不传（默认 nil/0/false）。
    let initialPart: String?
    let resumeTime: Double
    let autoPlay: Bool

    @StateObject private var playerSession: PlayerSession
    @State private var isPlayerFullscreen = false

    @State private var detail: LibreTVDetail?
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var selectedPart: String?
    /// 还没消费的续播时间点：起播那一刻才交给会话（loadPart 只消费一次），
    /// 解析失败时清掉，别漏到下一次手动点播里。
    @State private var pendingResumeTime: Double

    /// 电影只有一集：默认路 cateType == 20，或另一条路 typeName 含“电影”。
    /// 电影详情页只显示一个“播放”按钮，不显示“选集”标题和选集网格。
    private var isMovie: Bool {
        video.cateType == 20 || (video.typeName?.contains("电影") == true)
    }

    /// 默认路详情（provider == .juzi 时用；另一条路走上面的 detail）。
    @State private var juziDetail: JuziDetail?
    /// 手动选线：自动（按默认顺序换线）或指定某条线先试。
    @State private var juziLineChoice: JuziLineChoice = .auto
    @State private var juziResolving = false
    @State private var juziResolveError: String?
    /// 当前实际在播的线路（解析成功后显示，如“4K-3 · 4K”）。
    @State private var juziPlayingLine: String?

    private var isJuzi: Bool { video.provider == .juzi }
    private var juziEpisodes: [Int] { juziDetail?.episodes ?? [] }
    private var juziEpisodeNames: [String] {
        juziEpisodes.map { JuziSource.episodeName($0) }
    }
    /// 详情页的简介：另一条路用 vod_content；默认路用 intro/brief。
    /// 两边都可能带 <p>…</p> 原始标签，渲染前统一剥掉（v1.0.32 修：
    /// CMS 路之前没剥，标签直接显示在简介里）。
    private var detailIntro: String? {
        if isJuzi {
            return stripHTMLTags(juziDetail?.intro ?? juziDetail?.brief)
        }
        return stripHTMLTags(detail?.content)
    }

    /// 起播前估算的资源大小文字（v1.0.32）：CMS 路用选中集的默认直链估算；
    /// 默认路起播前没有直链（token 现解析），拿不到显示“—”，起播后
    /// 显示会话里当前在播资源的大小。
    @State private var prePlaySizeText: String?

    private var resourceSizeText: String {
        playerSession.currentResourceSizeText ?? prePlaySizeText ?? "—"
    }

    private let bg = AnimerepTokens.darkBackground
    private let card = AnimerepTokens.darkCard
    private let text = AnimerepTokens.darkText
    private let text2 = AnimerepTokens.darkText2
    private let accent = AnimerepTokens.accent

    private var episodes: [LibreTVEpisode] { detail?.episodes ?? [] }

    private var currentPart: String? {
        selectedPart ?? (isJuzi ? juziEpisodeNames.first : episodes.first?.name)
    }

    init(video: LibreTVVideo, initialPart: String? = nil, resumeTime: Double = 0, autoPlay: Bool = false) {
        self.video = video
        self.initialPart = initialPart
        self.resumeTime = resumeTime
        self.autoPlay = autoPlay
        self._pendingResumeTime = State(initialValue: resumeTime)
        let session = PlayerSession(video: video.toVideo())
        // 直连写本机历史时用：历史页点按靠它回影视详情续播。
        session.directVideo = video
        self._playerSession = StateObject(wrappedValue: session)
    }

    var body: some View {
        GeometryReader { screen in
            let size = screen.size
            let globalOrigin = screen.frame(in: .global).origin
            ZStack(alignment: .bottom) {
                bg.ignoresSafeArea()
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            // 内嵌播放器固定在页面顶部（与 DetailView 同一做法：
                            // 全屏是同一播放器的状态切换，画面不换容器）。
                            Color.clear.frame(height: size.width * 9 / 16)
                            if isLoading {
                                ProgressView()
                                    .frame(maxWidth: .infinity)
                                    .padding()
                            } else if let errorMessage {
                                ErrorBanner(message: errorMessage) {
                                    Task { await loadDetail() }
                                }
                            } else {
                                titleSection
                                if isJuzi {
                                    juziEpisodeSection
                                } else {
                                    episodeSection
                                }
                                if let content = detailIntro, !content.isEmpty {
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text("简介")
                                            .font(.animerepDisplay(size: AnimerepTokens.size20, weight: .semibold))
                                            .foregroundColor(text)
                                        Text(content)
                                            .font(.animerepBody(size: AnimerepTokens.size14))
                                            .foregroundColor(text2)
                                    }
                                    .padding(.horizontal)
                                }
                            }
                        }
                        .padding(.bottom, 16)
                    }
                }
                // 唯一的播放器：一直挂在这里；全屏只是状态 + 真转方向，
                // 不建新页面、不重新接 drawable、不重建播放器。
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
        .toolbar(isPlayerFullscreen ? .hidden : .visible, for: .navigationBar)
        .toolbar(isPlayerFullscreen ? .hidden : .visible, for: .tabBar)
        .statusBar(hidden: isPlayerFullscreen)
        .task { await loadDetail() }
        .onDisappear {
            if isPlayerFullscreen {
                OrientationLock.shared.exitFullscreen()
            }
            playerSession.stop()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            if isPlayerFullscreen {
                OrientationLock.shared.followPhysicalOrientation()
            }
        }
        .onChange(of: playerSession.currentPart) { part in
            if !part.isEmpty {
                selectedPart = part
            }
        }
    }

    private var titleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(video.name)
                .font(.animerepDisplay(size: AnimerepTokens.size25, weight: .bold))
                .foregroundColor(text)
                .lineLimit(2)
            let meta = [video.year, video.area, video.typeName].compactMap { $0 }.filter { !$0.isEmpty }
            if !meta.isEmpty {
                Text(meta.joined(separator: " / "))
                    .font(.animerepBody(size: AnimerepTokens.size14))
                    .foregroundColor(text2)
            }
            // 资源大小只在详情页元信息区显示（v1.0.32，用户定）：
            // 起播前默认线路估算，起播后当前在播资源，拿不到“—”。
            Text("资源大小 \(resourceSizeText)")
                .font(.animerepBody(size: AnimerepTokens.size14))
                .foregroundColor(text2)
            if let remarks = video.remarks, !remarks.isEmpty {
                Text(remarks)
                    .font(.animerepBody(size: AnimerepTokens.size14))
                    .foregroundColor(text2)
            }
            if isJuzi {
                Text("播不了自动换线。")
                    .font(.animerepBody(size: AnimerepTokens.size13))
                    .foregroundColor(text2)
            }
        }
        .padding(.horizontal)
    }

    /// 选集：线路选择 + 选集网格。线路默认自动（按默认顺序换线，
    /// 失败换下一条）；手动选线时先试该线路，失败再按默认顺序换线。
    /// 点集先实时解析（token 有时效，每集现解析），解析成功才起播。
    private var juziEpisodeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 电影只有一集：不显示“选集”标题和集数，只留一个“播放”按钮。
            if !isMovie {
                HStack {
                    Text("选集")
                        .font(.animerepDisplay(size: AnimerepTokens.size20, weight: .semibold))
                        .foregroundColor(text)
                    Spacer()
                    Text("\(juziEpisodes.count) 集")
                        .font(.animerepBody(size: AnimerepTokens.size13))
                        .foregroundColor(text2)
                }
                .padding(.horizontal)
            }
            Picker("线路", selection: $juziLineChoice) {
                Text("自动").tag(JuziLineChoice.auto)
                Text(JuziLineChoice.line("vod_1080").displayName).tag(JuziLineChoice.line("vod_1080"))
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            if let juziPlayingLine {
                Text("正在播：\(juziPlayingLine)")
                    .font(.animerepBody(size: AnimerepTokens.size13))
                    .foregroundColor(accent)
                    .padding(.horizontal)
            }
            if juziResolving {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            } else if let juziResolveError {
                VStack(spacing: 8) {
                    ErrorBanner(message: juziResolveError)
                    Button("重试解析") {
                        playSelected()
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal)
            }
            if !juziEpisodes.isEmpty {
                Button {
                    playSelected()
                } label: {
                    HStack {
                        Image(systemName: "play.fill")
                        Text(isMovie ? "播放" : (currentPart == nil ? "播放" : "播放 \(currentPart!)"))
                    }
                    .font(.animerepBody(size: AnimerepTokens.size16, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(accent, in: RoundedRectangle(cornerRadius: AnimerepTokens.radius14))
                }
                .buttonStyle(.plain)
                .padding(.horizontal)
                // 电影不显示选集网格：点“播放”按集号顺序逐集试，
                // 第一个能解析出可播线路的就播。
                if !isMovie {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5),
                        spacing: 8
                    ) {
                        ForEach(juziEpisodes, id: \.self) { episode in
                            let name = JuziSource.episodeName(episode)
                            let selected = selectedPart == name
                                || (selectedPart == nil && name == juziEpisodeNames.first)
                            Button {
                                selectedPart = name
                                playSelected()
                            } label: {
                                Text(name)
                                    .font(.animerepBody(size: AnimerepTokens.size14, weight: .semibold))
                                    .foregroundColor(selected ? accent : text)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(card, in: RoundedRectangle(cornerRadius: AnimerepTokens.radius10))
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
    }

    private var episodeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 电影只有一集：不显示“选集”标题和集数，只留一个“播放”按钮。
            if !isMovie {
                HStack {
                    Text("选集")
                        .font(.animerepDisplay(size: AnimerepTokens.size20, weight: .semibold))
                        .foregroundColor(text)
                    Spacer()
                    Text("\(episodes.count) 集")
                        .font(.animerepBody(size: AnimerepTokens.size13))
                        .foregroundColor(text2)
                }
                .padding(.horizontal)
            }
            if !episodes.isEmpty {
                // 一集的电影也有这个大按钮，点按直接播，不用再找选集格。
                Button {
                    playSelected()
                } label: {
                    HStack {
                        Image(systemName: "play.fill")
                        Text(isMovie ? "播放" : (currentPart == nil ? "播放" : "播放 \(currentPart!)"))
                    }
                    .font(.animerepBody(size: AnimerepTokens.size16, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(accent, in: RoundedRectangle(cornerRadius: AnimerepTokens.radius14))
                }
                .buttonStyle(.plain)
                .padding(.horizontal)
                // 电影不显示选集网格：只播第一集（服务端把电影拆成多段返回时，
                // 播第一段，播不了走换线/报错，不让用户一集一集找）。
                if !isMovie {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5),
                        spacing: 8
                    ) {
                        ForEach(episodes, id: \.name) { episode in
                            let selected = selectedPart == episode.name
                                || (selectedPart == nil && episode.name == episodes.first?.name)
                            Button {
                                selectedPart = episode.name
                                playSelected()
                            } label: {
                                Text(episode.name)
                                    .font(.animerepBody(size: AnimerepTokens.size14, weight: .semibold))
                                    .foregroundColor(selected ? accent : text)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(card, in: RoundedRectangle(cornerRadius: AnimerepTokens.radius10))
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
    }

    private func enterFullscreen() {
        OrientationLock.shared.enterFullscreen()
        withAnimation(.easeInOut(duration: 0.3)) {
            isPlayerFullscreen = true
        }
    }

    private func exitFullscreen() {
        OrientationLock.shared.exitFullscreen()
        withAnimation(.easeInOut(duration: 0.3)) {
            isPlayerFullscreen = false
        }
    }

    private func loadDetail() async {
        isLoading = true
        errorMessage = nil
        if isJuzi, let dramaId = Int(video.vodId) {
            // 默认路详情：走默认路接口。
            do {
                let detail = try await JuziSource.detail(dramaId: dramaId)
                juziDetail = detail
                selectedPart = detail.episodes.first.map { JuziSource.episodeName($0) }
            } catch {
                errorMessage = error.localizedDescription
            }
        } else {
            do {
                detail = try await LibreTVSource.detail(vodId: video.vodId, source: video.source)
                selectedPart = detail?.episodes.first?.name
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        isLoading = false
        // 起播前先估算选中集的资源大小（异步，不卡页面；默认路无直链跳过）。
        refreshPrePlaySize()
        // 历史续播：进页默认选中历史记的那一集，自动播起来。
        if let initialPart, errorMessage == nil {
            selectedPart = initialPart
            refreshPrePlaySize()
        }
        if autoPlay, errorMessage == nil {
            playSelected()
        }
    }

    /// 起播前资源大小估算：CMS 路拿选中集的默认直链算（结果按 URL 缓存，
    /// 切集回来不重复请求）；默认路起播前没有直链，不解析、不估算，
    /// 显示“—”，起播后由会话的当前大小接管。失败只写日志、显示“—”。
    private func refreshPrePlaySize() {
        guard !isJuzi, let part = currentPart,
              let episode = episodes.first(where: { $0.name == part })
        else { return }
        let url = episode.url
        Task {
            let info = await ResourceSize.size(for: url)
            await MainActor.run {
                // 期间切了集：旧集结果不盖新集。
                guard episodes.first(where: { $0.name == currentPart })?.url == url
                else { return }
                prePlaySizeText = info?.displayText
            }
        }
    }

    /// 点播：在内嵌播放器里播，停留在详情页，不跳页。
    private func playSelected() {
        if isJuzi {
            playJuziSelected()
            return
        }
        guard let detail, let part = currentPart else { return }
        selectedPart = part
        // 历史续播的时间点：起播这一刻才交给会话，loadPart 只消费一次。
        playerSession.pendingStartTime = pendingResumeTime
        pendingResumeTime = 0
        Task {
            await playerSession.playBestQuality(
                episodes: detail.episodes, part: part,
                title: video.name, year: video.year, video: video)
        }
    }

    /// 点播（橘子默认路）：直接交给会话的梯子模式（v1.0.38）——
    /// 会话内 resolver 先竞速梯子 4K（迟到进面板自动升）、再走
    /// 橘子自家线路，切集/换线每集都重新试梯子，画质面板与
    /// CMS 路同一套。旧版这里先预解析一次再 playJuzi，迟到 4K
    /// 没处去、切集也不再试梯子。解析失败由播放器报错页呈现，
    /// “正在播”线路名经 onDirectLineChanged 回写。
    private func playJuziSelected() {
        guard let detail = juziDetail, let part = currentPart else { return }
        selectedPart = part
        juziResolving = false
        juziResolveError = nil
        let choice = juziLineChoice
        let names = detail.episodes.map { JuziSource.episodeName($0) }
        playerSession.onDirectLineChanged = { next in
            juziPlayingLine = next.displayLineName
        }
        // 历史续播的时间点：起播这一刻才交给会话，loadPart 只消费一次。
        playerSession.pendingStartTime = pendingResumeTime
        pendingResumeTime = 0
        Task {
            await playerSession.playJuzi(
                episodes: names, part: part,
                title: video.name, year: video.year, isMovie: isMovie,
                detail: detail, choice: choice)
        }
    }
}
