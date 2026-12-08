import SwiftUI

/// 液态玻璃：iOS 26+ 用系统 glassEffect，低版本退化为毛玻璃材质，不崩。
/// 只做效果层：不改颜色与结构——accent 仍是网易云红 #EA3E3C，频道选中态是粉色玻璃
///（用户 2026-12-08 10:50 定，原版截图的亮蓝已改掉）。
extension View {
    @ViewBuilder
    func glassCard(cornerRadius: CGFloat = 18) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            self.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius))
        }
    }

    @ViewBuilder
    func glassPill() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: Capsule())
        } else {
            self.background(.ultraThinMaterial, in: Capsule())
        }
    }

    @ViewBuilder
    func glassButton() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.tint(.accentColor.opacity(0.25)), in: Capsule())
        } else {
            self.background(.thinMaterial, in: Capsule())
        }
    }

    /// 圆形图标按钮（播放器锁屏、详情页小图标、弹幕发送等）。
    @ViewBuilder
    func glassIconButton() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: Circle())
        } else {
            self.background(.ultraThinMaterial, in: Circle())
        }
    }

    /// 圆角 chip（频道 chips、筛选 pill、剧集数字方块等）。
    @ViewBuilder
    func glassChip(cornerRadius: CGFloat = 999) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            self.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius))
        }
    }

    /// 圆角 chip（带 tint）：选中态保持原色，只加玻璃质感——
    /// 频道选中粉色、剧集选中红、突出按钮红，tint 用原来的色。
    /// 低版本兜底：毛玻璃 + 同色半透明 wash（粉色半透明毛玻璃）。
    @ViewBuilder
    func glassChipTinted(_ tint: Color, cornerRadius: CGFloat = 999) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.tint(tint), in: RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            self.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius))
                .overlay(tint.opacity(0.45), in: RoundedRectangle(cornerRadius: cornerRadius))
        }
    }

    /// 突出按钮（登录/注册/提交反馈等主按钮）：clear 玻璃 + accent tint，低版本回退实色。
    @ViewBuilder
    func glassAccent(cornerRadius: CGFloat = 12) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(
                .clear.tint(AnimerepTokens.accent),
                in: RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            self.background(AnimerepTokens.accent, in: RoundedRectangle(cornerRadius: cornerRadius))
        }
    }

    /// 突出圆形按钮（详情页中央播放按钮、弹幕发送）：clear 玻璃 + accent tint。
    @ViewBuilder
    func glassAccentCircle() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.clear.tint(AnimerepTokens.accent), in: Circle())
        } else {
            self.background(AnimerepTokens.accent, in: Circle())
        }
    }
}
