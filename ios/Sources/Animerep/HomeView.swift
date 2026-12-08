import SwiftUI

struct HomeView: View {
    @StateObject private var api = APIClient.shared
    @State private var banners: [Banner] = []
    @State private var channels: [Channel] = []
    @State private var videos: [Video] = []
    @State private var total = 0
    @State private var page = 1
    @State private var selectedChannel: Int?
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
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !banners.isEmpty {
                        bannerCarousel
                    }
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
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.bottom, 8)
                    }
                }
            }
            .navigationTitle("动漫共和国")
            .navigationDestination(for: Video.self) { video in
                DetailView(video: video)
            }
            .refreshable { await reload() }
            .task { await initialLoad() }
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

    private var bannerCarousel: some View {
        TabView {
            ForEach(banners) { banner in
                NavigationLink(value: bannerVideo(banner)) {
                    ZStack(alignment: .bottomLeading) {
                        CoverImage(urlString: banner.img, aspect: 16.0 / 9.0)
                        LinearGradient(
                            colors: [.clear, .black.opacity(0.65)],
                            startPoint: .top, endPoint: .bottom
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(banner.vname)
                                .font(.headline)
                                .foregroundColor(.white)
                                .lineLimit(1)
                            if let continu = banner.continu, !continu.isEmpty {
                                Text(continu)
                                    .font(.caption)
                                    .foregroundColor(.white.opacity(0.85))
                            }
                        }
                        .padding(12)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .padding(.horizontal)
                }
                .buttonStyle(.plain)
            }
        }
        .tabViewStyle(.page)
        .frame(height: 210)
    }

    private func bannerVideo(_ banner: Banner) -> Video {
        Video(
            id: banner.vid, cid: nil, name: banner.vname, ename: nil,
            area: nil, year: nil, continu: banner.continu, total: nil,
            isend: nil, pic: banner.img, type: nil, content: banner.content,
            actor: nil, director: nil, hits: nil, updated_at: nil,
            ischarge: nil, gold: banner.gold
        )
    }

    private var channelChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                channelChip(id: nil, name: "全部")
                ForEach(channels) { channel in
                    channelChip(id: channel.id, name: channel.name)
                }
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
                .font(.subheadline)
                .fontWeight(selected ? .semibold : .regular)
                .foregroundColor(selected ? .white : .primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    selected ? Color.accentColor : Color(white: 0.12),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }

    private func initialLoad() async {
        if !videos.isEmpty { return }
        await reload()
        async let bannerTask: Void = loadBanners()
        async let channelTask: Void = loadChannels()
        _ = await (bannerTask, channelTask)
    }

    private func loadBanners() async {
        if let list = try? await api.banners() {
            banners = list
        }
    }

    private func loadChannels() async {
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
