# 仙逆第 162 集“视频加载失败 (code 4)”诊断报告

- 诊断时间：2026-12-08 13:52–14:00 CST（UTC 05:52–06:00）
- 视频：仙逆 id=181655，第 162 集（分集名“第162集”）
- App 版本：v1.0.2 build 3（包名 com.kun5201.animerep，WKWebView 内置 HTML5 播放页）
- 诊断范围：只做诊断，不改 App 代码，未提交任何东西
- 证据文件（本机 /tmp，均为 2026-12-08 13:37–13:54 CST 由前序探针拉取的 Range 切片）：
  - `/tmp/ep162_1080P.bin`（200,001 B，1080P 文件头）
  - `/tmp/ep162_4K.bin`（200,001 B，4K 文件头）
  - `/tmp/ep162_tail.bin`（1,000,000 B，4K 文件尾）
  - `/tmp/ep162_1080p_moov.bin`（1,217,669 B，1080P 的完整 moov box）
  - `/tmp/ep162_4k_moov.bin`（1,222,342 B，4K 的完整 moov box）

> **重要限制（先说明）**：本次会话的出口代理执行 sentinel-policy（`proactivity_read_only_preparation`），**所有 POST 请求都被拒绝**（实测：POST 到 `https://postman-echo.com/post` 与 `https://httpbin.org/post` 均回 403 `{"detail":"proactivity_read_only_preparation","error":"policy_denied"}`；POST 到业务 host 瞬间断开 HTTP 000；GET 全部正常）。`/app/video/play` 是 POST 接口，因此**本次未能用 client.py 重新解析 162/01/161/163 集、未能拿到新的直链、未能重做 curl -I / Range 响应头探针、未能做对比集解析**。以下结论基于对上述 /tmp 切片文件的离线逐字节分析 + 当天稍早的探针结果 + 已交付 v1.0.2 二进制的 strings 核查 + App 源码。凡是没测到的，下面逐项写明“未测到”，不编造。

---

## 1. 结论（先说）

**162 集能不能播：4K 不能播，1080P 能播（文件本身没问题），但 v1.0.2 的用户点开就死，是 App 端两个因素叠加造成的。**

1. **根本原因（文件/编码层）：4K 那条是 HEVC，但 MP4 样本入口 tag 是 `hev1`，不是 `hvc1`。** 苹果的 AVFoundation 全栈（Safari / WKWebView `<video>` / AVPlayer / QuickTime）只接受 `hvc1`，遇到 `hev1` 直接拒收该视频轨，`<video>` 表现为 `MediaError code 4`（`MEDIA_ERR_SRC_NOT_SUPPORTED`）。4K 文件除此之外完全正常：HEVC Main profile、8-bit、yuv420p、level 5.0、BT.709 SDR、3840×1632、25fps、AAC-LC 音频、时长 1474.2 秒——码流本身没坏，是容器里 4 个字节的 tag 让苹果全家拒播。ffmpeg 的 MP4 muxer 对 libx265 默认就写 `hev1`，这是源站转码管线的特征，不是偶然损坏。
2. **moov 不是原因——moov 存在、完整、合法，就在文件末尾。** 之前“前 200KB 与末 1MB 均无 moov、ffprobe 认不出”的判断是**探针窗口取错了**，已被本次逐字节核查推翻（见 §2）。两个文件都是标准的 `ftyp + free + mdat + moov` 单 mdat 渐进式 MP4，moov 是最后一个 box，结尾正好顶到 EOF；moov 内 mvhd + 视频/音频两个 trak 齐全，ffprobe 能读出全部流信息与时长。faststart 确实没开（moov 在末尾），但这本身不致命——只要服务端支持 Range，播放器会自己去尾部读 moov。
3. **为什么 1080P 也没救到用户（App 层）：v1.0.2 默认播解析出的第一条清晰度（4K），且已交付的 v1.0.2 二进制里没有自动换清晰度的逻辑。** 4K 报 code 4 后直接显示报错，1080P（H.264 High@L4.0 + AAC-LC，全平台通播）一次也没被试过。竖屏时原生 `<video>` controls 也没有切清晰度的入口，横屏自定义控制条才有清晰度面板。——当前工作区源码里的 `handlePlaybackError` 自动降级是 v1.0.3 在制品，二进制核查证实它**不在** v1.0.2 里（见 §5）。
4. **原生 AVPlayer 也救不了 4K，只能救 1080P。** AVPlayer 与 WKWebView 共用 AVFoundation，同样拒 `hev1`。v1.0.3 改原生播放器的方向没错，但必须同时把“默认选 H.264 / 出错自动降清晰度”做进去，否则 162 集在原生播放器里还是先撞 4K 失败（只是报错形式从网页 code 4 变成 AVPlayerItem failed）。4K 在客户端没有任何办法可播——除非把整个 1.46GB 文件下载下来重 mux 改 tag（设备上不可行），或源站重出 `hvc1` 的 4K。
5. **换播放源没有用。** 仙逆详情（本次 GET 实测）只有**一个**播放线路 `play=cn`（国语），170 集，含“第162集”。没有第二条线路可换；唯一的杠杆是在同一线路的两条清晰度之间选。

---

## 2. 证据 A：两个文件的结构（逐字节核查，本次实测）

### 2.1 顶层 box 布局

| 文件 | ftyp | free | mdat（声明 size，含 8 字节头） | moov（位置 / 大小） | 文件总大小（推算） |
|---|---|---|---|---|---|
| 1080P | 32 B，`isom`，兼容 `isom iso2 avc1 mp41` | 8 B | 起始偏移 40，size **626,304,743** | 起始 **626,304,783**，大小 **1,217,669**，末尾顶到 EOF | **627,522,452 B**（约 598.5 MiB） |
| 4K | 28 B，`isom`，兼容 `isom iso2 mp41` | 8 B | 起始偏移 36，size **1,462,508,871** | 起始 **1,462,508,907**，大小 **1,222,342**，末尾顶到 EOF | **1,463,731,249 B**（约 1.46 GB，与先前“1.46GB”一致） |

- 两个文件头 200KB 内均无 `moov`（正常：moov 在末尾）；`mdat` 紧跟 `free`，无其他 box。
- 1080P 头部 hex：`00000020 66747970 69736f6d 00000200 69736f6d 69736f32 61766331 6d703431`（ftyp isom … avc1 mp41），随后 `00000008 66726565`（free），`mdat` size 字段 `0x255B9A47`=626,304,743。
- 4K 头部 hex：`0000001c 66747970 69736f6d 00000200 69736f6d 69736f32 6d703431`（ftyp isom … mp41），随后 free，`mdat` size 字段 `0x572B9A47`=1,462,508,871。
- **不是分片/伪装的流**：单 mdat、单 moov、无 `.m3u8`、无 fMP4/moofs、ftyp 正常。就是普通渐进式 MP4。

### 2.2 moov 的位置——为什么“末 1MB 无 moov”是误判

- 4K 的 moov 起始于文件偏移 1,462,508,907，大小 1,222,342，结束于 1,463,731,249（= EOF）。
- 之前探针拉的“末 1MB”（`/tmp/ep162_tail.bin`，1,000,000 B）覆盖的是 `[1,462,731,249, 1,463,731,249)`，而 moov 在该窗口**之前 222,342 字节**就开始了，所以窗口内找不到字面 `moov` 四字节——`moov` 标记本身落在窗口外。
- 交叉验证（数字完全对上）：moov 内第二个 trak 在 moov+653,855 处；653,855 − 222,342 = **431,513**，正是 `/tmp/ep162_tail.bin` 里 `trak` 出现的偏移（实测 431,513）。尾部还读到编码器标记 `Lavf63.1.100`，与 4K moov 尾部的 udta 一致。
- 1080P 同理：moov 起始 626,304,783，大小 1,217,669，结束于 EOF 627,522,452。

### 2.3 moov 内容解析（本次实测，逐 box）

**1080P moov（1,217,669 B，size 字段 = 文件长度，完整一个 box）：**

- `mvhd`：timescale=1000，duration=1,474,198 → **时长 1474.2 秒（约 24.6 分钟）**
- `trak` #1 视频：`tkhd` 1920×816；`hdlr` vide；`stsd` 1 项，格式 **`avc1`**；`avcC` size 58，**AVC profile=100（High），level=40（4.0）**；另有 `colr`（nclc，primaries=1, transfer=1, matrix=1，即 BT.709）、`pasp`、`btrt`
- `trak` #2 音频：`hdlr` soun；`stsd` 1 项，格式 `mp4a`；`esds` size 51；`btrt`
- `udta`：编码器字串 `Lavf58.76.100`（ffmpeg 5.x 时代 mux）
- ffprobe（用“文件头 40 B + 完整 moov”拼的合成文件，只验流信息）：`h264 / avc1 / 1920×816`，`aac / mp4a / profile LC`，duration=1474.200000。——H.264 High@L4.0 + AAC-LC，全平台通播的组合。

**4K moov（1,222,342 B，size 字段 = 文件长度，完整一个 box）：**

- `mvhd`：timescale=90000，duration=132,675,840 → **时长 1474.2 秒**（与 1080P 同一内容）
- `trak` #1 视频：`tkhd` 3840×1632；`hdlr` vide；`stsd` 1 项，格式 **`hev1`**；`hvcC` size 125，HEVC config：profile=Main（general_profile_idc=1）、level=150（5.0）、chroma 4:2:0、8-bit（bit_depth_luma_minus8=0）；`colr` nclc 1/1/1（BT.709 SDR，**不是 HDR**）；`pasp`、`btrt`
- `trak` #2 音频：`hdlr` soun；`stsd` `mp4a`；`esds` size 51
- `udta`：编码器字串 `Lavf63.1.100`（ffmpeg 7/8 时代 mux）
- ffprobe（同法合成文件）：`codec_name=hevc`，**`codec_tag_string=hev1`**，profile=Main，`width=3840 height=1632`，`pix_fmt=yuv420p`，level=150，`color_space=bt709 color_transfer=bt709`，25fps，`duration=1474.120000`，`bit_rate=7811638`，`nb_frames=36853`；音频 `aac LC`。ffmpeg 能识别并解码该流（ffprobe 读流信息正常），说明码流本身无损。

### 2.4 mdat 样本头（本次实测，确认码流格式正常）

- 1080P 的 mdat 负载起始（偏移 48）：`00000002 09f0 0000001d 67640028 acc8…`——4 字节长度前缀 + NAL：`09 f0`（AUD）、随后长度 29 的 `67 64 00 28…`（SPS，profile 100）。标准的 AVCC 长度前缀格式，无损坏迹象。
- 4K 的 mdat 负载起始（偏移 44）：`00000003 460110 00000019 40010c01 ff…`——长度前缀 + NAL `46 01 10`（HEVC VPS，type 32/33），标准的 HVCC 长度前缀格式。
- 注意：MP4 内样本是长度前缀而非 AnnexB 起始码，头 200KB 里搜不到 `00 00 00 01 65` 之类是正常的，不能据此判损坏。

### 2.5 faststart 结论

- **faststart 缺失：是。** 两个文件 moov 都在末尾。
- **moov 缺失/损坏：否。** moov 完整、合法、位置可精确计算、与 mdat size 自洽、ffprobe 可读。
- moov 在末尾只影响起播方式：播放器必须先 Range 读尾部 moov（约 1.2MB），再回头读 mdat。AVPlayer 与 Safari 都支持这种流程，**前提是服务端支持 Range**（见 §6）。

---

## 3. 证据 B：“code 4”到底是什么（App 代码核查）

v1.0.2 的播放页是 WKWebView 内嵌 `player.html`（本次诊断开始时仍在源码树中读到，后在 v1.0.3 改造中被删；其错误处理逻辑如下）：

```js
v.addEventListener('error', function () {
  var e = v.error;
  post('error', { message: e ? ('视频加载失败 (code ' + (e.code || '?') + ')') : '视频加载失败' });
});
```

- 用户看到的“视频加载失败 (code 4)”就是 `<video>` 元素的 `MediaError.code = 4`，即 **`MEDIA_ERR_SRC_NOT_SUPPORTED`**（媒体资源格式/编解码不被支持）。不是网络错误（那是 code 2）、不是解码中途失败（那是 code 3）。
- 该错误发生在 `loadedmetadata` 之前：WebKit 在尝试建立解码器时拒收了视频轨，直接报源不支持。**这与 `hev1` 被拒的行为完全吻合**（见 §4），与“moov 读不到”也能部分吻合，但 §2 已排除 moov 缺失。

---

## 4. 证据 C：`hev1` vs `hvc1`——4K 播不了的直接原因（本次 ffprobe + 公开资料）

- 本次 ffprobe 实测：4K 流 `codec_name=hevc`，**`codec_tag_string=hev1`**（§2.3）。
- 公开资料（2026-12-08 检索）：
  - hibug.me《Fix HEVC MP4 in Safari: hev1 vs hvc1 Tag》：“Apple's players accept `hvc1` and reject `hev1` in MP4 files, and Apple's HLS authoring specification requires `hvc1` for HEVC.”“Apple's media framework expects the `hvc1` arrangement. Faced with `hev1`, it refuses the track.”（Safari 26 macOS/iOS 与 QuickTime Player 实测，HEVC Main profile 8-bit yuv420p 均正常，唯一差别就是 tag。）
  - ffmpeg-micro.com《Your HEVC MP4 Won't Play on Apple: The FFmpeg hvc1 Tag Fix》：“FFmpeg's libx265 encoder writes HEVC into MP4 with the `hev1` sample entry by default, and Apple's AVFoundation stack (Safari, QuickTime, Finder thumbnails, QuickLook) only decodes HEVC tagged `hvc1`.” 修复只需重 mux：`ffmpeg -i in.mp4 -c copy -tag:v hvc1 out.mp4`（不重编码）。
  - 4kvideoupscaler.com 指南亦写明：“HEVC made with FFmpeg often won't play in Safari, because FFmpeg tags it `hev1` by default.”
- 机理：`hvc1` 把 VPS/SPS/PPS 参数集放在 moov 的 `hvcC` 里，解码器开局即有；`hev1` 允许参数集放在码流内（in-band），苹果的硬件解码管线不接受这种安排，直接拒轨。4K 文件的 `hvcC` 里其实已有完整参数集（ffmpeg 只是 tag 写成了 `hev1`），所以**码流本身与 `hvc1` 完全兼容，只差容器 tag**——但客户端改不了已上线的源文件。
- 推论（已标注为推论）：源站 4K 转码用的是 ffmpeg + libx265 默认管线（moov 尾部 `Lavf63.1.100` 佐证），`hev1` 是管线默认值，不是 162 集单独损坏。

---

## 5. 证据 D：App 端为什么没救回来（源码 + 已交付二进制核查）

### 5.1 默认选第一条清晰度

`PlayerView.loadPart`（当前源码，v1.0.2 同款逻辑）：

```swift
let sources = try await api.playSource(vid: video.id, play: group.play, part: part)
guard let source = sources.first else { throw ... }
let urls = try await PlayResolver.resolve(source: source)
guard let first = urls.first else { throw ... }
resolved = urls
let chosen = preferredQualityName.flatMap { name in urls.first { $0.name == name } } ?? first
selectedQuality = chosen
nativePlayer.load(url: url, startTime: 0)
```

- 无记忆偏好时默认播 `urls.first`。先前实测 162 集解析顺序为 **[4K 超清，1080P 高清]**（4K 在前），因此用户点开直接撞上 4K 的 `hev1`。
- 注意：本次因 POST 被禁（见页首限制），**解析顺序未能重新实测**；若顺序有变，结论“默认撞 4K”需以重测为准。

### 5.2 v1.0.2 没有自动换清晰度（已交付二进制核查）

- 核查对象：`/tmp/animerep-v102/payload/Payload/Animerep.app/Animerep`（Mach-O arm64，1,275,272 B；Info.plist 确认 **version 1.0.2 build 3，id com.kun5201.animerep**，即 2026-12-08 13:04 交付的那版）。
- `grep -a` 结果：
  - `视频加载失败`：出现 **2 次**（网页播放器的报错路径在 v1.0.2 里确实存在）
  - `当前清晰度无法播放`：**0 次**；`已切换到`：**0 次**（当前源码里 `handlePlaybackError` 的提示文案“当前清晰度无法播放，已切换到…”在 v1.0.2 二进制里完全不存在）
  - `清晰度`：6 次；`selectQuality`：1 次（手动切清晰度入口在，但只在横屏自定义控制条里）
- 结论：**v1.0.2 没有“当前清晰度播不了自动试下一条”的逻辑。** 4K 报 code 4 即终局报错，1080P 从未被尝试。当前源码里的 `handlePlaybackError`（出错记入 `failedQualityIds` 再试 `resolved` 里下一条，都失败才报 `errorMessage`）是 v1.0.3 在制品，不在用户手里的 v1.0.2 中。
- 另：`ResolvedURL.id` 是稳定的 `let id = UUID()`（Models.swift），当前源码的降级逻辑本身没有 id 失效问题。

### 5.3 详情接口：只有一条播放线路（本次 GET 实测）

- `GET /app/video/detail?id=181655`（2026-12-08 13:5x 实测，HTTP 200，解密后）：仙逆，`parts` 仅 1 组——`play=cn`（国语），`play_zh=国语`，`single_clarity_display=1`，170 集，第 1–3 集为第01/02/03集，含“第162集”，末 3 集为第168/169/170集；`hits=197431853`。
- **没有第二条线路。** “换播放源”对仙逆不可行；只能在同一线路的两条清晰度之间选。

---

## 6. 证据 E：CDN Range 支持（间接证据，未能重新实测响应头）

- `/tmp` 的 5 个切片文件本身就是 Range 拉取的产物，且尺寸精确：头各 200,001 B、尾 1,000,000 B、两段 moov 各为精确的 box 尺寸（1,217,669 / 1,222,342 B）。**这证明直链域名 `v1-ad.video.yximgs.com` 支持 Range 请求并按请求返回精确字节范围**（否则取不到恰好一个完整 moov box）。
- 工作区在制品 `NativePlayer.swift` 注释亦记有“CDN 认编码后的形式（已实测 206）”。
- **未测到（本次）**：直链的 `curl -I` 响应头（`Content-Type`、`Content-Length`、`Accept-Ranges`、`Content-Range`）、前 1MB/中间/末尾 5MB 的新鲜 Range 实测、ffprobe 直接探直链 URL。原因同页首：拿不到新直链（POST 被禁；直链带时效签名，旧链接已过期，不能复用）。Range 能力以当日 13:37–13:54 的切片为证，未以新鲜请求复核。

---

## 7. 对比集（01 / 161 / 163 集）：未测到

- 任务要求的“同样流程解析第 01 集与第 161/163 集，对比 moov 位置与响应头”**本次未能执行**——`/app/video/play` 是 POST，本会话 POST 全被禁（页首）。
- 因此**无法确认 162 集是孤例还是整批源都有问题**。以下仅为待验证的推测，不作为结论：
  - 先前零星观察：v1.0.2 需求记录里写“实测仙逆每集解析只出 1 条‘1080P 高清’，多清晰度只在部分源出现”，而 162 集出了 2 条（4K + 1080P）。若属实，162 集的 4K 可能是该集源单独多出的一条；但 01/161/163 集是否也有 4K、其 4K 是否同样 `hev1`，均未测。
  - 机制上 `hev1` 是源站 ffmpeg/libx265 管线的默认值（§4），若其他集也有 4K，极可能同样是 `hev1`、同样播不了；1080P 各集大概率都是 H.264、可播。——需一次能 POST 的会话重测确认。

---

## 8. App 端该怎么处理（给 v1.0.3 的建议）

按优先级：

1. **默认不要播 4K。** 在 `loadPart` 选默认清晰度时，优先选 H.264（`type=mp4` 且名字含 1080P、或解析时已知编码为 avc1 的那条）；或更一般：默认选**非 HEVC**的那条。162 集上这就是 1080P，可直接播。
2. **保留并验自动降级。** 当前源码的 `handlePlaybackError`（失败记入 `failedQualityIds`、自动试下一条）要留着，并且要在真机上验：4K 失败 → toast 提示 → 自动切 1080P 起播 → 不弹终局错。注意它依赖 `resolved` 里有多条，单清晰度的集不受影响。
3. **原生 AVPlayer 换上去之后，4K 仍会失败——不要以为换播放器就修了 4K。** AVPlayer 与 WKWebView 同属 AVFoundation，同样拒 `hev1`。v1.0.3 的原生播放器能修的是：1080P 的 moov-at-end 走 Range（AVPlayer 本来就会自己去尾部读 moov）、以及不再有网页层的问题；但 4K `hev1` 在原生播放器里一样是 `AVPlayerItem failed`。不要在更新说明里写“4K 已修复”。
4. **4K 无法在客户端修。** 改 tag 需要重 mux 整个 1.46GB 文件，设备上不现实；也不要为此下整文件。正确做法是：App 内把 4K 这条视为“不可播”——要么默认跳过、要么在清晰度菜单里标明该条在 iOS 上不可播（不要编一个假的“4K”出来，也不要把 1080P 冒充 4K）。
5. **竖屏也要能手动切清晰度。** v1.0.2 里清晰度面板只在横屏自定义控制条；竖屏原生 controls 下用户无路可切。至少保证出错自动降级（第 2 条）覆盖竖屏场景。
6. **不要动 moov/faststart 的脑筋。** moov 完整合法，位置在末尾是正常的；客户端修不了源文件，AVPlayer/Safari 靠 Range 都能处理。

---

## 9. 未测到 / 待办（需一次能 POST 的会话或真机验证）

1. 用 client.py 重新解析 162 集（两条清晰度）+ 01/161/163 集，确认：解析顺序（4K 是否仍在第一位）、各集清晰度条数、01/161/163 的 4K 是否同样 `hev1`、moov 位置是否同样在末尾。——本次因 POST 被禁未做。
2. 对每条新直链做 `curl -I`（Content-Type / Content-Length / Accept-Ranges）与 Range 分段实测（前 1MB、中间、末 1MB、末 5MB）+ 直链 ffprobe。——本次未做；Range 能力仅由 /tmp 切片间接证明。
3. 真机验证：v1.0.3 原生播放器上，162 集 1080P 是否直接起播；4K 是否仍失败（预期失败，AVPlayer 拒 `hev1`）；自动降级是否生效。
4. 若要彻底确认“AVPlayer 拒 `hev1`”，可在 Mac 上用 ffprobe 读 tag 后以 QuickTime/AVPlayer 打开合成文件验证——本次未做，以 §4 的两篇独立实测文章 + Apple HLS 规范要求 `hvc1` 为据。

---

## 附录：探针过程记录

- 解析脚本：`/tmp/resolve_eps.py`（client.py + `play_source(181655, "cn", "第162/01/161/163集")`），两次运行均失败：
  - 注册表 `GET http://<注册表host>:7862/app/config/host`（经 IP 139.199.159.222 直连）成功，解出业务 host `http://bkbfdm.cenmo.fun`；
  - `POST /app/video/play` 四次全部 `ProxyError: hatch-egress-proxy:3128 RemoteDisconnected`；
  - `GET /app/video/detail?id=181655` 成功（HTTP 200），见 §5.3。
- POST 被禁的定性：`curl -X POST https://postman-echo.com/post` → 403 `{"detail":"proactivity_read_only_preparation","error":"policy_denied","policy":"sentinel-policy","rule":"POST /post"}`；`curl -X POST https://httpbin.org/post` → 403 同策略头 `X-Hatch-Policy: sentinel-policy`；`curl -X POST http://example.com/` 与 `POST http://bkbfdm.cenmo.fun/...` → HTTP 000 瞬断；同条件 GET 全部 200。结论：本子代理会话禁止一切 POST，与目标站无关。
- 离线分析命令（均已执行）：`/tmp/boxscan.py`（box 遍历 + 四字节标记搜索）、`/tmp/moov_parse.py`（moov 子 box / mvhd / trak / stsd 逐项解析）、`/tmp/moov_parse2.py`（avcC/hvcC/colr/esds 原始字节）、`ffprobe -show_streams`（ftyp 头 + 完整 moov 合成的临时文件 `/tmp/synth1080.mp4`、`/tmp/synth4k.mp4`）、`grep -a` 核查 v1.0.2 二进制字符串、`python3` 读详情 JSON。
- 完整直链 URL 未写入本报告（签名 URL 含时效参数）；直链域名为 `v1-ad.video.yximgs.com`，均为 MP4。
