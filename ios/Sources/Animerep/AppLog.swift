import SwiftUI
import UIKit

/// 软件内日志：落盘 Documents，重启保留；不记凭证/密码/token。
enum AppLog {
    private static let queue = DispatchQueue(label: "deadman.applog")
    static var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("deadman.log")
    }
    private static var writeCount = 0
    static func log(_ message: String) {
        // v1.0.40：格式化与文件 IO 全在后台队列（旧版每次调用在
        // 调用线程新建 DateFormatter，探查刷日志时挤主线程）。
        let date = Date()
        queue.async {
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let line = "[\(fmt.string(from: date))] \(message)\n"
            if let data = line.data(using: .utf8) {
                if FileManager.default.fileExists(atPath: fileURL.path),
                   let handle = try? FileHandle(forWritingTo: fileURL) {
                    handle.seekToEndOfFile(); handle.write(data); try? handle.close()
                } else {
                    try? data.write(to: fileURL)
                }
            }
            // 上限约 2MB，超了截前半（每 100 条查一次，不每条 stat）。
            writeCount += 1
            if writeCount % 100 == 0,
               let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
               let size = attrs[.size] as? Int, size > 2_000_000,
               let text = try? String(contentsOf: fileURL, encoding: .utf8) {
                try? String(text.suffix(1_000_000)).write(to: fileURL, atomically: true, encoding: .utf8)
            }
        }
    }
    static func read() -> String {
        (try? String(contentsOf: fileURL, encoding: .utf8)) ?? "暂无日志"
    }
    static func clear() { try? FileManager.default.removeItem(at: fileURL) }
}

struct AppLogView: View {
    @State private var text = ""
    var body: some View {
        ScrollView {
            Text(text.isEmpty ? "暂无日志" : text)
                .font(.system(size: 11, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .textSelection(.enabled)
        }
        .navigationTitle("日志")
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button("复制") { UIPasteboard.general.string = text }
                ShareLink(item: text) { Text("导出") }
                Button("清空", role: .destructive) { AppLog.clear(); text = "" }
            }
        }
        .onAppear { text = AppLog.read() }
    }
}

/// 主线程卡顿自检（v1.0.40）：后台每 2 秒 ping 主线程，
/// 响应超过 0.5 秒记一条 [perf] 日志，下次卡死能直接看卡了多久。
enum PerfWatchdog {
    private static var started = false
    static func start() {
        guard !started else { return }
        started = true
        DispatchQueue.global(qos: .utility).async {
            while true {
                Thread.sleep(forTimeInterval: 2)
                let sent = Date()
                let sem = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { sem.signal() }
                _ = sem.wait(timeout: .now() + 10)
                let stall = Date().timeIntervalSince(sent)
                if stall > 0.5 {
                    AppLog.log("[perf] main-thread stall \(String(format: "%.1f", stall))s")
                }
            }
        }
    }
}
