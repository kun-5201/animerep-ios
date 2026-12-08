import SwiftUI

struct MineView: View {
    @StateObject private var api = APIClient.shared
    @StateObject private var downloads = DownloadStore.shared
    @State private var showLogin = false
    @State private var showLogoutConfirm = false
    @State private var playDownloadItem: DownloadPlayItem?
    /// 下载播放的会话（点下载行时新建；全屏播，关掉即停）。
    @State private var downloadSession: PlayerSession?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if api.isLoggedIn, let user = api.currentUser {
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
                                Text("登录后同步观看历史")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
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

                Section {
                    if api.isLoggedIn {
                        Button(role: .destructive) {
                            showLogoutConfirm = true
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
                    HStack {
                        Text("关于")
                        Spacer()
                        Text("limi")
                            .foregroundColor(.secondary)
                    }
                    Text("首页、搜索、详情与播放使用动漫共和国官方接口；播放无需登录。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("我的")
            .sheet(isPresented: $showLogin) {
                LoginView()
            }
            .fullScreenCover(item: $playDownloadItem) { item in
                if let session = downloadSession {
                    GeometryReader { proxy in
                        // v1.0.9：全屏帧按真窗口尺寸算，与详情页同法（这里
                        // GeometryReader 虽挂了 ignoresSafeArea，但不依赖它，
                        // 显式传窗口尺寸最稳；中心用实测的 global 原点换算）。
                        let windowBounds = UIScreen.main.bounds.size
                        let fullscreenSize = CGSize(
                            width: max(windowBounds.width, windowBounds.height),
                            height: min(windowBounds.width, windowBounds.height))
                        let globalOrigin = proxy.frame(in: .global).origin
                        let fullscreenCenter = CGPoint(
                            x: fullscreenSize.width / 2 - globalOrigin.x,
                            y: fullscreenSize.height / 2 - globalOrigin.y)
                        PlayerView(
                            session: session,
                            isFullscreen: true,
                            screenSize: proxy.size,
                            fullscreenSize: fullscreenSize,
                            fullscreenCenter: fullscreenCenter,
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
            .confirmationDialog(
                "退出登录？", isPresented: $showLogoutConfirm, titleVisibility: .visible
            ) {
                Button("退出登录", role: .destructive) {
                    api.logout()
                }
                Button("取消", role: .cancel) {}
            }
            .task {
                if api.isLoggedIn, api.currentUser == nil {
                    _ = try? await api.userInfo()
                }
            }
        }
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
