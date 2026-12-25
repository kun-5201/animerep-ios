import SwiftUI

/// 分类列表页（个人版）：首页目录新增的“电影”/“电视剧”入口，
/// 以及影视搜索页目录点进来都到这里。
///
/// 列表走用户自己填的 CMS 源：先按源的分类树（ac=list）找到该分类的
/// type_id、再用 videolist&t= 拉；源没给分类接口时兜底按 type_name 分。
/// 原有动漫共和国的分类与接口不动。
struct LibreTVCategoryView: View {
    let category: LibreTVCategory

    /// 影视源提供方（与搜索页共用同一选择，存在本机，
    /// 界面上不显示选择器，默认走 CMS 路）。
    @AppStorage("limi.libretv.provider") private var providerRaw = "cms"
    private var provider: LibreTVProvider {
        LibreTVProvider(rawValue: providerRaw) ?? .cms
    }

    @State private var items: [LibreTVVideo] = []
    @State private var page = 1
    @State private var hasLoaded = false
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?
    /// 还有没有下一页：某次拉回空列表就视为到底，滑到底不再请求。
    @State private var hasMorePages = true
    /// 默认路的服务端分页游标（分类接口只回全部片子的分页，
    /// 按分类字段本地过滤，游标接着上次的位置往后拉）。
    @State private var nextServerPage = 1

    private var hasSource: Bool {
        provider == .juzi || LibreTVSource.effectiveBaseURL != nil
    }

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    var body: some View {
        VStack(spacing: 0) {
            if !hasSource {
                VStack(spacing: 8) {
                    Image(systemName: "film")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                    Text("还没填影视源")
                        .foregroundColor(.secondary)
                    Text("去“我的”页 → 影视源，粘贴自己的源地址，只存本机。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage, items.isEmpty {
                VStack(spacing: 12) {
                    ErrorBanner(message: errorMessage)
                    Button("重新加载") {
                        Task { await load(page: 1) }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if hasLoaded, items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "film")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                    Text("该分类下没有内容")
                        .foregroundColor(.secondary)
                    Text("换个分类或稍后重试。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    if let errorMessage {
                        // 翻页失败：已加载的列表保留，只在顶部提示，可点重试继续翻页。
                        VStack(spacing: 8) {
                            ErrorBanner(message: errorMessage)
                            Button("重试加载更多") {
                                Task { await loadMore() }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(items) { video in
                            NavigationLink(value: video) {
                                LibreTVVideoCard(video: video)
                            }
                            .buttonStyle(.plain)
                            .onAppear {
                                if video.id == items.last?.id {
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
                }
            }
        }
        .navigationTitle(category.title)
        .task { await load(page: 1) }
    }

    private func load(page: Int) async {
        guard hasSource else { return }
        if page == 1 {
            guard !hasLoaded else { return }
            isLoading = true
        } else {
            isLoadingMore = true
        }
        errorMessage = nil
        do {
            let list: [LibreTVVideo]
            // 韩剧、综艺只走 CMS 路：默认路（Juzi）分类字段只有电影/电视剧，
            // 没有韩剧/综艺可过滤，硬走会把全部电视剧冒充。
            if provider == .juzi, category != .korean, category != .variety {
                // 默认路没有分类树：分类接口回全部片子的分页，
                // 按服务端给的分类字段本地过滤出电影 / 电视剧。
                let (found, next) = try await JuziSource.categoryVideos(
                    for: category, startingAt: page == 1 ? 1 : nextServerPage)
                nextServerPage = next
                list = found.map { $0.toLibreTVVideo() }
            } else {
                list = try await LibreTVSource.categoryVideos(for: category, page: page)
            }
            if page == 1 {
                items = list
                hasLoaded = true
            } else {
                var seen = Set(items.map(\.id))
                items.append(contentsOf: list.filter { seen.insert($0.id).inserted })
            }
            if list.isEmpty { hasMorePages = false }
            self.page = page
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
        isLoadingMore = false
    }

    private func loadMore() async {
        guard !isLoading, !isLoadingMore, hasLoaded, hasMorePages else { return }
        await load(page: page + 1)
    }
}
