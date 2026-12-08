import SwiftUI

/// 设计令牌：按 lizikun（用户自己的 Lizi 原生版音乐播放器，
/// `~/workspace/lizi-ios/ios/Sources/LiziNative/Views/Home/DesignTokens.swift`，
/// 底本壳版 `public/tokens.css`）的设计系统取，只借设计语言，不搬音乐功能。
///
/// - 颜色：浅色纸面 + 墨色文字；唯一 accent 是网易云红 #EA3E3C。
/// - 字体：Fraunces（品牌 / 大标题）未随本包提供，用系统 serif 近似；
///   正文系统字体；数字 / 时长用系统等宽。
/// - 字号 12 / 13 / 14 / 16 / 20 / 25 / 31 / 39（1.25 级数）；
///   圆角 10 / 14 / 20 / 28。
/// - 深色页（详情页按原版截图是深色）用同一套 token 的深色映射：
///   底 #0B0F1A、纸面字 #F4F5F7、次级字 #9AA3B2，accent 仍是 #EA3E3C。
/// - 例外（用户 2026-12-08 10:50 定，不按 lizikun 也不按原版截图）：首页频道 chips
///   选中态是粉色液态玻璃（原版截图是亮蓝色，已改掉），未选中是黑底——token 里单列
///   `channelSelected`。
enum AnimerepTokens {
    // MARK: - 颜色（lizikun --paper / --paper-2 / --ink / --ink-2 / --ink-3 / --accent）

    /// 纸面底色 --paper。
    static let paper = Color(hex: 0xF4F5F7)
    /// 次级纸面 --paper-2（卡片底）。
    static let paper2 = Color(hex: 0xFCFCFD)
    /// 墨色正文 --ink。
    static let ink = Color(hex: 0x1C1C22)
    /// 次级墨色 --ink-2。
    static let ink2 = Color(hex: 0x5A5B64)
    /// 三级墨色 --ink-3（次要文字）。
    static let ink3 = Color(hex: 0x8A8B94)
    /// 唯一 accent：网易云红 --accent。
    static let accent = Color(hex: 0xEA3E3C)
    /// accent 深色 --accent-ink。
    static let accentInk = Color(hex: 0xD23230)
    /// 分隔线 --rule。
    static let rule = Color(hex: 0x1C1C22).opacity(0.09)

    /// 首页频道选中态：粉色液态玻璃 tint（用户 2026-12-08 10:50 定：不要实心蓝色了，
    /// 改粉色液态玻璃；原版截图是亮蓝色 #0A84FF，已按用户要求改掉）。未选中仍是黑底。
    static let channelSelected = Color(hex: 0xEC4899)

    // MARK: - 深色页映射（详情页）

    /// 深色页底：深 navy / 黑。
    static let darkBackground = Color(hex: 0x0B0F1A)
    /// 深色页卡片底。
    static let darkCard = Color(hex: 0x171C28)
    /// 深色页正文（纸面色）。
    static let darkText = Color(hex: 0xF4F5F7)
    /// 深色页次级文字。
    static let darkText2 = Color(hex: 0x9AA3B2)
    /// 深色页三级文字。
    static let darkText3 = Color(hex: 0x6B7280)

    // MARK: - 字号（1.25 级数）

    static let size12: CGFloat = 12
    static let size13: CGFloat = 13
    static let size14: CGFloat = 14
    static let size15: CGFloat = 15
    static let size16: CGFloat = 16
    static let size20: CGFloat = 20
    static let size25: CGFloat = 25
    static let size31: CGFloat = 31
    static let size39: CGFloat = 39

    // MARK: - 圆角

    static let radius10: CGFloat = 10
    static let radius14: CGFloat = 14
    static let radius20: CGFloat = 20
    static let radius28: CGFloat = 28
}

extension Color {
    /// 0xRRGGBB 六位十六进制初始化。
    init(hex: Int) {
        let r = Double((hex >> 16) & 0xFF) / 255
        let g = Double((hex >> 8) & 0xFF) / 255
        let b = Double(hex & 0xFF) / 255
        self.init(red: r, green: g, blue: b)
    }
}

extension Font {
    /// 品牌 / 大标题字体：lizikun --font-display（Fraunces），未随包提供时用系统 serif 近似。
    static func animerepDisplay(size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .serif)
    }

    /// 正文字体：lizikun --font-body（Geist），用系统字体近似。
    static func animerepBody(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }

    /// 数字 / 时长字体：lizikun --font-mono（Geist Mono），用系统等宽近似。
    static func animerepMono(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}
