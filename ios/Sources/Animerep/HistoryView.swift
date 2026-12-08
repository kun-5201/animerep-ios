import SwiftUI

struct HistoryView: View {
    @StateObject private var api = APIClient.shared
    @State private var serverItems: [HistoryItem] = []
    @State private var localItems: [LocalHistoryItem] = []
    @State private var page = 1
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showClearConfirm = false
    @State private var showLogin = false

    private let pageSize = 20

    var body: some View {
        NavigationStack {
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
                    if api.isLoggedIn, !serverItems.isEmpty {
                        Button("清空") { showClearConfirm = true }
                    } else if !api.isLoggedIn, !localItems.isEmpty {
                        Button("清空") { showClearConfirm = true }
                    }
                }
            }
            .confirmationDialog(
                "清空观看历史？", isPresented: $showClearConfirm, titleVisibility: .visible
            ) {
                Button("清空", role: .destructive) {
                    Task { await clearAll() }
                }
                Button("取消", role: .cancel) {}
            }
            .sheet(isPresented: $showLogin) {
                LoginView()
            }
            .task { await load() }
            .onChange(of: api.isLoggedIn) { _ in
                Task { await load() }
            }
            .refreshable { await load() }
        }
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
            } else if serverItems.isEmpty {
                emptyView(text: "暂无观看历史")
            } else {
                List {
                    ForEach(serverItems, id: \.itemId) { item in
                        historyRow(
                            name: item.videoName.isEmpty ? "未知视频" : item.videoName,
                            pic: item.videoPic,
                            part: item.part,
                            timePoint: item.time_point
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                Task { await deleteItem(item) }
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
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                LocalHistoryStore.delete(vid: item.vid, part: item.part)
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
                }
            }
            Spacer()
        }
        .padding(.vertical, 4)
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
        if api.isLoggedIn {
            isLoading = true
            errorMessage = nil
            do {
                serverItems = try await api.historyList(limit: pageSize, page: 1)
                page = 1
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        } else {
            localItems = LocalHistoryStore.load()
        }
    }

    private func deleteItem(_ item: HistoryItem) async {
        guard let id = item.id else { return }
        do {
            try await api.deleteHistory(ids: [id])
            serverItems.removeAll { $0.id == id }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func clearAll() async {
        if api.isLoggedIn {
            do {
                try await api.clearHistory()
                serverItems = []
            } catch {
                errorMessage = error.localizedDescription
            }
        } else {
            LocalHistoryStore.clear()
            localItems = []
        }
    }
}
