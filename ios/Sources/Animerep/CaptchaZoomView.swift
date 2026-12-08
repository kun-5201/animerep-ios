import SwiftUI

/// 图形验证码全屏放大查看：原图只有 150x40，字符重叠、旋转、变色，人眼很难读。
/// 双指缩放 / 拖动查看，点图片或点「换一张」换一张（走同一 loadCaptcha，3 秒限流保留）。
struct CaptchaZoomView: View {
    let image: UIImage
    /// 换一张；返回 nil 表示已换好，返回字符串表示失败原因（限流/网络）。
    let onRefresh: () async -> String?
    let onClose: () -> Void

    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var notice: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .padding(.horizontal, 8)
                .scaleEffect(scale)
                .offset(offset)
                .gesture(
                    MagnificationGesture()
                        .onChanged { value in
                            scale = min(max(lastScale * value, 1), 6)
                        }
                        .onEnded { _ in
                            lastScale = scale
                            if scale == 1 { offset = .zero; lastOffset = .zero }
                        }
                )
                .simultaneousGesture(
                    DragGesture()
                        .onChanged { value in
                            offset = CGSize(
                                width: lastOffset.width + value.translation.width,
                                height: lastOffset.height + value.translation.height
                            )
                        }
                        .onEnded { _ in
                            lastOffset = offset
                            if scale == 1 { offset = .zero; lastOffset = .zero }
                        }
                )
                .onTapGesture {
                    Task { notice = await onRefresh() }
                }

            VStack {
                HStack {
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.headline)
                            .foregroundColor(.white)
                            .padding(12)
                            .background(Color.white.opacity(0.2))
                            .clipShape(Circle())
                    }
                    .padding()
                }
                Spacer()
                VStack(spacing: 10) {
                    if let notice {
                        Text(notice)
                            .font(.subheadline)
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.6))
                            .clipShape(Capsule())
                    }
                    Text("点图片换一张 · 双指缩放，拖动查看")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.7))
                    Button("换一张") {
                        Task { notice = await onRefresh() }
                    }
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .foregroundColor(.white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(AnimerepTokens.accent)
                    .clipShape(Capsule())
                }
                .padding(.bottom, 32)
            }
        }
    }
}
