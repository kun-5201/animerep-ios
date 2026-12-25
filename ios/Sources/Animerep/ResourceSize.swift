import Foundation

/// 资源大小（v1.0.32）：只在详情页元信息区显示，画质面板和播放页不加。
///
/// 数据来源（按顺序试，拿不到就回 nil，界面显示“—”，不编）：
/// 1. 本地文件：文件系统真实大小；
/// 2. 直链 HEAD 的 Content-Length（mp4 等单文件）：真实值；
/// 3. HLS：master playlist 取最高 BANDWIDTH（有 AVERAGE-BANDWIDTH 用它）
///    × 子 playlist 的 EXTINF 总时长估算；media playlist 无码率时抽样
///    首/中/尾分片大小 ÷ 分片时长推平均码率 × 总时长估算；
/// 4. DASH mpd：各 AdaptationSet 最高 bandwidth 之和 × 总时长估算；
/// 5. 解析服务给的 bitrate（kbps）× 已知时长估算（兜底）。
/// 估算值显示带“约”，真实值不带。异步执行、不阻塞起播；
/// 结果按 URL+headers 缓存：成功缓存 1 小时、失败只缓存 60 秒
/// （M9 失败 TTL，旧版失败永久缓存、线路恢复也一直显示“—”），
/// 同一集切画质/重进详情不重复请求。headers（Referer/UA 等）
/// 透传到清单与分片请求，丢了会被 CDN 拒、大小算不出来。
/// 日志只记 host、结果和错误摘要，不记完整直链/token/cookie。
struct ResourceSizeInfo {
    let bytes: Int64
    let estimated: Bool

    var displayText: String {
        ResourceSize.format(bytes: bytes, estimated: estimated)
    }
}

enum ResourceSize {
    /// <1GB 显示 MB（如 856 MB），≥1GB 显示 GB 一位小数（如 1.4 GB），
    /// 估算值带“约”。用十进制（1000 进制），和常见视频站标法一致。
    static func format(bytes: Int64, estimated: Bool) -> String {
        let prefix = estimated ? "约 " : ""
        let value = Double(bytes)
        if value >= 1_000_000_000 {
            return prefix + String(format: "%.1f GB", value / 1_000_000_000)
        }
        if value >= 1_000_000 {
            return prefix + String(format: "%.0f MB", value / 1_000_000)
        }
        return prefix + String(format: "%.0f KB", max(value, 1000) / 1000)
    }

    // MARK: - 缓存与入口

    private static let lock = NSLock()
    private static let gate = SizeGate(limit: 3)
    private static var cache: [String: (info: ResourceSizeInfo?, at: Date)] = [:]
    private static var inflight: [String: Task<ResourceSizeInfo?, Never>] = [:]
    private static let successTTL: TimeInterval = 3600
    private static let failureTTL: TimeInterval = 60

    private static func cacheKey(url: String, headers: [String: String]) -> String {
        if headers.isEmpty { return url }
        let suffix = headers.keys.sorted()
            .map { "\($0.lowercased())=\(headers[$0] ?? "")" }
            .joined(separator: "&")
        return url + "|" + suffix
    }

    /// 取某个播放地址的资源大小。bitrateKbps/durationHint 只作兜底估算用，
    /// 没有就传 nil/0。headers 透传清单/分片请求。
    /// 同一 URL+headers 并发调用只发一份请求。
    static func size(
        for urlString: String, bitrateKbps: Int? = nil, durationHint: Double = 0,
        headers: [String: String] = [:]
    ) async -> ResourceSizeInfo? {
        let key = cacheKey(url: urlString, headers: headers)
        lock.lock()
        if let hit = cache[key] {
            let ttl = hit.info == nil ? failureTTL : successTTL
            if Date().timeIntervalSince(hit.at) < ttl {
                lock.unlock()
                return hit.info
            }
            cache.removeValue(forKey: key)
        }
        if let task = inflight[key] {
            lock.unlock()
            return await task.value
        }
        // v1.0.40 防卡死：detached 后台解析清单（旧版继承主线程），
        // 且全局并发上限 3：12 条路线大小计算不再同时打网络/解析。
        let task = Task.detached(priority: .utility) { () -> ResourceSizeInfo? in
            await gate.acquire()
            let result = await probe(
                urlString: urlString, bitrateKbps: bitrateKbps,
                durationHint: durationHint, headers: headers)
            await gate.release()
            return result
        }
        inflight[key] = task
        lock.unlock()
        let result = await task.value
        lock.lock()
        cache[key] = (info: result, at: Date())
        inflight.removeValue(forKey: key)
        lock.unlock()
        return result
    }

    // MARK: - 探测

    private static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config)
    }()

    private static func probe(
        urlString: String, bitrateKbps: Int?, durationHint: Double,
        headers: [String: String]
    ) async -> ResourceSizeInfo? {
        let host = ladderHost(urlString)
        let result = await probeUncached(
            urlString: urlString, bitrateKbps: bitrateKbps,
            durationHint: durationHint, headers: headers)
        if let result {
            AppLog.log("[size] host=\(host) bytes=\(result.bytes) estimated=\(result.estimated)")
        } else {
            AppLog.log("[size] host=\(host) fail=unknown")
        }
        return result
    }

    private static func probeUncached(
        urlString: String, bitrateKbps: Int?, durationHint: Double,
        headers: [String: String]
    ) async -> ResourceSizeInfo? {
        guard let url = URL(string: urlString) else { return nil }
        if url.isFileURL {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? Int64, size > 0 {
                return ResourceSizeInfo(bytes: size, estimated: false)
            }
            return nil
        }
        guard url.scheme == "http" || url.scheme == "https" else { return nil }

        // HEAD：单文件直链直接拿真实大小；playlist 的 Content-Length
        // 只是清单本身大小，不能当资源大小，跳过走清单解析。
        if let head = await headResponse(url: url, headers: headers),
           head.statusCode == 200,
           head.expectedContentLength > 0,
           !isPlaylistResponse(head, url: url) {
            return ResourceSizeInfo(bytes: head.expectedContentLength, estimated: false)
        }

        // GET 清单（限量下载，Range 不被理会时也不会把整部片下下来）。
        if let (data, response) = await cappedGET(url: url, cap: 1_048_576, headers: headers),
           let http = response, (200...299).contains(http.statusCode) {
            if let text = String(data: data, encoding: .utf8) {
                if text.contains("#EXTM3U") {
                    if let info = await hlsSize(
                        playlist: text, baseURL: http.url ?? url,
                        durationHint: durationHint, headers: headers) {
                        return info
                    }
                } else if text.contains("<MPD") {
                    if let info = dashSize(mpd: text, durationHint: durationHint) {
                        return info
                    }
                }
            }
            // 不是清单：Range 总长或完整 Content-Length 就是真实大小。
            if let total = contentRangeTotal(http) {
                return ResourceSizeInfo(bytes: total, estimated: false)
            }
            if http.statusCode == 200, http.expectedContentLength > 0,
               !isPlaylistResponse(http, url: url) {
                return ResourceSizeInfo(bytes: http.expectedContentLength, estimated: false)
            }
        }

        // 兜底：解析服务给的码率 × 时长。
        if let bitrateKbps, (100...80_000).contains(bitrateKbps), durationHint > 0 {
            let bytes = Int64(Double(bitrateKbps) * 1000 / 8 * durationHint)
            if bytes > 0 {
                return ResourceSizeInfo(bytes: bytes, estimated: true)
            }
        }
        return nil
    }

    private static func isPlaylistResponse(_ response: HTTPURLResponse, url: URL) -> Bool {
        let type = (response.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if type.contains("mpegurl") || type.contains("dash+xml") || type.contains("text/html") {
            return true
        }
        let path = url.path.lowercased()
        return path.hasSuffix(".m3u8") || path.hasSuffix(".mpd")
    }

    private static func contentRangeTotal(_ response: HTTPURLResponse) -> Int64? {
        guard let range = response.value(forHTTPHeaderField: "Content-Range"),
              let slash = range.lastIndex(of: "/") else { return nil }
        let total = range[range.index(after: slash)...]
            .trimmingCharacters(in: .whitespaces)
        guard let value = Int64(total), value > 0 else { return nil }
        return value
    }

    // MARK: - HLS

    private static func hlsSize(
        playlist: String, baseURL: URL, durationHint: Double,
        headers: [String: String]
    ) async -> ResourceSizeInfo? {
        let lines = playlist.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }

        // master playlist：取最高码率 variant，拉它的 media playlist 算总时长。
        var bestBandwidth = 0
        var bestVariantURI: String?
        for (index, line) in lines.enumerated() where line.hasPrefix("#EXT-X-STREAM-INF") {
            let bandwidth = attributeInt("AVERAGE-BANDWIDTH", in: line)
                ?? attributeInt("BANDWIDTH", in: line) ?? 0
            guard bandwidth > bestBandwidth else { continue }
            // variant 地址是下一行非注释行。
            for next in lines[(index + 1)...] where !next.isEmpty {
                if next.hasPrefix("#") { break }
                bestBandwidth = bandwidth
                bestVariantURI = next
                break
            }
        }
        if bestBandwidth > 0 {
            var duration = durationHint
            if let uri = bestVariantURI,
               let variantURL = URL(string: uri, relativeTo: baseURL)?.absoluteURL,
               let (data, response) = await cappedGET(url: variantURL, cap: 1_048_576, headers: headers),
               let http = response, (200...299).contains(http.statusCode),
               let text = String(data: data, encoding: .utf8), text.contains("#EXTM3U") {
                let mediaDuration = extinfTotalDuration(text)
                if mediaDuration > 0 { duration = mediaDuration }
            }
            guard duration > 0 else { return nil }
            let bytes = Int64(Double(bestBandwidth) / 8 * duration)
            return bytes > 0 ? ResourceSizeInfo(bytes: bytes, estimated: true) : nil
        }

        // media playlist：抽样分片推平均码率。
        let segments = mediaSegments(lines)
        let totalDuration = segments.reduce(0) { $0 + $1.duration }
        guard !segments.isEmpty, totalDuration > 0 else { return nil }

        // BYTERANGE 分片同属一个文件：HEAD 那个文件就是真实大小。
        if playlist.contains("#EXT-X-BYTERANGE"),
           let first = segments.first,
           let fileURL = URL(string: first.uri, relativeTo: baseURL)?.absoluteURL,
           let head = await headResponse(url: fileURL, headers: headers),
           head.statusCode == 200, head.expectedContentLength > 0 {
            return ResourceSizeInfo(bytes: head.expectedContentLength, estimated: false)
        }

        var sampleIndexes = Set([0, segments.count / 2, segments.count - 1])
        if segments.count <= 3 { sampleIndexes = Set(segments.indices) }
        var rates: [Double] = []
        for index in sampleIndexes.sorted() {
            let segment = segments[index]
            guard segment.duration > 0,
                  let segmentURL = URL(string: segment.uri, relativeTo: baseURL)?.absoluteURL,
                  let bytes = await remoteFileSize(url: segmentURL, headers: headers) else { continue }
            rates.append(Double(bytes) / segment.duration)
        }
        guard !rates.isEmpty else { return nil }
        let averageRate = rates.reduce(0, +) / Double(rates.count)
        // 非点播清单（无 ENDLIST）列的可能只是窗口：有真实时长就用真实时长。
        let duration = playlist.contains("#EXT-X-ENDLIST") || durationHint <= 0
            ? totalDuration : durationHint
        let bytes = Int64(averageRate * duration)
        return bytes > 0 ? ResourceSizeInfo(bytes: bytes, estimated: true) : nil
    }

    private static func attributeInt(_ name: String, in line: String) -> Int? {
        guard let range = line.range(of: "\(name)=") else { return nil }
        let rest = line[range.upperBound...]
        let digits = rest.prefix { $0.isNumber }
        return Int(digits)
    }

    private static func extinfTotalDuration(_ playlist: String) -> Double {
        playlist.components(separatedBy: .newlines).reduce(0) { sum, raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("#EXTINF:") else { return sum }
            let value = line.dropFirst("#EXTINF:".count).prefix { $0 != "," }
            return sum + (Double(value) ?? 0)
        }
    }

    private static func mediaSegments(
        _ lines: [String]
    ) -> [(duration: Double, uri: String)] {
        var segments: [(duration: Double, uri: String)] = []
        var pendingDuration: Double?
        for line in lines {
            if line.hasPrefix("#EXTINF:") {
                let value = line.dropFirst("#EXTINF:".count).prefix { $0 != "," }
                pendingDuration = Double(value)
            } else if !line.isEmpty, !line.hasPrefix("#"), let duration = pendingDuration {
                segments.append((duration: duration, uri: line))
                pendingDuration = nil
            }
        }
        return segments
    }

    // MARK: - DASH

    private static func dashSize(mpd: String, durationHint: Double) -> ResourceSizeInfo? {
        var duration = durationHint
        if let match = firstMatch(
            #"mediaPresentationDuration="PT(?:(\d+)H)?(?:(\d+)M)?([\d.]+)S""#, in: mpd) {
            let hours = Double(match[1]) ?? 0
            let minutes = Double(match[2]) ?? 0
            let seconds = Double(match[3]) ?? 0
            let parsed = hours * 3600 + minutes * 60 + seconds
            if parsed > 0 { duration = parsed }
        }
        guard duration > 0 else { return nil }
        // 每个 AdaptationSet（视频/音频）取最高 bandwidth，相加。
        var totalBandwidth = 0
        let sets = mpd.components(separatedBy: "<AdaptationSet")
        if sets.count > 1 {
            for set in sets.dropFirst() {
                let values = allMatches(#"bandwidth="(\d+)""#, in: set)
                    .compactMap { Int($0[1]) }
                totalBandwidth += values.max() ?? 0
            }
        } else {
            totalBandwidth = allMatches(#"bandwidth="(\d+)""#, in: mpd)
                .compactMap { Int($0[1]) }.max() ?? 0
        }
        guard totalBandwidth > 0 else { return nil }
        let bytes = Int64(Double(totalBandwidth) / 8 * duration)
        return bytes > 0 ? ResourceSizeInfo(bytes: bytes, estimated: true) : nil
    }

    private static func firstMatch(_ pattern: String, in text: String) -> [String]? {
        allMatches(pattern, in: text).first
    }

    private static func allMatches(_ pattern: String, in text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).map { match in
            (0..<match.numberOfRanges).map { index in
                guard let r = Range(match.range(at: index), in: text) else { return "" }
                return String(text[r])
            }
        }
    }

    // MARK: - 网络小工具

    private static func makeRequest(
        url: URL, method: String, headers: [String: String]
    ) -> URLRequest {
        var request = URLRequest(
            url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = method
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        // 解析返回的 headers 透传（Referer/UA 覆盖默认 UA），
        // 只记键名不记值（日志口径同播放链）。
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        return request
    }

    private static func headResponse(
        url: URL, headers: [String: String]
    ) async -> HTTPURLResponse? {
        do {
            let (_, response) = try await session.data(
                for: makeRequest(url: url, method: "HEAD", headers: headers))
            return response as? HTTPURLResponse
        } catch {
            return nil
        }
    }

    /// 单个远程文件大小：HEAD 的 Content-Length，没有就 Range 探总长。
    private static func remoteFileSize(url: URL, headers: [String: String] = [:]) async -> Int64? {
        if let head = await headResponse(url: url, headers: headers),
           head.statusCode == 200, head.expectedContentLength > 0 {
            return head.expectedContentLength
        }
        var request = makeRequest(url: url, method: "GET", headers: headers)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let fetcher = CappedFetcher()
        let (_, response) = await fetcher.fetch(request: request, cap: 65_536, session: session)
        guard let http = response else { return nil }
        if let total = contentRangeTotal(http) { return total }
        if http.statusCode == 200, http.expectedContentLength > 0 {
            return http.expectedContentLength
        }
        return nil
    }

    /// 限量 GET：最多读 cap 字节就停，Range 不被理会时也不会整片下载。
    private static func cappedGET(
        url: URL, cap: Int, headers: [String: String]
    ) async -> (Data, HTTPURLResponse?)? {
        var request = makeRequest(url: url, method: "GET", headers: headers)
        request.setValue("bytes=0-\(cap - 1)", forHTTPHeaderField: "Range")
        let fetcher = CappedFetcher()
        let (data, response) = await fetcher.fetch(request: request, cap: cap, session: session)
        guard response != nil else { return nil }
        return (data, response)
    }
}

/// 限量下载器：累积到 cap 字节立刻取消，只回已读部分 + 响应头。
private final class CappedFetcher: NSObject, URLSessionDataDelegate {
    private var data = Data()
    private var response: HTTPURLResponse?
    private var cap = 0
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse?), Never>?
    private var finished = false
    private var task: URLSessionDataTask?

    func fetch(
        request: URLRequest, cap: Int, session: URLSession
    ) async -> (Data, HTTPURLResponse?) {
        self.cap = cap
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            // 每个 fetcher 用独立 session 带 delegate，用完失效，不留连接。
            let config = session.configuration
            let delegateSession = URLSession(
                configuration: config, delegate: self, delegateQueue: nil)
            let task = delegateSession.dataTask(with: request)
            self.task = task
            task.resume()
            delegateSession.finishTasksAndInvalidate()
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        continuation?.resume(returning: (data, response))
        continuation = nil
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        self.response = response as? HTTPURLResponse
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        self.data.append(data)
        if self.data.count >= cap {
            self.data = Data(self.data.prefix(cap))
            dataTask.cancel()
            finish()
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
    ) {
        finish()
    }
}

/// 大小计算并发闸门：同时最多 limit 个探测，其余排队（后台等，不占主线程）。
private actor SizeGate {
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    init(limit: Int) { self.limit = limit }
    func acquire() async {
        if running < limit { running += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if waiters.isEmpty { running -= 1 }
        else { waiters.removeFirst().resume() }
    }
}
