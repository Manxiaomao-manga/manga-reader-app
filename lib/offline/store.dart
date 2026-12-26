// App 自己的离线书架（2.4.0）
//
// 图片存在手机内 App 专用资料夹：<support>/offline/c/<目录>/001.webp …
// 目录档 index.json 记录每一话的漫画名、章节名、档名、大小、下载时间、阅读权限。
// 跟网址无关：线路1、线路2、没网时看到的是同一个书架。
//
// 阅读权限（grants）：
//   free       免费章节：永久
//   purchased  已购买（含用券）：永久
//   until      限时免费：到期前
//   vip        靠 VIP 看的：该账号 VIP 未到期才可看；续费后连网验证一次即可再看
// 时间用「看过的最大时间」防止把手机时间调回去。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

const kAssetHost = 'appassets.androidplatform.net';
const kAssetBase = 'https://$kAssetHost/offline';

String chapterKeyOf(String slug, String r2) => '$slug|$r2';

/// 章节资料夹名：固定长度、只含 0-9a-f，避免特殊字元。
String dirIdOf(String key) =>
    sha1.convert(utf8.encode(key)).toString().substring(0, 20);

/// 图片网址统一成「原始网址」：img-2/img-cn 的 /i/、/c/ 还原成 img/connect。
String canonicalImageUrl(String url) {
  final u = Uri.tryParse(url);
  if (u == null || !u.hasScheme) return url;
  final h = u.host.toLowerCase();
  if (h == 'img-2.come100.com' || h == 'img-cn.come100.com') {
    final p = u.path;
    if (p.startsWith('/i/')) {
      return 'https://img.come100.com${p.substring(2)}';
    }
    if (p.startsWith('/c/')) {
      return 'https://connect.come100.com${p.substring(2)}';
    }
  }
  return 'https://$h${u.path}';
}

bool isAllowedImageHost(String url) {
  final h = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  return h == 'img.come100.com' || h == 'connect.come100.com';
}

class OfflineStore {
  OfflineStore(this.root, {DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final Directory root;
  final DateTime Function() _clock;

  Map<String, dynamic> chapters = {};
  Map<String, int> vip = {}; // uid -> VIP 到期（毫秒）
  int maxSeen = 0;
  int lastUid = 0;
  int legacyCount = 0; // 旧版（浏览器）缓存还没搬完的话数
  int lastCheck = 0; // 上次连网验证权限的时间

  Future<void> _lock = Future.value();

  File get _indexFile => File('${root.path}/index.json');
  Directory chapterDir(String dirId) => Directory('${root.path}/c/$dirId');
  Directory get coverDir => Directory('${root.path}/covers');

  Future<T> _locked<T>(Future<T> Function() f) {
    final c = Completer<T>();
    _lock = _lock.then((_) async {
      try {
        c.complete(await f());
      } catch (e, s) {
        c.completeError(e, s);
      }
    });
    return c.future;
  }

  Future<void> load() => _locked(() async {
        await root.create(recursive: true);
        try {
          if (await _indexFile.exists()) {
            final j = jsonDecode(await _indexFile.readAsString());
            if (j is Map<String, dynamic>) {
              chapters = Map<String, dynamic>.from(j['chapters'] ?? {});
              vip = Map<String, dynamic>.from(j['vip'] ?? {})
                  .map((k, v) => MapEntry(k, (v as num).toInt()));
              maxSeen = (j['maxSeen'] as num?)?.toInt() ?? 0;
              lastUid = (j['lastUid'] as num?)?.toInt() ?? 0;
              legacyCount = (j['legacyCount'] as num?)?.toInt() ?? 0;
              lastCheck = (j['lastCheck'] as num?)?.toInt() ?? 0;
            }
          }
        } catch (_) {
          // 目录档坏掉：保留旧档备查，从空书架开始（图片档还在，重新缓存会直接沿用）
          try {
            await _indexFile.rename('${_indexFile.path}.bad');
          } catch (_) {}
          chapters = {};
        }
      });

  Future<void> _saveNow() async {
    final tmp = File('${_indexFile.path}.tmp');
    await tmp.writeAsString(jsonEncode({
      'v': 1,
      'chapters': chapters,
      'vip': vip,
      'maxSeen': maxSeen,
      'lastUid': lastUid,
      'legacyCount': legacyCount,
      'lastCheck': lastCheck,
    }));
    await tmp.rename(_indexFile.path);
  }

  Future<void> save() => _locked(_saveNow);

  /// 现在时间（不会比看过的最大时间早）
  int now() {
    final n = _clock().millisecondsSinceEpoch;
    return n > maxSeen ? n : maxSeen;
  }

  void seeTime(int ms) {
    if (ms > maxSeen) maxSeen = ms;
  }

  /// 这一话现在能不能看；不能看时回传原因
  String? lockReason(Map<String, dynamic> ch) {
    final raw = ch['grants'];
    if (raw == null) return null; // 没有权限资料的旧资料：当作可看
    final grants = raw as List;
    // 服务器验证过、回空阵列＝现在没有任何方式可看（2026-12-26 修：原本当成旧资料放行）
    if (grants.isEmpty) return 'none';
    final t = now();
    final uid = (ch['uid'] as num?)?.toInt() ?? 0;
    var hadVip = false, hadUntil = false;
    for (final g in grants) {
      if (g is! Map) continue;
      switch (g['t']) {
        case 'free':
        case 'purchased':
          return null;
        case 'until':
          hadUntil = true;
          if (((g['u'] as num?) ?? 0) > t) return null;
          break;
        case 'vip':
          hadVip = true;
          if ((vip['$uid'] ?? 0) > t) return null;
          break;
      }
    }
    // 没登录（或登出）时验证的：不知道是谁，靠 VIP 的先锁住，请他登录
    if (hadVip) return uid > 0 ? 'vip' : 'none';
    if (hadUntil) return 'until';
    return 'none';
  }

  static String lockText(String? r) {
    switch (r) {
      case 'vip':
        return 'VIP 已到期：续费后连网打开 App 一次，就能继续看';
      case 'until':
        return '限时免费已结束：购买或开通 VIP 后连网打开 App 一次，就能继续看';
      case 'none':
        return '目前没有阅读权限：连网登录后会自动重新验证';
    }
    return '';
  }

  bool has(String key) => chapters.containsKey(key);

  Future<void> putChapter(String key, Map<String, dynamic> ch) =>
      _locked(() async {
        chapters[key] = ch;
        await _saveNow();
      });

  Future<int> deleteKeys(Iterable<String> keys) => _locked(() async {
        var n = 0;
        for (final k in keys.toList()) {
          final ch = chapters.remove(k);
          if (ch == null) continue;
          n++;
          final d = chapterDir(ch['dir'] as String);
          try {
            if (await d.exists()) await d.delete(recursive: true);
          } catch (_) {}
        }
        await _deleteUnusedCovers();
        await _saveNow();
        return n;
      });

  Future<void> clearAll() => _locked(() async {
        chapters = {};
        for (final d in [Directory('${root.path}/c'), coverDir]) {
          try {
            if (await d.exists()) await d.delete(recursive: true);
          } catch (_) {}
        }
        await _saveNow();
      });

  Future<void> _deleteUnusedCovers() async {
    final used = chapters.values
        .map((c) => (c as Map)['coverFile'] as String? ?? '')
        .where((f) => f.isNotEmpty)
        .toSet();
    if (!await coverDir.exists()) return;
    await for (final f in coverDir.list()) {
      final name = f.uri.pathSegments.isEmpty ? '' : f.uri.pathSegments.last;
      if (!used.contains('covers/$name')) {
        try {
          await f.delete();
        } catch (_) {}
      }
    }
  }

  /// 连网验证后更新：账号 VIP 到期日、每一话的权限
  Future<void> applyCheck({
    required int uid,
    required int vipExp,
    required int serverNow,
    required Map<String, List> grants,
  }) =>
      _locked(() async {
        seeTime(serverNow);
        lastUid = uid;
        lastCheck = now();
        if (uid > 0) vip['$uid'] = vipExp;
        grants.forEach((key, g) {
          final ch = chapters[key];
          if (ch is Map) {
            ch['grants'] = g;
            ch['uid'] = uid;
          }
        });
        await _saveNow();
      });

  Future<void> setLegacyCount(int n) => _locked(() async {
        if (legacyCount == n) return;
        legacyCount = n;
        await _saveNow();
      });

  int get totalBytes => chapters.values
      .fold<int>(0, (s, c) => s + (((c as Map)['bytes'] as num?)?.toInt() ?? 0));

  String fileUrl(String dirId, String file) => '$kAssetBase/c/$dirId/$file';

  /// 给网站书架用（格式跟浏览器版 mxm_dl_meta 一样，多了 locked/bytes）
  Map<String, dynamic> siteMeta() {
    final out = <String, dynamic>{};
    chapters.forEach((k, v) {
      final c = v as Map;
      final r = lockReason(Map<String, dynamic>.from(c));
      out[k] = {
        'mangaTitle': c['mangaTitle'] ?? '',
        'mangaSlug': c['slug'] ?? '',
        'coverUrl': c['cover'] ?? '',
        'chapterTitle': c['name'] ?? '',
        'chapterR2': c['r2'] ?? '',
        'count': (c['files'] as List?)?.length ?? 0,
        'bytes': c['bytes'] ?? 0,
        'order': c['order'] ?? 0,
        'downloadedAt':
            DateTime.fromMillisecondsSinceEpoch(((c['at'] as num?) ?? 0).toInt())
                .toUtc()
                .toIso8601String(),
        'locked': r != null,
        'lockText': lockText(r),
      };
    });
    return out;
  }

  /// 在线阅读时用：原始图片网址 → 手机里的档案网址（没有权限就不给）
  Map<String, String>? localMap(String slug, String r2) {
    final c = chapters[chapterKeyOf(slug, r2)];
    if (c is! Map) return null;
    if (lockReason(Map<String, dynamic>.from(c)) != null) return null;
    final urls = (c['urls'] as List).cast<String>();
    final files = (c['files'] as List).cast<String>();
    final m = <String, String>{};
    for (var i = 0; i < urls.length && i < files.length; i++) {
      m[canonicalImageUrl(urls[i])] = fileUrl(c['dir'] as String, files[i]);
    }
    return m;
  }

  /// 离线书架页面用
  Map<String, dynamic> libraryView() {
    final groups = <String, Map<String, dynamic>>{};
    chapters.forEach((k, v) {
      final c = v as Map;
      final slug = (c['slug'] ?? '') as String;
      final g = groups.putIfAbsent(
          slug,
          () => {
                'slug': slug,
                'title': c['mangaTitle'] ?? '',
                'cover': (c['coverFile'] ?? '') == ''
                    ? ''
                    : '$kAssetBase/${c['coverFile']}',
                'latest': 0,
                'chapters': <Map<String, dynamic>>[],
              });
      final r = lockReason(Map<String, dynamic>.from(c));
      final at = ((c['at'] as num?) ?? 0).toInt();
      if (at > (g['latest'] as int)) g['latest'] = at;
      (g['chapters'] as List).add({
        'key': k,
        'name': c['name'] ?? '',
        'order': c['order'] ?? 0,
        'count': (c['files'] as List?)?.length ?? 0,
        'bytes': c['bytes'] ?? 0,
        'locked': r != null,
        'lockText': lockText(r),
      });
    });
    final list = groups.values.toList()
      ..sort((a, b) => (b['latest'] as int).compareTo(a['latest'] as int));
    for (final g in list) {
      (g['chapters'] as List).sort((a, b) =>
          ((a as Map)['order'] as num).compareTo((b as Map)['order'] as num));
    }
    return {
      'mangas': list,
      'totalBytes': totalBytes,
      'legacyCount': legacyCount,
    };
  }

  /// 离线阅读一话
  Map<String, dynamic> chapterView(String key) {
    final c = chapters[key];
    if (c is! Map) return {'ok': false, 'msg': '这一话不在离线书架'};
    final r = lockReason(Map<String, dynamic>.from(c));
    if (r != null) return {'ok': false, 'locked': true, 'msg': lockText(r)};
    final slug = c['slug'];
    final same = chapters.entries
        .where((e) => (e.value as Map)['slug'] == slug)
        .toList()
      ..sort((a, b) => (((a.value as Map)['order'] ?? 0) as num)
          .compareTo(((b.value as Map)['order'] ?? 0) as num));
    final i = same.indexWhere((e) => e.key == key);
    return {
      'ok': true,
      'key': key,
      'title': c['mangaTitle'] ?? '',
      'name': c['name'] ?? '',
      'slug': slug,
      'r2': c['r2'],
      'images': (c['files'] as List)
          .map((f) => fileUrl(c['dir'] as String, f as String))
          .toList(),
      'prev': i > 0 ? same[i - 1].key : null,
      'next': i >= 0 && i < same.length - 1 ? same[i + 1].key : null,
    };
  }
}
