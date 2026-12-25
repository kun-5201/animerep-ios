import SwiftUI

/// 历史行点按进详情页的导航目标：带上历史记的那一集（part / play 源）
/// 与看到的时间点，进详情页后默认选中那一集并从该时间点续播。
struct HistoryPlayTarget: Identifiable, Hashable {
    let id = UUID()
    let video: Video
    let part: String?
    let play: String?
    let resumeTime: Int
}

/// 本机影视历史行的导航目标：进影视详情页（LibreTVDetailView），
/// 不是动漫共和国详情页；默认选中历史记的那一集并从该时间点续播。
/// 之前本地历史不管动漫还是影视都走 HistoryPlayTarget 进动漫详情，
/// 影视的 id 在动漫体系里根本不存在，点按看到的就是动漫共和国的数据、
/// 播不了——这就是错路由，修掉。
struct HistoryLibreTVTarget: Identifiable, Hashable {
    let id = UUID()
    let video: LibreTVVideo
    let part: String?
    let resumeTime: Int
}

struct HistoryView: View {
    @StateObject private var api = APIClient.shared
    @State private var serverItems: [HistoryItem] = []
    @State private var localItems: [LocalHistoryItem] = []
    @State private var page = 1
    @State private var serverTotal: Int?
    @State private var hasMoreServer = false
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?
    /// 删除/清空等操作失败的轻提示（底部横幅，几秒消失）：
    /// 不再把整页换成错误页，已显示的历史留着。
    @State private var actionMessage: String?
    /// 加载代次：登录态切换/下拉刷新时旧请求回来不覆盖新列表。
    @State private var generation = 0
    @State private var showLogin = false
    // v1.0.4：行点按进详情页用 NavigationPath 编程式导航——
    // navigationDestination(item:) 要 iOS 17+，本 App 最低 16.2，
    // 用 path.append + navigationDestination(for:)（iOS 16 可用），
    // 行样式也不变（不用 NavigationLink，不会多出 chevron）。
    @State private var navPath = NavigationPath()

    private let pageSize = 20

    var body: some View {
        NavigationStack(path: $navPath) {
            Group {
                if api.isLoggedIn {
                    serverList
                } else {
                    localList
                }
            }
            .navigationTitle("观看历史")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    // 点“清空”就是清空，不弹确认框。登录时服务端+本机
                    // 一起清，所以任一边有内容就出按钮。
                    if !serverItems.isEmpty || !localItems.isEmpty {
                        Button("清空") { Task { await clearAll() } }
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if let actionMessage {
                    Text(actionMessage)
                        .font(.subheadline)
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.75), in: Capsule())
                        .padding(.bottom, 24)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: actionMessage)
            .sheet(isPresented: $showLogin) {
                LoginView()
            }
            .task { await load() }
            .onChange(of: api.isLoggedIn) { _ in
                Task { await load() }
            }
            .refreshable { await load() }
            .navigationDestination(for: HistoryPlayTarget.self) { target in
                DetailView(
                    video: target.video,
                    initialPart: target.part,
                    initialPlay: target.play,
                    resumeTime: Double(target.resumeTime),
                    autoPlay: true
                )
            }
            .navigationDestination(for: HistoryLibreTVTarget.self) { target in
                LibreTVDetailView(
                    video: target.video,
                    initialPart: target.part,
                    resumeTime: Double(target.resumeTime),
                    autoPlay: true
                )
            }
        }
    }

    /// 本机影视历史（直连播过的电影/电视剧）：登录时也显示在服务端
    /// 历史上面，点按回影视详情续播；只写本机，不动服务端历史。
    private var directLocalItems: [LocalHistoryItem] {
        localItems.filter(\.isLibreTV)
    }

    private var serverList: some View {
        Group {
            if isLoading, serverItems.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage {
                VStack(spacing: 12) {
                    Text(errorMessage)
                        .foregroundColor(.secondary)
                    Button("重试") { Task { await load() } }
                        .fontWeight(.semibold)
                        .foregroundColor(AnimerepTokens.accent)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassPill()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if serverItems.isEmpty, directLocalItems.isEmpty {
                emptyView(text: "暂无观看历史")
            } else {
                List {
                    if !directLocalItems.isEmpty {
                        Section("本机影视") {
                            ForEach(directLocalItems) { item in
                                historyRow(
                                    name: item.name,
                                    pic: item.pic,
                                    part: item.part,
                                    timePoint: item.timePoint
                                )
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if let target = libreTVTarget(for: item) {
                                        navPath.append(target)
                                    }
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        LocalHistoryStore.delete(item)
                                        localItems = LocalHistoryStore.load()
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                    ForEach(serverItems, id: \.historyRowKey) { item in
                        historyRow(
                            name: item.videoName.isEmpty ? "未知视频" : item.videoName,
                            pic: item.videoPic,
                            part: item.part,
                            timePoint: item.time_point
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            // 服务端历史：有嵌套 video 直接用；没有就按 vid 构造
                            // 最小 Video 进详情页（详情页自己按 id 拉详情）。
                            // vid 也没有的行点按无反应（拉不到详情，不编假数据）。
                            if let target = serverTarget(for: item) {
                                navPath.append(target)
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                Task { await deleteItem(item) }
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                        .onAppear {
                            if item.historyRowKey == serverItems.last?.historyRowKey {
                                Task { await loadMore() }
                            }
                        }
                    }
                    if isLoadingMore {
                        HStack {
                            Spacer()
                            ProgressView()
                            Spacer()
                        }
                    } else if hasMoreServer {
                        Button("加载更多") { Task { await loadMore() } }
                            .frame(maxWidth: .infinity)
                    } else if let serverTotal, serverTotal > 0 {
                        Text("共 \(serverTotal) 条")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity)
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private var localList: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "info.circle")
                    .foregroundColor(.secondary)
                Text("未登录，仅显示本机历史；登录后同步服务端历史。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Button("登录") { showLogin = true }
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(AnimerepTokens.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .glassPill()
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            if localItems.isEmpty {
                emptyView(text: "暂无观看历史")
            } else {
                List {
                    ForEach(localItems) { item in
                        historyRow(
                            name: item.name,
                            pic: item.pic,
                            part: item.part,
                            timePoint: item.timePoint
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            // 影视历史回影视详情续播，动漫历史回动漫详情。
                            if let target = libreTVTarget(for: item) {
                                navPath.append(target)
                            } else {
                                navPath.append(localTarget(for: item))
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                LocalHistoryStore.delete(item)
                                localItems = LocalHistoryStore.load()
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private func historyRow(name: String, pic: String?, part: String?, timePoint: Int?) -> some View {
        HStack(spacing: 12) {
            CoverImage(urlString: pic, aspect: 3.0 / 4.0)
                .frame(width: 54)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(name)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    if let part, !part.isEmpty {
                        Text(part)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    if let timePoint, timePoint > 0 {
                        Text("看到 \(formatTime(timePoint))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    // 源名不显示：历史行只显示片名/集数/看到哪，
                    // 源只在内部留着（点按续播时靠它回同一源的详情）。
                }
            }
            Spacer()
        }
        .padding(.vertical, 4)
    }

    /// 服务端历史行 → 导航目标：嵌套 video 有就直接用；没有但 vid 有值时
    /// 构造最小 Video（id / name / pic），详情页按 id 拉详情。vid 也没有
    /// 的行回 nil，点按无反应（不编假数据）。
    private func serverTarget(for item: HistoryItem) -> HistoryPlayTarget? {
        guard item.videoId > 0 else { return nil }
        let video = item.video ?? Video(
            id: item.videoId,
            cid: nil,
            name: item.videoName.isEmpty ? "未知视频" : item.videoName,
            ename: nil,
            area: nil,
            year: nil,
            continu: nil,
            total: nil,
            isend: nil,
            pic: item.videoPic,
            type: nil,
            content: nil,
            actor: nil,
            director: nil,
            hits: nil,
            updated_at: nil,
            ischarge: nil,
            gold: nil
        )
        return HistoryPlayTarget(
            video: video, part: item.part, play: item.play,
            resumeTime: item.time_point ?? 0)
    }

    /// 本机影视历史行 → 导航目标：按存的 provider/vodId 拼回
    /// LibreTVVideo，进影视详情页续播。不是影视（旧动漫数据）回 nil，
    /// 调用方走原来的 HistoryPlayTarget 进动漫详情。
    /// 存了源地址时把源也带上：详情必须走同一源拿（不同源的 vod_id
    /// 可能撞号），续播才不会串到别的源去。
    private func libreTVTarget(for item: LocalHistoryItem) -> HistoryLibreTVTarget? {
        guard item.isLibreTV, let vodId = item.vodId else { return nil }
        let provider = LibreTVProvider(rawValue: item.providerRaw ?? "") ?? .juzi
        let source: LibreTVSourceInfo?
        if let baseURL = item.sourceBaseURL, !baseURL.isEmpty {
            source = LibreTVSourceInfo(
                id: item.sourceName ?? "custom",
                name: item.sourceName ?? "自定义源",
                baseURL: baseURL)
        } else {
            source = nil
        }
        return HistoryLibreTVTarget(
            video: LibreTVVideo(
                vodId: vodId, name: item.name, pic: item.pic,
                typeName: item.typeName, provider: provider, cateType: item.cateType,
                source: source),
            part: item.part.isEmpty ? nil : item.part,
            resumeTime: item.timePoint)
    }

    /// 本机历史行 → 导航目标：用 vid / name / pic 构造最小 Video 进详情页。
    private func localTarget(for item: LocalHistoryItem) -> HistoryPlayTarget {
        HistoryPlayTarget(
            video: Video(
                id: item.vid,
                cid: nil,
                name: item.name,
                ename: nil,
                area: nil,
                year: nil,
                continu: nil,
                total: nil,
                isend: nil,
                pic: item.pic,
                type: nil,
                content: nil,
                actor: nil,
                director: nil,
                hits: nil,
                updated_at: nil,
                ischarge: nil,
                gold: nil
            ),
            part: item.part, play: item.play, resumeTime: item.timePoint)
    }

    private func emptyView(text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "clock")
                .font(.largeTitle)
                .foregroundColor(.secondary)
            Text(text)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func formatTime(_ seconds: Int) -> String {
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        let s = seconds % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    private func load() async {
        generation += 1
        let gen = generation
        // 本机历史不管登不登录都加载：登录时本机影视那一段也要显示在
        // 服务端历史上面；未登录时整页就是本机历史。
        localItems = LocalHistoryStore.load()
        guard api.isLoggedIn else {
            serverItems = []
            serverTotal = nil
            hasMoreServer = false
            errorMessage = nil
            return
        }
        isLoading = true
        isLoadingMore = false
        errorMessage = nil
        do {
            let result = try await api.historyList(limit: pageSize, page: 1)
            guard gen == generation else { return }
            serverItems = result.items
            serverTotal = result.total
            page = 1
            hasMoreServer = result.total.map { result.items.count < $0 }
                ?? (result.items.count >= pageSize)
        } catch {
            guard gen == generation else { return }
            // 已有内容（含本机影视段）时刷新失败不整页报错，
            // 留旧列表 + 轻提示；全空才出整页错误+重试。
            if serverItems.isEmpty, directLocalItems.isEmpty {
                errorMessage = error.localizedDescription
            } else {
                showActionMessage("刷新失败：\(error.localizedDescription)")
            }
        }
        if gen == generation { isLoading = false }
    }

    /// 服务端历史分页：滑到底/点“加载更多”拉下一页（旧版只拉前 20 条，
    /// 20 条之前的历史永远看不到）。失败不整页报错、页码不推进可重试。
    private func loadMore() async {
        guard api.isLoggedIn, hasMoreServer, !isLoading, !isLoadingMore else { return }
        let gen = generation
        isLoadingMore = true
        do {
            let next = page + 1
            let result = try await api.historyList(limit: pageSize, page: next)
            guard gen == generation else { return }
            page = next
            var seen = Set(serverItems.map(\.historyRowKey))
            serverItems.append(
                contentsOf: result.items.filter { seen.insert($0.historyRowKey).inserted })
            if let total = result.total {
                serverTotal = total
                hasMoreServer = serverItems.count < total
            } else {
                hasMoreServer = result.items.count >= pageSize
            }
            if result.items.isEmpty { hasMoreServer = false }
        } catch {
            guard gen == generation else { return }
            showActionMessage("加载更多失败：\(error.localizedDescription)")
        }
        if gen == generation { isLoadingMore = false }
    }

    private func deleteItem(_ item: HistoryItem) async {
        guard let id = item.id else {
            showActionMessage("这条历史没有服务端 id，无法删除")
            return
        }
        do {
            try await api.deleteHistory(ids: [id])
            serverItems.removeAll { $0.id == id }
            if let total = serverTotal, total > 0 {
                serverTotal = total - 1
            }
        } catch {
            // 删除失败只轻提示，列表原样留着，不整页换错误页。
            showActionMessage("删除失败：\(error.localizedDescription)")
        }
    }

    /// 清空：登录时服务端 + 本机一起清（旧版只清服务端，
    /// 本机影视那段还留着，像没清干净）。服务端失败时本机照清、
    /// 服务端列表留着并轻提示，不假装全清了。
    private func clearAll() async {
        LocalHistoryStore.clear()
        localItems = []
        guard api.isLoggedIn else { return }
        do {
            try await api.clearHistory()
            serverItems = []
            serverTotal = 0
            hasMoreServer = false
            page = 1
        } catch {
            showActionMessage("服务端清空失败：\(error.localizedDescription)")
        }
    }

    private func showActionMessage(_ message: String) {
        actionMessage = message
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if actionMessage == message {
                actionMessage = nil
            }
        }
    }
}
