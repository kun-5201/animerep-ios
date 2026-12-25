import SwiftUI

/// v1.0.8：全屏真转方向——系统每次转方向都问这里要 mask；
/// 平时只允许竖屏，全屏时只允许横屏（见 OrientationLock）。
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        OrientationLock.shared.mask
    }
}

@main
struct AnimerepApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var api = APIClient.shared
    // v1.0.4：TabView 带 selection，首页搜索框点按能切到搜索 tab；
    // searchFocusRequest 是首页 → 搜索页的“聚焦输入框”请求位，
    // SearchView 聚完焦自己清掉。
    @State private var selectedTab = 0
    @State private var searchFocusRequest = false

    var body: some Scene {
        WindowGroup {
            TabView(selection: $selectedTab) {
                HomeView(selectedTab: $selectedTab, searchFocusRequest: $searchFocusRequest)
                    .tabItem {
                        Label("首页", systemImage: "house")
                    }
                    .tag(0)
                SearchView(focusRequest: $searchFocusRequest)
                    .tabItem {
                        Label("搜索", systemImage: "magnifyingglass")
                    }
                    .tag(1)
                HistoryView()
                    .tabItem {
                        Label("历史", systemImage: "clock")
                    }
                    .tag(2)
                LiveView()
                    .tabItem {
                        Label("直播", systemImage: "tv")
                    }
                    .tag(3)
                MineView()
                    .tabItem {
                        Label("我的", systemImage: "person")
                    }
                    .tag(4)
            }
            .toolbarBackground(.ultraThinMaterial, for: .tabBar)
            .task {
                PerfWatchdog.start()
                AppLog.log("启动 四海 \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")")
                // 启动时校验已存 token；过期则清除，保持未登录状态。
                await api.validateTokenIfNeeded()
            }
        }
    }
}
