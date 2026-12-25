import Foundation

/// 动漫共和国 API 客户端：注册表取 host → 鉴权头 → apiEncrypt/apiDecrypt → 业务接口。
/// 协议见 ~/workspace/animerep-api/API_DART.md；Python 参考实现见 client.py。
enum APIError: LocalizedError {
    case network(Error)
    case server(code: Int, message: String)
    case loginExpired
    case undecryptable
    case crypto(String)
    case invalidResponse
    case noHost

    var errorDescription: String? {
        switch self {
        case .network(let e): return e.localizedDescription
        case .server(_, let message): return message
        case .loginExpired: return "登录已过期，请重新登录"
        case .undecryptable: return "响应解密失败"
        case .crypto(let message): return message
        case .invalidResponse: return "服务器返回异常"
        case .noHost: return "无法获取服务器地址，请检查网络"
        }
    }
}

final class APIClient: ObservableObject {
    static let shared = APIClient()

    @Published private(set) var isLoggedIn: Bool = false
    @Published private(set) var currentUser: UserInfo?

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    private let hostCacheKey = "animerep.api.host"
    private let hostCacheTimeKey = "animerep.api.host.ts"
    private let deviceIdKey = "animerep.device.id"
    private let hostCacheTTL: TimeInterval = 6 * 3600

    /// 内置兜底业务 host：2026-12-08 多次实测存活，走 80 端口，任何网络都通。
    /// 只在注册表全部不可达时用；注册表仍优先走（host 可能会轮换）。
    private static let fallbackHost = "http://bkbfdm.cenmo.fun"

    /// 当前 token（只在内存 + Keychain 里流转）。
    /// isLoggedIn 不再由 token 的 didSet 驱动：登录时要等 userInfo
    /// 成功后才发布登录态（见 login），启动时有存量 token 先乐观
    /// 显示已登录、校验只在 50008 时才清（见 validateTokenIfNeeded）。
    private(set) var token: String?

    private var deviceId: String {
        if let saved = UserDefaults.standard.string(forKey: deviceIdKey) {
            return saved
        }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(id, forKey: deviceIdKey)
        return id
    }

    private init() {
        // 旧版把明文密码存进过 Keychain，启动先删掉，之后永不再存。
        TokenStore.purgeLegacyPassword()
        token = TokenStore.loadToken()
        isLoggedIn = token != nil
    }

    // MARK: - 鉴权头

    /// tokenOverride 非 nil 时用它做 X-Token（退出登录时本地已清、
    /// 请求还要带旧 token 通知服务端）；nil 用当前 token。
    private func authHeaders(tokenOverride: String? = nil) -> [String: String] {
        let ts = String(Int64(Date().timeIntervalSince1970 * 1000))
        let plain = "\(AnimerepSecrets.innerVersion)-\(ts)-IOS-\(AnimerepSecrets.currentVersion)-\(deviceId)"
        let b64Plain = Data(plain.utf8).base64EncodedString()
        let encrypted = AnimerepCrypto.aesCBCEncrypt(
            key: Data(AnimerepSecrets.authKey.utf8),
            iv: Data(AnimerepSecrets.authIV.utf8),
            plaintext: Data(b64Plain.utf8)
        )
        var headers: [String: String] = [
            "APPID": AnimerepSecrets.appId,
            "ts": ts,
            "Authentication": encrypted?.base64EncodedString() ?? "",
            "x-version": AnimerepSecrets.xVersion,
            "Content-Type": "application/json; charset=utf-8",
        ]
        if let effectiveToken = tokenOverride ?? token {
            headers["X-Token"] = effectiveToken
        }
        return headers
    }

    // MARK: - 注册表取 host

    private func registryHosts() -> [String] {
        let suffix = String(AnimerepCrypto.md5Hex(AnimerepSecrets.appId).suffix(8))
        return ["vps.jp", "jpy.jp", "whalece.org", "judian.jp"].map {
            "\(suffix).0.staticcard.\($0)"
        }
    }

    private func authDecode(_ dataB64: String) throws -> String {
        guard let raw = Data(base64Encoded: dataB64),
            let decrypted = AnimerepCrypto.aesCBCDecrypt(
                key: Data(AnimerepSecrets.authKey.utf8),
                iv: Data(AnimerepSecrets.authIV.utf8),
                ciphertext: raw
            ),
            let innerB64 = String(data: decrypted, encoding: .utf8),
            let inner = Data(base64Encoded: innerB64),
            let json = try? JSONSerialization.jsonObject(with: inner) as? [String: Any],
            let host = json["host"] as? String
        else { throw APIError.undecryptable }
        return host
    }

    private func registryRequest(host: String, ip: String?) async throws -> String {
        var urlString = "http://\(host):7862/app/config/host"
        if let ip { urlString = "http://\(ip):7862/app/config/host" }
        guard let url = URL(string: urlString) else { throw APIError.noHost }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpMethod = "GET"
        for (key, value) in authHeaders() { request.setValue(value, forHTTPHeaderField: key) }
        if ip != nil { request.setValue(host, forHTTPHeaderField: "Host") }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let code = json["code"] as? Int, code == 20000,
            let dataB64 = json["data"] as? String
        else { throw APIError.invalidResponse }
        return try authDecode(dataB64)
    }

    private func dohResolve(_ domain: String) async -> [String] {
        var components = URLComponents(string: "https://dns.alidns.com/resolve")
        components?.queryItems = [
            URLQueryItem(name: "name", value: domain),
            URLQueryItem(name: "type", value: "A"),
        ]
        guard let url = components?.url else { return [] }
        do {
            let (data, _) = try await session.data(from: url)
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let answers = json["Answer"] as? [[String: Any]]
            else { return [] }
            return answers.compactMap { $0["data"] as? String }
        } catch {
            return []
        }
    }

    /// 拿真实业务 host：先读 6 小时缓存 → 4 个注册表域名并发问（单次 5 秒、总预算约 8 秒）
    /// → 过期缓存 → 内置兜底 host。注册表全灭时不再抛错，首页不再弹“无法获取服务器地址”。
    func apiHost() async throws -> String {
        if let cached = UserDefaults.standard.string(forKey: hostCacheKey),
            let ts = UserDefaults.standard.object(forKey: hostCacheTimeKey) as? Date,
            Date().timeIntervalSince(ts) < hostCacheTTL
        {
            return cached
        }
        let host = await withTaskGroup(of: String?.self) { group in
            group.addTask { await self.tryRegistryConcurrently() }
            group.addTask {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                return nil
            }
            for await value in group {
                group.cancelAll()
                return value
            }
            return nil
        }
        if let host {
            cacheHost(host)
            return host
        }
        if let cached = UserDefaults.standard.string(forKey: hostCacheKey) {
            return cached
        }
        cacheHost(Self.fallbackHost)
        return Self.fallbackHost
    }

    /// 4 个注册表域名并发尝试：先直连，失败再 DoH 解析后直连 IP；第一个成功即返回。
    private func tryRegistryConcurrently() async -> String? {
        await withTaskGroup(of: String?.self) { group in
            for domain in registryHosts() {
                group.addTask {
                    if let host = try? await self.registryRequest(host: domain, ip: nil) {
                        return host
                    }
                    for ip in await self.dohResolve(domain) {
                        if let host = try? await self.registryRequest(host: domain, ip: ip) {
                            return host
                        }
                    }
                    return nil
                }
            }
            for await result in group {
                if let host = result {
                    group.cancelAll()
                    return host
                }
            }
            return nil
        }
    }

    private func cacheHost(_ host: String) {
        UserDefaults.standard.set(host, forKey: hostCacheKey)
        UserDefaults.standard.set(Date(), forKey: hostCacheTimeKey)
    }

    // MARK: - 通用请求

    /// 返回解密后的 JSON 文本。加密响应以 "<rsa>.<aes>" 形式出现；明文 JSON 以 "{" 开头。
    /// 缓存 host 网络失败时清缓存、用内置兜底 host 重试一次：
    /// 注册表 host 会轮换/失效，缓存 6 小时内 host 死了旧版直接
    /// 全接口报错（搜索/首页都挂）直到缓存过期。
    private func fetchText(
        path: String,
        method: String = "GET",
        query: [String: String] = [:],
        encryptedBody: String? = nil,
        isRetry: Bool = false,
        tokenOverride: String? = nil
    ) async throws -> String {
        let host = isRetry ? Self.fallbackHost : try await apiHost()
        var components = URLComponents(string: host + path)
        if !query.isEmpty {
            components?.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components?.url else { throw APIError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = method
        for (key, value) in authHeaders(tokenOverride: tokenOverride) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let encryptedBody {
            request.httpBody = Data(encryptedBody.utf8)
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            // v1.0.40：页面离开/任务取消的 cancelled 不是故障——
            // 旧版每条都记日志、清 host 缓存、再重试兜底 host，
            // 首页 8 分区一次刷 7-8 条还把缓存清掉引发注册表重查风暴。
            if error is CancellationError
                || (error as? URLError)?.code == .cancelled {
                throw APIError.network(error)
            }
            AppLog.log("接口网络失败 \(method) \(path)：\(error.localizedDescription)")
            if !isRetry, host != Self.fallbackHost {
                UserDefaults.standard.removeObject(forKey: hostCacheKey)
                UserDefaults.standard.removeObject(forKey: hostCacheTimeKey)
                AppLog.log("接口换兜底 host 重试 \(method) \(path)")
                return try await fetchText(
                    path: path, method: method, query: query,
                    encryptedBody: encryptedBody, isRetry: true,
                    tokenOverride: tokenOverride)
            }
            throw APIError.network(error)
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            AppLog.log("接口失败 \(method) \(path) HTTP \(status) 响应 \(data.count) 字节")
            throw APIError.invalidResponse
        }
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.hasPrefix("{") {
            return text
        }
        do {
            return try AnimerepCrypto.apiDecrypt(text)
        } catch {
            throw APIError.crypto(error.localizedDescription)
        }
    }

    /// 请求并解析信封。登录过期只认 code 50008（服务端「用户未登录」）：
    /// 不再靠 message 含“登录”猜——别的业务错误 message 里带“登录”
    /// （如登录失败提示）旧版会误清登录态把人踢下线。
    /// 公开接口（authRequired=false）撞上 50008 说明带着的 token 已过期：
    /// 清掉登录态、不带 token 重试一次，公开内容照常出，不整页报错；
    /// 需登录接口撞 50008 直接清登录态抛 loginExpired。
    private func requestEnvelope<T: Decodable>(
        path: String,
        method: String = "GET",
        query: [String: String] = [:],
        encryptedBody: String? = nil,
        authRequired: Bool = false,
        didRetryWithoutToken: Bool = false
    ) async throws -> GEnvelope<T> {
        let text = try await fetchText(path: path, method: method, query: query, encryptedBody: encryptedBody)
        guard let data = text.data(using: .utf8) else { throw APIError.invalidResponse }
        let envelope: GEnvelope<T>
        do {
            envelope = try JSONDecoder().decode(GEnvelope<T>.self, from: data)
        } catch {
            // 只记接口、解码错误和字段类型摘要，不记字段值（防 token 等凭证进日志）。
            AppLog.log("接口解码失败 \(method) \(path)：\(error)；\(Self.shapeSummary(text))")
            throw APIError.invalidResponse
        }
        if envelope.code != 20000 {
            if envelope.code == 50008 {
                let hadToken = token != nil
                clearLoginState()
                if !authRequired, hadToken, !didRetryWithoutToken {
                    AppLog.log("公开接口 \(method) \(path) 撞 50008，清过期 token 重试一次")
                    return try await requestEnvelope(
                        path: path, method: method, query: query,
                        encryptedBody: encryptedBody,
                        authRequired: authRequired, didRetryWithoutToken: true)
                }
                throw APIError.loginExpired
            }
            let message = envelope.message ?? "请求失败（\(envelope.code)）"
            throw APIError.server(code: envelope.code, message: message)
        }
        return envelope
    }

    /// 响应形态摘要：信封 code + data 各字段的类型名（数字区分整数/小数），不含字段值。
    /// 字段类型变化（如 gold 从整数变 9.5）靠这个在日志里一眼定位。
    private static func shapeSummary(_ text: String) -> String {
        guard let data = text.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return "响应非 JSON，\(text.count) 字符" }
        var parts = ["code=\(json["code"] ?? "无")"]
        func typeName(_ value: Any) -> String {
            switch value {
            case is NSNull: return "null"
            case let n as NSNumber:
                return n.doubleValue == Double(n.int64Value) ? "Int" : "Double"
            case is String: return "String"
            case is [Any]: return "Array"
            case is [String: Any]: return "Dict"
            default: return "Other"
            }
        }
        if let dict = json["data"] as? [String: Any] {
            let fields = dict.keys.sorted().map { "\($0):\(typeName(dict[$0]!))" }
            parts.append("data{\(fields.joined(separator: ","))}")
        } else if let arr = json["data"] as? [Any] {
            parts.append("data[\(arr.count)]")
        } else {
            parts.append("data:\(typeName(json["data"] ?? NSNull()))")
        }
        return parts.joined(separator: " ")
    }

    private func encryptedJSON(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let json = String(data: data, encoding: .utf8),
            let encrypted = AnimerepCrypto.apiEncrypt(json)
        else { throw APIError.invalidResponse }
        return encrypted
    }

    // MARK: - 首页 / 频道 / 列表 / 搜索 / 详情

    func banners() async throws -> [Banner] {
        let envelope: GEnvelope<[Banner]> = try await requestEnvelope(path: "/app/banners/")
        return envelope.data ?? []
    }

    /// 频道树缓存（6 小时）：首页推荐分区、全部视频筛选都靠它，
    /// 频道结构极少变，没必要每次进首页都拉一遍。拉失败不缓存，
    /// 下次调用照常重试。forceRefresh=true 绕过缓存（下拉刷新用）。
    private var channelsCache: (list: [Channel], at: Date)?
    private let channelsCacheLock = NSLock()

    func channels(forceRefresh: Bool = false) async throws -> [Channel] {
        if !forceRefresh {
            channelsCacheLock.lock()
            let cached = channelsCache
            channelsCacheLock.unlock()
            if let cached, Date().timeIntervalSince(cached.at) < hostCacheTTL,
                !cached.list.isEmpty
            {
                return cached.list
            }
        }
        let envelope: GEnvelope<[Channel]> = try await requestEnvelope(
            path: "/app/channel/", query: ["top-level": "true"])
        let list = envelope.data ?? []
        if !list.isEmpty {
            channelsCacheLock.lock()
            channelsCache = (list, Date())
            channelsCacheLock.unlock()
        }
        return list
    }

    /// 列表：GET /app/video/list?channel&type&area&year&sort&limit&page。
    /// sort 实测值：weight（默认）、addtime（最新）、stars（高分）；
    /// hits 不是服务端认的排序值（传了会被忽略回默认顺序），不要再用；
    /// type/area/year 传接口返回的真实值（/app/channel/ 每频道带 types/areas/years），
    /// 传不存在的值服务端回 total 0，不报错。channel/type/area/year 不传即不过滤。
    func videoList(
        channel: Int? = nil, type: String? = nil, area: String? = nil, year: String? = nil,
        sort: String = "weight", limit: Int = 20, page: Int = 1
    ) async throws -> VideoListData {
        var query: [String: String] = ["sort": sort, "limit": String(limit), "page": String(page)]
        if let channel { query["channel"] = String(channel) }
        if let type { query["type"] = type }
        if let area { query["area"] = area }
        if let year { query["year"] = year }
        let envelope: GEnvelope<VideoListData> = try await requestEnvelope(path: "/app/video/list", query: query)
        guard let data = envelope.data else { throw APIError.invalidResponse }
        return data
    }

    func search(key: String, limit: Int = 20, page: Int = 1) async throws -> VideoListData {
        let envelope: GEnvelope<VideoListData> = try await requestEnvelope(
            path: "/app/video/search",
            query: ["key": key, "limit": String(limit), "page": String(page)]
        )
        guard let data = envelope.data else { throw APIError.invalidResponse }
        return data
    }

    func videoDetail(id: Int) async throws -> VideoDetail {
        let envelope: GEnvelope<VideoDetail> = try await requestEnvelope(
            path: "/app/video/detail", query: ["id": String(id)])
        guard let data = envelope.data else { throw APIError.invalidResponse }
        return data
    }

    // MARK: - 播放（免登录）

    /// POST /app/video/play?id=&play=&part=分集名，无 body。
    func playSource(vid: Int, play: String, part: String) async throws -> [PlaySource] {
        let envelope: GEnvelope<[PlaySource]> = try await requestEnvelope(
            path: "/app/video/play", method: "POST",
            query: ["id": String(vid), "play": play, "part": part]
        )
        guard let data = envelope.data else { throw APIError.invalidResponse }
        return data
    }

    // MARK: - 登录

    struct LoginData: Decodable {
        let token: String?
    }

    /// 邮箱登录：账号含 "@" 走 email，enum=0；否则走 phone，enum=2。body 经 apiEncrypt 加密。
    func login(account: String, password: String) async throws -> UserInfo {
        let isEmail = account.contains("@")
        let body: [String: Any] = [
            isEmail ? "email" : "phone": account,
            "password": password,
            "enum": isEmail ? 0 : 2,
        ]
        let encrypted = try encryptedJSON(body)
        let envelope: GEnvelope<LoginData> = try await requestEnvelope(
            path: "/app/users/login", method: "POST", encryptedBody: encrypted)
        guard let newToken = envelope.data?.token, !newToken.isEmpty else {
            throw APIError.server(code: envelope.code, message: envelope.message ?? "登录失败")
        }
        // 先只把新 token 放内存里验 userInfo：成功后才落盘 + 发布
        // isLoggedIn；失败回滚到登录前的状态（原来登着谁还是谁，
        // 没登就是没登），不留半截登录态让各页误判已登录。
        // 密码不落盘，只存账号供下次预填。
        let previousToken = token
        let previousUser = currentUser
        let wasLoggedIn = isLoggedIn
        token = newToken
        do {
            let user = try await userInfo()
            TokenStore.saveToken(newToken)
            TokenStore.saveAccount(account)
            isLoggedIn = true
            return user
        } catch {
            token = previousToken
            currentUser = previousUser
            isLoggedIn = wasLoggedIn
            if let previousToken {
                TokenStore.saveToken(previousToken)
            } else {
                TokenStore.deleteToken()
            }
            throw error
        }
    }

    /// 当前用户信息：GET /app/users/info（需登录，50008 即 token 过期）。
    func userInfo() async throws -> UserInfo {
        let envelope: GEnvelope<UserInfo> = try await requestEnvelope(
            path: "/app/users/info", authRequired: true)
        guard let data = envelope.data else { throw APIError.invalidResponse }
        currentUser = data
        return data
    }

    // MARK: - 注册（三步，见 GAP_AUDIT.md §8）

    struct CaptchaData: Decodable {
        let uuid: String
        let image_base64: String
    }

    /// 第 1 步：图形验证码。POST /app/users/captcha，加密 body {"type":"register"}。
    /// 返回 {uuid, image_base64}，image 是 "data:image/png;base64,..." 的图，
    /// 用户读图后把答案填进输入框（原 App 是输入框 + 确认，不是点选坐标）。
    func fetchCaptcha() async throws -> CaptchaData {
        let encrypted = try encryptedJSON(["type": "register"])
        let envelope: GEnvelope<CaptchaData> = try await requestEnvelope(
            path: "/app/users/captcha", method: "POST", encryptedBody: encrypted)
        guard let data = envelope.data else { throw APIError.invalidResponse }
        return data
    }

    /// 第 2 步：发短信/邮箱验证码。POST /app/users/smscode，
    /// 加密 body {phone|email, enum, type:"reg", uuid, dots}，dots 是用户填的图形验证码答案。
    func sendSmsCode(account: String, uuid: String, dots: String) async throws {
        let isEmail = account.contains("@")
        let body: [String: Any] = [
            isEmail ? "email" : "phone": account,
            "enum": isEmail ? 0 : 2,
            "type": "reg",
            "uuid": uuid,
            "dots": dots,
        ]
        let encrypted = try encryptedJSON(body)
        let _: GEnvelope<EmptyData> = try await requestEnvelope(
            path: "/app/users/smscode", method: "POST", encryptedBody: encrypted)
    }

    /// 第 3 步：注册。POST /app/users/register，
    /// 加密 body {phone|email, user_name, smscode, password, enum}。成功后直接用新账号登录。
    func register(account: String, userName: String, smsCode: String, password: String) async throws -> UserInfo {
        let isEmail = account.contains("@")
        let body: [String: Any] = [
            isEmail ? "email" : "phone": account,
            "user_name": userName,
            "smscode": smsCode,
            "password": password,
            "enum": isEmail ? 0 : 2,
        ]
        let encrypted = try encryptedJSON(body)
        let _: GEnvelope<EmptyData> = try await requestEnvelope(
            path: "/app/users/register", method: "POST", encryptedBody: encrypted)
        return try await login(account: account, password: password)
    }

    func logout() {
        // 先记下旧 token 再清本地：旧版清完 token 异步任务才跑，
        // 退出请求不带 token 发出去，服务端会话根本没退掉。
        let oldToken = token
        clearLoginState()
        if let oldToken {
            Task {
                _ = try? await fetchText(
                    path: "/app/users/logout", method: "POST",
                    tokenOverride: oldToken)
            }
        }
    }

    func clearLoginState() {
        token = nil
        currentUser = nil
        isLoggedIn = false
        TokenStore.clearAll()
    }

    /// 启动时校验存量 token：只有服务端明确回 50008（登录过期）
    /// 才清登录态；网络错误/超时/服务端其它错误一律保留 token 与
    /// 登录态——断网启动不该把人踢下线，下次联网接口会自然再验。
    func validateTokenIfNeeded() async {
        guard token != nil else { return }
        do {
            _ = try await userInfo()
            isLoggedIn = true
        } catch APIError.loginExpired {
            // requestEnvelope 撞 50008 时已清登录态，这里不重复清。
            AppLog.log("启动校验：token 已过期（50008），已清登录态")
        } catch {
            AppLog.log("启动校验失败（保留登录态）：\(error.localizedDescription)")
        }
    }

    // MARK: - 观看历史（服务端）

    /// 播放时上报：vid / play / part / time_point（秒）。
    func reportHistory(vid: Int, play: String, part: String, timePoint: Int) async {
        guard token != nil else { return }
        do {
            let body: [String: Any] = [
                "vid": vid, "play": play, "part": part, "time_point": timePoint,
            ]
            let encrypted = try encryptedJSON(body)
            let _: GEnvelope<EmptyData> = try await requestEnvelope(
                path: "/app/history", method: "POST", encryptedBody: encrypted,
                authRequired: true)
        } catch {
            // 上报失败不打断播放
        }
    }

    struct EmptyData: Decodable {}

    struct HistoryListData: Decodable {
        let total: Int?
        let items: [HistoryItem]
    }

    /// 历史列表：服务端返回形态可能是 {total, items} 或直接数组，两种都兼容。
    /// 返回 (本页条目, 总数)；直接数组形态没有总数回 nil，
    /// 调用方按「本页拉满 limit 才可能有下一页」判断分页。
    /// 50008 过期判定与其它接口一致（只认 code，不猜 message）。
    func historyList(limit: Int = 20, page: Int = 1) async throws -> (items: [HistoryItem], total: Int?) {
        let text = try await fetchText(
            path: "/app/history", query: ["limit": String(limit), "page": String(page)])
        guard let data = text.data(using: .utf8) else { throw APIError.invalidResponse }
        let decoder = JSONDecoder()
        // 先看信封 code：50008 清登录态抛过期，其它非 20000 按服务端报错，
        // 不能把错误响应当空历史吞掉。
        if let probe = try? decoder.decode(GEnvelope<EmptyData>.self, from: data),
            probe.code != 20000
        {
            if probe.code == 50008 {
                clearLoginState()
                throw APIError.loginExpired
            }
            throw APIError.server(
                code: probe.code, message: probe.message ?? "请求失败（\(probe.code)）")
        }
        if let envelope = try? decoder.decode(GEnvelope<HistoryListData>.self, from: data),
            envelope.code == 20000
        {
            return (envelope.data?.items ?? [], envelope.data?.total)
        }
        if let envelope = try? decoder.decode(GEnvelope<[HistoryItem]>.self, from: data),
            envelope.code == 20000
        {
            return (envelope.data ?? [], nil)
        }
        throw APIError.invalidResponse
    }

    /// 删除指定历史：DELETE /app/history/?ids=1,2。
    func deleteHistory(ids: [Int]) async throws {
        let _: GEnvelope<EmptyData> = try await requestEnvelope(
            path: "/app/history/", method: "DELETE",
            query: ["ids": ids.map(String.init).joined(separator: ",")],
            authRequired: true)
    }

    /// 清空历史：DELETE /app/history/empty。
    func clearHistory() async throws {
        let _: GEnvelope<EmptyData> = try await requestEnvelope(
            path: "/app/history/empty", method: "DELETE", authRequired: true)
    }

    // MARK: - 收藏 / 评论 / 弹幕（详情页用，见 GAP_AUDIT.md §11）

    /// 收藏切换：POST /app/collect，加密 body {vid}。需登录（未登录回 50008 用户未登录）。
    /// 服务端按当前状态切换，成功 message 是“收藏成功！”或“取消收藏成功！”。
    func toggleCollect(vid: Int) async throws -> String {
        let encrypted = try encryptedJSON(["vid": vid])
        let envelope: GEnvelope<EmptyData> = try await requestEnvelope(
            path: "/app/collect", method: "POST", encryptedBody: encrypted,
            authRequired: true)
        return envelope.message ?? "操作成功"
    }

    /// 评论列表：GET /app/vod_comment/getlist?vid&limit&page。免登录，实测通过。
    func comments(vid: Int, limit: Int = 20, page: Int = 1) async throws -> CommentListData {
        let envelope: GEnvelope<CommentListData> = try await requestEnvelope(
            path: "/app/vod_comment/getlist",
            query: ["vid": String(vid), "limit": String(limit), "page": String(page)])
        guard let data = envelope.data else { throw APIError.invalidResponse }
        return data
    }

    /// 发弹幕：POST /app/danmu/，加密 body {vid, play, part, content, time_point}。需登录。
    /// time_point 是弹幕出现的时间点（秒）；详情页没有正在播的位置时传 0。
    func sendDanmu(vid: Int, play: String, part: String, content: String, timePoint: Int) async throws -> String {
        let body: [String: Any] = [
            "vid": vid, "play": play, "part": part,
            "content": content, "time_point": timePoint,
        ]
        let encrypted = try encryptedJSON(body)
        let envelope: GEnvelope<EmptyData> = try await requestEnvelope(
            path: "/app/danmu/", method: "POST", encryptedBody: encrypted,
            authRequired: true)
        return envelope.message ?? "发送成功"
    }

    /// 弹幕列表：GET /app/danmu?vid&play&part&start_time_point&end_time_point。免登录。
    /// 实测（仙逆 181655，cn，第01集，0–300 秒）：回 20000，data {items, total, count}；
    /// items 每项 {id, uid, time_point, content}，content 是内层 JSON 字符串
    /// {"color": ARGB整数, "content": "…"}。服务端对时间窗内条数有限制（0–300 秒窗
    /// total 1000 但只回 5 条），播放器按 600 秒窗口分段拉、去重后渲染。
    func danmuList(
        vid: Int, play: String, part: String, startTimePoint: Int, endTimePoint: Int
    ) async throws -> DanmuListData {
        let envelope: GEnvelope<DanmuListData> = try await requestEnvelope(
            path: "/app/danmu",
            query: [
                "vid": String(vid), "play": play, "part": part,
                "start_time_point": String(startTimePoint),
                "end_time_point": String(endTimePoint),
            ])
        guard let data = envelope.data else { throw APIError.invalidResponse }
        return data
    }
}
