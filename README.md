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

v1.0.1。App 内不写构建日期、构建号与 commit。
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
