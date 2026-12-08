import AVKit
import Combine
import SwiftUI

/// 播放器共用件：进度条 / 弹幕 / 投屏按钮 / 比例枚举 / 时间格式。
///
/// 分集播放引擎在 VLCPlayer.swift（MobileVLCKit，v1.0.4 起替代这里原来
/// 的 NativePlayer / AVPlayer）：横屏画面只占屏宽 31% 的 bug（AVPlayerLayer
/// 经 UIViewRepresentable 在 VStack 里拿不到满屏尺寸）与 4K hev1
/// （AVFoundation 全栈拒收）都是换引擎的原因。AVPlayer 版已备份到
/// backup-avplayer-1.0.3/。首页轮播仍走 AVPlayer（CarouselPlayer.swift）。
/// SeekSlider / PlayerSeekBar 现在绑 VLCPlayer；AirPlayButton 与引擎无关，保留。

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

/// 视频比例（画框填充方式）：自动 / 铺满 / 适应 / 拉伸。
///
/// 自动按方向自适应（v1.0.4）：横屏全屏时铺满（裁边、不拉伸、不变形；
/// 2.35:1 视频在 19.5:9 屏上左右各裁约 4%），竖屏保持等比适应
///（按宽度正常显示）。铺满 = 视频裁切盖满画框（无黑边）；适应 = 整部
/// 视频完整显示（有黑边也认）；拉伸 = 强制拉成画框比例。
/// 映射到 VLC 的画面比例 / 裁剪在 VLCPlayer.setVideoRatio 里；
/// videoRatio 始终是唯一事实来源，每次现算，所以比例按钮与面板上显示的
/// 模式永远和实际生效的一致。
enum PlayerRatio: String, CaseIterable {
    case auto = "自动"
    case fill = "铺满"
    case fit = "适应"
    case stretch = "拉伸"
}

// MARK: - 进度条（播放/暂停 + 时间 + 可拖动 seek，竖屏/横屏/轮播播放器共用）

/// 可拖动的进度滑杆（只有滑杆本身）：拖动时只改本地 scrubValue（不跟播放进度打架），
/// 松手才 seek。横屏底部栏与竖屏控制条共用这一份 seek 逻辑。
/// v1.0.7：只订阅进度对象（PlaybackProgress）——0.25 秒进度只刷这个滑杆，
/// 不带动整个播放器重算；seek 操作仍走 player。
struct SeekSlider: View {
    @ObservedObject private var progress: PlaybackProgress
    private let player: VLCPlayer
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0

    init(player: VLCPlayer) {
        self.player = player
        self._progress = ObservedObject(wrappedValue: player.progress)
    }

    var body: some View {
        Slider(
            value: Binding(
                get: { isScrubbing ? scrubValue : progress.currentTime },
                set: { scrubValue = $0 }
            ),
            in: 0...max(progress.duration, 1),
            onEditingChanged: { editing in
                if editing {
                    isScrubbing = true
                    scrubValue = progress.currentTime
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
/// v1.0.7：时间与滑杆只订阅进度对象；播放/暂停图标仍跟 player 的 isPlaying
///（状态变化才发布，不跟进度刷）。
struct PlayerSeekBar: View {
    @ObservedObject private var progress: PlaybackProgress
    @ObservedObject private var player: VLCPlayer

    init(player: VLCPlayer) {
        self._player = ObservedObject(wrappedValue: player)
        self._progress = ObservedObject(wrappedValue: player.progress)
    }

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
            PlayerTimeLabel(progress: progress)
            SeekSlider(player: player)
        }
    }
}

/// 时间文字（只订阅进度对象）：0.25 秒进度只刷这一小块，不带动整个播放器重算。
struct PlayerTimeLabel: View {
    @ObservedObject var progress: PlaybackProgress

    var body: some View {
        Text("\(formatPlayerTime(progress.currentTime))/\(formatPlayerTime(progress.duration))")
            .font(.animerepMono(size: AnimerepTokens.size12))
            .foregroundColor(Color.white.opacity(0.92))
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
