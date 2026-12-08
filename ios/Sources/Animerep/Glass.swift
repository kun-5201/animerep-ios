import SwiftUI

/// 液态玻璃：iOS 26+ 用系统 glassEffect，低版本退化为毛玻璃材质，不崩。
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
}
