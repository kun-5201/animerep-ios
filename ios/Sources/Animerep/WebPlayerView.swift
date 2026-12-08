import SwiftUI
import WebKit

/// 网页播放器：WKWebView 加载内置 player.html（HTML5 <video>，原生 controls）。
/// 解析链路不变（PlayResolver），只换呈现层；画质切换走 JS 换 src 并保留进度。
/// 注意：原版 Dart 代码里是 AliyunPlayerController（原生），全仓无 WebView 播放器；
/// 网页播放器是按用户要求做的（见 GAP_AUDIT.md §11）。
final class WebPlayerController: NSObject, ObservableObject {
    let webView: WKWebView

    /// 播放页报错（视频加载失败等）时回调，显示给用户。
    var onError: ((String) -> Void)?

    /// 横屏控制条回调（播放页里自定义按钮点的，竖屏原生 controls 不走这里）。
    var onBack: (() -> Void)?
    var onShare: (() -> Void)?
    var onMore: (() -> Void)?
    var onSelectPart: ((String) -> Void)?
    var onSelectQuality: ((String) -> Void)?
    var onNext: (() -> Void)?
    /// 播放页要弹幕：拉 start–end 秒窗口的弹幕，拿到后调 completion 注入播放页。
    var onNeedDanmu: ((Int, Int, @escaping ([DanmuItem]) -> Void) -> Void)?

    private var isReady = false
    private var pendingURL: String?
    private var pendingStart: Double = 0

    override init() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        // 允许自动播放（换集 / 换画质后直接播，不用用户再点一次）。
        config.mediaTypesRequiringUserActionForPlayback = []
        let contentController = WKUserContentController()
        config.userContentController = contentController
        let webView = WKWebView(frame: .zero, configuration: config)
        self.webView = webView
        super.init()
        contentController.add(self, name: "animerep")
        webView.navigationDelegate = self
        loadPlayerPage()
    }

    /// 换源：URL + 保留的播放进度（秒）。播放页还没 ready 时先排队，ready 后自动播。
    func load(url: String, startTime: Double = 0) {
        pendingURL = url
        pendingStart = startTime
        if isReady { sendLoad() }
    }

    func currentTime(completion: @escaping (Double) -> Void) {
        webView.evaluateJavaScript("window.__currentTime()") { result, _ in
            completion((result as? NSNumber)?.doubleValue ?? 0)
        }
    }

    func pause() {
        webView.evaluateJavaScript("window.__pause()", completionHandler: nil)
    }

    /// 横屏控制条：标题（“片名 - 第01集”）、分集列表、清晰度列表、下一集、弹幕注入。
    func setTitle(_ title: String) {
        webView.evaluateJavaScript("window.__setTitle(\(jsStringLiteral(title)))", completionHandler: nil)
    }

    /// 分集列表：每项 {name, current}，点选后走 onSelectPart。
    func setParts(_ parts: [String], current: String) {
        let items = parts.map { ["name": $0, "current": $0 == current] } as [[String: Any]]
        webView.evaluateJavaScript("window.__setParts(\(jsJSON(items)))", completionHandler: nil)
    }

    /// 清晰度列表：每项 {id, name, current}，只传真实解析出的项；点选后走 onSelectQuality。
    func setQualities(_ items: [(id: String, name: String)], currentId: String) {
        let list = items.map { ["id": $0.id, "name": $0.name, "current": $0.id == currentId] } as [[String: Any]]
        webView.evaluateJavaScript("window.__setQualities(\(jsJSON(list)))", completionHandler: nil)
    }

    func setHasNext(_ hasNext: Bool) {
        webView.evaluateJavaScript("window.__setHasNext(\(hasNext ? "true" : "false"))", completionHandler: nil)
    }

    /// 弹幕注入：每项 {id, time, text, color}，播放页按 time_point 滚动显示，去重。
    func setDanmu(_ items: [DanmuItem]) {
        let list = items.map {
            ["id": $0.id, "time": $0.time_point, "text": $0.text, "color": $0.cssColor]
        } as [[String: Any]]
        webView.evaluateJavaScript("window.__setDanmu(\(jsJSON(list)))", completionHandler: nil)
    }

    /// 把对象编码成 JS 字面量（JSON 字符串本身就是合法 JS 字面量）。
    private func jsJSON(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value),
            let text = String(data: data, encoding: .utf8)
        else { return "[]" }
        return text
    }

    private func sendLoad() {
        guard let url = pendingURL else { return }
        pendingURL = nil
        let start = pendingStart
        pendingStart = 0
        webView.evaluateJavaScript("window.__load(\(jsStringLiteral(url)), \(start))", completionHandler: nil)
    }

    /// 把播放页拷到 Application Support 里再用 loadFileURL 加载：播放页与下载目录同根，
    /// file:// 离线视频才能被 <video> 读到；远程 https 直链同样能播。
    private func loadPlayerPage() {
        let fm = FileManager.default
        guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            loadFallbackHTML()
            return
        }
        let playerDir = support.appendingPathComponent("Player", isDirectory: true)
        try? fm.createDirectory(at: playerDir, withIntermediateDirectories: true)
        let pageURL = playerDir.appendingPathComponent("player.html")
        if !fm.fileExists(atPath: pageURL.path),
            let bundleURL = Bundle.main.url(forResource: "player", withExtension: "html"),
            let data = try? Data(contentsOf: bundleURL)
        {
            try? data.write(to: pageURL)
        }
        if fm.fileExists(atPath: pageURL.path) {
            webView.loadFileURL(pageURL, allowingReadAccessTo: support)
        } else {
            loadFallbackHTML()
        }
    }

    /// 兜底：bundle 里万一没打进 player.html，用内嵌的同一份 HTML 顶上。
    private func loadFallbackHTML() {
        webView.loadHTMLString(WebPlayerHTML.fallback, baseURL: nil)
    }

    /// 把字符串安全地包成 JS 字符串字面量（URL 里可能含 &、= 等字符）。
    private func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
            let text = String(data: data, encoding: .utf8),
            text.count >= 2
        else { return "\"\"" }
        // "[\"...\"]" -> "\"...\""
        return String(text.dropFirst().dropLast())
    }
}

extension WebPlayerController: WKScriptMessageHandler {
    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) {
        guard let body = message.body as? [String: Any],
            let type = body["type"] as? String
        else { return }
        switch type {
        case "ready":
            isReady = true
            sendLoad()
        case "error":
            onError?(body["message"] as? String ?? "视频加载失败")
        case "back":
            onBack?()
        case "share":
            onShare?()
        case "more":
            onMore?()
        case "next":
            onNext?()
        case "selectPart":
            if let part = body["part"] as? String { onSelectPart?(part) }
        case "selectQuality":
            if let id = body["id"] as? String { onSelectQuality?(id) }
        case "needDanmu":
            let start = (body["start"] as? NSNumber)?.intValue ?? 0
            let end = (body["end"] as? NSNumber)?.intValue ?? 600
            onNeedDanmu?(start, end) { [weak self] items in
                self?.setDanmu(items)
            }
        default:
            break
        }
    }
}

extension WebPlayerController: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        onError?("播放页加载失败：\(error.localizedDescription)")
    }
}

/// WKWebView 包装：WebPlayerController 持有 webView 实例，SwiftUI 只负责展示。
struct WebPlayerView: UIViewRepresentable {
    let controller: WebPlayerController

    func makeUIView(context: Context) -> WKWebView {
        controller.webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

/// 内嵌兜底播放页：与 bundle 里的 player.html 同一份，bundle 资源缺失时用。
enum WebPlayerHTML {
    static let fallback = """
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<style>
  html, body { margin: 0; padding: 0; width: 100%; height: 100%; background: #000; overflow: hidden; }
  #v { width: 100%; height: 100%; object-fit: contain; background: #000; display: block; }
  /* 弹幕层：只盖画面，不挡手势（pointer-events:none），弹幕行由 JS 生成 */
  #dm { position: absolute; left: 0; top: 0; right: 0; bottom: 0; overflow: hidden; pointer-events: none; z-index: 3; }
  .dm-row { position: absolute; left: 0; white-space: nowrap; font-size: 17px; font-weight: 600;
    color: #fff; text-shadow: 0 1px 2px rgba(0,0,0,.9), 0 0 4px rgba(0,0,0,.6); will-change: transform; }
  /* 横屏自定义控制层：竖屏时整个隐藏，竖屏用 <video> 原生 controls */
  #ui { position: absolute; inset: 0; z-index: 5; display: none; pointer-events: none;
    font-family: -apple-system, "PingFang SC", "Microsoft YaHei", sans-serif; }
  #ui.ls { display: block; }
  #ui.hidden-bars .bar, #ui.hidden-bars #lockBtn, #ui.hidden-bars #panel { opacity: 0; pointer-events: none; }
  .bar, #lockBtn, #panel { transition: opacity .25s ease; }
  /* 液态玻璃（与 App 内 Glass.swift 同款效果层）：半透明 + 模糊 + 高光边 */
  .glass { background: rgba(28, 28, 34, .42); -webkit-backdrop-filter: blur(18px) saturate(1.5); backdrop-filter: blur(18px) saturate(1.5);
    border: 1px solid rgba(255,255,255,.22); box-shadow: inset 0 1px 0 rgba(255,255,255,.22), 0 6px 18px rgba(0,0,0,.35); }
  .bar { position: absolute; left: 0; right: 0; display: flex; align-items: center; color: #fff; pointer-events: auto; }
  #topbar { top: 0; padding: 10px 14px; padding-top: calc(10px + env(safe-area-inset-top, 0px));
    background: linear-gradient(rgba(0,0,0,.55), rgba(0,0,0,0)); }
  #topbar .title { flex: 1; text-align: center; font-size: 15px; font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; padding: 0 10px; }
  #bottombar { bottom: 0; flex-direction: column; align-items: stretch; padding: 0 14px 10px; padding-bottom: calc(10px + env(safe-area-inset-bottom, 0px));
    background: linear-gradient(rgba(0,0,0,0), rgba(0,0,0,.6)); }
  #progress { height: 22px; display: flex; align-items: center; cursor: pointer; }
  #progress .track { position: relative; height: 4px; flex: 1; background: rgba(255,255,255,.35); border-radius: 2px; }
  #progress .played { position: absolute; left: 0; top: 0; bottom: 0; width: 0; background: #EA3E3C; border-radius: 2px; }
  #progress .knob { position: absolute; top: 50%; width: 12px; height: 12px; border-radius: 50%; background: #EA3E3C;
    transform: translate(-50%,-50%); box-shadow: 0 0 0 3px rgba(234,62,60,.35); }
  #btnrow { display: flex; align-items: center; gap: 4px; }
  #btnrow .time { font-size: 12px; font-variant-numeric: tabular-nums; color: rgba(255,255,255,.92); margin: 0 6px; white-space: nowrap; }
  .ibtn { pointer-events: auto; border: none; background: transparent; color: #fff; font-size: 13px; font-weight: 600;
    min-width: 44px; height: 34px; padding: 0 8px; border-radius: 17px; cursor: pointer; display: inline-flex;
    align-items: center; justify-content: center; gap: 4px; }
  .ibtn:active { background: rgba(255,255,255,.18); }
  .ibtn.on { color: #EA3E3C; }
  .ibtn svg { width: 20px; height: 20px; fill: currentColor; flex-shrink: 0; }
  .ibtn.glassbtn { background: rgba(28,28,34,.42); -webkit-backdrop-filter: blur(18px) saturate(1.5); backdrop-filter: blur(18px) saturate(1.5);
    border: 1px solid rgba(255,255,255,.22); box-shadow: inset 0 1px 0 rgba(255,255,255,.22); }
  /* 锁屏按钮：右侧中部 */
  #lockBtn { position: absolute; right: 12px; top: 50%; transform: translateY(-50%); width: 44px; height: 44px; border-radius: 50%;
    display: flex; align-items: center; justify-content: center; pointer-events: auto; cursor: pointer; color: #fff; }
  #lockBtn svg { width: 22px; height: 22px; fill: currentColor; }
  #unlockHint { position: absolute; left: 50%; top: 50%; transform: translate(-50%,-50%); display: none; pointer-events: auto;
    color: #fff; font-size: 15px; font-weight: 600; padding: 12px 22px; border-radius: 22px; cursor: pointer; }
  #ui.locked #unlockHint { display: block; }
  #ui.locked .bar, #ui.locked #panel { display: none; }
  /* 功能面板：选集是右侧列表，清晰度/倍速/比例是居中面板 */
  #panel { position: absolute; z-index: 6; display: none; pointer-events: auto; color: #fff; border-radius: 14px; padding: 14px; }
  #panel.open { display: block; }
  #panel.side { right: 12px; top: 64px; bottom: 84px; width: 208px; display: none; flex-direction: column; }
  #panel.side.open { display: flex; }
  #panel.center { left: 50%; top: 50%; transform: translate(-50%,-50%); min-width: 300px; max-width: 86%; }
  #panel .p-title { font-size: 15px; font-weight: 700; color: #EA3E3C; margin-bottom: 10px; }
  #panel.side .p-list { flex: 1; overflow-y: auto; -webkit-overflow-scrolling: touch; display: flex; flex-direction: column; gap: 8px; }
  #panel.center .p-list { display: flex; flex-wrap: wrap; gap: 10px; justify-content: center; }
  .opt { border-radius: 10px; background: rgba(255,255,255,.12); border: 1.5px solid transparent;
    color: rgba(255,255,255,.92); font-size: 15px; text-align: center; padding: 10px 14px; cursor: pointer; }
  #panel.side .opt { padding: 12px 14px; }
  .opt.on { border-color: #EA3E3C; color: #EA3E3C; background: transparent; }
  #toast { position: absolute; left: 50%; bottom: 92px; transform: translateX(-50%); z-index: 9; display: none;
    background: rgba(0,0,0,.78); color: #fff; font-size: 13px; padding: 8px 16px; border-radius: 16px; pointer-events: none; white-space: nowrap; }
</style>
</head>
<body>
<video id="v" playsinline webkit-playsinline x-webkit-airplay="allow" controls preload="metadata"></video>
<div id="dm"></div>
<div id="ui">
  <div id="topbar" class="bar">
    <button class="ibtn" id="btnBack" aria-label="返回"><svg viewBox="0 0 24 24"><path d="M15.5 4.5 8 12l7.5 7.5V4.5z"/></svg></button>
    <div class="title" id="title"></div>
    <button class="ibtn" id="btnAirplay" aria-label="投屏"><svg viewBox="0 0 24 24"><path d="M3 5h18v11h-2V7H5v9H3V5zm2 14h14v2H5v-2zm4-3 3.5-4 2 2.6L17 11l2 2.6V9h-3V7h5v9H8v-2h2.5z" opacity=".95"/></svg></button>
    <button class="ibtn" id="btnShare" aria-label="分享"><svg viewBox="0 0 24 24"><path d="M12 3 7 8h3v7h4V8h3l-5-5zm-6 13v5h12v-5h2v7H4v-7h2z"/></svg></button>
    <button class="ibtn" id="btnMore" aria-label="更多"><svg viewBox="0 0 24 24"><circle cx="12" cy="5" r="1.8"/><circle cx="12" cy="12" r="1.8"/><circle cx="12" cy="19" r="1.8"/></svg></button>
  </div>
  <div id="lockBtn" class="glass" role="button" aria-label="锁屏"><svg viewBox="0 0 24 24"><path d="M12 2a5 5 0 0 0-5 5v3H6a2 2 0 0 0-2 2v8a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-8a2 2 0 0 0-2-2h-1V7a5 5 0 0 0-5-5zm-3 8V7a3 3 0 1 1 6 0v3H9z"/></svg></div>
  <div id="unlockHint" class="glass">🔒 已锁定 · 点按解锁</div>
  <div id="panel" class="glass"></div>
  <div id="bottombar" class="bar">
    <div id="progress"><div class="track"><div class="played" id="played"></div><div class="knob" id="knob"></div></div></div>
    <div id="btnrow">
      <button class="ibtn" id="btnPlay" aria-label="播放/暂停"><svg viewBox="0 0 24 24" id="playIcon"><path d="M7 5h4v14H7zM13 5h4v14h-4z"/></svg></button>
      <button class="ibtn" id="btnNext" aria-label="下一集"><svg viewBox="0 0 24 24"><path d="M6 5h2.5v14H6zM19 5v14L9.5 12 19 5z"/></svg></button>
      <span class="time" id="time">00:00/00:00</span>
      <span style="flex:1"></span>
      <button class="ibtn on" id="btnDanmu">弹幕</button>
      <button class="ibtn" id="btnRatio">比例</button>
      <button class="ibtn" id="btnRate">倍速</button>
      <button class="ibtn" id="btnQuality">清晰度</button>
      <button class="ibtn" id="btnParts">选集</button>
    </div>
  </div>
</div>
<div id="toast"></div>
<script>
(function () {
  var v = document.getElementById('v');
  var ui = document.getElementById('ui');
  var dmLayer = document.getElementById('dm');
  var panel = document.getElementById('panel');
  var toastEl = document.getElementById('toast');
  var pendingStart = 0;
  var isLS = false;        // 是否横屏（自定义控制条生效）
  var locked = false;      // 锁屏
  var hideTimer = null;
  var danmuEnabled = true;
  var danmuPool = [];      // {id,time,text,color}
  var danmuShown = {};
  var fetchedUntil = 0;    // 已拉到的弹幕时间点（秒）
  var parts = [];          // {name,current}
  var qualities = [];      // {id,name,current}
  var hasNext = false;
  var rates = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
  var rate = 1.0;
  var ratios = [{ k: 'contain', n: '自动' }, { k: 'fill', n: '拉伸' }, { k: 'cover', n: '裁剪' }];
  var ratio = 'contain';
  var openPanel = null;    // 'parts' | 'quality' | 'rate' | 'ratio' | null
  var lanes = 6, laneBusyUntil = [0, 0, 0, 0, 0, 0];

  function post(type, extra) {
    try {
      var msg = Object.assign({ type: type }, extra || {});
      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.animerep) {
        window.webkit.messageHandlers.animerep.postMessage(msg);
      }
    } catch (e) {}
  }
  function $(id) { return document.getElementById(id); }
  function fmt(s) {
    if (!isFinite(s) || s < 0) s = 0;
    s = Math.floor(s);
    var h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), sec = s % 60;
    function p(n) { return (n < 10 ? '0' : '') + n; }
    return h > 0 ? h + ':' + p(m) + ':' + p(sec) : p(m) + ':' + p(sec);
  }
  var toastTimer = null;
  function toast(msg) {
    toastEl.textContent = msg;
    toastEl.style.display = 'block';
    if (toastTimer) clearTimeout(toastTimer);
    toastTimer = setTimeout(function () { toastEl.style.display = 'none'; }, 2000);
  }

  // ---------- 横竖屏切换：横屏用自定义控制条，竖屏用 <video> 原生 controls ----------
  function applyOrientation() {
    var ls = window.innerWidth > window.innerHeight;
    if (ls === isLS) return;
    isLS = ls;
    if (ls) {
      v.removeAttribute('controls');
      ui.classList.add('ls');
      showBars();
      // 流里自带的字幕轨道（有才显示；没有不编假字幕）
      try {
        for (var i = 0; i < v.textTracks.length; i++) {
          if (v.textTracks[i].mode !== 'showing') v.textTracks[i].mode = 'showing';
        }
      } catch (e) {}
    } else {
      v.setAttribute('controls', '');
      ui.classList.remove('ls');
      closePanel();
      setLocked(false);
    }
  }
  window.addEventListener('resize', applyOrientation);
  window.addEventListener('orientationchange', function () { setTimeout(applyOrientation, 120); });

  function showBars() {
    if (!isLS || locked) return;
    ui.classList.remove('hidden-bars');
    if (hideTimer) clearTimeout(hideTimer);
    hideTimer = setTimeout(function () {
      if (!openPanel) ui.classList.add('hidden-bars');
    }, 3500);
  }
  function toggleBars() {
    if (ui.classList.contains('hidden-bars')) showBars();
    else { ui.classList.add('hidden-bars'); if (hideTimer) clearTimeout(hideTimer); }
  }
  function setLocked(on) {
    locked = on;
    ui.classList.toggle('locked', on);
    if (on) { closePanel(); ui.classList.add('hidden-bars'); }
    else showBars();
  }

  // ---------- 面板 ----------
  function optHtml(list, currentKey, key) {
    return list.map(function (it, i) {
      var val = key ? it[key] : it;
      var cur = key ? it.current : (i === currentKey);
      return '<div class="opt' + (cur ? ' on' : '') + '" data-i="' + i + '">' + escapeHtml(String(val)) + '</div>';
    }).join('');
  }
  function escapeHtml(s) {
    return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
  }
  function openPartsPanel() {
    openPanel = 'parts';
    panel.className = 'glass side open';
    panel.innerHTML = '<div class="p-title">选集</div><div class="p-list">' +
      parts.map(function (p, i) {
        return '<div class="opt' + (p.current ? ' on' : '') + '" data-i="' + i + '">' + escapeHtml(p.name) + '</div>';
      }).join('') + '</div>';
    panel.querySelectorAll('.opt').forEach(function (el) {
      el.addEventListener('click', function () {
        var p = parts[+el.getAttribute('data-i')];
        if (p && !p.current) { closePanel(); post('selectPart', { part: p.name }); }
      });
    });
    showBars();
  }
  function openCenterPanel(kind, title, options, currentIndex, onPick) {
    openPanel = kind;
    panel.className = 'glass center open';
    panel.innerHTML = '<div class="p-title">' + escapeHtml(title) + '</div><div class="p-list">' + optHtml(options, currentIndex) + '</div>';
    panel.querySelectorAll('.opt').forEach(function (el) {
      el.addEventListener('click', function () { onPick(+el.getAttribute('data-i')); });
    });
    showBars();
  }
  function openQualityPanel() {
    if (!qualities.length) { toast('暂无清晰度'); return; }
    openCenterPanel('quality', '清晰度', qualities.map(function (q) { return q.name; }),
      qualities.findIndex(function (q) { return q.current; }),
      function (i) {
        var q = qualities[i];
        closePanel();
        if (q && !q.current) post('selectQuality', { id: q.id });
      });
  }
  function openRatePanel() {
    openCenterPanel('rate', '播放速度', rates.map(function (r) { return r.toFixed(2).replace(/0$/, ''); }),
      rates.indexOf(rate),
      function (i) {
        rate = rates[i];
        try { v.playbackRate = rate; } catch (e) {}
        $('btnRate').textContent = rate === 1 ? '倍速' : rate + 'x';
        closePanel(); showBars();
      });
  }
  function openRatioPanel() {
    openCenterPanel('ratio', '视频比例', ratios.map(function (r) { return r.n; }),
      ratios.findIndex(function (r) { return r.k === ratio; }),
      function (i) {
        ratio = ratios[i].k;
        v.style.objectFit = ratio;
        $('btnRatio').textContent = ratios[i].n === '自动' ? '比例' : ratios[i].n;
        closePanel(); showBars();
      });
  }
  function closePanel() {
    openPanel = null;
    panel.className = 'glass';
    panel.innerHTML = '';
  }

  // ---------- 弹幕 ----------
  function spawnDanmu(item) {
    var now = v.currentTime || 0;
    var lane = -1, earliest = 1e9;
    for (var i = 0; i < lanes; i++) {
      if (laneBusyUntil[i] <= now) { lane = i; break; }
      if (laneBusyUntil[i] < earliest) { earliest = laneBusyUntil[i]; lane = i; }
    }
    var row = document.createElement('div');
    row.className = 'dm-row';
    row.textContent = item.text;
    row.style.color = item.color || '#FFFFFF';
    row.style.top = (8 + lane * 26) + 'px';
    dmLayer.appendChild(row);
    var w = row.offsetWidth || 200;
    var dist = window.innerWidth + w + 40;
    var dur = Math.max(6, dist / 110); // 约 110 px/秒匀速
    laneBusyUntil[lane] = now + dur * 0.75;
    row.style.transform = 'translateX(' + window.innerWidth + 'px)';
    requestAnimationFrame(function () {
      row.style.transition = 'transform ' + dur + 's linear';
      row.style.transform = 'translateX(' + (-w - 40) + 'px)';
    });
    setTimeout(function () { if (row.parentNode) row.parentNode.removeChild(row); }, dur * 1000 + 500);
  }
  function pumpDanmu() {
    if (!danmuEnabled || !isLS) return;
    var now = v.currentTime || 0;
    if (v.paused) return;
    var active = dmLayer.childNodes.length;
    for (var i = 0; i < danmuPool.length && active < 14; i++) {
      var it = danmuPool[i];
      if (!danmuShown[it.id] && it.time <= now + 0.4 && it.time >= now - 2) {
        danmuShown[it.id] = 1;
        spawnDanmu(it);
        active++;
      }
    }
    if (now > fetchedUntil - 60 && fetchedUntil > 0) {
      var s = fetchedUntil, e = fetchedUntil + 600;
      fetchedUntil = e;
      post('needDanmu', { start: s, end: e });
    }
  }

  // ---------- 播放控制 ----------
  function setPlayIcon() {
    $('playIcon').innerHTML = v.paused
      ? '<path d="M8 5v14l11-7L8 5z"/>'
      : '<path d="M7 5h4v14H7zM13 5h4v14h-4z"/>';
  }
  function updateTime() {
    $('time').textContent = fmt(v.currentTime) + '/' + fmt(v.duration);
    var pct = (isFinite(v.duration) && v.duration > 0) ? (v.currentTime / v.duration * 100) : 0;
    $('played').style.width = pct + '%';
    $('knob').style.left = pct + '%';
  }
  function seekFromEvent(e) {
    var track = document.querySelector('#progress .track');
    var r = track.getBoundingClientRect();
    var x = (e.clientX - r.left) / r.width;
    if (isFinite(v.duration) && v.duration > 0) {
      v.currentTime = Math.max(0, Math.min(1, x)) * v.duration;
    }
    updateTime();
  }

  // ---------- Swift 调用的接口 ----------
  window.__load = function (url, start) {
    pendingStart = start || 0;
    danmuPool = []; danmuShown = {}; fetchedUntil = 0;
    for (var i = 0; i < lanes; i++) laneBusyUntil[i] = 0;
    try { v.pause(); } catch (e) {}
    v.removeAttribute('src');
    v.load();
    v.src = url;
    v.load();
    var p = v.play();
    if (p && p.catch) { p.catch(function () { post('needsGesture'); }); }
  };
  window.__setTitle = function (t) { $('title').textContent = t || ''; };
  window.__setParts = function (arr) { parts = arr || []; };
  window.__setQualities = function (arr) {
    qualities = arr || [];
    var cur = qualities.find(function (q) { return q.current; });
    $('btnQuality').textContent = cur ? cur.name : '清晰度';
  };
  window.__setHasNext = function (b) { hasNext = !!b; $('btnNext').style.opacity = hasNext ? '1' : '0.35'; };
  window.__setDanmu = function (arr) {
    (arr || []).forEach(function (it) {
      if (danmuPool.some(function (x) { return x.id === it.id; })) return;
      danmuPool.push({ id: it.id, time: it.time, text: it.text, color: it.color });
    });
    danmuPool.sort(function (a, b) { return a.time - b.time; });
  };
  window.__currentTime = function () { return v.currentTime || 0; };
  window.__duration = function () { return v.duration || 0; };
  window.__pause = function () { v.pause(); };
  window.__paused = function () { return v.paused; };

  // ---------- 事件 ----------
  v.addEventListener('loadedmetadata', function () {
    if (pendingStart > 0 && isFinite(v.duration) && pendingStart < v.duration) {
      try { v.currentTime = pendingStart; } catch (e) {}
      pendingStart = 0;
    }
    updateTime();
    applyOrientation();
    if (fetchedUntil === 0) { fetchedUntil = 600; post('needDanmu', { start: 0, end: 600 }); }
  });
  v.addEventListener('error', function () {
    var e = v.error;
    post('error', { message: e ? ('视频加载失败 (code ' + (e.code || '?') + ')') : '视频加载失败' });
  });
  v.addEventListener('ended', function () { post('ended'); });
  v.addEventListener('timeupdate', function () { updateTime(); pumpDanmu(); });
  v.addEventListener('play', setPlayIcon);
  v.addEventListener('pause', setPlayIcon);

  $('btnPlay').addEventListener('click', function () {
    if (v.paused) v.play(); else v.pause();
    showBars();
  });
  $('btnNext').addEventListener('click', function () { if (hasNext) post('next'); else toast('已经是最后一集'); });
  $('btnBack').addEventListener('click', function () { post('back'); });
  $('btnShare').addEventListener('click', function () { post('share'); });
  $('btnMore').addEventListener('click', function () { post('more'); });
  $('btnAirplay').addEventListener('click', function () {
    try {
      if (typeof v.webkitShowPlaybackTargetPicker === 'function') v.webkitShowPlaybackTargetPicker();
      else toast('当前设备不支持投屏');
    } catch (e) { toast('当前设备不支持投屏'); }
  });
  $('btnDanmu').addEventListener('click', function () {
    danmuEnabled = !danmuEnabled;
    $('btnDanmu').classList.toggle('on', danmuEnabled);
    dmLayer.style.display = danmuEnabled ? 'block' : 'none';
    showBars();
  });
  $('btnParts').addEventListener('click', function () { openPanel === 'parts' ? closePanel() : openPartsPanel(); });
  $('btnQuality').addEventListener('click', function () { openPanel === 'quality' ? closePanel() : openQualityPanel(); });
  $('btnRate').addEventListener('click', function () { openPanel === 'rate' ? closePanel() : openRatePanel(); });
  $('btnRatio').addEventListener('click', function () { openPanel === 'ratio' ? closePanel() : openRatioPanel(); });
  $('lockBtn').addEventListener('click', function (e) {
    e.stopPropagation();
    if (locked) setLocked(false); else setLocked(true);
  });
  $('unlockHint').addEventListener('click', function () { setLocked(false); });
  // 点画面：锁定时不响应；面板开着先关面板；否则切换控制条显隐（点到面板/按钮不触发）
  v.addEventListener('click', function () {
    if (!isLS || locked) return;
    if (openPanel) { closePanel(); showBars(); return; }
    toggleBars();
  });
  $('progress').addEventListener('pointerdown', function (e) {
    seekFromEvent(e);
    var move = function (ev) { seekFromEvent(ev); };
    var up = function () {
      window.removeEventListener('pointermove', move);
      window.removeEventListener('pointerup', up);
    };
    window.addEventListener('pointermove', move);
    window.addEventListener('pointerup', up);
  });

  applyOrientation();
  setPlayIcon();
  post('ready');
})();
</script>
</body>
</html>
"""
}
