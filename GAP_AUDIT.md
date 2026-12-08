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
- v1.0.0 不做：收藏、评论、弹幕、VIP 购买、任务签到、消息盒子、反馈。见 §6。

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

## 6. v1.0.0 未做

- 收藏（`/app/collect`）、评论（`/app/vod_comment/*`）、弹幕（`/app/danmu`）、
  VIP（`/app/vip_price/list|buy`、`/app/vip_ticket/exchange`）、任务签到（`/app/task*`）、
  消息盒子（`/app/messagebox*`）、反馈（`/app/feedbacks/create`）、金币视频
  （`/app/video/gold|buy`）。这些接口在反编译清单里存在，但 v1.0.0 不做，
  以免在没账号实测的情况下编造行为。
- 频道内按类型/年份/地区筛选：频道接口返回了 types/years/areas，但列表接口是否接受
  这些筛选参数未实测，v1.0.0 只做频道切换，不做筛选。
- 下载：原站下载页指向 APK，与 iOS App 无关，不做。
