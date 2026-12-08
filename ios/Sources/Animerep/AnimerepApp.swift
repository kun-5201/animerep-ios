import SwiftUI

@main
struct AnimerepApp: App {
    @StateObject private var api = APIClient.shared

    var body: some Scene {
        WindowGroup {
            TabView {
                HomeView()
                    .tabItem {
                        Label("首页", systemImage: "house")
                    }
                SearchView()
                    .tabItem {
                        Label("搜索", systemImage: "magnifyingglass")
                    }
                HistoryView()
                    .tabItem {
                        Label("历史", systemImage: "clock")
                    }
                MineView()
                    .tabItem {
                        Label("我的", systemImage: "person")
                    }
            }
            .toolbarBackground(.ultraThinMaterial, for: .tabBar)
            .task {
                // 启动时校验已存 token；过期则清除，保持未登录状态。
                await api.validateTokenIfNeeded()
            }
        }
    }
}
