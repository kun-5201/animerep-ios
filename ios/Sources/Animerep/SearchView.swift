import SwiftUI

struct SearchView: View {
    @StateObject private var api = APIClient.shared
    // v1.0.4：首页搜索框点过来时用的聚焦请求位（AnimerepApp 持有，
    // 首页点搜索框置 true，聚完焦这里清掉）。
    @Binding var focusRequest: Bool
    @FocusState private var isSearchFocused: Bool
    @State private var keyword = ""
    @State private var results: [Video] = []
    @State private var total = 0
    @State private var page = 1
    @State private var hasSearched = false
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?
    // v1.0.4：原版搜索页两块——热门搜索（/app/video/list 按 hits 排序取前 6，
    // 没有专用接口，名字不写死）+ 本机搜索关键词历史（UserDefaults 存，
    // 去重、最新在前、最多 20 个）。
    @State private var hotSearches: [Video] = []
    @State private var hotSearchLoaded = false
    @State private var searchHistory: [String] = []

    private let searchHistoryKey = "animerep.searchHistory"
    private let searchHistoryMax = 20

    init(focusRequest: Binding<Bool> = .constant(false)) {
        self._focusRequest = focusRequest
    }

    private let pageSize = 20
    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // 搜索框按原版：深灰圆角长条 + 放大镜，右边红色“搜索”文字按钮
                //（我们是底部 tab 页，没有上一页可回，不画假返回箭头）。
                HStack(spacing: 8) {
                    HStack {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(Color.white.opacity(0.7))
                        TextField("搜索番名", text: $keyword)
                            .focused($isSearchFocused)
                            .foregroundColor(.white)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onSubmit { Task { await search() } }
                        if !keyword.isEmpty {
                            Button {
                                keyword = ""
                                results = []
                                hasSearched = false
                                total = 0
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(Color.white.opacity(0.7))
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(AnimerepTokens.darkCard)
                    .clipShape(RoundedRectangle(cornerRadius: AnimerepTokens.radius20))
                    Button("搜索") {
                        Task { await search() }
                    }
                    .fontWeight(.semibold)
                    .foregroundColor(AnimerepTokens.accent)
                }
                .padding()

                if isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    ErrorBanner(message: errorMessage)
                } else if hasSearched, results.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)
                        Text("没有找到相关内容")
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !hasSearched {
                    // 未搜状态：原版两块——热门搜索 + 历史记录（点词条直接搜）；
                    // 有结果时只显示结果。
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            hotSearchSection
                            if !searchHistory.isEmpty {
                                searchHistorySection
                            }
                        }
                        .padding(.vertical, 8)
                    }
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 16) {
                            ForEach(results) { video in
                                NavigationLink(value: video) {
                                    VideoCard(video: video)
                                }
                                .buttonStyle(.plain)
                                .onAppear {
                                    if video.id == results.last?.id {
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
                        if !results.isEmpty {
                            Text("共 \(total) 条结果")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.bottom, 8)
                        }
                    }
                }
            }
            .navigationTitle("搜索")
            .navigationDestination(for: Video.self) { video in
                DetailView(video: video)
            }
            .task {
                loadSearchHistory()
                await loadHotSearch()
            }
            .onAppear {
                // 首页点搜索框切过来时：请求位还在就聚焦（切 tab 时
                // 本页可能刚创建，onChange 还没挂上，onAppear 兜底）。
                if focusRequest { focusSearchField() }
            }
            .onChange(of: focusRequest) { newValue in
                if newValue { focusSearchField() }
            }
        }
    }

    /// 首页搜索框点过来时聚焦输入框：切 tab 后视图刚出现，直接聚焦可能丢，
    /// 晚一拍再聚焦；聚完把请求位清掉。
    private func focusSearchField() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 150_000_000)
            isSearchFocused = true
            focusRequest = false
        }
    }

    // MARK: - 热门搜索（v1.0.4，按原版搜索页）

    /// 热门搜索：两列排名，前三名彩色数字块（1 红、2 橙、3 黄），后面灰色数字；
    /// 点词条填入关键词并立即搜。数据走真实 /app/video/list 按 hits 排序取前 6，
    /// 没有专用接口，名字不写死；取不到或为空显示原版空态“当前无热门搜索”。
    private var hotSearchSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("热门搜索")
                .font(.animerepBody(size: AnimerepTokens.size16, weight: .bold))
                .foregroundColor(AnimerepTokens.ink)
            if hotSearches.isEmpty {
                Text("当前无热门搜索")
                    .font(.animerepBody(size: AnimerepTokens.size14))
                    .foregroundColor(.secondary)
            } else {
                LazyVGrid(
                    columns: [GridItem(.flexible()), GridItem(.flexible())],
                    alignment: .leading, spacing: 12
                ) {
                    ForEach(Array(hotSearches.enumerated()), id: \.element.id) { index, video in
                        Button {
                            keyword = video.name
                            Task { await search() }
                        } label: {
                            HStack(spacing: 8) {
                                Text("\(index + 1)")
                                    .font(.animerepBody(size: AnimerepTokens.size13, weight: .bold))
                                    .foregroundColor(hotRankTextColor(index))
                                    .frame(width: 20, height: 20)
                                    .background(
                                        hotRankColor(index),
                                        in: RoundedRectangle(cornerRadius: 5))
                                Text(video.name)
                                    .font(.animerepBody(size: AnimerepTokens.size14))
                                    .foregroundColor(AnimerepTokens.ink)
                                    .lineLimit(1)
                                Spacer()
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal)
    }

    private func hotRankColor(_ index: Int) -> Color {
        switch index {
        case 0: return AnimerepTokens.accent
        case 1: return Color.orange
        case 2: return Color.yellow
        default: return Color.black.opacity(0.08)
        }
    }

    private func hotRankTextColor(_ index: Int) -> Color {
        // 黄底配白字看不清，用墨色；红/橙底配白字，灰底配次级墨色。
        if index == 2 { return AnimerepTokens.ink }
        if index < 3 { return .white }
        return AnimerepTokens.ink2
    }

    private func loadHotSearch() async {
        guard !hotSearchLoaded else { return }
        hotSearchLoaded = true
        if let data = try? await api.videoList(sort: "hits", limit: 6, page: 1) {
            hotSearches = data.items
        }
    }

    // MARK: - 搜索历史（v1.0.4，本机关键词）

    /// 历史记录：灰色圆角词条 chips（自动换行），点词条填入并立即搜；
    /// 右上角垃圾桶直接清空（原版就是直接清，不弹确认）。
    private var searchHistorySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("历史记录")
                    .font(.animerepBody(size: AnimerepTokens.size16, weight: .bold))
                    .foregroundColor(AnimerepTokens.ink)
                Spacer()
                Button {
                    clearSearchHistory()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
            }
            FlowLayout(spacing: 8) {
                ForEach(searchHistory, id: \.self) { word in
                    Button {
                        keyword = word
                        Task { await search() }
                    } label: {
                        Text(word)
                            .font(.animerepBody(size: AnimerepTokens.size14))
                            .foregroundColor(AnimerepTokens.ink)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color.black.opacity(0.07), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal)
    }

    private func loadSearchHistory() {
        searchHistory = UserDefaults.standard.stringArray(forKey: searchHistoryKey) ?? []
    }

    /// 每次成功搜索后记关键词：去重、最新在前、最多 20 个。
    private func saveSearchKeyword(_ word: String) {
        let key = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        var list = searchHistory.filter { $0 != key }
        list.insert(key, at: 0)
        if list.count > searchHistoryMax { list = Array(list.prefix(searchHistoryMax)) }
        searchHistory = list
        UserDefaults.standard.set(list, forKey: searchHistoryKey)
    }

    private func clearSearchHistory() {
        searchHistory = []
        UserDefaults.standard.removeObject(forKey: searchHistoryKey)
    }

    private func search() async {
        let key = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        isLoading = true
        errorMessage = nil
        page = 1
        do {
            let data = try await api.search(key: key, limit: pageSize, page: 1)
            results = data.items
            total = data.total
            hasSearched = true
            saveSearchKeyword(key)
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func loadMore() async {
        guard !isLoading, !isLoadingMore, results.count < total else { return }
        isLoadingMore = true
        do {
            let next = page + 1
            let data = try await api.search(key: keyword, limit: pageSize, page: next)
            page = next
            results.append(contentsOf: data.items)
            total = data.total
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoadingMore = false
    }
}

/// 简单流式布局：历史记录 chips 按宽度自动换行（iOS 16+ Layout 协议）。
private struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(
        proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) -> CGSize {
        let width = proposal.width ?? 0
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }
            lineHeight = max(lineHeight, size.height)
            x += size.width + spacing
        }
        return CGSize(width: width, height: y + lineHeight)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + spacing
                lineHeight = 0
            }
            sub.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            lineHeight = max(lineHeight, size.height)
            x += size.width + spacing
        }
    }
}
