import AVFoundation
import AVKit
import CoreMedia
import SwiftUI

/// 首页视频轮播：4 个用户提供的内置 HEVC 视频（carousel1–4.mp4，720p 16:9，
/// 共约 24MB，打进 App bundle；不转码、不压缩）。
/// 每个视频静音自动播放、循环；切页时只播当前页（上一页暂停，省电省流量）。
/// 轮播卡片上不加任何标题/副标题——视频本身没有标题，不编假数据；
/// 点按视频全屏带声音播放。
final class CarouselPlayerManager: ObservableObject {
    static let videoNames = ["carousel1", "carousel2", "carousel3", "carousel4"]

    let players: [AVQueuePlayer]
    private var loopers: [AVPlayerLooper] = []

    init() {
        var created: [AVQueuePlayer] = []
        for name in Self.videoNames {
            guard let url = Bundle.main.url(forResource: name, withExtension: "mp4") else { continue }
            let item = AVPlayerItem(url: url)
            let player = AVQueuePlayer(playerItem: item)
            player.isMuted = true
            player.actionAtItemEnd = .none
            let looper = AVPlayerLooper(player: player, templateItem: item)
            loopers.append(looper)
            created.append(player)
        }
        self.players = created
    }

    func play(index: Int) {
        for (i, player) in players.enumerated() {
            if i == index { player.play() } else { player.pause() }
        }
    }

    func pauseAll() {
        players.forEach { $0.pause() }
    }

    func currentTime(index: Int) -> Double {
        guard players.indices.contains(index) else { return 0 }
        return players[index].currentTime().seconds
    }

    func url(index: Int) -> URL? {
        guard Self.videoNames.indices.contains(index) else { return nil }
        return Bundle.main.url(forResource: Self.videoNames[index], withExtension: "mp4")
    }
}

/// 全屏播放的视频（轮播点按后弹出）：带声音、原生控制条。
struct FullscreenCarouselItem: Identifiable {
    let id = UUID()
    let url: URL
    let startTime: Double
}

/// 无控制条的视频层：AVPlayerLayer 铺满，用于轮播卡片。
struct CarouselVideoLayer: UIViewRepresentable {
    let player: AVQueuePlayer

    func makeUIView(context: Context) -> PlayerLayerView {
        PlayerLayerView(player: player)
    }

    func updateUIView(_ uiView: PlayerLayerView, context: Context) {}
}

final class PlayerLayerView: UIView {
    private let playerLayer: AVPlayerLayer

    init(player: AVPlayer) {
        playerLayer = AVPlayerLayer(player: player)
        playerLayer.videoGravity = .resizeAspectFill
        super.init(frame: .zero)
        backgroundColor = .black
        layer.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }
}

/// 轮播视频点按后进的正常播放器：原生 AVPlayerViewController（带声音、原生控制、
/// 画中画），导航栏有关闭按钮，点按返回首页（v1.0.3：之前是全屏播、没法返回，只能杀 App）。
struct CarouselPlayView: View {
    let url: URL
    let startTime: Double

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer

    init(url: URL, startTime: Double) {
        self.url = url
        self.startTime = startTime
        self._player = State(initialValue: AVPlayer(url: url))
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                CarouselAVPlayerView(player: player)
                    .ignoresSafeArea()
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                if startTime > 0 {
                    player.seek(to: CMTime(seconds: startTime, preferredTimescale: 600))
                }
                player.play()
            }
            .onDisappear {
                player.pause()
            }
        }
    }
}

/// 轮播播放器用的 AVPlayerViewController 包装（系统原生控制条、画中画）。
private struct CarouselAVPlayerView: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = true
        controller.allowsPictureInPicturePlayback = true
        controller.entersFullScreenWhenPlaybackBegins = false
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
    }
}
