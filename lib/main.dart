import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:http/http.dart' as http;
import 'update_checker.dart';
import 'offline/store.dart';
import 'offline/downloader.dart';
import 'offline/ui_html.dart';
import 'offline/asset_file.dart';

// Domain failover list (in priority order). If the primary domain becomes
// unreachable (DNS block, DDoS, outage), the app automatically retries the
// same page on the next domain instead of leaving the user stuck on a
// browser error page — all 3 domains serve the identical site.
// 2.4.0：跟网页一样，线路1 = manga.manxiaomao.com；go-now / come100 只当连不上时的备援
const _domains = ['manxiaomao.com', 'go-now.uk', 'come100.com'];

// ── 线路选择（2.3.0）──────────────────────────────────────────────
// 线路1 = manga.manxiaomao.com（Cloudflare），线路2 = new.manxiaomao.com（腾讯云香港，
// 中国大陆读者通常快很多）。App 打开后在背景各测 2 次 /__ping，另一条快超过
// _lineGapMs 就经由 /api/line_switch.php 交接登录后切过去，并记住选择，下次直接用。
// 线路2 连不上时自动退回线路1。每 30 分钟最多重测一次（随页面载入触发）。
// 2.4.0：线路2 改用 new.manxiaomao.com（跟网页一样）；旧的 cn 仍当成漫画网址（旧版资料、交接用）
const _cnLineHost = 'new.manxiaomao.com';
const _cnLineHostOld = 'cn.manxiaomao.com';
// 2.4.0 第一次打开：把旧网址（go-now／cn）的登录交接到新网址，只做一次
String? _migrateUrl;
const _lineGapMs = 100;
const _appUaTag = 'MangaXiaomaoApp/2.4.5';   // 每次出新版都要改（2.4.2 忘了改，送出的还是 2.4.1）
String? _savedLineHost;
// 2.3.1：最后一次成功打开的网站（离线章节存在那个网站的浏览器缓存里，离线书架要回到同一个网站才看得到）
String? _savedOkHost;

// ── 2.4.0：App 自己存档的离线书架（见 lib/offline/）──
// 测试版（GitHub 测试分支打包时带 --dart-define=MXM_TEST=1）才开 WebView 除错，正式版不开
const _kTestBuild = bool.fromEnvironment('MXM_TEST');
const _offlineUiUrl = '$kAssetBase/_ui/index.html';
late final OfflineStore _store;
late final OfflineDownloader _dl;
late final String _offlineRoot;

bool _isMangaHostName(String host) {
  final h = host.toLowerCase();
  return h == _cnLineHost || h == _cnLineHostOld || _domains.any((d) => h == 'manga.$d');
}

Future<String> _cookieHeader(String host) async {
  try {
    final list = await CookieManager.instance().getCookies(url: WebUri('https://$host/'));
    return list.map((c) => '${c.name}=${c.value}').join('; ');
  } catch (_) {
    return '';
  }
}

Future<void> _initOffline() async {
  _offlineRoot = '${(await getApplicationSupportDirectory()).path}/offline';
  _store = OfflineStore(Directory(_offlineRoot));
  await _store.load();
  try {
    final ui = File('$_offlineRoot/_ui/index.html');
    await ui.parent.create(recursive: true);
    await ui.writeAsString(offlineUiHtml);
  } catch (_) {}
  _dl = OfflineDownloader(
    store: _store,
    userAgent: _webUa,
    cookieFor: _cookieHeader,
    allowedHosts: {_cnLineHost, _cnLineHostOld, ..._domains.map((d) => 'manga.$d')},
    freeSpace: () async {
      try {
        return await const MethodChannel('mxm/storage').invokeMethod<int>('free');
      } catch (_) {
        return null;
      }
    },
  );
  await _dl.load();
}

const _androidUa = 'Mozilla/5.0 (Linux; Android 12; Mobile) '
    'AppleWebKit/537.36 (KHTML, like Gecko) '
    'Chrome/120.0.0.0 Mobile Safari/537.36 '
    '$_appUaTag';
// iPhone 版（IPA）：让网站认得是 iPhone，网站会自动藏离线缓存、APK 下载等安卓才有的功能
const _iosUa = 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
    'AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 '
    '$_appUaTag';
final String _webUa = Platform.isIOS ? _iosUa : _androidUa;

Future<File> _okHostFile() async =>
    File('${(await getApplicationSupportDirectory()).path}/last_ok_host.txt');

Future<String?> _readOkHost() async {
  try {
    final f = await _okHostFile();
    if (await f.exists()) {
      final v = (await f.readAsString()).trim().toLowerCase();
      if (_isMangaHostName(v)) return v;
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
      if (v == _cnLineHost || v == _cnLineHostOld) return _cnLineHost; // 旧版存的 cn → 新的线路2
    }
  } catch (_) {}
  return null;
}

// 2.4.0 网址改成跟网页一样。从旧版升级上来、原本在旧网址登录的人：第一次打开先到旧网址
// 呼叫 line_switch.php，服务器把登录交接到新网址（manga.manxiaomao.com／new.manxiaomao.com）
Future<String?> _planHostMigration() async {
  try {
    final dir = (await getApplicationSupportDirectory()).path;
    final mark = File('$dir/host_v24.txt');
    if (await mark.exists()) return null;
    await mark.writeAsString('1');
    final ok = _savedOkHost;
    if (ok == null) return null; // 新安装：没有旧登录
    final rawLine = await (() async {
      try {
        final f = File('$dir/line_host.txt');
        return await f.exists() ? (await f.readAsString()).trim().toLowerCase() : '';
      } catch (_) {
        return '';
      }
    })();
    if (rawLine == _cnLineHostOld || ok == _cnLineHostOld) {
      return 'https://$_cnLineHostOld/api/line_switch.php?to=cn&auto=1&app=1&r=%2F';
    }
    if (ok == 'manga.go-now.uk' || ok == 'manga.come100.com') {
      return 'https://$ok/api/line_switch.php?to=main&auto=1&app=1&r=%2F';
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
  // ── 2.4.0 App 离线书架：给网站用的接口 ──
  var _H = location.hostname.toLowerCase();
  var _isManga = _H === 'cn.manxiaomao.com' || _H === 'new.manxiaomao.com' || /^manga\.(go-now\.uk|come100\.com|manxiaomao\.com)$/.test(_H);
  var _rm = null;
  if (_isManga) {
    window.__mxmNative = { v: 1 };
    var _rdy = new Promise(function(res) {
      function ok() { return window.flutter_inappwebview && window.flutter_inappwebview.callHandler; }
      if (ok()) { res(); return; }
      window.addEventListener('flutterInAppWebViewPlatformReady', function() { res(); });
      var n = 0, t = setInterval(function() { if (ok()) { clearInterval(t); res(); } else if (++n > 200) clearInterval(t); }, 50);
    });
    window.mxmNativeCall = function(op, a) {
      return _rdy.then(function() { var o = a || {}; o.op = op; return window.flutter_inappwebview.callHandler('mxmNative', o); });
    };
    _rm = location.pathname.match(/^\/manga\/([^\/]+)\/([^\/]+)\/?$/);
  }
  if (_rm) {
    var _slug = decodeURIComponent(_rm[1]), _r2 = decodeURIComponent(_rm[2]);
    // 已缓存的章节：在线阅读也直接用手机里的图（又快又省流量）
    window.mxmNativeCall('map', { slug: _slug, r2: _r2 }).then(function(res) {
      if (!res || !res.map) return;
      var map = res.map;
      function canon(u) {
        try {
          var x = new URL(u, location.href), h = x.hostname.toLowerCase(), p = x.pathname;
          if (h === 'img-2.come100.com' || h === 'img-cn.come100.com') {
            if (p.indexOf('/i/') === 0) return 'https://img.come100.com' + p.slice(2);
            if (p.indexOf('/c/') === 0) return 'https://connect.come100.com' + p.slice(2);
          }
          return 'https://' + h + p;
        } catch (e) { return ''; }
      }
      function swap() {
        var n = 0;
        document.querySelectorAll('img').forEach(function(img) {
          if (img.dataset.mxmLocal) return;
          var ds = img.getAttribute('data-src'), s = img.getAttribute('src');
          var k = ds ? canon(ds) : (s && s.indexOf('data:') !== 0 ? canon(s) : '');
          var loc = k && map[k];
          if (!loc) return;
          img.dataset.mxmLocal = '1';
          img.dataset.mxmOrig = ds || s;
          img.addEventListener('error', function once() {
            img.removeEventListener('error', once, true);
            if (img.src.indexOf('appassets.androidplatform.net') >= 0) img.src = img.dataset.mxmOrig;
          }, true);
          if (ds) img.setAttribute('data-src', loc); else img.src = loc;
          n++;
        });
        window.__mxmLocalImgs = (window.__mxmLocalImgs || 0) + n;
      }
      if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', swap); else swap();
      window.addEventListener('load', swap);
    }).catch(function() {});
    // 没网时网站显示的「离线阅读」页：已在 App 书架就改开 App 的离线阅读器
    document.addEventListener('DOMContentLoaded', function() {
      if (document.title === '离线阅读' && document.getElementById('hdSub') && !document.getElementById('readerScroll')) {
        window.mxmNativeCall('openOffline', { slug: _slug, r2: _r2 });
      }
    });
  }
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
  _migrateUrl = await _planHostMigration();
  await _initOffline();
  if (_kTestBuild) {
    try {
      await const MethodChannel('mxm/storage').invokeMethod('debug');
    } catch (_) {}
  }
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
        scaffoldBackgroundColor: const Color(0xFF0d0d14),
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

class _MainPageState extends State<MainPage> with WidgetsBindingObserver {
  int _idx = 0;
  int _domainIdx = 0;
  int _attempt = 0;
  Timer? _loadTimer;
  InAppWebViewController? _ctrl;
  PullToRefreshController? _ptr;
  double _progress = 1.0;
  bool _isReaderPage = false;
  bool _updateCheckedThisSession = false;
  String? _lineHost = _savedLineHost;   // null = 线路1（manga.manxiaomao.com），否则 = 线路2 网址
  // 线路2 连不上时先只在记忆里改回线路1，等线路1 真的打开成功才存档；
  // 以免手机完全没网时把使用者的线路2 设定洗掉（2.3.1）
  bool _pendingLineReset = false;
  String? _lastOkHost = _savedOkHost;
  bool _openingOfflineLib = false;
  // Android 的 WebView 在网页「载入失败」时也会触发 onLoadStop；
  // 记下失败的网址，onLoadStop 遇到它就当作失败，不能当成「成功打开」（2.3.1 测试版 2）
  // 2.4.0：改成记住所有载入失败的网址（失败的「载入结束」讯号可能晚到，
  // 晚于下一页已开始载入；只记一个会被清掉，误当成功 → 记错网站、离开没网模式）
  final Set<String> _failedUrls = {};
  // 已显示「没有网络」页或 App 离线书架后，在下一次真正开始载入网站之前，
  // 网站送来的「载入结束」都是之前失败那一页晚到的讯号，一律不算成功
  bool _ignoreSiteStops = false;
  List<String> _offlineLibHosts = const [];
  int _offlineLibIdx = 0;
  bool _measuring = false;
  // 2.4.0：网页载入中显示跟网站一样的深色底＋转圈（不再白屏）
  bool _covering = true;
  Timer? _coverTimer;
  Timer? _pushTimer;
  // 没网（已显示「没有网络」页或正在看离线书架）：点底部「书架」直接开 App 的离线书架
  bool _offlineMode = false;
  // 线路2 连不上时先记住原本的线路；如果其实是整台手机没网，就还原（不要把使用者的线路2 改掉）
  String? _lineBeforeFail;
  DateTime? _lastGrantCheck;
  bool _checkingGrants = false;
  DateTime? _lastMeasure;
  // 2.4.1：最近一次页面载入完成的时间（阅读页只在刚换到下一话时才可切线）
  DateTime? _loadDoneAt;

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
    return _isMangaHostName(host);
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
      if (myAttempt == _attempt) {
        _failedUrls.add(uri.toString()); // 卡住没回应也算失败
        _failoverTo(uri);
      }
    });
  }

  void _loadUrl(Uri uri) {
    _ctrl?.loadUrl(urlRequest: URLRequest(url: WebUri(uri.toString())));
    _armTimeout(uri);
  }

  void _updateReaderState(Uri? url) {
    // App 离线阅读器（#r=…）也算阅读页：一样隐藏底部 4 个按钮（2.4.0）
    final isReader = url != null &&
        (_readerPathRe.hasMatch(url.path) ||
            (url.host == 'appassets.androidplatform.net' && url.fragment.startsWith('r=')));
    if (isReader != _isReaderPage) {
      setState(() => _isReaderPage = isReader);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ptr = PullToRefreshController(
      settings: PullToRefreshSettings(color: const Color(0xFF7c6af7)),
      onRefresh: () async => await _ctrl?.reload(),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _loadTimer?.cancel();
    _pushTimer?.cancel();
    _coverTimer?.cancel();
    _ptr?.dispose();
    super.dispose();
  }

  Future<void> _switchTab(int i) async {
    setState(() => _idx = i);
    if (_tabPaths[i].path == '/user/library.php') {
      // 没网时点「书架」＝开 App 离线书架。除了 _offlineMode，也直接看画面上是不是
      // App 自己的「没有网络」页（about:blank / data:）或离线书架：没网冷启动的头几秒，
      // 晚到的网站载入讯号可能把 _offlineMode 改回 false（小米 10T 实测，2026-12-26）
      var offline = _offlineMode;
      if (!offline) {
        final cur = await _ctrl?.getUrl();
        final s = cur?.toString() ?? '';
        offline = s.isEmpty || s == 'about:blank' || s.startsWith('data:') || cur?.host == 'appassets.androidplatform.net';
      }
      if (offline) {
        _openNativeLibrary();
        return;
      }
    }
    _loadUrl(Uri.parse(_tabUrl(i)));
  }

  // Retry the same path on the next domain in the failover list. Keeps the
  // user on whatever page they were trying to reach instead of bouncing
  // them back to the home tab. Once every domain has failed, that means
  // there's no connectivity at all — show a local (no-network-needed) page
  // instead of leaving Android's native "web page not available" screen up.
  void _failoverTo(Uri failedUrl) {
    if (_isReaderUrl(failedUrl)) return;
    // 线路2 连不上：退回线路1，并记住，下次打开直接用线路1
    if (_lineHost != null && failedUrl.host.toLowerCase() == _lineHost) {
      _lineBeforeFail = _lineHost;
      _lineHost = null;
      _pendingLineReset = true;
      // 2.4.1：线路2 可能只是一时连不上（中转机切换、几秒闪断），下一页就重新测速，不要等 30 分钟
      _lastMeasure = null;
      _loadUrl(failedUrl.replace(host: 'manga.${_domains[0]}'));
      return;
    }
    if (_domainIdx >= _domains.length - 1) {
      _loadTimer?.cancel();
      _offlineMode = true;
      // 所有网址都连不上＝手机没网：回到原本的线路与主网址，下次（点底部按钮或重试）从头试
      if (_lineBeforeFail != null) {
        _lineHost = _lineBeforeFail;
        _lineBeforeFail = null;
      }
      _pendingLineReset = false;
      _domainIdx = 0;
      _ignoreSiteStops = true;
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
      // 2.4.2：后台开了「线路2 仅限 VIP」（网页 MXM_LT.vo=1）就不依测速切换：
      // VIP 由网页带去线路2、其他人由服务器带回线路1，App 跟着网址记住线路（onLoadStop）
      try {
        final vo = await _ctrl?.evaluateJavascript(source: '(window.MXM_LT&&MXM_LT.vo)?1:0');
        if (vo == 1 || vo == '1' || vo == 1.0) return;
      } catch (_) {}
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
      // 正在看漫画时不打断：阅读页只在刚打开这一话（载入完成 8 秒内、测速也测完）才切，
      // 等于换下一话时切（2.4.1；2.4.0 起阅读页完全不切，一直看漫画的人就一直换不过去）
      // 只在默认网域（没有进入备援网域）时切换
      if (want == null || _domainIdx != 0 || !mounted) return;
      if (_isReaderPage &&
          (_loadDoneAt == null || DateTime.now().difference(_loadDoneAt!) > const Duration(seconds: 8))) {
        _lastMeasure = null; // 这次没切成，下一话再测
        return;
      }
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
    final version = info.version.replaceAll("'", '') + (_kTestBuild ? ' 测试版' : '');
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
  void _openNativeLibrary([String? key]) {
    _offlineMode = true;
    _ignoreSiteStops = true;
    _loadTimer?.cancel();
    _attempt++;
    _openingOfflineLib = false;
    _ctrl?.loadUrl(
      urlRequest: URLRequest(
          url: WebUri(key == null ? _offlineUiUrl : '$_offlineUiUrl#r=${Uri.encodeComponent(key)}')),
    );
  }

  // 旧版（浏览器）缓存：搬家完成前还可以从这里看
  void _openOfflineLibrary() {
    _loadTimer?.cancel();
    _attempt++;
    _openingOfflineLib = true;
    final hosts = <String>[];
    void add(String? h) { if (h != null && h.isNotEmpty && !hosts.contains(h)) hosts.add(h); }
    add(_lastOkHost);
    add(_savedLineHost);
    add(_cnLineHost);
    add(_cnLineHostOld);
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

  // 2.4.0：切到别的 App 时缓存暂停，回来自动继续
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _dl.pauseForBackground();
    } else if (state == AppLifecycleState.resumed) {
      _dl.resumeForeground();
      _schedulePush();
    }
  }

  void _showCover() {
    _coverTimer?.cancel();
    // 最多遮 12 秒：就算网页一直没回应，也让使用者看得到网页本身的状态
    _coverTimer = Timer(const Duration(seconds: 12), _hideCover);
    if (!_covering && mounted) setState(() => _covering = true);
  }

  void _hideCover() {
    _coverTimer?.cancel();
    if (_covering && mounted) setState(() => _covering = false);
  }

  // ── 2.4.0：网站 / 离线书架页面呼叫 App ──
  Future<dynamic> _onNative(List<dynamic> args) async {
    try {
      final a = (args.isNotEmpty && args[0] is Map) ? Map<String, dynamic>.from(args[0] as Map) : <String, dynamic>{};
      final page = await _ctrl?.getUrl();
      final host = page?.host.toLowerCase() ?? '';
      final fromSite = _isMangaHostName(host);
      final fromUi = host == kAssetHost;
      if (!fromSite && !fromUi) return {'ok': false, 'error': 'origin'};
      switch (a['op']) {
        case 'info':
          return {'ok': true, 'v': 1, 'count': _store.chapters.length, 'bytes': _store.totalBytes};
        case 'dlq':
          if (!fromSite) return {'ok': false};
          return await _dl.message(Map<String, dynamic>.from(a['msg'] as Map? ?? {}), host);
        case 'meta':
          return {'ok': true, 'meta': _store.siteMeta(), 'bytes': _store.totalBytes, 'legacyCount': _store.legacyCount};
        case 'map':
          return {'ok': true, 'map': _store.localMap('${a['slug']}', '${a['r2']}')};
        case 'lib':
          return _store.libraryView();
        case 'chapter':
          return _store.chapterView('${a['key']}');
        case 'read':
          return {'ok': true};
        case 'readerMode':
          // 离线阅读器进出时告诉 App（换 #r= 不一定有网址变化通知）
          if (host == 'appassets.androidplatform.net') {
            final on = a['on'] == true;
            if (on != _isReaderPage && mounted) setState(() => _isReaderPage = on);
          }
          return {'ok': true};
        case 'delete':
          final keys = ((a['keys'] as List?) ?? const []).map((e) => '$e').toList();
          return {'ok': true, 'removed': await _store.deleteKeys(keys)};
        case 'deleteManga':
          final slug = '${a['slug']}';
          final keys = _store.chapters.entries
              .where((e) => (e.value as Map)['slug'] == slug)
              .map((e) => e.key)
              .toList();
          return {'ok': true, 'removed': await _store.deleteKeys(keys)};
        case 'clearAll':
          await _store.clearAll();
          return {'ok': true};
        case 'openOffline':
          final key = chapterKeyOf('${a['slug']}', '${a['r2']}');
          if (!_store.has(key)) return {'ok': false};
          _openNativeLibrary(key);
          return {'ok': true};
        case 'migrate':
          if (!fromSite) return {'ok': false};
          final entries = ((a['entries'] as List?) ?? const []).whereType<Map>().toList();
          final done = <String>[];
          final todo = <Map>[];
          for (final e in entries) {
            final k = chapterKeyOf('${e['slug']}', '${e['r2']}');
            if (_store.has(k)) {
              done.add('${e['oldKey'] ?? ''}');
            } else {
              todo.add(e);
            }
          }
          await _store.setLegacyCount(todo.length);
          if (todo.isNotEmpty) await _dl.add(todo, host, migrate: true);
          return {'ok': true, 'done': done};
        case 'check':
          if (fromSite) unawaited(_checkGrants(host, force: true));
          return {'ok': true};
      }
      return {'ok': false, 'error': 'op'};
    } catch (e) {
      return {'ok': false, 'error': '$e'};
    }
  }

  // 缓存进度推给目前的网页（最多每 0.3 秒一次）
  void _schedulePush() {
    if (_pushTimer != null) return;
    _pushTimer = Timer(const Duration(milliseconds: 300), () async {
      _pushTimer = null;
      final u = await _ctrl?.getUrl();
      if (u == null || !_isMangaHostName(u.host)) return;
      final js = 'window.mxmNativeDlqEvent&&window.mxmNativeDlqEvent(${jsonEncode(_dl.snapshot())})';
      try {
        await _ctrl?.evaluateJavascript(source: js);
      } catch (_) {}
    });
  }

  // 连网时重新验证「靠 VIP / 限时免费」缓存的章节还能不能看（续费、购买、到期、换账号）
  void _maybeCheckGrants(String host, String path) {
    final force = RegExp(r'/(vip|store|topup|login|logout|pay|settings)').hasMatch(path);
    final last = _lastGrantCheck;
    if (!force && last != null && DateTime.now().difference(last) < const Duration(minutes: 10)) return;
    unawaited(_checkGrants(host));
  }

  Future<void> _checkGrants(String host, {bool force = false}) async {
    if (_checkingGrants) return;
    final keys = _store.chapters.entries.where((e) {
      final g = ((e.value as Map)['grants'] as List?) ?? const [];
      return !g.any((x) => x is Map && (x['t'] == 'free' || x['t'] == 'purchased'));
    }).map((e) {
      final c = e.value as Map;
      return {'slug': c['slug'], 'r2': c['r2']};
    }).toList();
    _lastGrantCheck = DateTime.now();
    if (keys.isEmpty) return;
    _checkingGrants = true;
    try {
      final r = await http.post(
        Uri.https(host, '/api/offline_access.php'),
        headers: {
          'User-Agent': _webUa,
          'Content-Type': 'application/json',
          'X-MXM': '1',
          'Cookie': await _cookieHeader(host),
        },
        body: jsonEncode({'chapters': keys.take(500).toList()}),
      ).timeout(const Duration(seconds: 15));
      if (r.statusCode != 200) return;
      final d = jsonDecode(utf8.decode(r.bodyBytes));
      if (d is! Map || d['ok'] != true) return;
      final grants = <String, List>{};
      (d['grants'] as Map? ?? {}).forEach((k, v) {
        if (v is List) grants['$k'] = v;
      });
      await _store.applyCheck(
        uid: (d['uid'] as num?)?.toInt() ?? 0,
        vipExp: (d['vipExp'] as num?)?.toInt() ?? 0,
        serverNow: (d['now'] as num?)?.toInt() ?? 0,
        grants: grants,
      );
    } catch (_) {
    } finally {
      _checkingGrants = false;
    }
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
                initialUrlRequest: URLRequest(url: WebUri(_migrateUrl ?? _tabUrl(0))),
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
                  // The server intentionally gates manga.go-now.uk to the
                  // official app. Keep this marker in every WebView
                  // request so the app remains on its APK-only domain
                  // instead of being redirected and losing its session.
                  userAgent: _webUa,
                  // 网页还没画出来之前不要白底
                  transparentBackground: true,
                  // 2.4.0：离线书架的页面和图片从手机里读（https://appassets.androidplatform.net/offline/…）
                  webViewAssetLoader: WebViewAssetLoader(pathHandlers: [
                    _OfflinePathHandler(),
                  ]),
                ),
                onWebViewCreated: (c) {
                  _ctrl = c;
                  c.addJavaScriptHandler(handlerName: 'mxmNative', callback: _onNative);
                  _dl.onChange = (_) => _schedulePush();
                  // initialUrlRequest's load isn't routed through _loadUrl,
                  // so arm the same bounded timeout for it manually.
                  _armTimeout(Uri.parse(_migrateUrl ?? _tabUrl(0)));
                },
                onLoadStart: (c, url) {
                  // 同一个网址重新载入：之前的失败不算了
                  if (url != null) _failedUrls.remove(url.toString());
                  if (url != null && _isMangaHost(url)) _ignoreSiteStops = false;
                  _showCover();
                  setState(() => _progress = 0.05);
                },
                // 新页面已经画出第一个画面：拿掉载入遮罩
                onPageCommitVisible: (c, url) => _hideCover(),
                onProgressChanged: (c, p) {
                  setState(() => _progress = p / 100);
                  if (p == 100) _ptr?.endRefreshing();
                },
                onLoadStop: (c, url) {
                  _hideCover();
                  // 载入失败的页面也会走到这里：不要取消下一个网址的计时，也不要当成成功
                  if (url != null && (_failedUrls.remove(url.toString()) ||
                      (_ignoreSiteStops && _isMangaHost(url)))) {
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
                    // 使用者在网页（我的 → 线路测速）手动切换线路后，App 跟着记住，
                    // 不然点底部按钮又会回到原本的线路（2.4.0 修，2.3 起就有的问题）
                    if (!_openingOfflineLib && !_pendingLineReset) {
                      if ((h == _cnLineHost || h == _cnLineHostOld) && _lineHost == null) {
                        _lineHost = _cnLineHost;
                        _domainIdx = 0;
                        _writeLineHost(_lineHost);
                      } else if (h == 'manga.${_domains[0]}' && _lineHost != null) {
                        _lineHost = null;
                        _writeLineHost(null);
                      }
                    }
                    if (!url.path.endsWith('/user/library.php')) _openingOfflineLib = false;
                    // 连上网了：继续没做完的缓存、必要时重新验证阅读权限
                    _offlineMode = false;
                    _lineBeforeFail = null;
                    _dl.resume();
                    _maybeCheckGrants(h, url.path);
                  }
                  _ptr?.endRefreshing();
                  _updateReaderState(url);
                  _injectAppVersion(url);
                  setState(() => _progress = 1.0);
                  if (!_updateCheckedThisSession) {
                    _updateCheckedThisSession = true;
                    checkForUpdate(context, silent: true);
                  }
                  _loadDoneAt = DateTime.now();
                  _maybeMeasureLines();
                },
                onReceivedError: (c, request, error) {
                  if ((request.isForMainFrame ?? true) && _isMangaHost(request.url)) {
                    if (_failedUrls.length > 50) _failedUrls.clear();
                    _failedUrls.add(request.url.toString());
                  }
                  // 2.4.0：没网时点开已在 App 书架的章节 → 直接用 App 的离线阅读器
                  if ((request.isForMainFrame ?? true) &&
                      _isMangaHost(request.url) &&
                      _isReaderUrl(request.url)) {
                    final seg = request.url.pathSegments;
                    if (seg.length >= 3) {
                      final key = chapterKeyOf(seg[1], seg[2]);
                      if (_store.has(key)) {
                        _openNativeLibrary(key);
                        return;
                      }
                    }
                  }
                  // Only fail over on the main page request, not a broken
                  // sub-resource (image/script) — and only for genuine
                  // connectivity errors (DNS/timeout/unreachable), which is
                  // exactly what onReceivedError represents (HTTP status
                  // errors like 404/500 go through onReceivedHttpError).
                  if ((request.isForMainFrame ?? true) &&
                      _isMangaHost(request.url) &&
                      !_isReaderUrl(request.url)) {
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
                    _openNativeLibrary();
                    return NavigationActionPolicy.CANCEL;
                  }
                  if (url == 'app://legacy-library') {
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
              Positioned.fill(
                child: IgnorePointer(
                  ignoring: !_covering,
                  child: AnimatedOpacity(
                    opacity: _covering ? 1 : 0,
                    duration: const Duration(milliseconds: 180),
                    child: const ColoredBox(
                      color: Color(0xFF0d0d14),
                      child: Center(child: MxmLoading()),
                    ),
                  ),
                ),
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


/// 跟网站阅读页一样的载入动画：8 个点排成一圈、一格一格转（0.96 秒一圈）
class MxmLoading extends StatefulWidget {
  const MxmLoading({super.key});
  @override
  State<MxmLoading> createState() => _MxmLoadingState();
}

class _MxmLoadingState extends State<MxmLoading> with SingleTickerProviderStateMixin {
  late final AnimationController _c =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 960))..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: 56,
          height: 56,
          child: AnimatedBuilder(
            animation: _c,
            builder: (_, __) => CustomPaint(painter: _DotsPainter((_c.value * 8).floor() % 8)),
          ),
        ),
        const SizedBox(height: 18),
        const Text('载入中…',
            style: TextStyle(color: Color(0xFFa9a9ba), fontSize: 13, decoration: TextDecoration.none)),
      ],
    );
  }
}

class _DotsPainter extends CustomPainter {
  _DotsPainter(this.step);
  final int step;
  static const _alpha = [1.0, .85, .7, .55, .42, .3, .2, .12];

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    for (var i = 0; i < 8; i++) {
      // 第 i 个点在上方逆时针第 i 格；整圈每一步顺时针转 45 度
      final ang = -math.pi / 2 - i * math.pi / 4 + step * math.pi / 4;
      final p = c + Offset(math.cos(ang), math.sin(ang)) * 20;
      canvas.drawCircle(p, 4, Paint()..color = const Color(0xFFa89af8).withOpacity(_alpha[i]));
    }
  }

  @override
  bool shouldRepaint(_DotsPainter old) => old.step != step;
}


/// https://appassets.androidplatform.net/offline/… → 读 App 里的离线书架档案
class _OfflinePathHandler extends CustomPathHandler {
  _OfflinePathHandler() : super(path: '/offline/');

  @override
  Future<WebResourceResponse?> handle(String path) async {
    final a = await readOfflineAsset(_offlineRoot, path);
    if (a == null) return null;
    final isText = a.mime.startsWith('text/') || a.mime.endsWith('json') || a.mime.endsWith('javascript');
    return WebResourceResponse(
      contentType: a.mime,
      contentEncoding: isText ? 'utf-8' : null,
      data: a.bytes,
      statusCode: 200,
      reasonPhrase: 'OK',
      headers: {'Cache-Control': 'no-cache'},
    );
  }
}
