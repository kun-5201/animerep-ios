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
/// 播放进度（独立小对象，v1.0.7 收小更新作用域）：
/// 0.25 秒轮询只写这里；只有进度条/时间文字订阅它。PlayerView / DetailView
/// 的 body 不再每 0.25 秒重算——原来 currentTime/duration 是 VLCPlayer 的
/// @Published，PlayerView 全页跟着每秒刷 4 次，还顺带每 0.25 秒重新接一次
/// drawable。进度刷新率不变（还是 0.25 秒），进度条保持顺滑。
final class PlaybackProgress: ObservableObject {
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0

    /// 只有变化超过 0.05 秒才发布（暂停时同一数值反复写不再刷订阅者）。
    func update(currentTime: Double, duration: Double) {
        if abs(currentTime - self.currentTime) > 0.05 {
            self.currentTime = currentTime
        }
        if abs(duration - self.duration) > 0.05 {
            self.duration = duration
        }
    }

    /// 换源时强制归零（不受 0.05 阈值影响）。
    func reset() {
        currentTime = 0
        duration = 0
    }
}

final class VLCPlayer: NSObject, ObservableObject {
    // avcodec-hw=any：先试硬解、失败自动落软解。旧版写死
    // videotoolbox，4K HEVC（hev1/.png 伪装 TS 分片）硬解拒收时
    // 没有软解兜底，画面黑屏进度不动（2026-12-22 用户报 4K 播不了）。
    private let mediaPlayer = VLCMediaPlayer(options: ["--avcodec-hw=any", "--network-caching=6000", "--live-caching=6000", "--http-reconnect", "--swscale-mode=0"])

    @Published private(set) var isPlaying = false
    /// 用户/后台暂停中：看门狗据此不把暂停误判成死线。
    private(set) var isPaused = false
    /// 播放进度（独立对象，见 PlaybackProgress）：只有进度条/时间文字订阅。
    /// 其余代码读 currentTime / duration 时走下面两个计算属性，接口不变。
    let progress = PlaybackProgress()
    var currentTime: Double { progress.currentTime }
    var duration: Double { progress.duration }
    private(set) var isBuffering = false // 无 UI 读取，不发布免全页重算
    /// 最近一次加载失败的错误信息（nil = 无错误）。PlayerView 监听它来显示报错与换清晰度。
    @Published private(set) var errorMessage: String?
    /// 错误来源（invalid-url/load-timeout/stopped-no-play/error-state）：
    /// 界面文案不变，日志/上层据此区分死因，不再一律“加载失败”。
    private(set) var lastErrorSource: String?
    /// 有效播放位置：还没起播时 pendingSeek 就是目标位置，
    /// 切线保进度读它而不是 0（M4）。
    var effectivePosition: Double { pendingSeek ?? currentTime }
    private var lastStateName = "none"
    private var firstFrameLogged = false
    private var seekGeneration = 0
    private var loadContext = ""

    /// 当前倍速（0.5–2.0）。play 时按它起播；暂停时只记下来。
    var playbackSpeed: Double = 1.0
    /// 播完回调（PlayerView 目前不用，留给以后自动连播）。
    var onEnded: (() -> Void)?

    private var videoRatio: PlayerRatio = .auto
    private var isLandscape = false
    private var drawableSize: CGSize = .zero
    /// v1.0.11：画面容器（比例在 UIKit 层做，见 applyVideoRatio）。
    private weak var container: VLCDrawableContainerView?
    /// 上次排版用的视频像素尺寸；轮询发现变了（起播拿到尺寸 / 换集换画质）就重排。
    private var lastVideoSize: CGSize = .zero
    private var pendingSeek: Double?
    private var pollTimer: Timer?
    private var backgroundObserver: NSObjectProtocol?
    /// 本次 load 有没有进过一次播放：拉不到流时 VLC 常常直接走到 .stopped
    /// 而不是 .error，不记这个就永远报不出失败，换线也触发不了。
    private var hasPlayedCurrentMedia = false
    private var lastLoadDate = Date.distantPast
    /// 用户已离开详情页主动停播：停播引发的 .stopped/.error 状态不报失败
    /// （否则上层自动换线/降清晰度又把播放拉起来，返回后声音还在），
    /// 迟到的 .playing 也直接再停。下一次 load 清掉。
    private var isStoppedByUser = false

    override init() {
        super.init()
        mediaPlayer.delegate = self
        // 后台音频：播放在后台继续（配合 UIBackgroundModes: audio）。
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        // 0.25 秒节拍：进度 + 时长（VLCKit 没有 AVPlayer 那种周期观察器，自己轮询）。
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.pollTime()
        }
        pollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        // v1.0.13：回后台（上滑回桌面 / 切 App / 锁屏）自动暂停，回前台不自动续播，
        // 用户点播放再继续（用户报：回后台视频还在播）。
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.pauseForBackground()
        }
    }

    deinit {
        pollTimer?.invalidate()
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
        }
        mediaPlayer.stop()
    }

    /// 换源：URL + 保留的播放进度（秒）。换集 / 换画质 / 历史续播都走这里。
    /// headers 是解析返回的请求头：libvlc 只认
    /// http-referrer / http-user-agent 两项，其余键记日志不硬塞。
    /// part/source 只进日志（load 带 part/source/pos 排查死线）；
    /// startPaused 保留暂停态切线（M4，用户暂停时切线不自动出声）。
    func load(
        urlString: String, startTime: Double = 0, headers: [String: String] = [:],
        timeout: Double = 15, part: String = "", source: String = "",
        startPaused: Bool = false
    ) {
        guard let url = normalizedURL(urlString) else {
            // M11：地址无效先停旧 media，旧画面/声音不残留，
            // 再报 invalid-url（旧版只写 errorMessage，旧流继续播）。
            stopOldMediaForInvalidLoad(part: part, source: source)
            return
        }
        load(url: url, startTime: startTime, headers: headers, timeout: timeout,
             part: part, source: source, startPaused: startPaused)
    }

    private func stopOldMediaForInvalidLoad(part: String, source: String) {
        mediaPlayer.stop()
        mediaPlayer.media = nil
        pendingSeek = nil
        hasPlayedCurrentMedia = false
        lastLoadDate = Date()
        if isPlaying { isPlaying = false }
        isBuffering = false
        loadContext = "part=\(part) source=\(source)"
        AppLog.log("[vlc] load invalid-url part=\(part) source=\(source) old-media-stopped")
        setError("播放地址无效", source: "invalid-url")
    }

    private func setError(_ message: String, source: String) {
        lastErrorSource = source
        AppLog.log("[vlc] error source=\(source) ctx=\(loadContext) t=\(String(format: "%.1f", currentTime))")
        if errorMessage == nil { errorMessage = message }
    }

    func load(
        url: URL, startTime: Double = 0, headers: [String: String] = [:],
        timeout: Double = 15, part: String = "", source: String = "",
        startPaused: Bool = false
    ) {
        guard ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "") else {
            stopOldMediaForInvalidLoad(part: part, source: source)
            return
        }
        isStoppedByUser = false
        isPaused = startPaused
        errorMessage = nil
        lastErrorSource = nil
        firstFrameLogged = false
        loadContext = "part=\(part) source=\(source)"
        progress.reset()
        hasPlayedCurrentMedia = false
        lastLoadDate = Date()
        let clampedStart = startTime.isFinite ? max(0, startTime) : 0
        pendingSeek = clampedStart > 0 ? clampedStart : nil
        let media = VLCMedia(url: url)
        for (key, value) in headers {
            switch key.lowercased() {
            case "referer", "referrer":
                media.addOption(":http-referrer=\(value)")
            case "user-agent":
                media.addOption(":http-user-agent=\(value)")
            default:
                break
            }
        }
        if !headers.isEmpty {
            AppLog.log("[vlc] load headers keys=\(headers.keys.sorted().joined(separator: ","))")
        }
        // v1.0.43 卡顿调优：缓存 3 秒→6 秒（4K 高码率分片抖动
        // 3 秒缓冲一断就卡）；adaptive-logic=highest 让 DASH/HLS
        // 自适应清单选最高档（洛雪 mpd 不选最高档等于没 4K）；
        // swscale-mode=0 快速双线性，4K 缩到屏宽省 CPU。
        media.addOption(":network-caching=6000")
        media.addOption(":live-caching=6000")
        media.addOption(":http-reconnect")
        media.addOption(":adaptive-logic=highest")
        mediaPlayer.media = media
        if startPaused {
            // 保留暂停态：不 play、记 isPaused，用户点播放再起
            // （pendingSeek 在进 playing 时应用）。看门狗据
            // isPaused 不判死。
            AppLog.log("[vlc] load paused-held part=\(part) source=\(source)")
        } else {
            mediaPlayer.play()
        }
        mediaPlayer.rate = Float(playbackSpeed)
        AppLog.log("[vlc] load part=\(part) source=\(source) pos=\(String(format: "%.1f", clampedStart)) host=\(url.host ?? "-") timeout=\(Int(timeout))s paused=\(startPaused)")
        // 起播超时（按进度判，不看状态标志）：timeout 秒进度还 ≤0.5 秒
        // 就报加载失败。旧版要求“没进过播放且还在缓冲”，VLC 报了
        // .playing 但画面/进度不动时永远不报错，黑屏转圈不换线。
        // 4K 线起播慢（清单+首分片大），调用方传 30 秒，别 15 秒误杀。
        // 用户暂停/退后台不报。换源会改 lastLoadDate，旧定时器作废。
        let loadDate = lastLoadDate
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            await MainActor.run { [weak self] in
                guard let self, self.lastLoadDate == loadDate,
                      !self.isStoppedByUser, !self.isPaused,
                      UIApplication.shared.applicationState == .active,
                      self.errorMessage == nil,
                      self.currentTime <= 0.5
                else { return }
                AppLog.log("[vlc] load timeout \(Int(timeout))s t=\(String(format: "%.1f", self.currentTime)) host=\(url.host ?? "-") ctx=\(self.loadContext)")
                self.setError("视频加载失败", source: "load-timeout")
            }
        }
    }

    func pause() {
        isPaused = true
        mediaPlayer.pause()
    }

    /// 真正停播并释放媒体（离开详情页时调）。不能只 pause()：
    /// libvlc 的 pause 是切换语义，缓冲/打开中调它停不干净，
    /// 媒体就绪后照样出声——用户报“返回后还在播放”就是这个。
    func stopPlayback() {
        isStoppedByUser = true
        mediaPlayer.stop()
        mediaPlayer.media = nil
        pendingSeek = nil
        hasPlayedCurrentMedia = false
        lastLoadDate = Date()
        if isPlaying { isPlaying = false }
        isBuffering = false
        isPaused = false
        seekGeneration += 1
        if errorMessage != nil { errorMessage = nil }
        lastErrorSource = nil
    }

    func play() {
        isPaused = false
        mediaPlayer.play()
        mediaPlayer.rate = Float(playbackSpeed)
    }

    func togglePlay() { isPlaying ? pause() : play() }

    /// 进后台暂停（正在播或还在缓冲起播都停）。
    private func pauseForBackground() {
        if mediaPlayer.isPlaying || mediaPlayer.state == .buffering
            || mediaPlayer.state == .opening {
            isPaused = true
            mediaPlayer.pause()
        }
    }

    /// 快进/快退（滑动进度条松手时用）。还没起播时先记下来，进 playing 再 seek。
    /// M4：目标钳制到 [0, 时长-0.5]（seek 到片尾直接 ended 是常见
    /// “切线跳没了”）；seek 后校验实际位置，差 >4 秒重试最多 2 次，
    /// 目标/实际都记日志。
    func seek(to seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        var target = seconds
        if duration > 1 {
            target = min(target, max(0, duration - 0.5))
        }
        AppLog.log("[vlc] seek target=\(String(format: "%.1f", target)) from=\(String(format: "%.1f", currentTime)) dur=\(String(format: "%.1f", duration)) ctx=\(loadContext)")
        if mediaPlayer.isPlaying || mediaPlayer.state == .paused {
            applySeek(target, attempt: 0)
        } else {
            pendingSeek = target
        }
    }

    private func applySeek(_ target: Double, attempt: Int) {
        seekGeneration += 1
        let generation = seekGeneration
        let loadDate = lastLoadDate
        mediaPlayer.time = VLCTime(int: Int32(target * 1000))
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await MainActor.run { [weak self] in
                guard let self, self.seekGeneration == generation,
                      self.lastLoadDate == loadDate, !self.isStoppedByUser
                else { return }
                let actual = self.currentTime
                AppLog.log("[vlc] seek verify target=\(String(format: "%.1f", target)) actual=\(String(format: "%.1f", actual)) attempt=\(attempt) ctx=\(self.loadContext)")
                if abs(actual - target) > 4, attempt < 2,
                   self.mediaPlayer.isPlaying || self.mediaPlayer.state == .paused {
                    self.applySeek(target, attempt: attempt + 1)
                }
            }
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

    /// 比例：自动 / 铺满 / 适应 / 拉伸（PlayerRatio），按当前方向与容器尺寸算。
    /// 自动横屏铺满、竖屏等比；铺满裁切盖满画框（无黑边）；适应整部完整显示；
    /// 拉伸强制拉满画框。videoRatio 始终是唯一事实来源，每次现算，所以比例按钮
    /// 与面板上显示的模式永远和实际生效的一致。
    func setVideoRatio(_ ratio: PlayerRatio, isLandscape: Bool) {
        videoRatio = ratio
        self.isLandscape = isLandscape
        applyVideoRatio()
    }

    /// 接上 VLC 的 drawable：画面渲染进容器里的 videoHost 子视图，
    /// 容器负责裁切（clipsToBounds），比例靠改 videoHost 的帧实现。
    func attachDrawable(_ view: VLCDrawableContainerView) {
        container = view
        // drawable 在 Swift 里是 Any 类型，没法做 !== 比较；直接赋值。
        mediaPlayer.drawable = view.videoHost
        drawableSizeChanged(view.bounds.size)
    }

    /// 容器尺寸变化时（layoutSubviews 回调 / 横竖屏切换）重算画面比例。
    func drawableSizeChanged(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        guard size != drawableSize else { return }
        drawableSize = size
        applyVideoRatio()
    }

    /// v1.0.11：比例改在 UIKit 层做。v1.0.4–v1.0.10 用 libvlc 的
    /// videoCropGeometry 做“铺满”，真机上不生效（用户 IMG_7808：横屏
    /// 2576×1184 窗口里画面仍是 16:9 等比、左右各约 235px 黑边，
    /// 即“自动”在横屏没铺满）。现在 VLC 永远只做等比适应，渲染进
    /// videoHost；铺满 = 把 videoHost 放大成视频比例的“外接框”、超出
    /// 部分被容器裁掉；拉伸 = videoHost 先等比再按 x/y 分别缩放到满框；
    /// 适应 = videoHost 等于容器。不再依赖 VLC 的裁剪/比例字符串。
    private func applyVideoRatio() {
        setCropGeometry(nil)
        setAspectRatio(nil)
        guard let container else { return }
        let box = container.bounds.size
        guard box.width > 0, box.height > 0 else { return }
        let host = container.videoHost
        host.transform = .identity
        let effective: PlayerRatio = {
            switch videoRatio {
            case .auto: return isLandscape ? .fill : .fit
            case .fill, .fit, .stretch: return videoRatio
            }
        }()
        let video = mediaPlayer.videoSize
        let known = video.width > 0 && video.height > 0
        let mid = CGPoint(x: box.width / 2, y: box.height / 2)
        switch effective {
        case .fill where known:
            let scale = max(box.width / video.width, box.height / video.height)
            let size = CGSize(width: video.width * scale, height: video.height * scale)
            host.bounds = CGRect(origin: .zero, size: size)
            host.center = mid
        case .stretch where known:
            let scale = min(box.width / video.width, box.height / video.height)
            let fitSize = CGSize(width: video.width * scale, height: video.height * scale)
            host.bounds = CGRect(origin: .zero, size: fitSize)
            host.center = mid
            host.transform = CGAffineTransform(
                scaleX: box.width / fitSize.width, y: box.height / fitSize.height)
        default:
            // 适应，或还没拿到视频尺寸：先等比铺在容器里，拿到尺寸再重排。
            host.bounds = CGRect(origin: .zero, size: box)
            host.center = mid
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
        var newDuration = progress.duration
        if let length = mediaPlayer.media?.length.intValue, length > 0 {
            newDuration = Double(length) / 1000
        } else if mediaPlayer.position > 0, progress.currentTime > 0 {
            // 媒体时长还没读到时，用 当前时间 / 播放进度 推算。
            newDuration = progress.currentTime / Double(mediaPlayer.position)
        }
        // 只写进度对象（带 0.05 秒变化阈值）：进度条/时间文字才订阅它，
        // PlayerView 全页不再跟着每 0.25 秒重算。
        progress.update(
            currentTime: (seconds.isFinite && seconds >= 0) ? seconds : progress.currentTime,
            duration: newDuration)
        // 视频尺寸起播后才有、换集换画质会变：变了就按当前比例重排画面。
        let videoSize = mediaPlayer.videoSize
        if videoSize != lastVideoSize {
            lastVideoSize = videoSize
            if videoSize.width > 0, videoSize.height > 0 {
                AppLog.log("[vlc] videoSize=\(Int(videoSize.width))x\(Int(videoSize.height)) ctx=\(loadContext)")
                if !firstFrameLogged {
                    firstFrameLogged = true
                    AppLog.log("[vlc] first-frame t=\(String(format: "%.1f", currentTime)) ctx=\(loadContext)")
                }
            }
            applyVideoRatio()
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
        let stateName = "\(mediaPlayer.state.rawValue)"
        if stateName != lastStateName {
            AppLog.log("[vlc] state \(lastStateName)->\(stateName) t=\(String(format: "%.1f", currentTime)) ctx=\(loadContext)")
            lastStateName = stateName
        }
        switch mediaPlayer.state {
        case .playing:
            // 已离开详情页停播，迟到的起播直接再停，不出声。
            if isStoppedByUser {
                mediaPlayer.stop()
                return
            }
            // 在后台才起播成功（进后台时还在缓冲）：立刻停住，不在后台出声。
            if UIApplication.shared.applicationState == .background {
                mediaPlayer.pause()
                return
            }
            hasPlayedCurrentMedia = true
            if !isPlaying { isPlaying = true }
            isBuffering = false
            isPaused = false
            if errorMessage != nil { errorMessage = nil }
            lastErrorSource = nil
            if !firstFrameLogged, mediaPlayer.videoSize.width > 0 {
                firstFrameLogged = true
                AppLog.log("[vlc] first-frame t=\(String(format: "%.1f", currentTime)) ctx=\(loadContext)")
            }
            // 注意：局部常量不能叫 seek，会遮住同名方法 seek(to:)。
            if let pending = pendingSeek {
                pendingSeek = nil
                seek(to: pending)
            }
            mediaPlayer.rate = Float(playbackSpeed)
        case .paused:
            if isPlaying { isPlaying = false }
            isBuffering = false
            isPaused = true
        case .buffering:
            isBuffering = true
        case .opening, .esAdded:
            isBuffering = true
        case .stopped:
            if isPlaying { isPlaying = false }
            isBuffering = false
            // 从没进过播放就停了（拉不到流的典型表现）：对外报失败，
            // 否则上层以为只是停了，换线/报错都触发不了。
            // load 后 1 秒内的停不算（切源瞬间的状态抖动）。
            if !isStoppedByUser, !hasPlayedCurrentMedia, errorMessage == nil,
                Date().timeIntervalSince(lastLoadDate) > 1
            {
                setError("视频加载失败", source: "stopped-no-play")
            }
        case .ended:
            if isPlaying { isPlaying = false }
            isBuffering = false
            onEnded?()
        case .error:
            if isPlaying { isPlaying = false }
            isBuffering = false
            if !isStoppedByUser, errorMessage == nil {
                setError("视频加载失败", source: "error-state")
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
/// v1.0.6：一个会话只有一个 drawable 容器（PlayerView 在详情页里只挂一份，
/// 全屏只是状态 + 尺寸 + 软件旋转），所以这里不再设 isActive 门——
/// v1.0.5 的门是黑屏的根因之一：内嵌与全屏两个容器来回抢 drawable，
/// 交接时画面丢了（横屏一直黑）。现在容器从不换，画面不会丢。
struct VLCDrawableView: UIViewRepresentable {
    let player: VLCPlayer

    func makeUIView(context: Context) -> VLCDrawableContainerView {
        let view = VLCDrawableContainerView()
        view.onLayout = { [weak player] size in player?.drawableSizeChanged(size) }
        player.attachDrawable(view)
        return view
    }

    func updateUIView(_ uiView: VLCDrawableContainerView, context: Context) {
        // v1.0.7：不要在这里重新接 drawable——原来 PlayerView 每 0.25 秒
        // 重算一次就调一次 attachDrawable，VLC 反复重接画面。drawable 只在
        // makeUIView 接一次；这里只同步尺寸变化（guard 住不变的尺寸）。
        player.drawableSizeChanged(uiView.bounds.size)
    }
}

final class VLCDrawableContainerView: UIView {
    var onLayout: ((CGSize) -> Void)?
    /// VLC 实际渲染进的视图；它的帧由 VLCPlayer.applyVideoRatio 按比例摆放，
    /// 超出容器的部分被裁掉（铺满模式）。
    let videoHost = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        // v1.0.12：画面容器不接点按，点按交给 SwiftUI 的点按层。
        isUserInteractionEnabled = false
        videoHost.backgroundColor = .black
        videoHost.isUserInteractionEnabled = false
        addSubview(videoHost)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?(bounds.size)
    }
}
