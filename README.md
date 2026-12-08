# 动漫共和国 Animerep

animerep.com 的非官方第三方 iOS 客户端（SwiftUI 原生 App，未签名 IPA 供侧载）。

## 功能

- 首页：轮播图、频道分类、视频列表分页
- 搜索：按番名搜索
- 详情：简介、分集（多播放源）
- 播放：原生 AVPlayer，mp4 / hls；播放全程免登录
- 邮箱登录：登录后请求带 X-Token，token 存 Keychain
- 注册：图形验证码 + 短信/邮箱验证码三步注册，成功后自动登录
- 观看历史：登录后上报到服务端（可同步）；未登录只记本机
- 液态玻璃：iOS 26+ 玻璃效果，低版本退化为毛玻璃

## 版本

v1.0.4。App 内不写构建日期、构建号与 commit。App 名 limi（显示名，bundle id 不变）。
- v1.0.4：分集播放改走 VLC（MobileVLCKit，CocoaPods）——横屏铺满全屏（AVPlayerLayer 在 VStack 里拿不到尺寸、横屏只占屏宽 31%）、4K hev1 能播（ffmpeg 软解）；“自动”比例横屏铺满、竖屏等比，手动拉伸/裁剪照旧；画中画缺失（VLCKit 3.7.4 无 PiP API）。推荐页按接口全部 8 个频道各建分区、每个都有常驻“查看更多”；首页加原版搜索框（点按切搜索 tab 并聚焦、红按钮进全部视频）；历史记录点按进详情页、默认选中那一集并从 time_point 续播；搜索页按原版重做（热门搜索按 hits 取前 6 + 本机搜索历史 chips）。见 GAP_AUDIT.md §14。
- v1.0.3：原生 AVPlayer 播放器（WKWebView 播放路径已删）；仙逆 162 集默认优先 H.264、播不了自动降清晰度（4K 是 HEVC hev1，AVFoundation 拒收，见 GAP_AUDIT.md §13）；首页默认“推荐”频道、推荐·日漫/推荐·国漫分区、“查看更多”常驻在右、上滑常驻 limi 顶栏；轮播视频点按进正常播放器、能返回；App 图标与显示名改 limi。
- v1.0.1：注册表不可达时用内置兜底 host（`http://bkbfdm.cenmo.fun`），不再弹“无法获取服务器地址”；注册表尝试改并发、总预算约 8 秒。见 GAP_AUDIT.md §7。

## 接口

接口协议见 `~/workspace/animerep-api/API_DART.md`（本仓库不含该文件）；
Python 参考实现见同一目录的 `client.py`。
真实业务 host 由注册表动态下发，请求带鉴权头，响应经 RSA+AES 解密；
播放解析复现原 App 的 Lua 解析脚本逻辑。

## 构建

GitHub Actions（`.github/workflows/build-unsigned-ipa.yml`，macos-26-intel，
XcodeGen + xcodebuild archive，未签名 IPA，供全能签等侧载安装）。

## 注意

- 登录与服务端历史没有真账号可测，代码按反编译接口写成，需用户账号真机验证，
  见 GAP_AUDIT.md。
- 收藏、评论、弹幕、VIP 等登录态功能 v1.0.0 未做，见 GAP_AUDIT.md。
