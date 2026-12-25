import SwiftUI

struct MineView: View {
    @StateObject private var api = APIClient.shared
    @StateObject private var downloads = DownloadStore.shared
    @State private var showLogin = false
    @State private var playDownloadItem: DownloadPlayItem?
    /// 下载播放的会话（点下载行时新建；全屏播，关掉即停）。
    @State private var downloadSession: PlayerSession?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if api.isLoggedIn, api.currentUser == nil {
                        // 有 token 但用户信息没拉到（断网启动保留登录态）：
                        // 显示已登录 + 重试，不误报未登录。
                        HStack(spacing: 14) {
                            Image(systemName: "person.crop.circle.fill")
                                .font(.system(size: 52))
                                .foregroundColor(.secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("已登录")
                                    .font(.headline)
                                Button("重新获取用户信息") {
                                    Task { _ = try? await api.userInfo() }
                                }
                                .font(.subheadline)
                                .foregroundColor(AnimerepTokens.accent)
                            }
                        }
                        .padding(.vertical, 4)
                    } else if api.isLoggedIn, let user = api.currentUser {
                        HStack(spacing: 14) {
                            avatarView(urlString: user.avatar ?? user.picture)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(user.displayName)
                                    .font(.headline)
                                if let email = user.email, !email.isEmpty {
                                    Text(email)
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                } else if let phone = user.phone, !phone.isEmpty {
                                    Text(phone)
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    } else {
                        HStack(spacing: 14) {
                            Image(systemName: "person.crop.circle.fill")
                                .font(.system(size: 52))
                                .foregroundColor(.secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("未登录")
                                    .font(.headline)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section("我的下载") {
                    if downloads.downloads.isEmpty {
                        Text("暂无下载")
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(downloads.downloads) { info in
                            Button {
                                // 会话与播放项同一动作里建好，全屏页第一次渲染就有会话，
                                // 不用等 onChange（那会晚一拍，首帧是空页）。
                                let video = Video(
                                    id: info.vid, cid: nil, name: info.name, ename: nil,
                                    area: nil, year: nil, continu: nil, total: nil,
                                    isend: nil, pic: nil, type: nil, content: nil,
                                    actor: nil, director: nil, hits: nil, updated_at: nil,
                                    ischarge: nil, gold: nil)
                                let group = PlayGroup(
                                    play: info.play, play_zh: nil,
                                    single_clarity_display: nil, oid: nil, part: [info.part])
                                downloadSession = PlayerSession(video: video)
                                playDownloadItem = DownloadPlayItem(
                                    video: video, group: group, part: info.part)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(info.name)
                                            .font(.subheadline)
                                        Text("\(info.part) · \(info.quality) · \(DownloadStore.formatSize(info.size))")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "play.circle")
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                        .onDelete { indexSet in
                            for index in indexSet {
                                downloads.delete(downloads.downloads[index])
                            }
                        }
                    }
                }

                // 源不显示：“我的”页不列内置源清单、不显示当前在用的源，
                // 也不留自己填源的输入框——不填就用内置的（默认魔都），
                // 播放按画质梯子自动在内置源之间切换（见 QualitySources.swift）。
                Section {
                    if api.isLoggedIn {
                        // 点“退出登录”就是退出，不弹确认框。
                        Button(role: .destructive) {
                            api.logout()
                        } label: {
                            Text("退出登录")
                        }
                    } else {
                        Button {
                            showLogin = true
                        } label: {
                            Text("登录")
                        }
                    }
                }

                Section {
                    NavigationLink("日志") { AppLogView() }
                }
                Section {
                    HStack {
                        Text("关于")
                        Spacer()
                        Text("四海")
                            .foregroundColor(.secondary)
                    }
                }

                // 版本号：从 Bundle 读，不写死，跟着 project.yml 走。
                Section {
                    Text(appVersionText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .listRowBackground(Color.clear)
                }

                // 底部留白：底部是悬浮 tab 栏（不占安全区），不留白
                // 最后一行会被 tab 栏挡住，看不全。
                Section {
                    Color.clear
                        .frame(height: 96)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }
            .navigationTitle("我的")
            .sheet(isPresented: $showLogin) {
                LoginView()
            }
            .fullScreenCover(item: $playDownloadItem) { item in
                if let session = downloadSession {
                    GeometryReader { proxy in
                        // v1.0.10：全屏帧由 PlayerView 按当前真窗口自己算。
                        PlayerView(
                            session: session,
                            isFullscreen: true,
                            screenSize: proxy.size,
                            safeAreaInsets: proxy.safeAreaInsets,
                            initialPlay: (group: item.group, part: item.part, startTime: 0),
                            stopOnDisappear: true,
                            onClose: { playDownloadItem = nil }
                        )
                    }
                    .ignoresSafeArea()
                    .statusBar(hidden: true)
                    // 下载播放也是真全屏：进页切横屏、出页回竖屏（和详情页
                    // 全屏同一套 OrientationLock；关掉即停播见 stopOnDisappear）。
                    .onAppear { OrientationLock.shared.enterFullscreen() }
                    .onDisappear { OrientationLock.shared.exitFullscreen() }
                }
            }
            .task {
                if api.isLoggedIn, api.currentUser == nil {
                    _ = try? await api.userInfo()
                }
            }
        }
    }

    /// 版本号显示：从 Bundle 读 CFBundleShortVersionString 和
    /// CFBundleVersion，不写死，跟着 project.yml 走。
    /// 格式如“limi 1.0.14（build 14）”。
    private var appVersionText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "四海 \(version)（build \(build)）"
    }

    private func avatarView(urlString: String?) -> some View {
        ZStack {
            Color(white: 0.12)
            // v1.0.7：走图片缓存 + 降采样（52pt 头像不用解原图）。
            CachedImage(urlString: urlString, targetWidth: 52) {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: 52))
                    .foregroundColor(.secondary)
            }
        }
        .frame(width: 52, height: 52)
        .clipShape(Circle())
    }
}

/// 从“我的下载”点开离线视频时用的播放参数。
struct DownloadPlayItem: Identifiable {
    let id = UUID()
    let video: Video
    let group: PlayGroup
    let part: String
}
