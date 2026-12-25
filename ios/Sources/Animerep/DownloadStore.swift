import Foundation

/// 离线下载：把解析出的 MP4 直链下到 App 的 Application Support/Downloads/，带进度；
/// 下完可离线播（播放器走同一网页播放页，file:// 直链）。
/// HLS（.m3u8）是流媒体分片，不做离线下载——调用方需先判断类型并如实提示。
final class DownloadStore: NSObject, ObservableObject {
    static let shared = DownloadStore()

    struct DownloadInfo: Codable, Identifiable {
        var id: String { "\(vid)-\(part)" }
        let vid: Int
        let name: String
        let part: String
        let play: String
        let quality: String
        let fileName: String
        let size: Int64
        let downloadedAt: Date
    }

    @Published private(set) var downloads: [DownloadInfo] = []
    @Published private(set) var progress: [String: Double] = [:]
    @Published private(set) var downloadingKeys: Set<String> = []
    @Published var lastError: String?

    private lazy var session: URLSession = {
        URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    }()

    private var activeTasks: [String: URLSessionDownloadTask] = [:]

    private var downloadsDir: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = support.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var metadataURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return support.appendingPathComponent("downloads.json")
    }

    private override init() {
        super.init()
        loadMetadata()
    }

    static func key(vid: Int, part: String) -> String { "\(vid)-\(part)" }

    func isDownloaded(vid: Int, part: String) -> Bool {
        localFile(vid: vid, part: part) != nil
    }

    func isDownloading(vid: Int, part: String) -> Bool {
        downloadingKeys.contains(Self.key(vid: vid, part: part))
    }

    func progressFor(vid: Int, part: String) -> Double {
        progress[Self.key(vid: vid, part: part)] ?? 0
    }

    /// 已下载文件的本地 URL；文件不存在时返回 nil（并清理掉过期记录）。
    func localFile(vid: Int, part: String) -> URL? {
        guard let info = downloads.first(where: { $0.vid == vid && $0.part == part }) else { return nil }
        let url = downloadsDir.appendingPathComponent(info.fileName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            delete(info)
            return nil
        }
        return url
    }

    func download(video: Video, part: String, play: String, quality: String, url: URL) {
        let key = Self.key(vid: video.id, part: part)
        guard !downloadingKeys.contains(key), localFile(vid: video.id, part: part) == nil else { return }
        let task = session.downloadTask(with: url)
        activeTasks[key] = task
        DispatchQueue.main.async {
            self.downloadingKeys.insert(key)
            self.progress[key] = 0
        }
        // 把元信息挂在 task 上，完成时用。
        task.taskDescription = [String(video.id), video.name, part, play, quality].joined(separator: "\u{1F}")
        task.resume()
    }

    func delete(_ info: DownloadInfo) {
        try? FileManager.default.removeItem(at: downloadsDir.appendingPathComponent(info.fileName))
        downloads.removeAll { $0.id == info.id }
        saveMetadata()
    }

    private func loadMetadata() {
        guard let data = try? Data(contentsOf: metadataURL),
            let list = try? JSONDecoder().decode([DownloadInfo].self, from: data)
        else { return }
        downloads = list
    }

    private func saveMetadata() {
        guard let data = try? JSONEncoder().encode(downloads) else { return }
        try? data.write(to: metadataURL)
    }

    static func formatSize(_ bytes: Int64) -> String {
        if bytes >= 1_000_000 {
            return String(format: "%.1f MB", Double(bytes) / 1_000_000.0)
        }
        return String(format: "%.0f KB", Double(bytes) / 1000.0)
    }
}

extension DownloadStore: URLSessionDownloadDelegate {
    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0,
            let desc = downloadTask.taskDescription
        else { return }
        let parts = desc.split(separator: "\u{1F}", omittingEmptySubsequences: false)
        guard parts.count >= 3, let vid = Int(parts[0]) else { return }
        let key = Self.key(vid: vid, part: String(parts[2]))
        let ratio = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        DispatchQueue.main.async {
            if abs((self.progress[key] ?? -1) - ratio) >= 0.01 || ratio >= 1 {
                self.progress[key] = ratio
            }
        }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let desc = downloadTask.taskDescription else { return }
        let parts = desc.split(separator: "\u{1F}", omittingEmptySubsequences: false)
        guard parts.count >= 5, let vid = Int(parts[0]) else { return }
        let name = String(parts[1])
        let part = String(parts[2])
        let play = String(parts[3])
        let quality = String(parts[4])
        let key = Self.key(vid: vid, part: part)
        let safePart = part.replacingOccurrences(of: "/", with: "_")
        let fileName = "\(vid)-\(safePart).mp4"
        let dest = downloadsDir.appendingPathComponent(fileName)
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.moveItem(at: location, to: dest)
            let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? 0
            let info = DownloadInfo(
                vid: vid, name: name, part: part, play: play, quality: quality,
                fileName: fileName, size: size, downloadedAt: Date())
            DispatchQueue.main.async {
                self.downloads.removeAll { $0.id == info.id }
                self.downloads.insert(info, at: 0)
                self.downloadingKeys.remove(key)
                self.progress.removeValue(forKey: key)
                self.saveMetadata()
            }
        } catch {
            DispatchQueue.main.async {
                self.downloadingKeys.remove(key)
                self.progress.removeValue(forKey: key)
                self.lastError = "下载失败：\(error.localizedDescription)"
            }
        }
        activeTasks.removeValue(forKey: key)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error,
            let desc = task.taskDescription
        else { return }
        let parts = desc.split(separator: "\u{1F}", omittingEmptySubsequences: false)
        guard parts.count >= 3, let vid = Int(parts[0]) else { return }
        let key = Self.key(vid: vid, part: String(parts[2]))
        // didFinishDownloadingTo 已成功处理过的不再报错。
        if downloads.contains(where: { $0.id == key }) { return }
        activeTasks.removeValue(forKey: key)
        DispatchQueue.main.async {
            self.downloadingKeys.remove(key)
            self.progress.removeValue(forKey: key)
            self.lastError = "下载失败：\(error.localizedDescription)"
        }
    }
}
