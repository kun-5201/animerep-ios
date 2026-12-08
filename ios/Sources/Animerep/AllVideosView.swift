import SwiftUI

/// “全部视频”筛选页：按用户发的原版截图——深色页，顶部返回 + 居中红色标题；
/// 四行筛选（类型 / 地区 / 年份 / 排序），下面三列竖版卡片网格。
///
/// 筛选全部走真实接口（见 GAP_AUDIT.md §14）：
/// - 列表 GET /app/video/list?channel&type&area&year&sort&limit&page，Dart 反编译
///   （more_page.dart）与线上实测都确认支持这 7 个参数。
/// - 选项列表取 /app/channel/ 每频道带的 types/areas/years；不传 channel 时按
///   全部频道合并（去重、保序；年份按数字倒序；空字符串地区去掉）。
/// - 排序：最新 addtime（默认，原版该页默认也是 addtime）、最热 hits、高分 stars，
///   三个值都实测回 20000 且顺序不同；weight 是首页列表的默认值，本页不用。
struct AllVideosView: View {
    /// 当前频道（首页选中的频道）；nil = 全部频道。
    let channel: Channel?
    let allChannels: [Channel]

    @StateObject private var api = APIClient.shared
    @State private var videos: [Video] = []
    @State private var total = 0
    @State private var page = 1
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?

    @State private var selectedType: String?
    @State private var selectedArea: String?
    @State private var selectedYear: String?
    @State private var selectedSort = "addtime"

    private let pageSize = 21 // 三列网格，每页 21 张
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 3)

    private let bg = AnimerepTokens.darkBackground
    private let card = AnimerepTokens.darkCard
    private let text = AnimerepTokens.darkText
    private let text2 = AnimerepTokens.darkText2
    private let accent = AnimerepTokens.accent

    /// 类型选项：有频道用该频道的 types；全部频道时合并去重（保序）。
    private var typeOptions: [String] {
        merged(from: \.types)
    }

    /// 地区选项：空字符串去掉；全部是空时该行不显示。
    private var areaOptions: [String] {
        merged(from: \.areas).filter { !$0.isEmpty }
    }

    /// 年份选项：按数字倒序。
    private var yearOptions: [String] {
        merged(from: \.years).sorted { (Int($0) ?? 0) > (Int($1) ?? 0) }
    }

    private var sortOptions: [(name: String, value: String)] {
        [("最新", "addtime"), ("最热", "hits"), ("高分", "stars")]
    }

    private func merged(from keyPath: KeyPath<Channel, [String]?>) -> [String] {
        let sources = channel.map { [$0] } ?? allChannels
        var seen = Set<String>()
        var out: [String] = []
        for ch in sources {
            for value in ch[keyPath: keyPath] ?? [] where !seen.contains(value) {
                seen.insert(value)
                out.append(value)
            }
        }
        return out
    }

    var body: some View {
        ZStack {
            bg.ignoresSafeArea()
            VStack(spacing: 0) {
                filterRows
                content
            }
        }
        .preferredColorScheme(.dark)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text("全部视频")
                    .font(.animerepDisplay(size: AnimerepTokens.size20, weight: .bold))
                    .foregroundColor(accent)
            }
        }
        .toolbarBackground(bg, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .task { await reload() }
        .refreshable { await reload() }
        .onChange(of: selectedType) { _ in Task { await reload() } }
        .onChange(of: selectedArea) { _ in Task { await reload() } }
        .onChange(of: selectedYear) { _ in Task { await reload() } }
        .onChange(of: selectedSort) { _ in Task { await reload() } }
    }

    // MARK: - 筛选行

    private var filterRows: some View {
        VStack(spacing: 10) {
            filterRow(label: "类型", allName: "全部类型", options: typeOptions,
                      selected: selectedType) { selectedType = $0 }
            if !areaOptions.isEmpty {
                filterRow(label: "地区", allName: "全部地区", options: areaOptions,
                          selected: selectedArea) { selectedArea = $0 }
            }
            filterRow(label: "年份", allName: "全部年份", options: yearOptions,
                      selected: selectedYear) { selectedYear = $0 }
            filterRow(label: "排序", allName: nil, options: sortOptions.map(\.name),
                      selected: sortOptions.first { $0.value == selectedSort }?.name) { name in
                if let value = sortOptions.first(where: { $0.name == name })?.value {
                    selectedSort = value
                }
            }
        }
        .padding(.vertical, 12)
    }

    private func filterRow(
        label: String, allName: String?, options: [String],
        selected: String?, onSelect: @escaping (String?) -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.animerepBody(size: AnimerepTokens.size14, weight: .semibold))
                .foregroundColor(text2)
                .frame(width: 36, alignment: .leading)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if let allName {
                        filterPill(name: allName, selected: selected == nil) {
                            onSelect(nil)
                        }
                    }
                    ForEach(options, id: \.self) { option in
                        filterPill(name: option, selected: selected == option) {
                            onSelect(option)
                        }
                    }
                }
            }
        }
        .padding(.horizontal)
    }

    private func filterPill(name: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(name)
                .font(.animerepBody(size: AnimerepTokens.size14, weight: selected ? .semibold : .regular))
                .foregroundColor(selected ? accent : text2)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                // 选中红描边 + 红字（原版截图样式）；玻璃是效果层，颜色结构不动。
                .glassChipTinted(selected ? accent.opacity(0.25) : card, cornerRadius: AnimerepTokens.radius10)
                .overlay(
                    RoundedRectangle(cornerRadius: AnimerepTokens.radius10)
                        .stroke(selected ? accent : Color.clear, lineWidth: 1.5)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 结果网格

    private var content: some View {
        Group {
            if isLoading, videos.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage {
                VStack(spacing: 12) {
                    Text(errorMessage)
                        .foregroundColor(text2)
                    Button("重试") { Task { await reload() } }
                        .fontWeight(.semibold)
                        .foregroundColor(accent)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassPill()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if videos.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tv")
                        .font(.largeTitle)
                        .foregroundColor(text2)
                    Text("没有找到相关内容")
                        .foregroundColor(text2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(videos) { video in
                            NavigationLink(value: video) {
                                compactCard(video: video)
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
                    .padding(.top, 4)
                    if isLoadingMore {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    if videos.count < total {
                        Text("共 \(total) 部")
                            .font(.animerepBody(size: AnimerepTokens.size12))
                            .foregroundColor(text2)
                            .frame(maxWidth: .infinity)
                            .padding(.bottom, 12)
                    }
                }
            }
        }
    }

    /// 三列紧凑卡：竖版 3:4 封面 + 图内更新角标 + 单行标题。
    private func compactCard(video: Video) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            CoverImage(urlString: video.pic, aspect: 3.0 / 4.0)
                .clipShape(RoundedRectangle(cornerRadius: AnimerepTokens.radius14))
                .overlay(alignment: .bottomLeading) {
                    if let continu = video.continu, !continu.isEmpty {
                        Text(continu)
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .glassPill()
                            .padding(6)
                    }
                }
            Text(video.name)
                .font(.animerepBody(size: AnimerepTokens.size13, weight: .medium))
                .foregroundColor(text)
                .lineLimit(1)
        }
        .clipped()
    }

    // MARK: - 加载

    private func reload() async {
        isLoading = true
        errorMessage = nil
        page = 1
        do {
            let data = try await api.videoList(
                channel: channel?.id, type: selectedType, area: selectedArea,
                year: selectedYear, sort: selectedSort, limit: pageSize, page: 1)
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
            let data = try await api.videoList(
                channel: channel?.id, type: selectedType, area: selectedArea,
                year: selectedYear, sort: selectedSort, limit: pageSize, page: next)
            page = next
            videos.append(contentsOf: data.items)
            total = data.total
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoadingMore = false
    }
}
