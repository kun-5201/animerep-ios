import SwiftUI

struct DetailView: View {
    let video: Video

    @StateObject private var api = APIClient.shared
    @State private var detail: VideoDetail?
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var selectedPlay: PlaySelection?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if let detail {
                    metaRow(detail)
                    if let content = detail.content, !content.isEmpty {
                        Text(content)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .padding(.horizontal)
                    }
                    episodeSection(detail)
                } else if isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding()
                } else if let errorMessage {
                    ErrorBanner(message: errorMessage)
                }
            }
            .padding(.bottom, 24)
        }
        .navigationTitle(video.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadDetail() }
        .fullScreenCover(item: $selectedPlay) { selection in
            PlayerView(
                video: video,
                detail: detail,
                group: selection.group,
                part: selection.part
            )
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            CoverImage(urlString: video.pic, aspect: 3.0 / 4.0)
                .frame(width: 120)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 6) {
                Text(video.name)
                    .font(.title3)
                    .fontWeight(.bold)
                    .lineLimit(2)
                if let ename = video.ename, !ename.isEmpty {
                    Text(ename)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                if let continu = video.continu, !continu.isEmpty {
                    Text(continu)
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.accentColor, in: Capsule())
                }
                if let hits = detail?.hits ?? video.hits {
                    Text("播放 \(formatCount(hits))")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
        }
        .padding(.horizontal)
    }

    private func metaRow(_ detail: VideoDetail) -> some View {
        var items: [String] = []
        if let area = detail.area, !area.isEmpty { items.append(area) }
        if let year = detail.year, !year.isEmpty { items.append(year) }
        if let type = detail.type, !type.isEmpty { items.append(type) }
        return Text(items.joined(separator: " · "))
            .font(.subheadline)
            .foregroundColor(.secondary)
            .padding(.horizontal)
    }

    private func episodeSection(_ detail: VideoDetail) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(detail.parts ?? [], id: \.play) { group in
                VStack(alignment: .leading, spacing: 8) {
                    Text(group.play_zh ?? group.play)
                        .font(.headline)
                        .padding(.horizontal)
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4),
                        spacing: 8
                    ) {
                        ForEach(group.part, id: \.self) { part in
                            Button {
                                selectedPlay = PlaySelection(group: group, part: part)
                            } label: {
                                Text(part)
                                    .font(.subheadline)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                            }
                            .glassCard(cornerRadius: 10)
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
    }

    private func loadDetail() async {
        isLoading = true
        errorMessage = nil
        do {
            detail = try await api.videoDetail(id: video.id)
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func formatCount(_ count: Int) -> String {
        if count >= 100_000_000 {
            return String(format: "%.2f亿", Double(count) / 100_000_000.0)
        }
        if count >= 10_000 {
            return String(format: "%.1f万", Double(count) / 10_000.0)
        }
        return String(count)
    }
}

struct PlaySelection: Identifiable {
    let id = UUID()
    let group: PlayGroup
    let part: String
}
