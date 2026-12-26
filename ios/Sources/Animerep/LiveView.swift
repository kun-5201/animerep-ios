import SwiftUI

/// 直播：15 条已验活直播源（2026-12-26 夸克 lives 32 条复测保留）硬编码进软件（2026-12-25 复测列表 + 频道
/// 样本活，见 deadman2-ios/QUARK_RETEST.md 第六节），不靠外部
/// TVBox 配置拉取、没有填配置的入口。频道表是 txt/m3u，拉下来
/// 解析成分组 + 频道，点频道走现有 VLC 播放（VLCPlayer +
/// VLCDrawableView，与点播同一引擎）；不写历史、不上报。
struct LiveView: View {
    /// 内置直播源（名字 + 频道表地址），写死，不拉外部配置。
    private static let builtInLiveSources: [(name: String, url: String)] = [
        ("虎牙一起看", "https://sub.ottiptv.cc/huyayqk.m3u"),
        ("YY轮播", "https://sub.ottiptv.cc/yylunbo.m3u"),
        ("epg.pw", "https://epg.pw/test_channels.m3u"),
        ("中文", "https://iptv-org.github.io/iptv/languages/zho.m3u"),
        ("Kimentanm", "https://down.nigx.cn/raw.githubusercontent.com/Kimentanm/aptv/master/m3u/iptv.m3u"),
        ("综合直播", "http://193.123.86.190:14888/TV/iptv.php"),
        ("斗鱼一起看", "https://sub.ottiptv.cc/douyuyqk.m3u"),
        ("平台直播", "http://118.89.172.248:8025/jar/zb.php"),
        ("B站直播", "https://sub.ottiptv.cc/bililive.m3u"),
        ("zbds", "https://live.zbds.top/tv/iptv4.m3u"),
        ("电视狗", "https://zb.7778.uk/starlink.m3u"),
        ("cntv", "https://peterhchina.github.io/iptv/CNTV-V4.m3u"),
        ("Supprise", "http://gh-proxy.org/raw.githubusercontent.com/Supprise0901/TVBox_live/main/live.txt"),
        ("Guovin", "https://cdn.jsdelivr.net/gh/Guovin/iptv-api@gd/output/result.m3u"),
        ("24live", "https://urlzf.zone.id/iptv-api/output/user_result.m3u"),
    ]

    @StateObject private var player = VLCPlayer()
    @State private var channels: [LiveChannel] = []
    @State private var selectedChannel: LiveChannel?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var searchText = ""

    private let bg = AnimerepTokens.darkBackground
    private let text = AnimerepTokens.darkText
    private let text2 = AnimerepTokens.darkText2
    private let accent = AnimerepTokens.accent

    /// 搜索过滤后的频道（频道名含关键词；空关键词全显示）。
    private var filteredChannels: [LiveChannel] {
        let key = searchText.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return channels }
        return channels.filter { $0.name.localizedCaseInsensitiveContains(key) }
    }

    /// 按分组聚合（保持频道表里的出现顺序）。
    private var groups: [(name: String, channels: [LiveChannel])] {
        var order: [String] = []
        var byGroup: [String: [LiveChannel]] = [:]
        for channel in filteredChannels {
            if byGroup[channel.group] == nil { order.append(channel.group) }
            byGroup[channel.group, default: []].append(channel)
        }
        return order.map { ($0, byGroup[$0] ?? []) }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let selectedChannel {
                    ZStack {
                        VLCDrawableView(player: player)
                        // 点画面暂停/继续（直播不拖进度）。
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { player.togglePlay() }
                        if !player.isPlaying {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 52))
                                .foregroundColor(.white.opacity(0.85))
                                .allowsHitTesting(false)
                        }
                    }
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .background(Color.black)
                    HStack(spacing: 8) {
                        Text(selectedChannel.name)
                            .font(.animerepBody(size: AnimerepTokens.size15, weight: .semibold))
                            .foregroundColor(text)
                            .lineLimit(1)
                        Text(selectedChannel.group)
                            .font(.animerepBody(size: AnimerepTokens.size13))
                            .foregroundColor(text2)
                            .lineLimit(1)
                        Spacer()
                        if let error = player.errorMessage {
                            Text(error)
                                .font(.animerepBody(size: AnimerepTokens.size13))
                                .foregroundColor(accent)
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                }
                content
            }
            .background(bg.ignoresSafeArea())
            .preferredColorScheme(.dark)
            .navigationTitle("直播")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(bg, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .searchable(text: $searchText, prompt: "搜频道")
            .task { await load() }
            .onDisappear { player.stopPlayback() }
        }
    }

    @ViewBuilder
    private var content: some View {
        if isLoading {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage {
            VStack(spacing: 12) {
                ErrorBanner(message: errorMessage)
                Button("重试") { Task { await load() } }
                    .foregroundColor(accent)
            }
            .padding()
            Spacer()
        } else if filteredChannels.isEmpty {
            Text(channels.isEmpty ? "直播频道加载失败，检查网络后重试" : "没有匹配的频道")
                .font(.animerepBody(size: AnimerepTokens.size14))
                .foregroundColor(text2)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(groups, id: \.name) { group in
                    Section {
                        ForEach(group.channels) { channel in
                            Button {
                                play(channel)
                            } label: {
                                HStack {
                                    Text(channel.name)
                                        .foregroundColor(text)
                                        .lineLimit(1)
                                    Spacer()
                                    if channel.id == selectedChannel?.id {
                                        Image(systemName: "play.circle.fill")
                                            .foregroundColor(accent)
                                    }
                                }
                            }
                            .listRowBackground(bg)
                        }
                    } header: {
                        Text(group.name)
                            .foregroundColor(text2)
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(bg)
        }
    }

    /// 拉 15 条内置源的频道表并合并（同名同址去重）；单条拉不到
    /// 只丢那条，全拉不到才报错，不编频道。
    private func load() async {
        guard channels.isEmpty, !isLoading else { return }
        isLoading = true
        errorMessage = nil
        var all: [LiveChannel] = []
        var seen = Set<String>()
        // 15 条源并行拉表，单条失败只丢那条。
        let loadedLists = await withTaskGroup(
            of: (String, [LiveChannel]?).self
        ) { group in
            for source in Self.builtInLiveSources {
                group.addTask {
                    (source.name, try? await LiveListLoader.load(urlString: source.url))
                }
            }
            var results: [(String, [LiveChannel]?)] = []
            for await result in group { results.append(result) }
            return results
        }
        for (name, loaded) in loadedLists {
            guard let loaded else {
                AppLog.log("[live] source=\(name) load failed")
                continue
            }
            AppLog.log("[live] source=\(name) channels=\(loaded.count)")
            for channel in loaded where seen.insert(channel.name + "|" + channel.url).inserted {
                all.append(channel)
            }
        }
        channels = all
        if all.isEmpty {
            errorMessage = "直播频道加载失败，检查网络后重试"
        }
        isLoading = false
    }

    private func play(_ channel: LiveChannel) {
        selectedChannel = channel
        AppLog.log("[live] play name=\(channel.name) group=\(channel.group)")
        player.load(
            urlString: channel.url,
            headers: ["User-Agent":
                "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15"],
            timeout: 20)
    }
}

/// 直播频道一条。
private struct LiveChannel: Identifiable, Hashable {
    let group: String
    let name: String
    let url: String
    var id: String { group + "|" + name + "|" + url }
}

/// 直播频道表拉取与解析（txt / m3u，按内容识别）。
private enum LiveListLoader {
    static func load(urlString: String) async throws -> [LiveChannel] {
        guard let url = URL(string: urlString) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw URLError(.badServerResponse)
        }
        guard let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: gbkFallback)
        else { throw URLError(.cannotDecodeContentData) }
        return parse(text)
    }

    /// 部分直播 txt 是 GBK 编码的兜底。
    private static var gbkFallback: String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
    }

    static func parse(_ text: String) -> [LiveChannel] {
        if text.contains("#EXTM3U") || text.contains("#EXTINF") {
            return parseM3U(text)
        }
        return parseTXT(text)
    }

    /// txt 格式：分组名,#genre# 换组；频道名,地址（地址可多条 # 分隔，取第一条）。
    static func parseTXT(_ text: String) -> [LiveChannel] {
        var channels: [LiveChannel] = []
        var group = "直播"
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.contains("#genre#") {
                group = line.components(separatedBy: ",").first?
                    .trimmingCharacters(in: .whitespaces) ?? group
                continue
            }
            let parts = line.components(separatedBy: ",")
            guard parts.count >= 2 else { continue }
            let name = parts[0].trimmingCharacters(in: .whitespaces)
            let url = parts[1]
                .components(separatedBy: "#").first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard !name.isEmpty, url.hasPrefix("http") else { continue }
            channels.append(LiveChannel(group: group, name: name, url: url))
        }
        return channels
    }

    /// m3u 格式：#EXTINF:-1 group-title="分组",频道名，下一行地址。
    static func parseM3U(_ text: String) -> [LiveChannel] {
        var channels: [LiveChannel] = []
        var pendingName: String?
        var pendingGroup = "直播"
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXTINF") {
                pendingName = line.components(separatedBy: ",").last?
                    .trimmingCharacters(in: .whitespaces)
                if let range = line.range(of: "group-title=\"") {
                    let rest = line[range.upperBound...]
                    if let end = rest.firstIndex(of: "\"") {
                        pendingGroup = String(rest[..<end])
                    }
                }
            } else if line.hasPrefix("http"), let name = pendingName, !name.isEmpty {
                channels.append(LiveChannel(group: pendingGroup, name: name, url: line))
                pendingName = nil
            }
        }
        return channels
    }
}
