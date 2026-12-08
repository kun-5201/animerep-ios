import AVKit
import SwiftUI

/// 播放器：原生 AVPlayerViewController（系统控制条、画中画、后台播放）。
struct PlayerViewController: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = true
        controller.allowsPictureInPicturePlayback = true
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player {
            controller.player = player
        }
    }
}

struct PlayerView: View {
    let video: Video
    let detail: VideoDetail?
    let group: PlayGroup
    let part: String

    @Environment(\.dismiss) private var dismiss
    @StateObject private var api = APIClient.shared

    @State private var player: AVPlayer?
    @State private var resolved: [ResolvedURL] = []
    @State private var currentPart: String
    @State private var isResolving = true
    @State private var errorMessage: String?
    @State private var currentTime: Double = 0
    @State private var reportTimer: Timer?

    init(video: Video, detail: VideoDetail?, group: PlayGroup, part: String) {
        self.video = video
        self.detail = detail
        self.group = group
        self.part = part
        self._currentPart = State(initialValue: part)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                playerArea
                episodeBar
            }
            .navigationTitle("\(video.name) \(currentPart)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .task { await loadPart(currentPart) }
            .onDisappear { reportProgress(final: true) }
        }
    }

    private var playerArea: some View {
        ZStack {
            Color.black
            if let player {
                PlayerViewController(player: player)
            } else if isResolving {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white)
            } else if let errorMessage {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                    Button("重试") {
                        Task { await loadPart(currentPart) }
                    }
                    .fontWeight(.semibold)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .glassButton()
                }
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .background(Color.black)
    }

    private var episodeBar: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(group.play_zh ?? group.play)
                    .font(.headline)
                Spacer()
                if !resolved.isEmpty {
                    Text(resolved[0].type.uppercased())
                        .font(.caption)
                        .fontWeight(.semibold)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .glassPill()
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(group.part, id: \.self) { item in
                        Button {
                            guard item != currentPart else { return }
                            Task { await loadPart(item) }
                        } label: {
                            Text(item)
                                .font(.subheadline)
                                .fontWeight(item == currentPart ? .semibold : .regular)
                                .foregroundColor(item == currentPart ? .white : .primary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(
                                    item == currentPart ? Color.accentColor : Color(white: 0.12),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if resolved.count > 1 {
                Text("多清晰度：\(resolved.map { $0.name }.joined(separator: " · "))")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
        }
        .padding()
        .glassCard()
        .padding()
    }

    private func loadPart(_ part: String) async {
        player?.pause()
        player = nil
        resolved = []
        errorMessage = nil
        isResolving = true
        currentPart = part
        do {
            let sources = try await api.playSource(vid: video.id, play: group.play, part: part)
            guard let source = sources.first else {
                throw APIError.server(code: 400404, message: "查询无果")
            }
            let urls = try await PlayResolver.resolve(source: source)
            guard let first = urls.first, let url = URL(string: first.url) else {
                throw APIError.server(code: 400404, message: "未找到播放地址")
            }
            resolved = urls
            let player = AVPlayer(url: url)
            self.player = player
            player.play()
            startProgressReporting(player: player)
            saveLocalHistory()
        } catch {
            errorMessage = error.localizedDescription
        }
        isResolving = false
    }

    private func startProgressReporting(player: AVPlayer) {
        stopProgressReporting()
        let timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            currentTime = player.currentTime().seconds
            reportProgress(final: false)
        }
        reportTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopProgressReporting() {
        reportTimer?.invalidate()
        reportTimer = nil
    }

    private func reportProgress(final: Bool) {
        guard let player else { return }
        let seconds = Int(player.currentTime().seconds)
        guard seconds > 0 else { return }
        Task {
            await api.reportHistory(
                vid: video.id, play: group.play, part: currentPart, timePoint: seconds)
        }
        if final {
            stopProgressReporting()
        }
    }

    private func saveLocalHistory() {
        LocalHistoryStore.save(LocalHistoryItem(
            vid: video.id,
            name: video.name,
            pic: video.pic,
            play: group.play,
            part: currentPart,
            timePoint: 0,
            updatedAt: Date()
        ))
    }
}
