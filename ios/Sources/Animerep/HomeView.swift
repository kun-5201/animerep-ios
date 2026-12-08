import SwiftUI

/// 首页：按用户发的 4 张原版截图改版，设计语言按 lizikun 的 token 来
/// （纸面底、墨色字、lizikun 字号/圆角级数；频道选中态粉色液态玻璃按用户 10:50 定）。
/// 顶部大标题是页面内容的第一行（不是导航标题），标题文字是“limi”。
/// 轮播是用户给的 4 个内置 HEVC 视频（静音自动循环播），不再用 /app/banners/ 的图。
struct HomeView: View {
    @StateObject private var api = APIClient.shared
    @StateObject private var carousel = CarouselPlayerManager()
    @State private var channels: [Channel] = []
    @State private var videos: [Video] = []
    @State private var total = 0
    @State private var page = 1
    @State private var selectedChannel: Int?
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?
    @State private var carouselSelection = 0
    @State private var fullscreenVideo: FullscreenCarouselItem?
    @State private var showAllVideos = false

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
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("limi")
                        .font(.animerepDisplay(size: AnimerepTokens.size39, weight: .bold))
                        .foregroundColor(AnimerepTokens.ink)
                        .padding(.horizontal)
                        .padding(.top, 32)
                    videoCarousel
                    channelChips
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
            .background(AnimerepTokens.paper)
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Video.self) { video in
                DetailView(video: video)
            }
            .navigationDestination(isPresented: $showAllVideos) {
                AllVideosView(
                    channel: selectedChannel.flatMap { id in channels.first { $0.id == id } },
                    allChannels: channels)
            }
            .refreshable { await reload() }
            .task { await initialLoad() }
            .onAppear { carousel.play(index: carouselSelection) }
            .onDisappear { carousel.pauseAll() }
            .onChange(of: carouselSelection) { newValue in
                carousel.play(index: newValue)
            }
            .fullScreenCover(item: $fullscreenVideo) { item in
                FullscreenVideoPlayer(url: item.url, startTime: item.startTime)
            }
            .overlay {
                if isLoading, videos.isEmpty {
                    ProgressView()
                }
            }
            .alert("提示", isPresented: .constant(errorMessage != nil)) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    /// 视频轮播：16:9 圆角卡片 + 底部居中小圆点；只放视频画面，不加标题。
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
                channelChip(id: nil, name: "全部")
                ForEach(channels) { channel in
                    channelChip(id: channel.id, name: channel.name)
                }
                // “全部视频”筛选页入口：带当前选中的频道进去（未选即全部频道）。
                Button {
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
        let selected = selectedChannel == id
        return Button {
            guard selectedChannel != id else { return }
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

    private func initialLoad() async {
        if !videos.isEmpty { return }
        await reload()
        if let list = try? await api.channels() {
            channels = list
        }
    }

    private func reload() async {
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
        guard !isLoading, !isLoadingMore, videos.count < total else { return }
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
        isLoadingMore = false
    }
}
