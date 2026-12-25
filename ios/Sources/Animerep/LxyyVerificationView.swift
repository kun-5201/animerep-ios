import SwiftUI
import WebKit

/// 洛雪TV 滑块验证协调器（v1.0.23）：gate 出 slider 模式时，梯子
/// 不再直接跳过——由用户在 App 内 WKWebView 里手动滑过去。
/// 滑完站方发 72h Cookie（mv_res_human，绑 mv_res_vid），本协调器
/// 把它从 WK 的 cookie 库抄到 HTTPCookieStorage.shared，
/// App 的 URLSession 就能用上，再重试洛雪 4K。
/// 只让用户手动滑，不写自动解滑块的代码。
/// 同一集用户点过“跳过”就不再弹；验证页只在梯子真正走到
/// 洛雪 4K 那级、且用户正在等播放时才弹（画质面板后台刷新不弹）。
@MainActor
final class LxyyGateCoordinator: ObservableObject {
    static let shared = LxyyGateCoordinator()

    /// 验证页 sheet 是否弹出（PlayerView 绑定它）。
    @Published var isVerificationPresented = false

    private var waiters: [CheckedContinuation<Bool, Never>] = []
    private var currentKey: String?
    private var appeared = false
    private var watchdogTask: Task<Void, Never>?
    private var capTask: Task<Void, Never>?
    /// 用户点过“跳过”的集（key 是“标题|集号”）：同一集不再重复弹。
    private var dismissedKeys: Set<String> = []

    /// 等用户完成或跳过滑块验证。同一时间只弹一次；
    /// 已在弹时后来者等同一轮的结果。
    /// 验证页 8 秒内没出现（播放页已不在前台）直接当跳过；
    /// 用户 120 秒没动作也当跳过，回落 1080P，不卡住梯子。
    func requestVerification(key: String) async -> Bool {
        if dismissedKeys.contains(key) { return false }
        if Task.isCancelled { return false }
        if waiters.isEmpty {
            currentKey = key
            appeared = false
            isVerificationPresented = true
            watchdogTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                guard !Task.isCancelled else { return }
                guard !self.appeared, !self.waiters.isEmpty else { return }
                self.finish(with: false)
            }
            capTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 120_000_000_000)
                guard !Task.isCancelled else { return }
                guard !self.waiters.isEmpty else { return }
                self.finish(with: false)
            }
        }
        // 竞速预算到期取消梯子时，验证页要跟着收掉，
        // 不能留 sheet 挂在播放页上、waiter 等满 120 秒。
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        } onCancel: {
            Task { @MainActor in
                LxyyGateCoordinator.shared.finish(with: false, rememberDismissal: false)
            }
        }
    }

    /// 验证页真正出现了（验证页 onAppear 调）。
    func markAppeared() {
        appeared = true
        watchdogTask?.cancel()
        watchdogTask = nil
    }

    /// 用户滑完了（true）或点了跳过（false）：收 sheet、唤醒梯子。
    /// 跳过时记下这一集，不再重复弹。
    func finish(with success: Bool, rememberDismissal: Bool = true) {
        guard !waiters.isEmpty else { return }
        if !success, rememberDismissal, let key = currentKey {
            dismissedKeys.insert(key)
        }
        currentKey = nil
        appeared = false
        watchdogTask?.cancel()
        watchdogTask = nil
        capTask?.cancel()
        capTask = nil
        isVerificationPresented = false
        let pending = waiters
        waiters = []
        for continuation in pending {
            continuation.resume(returning: success)
        }
    }
}

/// 洛雪TV 滑块验证页（v1.0.23）：WKWebView 打开洛雪TV 首页，
/// 站方自己的 gate 逻辑在页面里弹出滑块拼图，用户本人手动滑过去。
/// 不写自动解滑块的代码。滑完把 72h Cookie 从 WK 交到 App 网络层，
/// 再重试 4K；点“跳过”就关掉，回落 1080P。
/// 不能下滑关闭（interactiveDismissDisabled）：必须明确选
/// “完成”或“跳过”，否则梯子等不到结果会一直挂着。
struct LxyyVerificationView: View {
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text("洛雪TV 需要验证后才能播放 4K。请在下方页面里完成滑块验证，通过后自动继续播放 4K；若页面里没有出现滑块，点开站内任意一部影片即可触发。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                LxyyGateWebView(onVerified: {
                    Task { @MainActor in LxyyGateCoordinator.shared.finish(with: true) }
                })
            }
            .navigationTitle("滑块验证")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("跳过") {
                        Task { @MainActor in LxyyGateCoordinator.shared.finish(with: false) }
                    }
                }
            }
            .interactiveDismissDisabled(true)
        }
        .onAppear { Task { @MainActor in LxyyGateCoordinator.shared.markAppeared() } }
    }
}

/// WKWebView 容器：打开洛雪TV 首页；站方自己的 gate 逻辑
/// 在页面里弹出滑块。成功标志是 WK cookie 库里出现
/// mv_res_human（72h 人机验证通过 token，JWT 里绑 mv_res_vid）——
/// 每次导航完成时查，也每 1.5 秒轮询查（滑块验证成功后
/// 页面不一定跳转，只靠导航回调会漏）。
/// 查到就把本站 cookie 全抄到 HTTPCookieStorage.shared
///（human 绑 vid，必须成套抄，单抄 human 可能被站方拒），再回调。
private struct LxyyGateWebView: UIViewRepresentable {
    var onVerified: () -> Void

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.navigationDelegate = context.coordinator
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        if let url = URL(string: "https://tv.lxyy.club/") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onVerified: onVerified) }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var onVerified: () -> Void
        private var timer: Timer?
        private weak var webView: WKWebView?
        private var done = false

        init(onVerified: @escaping () -> Void) { self.onVerified = onVerified }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            self.webView = webView
            startPolling()
            checkCookies()
        }

        private func startPolling() {
            guard timer == nil else { return }
            timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                self?.checkCookies()
            }
        }

        private func checkCookies() {
            guard !done, let webView else { return }
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, !self.done else { return }
                let siteCookies = cookies.filter { $0.domain.contains("lxyy.club") }
                guard siteCookies.contains(where: {
                    $0.name == "mv_res_human"
                        && ($0.expiresDate == nil || $0.expiresDate! > Date())
                }) else { return }
                self.done = true
                self.timer?.invalidate()
                self.timer = nil
                let shared = HTTPCookieStorage.shared
                for cookie in siteCookies { shared.setCookie(cookie) }
                DispatchQueue.main.async { self.onVerified() }
            }
        }

        deinit { timer?.invalidate() }
    }
}
