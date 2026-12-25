import ImageIO
import SwiftUI
import UIKit

/// 图片缓存 + 降采样（v1.0.7 修卡顿）。
///
/// 原来 CoverImage 直接用 AsyncImage：无缓存、无降采样——首页 8 个分区 × 10 张
/// 卡一滑动就重新下载、重新解码，主线程解码大图，滑动必卡。现在：
/// ① 内存 NSCache（命中直接用，不走网络）；② URLSession 自带 URLCache
/// （HTTP 缓存，磁盘持久，重启后还在）；③ 按显示尺寸降采样后再显示
/// （CGImageSource 缩略图，后台解码，不解原图全尺寸）。
/// 图片源、占位样式都不动：先文字、封面后渲染的规则不变。
actor ImageCache {
    static let shared = ImageCache()
    // NSCache 线程安全：同步命中走这里，滑动复用不再闪占位。
    nonisolated static let syncCache = NSCache<NSString, UIImage>()
    private var memoryCache: NSCache<NSString, UIImage> { Self.syncCache }
    private let session: URLSession
    private var inFlight: [String: Task<UIImage?, Never>] = [:]

    private init() {
        Self.syncCache.totalCostLimit = 120 * 1024 * 1024
        Self.syncCache.countLimit = 300
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(
            memoryCapacity: 100 * 1024 * 1024,
            diskCapacity: 500 * 1024 * 1024,
            diskPath: "limi-image-cache")
        config.requestCachePolicy = .returnCacheDataElseLoad
        session = URLSession(configuration: config)
    }

    /// 取图：内存缓存 → 在途去重 → 网络（走 URLCache）→ 后台降采样 → 记缓存。
    func image(for url: URL, targetWidth: CGFloat) async -> UIImage? {
        // 目标宽按 120pt 分档，避免同一张图因几像素之差占多个缓存位。
        let bucket = max(120, Int(ceil(targetWidth / 120)) * 120)
        let key = "\(url.absoluteString)|w\(bucket)"
        if let cached = memoryCache.object(forKey: key as NSString) {
            return cached
        }
        if let existing = inFlight[key] {
            return await existing.value
        }
        let scale = await MainActor.run { UIScreen.main.scale }
        let maxPixelSize = min(max(Int(CGFloat(bucket) * scale), 100), 1600)
        let session = self.session
        let task = Task.detached(priority: .userInitiated) {
            await Self.load(url: url, maxPixelSize: maxPixelSize, session: session)
        }
        inFlight[key] = task
        let image = await task.value
        inFlight[key] = nil
        if let image {
            memoryCache.setObject(image, forKey: key as NSString, cost: Self.cost(of: image))
        }
        return image
    }

    private static func load(url: URL, maxPixelSize: Int, session: URLSession) async -> UIImage? {
        var request = URLRequest(url: url)
        request.cachePolicy = .returnCacheDataElseLoad
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              !data.isEmpty
        else { return nil }
        return downsampledImage(from: data, maxPixelSize: maxPixelSize)
    }

    /// 后台降采样：只解到显示需要的像素，不解原图全尺寸。
    private static func downsampledImage(from data: Data, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    private static func cost(of image: UIImage) -> Int {
        guard let cgImage = image.cgImage else { return 100_000 }
        return cgImage.bytesPerRow * cgImage.height
    }
}

/// 带缓存的封面图：加载中显示占位（调用方给），加载完显示降采样后的图。
/// 接口与原来 CoverImage 里的 AsyncImage 用法一致，布局、占位都不变。
struct CachedImage<Placeholder: View>: View {
    let urlString: String?
    let targetWidth: CGFloat
    @ViewBuilder let placeholder: () -> Placeholder

    @State private var uiImage: UIImage?
    /// 归一化后的地址：源站封面常带空格/中文，URL(string:) 直接建
    /// 会失败永远占位；百分号编码后再建。缓存键与请求都用归一化串，
    /// 同步命中与异步填充对得上。
    private var normalizedURLString: String? {
        guard let urlString, !urlString.isEmpty else { return nil }
        if URL(string: urlString) != nil { return urlString }
        return urlString.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed)
    }
    private var bucket: Int {
        max(120, Int(ceil(targetWidth / 120)) * 120)
    }
    private var syncImage: UIImage? {
        guard let normalizedURLString else { return nil }
        return ImageCache.syncCache.object(
            forKey: "\(normalizedURLString)|w\(bucket)" as NSString)
    }

    var body: some View {
        Group {
            if let uiImage = uiImage ?? syncImage {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
            } else {
                placeholder()
            }
        }
        // task id 带宽度档：旋转/分屏后需要更大图时重拉，
        // 不拿小图硬撑大格子。
        .task(id: "\(normalizedURLString ?? "")|w\(bucket)") {
            if syncImage == nil { uiImage = nil }
            guard let normalizedURLString,
                  let url = URL(string: normalizedURLString) else { return }
            var image = await ImageCache.shared.image(for: url, targetWidth: targetWidth)
            if image == nil, !Task.isCancelled {
                // 偶发网络抖动失败别永久占位：隔一拍重试一次。
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if !Task.isCancelled {
                    image = await ImageCache.shared.image(
                        for: url, targetWidth: targetWidth)
                }
            }
            if !Task.isCancelled {
                uiImage = image
            }
        }
    }
}
