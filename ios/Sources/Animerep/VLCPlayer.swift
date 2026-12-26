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
    /// 已缓存到的位置（秒，v1.0.45）：进度条三段里的中间段。
    /// 注意是估算值——MobileVLCKit 3.7 公开头文件没有 buffering
    /// percent delegate（4.0 才有），这里用 media statistics 的
    /// readBytes 增量 ÷ 实测内容字节率估算（见 VLCPlayer.pollTime
    /// 的 buffer-est 注释/日志），不编假精确值；估不出来时等于
    /// currentTime（不显示假缓存段）。
    @Published private(set) var bufferedEnd: Double = 0
    /// 缓冲百分比 0–99（估算，见上）；nil = 估不出来，界面只显示
    /// 已缓存秒数或“缓冲中…”，不编百分比。
    @Published private(set) var bufferingPercent: Double?
    /// 正在加载/缓冲（opening/buffering，或起播后进度停滞）：
    /// 只有中央缓冲提示与进度条订阅它，全页不跟着重算。
    @Published private(set) var isBuffering = false

    /// 已缓存领先参考位置的秒数（估算，>=0）：参考位置是
    /// pendingSeek ?? currentTime，由轮询算好发布——pending 还没
    /// 应用时 currentTime 是 0，拿 bufferedEnd-currentTime 会
    /// 显示“已缓存 2423 秒”这种假数。
    @Published private(set) var bufferedAhead: Double = 0

    /// 只有变化超过阈值才发布（暂停时同一数值反复写不再刷订阅者）。
    func update(
        currentTime: Double, duration: Double,
        bufferedEnd: Double, bufferedAhead: Double,
        bufferingPercent: Double?, isBuffering: Bool
    ) {
        if abs(currentTime - self.currentTime) > 0.05 {
            self.currentTime = currentTime
        }
        if abs(duration - self.duration) > 0.05 {
            self.duration = duration
        }
        if abs(bufferedEnd - self.bufferedEnd) > 0.25 {
            self.bufferedEnd = bufferedEnd
        }
        if abs(bufferedAhead - self.bufferedAhead) > 0.25 {
            self.bufferedAhead = bufferedAhead
        }
        switch (bufferingPercent, self.bufferingPercent) {
        case (nil, nil):
            break
        case let (new?, old?):
            if abs(new - old) >= 1 { self.bufferingPercent = new }
        default:
            self.bufferingPercent = bufferingPercent
        }
        if isBuffering != self.isBuffering {
            self.isBuffering = isBuffering
        }
    }

    /// 只改缓冲标志（状态变化时立刻反映，不等下一次轮询）。
    func setBuffering(_ buffering: Bool) {
        if buffering != isBuffering { isBuffering = buffering }
    }

    /// 换源时强制归零（不受阈值影响）。
    func reset() {
        currentTime = 0
        duration = 0
        bufferedEnd = 0
        bufferedAhead = 0
        bufferingPercent = nil
        isBuffering = true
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
    /// 有效播放位置（切线/回落保进度读它，M4 + v1.0.45）：
    /// pendingSeek 还在就用它；pending 已应用但 currentTime 还没
    /// 真正推进（seek 后卡缓冲、time 掉回 0）时用 resumePosition
    /// 兜底——旧版 pendingSeek 一清、currentTime 又是 0.1，回落
    /// 就把 2423/10 秒的进度丢成 0.1（2026-12-25 日志）。
    var effectivePosition: Double {
        if let pendingSeek { return pendingSeek }
        if currentTime > 0.5 { return max(currentTime, resumePosition) }
        return resumePosition
    }
    /// 本次 load 的起始位置与最后有效位置：load 时记起始，
    /// 用户 seek 时记目标，轮询只往上抬（进度真推进了才抬，
    /// 缓冲中 time 掉回 0 不往下拉）。切集 load 会重记，不跨集残留。
    private var resumePosition: Double = 0
    private var loadStartPosition: Double = 0
    private var maxPositionSinceLoad: Double = 0
    /// 本次 load 出过画面没有（videoSize>0）：起播判死/成功清 prev
    /// 都要它，光 time 跳变/空转不算播起来了。
    var hasFirstFrame: Bool { firstFrameLogged }
    private var lastStateName = "none"
    private var firstFrameLogged = false
    private var seekGeneration = 0
    private var loadContext = ""
    // seek 防抖（v1.0.45，治 seek 风暴）：同目标 1 秒内重复忽略，
    // 任意两次接受的 seek 至少间隔 0.35 秒；被忽略的只计数，
    // 下一次接受时汇总记一条日志，不再一条 seek 一条日志刷屏。
    private var lastSeekTarget: Double?
    private var lastSeekDate = Date.distantPast
    private var suppressedSeekCount = 0
    // 缓存估算状态（buffer-est，见 pollTime）：锚点 = 上次
    // load/seek 的目标位置与当时的 readBytes；内容字节率靠
    // demuxReadBytes 增量 ÷ 进度增量实测（EMA）。
    private var bufferAnchorTime: Double = 0
    private var bufferAnchorRead: UInt32?
    private var contentBytesPerSecond: Double?
    private var lastDemuxRead: UInt32?
    private var lastPollPosition: Double = 0
    private var bufferedEndEstimate: Double = 0
    private var lastBufferLogDate = Date.distantPast
    /// 进度最后一次真推进的时刻（停滞缓冲判定用）。
    private var lastAdvanceDate = Date()
    private var lastAdvancePosition: Double = 0
    // 缓冲卡住自恢复（v1.0.46）：已缓存够了却不续播时踢醒
    // libvlc（play() 非切换语义）；节流 6 秒、每段停滞最多 3 次，
    // 进度真推进就清零。踢不活由 PlayerView 停滞监控超时回落。
    private var lastBufferKickDate = Date.distantPast
    private var bufferKickCount = 0
    /// 本次 load/seek 后进度真推进过没有（v1.0.47）：缓冲提示
    /// 以实际推进为准——libvlc 状态常停在 buffering、或迟迟不
    /// 回 playing，进度明明在走提示还挂着（2026-12-26《火旺》
    /// 00:08 播片头挂“缓冲中…已缓存约 120 秒”截图）。
    private var hasAdvancedSinceLoad = false
    private var lastBufferSuppressLogDate = Date.distantPast
    /// 进度最近 1.5 秒内真推进过：正在播，绝不显示缓冲提示。
    private var isAdvancingRecently: Bool {
        hasAdvancedSinceLoad
            && Date().timeIntervalSince(lastAdvanceDate) < 1.5
    }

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
        resumePosition = 0
        loadStartPosition = 0
        maxPositionSinceLoad = 0
        progress.setBuffering(false)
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
        // 回落保进度锚点：起始位置记死，pending 应用后 currentTime
        // 还没推进时 effectivePosition 靠它兜底（v1.0.45）。
        resumePosition = clampedStart
        loadStartPosition = clampedStart
        maxPositionSinceLoad = clampedStart
        lastAdvanceDate = Date()
        lastAdvancePosition = clampedStart
        bufferKickCount = 0
        lastBufferKickDate = Date.distantPast
        hasAdvancedSinceLoad = false
        // 新媒体：seek 防抖与缓存估算锚点重置（字节率是上一条线
        // 的，不带过来；锚点 readBytes 等新媒体首个轮询再定）。
        lastSeekTarget = nil
        suppressedSeekCount = 0
        bufferAnchorTime = clampedStart
        bufferAnchorRead = nil
        contentBytesPerSecond = nil
        lastDemuxRead = nil
        lastPollPosition = 0
        bufferedEndEstimate = clampedStart
        if startPaused { progress.setBuffering(false) }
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
        // 起播超时（按推进量判，v1.0.45）：旧版只看 currentTime<=0.5，
        // seek 到远处起播时 time 一跳到 2423.7 就永远不超时——画面
        // 没出、卡在缓冲也判不了死（2026-12-25 洛雪 4K 日志）。
        // 现在看相对起始位置的推进量 + 首帧：出帧且推进>=1 秒，
        // 或推进>=15 秒（纯音频/首帧日志漏记兜底），才算起播成功；
        // 否则 timeout 秒报失败走回落（回落位置 effectivePosition
        // 保起始进度）。4K 线起播慢，调用方传 30 秒，别 15 秒误杀。
        // 用户暂停/退后台不报。换源会改 lastLoadDate，旧定时器作废。
        let loadDate = lastLoadDate
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            await MainActor.run { [weak self] in
                guard let self, self.lastLoadDate == loadDate,
                      !self.isStoppedByUser, !self.isPaused,
                      UIApplication.shared.applicationState == .active,
                      self.errorMessage == nil,
                      self.mediaPlayer.state != .ended,
                      self.mediaPlayer.state != .stopped
                else { return }
                let advanced = self.maxPositionSinceLoad - self.loadStartPosition
                let started = (self.firstFrameLogged && advanced >= 1)
                    || advanced >= 15
                guard !started else { return }
                AppLog.log("[vlc] load timeout \(Int(timeout))s t=\(String(format: "%.1f", self.currentTime)) start=\(String(format: "%.1f", self.loadStartPosition)) advanced=\(String(format: "%.1f", advanced)) firstFrame=\(self.firstFrameLogged) state=\(self.mediaPlayer.state.rawValue) host=\(url.host ?? "-") ctx=\(self.loadContext)")
                self.setError("视频加载失败", source: "load-timeout")
            }
        }
    }

    func pause() {
        isPaused = true
        progress.setBuffering(false)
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
        resumePosition = 0
        loadStartPosition = 0
        maxPositionSinceLoad = 0
        progress.setBuffering(false)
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
    /// v1.0.45 防 seek 风暴（2026-12-25 日志：2 秒 132 条
    /// seek target=0.0 from=2423.7，随后主线程卡死 10.1 秒）：
    /// ① 时长还没读到（<=1）且没在播时，外部 seek 一律忽略——
    /// 那是进度条在 load 归零瞬间被误触的假 seek，旧版它把
    /// pendingSeek=10 覆盖成 0.1，回落进度全丢；
    /// ② 同目标 1 秒内重复忽略；③ 接受的 seek 间隔至少 0.35 秒。
    /// 被忽略的只计数+节流日志，不再一条一条刷。
    func seek(to seconds: Double) {
        seekInternal(to: seconds, isPendingApply: false)
    }

    private func seekInternal(to seconds: Double, isPendingApply: Bool) {
        guard seconds.isFinite, seconds >= 0 else { return }
        var target = seconds
        if duration > 1 {
            target = min(target, max(0, duration - 0.5))
        }
        if !isPendingApply {
            if duration <= 1, !mediaPlayer.isPlaying,
               mediaPlayer.state != .paused {
                noteSuppressedSeek(target: target, reason: "duration-unknown")
                return
            }
            let now = Date()
            let sinceLast = now.timeIntervalSince(lastSeekDate)
            if let lastSeekTarget, abs(target - lastSeekTarget) < 0.5,
               sinceLast < 1 {
                noteSuppressedSeek(target: target, reason: "same-target")
                return
            }
            if sinceLast < 0.35 {
                noteSuppressedSeek(target: target, reason: "rate-limit")
                return
            }
        }
        lastSeekTarget = target
        lastSeekDate = Date()
        let suppressed = suppressedSeekCount
        suppressedSeekCount = 0
        AppLog.log("[vlc] seek target=\(String(format: "%.1f", target)) from=\(String(format: "%.1f", currentTime)) dur=\(String(format: "%.1f", duration)) suppressed=\(suppressed) ctx=\(loadContext)")
        // 保进度锚点跟到目标：seek 后卡缓冲/回落都从这里续。
        resumePosition = target
        if !hasPlayedCurrentMedia {
            // 起播前 seek 改了起始位置：超时判定的推进量从新目标算，
            // 不然 maxPosition 跳到目标就假装推进了几千秒。
            loadStartPosition = target
            maxPositionSinceLoad = target
        }
        lastAdvanceDate = Date()
        lastAdvancePosition = target
        hasAdvancedSinceLoad = false
        // 缓存估算锚点重置到目标（旧位置的已下载量不算新位置的）。
        bufferAnchorTime = target
        bufferAnchorRead = nil
        bufferedEndEstimate = target
        if mediaPlayer.isPlaying || mediaPlayer.state == .paused {
            applySeek(target, attempt: 0)
        } else {
            pendingSeek = target
        }
    }

    /// 被防抖忽略的 seek：计数，首条与每 50 条记一条日志。
    private func noteSuppressedSeek(target: Double, reason: String) {
        suppressedSeekCount += 1
        if suppressedSeekCount == 1 || suppressedSeekCount % 50 == 0 {
            AppLog.log("[vlc] seek suppressed target=\(String(format: "%.1f", target)) reason=\(reason) count=\(suppressedSeekCount) ctx=\(loadContext)")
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
        let validSeconds = seconds.isFinite && seconds >= 0
        var newDuration = progress.duration
        if let length = mediaPlayer.media?.length.intValue, length > 0 {
            newDuration = Double(length) / 1000
        } else if mediaPlayer.position > 0, progress.currentTime > 0 {
            // 媒体时长还没读到时，用 当前时间 / 播放进度 推算。
            newDuration = progress.currentTime / Double(mediaPlayer.position)
        }
        // 保进度锚点只往上抬：进度真推进了才抬 resumePosition，
        // 缓冲中 time 掉回 0 不往下拉（回落靠它兜底，v1.0.45）。
        if validSeconds {
            if seconds > maxPositionSinceLoad {
                maxPositionSinceLoad = seconds
            }
            if seconds > resumePosition,
               mediaPlayer.isPlaying || mediaPlayer.state == .paused {
                resumePosition = seconds
            }
            if seconds > lastAdvancePosition + 0.1 {
                lastAdvancePosition = seconds
                lastAdvanceDate = Date()
                bufferKickCount = 0
                hasAdvancedSinceLoad = true
                // 进度在推进就是播起来了，哪怕 libvlc 状态还没回
                // playing（hasPlayed 靠它，停播误报/踢醒都看它）。
                if !hasPlayedCurrentMedia { hasPlayedCurrentMedia = true }
                if !isPaused, !isPlaying { isPlaying = true }
            } else if seconds < lastAdvancePosition - 2 {
                // seek/缓冲重置让 time 掉回去：推进基准跟着掉，
                // 但 lastAdvanceDate 不刷新，停滞判定照常计时。
                lastAdvancePosition = seconds
            }
        }
        let referencePosition = pendingSeek
            ?? (validSeconds ? seconds : progress.currentTime)
        updateBufferEstimate(
            referencePosition: referencePosition,
            position: validSeconds ? seconds : nil,
            duration: newDuration)
        // 缓冲判定：opening/buffering、还没起播的加载期、或起播后
        // 进度停滞 >=2.5 秒（seek 后卡缓冲 time 不动那种）。
        // 暂停/报错/播完不算缓冲（中央提示不跟播放键打架）。
        let state = mediaPlayer.state
        let stallSeconds = Date().timeIntervalSince(lastAdvanceDate)
        let stalled = state == .playing && stallSeconds >= 2.5
        // v1.0.47：以实际推进为准。进度最近在推进就绝不算缓冲，
        // 不管 libvlc 状态停在 buffering 还是 hasPlayed 没置上；
        // 估算 ahead 再大也不参与这个判定。
        let advancing = isAdvancingRecently
        let buffering = !isPaused && !isStoppedByUser
            && errorMessage == nil && mediaPlayer.media != nil
            && state != .ended && state != .error
            && !advancing
            && (state == .opening || state == .buffering || stalled
                || !hasPlayedCurrentMedia)
        if advancing, !isPaused, errorMessage == nil,
           state == .opening || state == .buffering
               || !hasPlayedCurrentMedia,
           Date().timeIntervalSince(lastBufferSuppressLogDate) >= 5 {
            lastBufferSuppressLogDate = Date()
            AppLog.log("[vlc] buffer-overlay suppressed advancing t=\(String(format: "%.1f", referencePosition)) state=\(state.rawValue) ctx=\(loadContext)")
        }
        let ahead = max(0, bufferedEndEstimate - referencePosition)
        // 百分比是估算：已缓存秒数 ÷ network-caching 目标 6 秒。
        // v1.0.46：ahead 已达目标还卡着时不再封顶显示 99%——
        // 估算 ahead 本就可能虚高（字节率低估），99% 挂着不动
        // 正是用户截图的样子；此时 percent=nil，界面只显示
        // “缓冲中… 已缓存约 N 秒”，同时下面踢醒恢复。
        let percent: Double? = (buffering && contentBytesPerSecond != nil
            && ahead < 6) ? ahead / 6 * 100 : nil
        // 缓冲自恢复：起播后进度停滞 >=5 秒、估算已缓存 >=3 秒
        // 却不续播（libvlc buffering 状态不回 playing 的典型卡法，
        // 2026-12-26《火旺》99%/已缓存 14 秒截图），主动 play()
        // 踢醒；每 6 秒最多一次、每段停滞最多 3 次，踢不活交给
        // PlayerView 停滞监控 30/40 秒超时回落换线。
        if buffering, hasPlayedCurrentMedia, stallSeconds >= 5,
           ahead >= 3, bufferKickCount < 3,
           Date().timeIntervalSince(lastBufferKickDate) >= 6 {
            lastBufferKickDate = Date()
            bufferKickCount += 1
            AppLog.log("[vlc] buffer-kick #\(bufferKickCount) stall=\(String(format: "%.1f", stallSeconds))s ahead=\(String(format: "%.1f", ahead))s state=\(state.rawValue) t=\(String(format: "%.1f", referencePosition)) ctx=\(loadContext)")
            mediaPlayer.play()
            mediaPlayer.rate = Float(playbackSpeed)
        }
        // 只写进度对象（带变化阈值）：进度条/时间/缓冲提示才订阅它，
        // PlayerView 全页不再跟着每 0.5 秒重算。
        progress.update(
            currentTime: validSeconds ? seconds : progress.currentTime,
            duration: newDuration,
            bufferedEnd: newDuration > 0
                ? min(bufferedEndEstimate, newDuration) : bufferedEndEstimate,
            // 估算顶到 30 秒上限 = 字节率明显低估、不可信：
            // 秒数不显示（传 0，界面只显示“缓冲中…”），
            // 进度条缓存段仍按钳制后的 bufferedEnd 画。
            bufferedAhead: ahead >= 29.5 ? 0 : ahead,
            bufferingPercent: percent,
            isBuffering: buffering)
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

    /// 缓存进度估算（buffer-est，v1.0.45）：MobileVLCKit 3.7 公开
    /// 头文件没有 buffering percent delegate（4.0 才有），只能用
    /// VLCMedia.statistics（readBytes/demuxReadBytes/inputBitrate/
    /// demuxBitrate，const int/float）估算：
    /// 已下载媒体秒数 ≈ (readBytes - 锚点readBytes) ÷ 内容字节率，
    /// bufferedEnd ≈ 锚点位置 + 已下载秒数。内容字节率靠播放中
    /// demuxReadBytes 增量 ÷ 进度增量实测（EMA），没实测出来前
    /// 先用 demuxBitrate 播种（量级不对会被实测样本很快纠正）。
    /// readBytes 是 32 位 int、大文件会溢出，用 UInt32 回绕差。
    /// 估不出来（无统计/无字节率）时 bufferedEnd 只贴着当前位置，
    /// 不显示假缓存段。日志带 buffer-est 标记 + 原始统计值，
    /// 真机日志可据此校准，不是真值。
    private func updateBufferEstimate(
        referencePosition: Double, position: Double?, duration: Double
    ) {
        guard let stats = mediaPlayer.media?.statistics else {
            bufferedEndEstimate = max(bufferedEndEstimate, referencePosition)
            return
        }
        let read = UInt32(bitPattern: stats.readBytes)
        let demux = UInt32(bitPattern: stats.demuxReadBytes)
        // 内容字节率实测：播放中 demux 消费字节 ÷ 推进秒数。
        if let lastDemuxRead, let position, mediaPlayer.isPlaying {
            let positionDelta = position - lastPollPosition
            let demuxDelta = Double(demux &- lastDemuxRead)
            if positionDelta > 0.05, positionDelta < 2, demuxDelta > 0 {
                let sample = demuxDelta / positionDelta
                if sample > 10_000, sample < 20_000_000 {
                    if let current = contentBytesPerSecond {
                        contentBytesPerSecond = current * 0.7 + sample * 0.3
                    } else {
                        contentBytesPerSecond = sample
                    }
                }
            }
        }
        lastDemuxRead = demux
        if let position { lastPollPosition = position }
        // 还没实测样本时用 demuxBitrate 播种（估算，见上）。
        if contentBytesPerSecond == nil {
            let seed = Double(stats.demuxBitrate)
            if seed > 10_000, seed < 20_000_000 {
                contentBytesPerSecond = seed
            }
        }
        if bufferAnchorRead == nil, read > 0 || demux > 0 {
            bufferAnchorRead = read
        }
        if let anchor = bufferAnchorRead,
           let bytesPerSecond = contentBytesPerSecond, bytesPerSecond > 0 {
            let downloadedSeconds = Double(read &- anchor) / bytesPerSecond
            if downloadedSeconds >= 0, downloadedSeconds < 3600 {
                var end = bufferAnchorTime + downloadedSeconds
                // network-caching 目标 6 秒，HLS 分片再大也有限；
                // 估出领先 >30 秒多半是字节率低估（旧封顶 120 秒
                // 直接显示“已缓存约 120 秒”，2026-12-26 截图），
                // 钳到 30 秒，顶格的秒数在发布时隐藏不显示。
                end = min(end, referencePosition + 30)
                if duration > 0 { end = min(end, duration) }
                end = max(end, referencePosition)
                // 同一锚点内只往前走（分片突发下载的估算抖动不回退）。
                bufferedEndEstimate = max(bufferedEndEstimate, end)
            }
        }
        if bufferedEndEstimate < referencePosition {
            bufferedEndEstimate = referencePosition
        }
        // 缓冲中每 5 秒记一条估算日志（节流，不刷屏）。
        let state = mediaPlayer.state
        if (state == .buffering || state == .opening || !hasPlayedCurrentMedia),
           !isPaused, errorMessage == nil,
           Date().timeIntervalSince(lastBufferLogDate) >= 5 {
            lastBufferLogDate = Date()
            let aheadText = String(
                format: "%.1f", max(0, bufferedEndEstimate - referencePosition))
            let bpsText = contentBytesPerSecond
                .map { String(format: "%.0f", $0) } ?? "nil"
            AppLog.log("[vlc] buffer-est ahead=\(aheadText)s readBytes=\(stats.readBytes) demuxReadBytes=\(stats.demuxReadBytes) inputBitrate=\(String(format: "%.0f", Double(stats.inputBitrate))) demuxBitrate=\(String(format: "%.0f", Double(stats.demuxBitrate))) bps=\(bpsText) state=\(state.rawValue) t=\(String(format: "%.1f", referencePosition)) ctx=\(loadContext)")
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
            progress.setBuffering(false)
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
                // 内部应用 pending：时长可能还没读到、防抖也别误杀，
                // 走内部通道；resumePosition 已在 load/seek 时记好，
                // pending 清掉后 effectivePosition 靠它兜底不丢进度。
                seekInternal(to: pending, isPendingApply: true)
            }
            mediaPlayer.rate = Float(playbackSpeed)
        case .paused:
            if isPlaying { isPlaying = false }
            isBuffering = false
            progress.setBuffering(false)
            isPaused = true
        case .buffering:
            isBuffering = true
            // 进度在推进时状态回调也不许把提示挂上（v1.0.47，
            // 轮询同口径，以实际推进为准）。
            if !isPaused, !isAdvancingRecently {
                progress.setBuffering(true)
            }
        case .opening, .esAdded:
            isBuffering = true
            // esAdded 是起播后瞬时状态，不闪缓冲提示；opening 才显示。
            if mediaPlayer.state == .opening, !isPaused,
               !isAdvancingRecently {
                progress.setBuffering(true)
            }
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
            progress.setBuffering(false)
            onEnded?()
        case .error:
            if isPlaying { isPlaying = false }
            isBuffering = false
            progress.setBuffering(false)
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
