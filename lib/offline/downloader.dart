// App 背景缓存队列（2.4.0）
//
// 跟网站 Service Worker 版的 DLQ 讯息格式一样（DLQ_ADD / DLQ_STATE / DLQ_CANCEL / DLQ_ACK），
// 网页的进度条、详情页不用分两套写法。
// - 一次只缓存一部漫画（旧缓存搬家的工作除外，使用者新加的会排在前面）
// - 每话先向网站要图片清单（带 App 里的登录 Cookie，网站照常检查 VIP/购买/成人确认），
//   再从 Cloudflare（img.come100.com）下载图片，不经过网站服务器
// - 每张图先写成 .part，检查通过才改成正式档；App 被关掉后再打开会接着做
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'store.dart';

typedef CookieProvider = Future<String> Function(String host);
typedef FreeSpace = Future<int?> Function();

/// 每话大小不知道时的估计值（一话约 60 张 × 200KB）
const kGuessChapterBytes = 12 * 1024 * 1024;
/// 手机至少要留这么多空间给系统和其他 App
const kReserveBytes = 300 * 1024 * 1024;

String fmtBytes(int b) => b >= 1024 * 1024 * 1024
    ? '${(b / 1024 / 1024 / 1024).toStringAsFixed(1)} GB'
    : '${(b / 1024 / 1024).toStringAsFixed(0)} MB';

class DlqNetworkDown implements Exception {
  @override
  String toString() => '网络中断';
}

class _BgPaused implements Exception {}

class _JobFailed implements Exception {
  _JobFailed(this.msg);
  final String msg;
  @override
  String toString() => msg;
}

class OfflineDownloader {
  OfflineDownloader({
    required this.store,
    required this.userAgent,
    required this.cookieFor,
    http.Client Function()? clientFactory,
    this.concurrency = 4,
    this.retryDelay = const Duration(seconds: 1),
    this.allowedHosts = const {},
    this.freeSpace,
  }) : _clientFactory = clientFactory ?? http.Client.new;

  /// 查手机剩余空间（null = 查不到，就不检查）
  final FreeSpace? freeSpace;

  final OfflineStore store;
  final String userAgent;
  final CookieProvider cookieFor;
  final http.Client Function() _clientFactory;
  final int concurrency;
  final Duration retryDelay;
  /// 只接受这些网站来的缓存工作（空 = 不限，测试用）
  final Set<String> allowedHosts;

  /// 进度有变化时呼叫（由 App 转给网页）
  void Function(List<Map<String, dynamic>> jobs)? onChange;

  List<Map<String, dynamic>> jobs = [];
  bool _running = false;
  bool _cancel = false;
  bool paused = false; // 没网暂停，连上网后 resume()
  bool bgPaused = false; // App 切到背景：暂停，回到 App 自动继续
  bool get _stop => _cancel || bgPaused;
  Map<String, dynamic>? _cur;

  File get _queueFile => File('${store.root.path}/queue.json');

  Future<void> load() async {
    try {
      if (await _queueFile.exists()) {
        final j = jsonDecode(await _queueFile.readAsString());
        if (j is List) {
          jobs = j.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
        }
      }
    } catch (_) {
      jobs = [];
    }
    // 上次做到一半被关掉：改回排队
    for (final j in jobs) {
      if (j['status'] == 'running') j['status'] = 'queued';
    }
  }

  Future<void> _save() async {
    try {
      final tmp = File('${_queueFile.path}.tmp');
      await tmp.writeAsString(jsonEncode(jobs));
      await tmp.rename(_queueFile.path);
    } catch (_) {}
  }

  static bool _active(Map j) => j['status'] == 'queued' || j['status'] == 'running';

  void _emit() {
    final cb = onChange;
    if (cb != null) cb(snapshot());
  }

  List<Map<String, dynamic>> snapshot() =>
      jobs.where((j) => j['hidden'] != true).map((j) => Map<String, dynamic>.from(j)).toList();

  bool get hasActive => jobs.any(_active);

  /// 网页讯息（跟 Service Worker 版同格式）
  Future<Map<String, dynamic>> message(Map msg, String host) async {
    switch (msg['type']) {
      case 'DLQ_ADD':
        return add((msg['jobs'] as List? ?? const []).whereType<Map>().toList(), host);
      case 'DLQ_STATE':
        return {'ok': true, 'jobs': snapshot(), 'running': _running, 'bgPaused': bgPaused};
      case 'DLQ_PING':
        resume();
        return {'ok': true};
      case 'DLQ_CANCEL':
        return cancel();
      case 'DLQ_ACK':
        final ids = ((msg['ids'] as List?) ?? const []).map((e) => '$e').toSet();
        jobs.removeWhere((j) => ids.contains(j['id']) && !_active(j));
        await _save();
        return {'ok': true};
    }
    return {'ok': false, 'error': 'unknown'};
  }

  Future<Map<String, dynamic>> add(List<Map> add, String host, {bool migrate = false}) async {
    if (allowedHosts.isNotEmpty && !allowedHosts.contains(host)) {
      return {'ok': false, 'error': 'host'};
    }
    final list = add.where((j) => '${j['slug'] ?? ''}'.isNotEmpty && '${j['r2'] ?? ''}'.isNotEmpty).toList();
    if (list.isEmpty) return {'ok': true, 'added': 0};
    if (!migrate) {
      final slug = '${list.first['slug']}';
      final busy = jobs.firstWhere(
          (j) => _active(j) && j['mig'] != true && j['slug'] != slug,
          orElse: () => const {});
      if (busy.isNotEmpty) {
        return {'ok': false, 'busy': true, 'title': busy['mangaTitle'] ?? ''};
      }
    }
    if (!migrate && freeSpace != null) {
      final need = list.fold<int>(0, (s, j) => s + _jobBytes(j)) +
          jobs.where((j) => _active(j) && j['mig'] != true).fold<int>(0, (s, j) => s + _jobBytes(j));
      final free = await freeSpace!();
      if (free != null && free - kReserveBytes < need) {
        return {
          'ok': false,
          'nospace': true,
          'need': need,
          'free': free,
          'msg': '手机空间不够：这次约需 ${fmtBytes(need)}，手机只剩 ${fmtBytes(free)}（要留 ${fmtBytes(kReserveBytes)} 给系统）。请先清理手机空间或少选几话。',
        };
      }
    }
    var seq = jobs.fold<int>(0, (m, j) => ((j['seq'] as num?)?.toInt() ?? 0) > m ? (j['seq'] as num).toInt() : m);
    var n = 0;
    final fresh = <Map<String, dynamic>>[];
    for (final j in list) {
      final id = chapterKeyOf('${j['slug']}', '${j['r2']}');
      final old = jobs.indexWhere((x) => x['id'] == id);
      if (old >= 0) {
        if (_active(jobs[old])) {
          // 搬家工作被使用者亲自加入：改成一般工作
          if (!migrate) jobs[old]['mig'] = false;
          continue;
        }
        jobs.removeAt(old);
      }
      if (migrate && store.has(id)) continue;
      fresh.add({
        'id': id,
        'seq': ++seq,
        'slug': '${j['slug']}',
        'r2': '${j['r2']}',
        'chName': '${j['chName'] ?? ''}',
        'mangaTitle': '${j['mangaTitle'] ?? ''}',
        'cover': '${j['cover'] ?? ''}',
        'order': (j['order'] is num) ? (j['order'] as num).toInt() : 0,
        'bytes': (j['bytes'] is num) ? (j['bytes'] as num).toInt() : 0,
        'host': host,
        'status': 'queued',
        'got': 0,
        'total': 0,
        'count': 0,
        'chapterKey': id,
        'err': '',
        'at': DateTime.now().millisecondsSinceEpoch,
        'mig': migrate,
        'hidden': migrate, // 搬家工作不显示在进度条
      });
      n++;
    }
    if (migrate) {
      jobs.addAll(fresh);
    } else {
      // 使用者新加的排在搬家工作前面
      final firstMig = jobs.indexWhere((j) => j['mig'] == true && j['status'] == 'queued');
      if (firstMig < 0) {
        jobs.addAll(fresh);
      } else {
        jobs.insertAll(firstMig, fresh);
      }
    }
    await _save();
    _emit();
    resume();
    return {'ok': true, 'added': n};
  }

  Future<Map<String, dynamic>> cancel() async {
    final act = jobs.where((j) => _active(j) && j['mig'] != true).toList();
    if (act.isEmpty) return {'ok': true, 'removed': 0};
    if (_cur != null && _cur!['mig'] != true) _cancel = true;
    final ids = act.map((j) => j['id']).toSet();
    jobs.removeWhere((j) => ids.contains(j['id']));
    for (final j in act) {
      if (!store.has(j['id'] as String)) await _removeChapterFiles(j['id'] as String);
    }
    await _save();
    _emit();
    return {'ok': true, 'removed': act.length};
  }

  Future<void> _removeChapterFiles(String key) async {
    final d = store.chapterDir(dirIdOf(key));
    try {
      if (await d.exists()) await d.delete(recursive: true);
    } catch (_) {}
  }

  /// App 切到背景：做完手上这张图就停，工作改回排队
  void pauseForBackground() {
    bgPaused = true;
  }

  /// 回到 App：自动继续
  void resumeForeground() {
    bgPaused = false;
    resume();
  }

  static int _jobBytes(Map j) {
    final b = (j['bytes'] is num) ? (j['bytes'] as num).toInt() : 0;
    return b > 0 ? b : kGuessChapterBytes;
  }

  /// 有排队的就开始做（已经在做就不重复）
  void resume() {
    if (bgPaused) return;
    paused = false;
    if (_running) return;
    if (!jobs.any((j) => j['status'] == 'queued')) return;
    _running = true;
    unawaited(_loop().whenComplete(() {
      _running = false;
    }));
  }

  /// 等目前的工作全部做完（测试用）
  Future<void> idle() async {
    while (_running) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  Future<void> _loop() async {
    final client = _clientFactory();
    try {
      while (!paused && !bgPaused) {
        final i = jobs.indexWhere((j) => j['status'] == 'queued');
        if (i < 0) break;
        final job = jobs[i];
        _cancel = false;
        _cur = job;
        job['status'] = 'running';
        job['err'] = '';
        _emit();
        try {
          await _doJob(client, job);
          if (_cancel) continue;
          job['status'] = 'done';
        } on DlqNetworkDown {
          if (_cancel) continue;
          job['status'] = 'queued';
          paused = true;
        } on _BgPaused {
          if (_cancel) continue;
          job['status'] = 'queued';
        } on _JobFailed catch (e) {
          if (_cancel) continue;
          job['status'] = 'failed';
          job['err'] = e.msg;
        } catch (e) {
          if (_cancel) continue;
          job['status'] = 'failed';
          job['err'] = _shortErr(e);
        } finally {
          _cur = null;
        }
        job['at'] = DateTime.now().millisecondsSinceEpoch;
        // 搬家工作做完就从队列拿掉（不在进度条显示结果）
        if (job['mig'] == true && job['status'] == 'done') jobs.remove(job);
        await _save();
        _emit();
      }
    } finally {
      client.close();
    }
  }

  static String _shortErr(Object e) {
    final s = e is FileSystemException
        ? ((e.osError?.errorCode == 28) ? '手机空间不够' : '写入失败')
        : '$e';
    return s.length > 80 ? s.substring(0, 80) : s;
  }

  static bool _isNetErr(Object e) =>
      e is SocketException ||
      e is TimeoutException ||
      e is HandshakeException ||
      e is http.ClientException;

  Map<String, String> _headers(String host, {String? cookie}) => {
        'User-Agent': userAgent,
        'Referer': 'https://$host/',
        if (cookie != null && cookie.isNotEmpty) 'Cookie': cookie,
      };

  Future<void> _doJob(http.Client client, Map<String, dynamic> job) async {
    final host = job['host'] as String;
    final key = job['id'] as String;
    // 1) 图片清单（网站检查权限）
    final listUrl = Uri.https(host, '/reader.php', {
      'slug': job['slug'],
      'ch': job['r2'],
      'cache_images_json': '1',
    });
    http.Response r;
    try {
      final cookie = await cookieFor(host);
      r = await client
          .get(listUrl, headers: _headers(host, cookie: cookie))
          .timeout(const Duration(seconds: 20));
    } catch (e) {
      if (_isNetErr(e)) throw DlqNetworkDown();
      rethrow;
    }
    if (r.statusCode != 200) throw _JobFailed('取得清单失败（${r.statusCode}）');
    try {
      store.seeTime(HttpDate.parse(r.headers['date'] ?? '').millisecondsSinceEpoch);
    } catch (_) {}
    Map data;
    try {
      data = jsonDecode(utf8.decode(r.bodyBytes)) as Map;
    } catch (_) {
      throw _JobFailed('清单格式错误');
    }
    if (data['error'] == 'no_access') throw _JobFailed('没有阅读权限');
    if (data['error'] == 'adult_confirmation_required') throw _JobFailed('需要先确认已满 18 岁');
    final urls = ((data['images'] as List?) ?? const []).map((e) => '$e').toList();
    if (urls.isEmpty) throw _JobFailed('暂无图片');
    if (!urls.every(isAllowedImageHost)) throw _JobFailed('图片网址不正确');
    if (freeSpace != null) {
      final need = (data['bytes'] is num && (data['bytes'] as num) > 0)
          ? (data['bytes'] as num).toInt()
          : urls.length * 200 * 1024;
      final free = await freeSpace!();
      if (free != null && free - kReserveBytes < need) {
        final msg = '手机空间不够（只剩 ${fmtBytes(free)}）';
        // 后面排队的也不做了，免得把手机塞满
        for (final j in jobs) {
          if (j != job && j['status'] == 'queued' && j['mig'] != true) {
            j['status'] = 'failed';
            j['err'] = msg;
          }
        }
        throw _JobFailed(msg);
      }
    }
    job['total'] = urls.length;
    job['got'] = 0;
    _emit();

    // 2) 下载图片
    final dirId = dirIdOf(key);
    final dir = store.chapterDir(dirId);
    await dir.create(recursive: true);
    final files = List<String>.generate(urls.length, (i) => _fileName(i, urls[i]));
    final sizes = List<int>.filled(urls.length, 0);
    var next = 0;
    Object? fatal;
    var lastEmit = DateTime.now();

    Future<void> worker() async {
      while (fatal == null && !_stop) {
        final i = next++;
        if (i >= urls.length) return;
        try {
          sizes[i] = await _fetchImage(client, urls[i], File('${dir.path}/${files[i]}'), host);
          job['got'] = (job['got'] as int) + 1;
          final now = DateTime.now();
          if (now.difference(lastEmit).inMilliseconds > 400) {
            lastEmit = now;
            _emit();
          }
        } catch (e) {
          fatal ??= e;
        }
      }
    }

    await Future.wait(List.generate(concurrency, (_) => worker()));
    if (_cancel) {
      if (!store.has(key)) await _removeChapterFiles(key);
      return;
    }
    if (bgPaused) throw _BgPaused(); // 已下载的图保留，回来接着做
    if (fatal != null) {
      if (_isNetErr(fatal!)) throw DlqNetworkDown();
      if (fatal is FileSystemException) throw _JobFailed(_shortErr(fatal!));
      throw fatal!;
    }

    // 3) 封面（失败不影响）
    final coverFile = await _fetchCover(client, job, host);

    // 4) 写进书架
    final grants = (data['grants'] is List) ? data['grants'] as List : const [{'t': 'free'}];
    final uid = (data['uid'] as num?)?.toInt() ?? 0;
    if (uid > 0 && data['vipExp'] is num) {
      store.vip['$uid'] = (data['vipExp'] as num).toInt();
      store.lastUid = uid;
    }
    await store.putChapter(key, {
      'slug': job['slug'],
      'r2': job['r2'],
      'name': job['chName'],
      'mangaTitle': job['mangaTitle'],
      'cover': job['cover'],
      'coverFile': coverFile,
      'order': job['order'],
      'dir': dirId,
      'files': files,
      'urls': urls,
      'bytes': sizes.fold<int>(0, (s, v) => s + v),
      'at': DateTime.now().millisecondsSinceEpoch,
      'grants': grants,
      'uid': uid,
    });
    job['count'] = urls.length;
    job['got'] = urls.length;
  }

  static String _fileName(int i, String url) {
    final p = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    final m = RegExp(r'\.(webp|jpe?g|png|gif|avif)$').firstMatch(p);
    final ext = m == null ? 'img' : m.group(1)!;
    return '${(i + 1).toString().padLeft(3, '0')}.$ext';
  }

  /// 下载一张图：已有正式档就跳过；失败重试 3 次
  Future<int> _fetchImage(http.Client client, String url, File out, String host) async {
    if (await out.exists()) {
      final len = await out.length();
      if (len > 0) return len;
    }
    Object? last;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (_cancel) throw _JobFailed('已取消');
      if (attempt > 0 && bgPaused) throw _BgPaused();
      if (attempt > 0) await Future<void>.delayed(retryDelay * attempt);
      try {
        final r = await client
            .get(Uri.parse(url), headers: _headers(host))
            .timeout(const Duration(seconds: 40));
        if (r.statusCode != 200) {
          last = _JobFailed('图片下载失败（${r.statusCode}）');
          if (r.statusCode == 403 || r.statusCode == 404) break;
          continue;
        }
        if (_cancel) throw _JobFailed('已取消');
        final ct = (r.headers['content-type'] ?? '').toLowerCase();
        final body = r.bodyBytes;
        final cl = int.tryParse(r.headers['content-length'] ?? '');
        if (!ct.startsWith('image/') || body.isEmpty || (cl != null && cl != body.length)) {
          last = _JobFailed('图片内容不完整');
          continue;
        }
        final part = File('${out.path}.part');
        await part.writeAsBytes(body, flush: true);
        await part.rename(out.path);
        return body.length;
      } on FileSystemException {
        rethrow;
      } catch (e) {
        last = e;
      }
    }
    throw last ?? _JobFailed('图片下载失败');
  }

  Future<String> _fetchCover(http.Client client, Map job, String host) async {
    final cover = '${job['cover'] ?? ''}';
    if (cover.isEmpty) return '';
    final url = Uri.tryParse(cover.startsWith('/') ? 'https://$host$cover' : cover);
    if (url == null || url.scheme != 'https') return '';
    final base = 'covers/${dirIdOf('cover:${job['slug']}')}';
    try {
      for (final e in const ['webp', 'jpg', 'png', 'gif']) {
        final f = File('${store.root.path}/$base.$e');
        if (await f.exists() && await f.length() > 0) return '$base.$e';
      }
      final r = await client.get(url, headers: _headers(host)).timeout(const Duration(seconds: 20));
      final ct = (r.headers['content-type'] ?? '').toLowerCase();
      if (r.statusCode != 200 || !ct.startsWith('image/') || r.bodyBytes.isEmpty) return '';
      final ext = ct.contains('webp') ? 'webp' : ct.contains('png') ? 'png' : ct.contains('gif') ? 'gif' : 'jpg';
      final name = '$base.$ext';
      final f = File('${store.root.path}/$name');
      await f.parent.create(recursive: true);
      final part = File('${f.path}.part');
      await part.writeAsBytes(r.bodyBytes, flush: true);
      await part.rename(f.path);
      return name;
    } catch (_) {
      return '';
    }
  }
}
