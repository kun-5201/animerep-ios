import SwiftUI

/// 首页：按用户发的 4 张原版截图改版，设计语言按 lizikun 的 token 来
/// （纸面底、墨色字、lizikun 字号/圆角级数；频道选中态粉色液态玻璃按用户 10:50 定）。
/// 顶部大标题是页面内容的第一行（不是导航标题），标题文字是“limi”。
/// 轮播是用户给的 4 个内置 HEVC 视频（静音自动循环播），不再用 /app/banners/ 的图；
/// 点按视频进 App 正常播放器播（有返回按钮，能回首页）。
/// v1.0.3：默认频道是“推荐”（原版默认推荐页：轮播 + 推荐·日漫 / 推荐·国漫分区，
/// 数据走真实 /app/video/list，按频道 + weight 权重取；没有专用推荐接口，
/// 分区来源见 loadRecommended）；每个分区标题行右侧常驻“查看更多”，点按进
/// 全部视频筛选页（带该分区的频道筛选）；上滑后顶部出现常驻顶栏显示品牌 limi。
struct HomeView: View {
    @StateObject private var api = APIClient.shared
    @StateObject private var carousel = CarouselPlayerManager()
    @State private var channels: [Channel] = []
    @State private var videos: [Video] = []
    @State private var total = 0
    @State private var page = 1
    @State private var selectedChannel: Int?
    @State private var isRecommended = true
    @State private var recommendedRiman: [Video] = []
    @State private var recommendedGuoman: [Video] = []
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?
    @State private var carouselSelection = 0
    @State private var fullscreenVideo: FullscreenCarouselItem?
    @State private var showAllVideos = false
    @State private var allVideosChannel: Channel?
    @State private var showStickyTopBar = false

    private let pageSize = 20
    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    init() {
        // 轮播页面的小圆点：白点 / 半透明白点（原版截图样式）。
        UIPageControl.appearance().currentPageIndicatorTintColor = .white
        UIPageControl.appearance().pageIndicatorTintColor = UIColor.white.withAlphaComponent(0.4)
    }

    var body: some View {
        GeometryReader { outer in
            NavigationStack {
                ZStack(alignment: .top) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            // 滚动位置探针：大标题滚出屏幕后顶栏出现。
                            GeometryReader { proxy in
                                Color.clear.preference(
                                    key: ScrollOffsetKey.self,
                                    value: proxy.frame(in: .named("homeScroll")).minY)
                            }
                            .frame(height: 0)
                            Text("limi")
                                .font(.animerepDisplay(size: AnimerepTokens.size39, weight: .bold))
                                .foregroundColor(AnimerepTokens.ink)
                                .padding(.horizontal)
                                .padding(.top, 32)
                            videoCarousel
                            channelChips
                            if isRecommended {
                                recommendSection(
                                    title: "推荐 · 日漫", videos: recommendedRiman,
                                    channel: channel(named: "日漫", fallbackId: 20))
                                recommendSection(
                                    title: "推荐 · 国漫", videos: recommendedGuoman,
                                    channel: channel(named: "国漫", fallbackId: 21))
                            } else {
                                LazyVGrid(columns: columns, spacing: 16) {
                                    ForEach(videos) { video in
                                        NavigationLink(value: video) {
                                            VideoCard(video: video)
                                        }
                                        .buttonStyle(.plain)
                                        .onAppear {
                                            if video.id == videos.last?.id {
                                                Task { await loadMore() }
                                            }
                                        }
                                    }
                                }
                                .padding(.horizontal)
                                if isLoadingMore {
                                    ProgressView()
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                }
                                if !videos.isEmpty, videos.count < total {
                                    Text("共 \(total) 部")
                                        .font(.animerepBody(size: AnimerepTokens.size12))
                                        .foregroundColor(AnimerepTokens.ink3)
                                        .frame(maxWidth: .infinity)
                                        .padding(.bottom, 8)
                                }
                            }
                        }
                    }
                    .coordinateSpace(name: "homeScroll")
                    .onPreferenceChange(ScrollOffsetKey.self) { minY in
                        showStickyTopBar = minY < -90
                    }
                    .background(AnimerepTokens.paper)
                    .toolbar(.hidden, for: .navigationBar)
                    .navigationDestination(for: Video.self) { video in
                        DetailView(video: video)
                    }
                    .navigationDestination(isPresented: $showAllVideos) {
                        AllVideosView(channel: allVideosChannel, allChannels: channels)
                    }
                    .refreshable { await reload() }
                    .task { await initialLoad() }
                    .onAppear { carousel.play(index: carouselSelection) }
                    .onDisappear { carousel.pauseAll() }
                    .onChange(of: carouselSelection) { newValue in
                        carousel.play(index: newValue)
                    }
                    .fullScreenCover(item: $fullscreenVideo) { item in
                        CarouselPlayView(url: item.url, startTime: item.startTime)
                    }
                    .overlay {
                        if isLoading, videos.isEmpty, !isRecommended {
                            ProgressView()
                        }
                    }
                    .alert("提示", isPresented: .constant(errorMessage != nil)) {
                        Button("好", role: .cancel) { errorMessage = nil }
                    } message: {
                        Text(errorMessage ?? "")
                    }
                    // 上滑后常驻顶栏：品牌 limi（只改首页顶栏行为，App 图标名与
                    // bundle 显示名不动）。
                    if showStickyTopBar {
                        stickyTopBar(topInset: outer.safeAreaInsets.top)
                    }
                }
            }
            .animation(.easeInOut(duration: 0.2), value: showStickyTopBar)
        }
    }

    /// 上滑后顶部常驻顶栏：品牌 limi + 纸面底 + 底部分隔线。
    private func stickyTopBar(topInset: CGFloat) -> some View {
        VStack(spacing: 0) {
            AnimerepTokens.paper
                .frame(height: topInset)
            HStack {
                Text("limi")
                    .font(.animerepDisplay(size: AnimerepTokens.size20, weight: .bold))
                    .foregroundColor(AnimerepTokens.ink)
                Spacer()
            }
            .padding(.horizontal)
            .frame(height: 48)
            .background(AnimerepTokens.paper)
            Divider()
        }
        .background(AnimerepTokens.paper)
        .shadow(color: .black.opacity(0.05), radius: 4, y: 2)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    /// 视频轮播：16:9 圆角卡片 + 底部居中小圆点；只放视频画面，不加标题。
    /// 点按进正常播放器播（有返回按钮），不再是直接全屏播、没法返回。
    private var videoCarousel: some View {
        TabView(selection: $carouselSelection) {
            ForEach(carousel.players.indices, id: \.self) { index in
                CarouselVideoLayer(player: carousel.players[index])
                    .onTapGesture {
                        if let url = carousel.url(index: index) {
                            fullscreenVideo = FullscreenCarouselItem(
                                url: url, startTime: carousel.currentTime(index: index))
                        }
                    }
                    .tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .always))
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: AnimerepTokens.radius20))
        .padding(.horizontal)
    }

    private var channelChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // “推荐”是默认频道（原版默认推荐页）。
                Button {
                    guard !isRecommended else { return }
                    isRecommended = true
                    selectedChannel = nil
                    Task { await loadRecommendedIfNeeded() }
                } label: {
                    Text("推荐")
                        .font(.animerepBody(size: AnimerepTokens.size16, weight: isRecommended ? .semibold : .regular))
                        .foregroundColor(isRecommended ? .white : Color.white.opacity(0.7))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .glassChipTinted(isRecommended ? AnimerepTokens.channelSelected : Color.black)
                }
                .buttonStyle(.plain)
                channelChip(id: nil, name: "全部")
                ForEach(channels) { channel in
                    channelChip(id: channel.id, name: channel.name)
                }
                // “全部视频”筛选页入口：带当前选中的频道进去（未选即全部频道）。
                Button {
                    allVideosChannel = selectedChannel.flatMap { id in
                        channels.first { $0.id == id }
                    }
                    showAllVideos = true
                } label: {
                    HStack(spacing: 2) {
                        Text("全部视频")
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .font(.animerepBody(size: AnimerepTokens.size16, weight: .semibold))
                    .foregroundColor(AnimerepTokens.accent)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassPill()
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal)
        }
    }

    private func channelChip(id: Int?, name: String) -> some View {
        let selected = !isRecommended && selectedChannel == id
        return Button {
            guard !selected else { return }
            isRecommended = false
            selectedChannel = id
            Task { await reload() }
        } label: {
            Text(name)
                .font(.animerepBody(size: AnimerepTokens.size16, weight: selected ? .semibold : .regular))
                // v1.0.1 bug 修：未选中是黑色药丸底，文字原来是深灰（white 0.35），
                // 黑底黑字看不清；改成白 70%，不用点也看得清。选中是粉色玻璃 + 白字。
                .foregroundColor(selected ? .white : Color.white.opacity(0.7))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                // 玻璃是效果层：选中粉色玻璃、未选黑底，只加玻璃质感。
                .glassChipTinted(selected ? AnimerepTokens.channelSelected : Color.black)
        }
        .buttonStyle(.plain)
    }

    /// 推荐分区：标题行 + 横向滑动卡片行；右侧“查看更多”常驻可见，
    /// 点按进全部视频筛选页（带该分区的频道筛选）。
    private func recommendSection(title: String, videos: [Video], channel: Channel?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title)
                    .font(.animerepBody(size: AnimerepTokens.size16, weight: .bold))
                    .foregroundColor(AnimerepTokens.ink)
                Spacer()
                Button {
                    allVideosChannel = channel
                    showAllVideos = true
                } label: {
                    HStack(spacing: 2) {
                        Text("查看更多")
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .font(.animerepBody(size: AnimerepTokens.size14, weight: .semibold))
                    .foregroundColor(AnimerepTokens.accent)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal)
            if videos.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(videos) { video in
                            NavigationLink(value: video) {
                                VideoCard(video: video)
                                    .frame(width: 120)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
    }

    /// 频道按名找（接口返回的真实频道）；找不到时用已知 id 兜底
    ///（日漫 20、国漫 21，见 GAP_AUDIT.md §2 实测）。
    private func channel(named name: String, fallbackId: Int) -> Channel? {
        channels.first { $0.name == name }
            ?? Channel(id: fallbackId, name: name, types: nil, years: nil, areas: nil, oid: nil, pid: nil)
    }

    private func initialLoad() async {
        if !channels.isEmpty { return }
        if let list = try? await api.channels() {
            channels = list
        }
        if isRecommended {
            await loadRecommended()
        } else {
            await reload()
        }
    }

    private func loadRecommendedIfNeeded() async {
        if recommendedRiman.isEmpty || recommendedGuoman.isEmpty {
            await loadRecommended()
        }
    }

    /// 推荐分区数据：没有专用推荐接口，用真实列表接口按频道 + weight 权重拼——
    /// 日漫（channel 20）取前 10、国漫（channel 21）取前 10，weight 是首页列表
    /// 的默认排序（见 GAP_AUDIT.md §2，channel=21 回 1103 条）。
    private func loadRecommended() async {
        guard !channels.isEmpty else {
            errorMessage = "频道加载失败，请下拉重试"
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            let rimanId = channels.first { $0.name == "日漫" }?.id ?? 20
            let guomanId = channels.first { $0.name == "国漫" }?.id ?? 21
            async let riman = api.videoList(channel: rimanId, sort: "weight", limit: 10, page: 1)
            async let guoman = api.videoList(channel: guomanId, sort: "weight", limit: 10, page: 1)
            recommendedRiman = try await riman.items
            recommendedGuoman = try await guoman.items
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func reload() async {
        if isRecommended {
            await loadRecommended()
            return
        }
        isLoading = true
        errorMessage = nil
        page = 1
        do {
            let data = try await api.videoList(channel: selectedChannel, limit: pageSize, page: 1)
            videos = data.items
            total = data.total
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func loadMore() async {
        guard !isRecommended, !isLoading, !isLoadingMore, videos.count < total else { return }
        isLoadingMore = true
        do {
            let next = page + 1
            let data = try await api.videoList(channel: selectedChannel, limit: pageSize, page: next)
            page = next
            videos.append(contentsOf: data.items)
            total = data.total
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }
}

/// 首页滚动位置探针：内容顶部在 ScrollView 坐标系里的 minY。
private struct ScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}
