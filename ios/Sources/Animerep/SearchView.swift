import SwiftUI

/// 整合搜索结果项：动漫（动漫共和国）与影视（CMS/默认路）两路结果
/// 合并在同一个网格里，点开进各自详情页。
enum UnifiedSearchItem: Identifiable {
    case anime(Video)
    case film(LibreTVVideo)

    var id: String {
        switch self {
        case .anime(let video): return "anime-\(video.id)"
        case .film(let video): return "film-\(video.source?.id ?? video.provider.rawValue)-\(video.vodId)"
        }
    }

    var badge: String {
        switch self {
        case .anime: return "动漫"
        case .film: return "影视"
        }
    }

    // MARK: - 去重（v1.0.37，用户定：同名只显示一个，不显示重复的）

    private var rawTitle: String {
        switch self {
        case .anime(let video): return video.name
        case .film(let video): return video.name
        }
    }

    /// 归一化标题：大小写/全半角折叠后只留字母数字（含汉字），
    /// 去掉空格标点。季/部等字保留，不同季不算重复。
    var normalizedTitle: String {
        let folded = rawTitle.folding(
            options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
            locale: nil)
        return String(folded.filter { $0.isLetter || $0.isNumber })
    }

    /// 年份取第一个四位数字；拿不到为 nil（不作为区分依据）。
    var dedupeYear: String? {
        let raw: String?
        switch self {
        case .anime(let video): raw = video.year
        case .film(let video): raw = video.year
        }
        guard let raw else { return nil }
        var digits = ""
        for ch in raw {
            if ch.isNumber {
                digits.append(ch)
                if digits.count == 4 { return digits }
            } else {
                digits = ""
            }
        }
        return nil
    }

    /// 类型桶：动漫/电影/电视剧/综艺/韩剧…。动漫路恒为动漫；
    /// 影视路按 typeName 认，认不出为 nil（不作为区分依据）。
    /// 同名但类型桶明确不同（如动漫版 vs 真人电视剧）保留两条。
    var dedupeBucket: String? {
        switch self {
        case .anime:
            return "动漫"
        case .film(let video):
            guard let typeName = video.typeName, !typeName.isEmpty else { return nil }
            if typeName.contains("动漫") || typeName.contains("动画") { return "动漫" }
            if typeName.contains("综艺") { return "综艺" }
            if typeName.contains("韩") { return "韩剧" }
            if typeName.contains("电影") || typeName.contains("片") { return "电影" }
            if typeName.contains("剧") { return "电视剧" }
            return nil
        }
    }

    /// 是否同一部：归一化标题相同，且年份不冲突（同年或一方缺失）、
    /// 类型桶不冲突（同桶或一方认不出）。同名不同年份保留多条。
    func isSameWork(as other: UnifiedSearchItem) -> Bool {
        guard !normalizedTitle.isEmpty,
              normalizedTitle == other.normalizedTitle else { return false }
        if let a = dedupeYear, let b = other.dedupeYear, a != b { return false }
        if let a = dedupeBucket, let b = other.dedupeBucket, a != b { return false }
        return true
    }

    /// 可达画质等级（用户定：重复的只显示画质最高的那个）。
    /// 判定口径只用已知路线能力 + 结果自带画质标签，不逐条解析直链：
    /// 动漫路能橘子/洛雪升真 4K、影视路梯子有 4K 档，两路可达等级同为 3；
    /// 标签标 4K 记 3、标 1080 记 2，取路线能力与标签的较高者。
    var qualityTier: Int {
        let label: String
        switch self {
        case .anime(let video): label = video.continu ?? ""
        case .film(let video): label = video.remarks ?? ""
        }
        let labelTier: Int
        if label.uppercased().contains("4K") {
            labelTier = 3
        } else if label.contains("1080") {
            labelTier = 2
        } else {
            labelTier = 0
        }
        return max(3, labelTier)
    }

    /// 保留优先级：先比可达画质等级，同级动漫标题优先动漫路
    /// （升 4K/登录/历史都在那条）、影视优先影视路，
    /// 再比信息完整度（封面/集数/年份）。
    var dedupeScore: Int {
        var completeness = 0
        var routePreference = 0
        switch self {
        case .anime(let video):
            routePreference = 1
            if let pic = video.pic, !pic.isEmpty { completeness += 2 }
            if video.continu?.isEmpty == false || (video.total ?? 0) > 0 { completeness += 1 }
            if dedupeYear != nil { completeness += 1 }
        case .film(let video):
            if dedupeBucket != "动漫" { routePreference = 1 }
            if let pic = video.pic, !pic.isEmpty { completeness += 2 }
            if video.remarks?.isEmpty == false { completeness += 1 }
            if dedupeYear != nil { completeness += 1 }
        }
        return qualityTier * 100 + routePreference * 10 + completeness
    }
}


/// 整合搜索状态模型（v1.0.36）：状态放 ObservableObject 里，
/// 两路结果回来在 MainActor 上追加发布。旧版把 @State 放在 View 里、
/// 用任务组子任务捕获 View 副本改状态，用户报搜索不到资源；
/// 接口本机复现两路都通（动漫《仙逆》3 条、CMS《空枪》2 条），
/// 改成模型持有状态后追加/发布路径单一可靠。
/// 影视路 provider=juzi 时橘子搜不到/失败再落回 CMS 搜；
/// 每路 15 秒超时封顶，一路慢不挡另一路先显示。
@MainActor
final class UnifiedSearchModel: ObservableObject {
    @Published private(set) var items: [UnifiedSearchItem] = []
    @Published private(set) var hasSearched = false
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var errorMessage: String?
    /// 一路失败、另一路有结果（或另一路成功但为空）时的提示：
    /// 不误报“没有找到”，明说结果可能不完整并给重试入口。
    @Published private(set) var partialFailureMessage: String?

    private var animePage = 1
    private var animeLoaded = 0
    private var animeTotal = 0
    private var filmPage = 1
    private var filmHasMore = false
    /// 影视路第一页实际命中的路：橘子还是 CMS（回落到哪个源）。
    /// 分页钉住同一路/同一源——旧版第一页橘子有结果、第二页却
    /// 去查 CMS（或第一页回落源、第二页跳回当前源），结果串页。
    private enum FilmRoute {
        case juzi
        case cms(source: LibreTVSourceInfo?)
    }
    private var filmRoute: FilmRoute?
    /// CMS 第一页条数（该源的页大小）：LibreTVSource.search 只回
    /// 数组、不暴露 pagecount，hasMore 按「本页拉满第一页的条数
    /// 才可能有下一页」判，最后一页不满就停，不再无条件翻页。
    private var filmFirstPageCount = 0
    /// 失败待重试的页码（哪路失败记哪路，重试只补那一路那一页）。
    private var retryAnimePage: Int?
    private var retryFilmPage: Int?
    private var generation = 0
    private var keyword = ""
    private var provider: LibreTVProvider = .cms
    private let pageSize = 20

    func clear() {
        generation += 1
        items = []
        hasSearched = false
        isLoading = false
        isLoadingMore = false
        errorMessage = nil
        partialFailureMessage = nil
        animePage = 1
        animeLoaded = 0
        animeTotal = 0
        filmPage = 1
        filmHasMore = false
        filmRoute = nil
        filmFirstPageCount = 0
        retryAnimePage = nil
        retryFilmPage = nil
    }

    func search(keyword raw: String, provider: LibreTVProvider) async {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        generation += 1
        let gen = generation
        keyword = key
        self.provider = provider
        items = []
        errorMessage = nil
        partialFailureMessage = nil
        hasSearched = true
        isLoading = true
        isLoadingMore = false
        animePage = 1
        animeLoaded = 0
        animeTotal = 0
        filmPage = 1
        filmHasMore = false
        filmRoute = nil
        filmFirstPageCount = 0
        retryAnimePage = nil
        retryFilmPage = nil
        AppLog.log("[search] unified start keyword=\(key) provider=\(provider.rawValue)")

        async let animeOK: Bool = searchAnime(key: key, page: 1, gen: gen)
        async let filmOK: Bool = searchFilm(key: key, page: 1, gen: gen)
        let (a, f) = await (animeOK, filmOK)
        guard gen == generation else { return }
        isLoading = false
        if !a, !f {
            errorMessage = items.isEmpty ? "搜索失败，请检查网络后重试" : nil
            partialFailureMessage = items.isEmpty ? nil : "部分来源加载失败，结果可能不完整"
        } else if !a || !f {
            // 一路失败：哪怕另一路成功但为空，也不能报“没有找到”。
            partialFailureMessage = "部分来源加载失败，结果可能不完整"
        }
        AppLog.log("[search] unified done items=\(items.count) animeOK=\(a) filmOK=\(f)")
    }

    func loadMore() async {
        guard hasSearched, !isLoading, !isLoadingMore, !keyword.isEmpty else { return }
        let wantAnime = animeLoaded < animeTotal
        let wantFilm = filmHasMore
        guard wantAnime || wantFilm else { return }
        isLoadingMore = true
        let gen = generation
        let key = keyword
        var failed = false
        if wantAnime {
            let ok = await searchAnime(key: key, page: animePage + 1, gen: gen)
            if !ok { failed = true }
        }
        if wantFilm, gen == generation {
            let ok = await searchFilm(key: key, page: filmPage + 1, gen: gen)
            if !ok { failed = true }
        }
        if gen == generation {
            isLoadingMore = false
            // 翻页一路失败：保留已显示结果 + 提示可重试，不整页报错，
            // 页码没推进，重试补同一页。
            partialFailureMessage = failed
                ? "部分来源加载失败，结果可能不完整" : partialFailureMessage
            if !failed, retryAnimePage == nil, retryFilmPage == nil {
                partialFailureMessage = nil
            }
        }
    }

    /// 只重试失败的那一路那一页（初始失败补第一页，翻页失败补该页）。
    func retryFailed() async {
        guard hasSearched, !isLoading, !isLoadingMore, !keyword.isEmpty else { return }
        guard retryAnimePage != nil || retryFilmPage != nil else { return }
        isLoadingMore = true
        let gen = generation
        let key = keyword
        if let page = retryAnimePage {
            _ = await searchAnime(key: key, page: page, gen: gen)
        }
        if let page = retryFilmPage, gen == generation {
            _ = await searchFilm(key: key, page: page, gen: gen)
        }
        guard gen == generation else { return }
        isLoadingMore = false
        if retryAnimePage == nil, retryFilmPage == nil {
            partialFailureMessage = nil
            if items.isEmpty {
                // 两路都补成功仍为空：这才是真没有结果。
                errorMessage = nil
            }
        }
    }

    /// 动漫路一页：15 秒封顶，成功追加并返回 true；失败记待重试页。
    private func searchAnime(key: String, page: Int, gen: Int) async -> Bool {
        let data = await withTimeout(15) {
            try await APIClient.shared.search(key: key, limit: self.pageSize, page: page)
        }
        guard gen == generation else { return true }
        guard let data else {
            AppLog.log("[search] anime fail/timeout page=\(page)")
            retryAnimePage = page
            return false
        }
        retryAnimePage = nil
        animePage = page
        animeTotal = data.total
        animeLoaded += data.items.count
        if data.items.isEmpty {
            // 服务端回空页：总数对不上也视为到底，不再无限翻页。
            animeTotal = animeLoaded
        }
        append(data.items.map { .anime($0) })
        AppLog.log("[search] anime page=\(page) got=\(data.items.count) total=\(data.total)")
        return true
    }

    /// 影视路一页：第一页定路（橘子优先、空/失败回落 CMS 并钉源），
    /// 后续页只走钉住的那一路/那个源，不中途换源串页。
    /// hasMore：橘子按 total 精确判；CMS 的 pagecount 接口层没暴露，
    /// 按本页是否拉满第一页条数判。失败记待重试页、不推进页码。
    private func searchFilm(key: String, page: Int, gen: Int) async -> Bool {
        // 已钉住橘子路：翻页继续橘子。
        if page > 1, case .juzi = filmRoute {
            let juzi = await withTimeout(15) {
                try await JuziSource.search(keyword: key, page: page)
            }
            guard gen == generation else { return true }
            guard let juzi else {
                AppLog.log("[search] film juzi fail/timeout page=\(page)")
                retryFilmPage = page
                return false
            }
            retryFilmPage = nil
            filmPage = page
            filmHasMore = page * 24 < juzi.total && !juzi.items.isEmpty
            append(juzi.items.map { .film($0.toLibreTVVideo()) })
            AppLog.log("[search] film juzi page=\(page) got=\(juzi.items.count) total=\(juzi.total)")
            return true
        }
        // 已钉住 CMS 路：翻页走第一页命中的那个源。
        if page > 1, case .cms(let pinned) = filmRoute {
            let list = await withTimeout(15) { () async throws -> [LibreTVVideo] in
                if let pinned {
                    return try await LibreTVSource.search(
                        keyword: key, page: page, source: pinned)
                }
                return try await LibreTVSource.search(keyword: key, page: page)
            }
            guard gen == generation else { return true }
            guard let list else {
                AppLog.log("[search] film cms fail/timeout page=\(page)")
                retryFilmPage = page
                return false
            }
            retryFilmPage = nil
            filmPage = page
            filmHasMore = filmFirstPageCount > 0 && list.count >= filmFirstPageCount
            append(list.map { .film($0) })
            AppLog.log("[search] film cms page=\(page) got=\(list.count) pinned=\(pinned?.id ?? "current")")
            return true
        }
        // 第一页定路：provider=juzi 先橘子，有结果钉橘子；
        // 橘子空/失败回落 CMS 并钉住命中的源。
        if provider == .juzi {
            let juzi = await withTimeout(15) {
                try await JuziSource.search(keyword: key, page: 1)
            }
            guard gen == generation else { return true }
            if let juzi, !juzi.items.isEmpty {
                retryFilmPage = nil
                filmRoute = .juzi
                filmPage = 1
                filmHasMore = 24 < juzi.total
                append(juzi.items.map { .film($0.toLibreTVVideo()) })
                AppLog.log("[search] film juzi got=\(juzi.items.count) total=\(juzi.total)")
                return true
            }
            AppLog.log("[search] film juzi empty/fail, fallback cms")
        }
        let list = await withTimeout(15) {
            try await LibreTVSource.search(keyword: key, page: 1)
        }
        guard gen == generation else { return true }
        guard let list else {
            AppLog.log("[search] film cms fail/timeout page=1")
            retryFilmPage = 1
            return false
        }
        retryFilmPage = nil
        filmRoute = .cms(source: list.first?.source)
        filmPage = 1
        filmFirstPageCount = list.count
        // 第一页条数未知页大小：先按可能有下一页处理，
        // 第二页回来后按拉满与否收紧（见上面 CMS 翻页分支）。
        // 第一页为空则确定没有下一页。
        filmHasMore = !list.isEmpty
        append(list.map { .film($0) })
        AppLog.log("[search] film cms page=1 got=\(list.count) pinned=\(list.first?.source?.id ?? "current")")
        return true
    }

    /// 追加并去重（v1.0.37）：同 id 跳过；同名同年份/同类型只留一条，
    /// 后到的重复条不追加，已显示的若后到路优先级更高则原地替换
    /// （同位置，不闪烁跳位）。两路先后到达与分页追加都走这里。
    private func append(_ newItems: [UnifiedSearchItem]) {
        var dropped = 0
        for item in newItems {
            if items.contains(where: { $0.id == item.id }) {
                dropped += 1
                continue
            }
            if let index = items.firstIndex(where: { $0.isSameWork(as: item) }) {
                dropped += 1
                if item.dedupeScore > items[index].dedupeScore {
                    items[index] = item
                }
                continue
            }
            items.append(item)
        }
        if dropped > 0 {
            AppLog.log("[search] dedupe dropped=\(dropped) kept=\(items.count)")
        }
    }
}

struct SearchView: View {
    @StateObject private var api = APIClient.shared
    // v1.0.4：首页搜索框点过来时用的聚焦请求位（AnimerepApp 持有，
    // 首页点搜索框置 true，聚完焦这里清掉）。
    @Binding var focusRequest: Bool
    @FocusState private var isSearchFocused: Bool
    // 影视路提供方（与首页分类共用同一选择，界面不显示选择器）。
    @AppStorage("limi.libretv.provider") private var providerRaw = "cms"
    private var provider: LibreTVProvider {
        LibreTVProvider(rawValue: providerRaw) ?? .cms
    }
    @State private var keyword = ""
    @StateObject private var model = UnifiedSearchModel()
    private var items: [UnifiedSearchItem] { model.items }
    private var hasSearched: Bool { model.hasSearched }
    private var isLoading: Bool { model.isLoading }
    private var isLoadingMore: Bool { model.isLoadingMore }
    private var errorMessage: String? { model.errorMessage }
    // v1.0.4：原版搜索页两块——热门搜索（weight 前 20 按 hits 字段取前 6，
    // 没有专用接口，名字不写死）+ 本机搜索关键词历史（UserDefaults 存，
    // 去重、最新在前、最多 20 个）。
    @State private var hotSearches: [Video] = []
    @State private var hotSearchLoaded = false
    @State private var hotSearchLoading = false
    @State private var hotSearchFailed = false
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
                // 整合搜索（v1.0.35）：不再分动漫/影视，一个搜索框两路并行查，
                // 结果合并在一个网格。搜索框样式照原版：深灰圆角长条 + 放大镜，
                // 右边红色“搜索”文字按钮。
                HStack(spacing: 8) {
                    HStack {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(Color.white.opacity(0.7))
                        TextField("搜索动漫、电影、电视剧", text: $keyword)
                            .focused($isSearchFocused)
                            .foregroundColor(.white)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.search)
                            .onSubmit { Task { await search() } }
                        if !keyword.isEmpty {
                            Button {
                                keyword = ""
                                isSearchFocused = false
                                clearResults()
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

                if isLoading, items.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage, items.isEmpty {
                    VStack(spacing: 12) {
                        ErrorBanner(message: errorMessage)
                        Button("重试") { Task { await model.retryFailed() } }
                            .fontWeight(.semibold)
                            .foregroundColor(AnimerepTokens.accent)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            .glassPill()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if hasSearched, !isLoading, items.isEmpty {
                    // 一路失败时不报“没有找到”：明说加载失败并给重试；
                    // 两路都成功且为空才是真无结果。
                    VStack(spacing: 12) {
                        Image(systemName: "magnifyingglass")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)
                        Text(model.partialFailureMessage ?? "没有找到相关内容")
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                        if model.partialFailureMessage != nil {
                            Button("重试") { Task { await model.retryFailed() } }
                                .fontWeight(.semibold)
                                .foregroundColor(AnimerepTokens.accent)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 8)
                                .glassPill()
                        }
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
                        if let partial = model.partialFailureMessage {
                            HStack(spacing: 10) {
                                Text(partial)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Spacer()
                                Button("重试") { Task { await model.retryFailed() } }
                                    .font(.caption)
                                    .fontWeight(.semibold)
                                    .foregroundColor(AnimerepTokens.accent)
                            }
                            .padding(.horizontal)
                            .padding(.bottom, 8)
                        }
                        LazyVGrid(columns: columns, spacing: 16) {
                            ForEach(items) { item in
                                resultLink(item)
                                    .onAppear {
                                        if item.id == items.last?.id {
                                            Task { await loadMore() }
                                        }
                                    }
                            }
                        }
                        .padding(.horizontal)
                        if isLoading || isLoadingMore {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                        if !items.isEmpty, !isLoading, !isLoadingMore {
                            Text("共 \(items.count) 条结果")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.bottom, 8)
                        }
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            }
            .navigationTitle("搜索")
            .navigationDestination(for: Video.self) { video in
                DetailView(video: video)
            }
            .navigationDestination(for: LibreTVVideo.self) { video in
                LibreTVDetailView(video: video)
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

    /// 结果卡：动漫/影视各自原卡片，左上角小角标区分（照卡片已有
    /// 黑胶囊角标样式），点开进各自详情页。
    @ViewBuilder
    private func resultLink(_ item: UnifiedSearchItem) -> some View {
        switch item {
        case .anime(let video):
            NavigationLink(value: video) {
                VideoCard(video: video)
                    .overlay(alignment: .topLeading) { badge(item.badge) }
            }
            .buttonStyle(.plain)
        case .film(let video):
            NavigationLink(value: video) {
                LibreTVVideoCard(video: video)
                    .overlay(alignment: .topLeading) { badge(item.badge) }
            }
            .buttonStyle(.plain)
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .fontWeight(.semibold)
            .foregroundColor(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.black.opacity(0.55), in: Capsule())
            .padding(6)
    }

    private func clearResults() {
        model.clear()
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
    /// 点词条填入关键词并立即搜。数据走真实 /app/video/list（weight 前 20
    /// 按 hits 字段本地排序取前 6），没有专用接口，名字不写死；
    /// 加载失败/为空显示空态 + 重试。
    private var hotSearchSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("热门搜索")
                .font(.animerepBody(size: AnimerepTokens.size16, weight: .bold))
                .foregroundColor(AnimerepTokens.ink)
            if hotSearches.isEmpty, hotSearchLoading {
                ProgressView()
            } else if hotSearches.isEmpty {
                HStack(spacing: 12) {
                    Text(hotSearchFailed ? "热门搜索加载失败" : "当前无热门搜索")
                        .font(.animerepBody(size: AnimerepTokens.size14))
                        .foregroundColor(.secondary)
                    Button("重试") { Task { await loadHotSearch(force: true) } }
                        .font(.animerepBody(size: AnimerepTokens.size14, weight: .semibold))
                        .foregroundColor(AnimerepTokens.accent)
                }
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

    /// 热门搜索数据：hits 不是服务端认的排序值，改拉 weight 前 20
    /// 再按条目自带 hits 字段本地降序取前 6（hits 全缺失时保原序）。
    /// 失败不置 loaded，空态区有重试按钮可再拉。
    private func loadHotSearch(force: Bool = false) async {
        guard force || !hotSearchLoaded else { return }
        guard !hotSearchLoading else { return }
        hotSearchLoading = true
        defer { hotSearchLoading = false }
        do {
            let data = try await api.videoList(sort: "weight", limit: 20, page: 1)
            let ranked = data.items.enumerated().sorted { a, b in
                let ha = a.element.hits ?? 0
                let hb = b.element.hits ?? 0
                return ha != hb ? ha > hb : a.offset < b.offset
            }.map(\.element)
            hotSearches = Array(ranked.prefix(6))
            hotSearchLoaded = true
            hotSearchFailed = false
        } catch {
            hotSearchFailed = true
            AppLog.log("[search] hot fail: \(error.localizedDescription)")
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

    // MARK: - 整合搜索（v1.0.35，状态模型 v1.0.36）

    private func search() async {
        let key = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        // 点搜索/回车/点词条都先收键盘，结果区不被键盘挡住。
        isSearchFocused = false
        saveSearchKeyword(key)
        await model.search(keyword: key, provider: provider)
    }

    private func loadMore() async {
        await model.loadMore()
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
