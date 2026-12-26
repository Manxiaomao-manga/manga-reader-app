import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:http/http.dart' as http;
import 'update_checker.dart';

// Domain failover list (in priority order). If the primary domain becomes
// unreachable (DNS block, DDoS, outage), the app automatically retries the
// same page on the next domain instead of leaving the user stuck on a
// browser error page — all 3 domains serve the identical site.
const _domains = ['go-now.uk', 'come100.com', 'manxiaomao.com'];

// ── 线路选择（2.3.0）──────────────────────────────────────────────
// 线路1 = manga.go-now.uk（Cloudflare），线路2 = cn.manxiaomao.com（腾讯云香港，
// 中国大陆读者通常快很多）。App 打开后在背景各测 2 次 /__ping，另一条快超过
// _lineGapMs 就经由 /api/line_switch.php 交接登录后切过去，并记住选择，下次直接用。
// 线路2 连不上时自动退回线路1。每 30 分钟最多重测一次（随页面载入触发）。
const _cnLineHost = 'cn.manxiaomao.com';
const _lineGapMs = 100;
const _appUaTag = 'MangaXiaomaoApp/2.3.1';
String? _savedLineHost;
// 2.3.1：最后一次成功打开的网站（离线章节存在那个网站的浏览器缓存里，离线书架要回到同一个网站才看得到）
String? _savedOkHost;

Future<File> _okHostFile() async =>
    File('${(await getApplicationSupportDirectory()).path}/last_ok_host.txt');

Future<String?> _readOkHost() async {
  try {
    final f = await _okHostFile();
    if (await f.exists()) {
      final v = (await f.readAsString()).trim().toLowerCase();
      if (v == _cnLineHost || _domains.any((d) => v == 'manga.$d')) return v;
    }
  } catch (_) {}
  return null;
}

Future<void> _writeOkHost(String h) async {
  try {
    await (await _okHostFile()).writeAsString(h);
  } catch (_) {}
}

Future<File> _lineFile() async =>
    File('${(await getApplicationSupportDirectory()).path}/line_host.txt');

Future<String?> _readLineHost() async {
  try {
    final f = await _lineFile();
    if (await f.exists()) {
      final v = (await f.readAsString()).trim();
      if (v == _cnLineHost) return v;
    }
  } catch (_) {}
  return null;
}

Future<void> _writeLineHost(String? h) async {
  try {
    await (await _lineFile()).writeAsString(h ?? '');
  } catch (_) {}
}

// 同一个连线测 2 次取较快的（第 2 次已省掉建立连线的时间，比较接近实际翻页速度）
Future<int?> _pingMs(String host) async {
  final client = http.Client();
  int? best;
  try {
    for (var i = 0; i < 2; i++) {
      final sw = Stopwatch()..start();
      try {
        final r = await client.get(
          Uri.parse('https://$host/__ping?t=${DateTime.now().millisecondsSinceEpoch}'),
          headers: const {'User-Agent': _appUaTag},
        ).timeout(const Duration(seconds: 4));
        if (r.statusCode == 204 || r.statusCode == 200) {
          final ms = sw.elapsedMilliseconds;
          if (best == null || ms < best) best = ms;
        }
      } catch (_) {}
    }
  } finally {
    client.close();
  }
  return best;
}

const _tabPaths = [
  _TabDef(Icons.home_rounded, '首页', '/'),
  _TabDef(Icons.category_rounded, '分类', '/category.php'),
  _TabDef(Icons.collections_bookmark_rounded, '书架', '/user/library.php'),
  _TabDef(Icons.person_rounded, '我的', '/user/settings.php'),
];

class _TabDef {
  const _TabDef(this.icon, this.label, this.path);
  final IconData icon;
  final String label;
  final String path;
}

// Reader page URL shape: /manga/{slug}/{chapter} (two path segments).
// Detail page is /manga/{slug} (one segment) — used to tell them apart.
final _readerPathRe = RegExp(r'^/manga/[^/]+/[^/]+/?$');

// Injected at page start: spoof PWA standalone, hide login/register + footer
// (redundant in-app: bottom nav has 我的 tab; footer is unnecessary chrome),
// and pad body for the bottom nav bar only on non-reader pages.
const _initJs = r'''
(function() {
  // Spoof matchMedia so offline download UI shows in App
  var _om = window.matchMedia ? window.matchMedia.bind(window) : null;
  window.matchMedia = function(q) {
    if (q === '(display-mode: standalone)') {
      return { matches: true, media: q, onchange: null,
        addListener: function(){}, removeListener: function(){},
        addEventListener: function(){}, removeEventListener: function(){},
        dispatchEvent: function(){ return false; } };
    }
    return _om ? _om(q) : { matches: false };
  };
  document.addEventListener('DOMContentLoaded', function() {
    var isReader = /^\/manga\/[^\/]+\/[^\/]+\/?$/.test(location.pathname);
    var isHome = location.pathname === '/' || location.pathname === '/index.php';
    var s = document.createElement('style');
    // Scoped to .site-header so in-page links (e.g. login.php's own
    // "没有账号？注册" link) aren't affected — only the top nav bar buttons.
    s.textContent =
      '.site-header a[href="/user/login.php"],' +
      '.site-header a[href="/user/register.php"],' +
      '.site-footer{display:none!important}' +
      (isReader ? '' : 'body{padding-bottom:72px!important}') +
      (isHome ? '' : '.site-header{display:none!important}');
    document.head.appendChild(s);

    var isStore = /^\/user\/store\.php$/.test(location.pathname);
    var isVip = /^\/user\/vip\.php$/.test(location.pathname);
    var isTopup = /^\/user\/topup\.php$/.test(location.pathname);
    if (isStore) {
      var ticketLayout = document.createElement('style');
      ticketLayout.textContent =
        '#panel-tickets .amount-grid{grid-template-columns:repeat(2,minmax(0,1fr))!important}' +
        '.app-plan-badge{position:absolute;top:-.75rem;left:50%;transform:translateX(-50%);background:#e9655a;color:#fff;border-radius:999px;padding:.2rem .7rem;font-size:.68rem;font-weight:700;white-space:nowrap}' +
        '.app-plan-orig{font-size:.68rem;color:var(--muted);text-decoration:line-through;margin-top:.25rem}' +
        '.app-plan-per{font-size:.68rem;color:var(--muted);margin-top:.25rem}';
      document.head.appendChild(ticketLayout);

      // The combined store page used by the APK previously showed only the
      // monthly price. Match the full VIP plan presentation used on vip.php.
      document.querySelectorAll('#panel-vip .plan-card').forEach(function(card) {
        var input = document.getElementById(card.getAttribute('for'));
        var price = input ? Number(input.getAttribute('data-price') || 0) : 0;
        var months = Number(card.getAttribute('data-months') || 1);
        var orig = Number(card.getAttribute('data-orig-price') || 0);
        if (orig > price && !card.querySelector('.app-plan-badge')) {
          var badge = document.createElement('div');
          badge.className = 'app-plan-badge';
          badge.textContent = '限时特惠';
          card.insertBefore(badge, card.firstChild);
          var old = document.createElement('div');
          old.className = 'app-plan-orig';
          old.textContent = '原价¥' + Math.round(orig);
          var per = card.querySelector('.plan-per');
          if (per) per.replaceWith(old);
          var daily = document.createElement('div');
          daily.className = 'app-plan-per';
          daily.textContent = '平均每日¥' + (price / (Math.max(1, months) * 30)).toFixed(2);
          card.appendChild(daily);
        } else {
          var monthly = card.querySelector('.plan-per');
          if (monthly) monthly.textContent = '平均每日¥' + (price / (Math.max(1, months) * 30)).toFixed(2);
        }
      });
    }

    function addEpayFeeNotes() {
      var titles = Array.from(document.querySelectorAll('div')).filter(function(el) {
        return el.textContent.trim() === '支付方式：';
      });
      titles.forEach(function(title) {
        var next = title.nextElementSibling;
        if (next && next.classList.contains('app-epay-fee-note')) return;
        var fee = document.createElement('div');
        fee.className = 'app-epay-fee-note';
        fee.textContent = '⚠️ 易支付通道将加收5%手续费';
        fee.style.cssText = 'font-size:.76rem;color:#e6a23c;margin:-.15rem 0 .55rem';
        title.insertAdjacentElement('afterend', fee);
      });
    }

    // In the APK, keep recharge amounts on the fixed plans only. The web
    // site still keeps the custom-ticket flow for browser users.
    if (isTopup || isStore) {
      var customInput = document.getElementById('ticketsInput');
      if (customInput) {
        var customBox = customInput.closest('div[style*="margin-top"]');
        if (customBox) customBox.style.display = 'none';
      }
      Array.from(document.querySelectorAll('a,button')).forEach(function(el) {
        if (el.textContent.indexOf('自定义张数') >= 0) el.style.display = 'none';
      });
      addEpayFeeNotes();
    }

    if (isVip || isStore) {
      // Keep the complete VIP benefits text on the web only. In the APK the
      // link would navigate away from the compact in-app purchase flow.
      Array.from(document.querySelectorAll('a,button')).forEach(function(el) {
        if (el.textContent.indexOf('查看完整VIP特权说明') >= 0) {
          el.style.display = 'none';
        }
      });
      addEpayFeeNotes();
    }
  });
})();
''';

// Shown locally (no network needed) when every domain in the failover list
// has failed — i.e. the device has no connectivity at all, not just a
// single domain being blocked. The retry link is intercepted in
// shouldOverrideUrlLoading rather than doing a real network navigation.
const _offlineHtml = '''
<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>
body{background:#0f0f23;color:#f0eef8;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif;
  display:flex;align-items:center;justify-content:center;min-height:100vh;text-align:center;padding:2rem;margin:0}
.icon{font-size:3.2rem;margin-bottom:1rem}
h2{font-size:1.1rem;margin-bottom:.6rem}
p{color:#8888aa;font-size:.85rem;line-height:1.7;margin-bottom:1.5rem}
a.btn{display:inline-block;background:linear-gradient(135deg,#e8645a,#7c6af7);color:#fff;border:none;
  border-radius:8px;padding:.65rem 1.8rem;font-size:.9rem;font-weight:600;text-decoration:none;font-family:inherit}
</style></head>
<body><div>
<div class="icon">📴</div>
<h2>目前没有网络连接</h2>
<p>请检查手机网络或 Wi-Fi 后重试。<br>已下载的离线章节仍可在「书架」中阅读。</p>
<a class="btn" href="app://offline-library">📚 打开离线书架</a>
<a class="btn" href="app://retry">🔄 重试</a>
</div></body></html>
''';

// 离线书架也打不开（这台手机在这个网站没有离线资料）时显示
const _offlineLibFailHtml = '''
<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>
body{background:#0f0f23;color:#f0eef8;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif;
  display:flex;align-items:center;justify-content:center;min-height:100vh;text-align:center;padding:2rem;margin:0}
.icon{font-size:3.2rem;margin-bottom:1rem}
h2{font-size:1.1rem;margin-bottom:.6rem}
p{color:#8888aa;font-size:.85rem;line-height:1.7;margin-bottom:1.5rem}
a.btn{display:inline-block;background:linear-gradient(135deg,#e8645a,#7c6af7);color:#fff;border:none;
  border-radius:8px;padding:.65rem 1.8rem;font-size:.9rem;font-weight:600;text-decoration:none;font-family:inherit}
</style></head>
<body><div>
<div class="icon">📚</div>
<h2>离线书架暂时打不开</h2>
<p>这台手机可能还没有下载离线章节。<br>连上网络后，在漫画详情页点「📥 离线缓存」就能下载。</p>
<a class="btn" href="app://retry">🔄 重试连线</a>
</div></body></html>
''';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  _savedLineHost = await _readLineHost();
  _savedOkHost = await _readOkHost();
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: Brightness.light,
    systemNavigationBarColor: Color(0xFF141428),
    systemNavigationBarIconBrightness: Brightness.light,
  ));
  runApp(const MangaApp());
}

class MangaApp extends StatelessWidget {
  const MangaApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '漫小猫',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF0f0f23),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF7c6af7),
          surface: Color(0xFF141428),
        ),
        navigationBarTheme: NavigationBarThemeData(
          backgroundColor: const Color(0xFF141428),
          indicatorColor: const Color(0xFF7c6af7).withOpacity(0.2),
          labelTextStyle: const WidgetStatePropertyAll(
            TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
          ),
          height: 64,
        ),
      ),
      home: const MainPage(),
    );
  }
}

class MainPage extends StatefulWidget {
  const MainPage({super.key});
  @override
  State<MainPage> createState() => _MainPageState();
}

class _MainPageState extends State<MainPage> {
  int _idx = 0;
  int _domainIdx = 0;
  int _attempt = 0;
  Timer? _loadTimer;
  InAppWebViewController? _ctrl;
  PullToRefreshController? _ptr;
  double _progress = 1.0;
  bool _isReaderPage = false;
  bool _updateCheckedThisSession = false;
  String? _lineHost = _savedLineHost;   // null = 线路1（go-now），否则 = 线路2 网址
  // 线路2 连不上时先只在记忆里改回线路1，等线路1 真的打开成功才存档；
  // 以免手机完全没网时把使用者的线路2 设定洗掉（2.3.1）
  bool _pendingLineReset = false;
  String? _lastOkHost = _savedOkHost;
  bool _openingOfflineLib = false;
  // Android 的 WebView 在网页「载入失败」时也会触发 onLoadStop；
  // 记下失败的网址，onLoadStop 遇到它就当作失败，不能当成「成功打开」（2.3.1 测试版 2）
  String? _failedUrl;
  List<String> _offlineLibHosts = const [];
  int _offlineLibIdx = 0;
  bool _measuring = false;
  DateTime? _lastMeasure;

  String get _currentBase => (_lineHost != null && _domainIdx == 0)
      ? 'https://$_lineHost'
      : 'https://manga.${_domains[_domainIdx]}';
  String _tabUrl(int i) => _currentBase + _tabPaths[i].path;

  // Only the manga domains participate in automatic failover. External
  // services such as the payment gateway must keep their own URL: treating a
  // payment-page WebView error as a manga outage would rewrite it to another
  // manga host and eventually show the local offline screen.
  bool _isMangaHost(Uri? url) {
    final host = url?.host.toLowerCase() ?? '';
    return host == _cnLineHost ||
        _domains.any((d) => host == 'manga.${d.toLowerCase()}');
  }

  bool _isReaderUrl(Uri? url) =>
      url != null && _readerPathRe.hasMatch(url.path);

  // Native connect/DNS timeouts can take 20-60+ seconds on some networks
  // (e.g. "connected to Wi-Fi but no internet" rather than airplane mode).
  // Trying 3 domains back-to-back at that pace could take over a minute
  // before finally showing anything. This bounds every attempt to 8s so
  // failover (and the final local offline page) shows up quickly instead.
  void _armTimeout(Uri uri) {
    _loadTimer?.cancel();
    // Cached reader navigations are handled by the website Service Worker.
    // Do not let the native failover timer replace its offline-reader shell
    // with the app-level no-network page while Wi-Fi is intentionally off.
    if (_isReaderUrl(uri)) return;
    final myAttempt = ++_attempt;
    _loadTimer = Timer(const Duration(seconds: 8), () {
      if (myAttempt == _attempt) _failoverTo(uri);
    });
  }

  void _loadUrl(Uri uri) {
    _ctrl?.loadUrl(urlRequest: URLRequest(url: WebUri(uri.toString())));
    _armTimeout(uri);
  }

  void _updateReaderState(Uri? url) {
    final isReader = url != null && _readerPathRe.hasMatch(url.path);
    if (isReader != _isReaderPage) {
      setState(() => _isReaderPage = isReader);
    }
  }

  @override
  void initState() {
    super.initState();
    _ptr = PullToRefreshController(
      settings: PullToRefreshSettings(color: const Color(0xFF7c6af7)),
      onRefresh: () async => await _ctrl?.reload(),
    );
  }

  @override
  void dispose() {
    _loadTimer?.cancel();
    _ptr?.dispose();
    super.dispose();
  }

  void _switchTab(int i) {
    setState(() => _idx = i);
    _loadUrl(Uri.parse(_tabUrl(i)));
  }

  // Retry the same path on the next domain in the failover list. Keeps the
  // user on whatever page they were trying to reach instead of bouncing
  // them back to the home tab. Once every domain has failed, that means
  // there's no connectivity at all — show a local (no-network-needed) page
  // instead of leaving Android's native "web page not available" screen up.
  void _failoverTo(Uri failedUrl) {
    if (_isReaderUrl(failedUrl)) return;
    // 线路2 连不上：退回线路1（go-now），并记住，下次打开直接用线路1
    if (_lineHost != null && failedUrl.host.toLowerCase() == _lineHost) {
      _lineHost = null;
      _pendingLineReset = true;
      _loadUrl(failedUrl.replace(host: 'manga.${_domains[0]}'));
      return;
    }
    if (_domainIdx >= _domains.length - 1) {
      _loadTimer?.cancel();
      _ctrl?.loadData(data: _offlineHtml, mimeType: 'text/html', encoding: 'utf8');
      return;
    }
    _domainIdx++;
    final retryUri = failedUrl.replace(host: 'manga.${_domains[_domainIdx]}');
    _loadUrl(retryUri);
  }

  // User tapped "retry" on the local offline page: start over from the
  // primary domain rather than staying stuck on whichever domain failed last.
  void _retryFromScratch() {
    _openingOfflineLib = false;
    _domainIdx = 0;
    _loadUrl(Uri.parse(_tabUrl(_idx)));
  }

  Future<void> _maybeMeasureLines() async {
    if (_measuring) return;
    if (_lastMeasure != null &&
        DateTime.now().difference(_lastMeasure!) < const Duration(minutes: 30)) {
      return;
    }
    _measuring = true;
    try {
      final r = await Future.wait([_pingMs('manga.${_domains[0]}'), _pingMs(_cnLineHost)]);
      _lastMeasure = DateTime.now();
      final m = r[0], c = r[1];
      final onCn = _lineHost == _cnLineHost;
      String? want;
      if (onCn) {
        if (m != null && (c == null || c - m > _lineGapMs)) want = 'main';
      } else {
        if (c != null && (m == null || m - c > _lineGapMs)) want = 'cn';
      }
      // 正在看漫画时不打断；只在默认网域（没有进入备援网域）时切换
      if (want == null || _domainIdx != 0 || _isReaderPage || !mounted) return;
      await _switchLine(want, onCn ? c : m, want == 'cn' ? c : m);
    } finally {
      _measuring = false;
    }
  }

  Future<void> _switchLine(String to, int? fromMs, int? toMs) async {
    final cur = await _ctrl?.getUrl();
    var path = _tabPaths[_idx].path;
    if (cur != null && _isMangaHost(cur)) {
      path = (cur.path.isEmpty ? '/' : cur.path) + (cur.hasQuery ? '?${cur.query}' : '');
    }
    final from = _currentBase;
    _lineHost = to == 'cn' ? _cnLineHost : null;
    _writeLineHost(_lineHost);
    _loadUrl(Uri.parse(
        '$from/api/line_switch.php?to=$to&auto=1&app=1&r=${Uri.encodeComponent(path)}'));
    if (!mounted) return;
    final n = to == 'cn' ? 2 : 1;
    final before = fromMs == null ? '连不上' : '${fromMs}ms';
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('⚡ 已自动切换到更快的线路$n（${toMs ?? '-'}ms，原本 $before）'),
      duration: const Duration(seconds: 3),
    ));
  }

  Future<void> _injectAppVersion(Uri? url) async {
    if (url == null || !url.path.endsWith('/user/settings.php')) return;
    final info = await PackageInfo.fromPlatform();
    final version = info.version.replaceAll("'", '');
    final source = '''
(function() {
  if (document.getElementById('appVersionLabel')) return true;
  var logout = Array.from(document.querySelectorAll('a[href]')).find(function(a) {
    try { return new URL(a.href, location.href).pathname.endsWith('/user/logout.php'); }
    catch (e) { return /\\/user\\/logout\\.php(?:[?#]|\$)/.test(a.getAttribute('href') || ''); }
  });
  if (!logout || !logout.parentNode) return false;
  var label = document.createElement('div');
  label.id = 'appVersionLabel';
  label.textContent = '版本 v$version';
  label.style.cssText = 'display:block;text-align:center;color:var(--muted,#8f8aa8);font-size:.75rem;line-height:1.4;margin:.1rem 0 .35rem';
  logout.parentNode.insertBefore(label, logout);
  return true;
})();
''';
    // Settings contains delayed sections on some WebView versions. Retry a
    // few times so the label is placed above logout after the DOM is ready.
    for (final delay in const [0, 250, 800, 1500]) {
      if (delay > 0) await Future<void>.delayed(Duration(milliseconds: delay));
      final result = await _ctrl?.evaluateJavascript(source: source);
      if (result == true || result == 'true') break;
    }
  }

  // 没网时打开离线书架：回到最后一次成功打开的网站（离线章节就存在那里），
  // 由网站的 Service Worker 显示离线书架；这次载入不计时、也不切换备援网域。
  // 依序试：最后成功的网站 → 线路2 → 线路1 → 其他备援网域，哪个有离线书架就用哪个。
  void _openOfflineLibrary() {
    _loadTimer?.cancel();
    _attempt++;
    _openingOfflineLib = true;
    final hosts = <String>[];
    void add(String? h) { if (h != null && h.isNotEmpty && !hosts.contains(h)) hosts.add(h); }
    add(_lastOkHost);
    add(_savedLineHost);
    add(_cnLineHost);
    for (final d in _domains) { add('manga.$d'); }
    _offlineLibHosts = hosts;
    _offlineLibIdx = 0;
    _loadOfflineLibAt(0);
  }

  void _loadOfflineLibAt(int i) {
    _offlineLibIdx = i;
    _ctrl?.loadUrl(
      urlRequest: URLRequest(url: WebUri('https://${_offlineLibHosts[i]}/user/library.php')),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await _ctrl?.canGoBack() ?? false) {
          await _ctrl?.goBack();
        }
      },
      child: Scaffold(
        body: SafeArea(
          bottom: false,
          child: Stack(
            children: [
              InAppWebView(
                initialUrlRequest: URLRequest(url: WebUri(_tabUrl(0))),
                pullToRefreshController: _ptr,
                initialUserScripts: UnmodifiableListView([
                  UserScript(
                    source: _initJs,
                    injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
                  ),
                ]),
                initialSettings: InAppWebViewSettings(
                  useShouldOverrideUrlLoading: true,
                  javaScriptEnabled: true,
                  domStorageEnabled: true,
                  databaseEnabled: true,
                  useWideViewPort: true,
                  loadWithOverviewMode: true,
                  builtInZoomControls: false,
                  supportZoom: true,
                  mixedContentMode:
                      MixedContentMode.MIXED_CONTENT_NEVER_ALLOW,
                  mediaPlaybackRequiresUserGesture: false,
                  allowFileAccess: true,
                  cacheMode: CacheMode.LOAD_DEFAULT,
                  userAgent:
                      'Mozilla/5.0 (Linux; Android 12; Mobile) '
                      'AppleWebKit/537.36 (KHTML, like Gecko) '
                      'Chrome/120.0.0.0 Mobile Safari/537.36 '
                      // The server intentionally gates manga.go-now.uk to the
                      // official app. Keep this marker in every WebView
                      // request so the app remains on its APK-only domain
                      // instead of being redirected and losing its session.
                      '$_appUaTag',
                ),
                onWebViewCreated: (c) {
                  _ctrl = c;
                  // initialUrlRequest's load isn't routed through _loadUrl,
                  // so arm the same bounded timeout for it manually.
                  _armTimeout(Uri.parse(_tabUrl(0)));
                },
                onLoadStart: (c, url) {
                  _failedUrl = null;
                  setState(() => _progress = 0.05);
                },
                onProgressChanged: (c, p) {
                  setState(() => _progress = p / 100);
                  if (p == 100) _ptr?.endRefreshing();
                },
                onLoadStop: (c, url) {
                  // 载入失败的页面也会走到这里：不要取消下一个网址的计时，也不要当成成功
                  if (url != null && _failedUrl != null && url.toString() == _failedUrl) {
                    _ptr?.endRefreshing();
                    return;
                  }
                  _loadTimer?.cancel();
                  if (url != null && _isMangaHost(url)) {
                    final h = url.host.toLowerCase();
                    if (h != _lastOkHost) {
                      _lastOkHost = h;
                      _writeOkHost(h);
                    }
                    if (_pendingLineReset && h != _cnLineHost) {
                      _pendingLineReset = false;
                      _writeLineHost(null);
                    }
                    if (!url.path.endsWith('/user/library.php')) _openingOfflineLib = false;
                  }
                  _ptr?.endRefreshing();
                  _updateReaderState(url);
                  _injectAppVersion(url);
                  setState(() => _progress = 1.0);
                  if (!_updateCheckedThisSession) {
                    _updateCheckedThisSession = true;
                    checkForUpdate(context, silent: true);
                  }
                  _maybeMeasureLines();
                },
                onReceivedError: (c, request, error) {
                  // Only fail over on the main page request, not a broken
                  // sub-resource (image/script) — and only for genuine
                  // connectivity errors (DNS/timeout/unreachable), which is
                  // exactly what onReceivedError represents (HTTP status
                  // errors like 404/500 go through onReceivedHttpError).
                  if ((request.isForMainFrame ?? true) &&
                      _isMangaHost(request.url) &&
                      !_isReaderUrl(request.url)) {
                    _failedUrl = request.url.toString();
                    _loadTimer?.cancel();
                    if (_openingOfflineLib) {
                      // 这个网站没有离线书架：换下一个试
                      if (_offlineLibIdx + 1 < _offlineLibHosts.length) {
                        _loadOfflineLibAt(_offlineLibIdx + 1);
                        return;
                      }
                      // 全部都打不开：显示说明，不要再绕回「没有网络」页
                      _openingOfflineLib = false;
                      _ctrl?.loadData(data: _offlineLibFailHtml, mimeType: 'text/html', encoding: 'utf8');
                      return;
                    }
                    _failoverTo(request.url);
                  }
                },
                onUpdateVisitedHistory: (c, url, reload) =>
                    _updateReaderState(url),
                shouldOverrideUrlLoading: (c, action) async {
                  final url = action.request.url?.toString() ?? '';
                  final uri = action.request.url;
                  // 易支付 may return an alipays:// wrapper containing the
                  // actual HTTPS payment URL. Do not open the Alipay app
                  // directly: its native hand-off applies an extra redirect
                  // whitelist and can reject an otherwise valid web payment.
                  // Open the embedded HTTPS URL in the system browser instead,
                  // matching the successful web checkout flow.
                  if (uri != null &&
                      (uri.scheme == 'alipay' || uri.scheme == 'alipays')) {
                    final paymentUrl = uri.queryParameters['url'];
                    final target = paymentUrl != null &&
                            (paymentUrl.startsWith('https://') ||
                                paymentUrl.startsWith('http://'))
                        ? Uri.tryParse(paymentUrl)
                        : null;
                    if (target != null) {
                      await launchUrl(target,
                          mode: LaunchMode.externalApplication);
                    } else {
                      // Keep a graceful fallback for providers that emit a
                      // non-wrapped payment URL rather than a usable browser
                      // target.
                      await launchUrl(uri,
                          mode: LaunchMode.externalApplication);
                    }
                    return NavigationActionPolicy.CANCEL;
                  }
                  if (url == 'app://retry') {
                    _retryFromScratch();
                    return NavigationActionPolicy.CANCEL;
                  }
                  if (url == 'app://offline-library') {
                    _openOfflineLibrary();
                    return NavigationActionPolicy.CANCEL;
                  }
                  if (url == 'app://check-update') {
                    checkForUpdate(context, silent: false);
                    return NavigationActionPolicy.CANCEL;
                  }
                  // Keep known site domains in-app
                  if (_domains.any((d) => url.contains(d))) {
                    return NavigationActionPolicy.ALLOW;
                  }
                  // Everything else: allow (system handles tel: mailto: etc.)
                  return NavigationActionPolicy.ALLOW;
                },
              ),
              if (_progress < 1.0)
                LinearProgressIndicator(
                  value: _progress,
                  minHeight: 3,
                  backgroundColor: Colors.transparent,
                  color: const Color(0xFF7c6af7),
                ),
            ],
          ),
        ),
        bottomNavigationBar: _isReaderPage
            ? null
            : NavigationBar(
                selectedIndex: _idx,
                onDestinationSelected: _switchTab,
                destinations: _tabPaths
                    .map((t) => NavigationDestination(
                          icon: Icon(t.icon, size: 22),
                          label: t.label,
                        ))
                    .toList(),
              ),
      ),
    );
  }
}
