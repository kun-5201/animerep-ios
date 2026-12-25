import SwiftUI

/// 首页：按用户发的 4 张原版截图改版，设计语言按 lizikun 的 token 来
/// （纸面底、墨色字、lizikun 字号/圆角级数；频道选中态粉色液态玻璃按用户 10:50 定）。
/// 顶部大标题是页面内容的第一行（不是导航标题），标题文字是“limi”。
/// 轮播是哲风壁纸的宽屏动态壁纸（HaoCarouselSource 拉流，不再用 /app/banners/ 的图；
/// 内置的 4 个 HEVC 视频只作拉不到时的兜底）：静音自动循环播，一次只显示一个，
/// 30 秒自动切下一个（4 个循环），左右滑也能手动切；打开 App 换一批，
/// 在 App 里每 5 分钟再换一批；点按视频进 App 正常播放器播（有返回按钮，能回首页）。
/// v1.0.3：默认频道是“推荐”（原版默认推荐页：轮播 + 推荐·日漫 / 推荐·国漫分区，
/// 数据走真实 /app/video/list，按频道 + weight 权重取；没有专用推荐接口，
/// 分区来源见 loadRecommended）；每个分区标题行右侧常驻“查看更多”，点按进
/// 全部视频筛选页（带该分区的频道筛选）；上滑后顶部出现常驻顶栏显示品牌 limi。
/// v1.0.4：推荐页按原版复刻——不再只写死日漫/国漫两个分区，按 /app/channel/
/// 返回的全部顶级频道（顺序和名字都按接口来）各建一个“推荐·<频道名>”分区，
/// 各取 weight 前 10 条，每个分区标题行右侧都有常驻“查看更多”；没数据的分区跳过。
/// v1.0.4：首页顶部按原版加搜索行——频道 chips 行下方、轮播图上方；深灰圆角长条
///（放大镜 + “点击搜索视频”），点按切到搜索 tab 并聚焦输入框；右边红色圆形按钮
///（白色网格图标）进全部视频筛选页。为放这一行，顶部顺序按原版改成
/// 标题 → 频道 chips → 搜索行 → 轮播图 → 分区。
struct HomeView: View {
    @StateObject private var api = APIClient.shared
    // v1.0.4：首页搜索行点按要切 tab——selectedTab 是 AnimerepApp 的
    // TabView selection，searchFocusRequest 是让搜索页输入框聚焦的请求位。
    @Binding var selectedTab: Int
    @Binding var searchFocusRequest: Bool
    @State private var channels: [Channel] = []
    @State private var videos: [Video] = []
    @State private var total = 0
    @State private var page = 1
    @State private var isRecommended = true
    @State private var recommendedSections: [RecommendedSection] = []
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var coverSelection = 0
    /// 顶部静态电影封面（v1.0.40 用户定）：每天随机 4 部，同一天固定。
    @State private var dailyCovers: [LibreTVVideo] = []
    @State private var showAllVideos = false
    @State private var allVideosChannel: Channel?
    // 目录新增入口（影视源个人版）：Netflix / 电影 / 电视剧 / 韩剧 / 综艺。走影视源接口，
    // 不动原有动漫列表逻辑与推荐分区。点按后在首页直接切到该分类的列表
    //（和点动漫目录一样），不跳新页。
    @State private var libreTVCategorySelected: LibreTVCategory?
    @State private var libreTVItems: [LibreTVVideo] = []
    @State private var libreTVPage = 1
    @State private var libreTVServerPage = 1
    @State private var libreTVHasMore = true
    @State private var showStickyTopBar = false
    /// v1.0.40 防重复加载：.task 重入/下拉刷新撞车时不重复发 8 分区请求。
    /// 首载失败会复位（见 initialLoad），不把失败钉死在这一屏。
    @State private var initialLoadStarted = false
    /// 频道/分类切换代次：每次切换或整页重拉都 +1，慢请求回来时
    /// 代次对不上就丢弃，不让上一频道的迟到结果覆盖当前频道。
    @State private var generation = 0
    /// 当前列表加载失败文案（空态区显示 + 重试按钮）；有内容时不显示。
    @State private var loadErrorMessage: String?
    @State private var dailyCoversLoading = false
    /// Netflix（CMS 关键词搜索）第一页实际命中的源：翻页钉住同一源，
    /// 第一页回落到别的源时第二页不许跳回当前源（结果会串）。
    @State private var libreTVPinnedSource: LibreTVSourceInfo?

    private let pageSize = 20
    /// 列表网格：每行 4 个卡片（推荐分区、动漫、Netflix、电影、电视剧都用这套）。
    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    init(
        selectedTab: Binding<Int> = .constant(0),
        searchFocusRequest: Binding<Bool> = .constant(false)
    ) {
        self._selectedTab = selectedTab
        self._searchFocusRequest = searchFocusRequest
        // 轮播页面的小圆点：白点 / 半透明白点（原版截图样式）。
        UIPageControl.appearance().currentPageIndicatorTintColor = .white
        UIPageControl.appearance().pageIndicatorTintColor = UIColor.white.withAlphaComponent(0.4)
    }

    var body: some View {
        GeometryReader { outer in
            NavigationStack {
                ZStack(alignment: .top) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 16) {
                            // 滚动位置探针：大标题滚出屏幕后顶栏出现。
                            GeometryReader { proxy in
                                Color.clear.preference(
                                    key: ScrollOffsetKey.self,
                                    value: proxy.frame(in: .named("homeScroll")).minY)
                            }
                            .frame(height: 0)
                            Text("四海")
                                .font(.animerepDisplay(size: AnimerepTokens.size39, weight: .bold))
                                .foregroundColor(AnimerepTokens.ink)
                                .padding(.horizontal)
                                .padding(.top, 32)
                            channelChips
                            homeSearchRow
                            dailyCoverCarousel
                            if isRecommended {
                                if recommendedSections.isEmpty, isLoading {
                                    ProgressView()
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 24)
                                } else if recommendedSections.isEmpty {
                                    homeEmptyState(
                                        message: loadErrorMessage ?? "暂时没有推荐内容")
                                } else {
                                    ForEach(recommendedSections) { section in
                                        recommendSection(
                                            title: "推荐·\(section.channel.name)",
                                            videos: section.videos,
                                            channel: section.channel)
                                    }
                                }
                            } else if libreTVCategorySelected != nil {
                                LazyVGrid(columns: columns, spacing: 16) {
                                    ForEach(libreTVItems) { video in
                                        NavigationLink(value: video) {
                                            LibreTVVideoCard(video: video)
                                        }
                                        .buttonStyle(.plain)
                                        .onAppear {
                                            if video.id == libreTVItems.last?.id {
                                                Task { await loadMore() }
                                            }
                                        }
                                    }
                                }
                                .padding(.horizontal)
                                if isLoading, libreTVItems.isEmpty {
                                    ProgressView()
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 24)
                                }
                                if !isLoading, libreTVItems.isEmpty {
                                    homeEmptyState(
                                        message: loadErrorMessage ?? "暂时没有内容")
                                }
                                if isLoadingMore {
                                    ProgressView()
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                }
                                if !libreTVItems.isEmpty {
                                    Text("共 \(libreTVItems.count) 部")
                                        .font(.animerepBody(size: AnimerepTokens.size12))
                                        .foregroundColor(AnimerepTokens.ink3)
                                        .frame(maxWidth: .infinity)
                                        .padding(.bottom, 8)
                                }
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
                                if !isLoading, videos.isEmpty {
                                    homeEmptyState(
                                        message: loadErrorMessage ?? "暂时没有内容")
                                }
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
                        let show = minY < -90
                        if show != showStickyTopBar { showStickyTopBar = show }
                    }
                    .background(AnimerepTokens.paper)
                    .toolbar(.hidden, for: .navigationBar)
                    .navigationDestination(for: Video.self) { video in
                        DetailView(video: video)
                    }
                    .navigationDestination(for: LibreTVVideo.self) { video in
                        LibreTVDetailView(video: video)
                    }
                    .navigationDestination(isPresented: $showAllVideos) {
                        AllVideosView(channel: allVideosChannel, allChannels: channels)
                    }
                    .refreshable { await reload() }
                    .task {
                        async let covers: Void = loadDailyCovers()
                        await initialLoad()
                        _ = await covers
                    }
                    .overlay {
                        if isLoading, videos.isEmpty, !isRecommended {
                            ProgressView()
                        }
                    }
                    // 加载失败不弹窗：有旧内容留旧内容，空列表出空态+重试。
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
                Text("四海")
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

    /// 首页搜索行（v1.0.4，按原版频道页复刻）：频道 chips 行下方、轮播图上方；
    /// 深灰圆角长条，放大镜 + “点击搜索视频”；右边红色圆形按钮（白色网格图标）
    /// 进全部视频筛选页。点搜索框切到搜索 tab 并让输入框聚焦（不在首页再造
    /// 一个搜索框输入态，输入仍在 SearchView 里）。
    private var homeSearchRow: some View {
        HStack(spacing: 10) {
            Button {
                searchFocusRequest = true
                selectedTab = 1
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(Color.white.opacity(0.7))
                    Text("点击搜索视频")
                        .font(.animerepBody(size: AnimerepTokens.size14))
                        .foregroundColor(Color.white.opacity(0.7))
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(AnimerepTokens.darkCard)
                .clipShape(RoundedRectangle(cornerRadius: AnimerepTokens.radius20))
            }
            .buttonStyle(.plain)
            Button {
                allVideosChannel = nil
                showAllVideos = true
            } label: {
                Image(systemName: "square.grid.2x2.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 44, height: 44)
                    .background(AnimerepTokens.accent)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal)
    }

    /// 顶部静态电影封面轮播（v1.0.40 用户定，删动态视频轮播）：
    /// 每天随机 4 部电影封面，同一天固定、跨天自动换新；
    /// 左右滑切换，点封面进对应电影详情。
    private var dailyCoverCarousel: some View {
        Group {
            if dailyCovers.isEmpty {
                RoundedRectangle(cornerRadius: AnimerepTokens.radius20)
                    .fill(Color(white: 0.12))
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
            } else {
                TabView(selection: $coverSelection) {
                    ForEach(Array(dailyCovers.enumerated()), id: \.element.id) { index, video in
                        NavigationLink(value: video) {
                            ZStack(alignment: .bottomLeading) {
                                CoverImage(urlString: video.pic, aspect: 16.0 / 9.0)
                                LinearGradient(
                                    colors: [.clear, .black.opacity(0.65)],
                                    startPoint: .center, endPoint: .bottom)
                                Text(video.name)
                                    .font(.animerepBody(size: AnimerepTokens.size16, weight: .bold))
                                    .foregroundColor(.white)
                                    .lineLimit(1)
                                    .padding(.horizontal, 14)
                                    .padding(.bottom, 26)
                            }
                        }
                        .buttonStyle(.plain)
                        .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .always))
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: AnimerepTokens.radius20))
        .padding(.horizontal)
    }

    /// 每天随机 4 部：当天缓存存的是完整字段（片名/封面/源等），
    /// 命中直接用、零请求；没缓存才拉——只拉电影分类里的一个
    /// type、一页（旧版 categoryVideos 把整个电影子树每个 type
    /// 都拉一遍，就为挑 4 张封面）。日期种子定 type 与洗牌，
    /// 同一天结果恒定，跨天自动换新。
    private func loadDailyCovers() async {
        guard dailyCovers.isEmpty, !dailyCoversLoading else { return }
        dailyCoversLoading = true
        defer { dailyCoversLoading = false }
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        let today = fmt.string(from: Date())
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: "deadman.dailyCoverCache.v2"),
           let cache = try? JSONDecoder().decode(DailyCoverCache.self, from: data),
           cache.date == today, cache.items.count == 4 {
            dailyCovers = cache.items.map(\.video)
            return
        }
        let seed = today.unicodeScalars.reduce(5381) { ($0 &* 33) &+ Int($1.value) }
        var pool: [LibreTVVideo] = []
        // 分类树走缓存；电影子树 type 按数字序排稳，种子挑一个 type。
        let categories = await HomeCategoryCache.shared.categories()
        if !categories.isEmpty {
            let movieIDs = LibreTVSource.resolveCategoryIDs(from: categories).movie
                .sorted { (Int($0) ?? 0, $0) < (Int($1) ?? 0, $1) }
            if !movieIDs.isEmpty {
                // 正常只拉挑中的一个 type 一页；该 type 恰好空/失败时
                // 最多再顺延试 2 个，不把整个子树拉一遍。
                let start = abs(seed) % movieIDs.count
                for offset in 0..<min(3, movieIDs.count) {
                    let typeID = movieIDs[(start + offset) % movieIDs.count]
                    if let list = try? await LibreTVSource.videoList(
                        typeIDs: [typeID], page: 1), !list.isEmpty {
                        pool = list
                        break
                    }
                }
            }
        }
        if pool.isEmpty {
            // 分类树拿不到：不筛选列表只拉一页，按 type_name 分出电影。
            if let all = try? await LibreTVSource.videoListUnfiltered(page: 1) {
                pool = LibreTVSource.splitByTypeName(all).movie
                if pool.isEmpty { pool = all }
            }
        }
        pool = pool.filter { ($0.pic ?? "").isEmpty == false }
        guard !pool.isEmpty else { return }
        // 日期种子洗牌（LCG），同日结果恒定；去重后取 4 部。
        var state = UInt64(abs(seed)) &+ 0x9E3779B97F4A7C15
        var shuffled = pool
        for i in stride(from: shuffled.count - 1, through: 1, by: -1) {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let j = Int((state >> 33) % UInt64(i + 1))
            shuffled.swapAt(i, j)
        }
        var seen = Set<String>()
        dailyCovers = Array(
            shuffled.filter { seen.insert($0.id).inserted }.prefix(4))
        // 存完整字段：明天之前打开直接用，不再拉列表对 id。
        let cache = DailyCoverCache(
            date: today, items: dailyCovers.map(CachedDailyCover.init))
        if let data = try? JSONEncoder().encode(cache) {
            defaults.set(data, forKey: "deadman.dailyCoverCache.v2")
        }
        AppLog.log("[home] daily covers date=\(today) count=\(dailyCovers.count)")
    }

    /// 空态 + 重试（首载失败/分类拉空都走这里，不留白屏死等）。
    private func homeEmptyState(message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "tv")
                .font(.largeTitle)
                .foregroundColor(AnimerepTokens.ink3)
            Text(message)
                .font(.animerepBody(size: AnimerepTokens.size14))
                .foregroundColor(AnimerepTokens.ink3)
                .multilineTextAlignment(.center)
            Button("重试") {
                Task {
                    initialLoadStarted = false
                    await initialLoad()
                    await loadDailyCovers()
                }
            }
            .font(.animerepBody(size: AnimerepTokens.size14, weight: .semibold))
            .foregroundColor(AnimerepTokens.accent)
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .glassPill()
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
        .padding(.horizontal)
    }

    /// 首页只留 7 个目录，按这个顺序：推荐、动漫、Netflix、电影、电视剧、韩剧、综艺。
    /// 原来的全部、日漫、国漫、剧场、美漫、特摄、动态漫、少儿、猜你想看
    /// 这些频道入口全删了；推荐分区本身保留（里面有国漫内容，是对的）。
    private var channelChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // “推荐”是默认目录（原来首页的推荐分区，按观看量排）。
                Button {
                    guard !isRecommended else { return }
                    generation += 1
                    let gen = generation
                    isRecommended = true
                    libreTVCategorySelected = nil
                    loadErrorMessage = nil
                    isLoadingMore = false
                    Task { await loadRecommendedIfNeeded(gen: gen) }
                } label: {
                    Text("推荐")
                        .font(.animerepBody(size: AnimerepTokens.size16, weight: isRecommended ? .semibold : .regular))
                        .foregroundColor(isRecommended ? .white : Color.white.opacity(0.7))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .glassChipTinted(isRecommended ? AnimerepTokens.channelSelected : Color.black)
                }
                .buttonStyle(.plain)
                // “动漫”：全部动漫的列表（不过滤频道），和推荐同一套网格。
                animeChip
                // Netflix、电影、电视剧、韩剧、综艺：点按在首页直接切到该分类的列表，不跳新页。
                ForEach([LibreTVCategory.netflix, .movie, .tv, .korean, .variety]) { category in
                    libreTVChip(category: category)
                }
            }
            .padding(.horizontal)
        }
    }

    /// “动漫”目录：选中态是不推荐、且没选影视分类；点按切到全部动漫列表。
    private var animeChip: some View {
        let selected = !isRecommended && libreTVCategorySelected == nil
        return Button {
            guard !selected else { return }
            generation += 1
            isRecommended = false
            libreTVCategorySelected = nil
            loadErrorMessage = nil
            isLoadingMore = false
            Task { await reload() }
        } label: {
            Text("动漫")
                .font(.animerepBody(size: AnimerepTokens.size16, weight: selected ? .semibold : .regular))
                .foregroundColor(selected ? .white : Color.white.opacity(0.7))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassChipTinted(selected ? AnimerepTokens.channelSelected : Color.black)
        }
        .buttonStyle(.plain)
    }

    /// 影视目录入口（和动漫目录同一个样式与选中态）：
    /// 点按在首页直接切到该分类的列表，不跳新页。
    private func libreTVChip(category: LibreTVCategory) -> some View {
        let selected = !isRecommended && libreTVCategorySelected == category
        return Button {
            guard !selected else { return }
            generation += 1
            let gen = generation
            isRecommended = false
            libreTVCategorySelected = category
            loadErrorMessage = nil
            isLoadingMore = false
            Task { await loadLibreTV(page: 1, gen: gen) }
        } label: {
            Text(category.title)
                .font(.animerepBody(size: AnimerepTokens.size16, weight: selected ? .semibold : .regular))
                .foregroundColor(selected ? .white : Color.white.opacity(0.7))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassChipTinted(selected ? AnimerepTokens.channelSelected : Color.black)
        }
        .buttonStyle(.plain)
    }

    /// 推荐分区：标题行 + 每行 4 个卡片的网格（和动漫/影视列表同一套列数）；
    /// 右侧“查看更多”常驻可见，点按进全部视频筛选页（带该分区的频道筛选）。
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
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(videos) { video in
                        NavigationLink(value: video) {
                            VideoCard(video: video)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    private func initialLoad() async {
        if initialLoadStarted { return }
        initialLoadStarted = true
        let gen = generation
        if channels.isEmpty {
            do {
                channels = try await api.channels()
            } catch {
                // 频道拉失败先不钉死：推荐分区还有写死兜底频道可试，
                // 全失败时复位 initialLoadStarted，空态重试能重走首载。
                AppLog.log("[home] channels fail: \(error.localizedDescription)")
            }
        }
        guard gen == generation else { return }
        if isRecommended {
            await loadRecommended(gen: gen)
        } else {
            await reload()
        }
        // 首载没拿到任何内容：复位，.task 重入/重试按钮可再拉，
        // 不像旧版 initialLoadStarted 一置位失败就永久白屏。
        let hasContent = !recommendedSections.isEmpty
            || !videos.isEmpty || !libreTVItems.isEmpty
        if !hasContent {
            initialLoadStarted = false
        }
    }

    private func loadRecommendedIfNeeded(gen: Int) async {
        if recommendedSections.isEmpty {
            await loadRecommended(gen: gen)
        } else if gen == generation {
            // 已有分区直接显示；清掉切走前旧请求遗留的 loading 态。
            isLoading = false
            loadErrorMessage = nil
        }
    }

    /// 推荐分区数据：没有专用推荐接口，用真实列表接口按频道拼。
    /// 分区来源是 /app/channel/ 返回的全部顶级频道（实测 8 个：日漫 20、
    /// 国漫 21、剧场 22、美漫 23、特摄 25、少儿 32、动态漫 26、猜你想看 27），
    /// 每频道取 weight 前 10 条（hits 不是服务端认的排序值，不再传）；
    /// 单个分区拉失败或没数据就跳过，不拖垮整页；
    /// 接口取不到频道时只保留原来写死的 20 日漫 / 21 国漫兜底。
    /// 分区顺序恒为频道顺序：哪个先回来先显示，但位置按频道序排，
    /// 不按观看量跳来跳去。gen 对不上（已切走）整批丢弃。
    private func loadRecommended(gen: Int) async {
        isLoading = true
        let sectionChannels: [Channel] =
            channels.isEmpty
            ? [
                Channel(id: 20, name: "日漫", types: nil, years: nil, areas: nil, oid: nil, pid: nil),
                Channel(id: 21, name: "国漫", types: nil, years: nil, areas: nil, oid: nil, pid: nil),
            ] : channels
        let order = Dictionary(
            uniqueKeysWithValues: sectionChannels.enumerated().map { ($1.id, $0) })
        var anySuccess = false
        var lastError: Error?
        await withTaskGroup(of: (RecommendedSection?, Error?).self) { group in
            for channel in sectionChannels {
                group.addTask {
                    do {
                        let data = try await self.api.videoList(
                            channel: channel.id, sort: "weight", limit: 10, page: 1)
                        return (data.items.isEmpty
                            ? nil
                            : RecommendedSection(channel: channel, videos: data.items), nil)
                    } catch {
                        return (nil, error)
                    }
                }
            }
            var sections: [RecommendedSection] = []
            for await (section, error) in group {
                if let error {
                    lastError = error
                } else {
                    // 请求成功（哪怕该分区为空）就不算加载失败。
                    anySuccess = true
                }
                if let section {
                    sections.append(section)
                    let snapshot = sections.sorted {
                        (order[$0.channel.id] ?? 0) < (order[$1.channel.id] ?? 0)
                    }
                    await MainActor.run {
                        if gen == self.generation {
                            self.recommendedSections = snapshot
                        }
                    }
                }
            }
        }
        guard gen == generation else { return }
        isLoading = false
        if anySuccess {
            loadErrorMessage = nil
        } else if recommendedSections.isEmpty {
            loadErrorMessage = lastError?.localizedDescription ?? "推荐加载失败，请重试"
            initialLoadStarted = false
        }
    }

    private func reload() async {
        // 整页重拉（下拉刷新/切到动漫）先升代次，在途的旧请求作废。
        generation += 1
        let gen = generation
        isLoadingMore = false
        if dailyCovers.isEmpty {
            Task { await loadDailyCovers() }
        }
        if libreTVCategorySelected != nil {
            await loadLibreTV(page: 1, gen: gen, forceRefresh: true)
            return
        }
        if isRecommended {
            // 下拉刷新顺带绕过频道缓存拿最新频道树；失败保留旧频道。
            if let fresh = try? await api.channels(forceRefresh: true), !fresh.isEmpty {
                channels = fresh
            }
            guard gen == generation else { return }
            await loadRecommended(gen: gen)
            return
        }
        isLoading = true
        page = 1
        do {
            // “动漫”目录：全部动漫的列表，不过滤频道。
            let data = try await api.videoList(channel: nil, limit: pageSize, page: 1)
            guard gen == generation else { return }
            videos = data.items
            total = data.total
            loadErrorMessage = nil
        } catch {
            guard gen == generation else { return }
            if videos.isEmpty {
                loadErrorMessage = error.localizedDescription
            }
        }
        if gen == generation { isLoading = false }
    }

    private func loadMore() async {
        let gen = generation
        if libreTVCategorySelected != nil {
            await loadLibreTV(page: libreTVPage + 1, gen: gen)
            return
        }
        guard !isRecommended, !isLoading, !isLoadingMore, videos.count < total else { return }
        isLoadingMore = true
        do {
            let next = page + 1
            let data = try await api.videoList(channel: nil, limit: pageSize, page: next)
            guard gen == generation else { return }
            page = next
            // 分页边界服务端排序微变可能重叠，去重追加不重复出卡。
            var seen = Set(videos.map(\.id))
            videos.append(contentsOf: data.items.filter { seen.insert($0.id).inserted })
            total = data.total
        } catch {
            // 翻页失败保留已显示内容，不整页报错；滑到底可再触发。
        }
        if gen == generation { isLoadingMore = false }
    }

    /// 首页电影 / 电视剧列表：默认路走分类接口（按服务端分类字段过滤），
    /// 另一条路走 CMS 分类接口。点按进详情能播，和动漫频道同一套跳转。
    /// gen 是发起时的切换代次：回来时代次变了（已切分类）整批丢弃，
    /// 慢请求不覆盖新分类。forceRefresh 时绕过分类第一页缓存。
    private func loadLibreTV(page: Int, gen: Int, forceRefresh: Bool = false) async {
        guard let category = libreTVCategorySelected else { return }
        if page == 1 {
            isLoading = true
            isLoadingMore = false
            libreTVItems = []
            libreTVPage = 1
            libreTVServerPage = 1
            libreTVHasMore = true
            libreTVPinnedSource = nil
            loadErrorMessage = nil
        } else {
            guard libreTVHasMore, !isLoading, !isLoadingMore else { return }
            isLoadingMore = true
        }
        do {
            // 内置魔都后 CMS 路永远有源（没填用内置魔都），不再回落默认路；
            // 旧机存着 "juzi" 的仍走默认路（Juzi 代码保留）。
            let provider = LibreTVProvider(
                rawValue: UserDefaults.standard.string(forKey: "limi.libretv.provider") ?? "cms") ?? .cms
            let list: [LibreTVVideo]
            // 韩剧、综艺只走 CMS 路：默认路（Juzi）分类字段只有电影/电视剧，
            // 没有韩剧/综艺可过滤，硬走会把全部电视剧冒充。
            if provider == .juzi, category != .korean, category != .variety {
                // Netflix 不是分类接口里的分类：按关键词“Netflix”搜，
                // 电影和电视剧都在里面（JuziSource.netflixVideos，
                // 返回（本页条目，有没有下一页）；libreTVServerPage
                // 在这里就是下一页的搜索页码）。
                if category == .netflix {
                    let result = try await JuziSource.netflixVideos(
                        page: page == 1 ? 1 : libreTVServerPage)
                    guard gen == generation, libreTVCategorySelected == category else { return }
                    list = result.items.map { $0.toLibreTVVideo() }
                    libreTVHasMore = result.hasMore
                    if result.hasMore { libreTVServerPage += 1 }
                } else {
                    let (found, next) = try await JuziSource.categoryVideos(
                        for: category, startingAt: page == 1 ? 1 : libreTVServerPage)
                    guard gen == generation, libreTVCategorySelected == category else { return }
                    libreTVServerPage = next
                    list = found.map { $0.toLibreTVVideo() }
                    if found.isEmpty { libreTVHasMore = false }
                }
            } else {
                list = try await fetchCMSCategory(
                    category, page: page, forceRefresh: forceRefresh)
                guard gen == generation, libreTVCategorySelected == category else { return }
            }
            if page == 1 {
                libreTVItems = list
                // 钉住第一页命中的源（Netflix 搜索回落源/分类当前源），
                // 翻页走同一源。
                libreTVPinnedSource = list.first?.source
            } else {
                var seen = Set(libreTVItems.map(\.id))
                libreTVItems.append(contentsOf: list.filter { seen.insert($0.id).inserted })
            }
            if list.isEmpty { libreTVHasMore = false }
            libreTVPage = page
            loadErrorMessage = nil
        } catch {
            guard gen == generation, libreTVCategorySelected == category else { return }
            if page == 1, libreTVItems.isEmpty {
                loadErrorMessage = error.localizedDescription
            }
            // 翻页失败不整页报错、不推进页码，滑到底可重试同一页。
        }
        if gen == generation {
            isLoading = false
            isLoadingMore = false
        }
    }

    /// CMS 分类一页：分类树走 HomeCategoryCache（30 分钟缓存，
    /// 不再每翻一页/切一次分类都重拉 ac=list）；子树每个 type
    /// 并发拉、按 type 数字序合并、type 内保服务端顺序、vod_id
    /// 去重——列表顺序稳定，不随并发完成先后乱跳。
    /// 第一页结果短缓存 5 分钟，切分类来回不重复拉整棵子树；
    /// 下拉刷新 forceRefresh 绕过。Netflix 是关键词搜索，
    /// 第一页回落到哪个源就钉住哪个源翻页。
    private func fetchCMSCategory(
        _ category: LibreTVCategory, page: Int, forceRefresh: Bool
    ) async throws -> [LibreTVVideo] {
        if category == .netflix {
            if page > 1, let pinned = libreTVPinnedSource {
                return try await LibreTVSource.search(
                    keyword: "Netflix", page: page, source: pinned)
            }
            return try await LibreTVSource.search(keyword: "Netflix", page: page)
        }
        if page == 1, !forceRefresh,
           let cached = HomeCategoryCache.shared.cachedFirstPage(category) {
            return cached
        }
        let categories = await HomeCategoryCache.shared.categories()
        let list: [LibreTVVideo]
        if categories.isEmpty {
            let all = try await LibreTVSource.videoListUnfiltered(page: page)
            let split = LibreTVSource.splitByTypeName(all)
            switch category {
            case .movie: list = split.movie
            case .tv: list = split.tv
            case .korean: list = split.korean
            case .variety: list = split.variety
            case .netflix: list = []
            }
        } else {
            let ids = LibreTVSource.resolveCategoryIDs(from: categories)
            let wanted: [String]
            switch category {
            case .movie: wanted = ids.movie
            case .tv: wanted = ids.tv
            case .korean: wanted = ids.korean
            case .variety: wanted = ids.variety
            case .netflix: wanted = []
            }
            if wanted.isEmpty {
                let all = try await LibreTVSource.videoListUnfiltered(page: page)
                let split = LibreTVSource.splitByTypeName(all)
                switch category {
                case .movie: list = split.movie
                case .tv: list = split.tv
                case .korean: list = split.korean
                case .variety: list = split.variety
                case .netflix: list = []
                }
            } else {
                let sortedIDs = wanted.sorted {
                    (Int($0) ?? 0, $0) < (Int($1) ?? 0, $1)
                }
                // 每 type 单独拉、结果按 type 序回收合并（顺序稳定）；
                // 单 type 失败只丢该 type，全失败才抛错出空态重试。
                let perType = await withTaskGroup(
                    of: (Int, Result<[LibreTVVideo], Error>).self
                ) { group in
                    for (index, typeID) in sortedIDs.enumerated() {
                        group.addTask {
                            do {
                                return (index, .success(
                                    try await LibreTVSource.videoList(
                                        typeIDs: [typeID], page: page)))
                            } catch {
                                return (index, .failure(error))
                            }
                        }
                    }
                    var collected: [(Int, Result<[LibreTVVideo], Error>)] = []
                    for await entry in group { collected.append(entry) }
                    return collected.sorted { $0.0 < $1.0 }
                }
                var seen = Set<String>()
                var merged: [LibreTVVideo] = []
                var firstError: Error?
                for (_, result) in perType {
                    switch result {
                    case .success(let items):
                        merged.append(
                            contentsOf: items.filter { seen.insert($0.vodId).inserted })
                    case .failure(let error):
                        if firstError == nil { firstError = error }
                    }
                }
                if merged.isEmpty, let firstError {
                    throw firstError
                }
                list = merged
            }
        }
        if page == 1 {
            HomeCategoryCache.shared.storeFirstPage(category, items: list)
        }
        return list
    }
}

/// 推荐页的一个分区：一个顶级频道 + 它的 weight 前 10 条。
private struct RecommendedSection: Identifiable {
    let channel: Channel
    let videos: [Video]
    var id: Int { channel.id }
}

/// 首页滚动位置探针：内容顶部在 ScrollView 坐标系里的 minY。
private struct ScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// 每日封面当天缓存：存完整字段，命中直接拼回 LibreTVVideo 用，
/// 不再只存 id、每次打开还要拉列表对 id（对不上就换片/多拉请求）。
private struct DailyCoverCache: Codable {
    let date: String
    let items: [CachedDailyCover]
}

private struct CachedDailyCover: Codable {
    let vodId: String
    let name: String
    let pic: String?
    let year: String?
    let area: String?
    let typeName: String?
    let remarks: String?
    let providerRaw: String
    let cateType: Int?
    let sourceID: String?
    let sourceName: String?
    let sourceBaseURL: String?

    init(_ video: LibreTVVideo) {
        vodId = video.vodId
        name = video.name
        pic = video.pic
        year = video.year
        area = video.area
        typeName = video.typeName
        remarks = video.remarks
        providerRaw = video.provider.rawValue
        cateType = video.cateType
        sourceID = video.source?.id
        sourceName = video.source?.name
        sourceBaseURL = video.source?.baseURL
    }

    var video: LibreTVVideo {
        let source: LibreTVSourceInfo?
        if let sourceID, let sourceName, let sourceBaseURL {
            source = LibreTVSourceInfo(
                id: sourceID, name: sourceName, baseURL: sourceBaseURL)
        } else {
            source = nil
        }
        return LibreTVVideo(
            vodId: vodId, name: name, pic: pic, year: year, area: area,
            typeName: typeName, remarks: remarks,
            provider: LibreTVProvider(rawValue: providerRaw) ?? .cms,
            cateType: cateType, source: source)
    }
}

/// 首页 CMS 分类缓存：分类树 30 分钟、分类第一页 5 分钟，
/// 都按当前源 id+地址分键（换源不串缓存）。旧版每切一次分类、
/// 每翻一页都重拉 ac=list 分类树 + 整棵子树，切来切去请求量爆炸。
/// 线程安全靠 NSLock；拉树失败回过期缓存或空数组（调用方走
/// 不筛选兜底），失败不写缓存，下次照常重试。
private final class HomeCategoryCache {
    static let shared = HomeCategoryCache()
    private let lock = NSLock()
    private var tree: (key: String, categories: [LibreTVSourceCategory], at: Date)?
    private var firstPages: [String: (items: [LibreTVVideo], at: Date)] = [:]

    private var sourceKey: String {
        let source = LibreTVSource.currentSource
        return "\(source?.id ?? "none")|\(source?.baseURL ?? "")"
    }

    func categories() async -> [LibreTVSourceCategory] {
        let key = sourceKey
        lock.lock()
        let cached = tree
        lock.unlock()
        if let cached, cached.key == key,
           Date().timeIntervalSince(cached.at) < 30 * 60 {
            return cached.categories
        }
        do {
            let fresh = try await LibreTVSource.categories()
            if !fresh.isEmpty {
                lock.lock()
                tree = (key, fresh, Date())
                lock.unlock()
            }
            return fresh
        } catch {
            AppLog.log("[home] category tree fail: \(error.localizedDescription)")
            if let cached, cached.key == key {
                return cached.categories
            }
            return []
        }
    }

    func cachedFirstPage(_ category: LibreTVCategory) -> [LibreTVVideo]? {
        lock.lock()
        defer { lock.unlock() }
        let key = "\(sourceKey)|\(category.rawValue)"
        guard let entry = firstPages[key],
              Date().timeIntervalSince(entry.at) < 5 * 60
        else { return nil }
        return entry.items
    }

    func storeFirstPage(_ category: LibreTVCategory, items: [LibreTVVideo]) {
        guard !items.isEmpty else { return }
        lock.lock()
        firstPages["\(sourceKey)|\(category.rawValue)"] = (items, Date())
        lock.unlock()
    }
}
