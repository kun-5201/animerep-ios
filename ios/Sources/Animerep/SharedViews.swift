import SwiftUI

/// 封面图：先显示深色占位，图片后渲染（按用户长期规则：文字先显示，封面后渲染）。
///
/// 尺寸做死，不依赖图片自身尺寸：外层 aspectRatio 按列宽定高，内层图片按精确宽高
/// 裁剪到 bounds。修 v1.0.1 首页网格 bug：旧写法是 ZStack（深色底 + AsyncImage
/// `image.resizable().scaledToFill()`）外加 `.aspectRatio(3/4, .fit).clipped()`，
/// 图片异步加载后自身尺寸会把格子撑大，横版大图溢出盖住下一张卡。
struct CoverImage: View {
    let urlString: String?
    let aspect: CGFloat // 宽高比

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = width / aspect
            ZStack {
                Color(white: 0.12)
                if let urlString, let url = URL(string: urlString) {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let image):
                            image
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: width, height: height)
                                .clipped()
                        default:
                            Color(white: 0.12)
                        }
                    }
                    .frame(width: width, height: height)
                    .clipped()
                }
            }
            .frame(width: width, height: height)
            .clipped()
        }
        .aspectRatio(aspect, contentMode: .fit)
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
                            .glassPill()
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
        .clipped()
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
