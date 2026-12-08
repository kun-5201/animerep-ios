import SwiftUI

struct SearchView: View {
    @StateObject private var api = APIClient.shared
    @State private var keyword = ""
    @State private var results: [Video] = []
    @State private var total = 0
    @State private var page = 1
    @State private var hasSearched = false
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?

    private let pageSize = 20
    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    HStack {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(.secondary)
                        TextField("搜索番名", text: $keyword)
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
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .glassPill()
                    Button("搜索") {
                        Task { await search() }
                    }
                    .fontWeight(.semibold)
                    .foregroundColor(AnimerepTokens.accent)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassPill()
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
                    VStack(spacing: 8) {
                        Image(systemName: "tv")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)
                        Text("输入番名搜索")
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        }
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
