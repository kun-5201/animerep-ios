import SwiftUI

/// 影视结果卡（v1.0.35 搜索整合后，影视搜索并入 SearchView，
/// 这里只留卡片，首页/分类/搜索共用）。
/// 影视源结果卡：封面先占位后渲染（与 VideoCard 同规则：文字先显示），
/// 下面是片名 + 类型/年份/备注。
struct LibreTVVideoCard: View {
    let video: LibreTVVideo

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            CoverImage(urlString: video.pic, aspect: 3.0 / 4.0)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(alignment: .bottomLeading) {
                    if let remarks = video.remarks, !remarks.isEmpty {
                        Text(remarks)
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
            let meta = [video.typeName, video.year].compactMap { $0 }.filter { !$0.isEmpty }
            if !meta.isEmpty {
                Text(meta.joined(separator: " / "))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
        .clipped()
    }
}
