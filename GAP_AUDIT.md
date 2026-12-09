# 动漫共和国 App 功能缺口审计

- 审计对象：动漫共和国 iOS Demo 版 IPA（`com.example.dongmangongheguo.1` 1.0.0，
  Flutter，Dart 3.6.2）反编译 + 真实接口实测。
- 审计方法：Jadart 反编译 Dart AOT 快照（`~/workspace/animerep-api/jadart-out/`），
  逐个接口用 Python 客户端（`~/workspace/animerep-api/client.py`）在真实 host
  `http://bkbfdm.cenmo.fun` 上实测；未登录、未调任何写接口（历史/登录除外，见下）。
- 审计日期：2026-12-08
- 报告不含任何密钥、token、密码。

## 0. 结论速览

- 原 App 是 Flutter 应用；业务 host 由注册表动态下发（`df28643d.0.staticcard.*:7862`），
  请求带鉴权头（APPID/ts 毫秒/Authentication/x-version），响应 RSA-2048 + AES-128-CBC 加密。
- **搜索、列表、详情、轮播、频道、播放已全部实测通过**（仙逆第 01 集端到端解析出真实 MP4 直链，
  前 200KB 鉴定为标准 MP4；全程无登录）。
- **登录与服务端历史未拿真账号实测**：代码按反编译的接口写成，字段与流程见 §4/§5，
  需用户用自己的账号在真机验证；登录失败时 App 直接显示服务端返回的 message。
- v1.0.0 不做：收藏、评论、弹幕、VIP 购买、任务签到、消息盒子、反馈。见 §10。

## 1. 通信约定

- 注册表：`GET http://<md5(appId)[24:]>.0.staticcard.<域>:7862/app/config/host`，
  带鉴权头，否则 403；data 经 AES-256-CBC 解密再 base64 解得 `{"host": ..., "tcp": ...}`。
  普通 DNS 会被 DNSPod 拦截，App 内置 DoH（`https://dns.alidns.com/resolve`），
  解析到腾讯云 IP 后直连 IP 带 Host 头。host 缓存 6 小时。
- 业务 host：`http://bkbfdm.cenmo.fun`（2026-12-08 实测；可能变更，以注册表为准）。
- 鉴权头：`APPID: 4150439554430627`、`ts` 毫秒时间戳、
  `Authentication` = base64(AES-256-CBC 加密的 base64 明文
  `"<innerVersion>-<ts>-IOS-<currentVersion>-<deviceId>"`)、
  `x-version: 2024-09-24`。deviceId 为本机随机 UUID（hex，无横线），存 UserDefaults。
- 响应：成功时 body 是 `"<rsa_b64>.<aes_b64>"` 加密串，用 receive_key 解；
  失败时（如 40000 参数错误）是明文 JSON。信封 `{code, message, data}`，
  `code 20000` 成功；`40000 参数错误`；`400404 查询无果`；`403502 设备时间异常`
  （ts 用错单位时出现）。
- POST 体：Map 先 JSON 编码再 apiEncrypt；GET 的 query 参数明文传。
- 登录后每个请求加 `X-Token` 请求头。

## 2. 已实现功能与接口（实测通过）

| 功能 | 接口 | 方法与参数 | 实测结果 |
|---|---|---|---|
| 轮播图 | `/app/banners/` | GET | 回轮播列表（vid/img/vname/continu/gold） |
| 频道 | `/app/channel/` | GET `top-level=true` | 回频道列表（日漫 20、国漫 21 等，含 types/years/areas） |
| 视频列表 | `/app/video/list` | GET `channel/sort=weight/limit/page` | channel=21 回 1103 条国漫；不传 channel 回全部 7434 条 |
| 搜索 | `/app/video/search` | GET `key/limit/page` | 搜“仙逆”回 3 条 |
| 详情 | `/app/video/detail` | GET `id` | 仙逆 181655：170 集、hits 1.97 亿、分集列表 |
| 播放源 | `/app/video/play` | POST，query `id/play/part=分集名`，无 body | 回播放源（`url: new-<md5>` + Lua parse 脚本） |
| 解析直链 | `jxbfdm.cenmo.fun/?md5=…&sign=…` | GET，AES 加密 md5 + sign 参数 + X-Goepp 签名头 | 仙逆第 01 集解析出 MP4 直链，前 200KB 验证为标准 MP4 |

- 播放细节：`part` 必须传分集名（如“第01集”），传数字下标回 400404；
  body 带加密 `{"checkAD": ...}` 反而回 40000（实测无 body 才通）；
  不带 X-Goepp 签名头时 jx 只回空 playAddr，必须带齐头；
  parse 脚本里的 key/域名/签名配置在运行时从返回的 parse 文本里正则现取，不硬编码。
- mao 链路（`vod.api.zshtys888.com` 的 playaddr/token、playaddr/v3/get、covermap/get）
  是另一条播放链路，参数是 vcode，本 App 不用。

## 3. 液态玻璃

- iOS 26+：Tab 栏、卡片、播放器控制条用 `.glassEffect`；部署目标保持 iOS 16.2，
  用 `@available(iOS 26.0, *)` 兜底，低版本用 `.ultraThinMaterial`，不崩。
- iOS 26 的 TabView 原生 Tab 栏即为液态玻璃样式。

## 4. 登录（未拿真账号实测）

- 原 App 登录页有邮箱模式（`IsEmailMode` 开关、「切换为邮箱登录」「请输入邮箱帐号」、
  `isEmailLegal` 校验）。登录函数：账号含 "@" 走邮箱，否则走手机。
- 接口：`POST /app/users/login`，body（apiEncrypt 加密）为
  `{"email": "...", "password": "...", "enum": 0}`（邮箱）或
  `{"phone": "...", "password": "...", "enum": 2}`（手机）。
  响应 `data.token` → 存 Keychain，后续请求带 `X-Token`。
- 验证码（“获取验证码 / 请输入验证码”）只在**注册**页出现，登录不带验证码。
- 启动校验：`GET /app/users/info`；返回登录过期时清掉 token 并保持未登录状态。
- 退出：`POST /app/users/logout`（方法按原 App 调用点推断，未实测；本地 token 一定会清）。
- 待验证：登录字段组合、token 有效期、info 返回字段形态（App 内全部 optional 容错）。

## 5. 观看历史（未拿真账号实测）

- 播放时上报：`POST /app/history`，body（apiEncrypt 加密）
  `{"vid": ..., "play": "cn", "part": "第01集", "time_point": <秒>}`。
  App 每 30 秒与退出播放时各上报一次；上报失败不打断播放。
- 列表：`GET /app/history?limit=&page=`。返回形态可能是 `{total, items}` 或直接数组，
  App 内两种都兼容解码；条目字段形态未确认，全部 optional 容错。
- 删除：`DELETE /app/history/`，query `ids=1,2`（逗号拼接）。
- 清空：`DELETE /app/history/empty`。
- 未登录时只记本机历史（UserDefaults）；登录后以服务端历史为准。
- 待验证：上报是否被服务端接受、列表返回形态、删除/清空是否生效。

## 7. v1.0.1 修复：注册表不可达导致首页空白（2026-12-08）

- 现象：v1.0.0 真机（5G 蜂窝网）打开，首页弹「无法获取服务器地址，请检查网络」，首页空白。
- 原因分析：注册表服务端活着——2026-12-08 从机器上实测，`GET http://139.199.159.222:7862/app/config/host`
  带鉴权头回 20000，解出 host 仍是 `http://bkbfdm.cenmo.fun`；DoH（`https://dns.alidns.com/resolve`）也正常。
  最可能的原因是手机蜂窝网不通 7862 非标准端口（或运营商 DNS 拦截后连到拦截 IP 的 7862 直接挂起），
  直接请求与 DoH 解析后直连 IP 两条路都死在同一个端口上。v1.0.0 是 4 个域名 × 直连 + DoH 逐个串行试、
  每次 10 秒超时，全部失败后抛 noHost，首页就弹了那个提示。已排除：密钥/鉴权头与 Python 客户端逐行一致、
  ATS 已放行明文 HTTP、Host 请求头经实测不是必需的。
- 修复（v1.0.1，只改 APIClient.swift + 版本号）：①内置兜底 host `http://bkbfdm.cenmo.fun`（多次实测存活，
  走 80 端口），注册表全部失败后返回兜底 host 并照常缓存，不再抛 noHost；注册表仍优先走（host 可能会轮换，
  6 小时缓存逻辑保留）。②注册表尝试改并发（TaskGroup 同时试 4 个域名）、单次超时改 5 秒，总预算约 8 秒
  拿不到就走兜底，不再让用户干等几十秒。
- 待真机验证：蜂窝网上能否进首页（兜底是否生效）；注册表在手机上是否确实不通（原因确认，需用户反馈）。

## 8. 注册（v1.0.1 新增，三步）

- 第 1 步图形验证码：`POST /app/users/captcha`，加密 body `{"type":"register"}`。
  实测回 20000，data 是 `{uuid, image_base64}`，image 是 `data:image/png;base64,...` 的图
  （150×40，扭曲字符）。App 去掉前缀后 base64 解码显示；点图换一张（原 App 3 秒内重复获取提示
  「获取问题过于频繁，请稍后重试！」，App 内同样节流）。
- 第 2 步发验证码：`POST /app/users/smscode`，加密 body
  `{phone|email, enum, type:"reg", uuid, dots}`。enum 邮箱 0 / 手机 2（与登录一致）。
  **dots 是用户读图后填的答案文本**——原 App 验证码组件是输入框 + 「确认」按钮，没有点图的
  GestureDetector，确认时把输入框文本当 dots 传出；不要按点选坐标做。type 值 "reg" 来自注册页
  调 verifyCode 的调用点反编译。
- 第 3 步注册：`POST /app/users/register`，加密 body
  `{phone|email, user_name, smscode, password, enum}`。成功后 App 直接用新账号调已有 login
  登录，token 存 Keychain。
- 每一步失败都显示服务端返回的原样 message；发验证码成功后 60 秒倒计时重发。
- 待验证：captcha 第 1 步已实测通过；smscode / register 两步没有真手机号可实测，
  需用户真机用自己的号验证（字段组合按反编译写，type "reg" 与 dots 文本格式已核对）。
- **图形验证码过不了（用户 2026-12-08 12:18 报，修进 v1.0.2；协议没错）**：图只有 150x40，
  字符重叠、旋转、变色，人眼很难读（6 倍放大都读不准），这是过不了的主因。错 dots 线上实测回
  HTTP 200、code 429101、message「验证不通过」；服务端对格式不给区分信号，错答案与空答案都回
  同一码。修法（RegisterView.swift + 新增 CaptchaZoomView.swift）：①图全宽显示（按 150:40，
  宽度 = 屏幕宽减边距，原 80pt 高太小）；②点图弹全屏放大查看，支持双指缩放（1–6 倍）/拖动，
  全屏里点图片或点「换一张」换一张；③发送前图形验证码答案 trim（去首尾空白，多一个空格就失败；
  短信/邮箱验证码在 doRegister 里本来就 trim）；④发验证码失败、服务端报 429101「验证不通过」时
  自动换一张新图，提示「图形验证码不对，已换一张，请重新输入」，不让用户对着旧图死磕；⑤输入框提示
  改成「请输入图中字符（按从左到右顺序）」，图下小字「看不清点图片放大，点图片换一张」。原 App
  3 秒防刷限制保留（loadCaptcha 内节流，自动换图换不到时保留限流提示）。三步流程、字段、
  倒计时、登录注册逻辑、液态玻璃样式都没动。

## 9. v1.0.1 修复：搜索「响应解密失败」（2026-12-08）

- 现象：v1.0.0 真机搜索“仙逆”报红字「响应解密失败」。
- 排查结论：密钥材料无误——AnimerepSecrets.swift 里的 sendKey（SPKI，392 字符）与
  receiveKey（PKCS#8，1624 字符）都是单行字面量、无换行；Python 原样取出能加载成 2048 位
  RSA 密钥，并当场解开了一条真实搜索响应。原始响应也没问题：实测 3313 字节、无尾换行、只含 1 个点，
  fetchText 里还 trim 过。所以问题在 Swift 的 apiDecrypt 内部：SecKeyCreateWithData /
  SecKeyCreateDecryptedData / CCCrypt 其中一步在真机上返回 nil，而这条链在 v1.0.0 只做过编译检查，
  从没在苹果平台上真正跑通过。
- 修复：①RSA 私钥加载改三路兜底（PKCS#8 直载 → 剥壳取内层 PKCS#1 DER 再试 →
  SecItemAdd 导入后取回），结果缓存；②apiDecrypt 改抛带步骤名的错（载荷格式 / 私钥加载 /
  RSA 解密 / AES 解密 / 文本解码），真机报错直接定位到哪一步，UI 显示步骤名；
  ③CI 加 Swift 加密自测硬门槛：macOS 机上用同一份 Crypto.swift + AnimerepSecrets.swift 解一段
  Python 客户端录好的真实加密搜索响应（`ios/CryptoTest/`，fixture + 预期 JSON），
  另做 apiEncrypt 输出结构校验与 PKCS#8 剥壳检查，不过构建失败、不发包。
- 自测教训（2026-12-08）：最初的往返检查（apiEncrypt → apiDecrypt）是错的——Python 证实
  send_key 与 receive_key 是两对不同的 RSA-2048 密钥（模数不同），前者只加密请求、后者只解密响应，
  往返在协议上就不成立；往返失败时报的正是「响应解密失败（文本解码）」。已改成只校验
  apiEncrypt 输出结构；真正证明解密修好的，是真实响应 fixture 解密通过。
- 待真机验证：自测在 macOS 上通过后，真机搜索是否还报错（若还报错，新的步骤名会直接指出哪一步）。
- 交付：CI 自测在 run 47965241774（commit 0101292）通过（真实响应解密 1440 字符一致、
  apiEncrypt 结构校验、PKCS#8 剥壳均 PASS），v1.0.1 IPA 已出（439,593 B，
  SHA256 803f2e17…ba05，Release v1.0.1）。

## 10. v1.0.0 未做

- 收藏（`/app/collect`）、评论（`/app/vod_comment/*`）、弹幕（`/app/danmu`）、
  VIP（`/app/vip_price/list|buy`、`/app/vip_ticket/exchange`）、任务签到（`/app/task*`）、
  消息盒子（`/app/messagebox*`）、反馈（`/app/feedbacks/create`）、金币视频
  （`/app/video/gold|buy`）。这些接口在反编译清单里存在，但 v1.0.0 不做，
  以免在没账号实测的情况下编造行为。
- 频道内按类型/年份/地区筛选：频道接口返回了 types/years/areas，但列表接口是否接受
  这些筛选参数未实测，v1.0.0 只做频道切换，不做筛选。
- 下载：原站下载页指向 APK，与 iOS App 无关，不做。

## 11. v1.0.2 改版（2026-12-08，用户连报多条 + 截图改版；先出设计稿批了再出包）

- 交付顺序：v1.0.2 先出首页/详情页/播放器三个屏的设计预览（`design-board/`），
  用户批了再一次编译、只发一个 IPA；没批之前不编译、不发包。版本 1.0.2 build 3。
- 设计语言：按 lizikun（用户自己的 Lizi 原生版音乐播放器，
  `~/workspace/lizi-ios/`，bundle com.lty5201.lizi-native）的设计系统取，
  只借设计语言（颜色、字体、卡片、圆角、间距、品牌感），不搬音乐功能。
  token 见 App 内 `DesignTokens.swift`：纸面 #F4F5F7、卡片 #FCFCFD、墨色 #1C1C22、
  次级 #5A5B64 / #8A8B94、唯一 accent 网易云红 #EA3E3C、字号 12/13/14/15/16/20/25/31/39、
  圆角 10/14/20/28；品牌/大标题用 serif（Fraunces 未随包，用系统 serif 近似，
  与 lizikun 字体缺失时的回落一致）。深色页（详情页）用同一套 token 的深色映射：
  底 #0B0F1A、卡片 #171C28、正文 #F4F5F7、次级 #9AA3B2，accent 仍是 #EA3E3C。
  例外（以原版截图为准）：首页频道 chips 选中态是亮蓝 #0A84FF、未选中黑底，
  不是 lizikun 红。

### 11.1 首页布局错乱修复

- 现象：v1.0.1 真机两列网格里一张卡的图片以横版大图溢出，盖住下面「光阴之外」那张卡。
- 原因：`CoverImage` 旧写法是 ZStack（深色底 + AsyncImage
  `image.resizable().scaledToFill()`）外加 `.aspectRatio(3/4, .fit).clipped()`，
  图片异步加载后自身尺寸会把格子撑大。
- 修复：封面尺寸做死——外层 aspectRatio 按列宽定高，内层图片按精确宽高裁剪到 bounds，
  GeometryReader 取宽算高；SearchView / DetailView / HistoryView 共用同一套 CoverImage，
  一并修好。

### 11.2 播放器改成网页播放器 + 画质选择

- 用户原话：播放器是网页的。注意一个已核实的矛盾点：原版 Dart 反编译里只找到
  `AliyunPlayerController`（原生），全仓搜不到任何 WebView 播放器——不要声称
  “原版是网页播放器”或“已核对原版网页播放器”。网页播放器是按用户要求做的。
- 实现：App 内置本地 HTML5 播放页（`player.html`，放进 App bundle；另有内嵌同款 HTML
  兜底），`<video>` 用原生 controls；iOS Safari 内核原生支持 HLS（.m3u8）与 MP4，
  不引 hls.js。WKWebView 配置 `allowsInlineMediaPlayback`、
  `allowsPictureInPictureMediaPlayback`、自动播放免手势；后台音频沿用现有
  `UIBackgroundModes: audio`（WKWebView 后台续播待真机验证）。
- 画质菜单：用 `PlayResolver.resolve` 出的全部 ResolvedURL（name 就是清晰度名，
  如“1080P 高清”，含 width×height 时一并显示；bitrate 只在 100–20000 合理范围
  内才显示，单位按 kbps 计，超出不显示、不编），点选后 JS 换 src 并保留当前进度；
  换集后同名清晰度优先，否则播第一个；只有一个清晰度时菜单只显示当前这一个。
- 保留：分集切换、30 秒 + 退出时上报观看历史（定时 `evaluateJavaScript` 取
  currentTime）、登录态不变、画中画尽量保留（video 元素原生 controls 支持）。
- 解析链路不变：仍用现有 PlayResolver（md5 + 签名头 → jx 域名 → playAddr 解密），
  只换播放器呈现层。

### 11.3 详情页按原版截图改版（用户 2026-12-08 10:14 发原版截图）

- 样式：深色底（深 navy/黑），顶部大居中竖版海报（3:4）配黑底，中央一个大的
  红色圆形播放按钮（lizikun 红 #EA3E3C，原版截图是粉红），点按播当前选中的分集；
  左上角返回用系统导航返回键；状态栏用系统自带的，不画假的时间/信号/电池。
- tab：简介（选中，红色下划线）| 评论 N（N 为真实 comment_total，如仙逆 14712）|
  右侧评论图标（点按切到评论 tab）。
- 标题行：片名 + 红色评分。评分以详情接口真实字段为准：接口只有 stars（1–5 整数），
  没有 score 字段；原版截图同一位置显示 10.0，5 星对应 10.0，所以按 stars × 2
  显示为 10 分制一位小数（仙逆 stars=4 → 8.0）。此映射是推断，如用户报不符再改。
- 元信息行：年份/地区/类型标签（真实字段，如“2023 / 大陆 / 玄幻，战斗，小说改，奇幻”）。
- 操作行（四个，红色线框图标 + 文字）：反馈、下载、收藏、分享。
  - 收藏：`POST /app/collect`，加密 body `{vid}`，需登录（未登录回 50008）。
    服务端按当前状态切换，成功 message 是“收藏成功！”或“取消收藏成功！”；
    App 切换后重拉详情，拿服务端真实的 iscollect 状态显示（详情接口自带 iscollect 0/1）。
  - 反馈：`POST /app/feedbacks/create`，加密 body `{content, screenshots: []}`，
    需登录。注意：无 token 实测回 30000 服务端故障（原因未完全确认）；App 显示
    服务端原样 message，不编造；登录后是否成功需真机验证。
  - 分享：iOS 系统分享（片名 + “动漫共和国”），真实可用，不编链接。
  - 下载：App 内真实下载（解析出的 MP4 直链下到 Application Support/Downloads/，
    带进度；下完可离线播，播放器走同一网页播放页 file:// 直链；“我的”页有下载列表，
    点按离线播、左滑删除）。只有 MP4 直链可下；HLS（.m3u8）是流媒体分片，
    不做离线下载，如实提示“该清晰度为流媒体，暂不支持离线下载”。
- 剧集区：标题行“剧集 | 查看视频详情 >”（点按展开/收起简介全文），右侧更新信息
  取 continu 真实字段（如“170|周日18:40更”）；分集为数字方块（“第01集”→“1”），
  选中态红框；多播放源（线路）时分集区上方有源切换 chips。
- 热门推荐：详情接口没有相关推荐字段，用同频道列表补（排除当前这部）。
- 底部常驻弹幕条：发送弹幕输入框 + 红色发送箭头。发送走 `POST /app/danmu/`，
  加密 body `{vid, play, part, content, time_point}`，需登录；详情页没有正在播的
  位置，time_point 传 0（已注明）。弹幕列表接口 `POST /app/danmu`（加密 body
  `{vid, play, part}`）同样需登录，本版只做发送、不做弹幕列表展示。
- 评论 tab：`GET /app/vod_comment/getlist?vid&limit&page`，免登录，实测通过
  （total 2000，条目含 uname / comments / pic_url / isvip / hits / created_at）；
  列表分页加载，显示真实条数。
- **VIP 横幅整个删掉**（用户 2026-12-08 10:15 定）：详情页里不要“看激励视频可领
  vip会员”的金色横幅窗口；`/app/vip_price/list`、`/app/vip_ticket/exchange`
  不再核对、不做任何 VIP 入口。

### 11.4 首页按原版截图改版（用户 2026-12-08 10:17 发 4 张原版首页截图）

- 顶部大标题“limi”：左对齐、大号加粗黑字（lizikun serif 大标题 39pt），
  上方留白大，作为页面内容的第一行，不是小号居中导航标题。只改首页标题文字；
  App 图标名与 bundle 显示名不动（仍是“动漫共和国”）。
- 轮播图：16:9 圆角卡片（圆角 20），底部居中页面小圆点；数据不再走
  `/app/banners/`，改成用户给的 4 个视频（见 11.5）。
- 频道 chips：一行横向滑动；选中态亮蓝色药丸（白字），未选中黑色药丸（深灰字）；
  频道名与顺序以真实 `/app/channel/` 返回为准。
- 视频卡片：两列竖版 3:4 封面，左下角角标胶囊压在图内（取 continu 真实字段，
  如“抢先版 AI修复”“BD 1080P”），标题单行截断、类型标签灰字单行；布局错乱修复
  见 11.1。
- 底部悬浮 tab 栏：保持现有液态玻璃药丸样式（首页/搜索/历史/我的，选中项蓝色）。

### 11.5 首页轮播改成用户给的 4 个视频（用户 2026-12-08 10:18 发 4 个 mp4）

- 来源：`~/workspace/user/media_library/video/` 下 4 个文件，HEVC、720p、16:9，
  30 秒 ×3 + 9.3 秒 ×1，共约 24.6MB；已拷进工程为 carousel1–4.mp4（顺序按用户
  列出的顺序），打进 App bundle（XcodeGen 资源），包体因此增大 ~25MB 是用户
  要的效果，不压缩、不删减、不转码（HEVC iOS 原生支持，用 AVPlayer）。
- 轮播样式：16:9 圆角卡片、底部页面小圆点；每个视频静音自动播放、循环；
  切页时只播当前页（上一页暂停）。视频本身没有标题/副标题，轮播卡片上不加
  任何假标题、假更新信息，只放视频画面；点按视频全屏带声音播放（原生控制条）。
- CI 校验：构建后检查 bundle 里有 player.html 与 carousel1–4.mp4，缺失则构建失败。

### 11.6 登录系统自建（用户 2026-12-08 10:26 问，10:28 定用 Cloudflare 免费做）

- 决定：Cloudflare Workers + D1 免费版（每天 10 万次请求、D1 5GB）——
  注册/登录/token/观看历史全走自己的 Worker，动漫共和国的登录/注册接口不再用；
  内容接口（搜索/列表/详情/播放）仍用动漫共和国的。
- 注册三步（用户 10:35、10:39 定）：图形验证码 → 邮箱验证码（6 位数字、10 分钟
  有效）→ 注册；不用短信验证码（没有短信服务商）。
- 状态（2026-12-08 10:48）：后端代码已写好、本地全接口实测通过（图形验证码 SVG +
  邮箱验证码 + 注册/登录/历史），D1 库已建、建表已返回成功但未核对。**部署卡住**：
  Worker 脚本还没传上去（无线上 URL）；一张 Cloudflare 确认卡被用户点了拒绝，
  agent 按规则停了，没绕过去。发邮件用 Resend 免费版（每天 100 封，MailChannels
  免费直发已于 2024-06-30 下线），API key 需用户去 Resend 注册拿；未验证域名时
  只能发给账号本人邮箱。——**v1.0.2 无法现在切过去**。等 Worker 部署、URL 回报后，
  再以追加任务切登录/注册/历史接口；未切之前 v1.0.2 仍用动漫共和国的
  登录/注册接口（§8），不动登录代码。
### 11.7 横屏播放器（用户 2026-12-08 10:41 发 5 张原版横屏截图；核心四项 10:42 再定）

- 形态：播放器仍是 WKWebView 内置 HTML5 播放页（`player.html`）。竖屏保持
  `<video>` 原生 controls；横屏（`innerWidth > innerHeight`）时去掉原生 controls，
  改用播放页里的自定义 HTML/JS 覆盖层。横屏全屏由 SwiftUI 端实现：`PlayerView`
  用 GeometryReader 判横竖屏，横屏时藏导航栏 + 分集栏、播放区铺满全屏、
  藏状态栏。
- 核心四项（用户 10:42 定“最核心”，必须做实）：
  - **比例**：自动（object-fit contain）/ 拉伸（fill）/ 裁剪（cover），切完保留进度。
  - **倍速**：0.5 / 0.75 / 1.0 / 1.25 / 1.5 / 2.0，切 `video.playbackRate`，保留进度。
  - **清晰度**：只显示真实解析出的项（`PlayResolver` 返回的全部 `ResolvedURL`），
    点选切换并保留进度。仙逆实测每个源只有“1080P 高清”一条，菜单里就只有这一项，
    不编 4K 或别的清晰度。
  - **选集**：右侧分集列表（当前集红框），点选切集；切集前上报旧集进度，再按
    现有流程解析新集、保留播放状态、30 秒/退出上报历史不变。
- 横屏控制条（其余按原任务做）：
  - 顶部：返回（Swift dismiss）+ 标题（“片名 - 第01集”，Swift 注入）+ 投屏 +
    分享（iOS 系统分享：标题 + 当前视频信息，不编链接）+ 更多（⋮，confirmationDialog，
    只放真实能做的三项：收藏 / 下载本集 / 复制标题；收藏未登录先弹登录）。
  - 底部：暂停/播放、下一集（无下一集时置灰）、时间（当前/总时长，mm:ss 或 h:mm:ss）、
    弹幕开关、比例、倍速、清晰度、选集；进度条可点按/拖动 seek。
  - 锁屏：右侧中部锁按钮；锁定后隐藏控制条与面板，画面中央出现“已锁定 · 点按解锁”。
  - 控制条 3.5 秒无操作自动隐藏，点画面切换显隐（面板开着时先关面板）。
  - 投屏：`x-webkit-airplay="allow"` + `video.webkitShowPlaybackTargetPicker()`；
    该 JS API 在 WKWebView 里是否可用未在真机验证，不可用时页内 toast
    “当前设备不支持投屏”，不做假按钮。
  - 弹幕：真实接口。`GET /app/danmu?vid&play&part&start_time_point&end_time_point`
    （Dart `video_page.dart` 反编译证实，2026-12-08 实测通过：仙逆 181655、cn、
    第01集、0–300 秒窗回 20000，`{items, total, count}`，items 每项
    `{id, uid, time_point, content}`，content 是内层 JSON
    `{"color": ARGB整数, "content": "…"}`）。播放页按 600 秒窗口分段拉取（Swift
    端同一窗口只拉一次、失败静默），按 time_point 在画面上滚动显示（6 轨道，
    匀速约 110 px/秒，最多同时 14 条），开关控制显示/隐藏。注意服务端对时间窗
    内条数有限制（0–300 秒窗 total 1000 但只回 5 条），弹幕密度以服务端返回为准。
  - 字幕：流里自带的字幕轨道（`video.textTracks`，有才显示）；没有不编假字幕。
    截图底部的“给你”“妈妈 我们回家啦”是视频画面里烧录的字幕，不是外挂字幕。
- 做不了 / 未验证：投屏在 WKWebView 里的实际表现（见上）；横屏在真机上的旋转、
  全屏铺满、后台音频、画质多清晰度切换都需真机验证（本机无 Xcode，只能静态核对）。

### 11.8 液态玻璃：全部按钮（用户 2026-12-08 10:42 定）

- 只做效果层，不改已定的颜色与结构（limi 标题、网易云红 accent、深色详情页、
  原版截图结构都保留）。
- iOS 26+ 用系统 `glassEffect`（常规 `.regular`，突出按钮 `.clear` + tint），
  低版本 `@available` 兜底退化成毛玻璃/半透明底（`Glass.swift` 的
  `glassCard/glassPill/glassButton/glassIconButton/glassChip/glassChipTinted/
  glassAccent/glassAccentCircle`），不崩不花。
- 范围：
  - 底部 tab 栏：系统 TabView，`toolbarBackground(.ultraThinMaterial, for: .tabBar)`；
    iOS 26 下系统 tab 栏原生就是液态玻璃，不另做自定义 tab 栏（不动结构）。
  - 频道 chips：选中粉色玻璃 tint、未选黑底玻璃（见 11.9）。
  - 卡片：角标胶囊上玻璃；封面图本身不动（玻璃盖在照片上无意义）。
  - 详情页：中央播放按钮（红 tint 玻璃圆）、反馈/下载/收藏/分享（玻璃 pill）、
    线路 pills、剧集数字方块（选中红 tint 玻璃 + 红描边）、评论“加载更多”、
    弹幕发送（红 tint 玻璃圆）、反馈提交（红 tint 玻璃）。
  - 登录/注册：主按钮红 tint 玻璃；“点此加载验证码”玻璃 pill；输入框沿用已有
    glassCard（v1.0.1 已有）。
  - 搜索页“搜索”按钮、历史页“登录”“重试”按钮：玻璃 pill。
  - 播放器竖屏分集栏：分集 pills（选中红 tint 玻璃）、画质菜单（已有 glassPill）、
    重试按钮（已有 glassButton）。
  - 横屏播放器：播放页内全部按钮与四个功能面板用 CSS 玻璃（半透明 + blur 18px +
    高光边，见 `player.html` 的 `.glass`）；锁屏按钮、选集面板、控制条按钮同款。
- 没上的：我的页 List 里的行按钮（系统 List 样式，加玻璃要重构 List，不动）；
  工具栏里的“关闭/清空”文字按钮（系统样式）；详情页“简介/评论”文字 tab
  （无底色，玻璃无处附着）与“查看视频详情 >”文字链接。

### 11.9 频道 chips 黑底黑字 bug 修复 + 选中改粉色液态玻璃（v1.0.1 bug，用户 10:49 真机截图；选中改粉色 10:50 定）

- bug：首页频道 chips 未选中时是黑色药丸底 + 深灰字（`Color(white: 0.35)`），
  黑底黑字完全看不清，只有点选中了（亮蓝 + 白字）才看得清。
- 修法：未选中保持黑色药丸底，文字改成白 70%（`Color.white.opacity(0.7)`），
  不用点也看得清；选中改粉色液态玻璃（见下）。
- 选中态改动（用户 10:50 定）：不要实心蓝色了，改成粉色液态玻璃——
  `DesignTokens.channelSelected` 由亮蓝 #0A84FF 改成粉色 #EC4899，
  iOS 26+ 用 `.glassEffect(.regular.tint(粉色))`，白字；低版本兜底粉色半透明
  毛玻璃（`glassChipTinted` 的 fallback：ultraThinMaterial + 同色 45% wash）。
  原版截图的亮蓝已按用户要求改掉；底部 tab 栏选中项的蓝色不动（用户只改了
  频道 chips）。
- 同一套 chip 样式其他地方已检查：全部视频筛选页的 pill（红框样式，未选灰字
  #9AA3B2 在深色卡片底上对比度约 6.6:1）、详情页线路 pills、播放器分集 pills
  都没有黑底黑字问题，不动。
- 设计板首页框的 chips 与图例同步改成粉色玻璃 + 白 72% 未选字。

### 11.10 “全部视频”筛选页（用户 2026-12-08 10:44 发原版截图）

- 入口：首页频道行末尾的“全部视频 ›”玻璃 pill，带当前选中的频道进去
  （未选频道即全部频道）；页面顶部红色标题“全部视频”（居中，serif 粗体）。
- 筛选全部接真实接口（Dart `more_page.dart` 反编译 + 2026-12-08 线上实测）：
  - 列表：`GET /app/video/list?channel&type&area&year&sort&limit&page`，
    7 个参数都支持。`APIClient.videoList` 已加 `type/area/year` 可选参数。
  - 选项列表：`/app/channel/` 每频道带的 `types/areas/years`（实测 8 个频道：
    日漫 20、国漫 21、剧场 22、美漫 23、特摄 25、少儿 32、动态漫 26、
    猜你想看 27；types 各 61–63 项，特摄/少儿/动态漫/猜你想看只有 1 项；
    areas 按频道不同，如日漫只有“日本”、国漫只有“大陆”、剧场有日本/中国/美国、
    美漫与猜你想看是空字符串；years 2026–1999）。
  - 有频道时用该频道的选项；全部频道时合并去重（保序；年份按数字倒序；空字符串
    地区去掉，筛后为空时该行不显示）。截图里类型行以“玄幻 奇幻 冒险…”开头、
    地区行只有“大陆”，对应的是国漫频道（channel 21）的选项顺序，与实测一致。
  - 排序：最新 `addtime`（默认，原版该页默认也是 addtime）、最热 `hits`、
    高分 `stars`——三个值都实测回 20000 且顺序不同；`weight` 是首页列表的
    默认值，本页不用（原版该页也只有最新/最热/高分三档）。
  - 实测佐证：`type=玄幻` 回 total 222 且条目都含玄幻；`area=大陆` 回 1388；
    `year=2024` 回 519；不存在的类型回 total 0（服务端严格过滤，不报错）；
    不认识的 sort 值服务端忽略、回默认顺序（不报错）。
- 样式：lizikun token 深色页（底 #0B0F1A、卡片 #171C28、次级字 #9AA3B2），
  选中项红描边 + 红字（原版截图样式），筛选 pill 与卡片角标带液态玻璃；
  下面三列竖版卡片网格（封面 3:4 + 图内更新角标 + 单行标题），点卡进详情页，
  分页 21 条/页、下滑加载更多、下拉刷新。
- 没做的：没有造任何假筛选——接口不支持的筛选项没有；`weight` 排序本页不放。

### 11.11 反馈入口改用户 QQ 群（用户 2026-12-08 11:08 定；点按直跳 QQ 11:08 补充定）

- 以后所有反馈点击都跳到用户自己的 QQ 群，不再走动漫共和国的
  `POST /app/feedbacks/create`（`APIClient.sendFeedback` 已删；详情页旧的
  输入框 + 提交反馈页 `FeedbackSheet` 已删；§11.3 里“反馈接真实接口”一项
  被本条废止，其余下载/收藏/分享/评论/弹幕不变）。
- 二维码图：用户给的 QQ 群二维码截图原样收进 bundle
  （`Sources/Animerep/feedback-qq-group.jpg`，250,187 字节，md5 与用户原图
  一致，未裁未改；`project.yml` 已声明进 resources）。群名“kun 软件反馈”，
  群号 724899514。
- 二维码解码结果（2026-12-08，用 zxing 解码原图，1 个 QR 码）：
  `https://qm.qq.com/q/p2JzZr6DpS`。这是图里解出的真实加群链接，未编造。
- 点反馈的交互（`FeedbackQQ.swift` 新建）：
  - 点按时 App 内实时解码 bundle 里的二维码图（CoreImage `CIDetector`，
    无第三方依赖）拿到加群链接；QQ 已装（`canOpenURL(mqqapi://)`，
    `LSApplicationQueriesSchemes` 已在 project.yml 里声明 mqqapi/mqq/qq）
    就直接打开 QQ 申请入群页，不先弹二维码页。
  - 解不出链接或没装 QQ 时，弹二维码兜底页 `FeedbackQRView`：二维码大图
    （原图原样）+ 群名 + 群号 + “扫一扫二维码，加入群聊”，附“复制群号”
    （UIPasteboard，点后变“已复制群号”）；能解出链接时才有“打开 QQ 加群”
    按钮，解不出只留复制群号，不编链接、不做假跳转。
  - 反馈不再要求登录（原来未登录先弹登录页，现已去掉该判断）。
- 反馈入口全仓只有详情页操作行这一处（`MineView` 无反馈入口）；详情页
  反馈按钮外观不变（图标 + “反馈”文字 + 液态玻璃），只是点开后的去向变了。
- 设计板图例已同步（index.html 与 index.template.html 都改了）：新增
  “反馈 → QQ 群”一条，脚注里的“反馈接真实接口”改成“反馈改走用户 QQ 群”。
- 待真机验证：点反馈在装了 QQ 的真机上是否直接跳到申请入群页；
  CoreImage 在真机上能否解出这张 JPG 里的二维码（本地用 zxing 解出，
  但 App 内走的是 CIDetector，两者解码器不同）；没装 QQ 时兜底页是否正常弹出。

## 12. v1.0.2 构建记录（2026-12-08 13:00–13:05，设计稿用户已批“就是那样设计”）

- 源码提交：`da1e2ee3794cb7b739b573f7d18aff5429e2abe0`（push_all，59 blobs）。
- Actions run：`47990884230`，8 步全绿（XcodeGen → Crypto 自测 → Archive →
  Verify bundle → Package IPA → Upload artifact），macos-26-intel，一次成功，
  无编译错误。
- IPA：25,088,610 字节，SHA256
  `3cd28edbffc60130c0e3ca5b88d542fc11938c20a80da463ed3add75f3fbe2a9`。
- dist 提交：`69f2362a7a7b87b13871a10992274c63f1482862`（[skip ci]）。
- Release：https://github.com/kun-5201/animerep-ios/releases/tag/v1.0.2
  （id 473260279；附件走 raw 链接，不上传）。
- 下载链接（raw，已重下核对大小与 sha256 一致）：
  https://raw.githubusercontent.com/kun-5201/animerep-ios/main/dist/animerep.ipa
- 独立验包（2026-12-08 13:03，CI 产物解包复核）：
  - Info.plist：bundle `com.kun5201.animerep`、版本 1.0.2、build 3、最低
    iOS 16.2、名称动漫共和国、arm64、未签名、`ITSAppUsesNonExemptEncryption=false`、
    后台音频、LSApplicationQueriesSchemes mqqapi/mqq/qq。
  - bundle 内含 player.html、carousel1–4.mp4、feedback-qq-group.jpg；
    4 个视频与反馈二维码图 md5 与源码一致（未压缩、未改动）。
  - 二进制含兜底 host `bkbfdm.cenmo.fun`、login/register/smscode/captcha
    接口字面量、解密步骤名错误文案（响应解密失败 + 载荷格式/私钥加载/
    RSA 解密/AES 解密/文本解码，v1.0.1 修复在包内）；CI Crypto 自测
    （真实响应解密）通过是解密修好的直接证据。
  - 二进制无 workers.dev / limi-auth / cloudflare 字面量；登录走动漫共和国
    接口，未接入自建后端。
  - 加群链接 `qm.qq.com/q/p2JzZr6DpS` 不在二进制字面量里——它是运行时从
    bundle 里的二维码图实时解出的，不是硬编码，属正常。
- 设计板脚注已同步：登录一条改成“直接接入动漫共和国的登录/注册/观看历史
  接口，不自己做”（§11.6 自建后端已废止，用户 2026-12-08 12:14 定）。
- 注册验证码：正确答案仍可能被服务端拒绝（429101），用户 2026-12-08
  12:53 定先不处理，本次构建未动验证码逻辑（只保留 v1.0.2 已有的放大/
  trim/失败换图体验优化）。
- 待真机验证（均未验证，只做了 CI + 静态核对）：蜂窝网进首页、真机搜索、
  注册三步、登录（用户已在原版注册成功，可用新账号在 App 内登录试）、
  服务端历史同步/删除/清空、首页布局不再重叠、画质切换、网页播放器、
  横屏旋转/全屏/投屏/弹幕滚动/后台音频、详情页各按钮、4 视频轮播、
  limi 标题、全部视频筛选、频道 chips 可读性与粉色玻璃、反馈点按直接跳
  QQ 申请入群。

## 13. v1.0.3 改版（2026-12-08，用户真机报 5 项 + “查看更多常驻在右”补充；一次编译、只发一个 IPA）

- 版本 1.0.3 build 4（project.yml）。改动分三路并行落盘后合并：原生播放器
  （NativePlayer.swift + PlayerView.swift 重写）、首页推荐/常驻顶栏/轮播
  （HomeView.swift + CarouselPlayer.swift）、162 集诊断（ep162-diagnosis.md）。
  中途出现过重复定义（NativePlayerView.swift 与 NativePlayer.swift 撞名）
  与双份降级逻辑（两个 onChange 同时挂 player.errorMessage），已在出包前
  收敛：删 NativePlayerView.swift，只留 NativePlayer.swift 一套引擎；
  降级只留 handlePlaybackError 一条路径（见 13.1）。
- 图标 + App 名改 limi（用户 2026-12-08 14:15 在图标聊天最后定稿：
  **白底那张**——彩色图案 + 底下 limi 文字，金色手写签名和黑底边都已
  清掉；之前 13:58 那张深底细体 limi 图已废弃，不用）。白底图标已切全套
  13 张 PNG 进 AppIcon.appiconset（20/29/40/58/60/76/80/87/120/152/
  167/180/1024，RGB 无 alpha，四角像素均为白 255,255,255，
  Contents.json 结构不动）；project.yml 的 CFBundleDisplayName 由
  “动漫共和国”改成 limi；“我的”页关于行同样改 limi；接口来源说明
  （“使用动漫共和国官方接口”）与分享文案里的“动漫共和国”不动（那是指
  原版服务来源，不是 App 名）。注意：14:09 左右曾推过一次带深底图标的
  构建（commit 742a134，构建还因 vcodec 编译错误失败），白底图标是之后
  单独推的，以这次白底构建为准。

### 13.1 播放器改回原生 + 162 集“视频加载失败 (code 4)”

- 改回原生 AVPlayer：新建 NativePlayer.swift（AVPlayer + AVPlayerLayer，
  后台音频 .playback 分类、画中画、AirPlay 路由选择器、倍速保持、比例
  AVLayerVideoGravity、直链 URL 归一化——yximgs 直链 path 里可能含 [ ]，
  URL(string:) 建不出来，用 URLComponents 百分号编码，CDN 认编码后形式，
  已实测 206）；PlayerView.swift 重写：竖屏自定义迷你控制层（播放/暂停 +
  时间 + 进度条 + 画中画 + 投屏；画质菜单与分集栏仍在下面 episodeBar 里），
  横屏自定义控制条（顶部返回 + 标题 + 投屏 + 分享 + 更多；底部暂停/下一集/
  时间/弹幕开关/比例/倍速/清晰度/选集；右侧锁屏；3.5 秒无操作自动隐藏；
  选集右侧列表、清晰度/倍速/比例居中面板；弹幕 DanmuEngine 6 轨道、
  约 110 px/秒、同时最多 14 条，窗口 600 秒分段拉取）。
  **注意**：竖屏用的是自定义 SwiftUI 迷你控制层，不是 AVPlayerViewController
  ——功能与 v1.0.2 竖屏原生 `<video>` controls 相同（播放/暂停、进度、时间、
  画中画、投屏），但不是系统播放器界面；如用户要字面意义的原生控制，
  再换 AVPlayerViewController。
- 删掉网页播放路径：WebPlayerView.swift 与 player.html 已删（仓库里用
  `gh_animerep.py push` 的删除形式同步删）；project.yml 不再声明
  player.html 资源；CI verify 步改成断言 bundle 里没有 player.html 且
  二进制无 WebPlayerView/player.html 字面量；轮播视频与反馈二维码仍在 bundle。
- 解析链路不变（PlayResolver）；画质只显示真实解析出的清晰度，点选切换
  保留进度；分集切换、30 秒 + 退出时上报观看历史、离线本地文件优先播、
  下载/收藏/分享/更多不变。
- **162 集诊断结论（详见 ios/ep162-diagnosis.md，逐字节核查）**：
  - 4K 不能播，1080P 能播（文件本身没问题）；只有一条播放线路 play=cn，
    无第二线路可换。
  - 根本原因不是 moov 缺失——**moov 完整、合法、就在文件末尾**（1080P moov
    1,217,669 B 在偏移 626,304,783；4K moov 1,222,342 B 在偏移
    1,462,508,907；都顶到 EOF；ffprobe 能读全部流信息）。之前“末 1MB 无
    moov、ffprobe 认不出”是探针窗口取错了（moov 在窗口开始前 222,342 字节
    处就开始了），已推翻。faststart 确实没开，但只要服务端支持 Range 就不
    致命（Range 能力由 /tmp 切片精确尺寸证明）。
  - 真正原因是 **4K 的 HEVC 样本入口 tag 是 `hev1` 不是 `hvc1`**：
    ffprobe 实测 4K 流 `codec_tag_string=hev1`（HEVC Main、8-bit、yuv420p、
    level 5.0、BT.709 SDR、3840×1632、25fps、AAC-LC、1474.2 秒，码流本身
    正常）；苹果 AVFoundation 全栈（Safari / WKWebView `<video>` / AVPlayer /
    QuickTime）只认 `hvc1`，见 `hev1` 直接拒收视频轨，`<video>` 就报
    MediaError code 4（MEDIA_ERR_SRC_NOT_SUPPORTED）。1080P 是 H.264
    High@L4.0（avc1）+ AAC-LC，全平台通播。
  - **原生 AVPlayer 也救不了 4K**（同一 AVFoundation，同样拒 hev1），只能救
    1080P。4K 在客户端无解（重 mux 要下完整 1.46GB，不现实；源站重出 hvc1
    才能解决）。**不要在更新说明里写“4K 已修复”。**
  - App 端修法（已进 v1.0.3）：①默认清晰度优先 H.264——PlayerView 的
    bestQuality：上次手动选的同名（没失败过才用）> vcodec 是 AVC >
    非 4K 且非 HEVC > 非 HEVC > 解析顺序第一条；PlayResolver 已把 jx
    playAddr 的 vcodec 字段透传进 ResolvedURL（isAVC/isHEVC 判断，
    Models.swift）。②出错自动降清晰度——player.errorMessage 变化时
    handlePlaybackError：当前清晰度记失败、清掉该偏好名，自动试下一条
    未失败的（toast“当前清晰度无法播放，已切换到…”，保留进度），都失败
    才留报错页（报错页仍保留手动“换 X 试试”按钮）。竖屏同样走这条自动降级。
  - **未验证（本次会话 POST 全被出口代理禁了，见下）**：162 集解析顺序
    （4K 是否仍在第一位）、vcodec 字段的实际取值、01/161/163 集是否同样
    有 4K hev1（162 是否孤例）、新鲜直链的响应头与 Range 实测。以上均需
    一次能 POST 的会话或真机验证。
- 限制：2026-12-08 14:00 前后，本会话（含诊断子代理）的出口代理执行
  sentinel-policy，**所有 POST 被拒绝**（POST 到 postman-echo/httpbin 均
  403 policy_denied；POST 到业务 host 瞬断；GET 全部正常）。`/app/video/play`
  是 POST，所以没能用 client.py 重新解析 162/01/161/163 集、没拿到新直链、
  没重做 curl -I / Range 响应头探针、没做对比集解析。诊断结论基于当天
  13:37–13:54 前序探针留在 /tmp 的 5 个 Range 切片（头 200KB×2、尾 1MB、
  完整 moov×2）的离线逐字节分析 + v1.0.2 二进制 strings 核查 + 源码核查。
  注册表 GET 正常，解出业务 host 仍是 `http://bkbfdm.cenmo.fun`。

### 13.2 首页 4 个视频点按进正常播放器播，能返回

- CarouselPlayer.swift：删 FullscreenVideoPlayer（直接全屏播、没法返回，
  只能杀 App）；新增 CarouselPlayView：NavigationStack + AVPlayerViewController
  原生控制条（带声音、画中画）+ 导航栏“关闭”按钮，点按返回首页。
  HomeView 的 fullScreenCover 改成弹 CarouselPlayView。轮播本身不变：
  静音自动播、循环、切页只播当前页、不加假标题。

### 13.3 加“推荐”频道，默认就是推荐页

- HomeView：频道 chips 首位加“推荐”（默认选中）；推荐页 = 轮播在上，
  下面 推荐·日漫 / 推荐·国漫 两个分区（标题行 + 横向滑动卡片行，每区 10 张）。
- 分区数据走真实接口：没有专用推荐接口，用 `/app/video/list` 按频道 +
  weight 权重拼——日漫（channel 20）取前 10、国漫（channel 21）取前 10；
  频道 id 按接口返回的频道名找（“日漫”/“国漫”），找不到时用已知 id 20/21
  兜底（见 §2 实测：channel=21 回 1103 条）。weight 是首页列表的默认排序。
  不编假数据。点其他频道后切回原两列网格 + 分页加载（逻辑不变）。

### 13.4 每个推荐分区加“查看更多”，常驻在右

- 每个分区标题行右侧固定显示“查看更多 ›”（accent 红，一直可见、不隐藏），
  点按进全部视频筛选页（AllVideosView），带该分区的频道筛选（channel =
  该分区频道；排序保持该页默认“最新”addtime，不改）。“全部视频”入口不变
  （带当前选中的频道，未选即全部频道）。

### 13.5 上滑后顶部常驻顶栏显示品牌 limi

- HomeView：ScrollView 顶部加滚动位置探针（PreferenceKey 读内容顶部 minY），
  大标题滚出屏幕（minY < -90）后顶部出现常驻顶栏：纸面底 + “limi” serif
  粗体 20pt 左对齐 + 底部分隔线 + 轻阴影，带滑入/淡出动画；只改首页顶栏行为，
  App 图标名与 bundle 显示名不动（显示名改 limi 是 13.58 的另一项，由收尾
  agent 做，不在这里）。

### 13.6 保留项

- v1.0.1 修复全保留：兜底 host、注册三步、解密三路兜底、CI 加密自测硬门槛。
- v1.0.2 其余项全保留：首页卡片布局、详情页改版、无 VIP 横幅、不抄状态栏、
  首页改版、4 视频轮播、limi 标题、lizikun 设计语言、全部按钮液态玻璃、
  全部视频筛选页、频道 chips（未选中白 70%、选中粉色液态玻璃）、反馈跳 QQ 群
  “kun 软件反馈”（724899514）、登录直接用动漫共和国。
- 注册图形验证码按用户要求先不处理：没碰 RegisterView 的验证码逻辑、没再跑
  验证码探针、没追问用户；只保留已有的 UX 改动（全宽图、点图放大、失败换图）。

### 13.7 待真机验证（均未验证，只做了静态核对 + CI）

- 162 集：1080P 是否直接起播；4K 是否仍失败（预期失败，AVPlayer 拒 hev1）；
  自动降级是否生效（4K 失败 → toast → 自动切 1080P 起播、不弹终局错）。
- 轮播点按进播放器、返回首页；推荐分区内容与“查看更多”；常驻 limi 顶栏
  （上滑出现、下滑回顶消失）；横屏控制（比例/倍速/清晰度/选集/锁屏/投屏/
  分享/更多）、弹幕滚动、画中画、后台音频；登录、注册三步、服务端历史同步。
- 白底新图标与 limi 显示名是否在桌面显示正确。
- 注意（验包时发现，不是故障）：二进制里搜不到“查看更多”“全部视频”
  “chevron.right”这几个短字面量的连续字节——v1.0.2 的包同样搜不到
  （且 v1.0.2 的 PlayResolver “.mp4” 字面量也搜不到，但 162 集在真机上
  确实解析出了真实直链、网页播放器也拿到了 URL，说明这几个短字面量是
  编译器换种形式存的，不是功能缺失）。真机上仍要肉眼确认“查看更多”/
  “全部视频”/“推荐” chips 有字显示。

### 13.8 构建记录（v1.0.3，2026-12-08 14:02–14:31）

- 源码提交：742a134（v1.0.3 全量：原生播放器 + 推荐/查看更多/常驻顶栏/
  轮播进播放器 + 深底图标，附带显式删除远程的 WebPlayerView.swift 与
  player.html）→ da11c19（构建修复 1：ResolvedURL 加显式初始化器）
  → b913278（白底图标替换深底图标 + GAP_AUDIT §13 同步）
  → 3203920（构建修复 2：vcodec 去掉 `= nil` 默认值）
  → 721f7e29（打包修复：zip 前先删旧 dist/animerep.ipa）。
- Actions run 48002168893（commit 721f7e29），8 步全绿一次成功
  （XcodeGen、加密自测、archive、verify、打包、上传）。
- 中间失败的三次构建（只修构建错误，未扩范围）：
  1. run 48000116513（742a134）：`PlayResolver.swift:167:30: error:
     extra argument 'vcodec' in call`——带默认值的 `let vcodec: String? = nil`
     进不了初始化器参数（memberwise 不接受、显式 init 里再赋值报
     “may only be initialized once”）。修法：ResolvedURL 加显式 init。
  2. run 48000745844（da11c19）：`Models.swift:128:21: error: immutable
     value 'self.vcodec' may only be initialized once`——显式 init 里给带
     默认值的 let 赋值。修法：vcodec 去掉 `= nil` 默认值，由 init 赋值。
  3. run 48000991139（b913278，白底图标 + 旧 Models）：同第 2 条错误，
     预期内失败；run 48001225531（3203920）8 步全绿，但产物被 zip 合并
     污染（见下），作废，未发。
- 打包污染（run 48001225531，8 步全绿但产物不合格）：CI verify 步查的是
  archive .app（无 player.html，通过），但 Package 步 `zip -qr
  dist/animerep.ipa Payload` 时仓库 checkout 里自带旧的 dist/animerep.ipa，
  zip 默认合并进已有压缩包、不删旧条目——结果新包里残留了 v1.0.2 的
  player.html（21,536 B，时间戳 05:02）。已用下载的 artifact（zip
  SHA256 与 CI 日志一致）逐字节核实：除 player.html 外其余 13 个文件
  全是本次构建的。修法：工作流 Package 步 zip 前 `rm -f
  dist/animerep.ipa`（commit 721f7e29）；重编后的 run 48002168893 产物
  经核实干净（13 个文件，无 player.html）。
- 交付物 v1.0.3（build 4）：IPA 25,858,238 B，SHA256
  `2da264469fd7d17775c7ab6292edc04e974fe41836fc87b385c440c4dbf0ae57`，
  raw 链接已验 sha256 一致；包名 com.kun5201.animerep，显示名 limi，
  1.0.3 build 4，iOS 16.2+，arm64，未签名。
- 独立验包（2026-12-08 14:31，主助手重下 artifact 核对）：
  Info.plist 的 bundle、显示名 limi、版本、build、最低 iOS、
  `ITSAppUsesNonExemptEncryption=false`、后台音频、
  LSApplicationQueriesSchemes（mqqapi/mqq/qq）全对；bundle 内含
  carousel1–4.mp4（md5 与源码一致）、feedback-qq-group.jpg（md5 一致），
  无 player.html；bundle 内 AppIcon60x60@2x.png 与
  AppIcon76x76@2x~ipad.png 解码后与白底图标源像素完全一致、四角纯白、
  平均亮度 209.6（白底，不是深底）；二进制含兜底 host
  `bkbfdm.cenmo.fun`、login/register/smscode/captcha/history 接口字面量、
  “当前清晰度无法播放”“推荐 · 日漫/国漫”与 limi，无
  workers.dev/limi-auth/cloudflare/WebPlayerView/player.html 字面量；
  CI 加密自测通过。
- dist 提交与 Release v1.0.3（收尾 agent 填提交号与链接）。

## 14. v1.0.4 改版（2026-12-08，用户 19:12 起连报 6 项；一次编译、只发一个 IPA）

### 14.1 方向 pivoted：比例单修 → 接 VLC（用户 19:12–19:15）

- 用户 19:12 报横屏全屏“比例不对”“无法适配全屏幕”（仙逆第 08 集
  1080P 在播）。已查实画面本身没变形（竖屏截图视频带量得 2.355:1，
  源就是 1920×816 的 2.35:1），问题是默认 自动=.resizeAspect 等比留边。
  原定修法：自动按方向自适应（横屏 .resizeAspectFill 铺满、竖屏保持
  等比），只改比例，v1.0.4 build 5 已派工，比例改动已写进本地代码并
  推上 main（commit b73fe9f8，Actions run 48048218171，绿），产物未交付。
- 用户 19:14 又发一张截图（魔法少女育成计划 restart 第 01 集
  00:05/23:51，横屏）：画面只有 379×199，截图 1206×555——视频只占
  屏宽 31%、高度 36%，居中一小块，四周全黑；播放器 UI 是满屏的，
  只有视频层是小的。只改 gravity 修不好这个：层本身尺寸就不对
  （UIViewRepresentable 没有固有尺寸，VStack 里给不到满屏）。
- 用户 19:15 定“接入视频播放器”：v1.0.4 改为接入 VLC
  （MobileVLCKit）替换分集播放引擎，横屏铺满、竖屏等比、4K hev1
  靠 ffmpeg 软解。19:21 用户补充“播放视频全部走 VLC”，19:22 又
  纠正“首页的不用改”——最终分工：只有分集播放（PlayerView /
  NativePlayer）走 VLC，首页轮播 4 个视频（卡片静音循环 + 点按进
  正常播放器）保持 AVPlayer 不动。PotPlayer 接不进 App（只有
  Windows 版、闭源、无 iOS 版/SDK，2026-12-08 已查实并告诉用户）。
- 动手前已备份 AVPlayer 版到 backup-avplayer-1.0.3/
  （NativePlayer.swift、PlayerView.swift 原样复制；备份时文件里
  已含比例自适应改动，不是纯净 1.0.3）。

### 14.2 分集播放改走 VLC（MobileVLCKit 3.7.5，CocoaPods）

- SPM 走不通（稳定版）：master 的 Package.swift 指向 VLCKit 4.0
  nightly（alpha 预发布）；3.6.0 与 3.7.4 两个 tag 下均无
  Package.swift（各回 404）；SPM 支持是 2026-08-05 才加的，只在
  4.0 线。所以走官方稳定路线 CocoaPods：`pod 'MobileVLCKit',
  '~> 3.7'`（ios/Podfile，platform ios 16.2，use_frameworks!），
  CI 实测装上 3.7.5（2026-10-31）。Pods/ 不进仓库（gh_animerep.py
  EXCLUDE_DIRS 加了 Pods；Podfile 要推，Podfile.lock 由 CI 生成）。
  工作流改成 xcodegen 后 `pod install`，archive 改
  `-workspace ios/Animerep.xcworkspace`。
- 新引擎 VLCPlayer.swift（与原来 NativePlayer 同接口）：
  VLCMediaPlayer + drawable（普通 UIView 容器，layoutSubviews
  回调尺寸变化）；0.25 秒定时器轮询 currentTime/duration
  （duration 优先 media.length，取不到时用 currentTime/position
  推算）；delegate 只处理状态变化（playing 时执行 pending seek、
  error 时置 errorMessage、ended 回调 onEnded）；load 支持
  startTime（历史续播用）；URL 归一化含 [ ] 百分号编码（原逻辑照搬）。
- 比例用 VLC 的画面比例/裁剪实现：fit 清空 aspect + crop；
  fill 按容器宽高比设 videoCropGeometry；stretch 按容器宽高比设
  videoAspectRatio；宽高比用 gcd 约分写成 "W:H"；容器尺寸变化时
  重算。PlayerView 横屏时用外层 GeometryReader 的 proxy 尺寸给
  playerArea 显式定宽高，保证 drawable 真正满屏；竖屏按宽度 +
  16:9 正常显示。比例按钮 自动/拉伸/裁剪 照旧能切，videoRatio 是
  唯一事实来源，每次现算。
- NativePlayer.swift：删 NativePlayer 类 + NativeVideoLayerView /
  PlayerLayerContainerView + PiP delegate，保留 SeekSlider /
  PlayerSeekBar（改绑 VLCPlayer）、DanmuEngine、AirPlayButton、
  formatPlayerTime、PlayerRatio（gravity() 删了，映射进
  VLCPlayer.setVideoRatio）。PlayerView 只改 player 类型与画面层
  （VLCDrawableView），控制层、弹幕、画质菜单、选集、历史上报、
  出错自动降清晰度都不用重写。CarouselPlayer.swift 不动。
- 默认清晰度仍优先 H.264（软解 4K 更耗电，1080P 够用），4K 在画质
  菜单里可选、能播；出错仍自动降清晰度。4K hev1 在 VLC 上能不能播，
  待真机验（验收重点）。
- 已知限制：VLCKit 3.7.4 公开头文件里没有
  VLCPictureInPictureController，画中画保不住（isPiPSupported =
  false，按钮自动隐藏）。AirPlay 按钮是独立的 AVRoutePickerView，
  与引擎无关，保留；后台音频靠 UIBackgroundModes audio +
  AVAudioSession，尽量保留，待真机验。

### 14.3 推荐页按原版复刻：8 个分区各带查看更多（用户 19:25 定）

- v1.0.3 推荐页只写死了两个分区：推荐·日漫（channel 20）和
  推荐·国漫（channel 21），各取 weight 前 10 条；“查看更多”只长
  在 recommendSection 的标题行上，所以只有这两个目录有。
- 改法：推荐页按 /app/channel/ 返回的全部顶级频道（接口返回的顺序
  和名字，不硬编码频道名和 id；接口取不到时保留 20/21 兜底）各取
  weight 前 10 条，标题“推荐·<频道名>”，每个分区标题行右侧常驻
  “查看更多”，点按进 AllVideosView 并预选该频道；有数据的分区才
  显示，没数据的跳过，单个分区失败不拖垮整页。实测 /app/channel/
  共 8 个顶级频道：20 日漫、21 国漫、22 剧场、23 美漫、25 特摄、
  32 少儿、26 动态漫、27 猜你想看。样式、卡片、横向滚动、查看更多
  常驻在右都和原来 recommendSection 的做法一致。推荐 chip 默认、
  轮播、频道 chips、两列网格逻辑不动。

### 14.4 首页加搜索框，按原版复刻（用户 19:27 发原版截图问）

- 原版样子（用户截图为准）：频道 tabs 行下方、轮播图上方；圆角深灰
  长条，左边放大镜图标 + 占位文字“点击搜索视频”；右边一个红色圆形
  按钮，里面白色网格图标。点搜索框进搜索页；点红色按钮进全部视频筛选页。
- 改法：HomeView 加 homeSearchRow（深灰圆角长条
  AnimerepTokens.darkCard、放大镜 + “点击搜索视频”、右边红色圆形
  按钮 + 白色 square.grid.2x2.fill）；顶部顺序按原版改成 标题 →
  频道 chips → 搜索行 → 轮播图 → 分区（原来是标题 → 轮播图 →
  频道 chips → 分区；为同时满足“chips 行下方、轮播图上方”两个锚点，
  必须调换 chips 与轮播图顺序）。推荐页和各频道页都显示这一行。
  AnimerepApp 的 TabView 加 selection 绑定，点首页搜索框切到搜索
  tab 并让输入框拿到焦点（SearchView 加 focusRequest 绑定 +
  FocusState，延迟 150 毫秒聚焦，onAppear 兜底）；红按钮进已有的
  AllVideosView。底部 tab 栏没动，不在首页再造搜索框输入态。

### 14.5 历史记录点按能播放（用户 19:29 报）

- HistoryView 的 historyRow 没有任何点按处理（无 NavigationLink、
  无 onTapGesture），服务端与本机历史都点不动。
- 改法：行加 onTapGesture + contentShape，用 NavigationPath 编程式
  导航进 DetailView（navigationDestination(item:) 要 iOS 17+，
  本 App 最低 16.2，用 path.append + navigationDestination(for:)；
  不用 NavigationLink，行样式不变、不多 chevron）。服务端历史行：
  有嵌套 video 直接用；没有但 vid 有值时构造最小 Video（id / name /
  pic，其余 nil）进详情页，详情页按 id 拉详情；vid 也没有的行点按
  无反应（不编假数据）。本机历史行用 vid / name / pic 构造最小
  Video 进详情页。
- 进详情页后默认选中历史记的那一集（part，优先匹配历史记的 play 源
  里含那一集的组，其次任意含那一集的组；找不到如下架才回默认第一集），
  并从 time_point 处自动续播：DetailView 加 initialPart /
  initialPlay / resumeTime / autoPlay 四个参数（显式 init；
  memberwise 跨文件调新参数曾报 extra arguments，CI 报错修出来的）
  与 PlaySelection.startTime；PlayerView 加 startTime（首次
  loadPart 时消费一次，切集/重试/换画质不再回跳）；VLCPlayer 的
  load(urlString:startTime:) 用 pending seek 实现。左滑删除、清空、
  登录/未登录切换、行样式全部不动。

### 14.6 搜索页按原版截图重做（用户 19:29 发原版搜索页截图）

- 原版样子（用户截图为准）：顶部深灰输入框 + 红色“搜索”文字按钮
  （我们是底部 tab 页，没有上一页可回，不画假返回箭头）；“热门搜索”
  标题，下方两列排名：1 仙逆（红底）、2 凡人修仙传 年番（橙底）、
  3 吞噬星空（黄底）、4 斗破苍穹 年番、5 牧神记、6 沧元图；前三名
  是彩色数字块，后面是灰色数字；点词条直接搜。“历史记录”标题，
  右边垃圾桶图标（清空）；下方灰色圆角词条 chips，点词条直接搜。
- 数据来源（已查实，不编）：热门搜索没有专用接口，原版搜索页就是
  调 /app/video/list 按 hits 排序取的，空态文案是“当前无热门搜索”
  ——所以用现有 videoList，sort 传 "hits"，取前 6 个名字；取不到或
  为空就显示“当前无热门搜索”。截图里的 6 个名字不写死。历史记录是
  本机搜索关键词：每次成功搜索后把关键词存 UserDefaults（去重、
  最新在前、最多 20 个）；垃圾桶点按直接清空（原版就是直接清，不弹确认）。
- 改法（SearchView.swift）：搜索框改深灰圆角长条 + 放大镜，右边
  红色“搜索”文字按钮；未搜状态不再显示“输入番名搜索”占位，改成
  原版两块：热门搜索（两列排名，前三红/橙/黄数字块，黄底配墨色字、
  其余配白字/次级墨色）+ 历史记录（chips 用自定义 FlowLayout
  自动换行，iOS 16+ Layout 协议）；有搜索结果时只显示结果。
  focusRequest 聚焦逻辑、搜索结果两列网格、分页、空结果态都不动。

### 14.7 待真机验证（均未验证，只做了静态核对 + CI）

- 4K hev1 是否播了（仙逆 162 集 4K，VLC 软解）；横屏画面是否真正
  铺满（不要只看比例值，要看画面占满）；比例按钮 自动/拉伸/裁剪
  切了是否和实际生效的一致；画质菜单仍只列真实解析出的清晰度，
  切画质保留进度；弹幕（用 currentTime）、选集、历史上报（30 秒 +
  退出）、出错自动降清晰度。
- 画中画按钮应已隐藏（预期没有）；AirPlay 投屏、后台音频是否还在。
- 推荐 8 分区与每个分区的“查看更多”；首页搜索框切 tab 聚焦与
  红按钮进全部视频；历史点按进详情页、默认选中那一集、从
  time_point 续播；搜索页热门排名（前三彩色块）与历史 chips、
  点词条直接搜、垃圾桶清空。
- 注意（验包时发现，不是故障）：二进制里搜不到“/app/channel/”
  “X-Token”“apiDecrypt”这几个短字面量的连续字节——与 §13.7 记的
  “查看更多”短字面量同一种现象：≤15 字节的 Swift 字符串字面量
  编译器换种形式存（小字符串内联进指令），不是功能缺失；且
  "top-level"（只在 channels() 里用）在二进制里能搜到，说明
  channels() 代码在包里。真机上仍要肉眼确认相关入口有字显示、
  点按有反应。

### 14.8 构建记录（v1.0.4，2026-12-08 19:41–20:07）

- 源码提交：d8e7df66（v1.0.4 全量：VLC + 推荐 8 分区 + 首页搜索框
  + 历史点按续播 + 搜索页重做）→ d2968781（构建修复 1：import
  VLCKit 改 MobileVLCKit）→ 47302f5b（构建修复 2：
  HistoryPlayTarget 加 Hashable、DetailView 显式 init、VLCPlayer
  修 VLCTime/时间/遮蔽变量）→ 20c7ee39（构建修复 3：HistoryView
  改 NavigationPath 编程式导航）→ 10956798（构建修复 4：
  DetailView 新属性去掉声明处默认值）→ c87d9a16（空推，无改动，
  作废）→ 65f04fef（构建修复 5：VLC 验包改查
  Frameworks/MobileVLCKit.framework）。
- Actions run 48055878279（commit 65f04fef），8 步全绿一次成功
  （XcodeGen、pod install 装 MobileVLCKit 3.7.5、加密自测、
  archive、verify、打包、上传）。
- 中间失败的五次构建（只修构建错误，未扩范围）：
  1. run 48052171302（d8e7df66）：`VLCPlayer.swift:3:8: error:
     unable to resolve module dependency: 'VLCKit'`——CocoaPods
     的模块名是框架名 MobileVLCKit，不是 VLCKit（VLCKit 是 SPM
     4.0 的模块名）。修法：import 改 MobileVLCKit。
  2. run 48052871003（d2968781）：7 个错——① HistoryView
     `navigationDestination(item:)` 要求 HistoryPlayTarget
     遵从 Hashable（只写了 Identifiable）；② DetailView 跨文件
     调新参数报 extra arguments（memberwise 跨文件调新参数不可靠，
     改显式 init）；③ `VLCTime(timeWithInt:)` 标签错，应用
     `VLCTime(int:)`；④ `mediaPlayer.drawable !== view`——
     drawable 在 Swift 里是 Any，没法 !==，改直接赋值；⑤⑥
     `mediaPlayer.time?.intValue` / `media.length?.intValue`——
     time / length 是非可选 VLCTime，去掉 ?；⑦ handleStateChange
     里 `if let seek = pendingSeek` 的局部常量 seek 遮住了同名方法
     seek(to:)，报 cannot call Double——改名 pending。
  3. run 48053690784（47302f5b）：`navigationDestination(item:)`
     只在 iOS 17.0+ 可用，本 App 最低 16.2。修法：HistoryView 改
     NavigationPath 编程式导航（path.append +
     navigationDestination(for:)）。
  4. run 48054498000（20c7ee39）：DetailView 显式 init 里给带
     默认值的 let 赋值，报 may only be initialized once。修法：
     四个新属性去掉声明处默认值，由 init 赋值。
  5. run 48055134252（10956798）：archive 成功，但 verify 步
     `libvlc symbols missing from binary`——libvlc 不在主二进制里，
     VLC 是独立动态库（Frameworks/MobileVLCKit.framework，约
     104MB），主二进制里只有对它的引用。修法：验包改查主二进制
     含 VLCMediaPlayer + 框架文件存在 + 框架二进制含
     VLCMediaPlayer；另 strings 配 grep -q 时 grep 先退出会让
     strings 报 failed to flush output（SIGPIPE），只是噪音，
     加 2>/dev/null 盖掉。
- 交付物 v1.0.4（build 5）：IPA 42,731,413 B，SHA256
  `bf5a9619adaf67fa64b66def49478fbe1b7a640f372825ab07b9ba0143bc105e`，
  包名 com.kun5201.animerep，显示名 limi，1.0.4 build 5，
  iOS 16.2+，arm64，未签名；MobileVLCKit.framework 已嵌进包里。
- 独立验包（2026-12-08 20:07，下载 CI artifact 核对）：
  Info.plist 的 bundle、显示名 limi、版本、build、最低 iOS 全对；
  bundle 内含 carousel1–4.mp4、feedback-qq-group.jpg，无
  player.html；bundle 内 AppIcon60x60@2x.png 解码（CgBI）后与白底
  AN6 的 icon-120.png 像素完全一致、四角近白；二进制含兜底 host
  `bkbfdm.cenmo.fun`、VLCMediaPlayer、login/register/smscode/
  captcha/history/detail/search 接口字面量、AES/SecKey/RSA/
  Authentication、“解密”字节，无 workers.dev/limi-auth/cloudflare/
  WebPlayerView/player.html；CI 加密自测通过。
- 交付卡点（未解决，待用户定）：IPA 42.7MB 超过 GitHub API 能进
  仓库的上限——git blobs 接口与 contents 接口都报 422（v1.0.3
  的 25.8MB 能进，42.7MB 进不了）；Release 附件上传也从这台机器
  发不出去（uploads.github.com 直接回 400，带不带 token 都一样，
  疑似出站只放行 api.github.com）；Muse 内置文件存储上传要用户
  在审批卡上点一下，卡已超时未批。所以 dist/animerep.ipa 的 raw
  直链目前还是 v1.0.3 的旧包，Release v1.0.4
  （https://github.com/kun-5201/animerep-ios/releases/tag/v1.0.4）
  已建、说明里写明了下载待补 + SHA256；IPA 文件在本地
  dist/animerep.ipa，SHA256 已验。待办：用户在文件托管审批卡上
  点批准后重传拿链接补进 Release，或者从有 git 权限的机器直接
  git push dist/animerep.ipa（API 路线已穷尽）。

## 15. v1.0.5 改版（2026-12-08，用户 23:04 定内嵌播放器；一次编译、只发一个 IPA）

- 原因：原版是在详情页顶部直接内嵌播放器，点播就在详情页里播；
  我们 v1.0.4 是详情页放海报、点播放跳到一个单独的全屏播放器。
  用户 23:04 确认这个不一样，定“就这样设计”——按原版改成内嵌。
- 改法（只改播放形态，其他全不动）：
  1. PlayerView 的状态与逻辑抽成 PlayerSession（ObservableObject），
     由 DetailView 持有（@StateObject）：内嵌播放器与全屏播放器是
     同一个会话的两个视图——同一个 VLCPlayer、同一份解析结果，
     全屏进出不重建播放器、不重新解析、不丢进度。
  2. DetailView 顶部海报 + 中央播放按钮改成内嵌播放器（16:9）：
     未播时显示封面 + 中央播放键，点播在详情页里内嵌播，不跳页；
     剧集方块点按选中那集并在内嵌播放器里播，停留在详情页。
  3. 内嵌迷你控制层（播放/暂停、进度条、投屏）右下角加全屏按钮：
     点按先转横屏再出全屏页（UIDevice orientation + attemptRotation），
     横屏铺满；全屏页顶部返回 / 关闭按钮回内嵌，转回竖屏。
  4. VLCDrawableView 加 isActive 门：内嵌 + 全屏同时挂着时，只让
     当前显示的那个接 drawable，否则内嵌视图的 updateUIView 会把
     画面抢回藏在全屏后面的内嵌层，全屏变黑。isActive 翻转时
     updateUIView 必调，翻回 true 就重新接上。
  5. 全屏回内嵌时重算比例（内嵌 onChange(isActive) 调
     applyVideoRatio）：横屏铺满的裁剪不能带回内嵌，内嵌永远竖屏等比。
  6. MineView 下载播放：点下载行时新建一个 PlayerSession，全屏播，
     关掉即停（stopOnDisappear）；进页自动播那集。
  7. 历史续播不变：进详情页默认选中历史记的那一集，从 time_point 处
     续播，现在以内嵌形式播。详情页底部弹幕条发弹幕时用当前播放位置
     （没播时为 0，原来固定传 0）。
  8. 引擎不动（仍是 VLC），控制层复用 v1.0.4 的一套（播放/暂停、
     进度、时间、画质、倍速、选集、弹幕、投屏、锁定、下一集），
     没重写；detail 参数没人用，已删。首页轮播 4 视频仍走 AVPlayer。
- 不动的东西：推荐页 8 个分区各带查看更多、首页搜索框、历史记录
  点按、搜索页热门 + 历史、图标、名字 limi、登录/注册/历史接口、
  兜底 host、解密、CI 加密自测。
- 已知限制：
  - 全屏按钮转横屏靠 UIDevice orientation 强制转方向；方向锁定
    开着时系统可能不跟转，那时全屏页是竖屏播（功能都在），转动
    设备或关锁后再进全屏。待真机验。
  - 内嵌竖屏态没有弹幕浮层（与 v1.0.4 竖屏一致，弹幕只在横屏全屏
    时盖在画面上）；内嵌态也没有画质菜单（在全屏里选）。
  - 全屏进出时 drawable 在两个容器间换接，理论上有一两帧黑场，
    待真机验。
- 构建记录（待填）：
- Actions run 48091499907（commit 31736efe），8 步全绿一次成功
  （XcodeGen、pod install 装 MobileVLCKit 3.7.5、加密自测、
  archive、verify、打包、上传），无构建失败。
- 交付物 v1.0.5（build 6）：IPA 42,731,001 B，SHA256
  `3dc9efc6a31c97cf4d3cc01f9df5244c46eb239e7f6b73490715174d6b302f87`，
  包名 com.kun5201.animerep，显示名 limi，1.0.5 build 6，
  iOS 16.2+，arm64，未签名；MobileVLCKit.framework 已嵌进包里。
- 独立验包（下载 CI artifact 核对）：Info.plist 的 bundle、显示名
  limi、版本、build、最低 iOS 全对；bundle 内含 carousel1–4.mp4、
  feedback-qq-group.jpg，无 player.html；AppIcon60x60@2x.png 解码
  （CgBI）后与白底 AN6 的 icon-120.png 像素完全一致、四角纯白；
  二进制含兜底 host `bkbfdm.cenmo.fun`、VLCMediaPlayer、PlayerSession、
  login/register/smscode/captcha/history/detail/search 接口字面量、
  AES/SecKey/RSA/Authentication、“解密”字节，无 workers.dev/
  limi-auth/cloudflare/WebPlayerView/player.html；CI 加密自测通过。
- 交付卡点（与 v1.0.4 同）：IPA 42.7MB 超过 GitHub API 能进仓库的
  上限（422），Release 附件也发不出去；IPA 在本地
  dist/animerep.ipa，SHA256 已验，等主助手发下载链接。
  另注意：push_all 会传整个项目目录（含 dist/），推源码前先把
  dist/animerep.ipa 移走，验完包再放回。

## 16. v1.0.6 改版（2026-12-09，用户 03:08–03:14 连报 4 项，全屏一路；一次编译、只发一个 IPA）

- 用户真机报（v1.0.5）：
  1. 全屏横屏还是铺不满：1206×555 截图里 16:9 视频区只有 939×527，
     占屏宽 78%，左黑边 48px、右黑边 219px、底黑边 28px，画面偏左。
  2. 点全屏按钮无法放大：内嵌播放器上的全屏按钮点了视频不变大。
  3. 横屏无画面：进横屏后画面是黑的。
  4. 横屏返回键没反应：进横屏后点返回键回不去。
- 根因（已查代码，四项同根，都是 v1.0.5 全屏实现的问题）：
  1. 全屏是 `fullScreenCover` 里的第二个 PlayerView，带自己的
     VLCDrawableView/容器；`isActive` 门来回切 `mediaPlayer.drawable`。
     cover 是懒创建的，`updateUIView` 顺序、旋转完成时机、容器尺寸
     回调互相竞态——全屏容器拿到的是旧尺寸（939×527 之类），裁剪按
     旧尺寸算，画面就偏左留边；交接丢了就一直黑屏。
  2. `enterFullscreen()` 靠 `UIDevice.setValue(forKey: "orientation")`
     强制转方向，方向锁定开着时系统不跟转，全屏页还是竖屏播，
     等于没放大。
  3. 返回键藏在 3.5 秒自动隐藏的横屏顶栏里，藏掉后顶栏没了，点左上
     角只会把控制条再叫出来，看起来像没反应；竖屏全屏时
     portraitControls 里根本没有返回键。
- 改法（只改全屏这一路，其他全不动；按原版全屏的“行为”复刻，
  引擎仍是 VLC，不接原版阿里云播放器——用户 03:12 纠正）：
  1. 全屏改成状态切换：`isPlayerFullscreen` 就是一个状态位（原版
     isFullScreenProvider 的做法），同一个 PlayerSession / 同一个
     VLCPlayer / 同一个 drawable 容器。PlayerView 在详情页里只挂
     一份（根 ZStack 顶部固定，不再随 ScrollView 滚动）；进全屏
     不建新页面、不重新接 drawable、不重建播放器，只是把这个视图
     换成横屏尺寸（长边 × 短边）并软件旋转 ±90°。
  2. 旋转方向按设备物理方向定（`UIDevice.orientationDidChangeNotification`
     监听；`landscapeLeft` → -90°，`landscapeRight` → +90°，竖屏/
     未知时默认 +90°）；方向锁定只锁界面旋转，不锁物理方向上报，
     所以锁定开着也能放大、也能跟随转手机翻转。界面本身已是横屏
     （锁关着、用户转了手机）时不转，帧就是横屏尺寸。
  3. 铺满：全屏帧 = 屏幕长边 × 短边，导航栏/标签栏/状态栏全藏，
     VLC 裁剪按容器实际尺寸算（16:9 裁上下、不拉伸），左右零黑边。
     容器尺寸变化走 layoutSubviews → drawableSizeChanged 重算裁剪。
  4. 返回键常驻：全屏左上角 44×44 玻璃圆底返回键，不随控制条自动
     隐藏，放在 tap 手势容器里面（按钮优先于手势），不被视频层/
     弹幕层盖住；点按取消全屏状态回内嵌竖屏，播放不中断、进度不丢。
  5. `VLCDrawableView` 的 `isActive` 门删掉（一个会话只有一个容器，
     永远接上）；PlayerView 的 `PlayerMode` 双形态、`episodeBar`
     （竖屏全屏分集栏）删掉——全屏永远是横屏，选集走横屏面板；
     MineView 下载播放改调新接口（`isFullscreen: true`，照旧全屏播、
     关掉即停）。
  6. 引擎不动（仍是 VLC），控制层复用 v1.0.5 的一套（播放/暂停、
     进度、时间、画质、倍速、选集、弹幕、投屏、锁定、下一集），
     没重写。首页轮播 4 视频仍走 AVPlayer。
- 行为变化（架构带来的，写清楚）：
  - 详情页内嵌播放器改为顶部固定（原来随页面滚动下去）；全屏返回
    后位置不变。拖动视频区本身不再滚动页面（原来在 ScrollView 里
    能拖动滚动）。
  - 全屏进出是 0.3 秒旋转动画；比例在动画开始时就切到横屏裁剪，
    落点是铺满的。
- 不动的东西：推荐页 8 个分区各带查看更多、首页搜索框、历史记录
  点按续播、搜索页热门 + 历史、图标、名字 limi、登录/注册/历史
  接口、兜底 host、解密、CI 加密自测。
- 已知限制：
  - 全屏时导航栏/标签栏靠 `.toolbar(.hidden)` 藏、画面盖到屏幕边缘
    靠内容区扩展——CI 只能验静态，是否完全盖住（尤其是灵动岛一侧）
    待真机验。
  - 全屏时从屏幕左边缘右滑可能触发导航返回手势（详情页本身的
    pop），待真机验；正常点返回键回内嵌。
  - 内嵌竖屏态没有弹幕浮层和画质菜单（进全屏才有），与 v1.0.5 同。
- 构建记录：
- Actions run 48141963278（commit 82dedad2），8 步全绿一次成功
  （XcodeGen、pod install 装 MobileVLCKit 3.7.5、加密自测、
  archive、verify、打包、上传），无构建失败。
- 交付物 v1.0.6（build 7）：IPA 42,712,830 B，SHA256
  `dbb62d50adf70af405ff24ff654ca0061fd3c7c9eb362011dbd26b9046f7aa76`，
  包名 com.kun5201.animerep，显示名 limi，1.0.6 build 7，
  iOS 16.2+，arm64，未签名；MobileVLCKit.framework 已嵌进包里。
- 独立验包（下载 CI artifact 核对）：Info.plist 的 bundle、显示名
  limi、版本、build、最低 iOS 全对；bundle 内含 carousel1–4.mp4、
  feedback-qq-group.jpg，无 player.html；AppIcon60x60@2x.png 解码
  （CgBI）后与白底 AN6 的 icon-120.png 像素完全一致（平均差 0.0）、
  四角纯白；二进制含兜底 host `bkbfdm.cenmo.fun`、VLCMediaPlayer、
  PlayerSession、isFullscreen、fullscreenRotation、rotationDegrees、
  isPlayerFullscreen，PlayerMode 与 episodeBar 已不在包里（新代码
  已进包），login/register/smscode/captcha/history/detail/search
  接口字面量、AES/SecKey/RSA/Authentication、“解密”字节，无 workers.dev/
  limi-auth/cloudflare/WebPlayerView/player.html；CI 加密自测通过。
- 交付卡点（与 v1.0.4/v1.0.5 同）：IPA 42.7MB 超过 GitHub API 能进仓库的
  上限（422），Release 附件也发不出去；IPA 在本地
  dist/animerep.ipa，SHA256 已验，等主助手发下载链接。
  另注意：push_all 会传整个项目目录（含 dist/），推源码前先把
  dist/animerep.ipa 移走，验完包再放回。

## 17. v1.0.7 改版（2026-12-09，用户 04:30 报很卡 + 04:31–04:33 全屏/比例；一次编译、只发一个 IPA）

- 用户真机报：
  1. 软件很卡（没说是哪个页面）。
  2. v1.0.6 全屏还是铺不满：1206×2622 竖屏截图，换算横屏视角
     2622×1206，视频区只有 2170×1026，左黑边 172px、右黑边 280px、
     底部 180px 黑条，画面偏左；v1.0.6 声称的左右零黑边真机不成立。
  3. 比例按钮：点比例只能调视频里面的比例，不能调节播放器的比例——
     现在只改 VLC 内部比例，画框本身不铺满，怎么点都有黑边。

### 17.1 卡顿卡点 1：封面图无缓存、无降采样

- 根因：CoverImage 直接用 AsyncImage（无缓存），首页 8 个推荐分区 × 10 张
  卡 + 全部视频/搜索/历史到处都是封面；一滑动就重新下载、重新解码，
  主线程解码大图，滑动必卡。
- 改法（ImageCache.swift 新文件）：内存 NSCache（120MB/300 张）+
  URLSession 自带 URLCache（内存 100MB、磁盘 500MB，持久）+ 按显示尺寸
  降采样（CGImageSource 缩略图，后台解码，不解原图全尺寸）；目标宽按
  120pt 分档，同 URL 在途请求去重。CoverImage、详情页评论头像（36pt）、
  我的页头像（52pt）都改走 CachedImage。图片源、占位样式、先文字后封面
  的规则都不动。

### 17.2 卡顿卡点 2：进度 0.25 秒一轮询，全页跟着刷

- 根因：VLCPlayer 的 pollTimer 每 0.25 秒写 @Published currentTime/
  duration；PlayerView 全页（播放器 + 控制层 + 面板）每秒重算 4 次，
  还顺带每 0.25 秒调一次 attachDrawable 重新接画面。
- 改法：进度拆成独立小对象 PlaybackProgress（VLCPlayer.progress），
  0.25 秒轮询只写它，带 0.05 秒变化阈值（暂停时不刷）；只有 SeekSlider /
  PlayerSeekBar / 时间文字（抽成 PlayerTimeLabel）订阅它，PlayerView /
  DetailView 的 body 不再跟进度刷。进度刷新率不变（还是 0.25 秒），
  进度条保持顺滑。VLCDrawableView.updateUIView 不再重新接 drawable，
  只同步尺寸变化（drawable 只在 makeUIView 接一次）。
- 弹幕 tick：0.3 秒定时器本来就只改 DanmuEngine（只有弹幕层订阅），
  作用域已经收小，不动。

### 17.3 顺带核查（只动有实据的点）

- 玻璃效果（Glass.swift）：39 处调用，大多是小 chips/pills，面板级玻璃
  不在滚动列表里；没有不改外观就能省的点，不动（外观设计是用户定的）。
- 首页轮播：CarouselPlayerManager 只播当前页、离页 pauseAll，同一时间
  只有一路 HEVC 解码；不动。
- VLC 硬解：代码里只有 videoAspectRatio / videoCropGeometry（libvlc
  vout 层视口设置），没加任何视频滤镜/反交错，VideoToolbox 硬解还在；
  4K hev1 是 ffmpeg 软解（设计如此，v1.0.4 已记）。不动。

### 17.4 全屏还是铺不满（根因：帧尺寸来源错了）

- 根因：DetailView 的 GeometryReader 量的是导航内容区尺寸（被导航栏/
  标签栏/安全区吃掉一圈），PlayerView 的全屏帧按这个缩水尺寸算——
  全屏视频只有 723×342pt、偏左。不是旋转角度问题，不要只改角度。
- 改法：全屏帧与中心按真窗口尺寸算（UIScreen.main.bounds 长边 × 短边，
  中心用 GeometryReader 的 global 原点换算到本视图坐标系），经
  PlayerView 的 fullscreenSize / fullscreenCenter 传进去；
  PlayerView 加 .ignoresSafeArea()。内嵌尺寸、旋转逻辑、MineView 全屏
  cover（本来就是真全屏）都不动。

### 17.5 比例按钮（控制画框填充方式）

- 根因：原来比例按钮只改 VLC 内部视频比例（在已有画框里拉伸/裁切），
  画框本身不铺满，怎么点都有黑边。
- 改法：PlayerRatio 改成画框填充方式——自动 / 铺满 / 适应 / 拉伸。
  自动：全屏铺满、竖屏适应；铺满：视频裁切盖满画框（无黑边）；
  适应：整部完整显示；拉伸：强制拉满画框。默认全屏就是铺满
  （自动在横屏时按铺满算）。面板选项由 allCases 自动带出。

### 17.6 待真机验证（均未验证，只做了静态核对 + CI）

- 首页滑动、详情页播放、切集、全屏进出是否还卡；封面二次滑动是否
  不再重新下载（缓存命中）。
- 横屏全屏视频贴满四边、左右零黑边、画面居中、点全屏能放大、横屏有
  画面、点返回回内嵌不断播；比例按钮每档点按后黑边/裁切有可见变化，
  铺满档无黑边。

### 17.7 构建记录（v1.0.7，2026-12-09）

- Actions run 48156819224（commit 56dc84e1），9 步全绿一次成功
  （XcodeGen、pod install 装 MobileVLCKit 3.7.5、加密自测、archive、
  verify、打包、上传），无构建失败。（同 commit 另有一个 run
  48156824184 是 push 与 dispatch 各触发一次的重复构建，不用管。）
- 交付物 v1.0.7（build 8）：IPA 42,721,975 B，SHA256
  `4574acc9f42a811001267c1316b174faafcaf69852f9cfc045abca063970cc9e`，
  包名 com.kun5201.animerep，显示名 limi，1.0.7 build 8，
  iOS 16.2+，arm64，未签名；MobileVLCKit.framework 已嵌进包里。
- 独立验包（下载 CI artifact 核对）：Info.plist 的 bundle、显示名 limi、
  版本、build、最低 iOS 全对；bundle 内含 carousel1–4.mp4、
  feedback-qq-group.jpg，无 player.html；AppIcon60x60@2x.png 解码
  （CgBI）后与白底 AN6 的 icon-120.png 平均差 0.58、四角纯白；
  二进制含兜底 host `bkbfdm.cenmo.fun`、VLCMediaPlayer、PlayerSession、
  PlaybackProgress、ImageCache、CachedImage、isPlayerFullscreen、
  fullscreenSize、fullscreenCenter、“铺满/适应/拉伸”、
  login/register/smscode/captcha/history/detail/search 接口字面量、
  AES/SecKey/RSA/Authentication、“解密”字节，无 workers.dev/
  limi-auth/cloudflare/WebPlayerView/player.html；CI 加密自测通过。
- 交付卡点（与 v1.0.4–v1.0.6 同）：IPA 42.7MB 超过 GitHub API 能进仓库的
  上限（422），Release 附件也发不出去；IPA 在本地
  dist/animerep.ipa，SHA256 已验，等主助手发下载链接。

## 18. v1.0.8 改版（2026-12-09，用户 06:32 截图 + 06:33“旁边为什么有集数”→ 定按动漫共和国一比一复刻）

- 用户真机报（v1.0.7）：全屏视频仍只有 2090×1206（横屏视角），
  左 60px、右 472px 不对称；画面右侧漏出详情页的剧集方块——5 列
  数字网格（26、27、28…31…35，DetailView 的 LazyVGrid）。根因：
  v1.0.6/v1.0.7 的软件旋转全屏并没有真正盖满屏幕，详情页内容从
  旁边漏出来；用户要点开选集时，集数应该像原版那样盖在视频上面，
  而不是占一块地方把视频挤小。

### 18.1 全屏改真转方向（原版做法，不再软件旋转）

- 原版（Flutter）：全屏是状态位 isFullScreenProvider +
  setIsFullScreen，同一个播放器实例；进全屏调
  setPreferredOrientations 限定横屏、出全屏恢复，并监听
  onOrientationChanged。
- iOS 等价做法：新 OrientationLock.swift——AppDelegate 的
  supportedInterfaceOrientationsFor 按全屏状态返回 portrait /
  landscape，再用 UIDevice.setValue(forKey: "orientation") 强制转
  方向。方向锁定（控制中心）只锁设备驱动的界面旋转，不锁程序设置
  的方向与物理方向上报，所以锁定开着也能进全屏。
- 全屏中监听 orientationDidChangeNotification，跟随设备物理方向
  翻转（landscapeLeft ↔ landscapeRight）；物理方向是竖屏/平放/
  未知时不动（原版全屏也只锁横屏）。
- 平时 mask 是 portrait：App 除全屏播放外一律竖屏，和原版一致。
- 删掉的东西：PlayerView 的软件旋转 ±90°（rotationEffect +
  .position 换算）、fullscreenRotationDegrees()、fullscreenSize /
  fullscreenCenter 参数与 DetailView 里按 UIScreen 算帧的整段代码。
  真转方向后，全屏时界面本身就是横屏，GeometryReader 的
  screen.size 就是横屏真窗口尺寸，播放器直接盖满；同一个
  PlayerSession / 同一个 VLCPlayer / 同一个 drawable 容器，进出
  全屏不重建、不重新解析、不丢进度（v1.0.5 起的底线）。
- 控制层全部盖在视频上面：顶栏、底部进度条/按钮行、锁屏按钮、
  常驻返回键（44×44）都按 GeometryReader 的 safeAreaInsets 留边
  （横屏灵动岛一侧、Home Indicator 一侧），不占布局地方、不挤视频。
- MineView 下载播放的全屏 cover 同样走 OrientationLock（进页切
  横屏、出页回竖屏）；左边缘右滑在全屏时触发导航返回的话，
  DetailView.onDisappear 把方向锁复位回竖屏。
- 已知限制：真转方向（含锁定开着进全屏、物理翻转）只做了静态核对
  + CI 编译，待真机验（见 18.4）。

### 18.2 选集按原版 FullScreenPartSelector 一比一

- 原版（反编译核对）：宽 = 屏幕宽 / 2 的 Container，盖在视频上面；
  集数超 50（0x32）用 style2（VerticalTabs：左侧分段 tab 如
  1-50、51-100，右侧集列表），50 集以内用 style1；当前集用
  active_color 高亮；点集切集（setPlayingSource +
  loadVideoToPlay）；带 GestureDetector 点外面关掉。
- 实现（PlayerView.fullscreenPartSelector）：平时不出现；点“选集”
  才出现，盖在视频右侧、宽 = 屏宽一半；超 50 集左侧分段 tab +
  右侧 4 列集网格，50 集以内直接 5 列集网格；当前集红色文字 + 红框
  （accent #EA3E3C）；点集调 session.loadPart 切集不断播，面板随即
  关掉；点面板外面（左侧透明区）关掉；打开时定位到当前集所在分段
  并滚到当前集；关掉后面板消失、视频仍是铺满。
- 旧的 208 宽右侧选集列表已删。

### 18.3 保住 v1.0.7 已修的（不许回退）

- 图片缓存（ImageCache.swift：NSCache 120MB/300 张 + URLCache
  磁盘 500MB + 按显示尺寸降采样）、进度更新收小作用域
  （PlaybackProgress：只有进度条/时间文字订阅）、比例四档
  （自动/铺满/适应/拉伸，自动在横屏时按铺满算）。
- 内嵌播放器、首页轮播、历史、登录、搜索等其他功能一律没动。

### 18.4 待真机验证（均未验证，只做了静态核对 + CI）

- 点全屏真能转横屏（方向锁定开着也行）、视频贴满四边左右零黑边、
  画面居中、详情页剧集方块不再从旁边漏出来；点返回回内嵌不断播。
- 全屏中把手机翻个面，画面跟不跟物理方向翻转；锁定开着翻转。
- 选集面板：点“选集”才出现、盖视频右侧、宽是屏宽一半；超 50 集
  （如仙逆 170 集）左侧 1-50/51-100…分段 tab 能切，当前集红、点集
  切集不断播、点外面关掉、关掉后视频仍铺满；50 集以内直接列表。
- 比例每档、倍速、清晰度、弹幕开关、锁屏、投屏、切集双向同步、
  历史续播、162 集 1080P 起播与自动降级、登录与历史同步。
- MineView 下载播放进页横屏、出页回竖屏、关掉即停播。

### 18.5 构建记录（v1.0.8，2026-12-09）

- Actions run 48179721067（commit 24ca6cb9），9 步全绿一次成功
  （XcodeGen、pod install 装 MobileVLCKit 3.7.5、加密自测、archive、
  verify、打包、上传），无构建失败。
- 交付物 v1.0.8（build 9）：IPA 42,733,224 B，SHA256
  `0a81928bc4530ad7ad8f40c111002c02331949955d7dec96d8e424c7b4136986`，
  包名 com.kun5201.animerep，显示名 limi，1.0.8 build 9，
  iOS 16.2+，arm64，未签名；MobileVLCKit.framework 已嵌进包里。
- 独立验包（下载 CI artifact 核对）：Info.plist 的 bundle、显示名 limi、
  版本、build、最低 iOS 全对；bundle 内含 carousel1–4.mp4、
  feedback-qq-group.jpg，无 player.html；AppIcon60x60@2x.png 解码
  （CgBI）后与白底 AN6 的 icon-120.png 平均差 0.58、四角纯白；
  二进制含兜底 host `bkbfdm.cenmo.fun`、VLCMediaPlayer、PlayerSession、
  PlaybackProgress、ImageCache、CachedImage、isPlayerFullscreen、
  OrientationLock、partSegment、比例“铺满/适应/拉伸/自动”、清晰度、
  login/register/smscode/captcha/history/detail/search 接口字面量、
  AES/SecKey/RSA/Authentication、“解密”字节，无 workers.dev/
  limi-auth/cloudflare/WebPlayerView/player.html；软件旋转的
  fullscreenRotationDegrees / fullscreenSize / fullscreenCenter /
  rotationDegrees 字面量已不在二进制里（删干净的证据；“选集/倍速/
  弹幕”是 ≤15 字节字面量会被内联，字节搜不到≠代码缺失，面板代码
  由 partSegment 存储属性 + 代码复核证实）；CI 加密自测通过。
- 交付卡点（与 v1.0.4–v1.0.7 同）：IPA 42.7MB 超过 GitHub API 能进仓库的
  上限（422），Release 附件也发不出去；IPA 在本地
  dist/animerep.ipa，SHA256 已验，等主助手发下载链接。

## 19. v1.0.9 改版（2026-12-09，用户 07:47 截图报 v1.0.8 全屏右边漏底色；只修这一项）

- 用户真机报（v1.0.8）：进全屏播《万界独尊》第 01 集（00:08/09:40），
  截图 1206×555 横屏。视频区约 935×520（16:9，适应模式——用户自己
  点的，默认 .auto 在横屏是铺满）；播放器画框右边缘停在 x≈1030，
  右边 x≈1050~1206（约 176px）是一片均匀的 17.0 亮度——详情页的
  深色底色（darkBackground），不是播放器的纯黑。左边黑边只有约
  45px（播放器自己的黑底），左右不对称。
- 根因（代码核对 + 截图复算）：DetailView 的 GeometryReader 在
  NavigationStack 里给的是安全区尺寸，不是真窗口尺寸；PlayerView
  全屏帧直接用了它，.ignoresSafeArea() 扩不了一个已经写死的 frame。
  复算：视频 935×520（16:9）正好是安全区尺寸 756×381pt 里等比适
  应的大小（677×381pt → 934×526px），画框就是安全区尺寸、摆在窗
  口原点，右边漏出 874-756=118pt。v1.0.8 的注释“screen.size 就是横
  屏真窗口尺寸”写错了。
- 修法（只改帧与中心的来源，比例行为、OrientationLock、选集面板、
  缓存/进度一律不动）：PlayerView 恢复 fullscreenSize /
  fullscreenCenter 两个可选参数（v1.0.8 删掉的；不传时退回旧行为），
  全屏帧与中心优先用传进来的值；DetailView 与 MineView 各自在
  GeometryReader 里按真窗口尺寸算好传进来——UIScreen.main.bounds
  取长边 × 短边（防旋转过渡瞬间 bounds 还是竖屏），中心按窗口中心
  减实测的 global 原点换算到本视图坐标系（不假设 inset 值）。
  控制层继续按 safeAreaInsets 留边（顶栏、底部栏、锁屏、返回键不压
  灵动岛和 Home Indicator），v1.0.8 这部分是对的，没动。
- MineView 核对：下载播放的全屏 cover 里 GeometryReader 虽挂了
  ignoresSafeArea，但不依赖它，同法显式传了真窗口尺寸与中心。
- 适应模式修好后应是：左右黑边对称、都是播放器纯黑；铺满模式视频
  贴满四边；任何模式下屏幕四边都不许露出详情页底色。比例四档
  （自动/铺满/适应/拉伸）行为没改。

### 19.1 构建记录（v1.0.9，2026-12-09）

- Actions run 48190865430（commit bcb91d3f），9 步全绿一次成功
  （XcodeGen、pod install 装 MobileVLCKit 3.7.5、加密自测、archive、
  verify、打包、上传），无构建失败。
- 交付物 v1.0.9（build 10）：IPA 42,733,439 B，SHA256
  `d534036cf59e63a300ed3385efeb980386750e6f1d504081ae23751ae8e2bd6e`，
  包名 com.kun5201.animerep，显示名 limi，1.0.9 build 10，
  iOS 16.2+，arm64，未签名；MobileVLCKit.framework 已嵌进包里。
- 独立验包（下载 CI artifact 核对）：Info.plist 的 bundle、显示名 limi、
  版本、build、最低 iOS 全对；bundle 内含 carousel1–4.mp4、
  feedback-qq-group.jpg，无 player.html；二进制含兜底 host
  `bkbfdm.cenmo.fun`、VLCMediaPlayer、OrientationLock、
  fullscreenSize、fullscreenCenter；无 workers.dev/
  limi-auth/cloudflare/WebPlayerView/player.html；CI 加密自测通过。
- 交付卡点（与 v1.0.4–v1.0.8 同）：IPA 42.7MB 超过 GitHub API 能进仓库的
  上限（422），Release 附件也发不出去；IPA 在本地
  dist/animerep.ipa，SHA256 已验，等主助手发下载链接。
- 待真机验证（均未验证，只做了静态核对 + CI）：适应模式左右黑边
  对称且纯黑、铺满模式视频贴满四边、屏幕四边无详情页底色；点全屏
  （锁定开着也行）、横屏有画面、点返回回内嵌不断播、翻个面跟物理
  方向翻转、选集面板、比例每档、切集、弹幕、投屏。

## 20. v1.0.10 改版（2026-12-09，用户 08:01 两张截图 + 08:13 直接贴了修复 diff；只做这份 diff）

- 用户真机报（v1.0.9）：①全屏《遮天》第 01 集，画框右边缘停在约
  x=1120，右边约 76~96px 露出详情页底色；②竖屏详情页，内嵌视频区
  被顶到 y≈350 才开始，上面空出约 230px 详情页底色。
- 根因（diff 注释 + 代码核对）：v1.0.9 全屏画框左移约 59pt——中心
  换算假设宿主坐标系与 .ignoresSafeArea() 之后的坐标系一致，两者
  实际差了一个安全区；内嵌画框顶到导航栏底下、和 16:9 占位错开。
  用户直接贴了 v1.0.10 的修复 diff（PlayerView 一段贴到一半截断，
  后半段按同一设计补全结构）。
- 修法（只做 diff 里的四处改动，其他一律不动）：
  - PlayerView：fullscreenSize / fullscreenCenter 两个参数换成
    hostGlobalOrigin（宿主内容区左上角的窗口坐标）；全屏帧 =
    Self.currentWindowSize()（当前 key window 的 bounds，找不到
    key window 时退回 UIScreen.main.bounds）；内嵌仍是内容区宽 ×
    16:9；新增 originInWindow（全屏贴窗口原点 .zero，内嵌贴
    hostGlobalOrigin）；body 包一层 GeometryReader，用播放器自己
    的 local.frame(in: .global).origin 把窗口坐标换算成本地坐标算
    center，没有窗口原点时退回旧行为（贴本地顶部、水平居中）；
    contentShape + onTapGesture 移到 .position 之前（v1.0.9 的
    contentShape 挂在 .position 之后，等于整页都是播放器的点按区，
    会吃掉详情页下面的点按）。`.onAppear` / `.onChange` 等修饰符
    照 v1.0.9 原样接在 GeometryReader 后面，里面逻辑一律不动。
  - DetailView：删掉按 UIScreen 算 fullscreenSize /
    fullscreenCenter 的整段，只留
    `globalOrigin = screen.frame(in: .global).origin`，PlayerView
    调用改传 hostGlobalOrigin。
  - MineView：fullScreenCover 里的 GeometryReader 同样删掉
    fullscreenSize / fullscreenCenter 的计算与传参。
  - OrientationLock：① iOS 16 起 `UIDevice.setValue(_, forKey:
    "orientation")` 不再可靠触发旋转，改成先让整条 VC 链
    setNeedsUpdateOfSupportedInterfaceOrientations，再用
    UIWindowScene.requestGeometryUpdate(.iOS(interfaceOrientations:))
    请求转方向；② 设备方向与界面方向的横屏是反的：设备
    landscapeLeft = 界面 landscapeRight、设备 landscapeRight =
    界面 landscapeLeft（v1.0.9 按同名对应，横着拿进全屏或翻面时
    画面是倒的），按 landscapeTarget() 改。
- 真转方向的总体做法、选集面板（FullScreenPartSelector 半屏覆盖）、
  比例四档（自动/铺满/适应/拉伸）、v1.0.7 的图片缓存与进度作用域、
  内嵌播放器、首页轮播、历史、登录、搜索一律没动。

### 20.1 构建记录（v1.0.10，2026-12-09）

- Actions run 48194460781（commit 7e42b8a2），9 步全绿一次成功
  （XcodeGen、pod install 装 MobileVLCKit 3.7.5、加密自测、archive、
  verify、打包、上传），无构建失败。
- 交付物 v1.0.10（build 11）：IPA 42,735,453 B，SHA256
  `289219cc19fb0900b0974c004a30dad20c97818caf87abf18910c73198fad253`，
  包名 com.kun5201.animerep，显示名 limi，1.0.10 build 11，
  iOS 16.2+，arm64，未签名；MobileVLCKit.framework 已嵌进包里。
- 独立验包（下载 CI artifact 核对）：Info.plist 的 bundle、显示名 limi、
  版本、build、最低 iOS 全对；bundle 内含 carousel1–4.mp4、
  feedback-qq-group.jpg，无 player.html；二进制含兜底 host
  `bkbfdm.cenmo.fun`、VLCMediaPlayer、OrientationLock、
  hostGlobalOrigin、requestGeometryUpdate、
  setNeedsUpdateOfSupportedInterfaceOrientations、isKeyWindow；无
  workers.dev/limi-auth/cloudflare/WebPlayerView/player.html、
  fullscreenSize、fullscreenCenter、fullscreenRotationDegrees；
  旧 KVO setValue(forKey: "orientation") 已清零；图标仍是白底 AN6
  定稿（与 icon-120 平均差 0.58，四角纯白）；CI 加密自测通过。
  注：`currentWindowSize` 字面量在二进制里搜不到——它是小 static
  func，被编译器内联掉了；key window 取尺寸的逻辑由 isKeyWindow
  字面量 + 代码复核证实。
- 交付卡点（与 v1.0.4–v1.0.9 同）：IPA 42.7MB 超过 GitHub API 能进仓库的
  上限（422），Release 附件也发不出去；IPA 在本地
  dist/animerep.ipa，SHA256 已验，等主助手发下载链接。
- 待真机验证（均未验证，只做了静态核对 + CI）：全屏视频贴满四边、
  左右零黑边（适应模式左右黑边对称且纯黑）；内嵌视频区回到页面顶部
  与占位重合、不再空出 230px；横着拿进全屏画面方向对、翻面跟着翻
  （不再倒过来）；点全屏（锁定开着也行）、横屏有画面、点返回回内嵌
  不断播；详情页下面的点按（剧集方块、简介/评论 tab、反馈/下载/
  收藏/分享）不再被播放器点按区吃掉；选集面板、比例每档、切集、
  弹幕、投屏。

## 21. v1.0.11 比例改在 UIKit 层做（2026-12-09，用户 08:38 贴 diff，附 IMG_7808 真机证据；只做这份 diff）

- 用户证据：IMG_7808，横屏 2576×1184 窗口里画面仍是 16:9 等比、
  左右各约 235px 黑边，即“自动”在横屏没铺满。
- 根因：v1.0.4–v1.0.10 用 libvlc 的 videoCropGeometry 做“铺满”，
  真机上不生效（libvlc 的裁剪字符串在 iOS 画面层不走预期路径）。
- 改法（VLCPlayer.swift）：VLC 永远只做等比适应，渲染进容器里的
  videoHost 子视图；比例全在 UIKit 层做——铺满 = videoHost 按
  max(宽比, 高比) 放大成视频比例的“外接框”居中，超出部分被容器
  clipsToBounds 裁掉；拉伸 = videoHost 先等比再按 x/y 分别缩放满框；
  适应 = videoHost 等于容器居中。applyVideoRatio 开头先把
  videoCropGeometry / videoAspectRatio 都清 nil，不再依赖 VLC 的
  裁剪/比例字符串。
- attachDrawable 签名改成 attachDrawable(_ view:
  VLCDrawableContainerView)，drawable 设给 view.videoHost，并记下
  container（weak）；调用方 VLCDrawableView 传的本就是
  VLCDrawableContainerView，不用改。
- 视频像素尺寸起播后才有、换集换画质会变：0.25 秒轮询里读
  mediaPlayer.videoSize，变了就记下 lastVideoSize 并 applyVideoRatio()
  重排。比例四档语义不变（自动横屏铺满/竖屏适应，铺满裁切盖满，
  适应整部完整，拉伸强制拉满）。
- 待真机验证：自动横屏铺满（左右零黑边）、适应左右黑边对称且纯黑、
  铺满裁切盖满、拉伸满框不变形错位、换集/换画质后比例重排、起播瞬间
  不闪等比再跳铺满。

## 22. v1.0.12 点按层（2026-12-09，用户 08:38 贴 diff；只做这份 diff）

- 用户报：全屏点画面，控制条出不来。
- 根因：VLC 的画面视图是 UIKit 视图，会把点按吃掉（libvlc 的 iOS
  画面层自带点按识别），外层 SwiftUI 的 onTapGesture 收不到。
- 改法（PlayerView.swift + VLCPlayer.swift）：画面层一律不参与点按——
  VLCDrawableView 加 .allowsHitTesting(false)；VLCDrawableContainerView
  与 videoHost 的 isUserInteractionEnabled = false；外层 body 里的
  .contentShape(Rectangle()) + .onTapGesture { handlePlayerTap() } 删掉
  （v1.0.10 的挂法）；在 playerArea 的 ZStack 里、弹幕层之后加一层
  Color.clear.contentShape(Rectangle()).onTapGesture { handlePlayerTap() }，
  盖在画面/弹幕上面、控制层下面——点空白处切换控制条显隐，控制条上
  的按钮在它上面，优先响应。
- 待真机验证：全屏点画面控制条出得来/藏得掉；内嵌点画面同样；控制条
  上的按钮（播放/下一集/弹幕/比例/倍速/清晰度/选集）与选集面板点按
  不受影响；详情页下面的点按（剧集方块、简介/评论 tab、反馈/下载/
  收藏/分享）不再被播放器点按区吃掉（v1.0.10 已修，本版保持）。

## 23. v1.0.13 回后台自动暂停（2026-12-09，用户 08:38 贴 diff；只做这份 diff）

- 用户报：“回后台视频还在播”。
- 改法（VLCPlayer.swift）：init 里注册
  UIApplication.didEnterBackgroundNotification → pauseForBackground()，
  正在播或还在 buffering/opening 都停（mediaPlayer.pause()）；deinit
  里移除 observer。handleStateChange 的 .playing 分支开头：若
  UIApplication.shared.applicationState == .background，立刻
  mediaPlayer.pause() 并 return——进后台时还在缓冲、后台才起播成功也
  停住，不在后台出声。回前台不自动续播，用户点播放再继续。
- 注意：UIBackgroundModes 里的 audio 仍保留（后台音频能力本身不动），
  只是播放器主动在进后台时停住；这是用户要的行为，不是系统限制。
- 待真机验证：上滑回桌面、切 App、锁屏三种回后台都停；回前台不自动
  续播、点播放继续；进后台时正在缓冲的集回前台不自动出声；前台正常
  播放不受影响。

### 23.1 构建记录（v1.0.13，2026-12-09）
- Actions run 48198656320（commit 032ade7c），9 步全绿一次成功
  （XcodeGen、pod install 装 MobileVLCKit 3.7.5、加密自测、archive、
  verify、打包、上传），无构建失败。
- 交付物 v1.0.13（build 12）：IPA 42,735,839 B，SHA256
  `3499bd0bba2c901dea8d8a0b61b84a8b03fe25af845c9bc18a97c992c4155995`，
  包名 com.kun5201.animerep，显示名 limi，1.0.13 build 12，
  iOS 16.2+，arm64，未签名；MobileVLCKit.framework 已嵌进包里。
- 独立验包（下载 CI artifact 核对）：Info.plist 的 bundle、显示名 limi、
  版本、build、最低 iOS 全对；bundle 内含 carousel1–4.mp4、
  feedback-qq-group.jpg，无 player.html；二进制含兜底 host
  `bkbfdm.cenmo.fun`、VLCMediaPlayer、OrientationLock、
  hostGlobalOrigin、requestGeometryUpdate、
  setNeedsUpdateOfSupportedInterfaceOrientations、isKeyWindow、
  videoHost、`UIApplicationDidEnterBackgroundNotification`；无
  workers.dev/limi-auth/cloudflare/WebPlayerView/player.html、
  fullscreenSize、fullscreenCenter、fullscreenRotationDegrees、
  videoCropGeometry / videoAspectRatio 字面量；旧 KVO
  setValue(forKey: "orientation") 已清零（只剩 OrientationLock.swift
  注释里提了一句为什么删掉它，其余 setValue 都是 URLRequest 的
  forHTTPHeaderField）；图标仍是白底 AN6 定稿（CgBI 解码后与
  icon-120 平均差 0.0，四角纯白）；CI 加密自测通过。
  注：`currentWindowSize` 字面量在二进制里搜不到——它是小 static
  func，被编译器内联掉了；key window 取尺寸的逻辑由 isKeyWindow
  字面量 + 代码复核证实（与 v1.0.10 同）。`didEnterBackgroundNotification`
  字面量也搜不到——它是 UIKit 常量
  UIApplicationDidEnterBackgroundNotification 的 Swift 访问器，运行时
  从 UIKit 解析，二进制里该常量出现 2 次，证实 observer 已接上。
- 交付卡点（与 v1.0.4–v1.0.12 同）：IPA 42.7MB 超过 GitHub API 能进仓库的
  上限（422；本次 push_all 也因此失败，改走 targeted push 只推 4 个
  改动文件）；Release 附件也发不出去；IPA 在本地
  dist/animerep.ipa，SHA256 已验，等主助手发下载链接。
- 待真机验证（均未验证，只做了静态核对 + CI）：自动横屏铺满（左右零
  黑边）、适应左右黑边对称且纯黑、铺满裁切盖满、拉伸满框、换集/换画质
  后比例重排；全屏/内嵌点画面控制条出得来藏得掉，控制条按钮与选集面
  板点按不受影响；上滑回桌面/切 App/锁屏三种回后台都停，回前台不自
  动续播、点播放继续；v1.0.10 的待验项仍有效（全屏贴满四边、内嵌回
  到页面顶部、横着拿进全屏方向对、翻面跟着翻、详情页下面的点按不被
  吃掉、选集面板、比例每档、切集、弹幕、投屏）。

## 24. v1.0.14 全屏返回键跟控制条一起藏（2026-12-09，用户 09:05 截图问“返回键为什么是常驻的”→ 选“跟控制条一起藏”；只做这一处）

- 背景：控制条 3.5 秒无操作自动藏，v1.0.5 时返回键在自动隐藏的顶栏
  里、藏掉就点不到，所以 v1.0.7 起改成单独一层常驻在最上边（12-08
  定的播放形态里确认过）。用户 09:05 发全屏截图问为什么常驻，解释
  后选了“跟控制条一起藏”，即改回跟原版一样：返回键进自动隐藏的顶
  栏，控制条藏它就藏，点画面叫出控制条时它跟着出来。
- 改法（只改 PlayerView.swift）：删掉 playerArea 里常驻返回键那整
  段覆盖层（`if isFullscreen` 的 VStack/HStack，含注释）；返回键放
  进 landscapeControls 顶栏 HStack 的最左端，样式沿用原来的
  44×44 chevron.left（20pt semibold 白色、黑 0.45 圆底、plain 按
  钮、点 onClose?()），左边是它，接着是标题，再是投屏/分享/更多。
  它在 `if barsVisible, !locked` 里面，随控制条一起显隐；锁屏态时
  它也不显示，只留锁图标 + “已锁定 · 点按解锁”。
- 用户 09:07 又补两条（只针对返回键）：①不要液态玻璃效果——去掉黑
  0.45 半透明圆底，不加任何 glassEffect / glass 修饰、不用半透明
  圆底，只留白色 chevron 本身，顶栏后面的黑色渐变罩保证可读，跟原
  版一样；②缩小——frame 从 44×44 缩到 34×34，chevron 字号从 20pt
  缩到 17pt，比顶栏其他按钮小一圈，点按区跟着 frame 走、不额外扩
  大。用户看了效果图说还是太大，09:11 再改小一档：frame 缩到
  28×28，chevron 缩到 13pt（比 15pt 的标题字还略小，明显比顶栏里
  其他 44×34、18pt 图标的按钮小），无玻璃圆底不变。
- 用户 09:15 再提：返回键再小一点，跟标题“吞噬星空”一样大。实测
  标题 15pt 字、字形高约 16px（图里 y 26–42），箭头改到约 12pt、
  跟标题字形同高（跟字形的实际高度同高，不是跟 15pt 的 em 同高），
  垂直中心仍与标题字形中心对齐；按钮 frame 保持约 28pt 不变（只
  改箭头本身的大小，点按区不动）。无玻璃圆底不变。
- 新增：全屏左右滑动屏幕控制进度（用户 09:14 新提，09:15 定动手
  改，一起进 v1.0.14）。只做全屏，内嵌不动（内嵌是详情页，滑动留
  给页面滚动）。做法（PlayerView.swift）：v1.0.12 的 Color.clear
  点按层上加 DragGesture(minimumDistance: 10)，与 onTapGesture 共
  存——轻点仍切换控制条显隐，滑动 10pt 以上才算拖动；只认横向
  （|dx| > |dy| 才算 seek），竖向滑动不做任何事（不做亮度/音量）。
  换算：横向划满一屏 = 整个视频时长（按比例，短视频不会一下划过
  头）；拖动中只更新居中悬浮提示（目标时间 + 变化量，如 +00:15
  04:26 / 23:09），不 seek，松手才 player.seek(to:) 到目标时间。
  约束：只在已起播（hasStarted）且 duration > 0 时生效；锁屏态不
  响应；拖动时 barsVisible = true 并重置 3.5 秒藏条计时；进度条
  SeekSlider、选集面板、控制条按钮在点按层上面，优先响应，不受影
  响。用现成的 player.seek(to:) 与 progress 的 currentTime /
  duration，没新造 seek 接口。
- 图标换新（用户 2026-12-09 09:23 发图，定换成这张，一起进
  v1.0.14）：深底（近黑深蓝紫）+ 白色细体 limi + 两个 i 上粉色圆
  点；白底彩色涂鸦 AN6 版（2026-12-08 14:15 定稿）作废。以用户发
  的 1024×1024 图为源，LANCZOS 重生成 AppIcon.appiconset 全套
  13 个尺寸（20/29/40/58/60/76/80/87/120/152/167/180/1024），
  Contents.json 不动；源图备份在 icon-drafts/limi-dark-v1014.jpg
  （附 limi-dark-v1014.txt 注明）。Info.plist 图标配置不变。其他地方的玻璃
  效果（锁图标、投屏/分享/更多、弹幕 pill、选集面板等）全部保留，
  一点没动。
- 用户 09:12 再提：返回键要跟标题“吞噬星空”平行、垂直居中对齐。
  核对结果（未改代码）：顶栏 HStack(spacing: 4) 未指定 alignment，
  默认就是垂直居中；28×28 按钮里箭头默认居中，15pt 标题的字形中
  心也在行高中央，两者中心都在 HStack 中线上、同一水平线。旧圆盘
  比标题字形中心低约 21px，是因为常驻层和顶栏是两个独立 stack、
  top padding 不同（12 vs 8）且高度不同（44 vs 约 19）、各自顶对
  齐；现在同一 HStack 里，不存在这个错位。frame 不会把箭头顶偏。
- 顶栏 leading padding 从 `max(54, safeAreaInsets.leading + 42)`
  （给常驻键留的位置）改回 `max(10, safeAreaInsets.leading)`，与底
  栏按钮行一致；trailing / top 不动。注释同步改掉（顶栏“返回键不
  在这里……”与 playerArea 常驻说明都删了）。
- 没动：3.5 秒自动藏条的计时逻辑（barsVisible + resetHideBarsTimer）、
  v1.0.12 的 Color.clear 点按层（handlePlayerTap）、锁屏逻辑、选集
  面板、比例四档、v1.0.11 的 UIKit 层比例、v1.0.13 回后台暂停、内嵌
  播放器、其他所有界面。点返回仍回内嵌不断播（onClose 行为不变）。
- 待真机验证：3.5 秒后返回键跟控制条一起藏掉、画面上只剩视频；点
  画面返回键跟着出来；锁屏态只留锁图标；点返回回内嵌不断播；顶栏
  左侧（返回键 + 标题）与底栏左右对齐；返回键箭头与标题字形同高
  且垂直中心对齐；全屏横滑快进/快退有时间提示、松手才跳，轻点仍
  切换控制条、竖滑无反应、锁屏态不响应滑动。

### 24.1 构建记录（v1.0.14，2026-12-09）
- Actions run 48204670202（commit 8d018b4f），9 步全绿一次成功
  （XcodeGen、pod install 装 MobileVLCKit 3.7.5、加密自测、archive、
  verify、打包、上传），无构建失败。注：中途用户三次追加要求（返
  回键 28×28/13pt → 12pt 与标题同高 → 图标换新），旧 commit 的
  run（fdee889d、7321be2c、cd8dc54b、1b42c98）全部作废，只用最新
  commit 8d018b4f 的 run 验包。
- 交付物 v1.0.14（build 13）：IPA 41,994,013 B，SHA256
  `429ec9f093977ef0cb1926cb3431e36976ccfb23857294c960ae69e3d41e7ea2`，
  包名 com.kun5201.animerep，显示名 limi，1.0.14 build 13，
  iOS 16.2+，arm64，未签名；MobileVLCKit.framework 已嵌进包里。
  比 v1.0.13 小 741,826 B——新深底图标是平色大面积，比彩色涂鸦
  AN6 压得小。
- 独立验包（下载 CI artifact 核对）：Info.plist 的 bundle、显示名 limi、
  版本、build、最低 iOS 全对；bundle 内含 carousel1–4.mp4、
  feedback-qq-group.jpg，无 player.html；二进制含兜底 host
  `bkbfdm.cenmo.fun`、VLCMediaPlayer、OrientationLock、
  hostGlobalOrigin、requestGeometryUpdate、videoHost、seekPreview、
  DragGesture；无 workers.dev/limi-auth/cloudflare/WebPlayerView/
  player.html、fullscreenSize、fullscreenCenter、videoCropGeometry /
  videoAspectRatio 字面量；旧 KVO setValue(forKey: "orientation")
  已清零。图标已验：CgBI 解码包里的 AppIcon60x60@2x.png（120×120，
  CgBI 的 IDAT 是 raw deflate、无 zlib 头），四角深底 (14,12,23) /
  (25,15,39)，粉点 28 像素、白字 140 像素，与新 icon-120 平均差
  0.0（像素级一致），与旧 AN6 白底平均差 189.37（完全不同）；
  CI 加密自测通过。
- 交付卡点（与 v1.0.4–v1.0.13 同）：IPA 42MB 超过 GitHub API 能进仓库的
  上限（422）；Release 附件也发不出去；IPA 在本地
  dist/animerep.ipa，SHA256 已验。另注意：/tmp 只有 512MB tmpfs，
  本次解包中途报磁盘满，改到 workspace 下的 verify-tmp 解包验完
  已删。
- 用户 2026-12-09 09:27 定长期交付规则（另一聊天）：以后新做的软
  件、更新了的软件，全部走全能签源链接（kun-5201/kun-appstore），
  不再单独发 IPA；做完传 Drive + 改 appstore.json 更新源，只告诉
  用户更新了、去全能签刷新源就能下。09:28 又定：源里只显示最新版，
  更新时原地替换条目，不保留旧版、不列历史版本。v1.0.14 出包后源
  要同步换图标、版本号、下载链接和大小（源里还是 v1.0.13 + AN6
  白底图标）。
- 待真机验证（均未验证，只做了静态核对 + CI）：3.5 秒后返回键跟控制
  条一起藏掉、画面上只剩视频；点画面返回键跟着出来；锁屏态只留锁
  图标；点返回回内嵌不断播；顶栏左侧（返回键 + 标题）与底栏左右对
  齐；返回键箭头与标题字形同高且垂直中心对齐；全屏横滑快进/快退有
  时间提示、松手才跳，轻点仍切换控制条、竖滑无反应、锁屏态不响应
  滑动；新深底图标在桌面上显示正常。
