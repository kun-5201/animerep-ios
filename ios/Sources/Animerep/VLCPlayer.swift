import AVFoundation
import SwiftUI
import MobileVLCKit

/// 分集播放引擎：MobileVLCKit（VLCMediaPlayer + drawable），v1.0.4 起替代
/// 原来的 NativePlayer / AVPlayer。
///
/// 为什么换：① 横屏画面只占屏宽 31% 的 bug——AVPlayerLayer 经
/// UIViewRepresentable 在 VStack 里拿不到满屏尺寸，VLC 的 drawable 是它自己
/// 管理的视频画面，由引擎负责尺寸与比例；② 4K hev1——仙逆 162 集 4K 的 MP4
/// 样本入口是 hev1（不是 hvc1），AVFoundation 全栈拒收，VLC 用 ffmpeg 软解能播。
/// 首页轮播 4 个视频仍走 AVPlayer（CarouselPlayer.swift），不动。
/// 接口面与原来的 NativePlayer 一致（播放/暂停/进度/时长/倍速/失败回调、
/// URL 归一化含 [ ] 百分号编码、起播位置），PlayerView 的控制层、弹幕、
/// 画质菜单、选集、历史上报、出错自动降清晰度都不用重写。
/// 已知限制：VLCKit 3.7.4 的公开头文件里没有 VLCPictureInPictureController，
/// 画中画保不住（isPiPSupported = false，按钮自动隐藏）；AirPlay 按钮是独立的
/// AVRoutePickerView，与引擎无关，保留；后台音频靠 UIBackgroundModes audio +
/// AVAudioSession，尽量保留，待真机验。
final class VLCPlayer: NSObject, ObservableObject {
    private let mediaPlayer = VLCMediaPlayer()

    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isBuffering = false
    /// 最近一次加载失败的错误信息（nil = 无错误）。PlayerView 监听它来显示报错与换清晰度。
    @Published private(set) var errorMessage: String?

    /// 当前倍速（0.5–2.0）。play 时按它起播；暂停时只记下来。
    var playbackSpeed: Double = 1.0
    /// 播完回调（PlayerView 目前不用，留给以后自动连播）。
    var onEnded: (() -> Void)?

    private var videoRatio: PlayerRatio = .auto
    private var isLandscape = false
    private var drawableSize: CGSize = .zero
    private var pendingSeek: Double?
    private var pollTimer: Timer?

    override init() {
        super.init()
        mediaPlayer.delegate = self
        // 后台音频：播放在后台继续（配合 UIBackgroundModes: audio）。
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        // 0.25 秒节拍：进度 + 时长（VLCKit 没有 AVPlayer 那种周期观察器，自己轮询）。
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.pollTime()
        }
        pollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    deinit {
        pollTimer?.invalidate()
        mediaPlayer.stop()
    }

    /// 换源：URL + 保留的播放进度（秒）。换集 / 换画质 / 历史续播都走这里。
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
        pendingSeek = startTime > 0 ? startTime : nil
        mediaPlayer.media = VLCMedia(url: url)
        mediaPlayer.play()
        mediaPlayer.rate = Float(playbackSpeed)
    }

    func pause() { mediaPlayer.pause() }

    func play() {
        mediaPlayer.play()
        mediaPlayer.rate = Float(playbackSpeed)
    }

    func togglePlay() { isPlaying ? pause() : play() }

    /// 快进/快退（滑动进度条松手时用）。还没起播时先记下来，进 playing 再 seek。
    func seek(to seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        if mediaPlayer.isPlaying || mediaPlayer.state == .paused {
            mediaPlayer.time = VLCTime(int: Int32(seconds * 1000))
        } else {
            pendingSeek = seconds
        }
    }

    func setRate(_ rate: Double) {
        playbackSpeed = rate
        if isPlaying { mediaPlayer.rate = Float(rate) }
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

    // MARK: - 画面比例

    /// 比例：自动 / 拉伸 / 裁剪（PlayerRatio），按当前方向与容器尺寸算。
    /// 自动横屏铺满、竖屏等比；手动拉伸/裁剪不受方向影响。videoRatio 始终是
    /// 唯一事实来源，每次现算，所以比例按钮与面板上显示的模式永远和实际生效的一致。
    func setVideoRatio(_ ratio: PlayerRatio, isLandscape: Bool) {
        videoRatio = ratio
        self.isLandscape = isLandscape
        applyVideoRatio()
    }

    /// 接上 VLC 的 drawable（画面宿主 UIView）：VLCDrawableView 建好容器就调这里。
    func attachDrawable(_ view: UIView) {
        // drawable 在 Swift 里是 Any 类型，没法做 !== 比较；直接赋值，
        // VLCKit 内部处理重复设置。
        mediaPlayer.drawable = view
        drawableSizeChanged(view.bounds.size)
    }

    /// 容器尺寸变化时（layoutSubviews 回调 / 横竖屏切换）重算画面比例。
    func drawableSizeChanged(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        guard size != drawableSize else { return }
        drawableSize = size
        applyVideoRatio()
    }

    private func applyVideoRatio() {
        guard drawableSize.width > 0, drawableSize.height > 0 else {
            // 还没拿到容器尺寸：先恢复等比，等 layout 回调拿到尺寸再算。
            setAspectRatio(nil)
            setCropGeometry(nil)
            return
        }
        // 画面比例 / 裁剪都按容器宽高比给：fill（裁剪）= 把视频裁成容器比例铺满，
        // stretch（拉伸）= 把视频强制拉成容器比例。
        let aspect = aspectString(for: drawableSize)
        switch videoRatio {
        case .auto:
            if isLandscape {
                setCropGeometry(aspect)
                setAspectRatio(nil)
            } else {
                setCropGeometry(nil)
                setAspectRatio(nil)
            }
        case .stretch:
            setCropGeometry(nil)
            setAspectRatio(aspect)
        case .crop:
            setCropGeometry(aspect)
            setAspectRatio(nil)
        }
    }

    private func aspectString(for size: CGSize) -> String {
        let w = max(1, Int(size.width.rounded()))
        let h = max(1, Int(size.height.rounded()))
        let d = gcd(w, h)
        return "\(w / d):\(h / d)"
    }

    private func gcd(_ a: Int, _ b: Int) -> Int {
        var a = a
        var b = b
        while b != 0 {
            let t = a % b
            a = b
            b = t
        }
        return max(a, 1)
    }

    // libvlc_video_set_aspect_ratio / set_crop_geometry 会把字符串拷进去
    //（libvlc 内部 strdup），withCString 的临时指针只在调用期间有效就够了。
    private func setAspectRatio(_ string: String?) {
        if let string {
            string.withCString { cString in
                mediaPlayer.videoAspectRatio = UnsafeMutablePointer(mutating: cString)
            }
        } else {
            mediaPlayer.videoAspectRatio = nil
        }
    }

    private func setCropGeometry(_ string: String?) {
        if let string {
            string.withCString { cString in
                mediaPlayer.videoCropGeometry = UnsafeMutablePointer(mutating: cString)
            }
        } else {
            mediaPlayer.videoCropGeometry = nil
        }
    }

    // MARK: - 进度轮询

    private func pollTime() {
        // time / length 在 Swift 里是非可选 VLCTime（不是可选，别加 ?）。
        let ms = mediaPlayer.time.intValue
        let seconds = Double(ms) / 1000
        if seconds.isFinite, seconds >= 0 {
            currentTime = seconds
        }
        if let length = mediaPlayer.media?.length.intValue, length > 0 {
            duration = Double(length) / 1000
        } else if mediaPlayer.position > 0, currentTime > 0 {
            // 媒体时长还没读到时，用 当前时间 / 播放进度 推算。
            duration = currentTime / Double(mediaPlayer.position)
        }
    }

    // MARK: - 画中画

    /// VLCKit 3.7.4 没有画中画控制器 API（公开头文件里没有
    /// VLCPictureInPictureController），画中画保不住；按钮按
    /// isPiPSupported = false 自动隐藏（见 GAP_AUDIT.md §14）。
    var isPiPSupported: Bool { false }

    func startPiP() {}
}

extension VLCPlayer: VLCMediaPlayerDelegate {
    func mediaPlayerStateChanged(_ aNotification: Notification) {
        runOnMain { [weak self] in self?.handleStateChange() }
    }

    private func handleStateChange() {
        switch mediaPlayer.state {
        case .playing:
            isPlaying = true
            isBuffering = false
            errorMessage = nil
            // 注意：局部常量不能叫 seek，会遮住同名方法 seek(to:)。
            if let pending = pendingSeek {
                pendingSeek = nil
                seek(to: pending)
            }
            mediaPlayer.rate = Float(playbackSpeed)
        case .paused:
            isPlaying = false
            isBuffering = false
        case .buffering:
            isBuffering = true
        case .opening, .esAdded:
            isBuffering = true
        case .stopped:
            isPlaying = false
            isBuffering = false
        case .ended:
            isPlaying = false
            isBuffering = false
            onEnded?()
        case .error:
            isPlaying = false
            isBuffering = false
            if errorMessage == nil {
                errorMessage = "视频加载失败"
            }
        @unknown default:
            break
        }
    }

    private func runOnMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}

// MARK: - 播放器画面层

/// VLC 画面层：VLCMediaPlayer 的 drawable 必须是一个真实 UIView；容器
/// layoutSubviews 时把尺寸回传给 player（fill 模式要按容器宽高比重算裁剪）。
/// 横屏时 PlayerView 用外层 GeometryReader 的 proxy 尺寸给画面区显式定宽高，
/// 保证 drawable 真正满屏（v1.0.3 的 AVPlayerLayer 在 VStack 里拿不到尺寸，
/// 横屏只占屏宽 31%，就是 v1.0.4 换 VLC 的原因）。
struct VLCDrawableView: UIViewRepresentable {
    let player: VLCPlayer
    /// v1.0.5：内嵌 + 全屏同时挂着时，只让当前显示的那一个接 drawable——
    /// 否则内嵌视图的 updateUIView 会把画面抢回藏在全屏后面的内嵌层，
    /// 全屏变黑。isActive 翻转时 updateUIView 必调（它是 representable
    /// 的输入），翻回 true 就重新接上，不用重建 UIView。
    var isActive: Bool = true

    func makeUIView(context: Context) -> VLCDrawableContainerView {
        let view = VLCDrawableContainerView()
        view.onLayout = { [weak player] size in player?.drawableSizeChanged(size) }
        if isActive {
            player.attachDrawable(view)
        }
        return view
    }

    func updateUIView(_ uiView: VLCDrawableContainerView, context: Context) {
        if isActive {
            player.attachDrawable(uiView)
        }
    }
}

final class VLCDrawableContainerView: UIView {
    var onLayout: ((CGSize) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?(bounds.size)
    }
}
