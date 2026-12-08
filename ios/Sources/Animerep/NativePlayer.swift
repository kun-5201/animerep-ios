import AVFoundation
import AVKit
import Combine
import SwiftUI

/// 原生播放器核心：AVPlayer + AVPlayerLayer（不用 WKWebView）。
///
/// v1.0.2 的网页播放器在真机上播不了仙逆 162 集（“视频加载失败 (code 4)”）：
/// 诊断结论（见 GAP_AUDIT.md §13 与 ios/ep162-diagnosis.md）：moov 完整、
/// 就在文件末尾，不是原因；真正原因是 4K 那条是 HEVC 但 MP4 样本入口 tag
/// 是 hev1（不是 hvc1），AVFoundation 全栈直接拒收，1080P 是 H.264 avc1、
/// 可播。原生 AVPlayer 同样播不了 4K 的 hev1——改原生修的是呈现层，
/// 162 集靠默认选 H.264 + 出错自动降清晰度解决（PlayerView 的 bestQuality /
/// handlePlaybackError）。不要在更新说明里写“4K 已修复”。
/// 直链 URL 里可能含 [ ] 等字符（yximgs），建 URL 前用 URLComponents 归一化
/// （百分号编码），否则 AVURLAsset 建不出来。
final class NativePlayer: NSObject, ObservableObject {
    let player = AVPlayer()
    let playerLayer = AVPlayerLayer()

    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isBuffering = false
    /// 最近一次加载失败的错误信息（nil = 无错误）。PlayerView 监听它来显示报错与换清晰度。
    @Published private(set) var errorMessage: String?

    /// 当前倍速（0.5–2.0）。play 时按它起播；暂停时只记下来。
    var playbackSpeed: Double = 1.0

    private var cancellables = Set<AnyCancellable>()
    private var timeObserver: Any?
    private var itemStatusCancellable: AnyCancellable?
    private var pipController: AVPictureInPictureController?

    override init() {
        super.init()
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        // 后台音频：播放在后台继续（配合 UIBackgroundModes: audio）。
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        // 播放/暂停/缓冲状态。
        player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                self?.isPlaying = (status == .playing)
                self?.isBuffering = (status == .waitingToPlayAtSpecifiedRate)
            }
            .store(in: &cancellables)
        // 0.25 秒节拍：进度 + 时长。
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            guard let self else { return }
            let seconds = time.seconds
            self.currentTime = seconds.isFinite ? seconds : 0
            if let item = self.player.currentItem {
                let d = item.duration.seconds
                if d.isFinite, d > 0 { self.duration = d }
            }
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(itemFailedToPlay(_:)),
            name: .AVPlayerItemFailedToPlayToEndTime, object: nil)
    }

    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        NotificationCenter.default.removeObserver(self)
    }

    /// 换源：URL + 保留的播放进度（秒）。换集 / 换画质都走这里。
    func load(urlString: String, startTime: Double = 0) {
        guard let url = normalizedURL(urlString) else {
            errorMessage = "播放地址无效"
            return
        }
        load(url: url, startTime: startTime)
    }

    func load(url: URL, startTime: Double = 0) {
        errorMessage = nil
        currentTime = 0
        duration = 0
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        itemStatusCancellable?.cancel()
        itemStatusCancellable = item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self else { return }
                if status == .failed {
                    self.errorMessage = item.error?.localizedDescription ?? "视频加载失败"
                } else if status == .readyToPlay {
                    self.errorMessage = nil
                }
            }
        player.replaceCurrentItem(with: item)
        if startTime > 0 {
            player.seek(
                to: CMTime(seconds: startTime, preferredTimescale: 600),
                toleranceBefore: .zero, toleranceAfter: .zero)
        }
        player.play()
        player.rate = Float(playbackSpeed)
    }

    func pause() { player.pause() }

    func play() {
        player.play()
        player.rate = Float(playbackSpeed)
    }

    func togglePlay() { isPlaying ? pause() : play() }

    /// 快进/快退（滑动进度条松手时用，精确 seek）。
    func seek(to seconds: Double) {
        player.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func setRate(_ rate: Double) {
        playbackSpeed = rate
        if isPlaying { player.rate = Float(rate) }
    }

    func setVideoGravity(_ gravity: AVLayerVideoGravity) {
        playerLayer.videoGravity = gravity
    }

    /// URL 归一化：直链 path 里可能含 [ ]（yximgs），URL(string:) 直接建会失败；
    /// 用 URLComponents 解析重组，path 自动百分号编码，CDN 认编码后的形式（已实测 206）。
    private func normalizedURL(_ string: String) -> URL? {
        if let url = URL(string: string), url.scheme != nil, url.host != nil {
            // 已是合法 URL（无非法字符）时直接用，避免二次编码。
            return url
        }
        guard var components = URLComponents(string: string) else { return nil }
        components.percentEncodedPath = components.path
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? components.path
        return components.url
    }

    @objc private func itemFailedToPlay(_ note: Notification) {
        guard let item = note.object as? AVPlayerItem,
            item == player.currentItem
        else { return }
        let message =
            (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?
            .localizedDescription
            ?? item.error?.localizedDescription
            ?? "视频加载失败"
        DispatchQueue.main.async { [weak self] in
            self?.errorMessage = message
        }
    }

    // MARK: - 画中画

    var isPiPSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    func startPiP() {
        if pipController == nil {
            pipController = AVPictureInPictureController(playerLayer: playerLayer)
            pipController?.delegate = self
        }
        pipController?.startPictureInPicture()
    }
}

extension NativePlayer: AVPictureInPictureControllerDelegate {
    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(true)
    }
}

// MARK: - 播放器画面层

/// AVPlayerLayer 的宿主视图：NativePlayer 持有 playerLayer，这里只负责把它铺满。
struct NativeVideoLayerView: UIViewRepresentable {
    let player: NativePlayer

    func makeUIView(context: Context) -> PlayerLayerContainerView {
        PlayerLayerContainerView(playerLayer: player.playerLayer)
    }

    func updateUIView(_ uiView: PlayerLayerContainerView, context: Context) {
        uiView.setNeedsLayout()
    }
}

final class PlayerLayerContainerView: UIView {
    private let playerLayer: AVPlayerLayer

    init(playerLayer: AVPlayerLayer) {
        self.playerLayer = playerLayer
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

// MARK: - 投屏（AirPlay）按钮

/// 原生 AirPlay 路由选择器：点按弹出投屏设备列表（系统原生，比 WKWebView 的
/// webkitShowPlaybackTargetPicker 可靠）。
struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.activeTintColor = .white
        picker.tintColor = .white
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// MARK: - 时间格式

/// mm:ss 或 h:mm:ss（与原来网页播放页的 fmt 一致）。
func formatPlayerTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "00:00" }
    let s = Int(seconds)
    let h = s / 3600
    let m = (s % 3600) / 60
    let sec = s % 60
    if h > 0 { return String(format: "%d:%02d:%02d", h, m, sec) }
    return String(format: "%02d:%02d", m, sec)
}

/// 视频比例：自动 / 拉伸 / 裁剪，对应 AVLayerVideoGravity。
///
/// 自动按方向自适应（v1.0.4）：横屏全屏时铺满（.resizeAspectFill——2.35:1
/// 视频在 19.5:9 屏上左右各裁约 4%，不拉伸、不变形）；竖屏保持等比适应
/// （.resizeAspect，按宽度正常显示）。手动选的拉伸/裁剪不受方向影响，
/// 按用户选法来。videoRatio 始终是唯一事实来源，gravity 每次现算，
/// 所以比例按钮与面板上显示的模式永远和实际生效的一致。
enum PlayerRatio: String, CaseIterable {
    case auto = "自动"
    case stretch = "拉伸"
    case crop = "裁剪"

    func gravity(isLandscape: Bool) -> AVLayerVideoGravity {
        switch self {
        case .auto: return isLandscape ? .resizeAspectFill : .resizeAspect
        case .stretch: return .resize
        case .crop: return .resizeAspectFill
        }
    }
}

// MARK: - 进度条（播放/暂停 + 时间 + 可拖动 seek，竖屏/横屏/轮播播放器共用）

/// 可拖动的进度滑杆（只有滑杆本身）：拖动时只改本地 scrubValue（不跟播放进度打架），
/// 松手才 seek。横屏底部栏与竖屏控制条共用这一份 seek 逻辑。
struct SeekSlider: View {
    @ObservedObject var player: NativePlayer
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0

    var body: some View {
        Slider(
            value: Binding(
                get: { isScrubbing ? scrubValue : player.currentTime },
                set: { scrubValue = $0 }
            ),
            in: 0...max(player.duration, 1),
            onEditingChanged: { editing in
                if editing {
                    isScrubbing = true
                    scrubValue = player.currentTime
                } else {
                    isScrubbing = false
                    player.seek(to: scrubValue)
                }
            }
        )
        .tint(.white)
    }
}

/// 播放/暂停 + 时间 + 进度滑杆（一行），竖屏控制条与轮播播放器用。
struct PlayerSeekBar: View {
    @ObservedObject var player: NativePlayer

    var body: some View {
        HStack(spacing: 8) {
            Button {
                player.togglePlay()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            Text("\(formatPlayerTime(player.currentTime))/\(formatPlayerTime(player.duration))")
                .font(.animerepMono(size: AnimerepTokens.size12))
                .foregroundColor(Color.white.opacity(0.92))
            SeekSlider(player: player)
        }
    }
}

// MARK: - 弹幕

extension Color {
    /// 解析弹幕颜色：DanmuItem.cssColor 返回 "#RRGGBB" 或 "rgba(r,g,b,a)"，解析失败回白色。
    init(cssColor: String) {
        if cssColor.hasPrefix("#") {
            let hex = cssColor.dropFirst()
            if hex.count == 6, let value = Int(hex, radix: 16) {
                self.init(
                    red: Double((value >> 16) & 0xFF) / 255,
                    green: Double((value >> 8) & 0xFF) / 255,
                    blue: Double(value & 0xFF) / 255)
                return
            }
        } else if cssColor.hasPrefix("rgba(") {
            let inner = cssColor.dropFirst(5).dropLast()
            let parts = inner.split(separator: ",")
                .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if parts.count == 4 {
                self.init(
                    red: parts[0] / 255, green: parts[1] / 255, blue: parts[2] / 255,
                    opacity: parts[3])
                return
            }
        }
        self = .white
    }
}

/// 一条正在滚动的弹幕。
struct DanmuRow: Identifiable {
    let id: Int
    let text: String
    let color: Color
    let lane: Int
    let duration: Double
    let width: CGFloat
}

/// 弹幕引擎：按当前播放时间从已拉的弹幕池里取出到点的弹幕，分 6 轨道滚动显示，
/// 最多同时 14 条，速度约 110 px/秒（与原来网页播放页一致）。
final class DanmuEngine: ObservableObject {
    @Published private(set) var activeRows: [DanmuRow] = []

    private var shownIds = Set<Int>()
    private var laneBusyUntil: [Double] = Array(repeating: 0, count: 6)
    private let laneCount = 6
    private let maxConcurrent = 14

    func reset() {
        activeRows = []
        shownIds = []
        laneBusyUntil = Array(repeating: 0, count: 6)
    }

    /// 每 0.3 秒调一次（PlayerView 的定时器）：把时间点到了的弹幕放上轨道。
    func tick(now: Double, pool: [DanmuItem], width: CGFloat, enabled: Bool) {
        guard enabled, width > 0 else { return }
        guard activeRows.count < maxConcurrent else { return }
        for item in pool {
            if shownIds.contains(item.id) { continue }
            let t = Double(item.time_point)
            guard t >= now - 2, t <= now + 0.4 else { continue }
            shownIds.insert(item.id)
            var lane = 0
            var earliest = Double.greatestFiniteMagnitude
            for i in 0..<laneCount {
                if laneBusyUntil[i] <= now {
                    lane = i
                    earliest = -1
                    break
                }
                if laneBusyUntil[i] < earliest {
                    earliest = laneBusyUntil[i]
                    lane = i
                }
            }
            let estWidth = CGFloat(item.text.count) * 16 + 40
            let duration = max(6, (width + estWidth + 40) / 110)
            laneBusyUntil[lane] = now + duration * 0.75
            let row = DanmuRow(
                id: item.id, text: item.text, color: Color(cssColor: item.cssColor),
                lane: lane, duration: duration, width: estWidth)
            activeRows.append(row)
            Task { [weak self] in
                try? await Task.sleep(
                    nanoseconds: UInt64(duration * 1_000_000_000) + 500_000_000)
                await MainActor.run {
                    self?.activeRows.removeAll { $0.id == item.id }
                }
            }
            if activeRows.count >= maxConcurrent { break }
        }
    }
}

/// 弹幕层：盖在画面上，不挡手势（allowsHitTesting(false)）；只在横屏时用。
struct DanmuOverlayView: View {
    @ObservedObject var engine: DanmuEngine
    let width: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(engine.activeRows) { row in
                DanmuRowView(row: row, containerWidth: width)
            }
        }
        .allowsHitTesting(false)
    }
}

private struct DanmuRowView: View {
    let row: DanmuRow
    let containerWidth: CGFloat
    @State private var centerX: CGFloat

    init(row: DanmuRow, containerWidth: CGFloat) {
        self.row = row
        self.containerWidth = containerWidth
        self._centerX = State(initialValue: containerWidth + row.width / 2)
    }

    var body: some View {
        Text(row.text)
            .font(.system(size: 17, weight: .semibold))
            .foregroundColor(row.color)
            .shadow(color: .black.opacity(0.9), radius: 1, x: 0, y: 1)
            .position(x: centerX, y: CGFloat(row.lane) * 26 + 20)
            .onAppear {
                withAnimation(.linear(duration: row.duration)) {
                    centerX = -(row.width / 2) - 40
                }
            }
    }
}
