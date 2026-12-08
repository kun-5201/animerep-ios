import SwiftUI

/// 封面图：先显示深色占位，图片后渲染（按用户长期规则：文字先显示，封面后渲染）。
struct CoverImage: View {
    let urlString: String?
    let aspect: CGFloat // 宽高比

    var body: some View {
        ZStack {
            Color(white: 0.12)
            if let urlString, let url = URL(string: urlString) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        Color(white: 0.12)
                    }
                }
            }
        }
        .aspectRatio(aspect, contentMode: .fit)
        .clipped()
    }
}

struct VideoCard: View {
    let video: Video

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            CoverImage(urlString: video.pic, aspect: 3.0 / 4.0)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(alignment: .bottomLeading) {
                    if let continu = video.continu, !continu.isEmpty {
                        Text(continu)
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.55), in: Capsule())
                            .padding(6)
                    }
                }
            Text(video.name)
                .font(.subheadline)
                .fontWeight(.medium)
                .lineLimit(1)
            if let type = video.type, !type.isEmpty {
                Text(type)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

struct ErrorBanner: View {
    let message: String
    var body: some View {
        Text(message)
            .font(.subheadline)
            .foregroundColor(.red)
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard()
            .padding(.horizontal)
    }
}
