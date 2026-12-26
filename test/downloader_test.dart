import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:manga_xiaomao/offline/downloader.dart';
import 'package:manga_xiaomao/offline/store.dart';

const host = 'manga.go-now.uk';

List<int> img(int n) => List<int>.generate(100 + n, (i) => (i * 7 + n) & 255);

void main() {
  late Directory tmp;
  late OfflineStore store;
  late List<http.Request> reqs;
  // 可调整的假网站
  late Map<String, dynamic> listBody;
  late Future<http.Response> Function(http.Request) imageHandler;
  Completer<void>? gate;
  var netDown = false;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('mxm_dl_');
    store = OfflineStore(Directory('${tmp.path}/offline'));
    await store.load();
    reqs = [];
    netDown = false;
    gate = null;
    listBody = {
      'ok': true,
      'images': [
        'https://img.come100.com/m/1/001.webp',
        'https://img.come100.com/m/1/002.webp',
        'https://img.come100.com/m/1/003.webp',
      ],
      'grants': [
        {'t': 'vip'}
      ],
      'uid': 7,
      'vipExp': DateTime.utc(2099).millisecondsSinceEpoch,
    };
    imageHandler = (r) async {
      final n = int.parse(r.url.pathSegments.last.split('.').first);
      final b = img(n);
      return http.Response.bytes(b, 200, headers: {'content-type': 'image/webp', 'content-length': '${b.length}'});
    };
  });
  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  OfflineDownloader mk() => OfflineDownloader(
        store: store,
        userAgent: 'UA MangaXiaomaoApp/2.4.0',
        cookieFor: (h) async => 'manga_user=abc',
        retryDelay: Duration.zero,
        allowedHosts: {host},
        clientFactory: () => MockClient((r) async {
          reqs.add(r);
          if (netDown) throw const SocketException('down');
          if (r.url.path == '/reader.php') {
            if (gate != null) await gate!.future;
            return http.Response(jsonEncode(listBody), 200,
                headers: {'content-type': 'application/json', 'date': HttpDate.format(DateTime.now().toUtc())});
          }
          return imageHandler(r);
        }),
      );

  Map<String, dynamic> job(String slug, String r2) =>
      {'slug': slug, 'r2': r2, 'chName': '第$r2话', 'mangaTitle': '漫画$slug', 'cover': '', 'order': int.tryParse(r2) ?? 0};

  test('下载一话：档案内容与网站一模一样、带 Referer 与登录', () async {
    final d = mk();
    final r = await d.add([job('m', '1')], host);
    expect(r['ok'], true);
    await d.idle();
    expect(d.jobs.single['status'], 'done');
    final c = store.chapters['m|1'] as Map;
    expect((c['files'] as List).length, 3);
    for (var i = 1; i <= 3; i++) {
      final f = File('${store.chapterDir(c['dir'] as String).path}/00$i.webp');
      expect(await f.readAsBytes(), img(i));
    }
    expect(c['bytes'], img(1).length + img(2).length + img(3).length);
    expect(c['grants'], [
      {'t': 'vip'}
    ]);
    final list = reqs.firstWhere((q) => q.url.path == '/reader.php');
    expect(list.headers['Cookie'], 'manga_user=abc');
    expect(list.url.host, host);
    final im = reqs.firstWhere((q) => q.url.host == 'img.come100.com');
    expect(im.headers['Referer'], 'https://$host/');
    expect(im.headers.containsKey('Cookie'), false); // 图片请求不带登录 Cookie
    // 没有留下暂存档
    final left = store.chapterDir(c['dir'] as String).listSync().where((e) => e.path.endsWith('.part'));
    expect(left, isEmpty);
  });

  test('一次只能缓存一部：另一部要等', () async {
    gate = Completer();
    final d = mk();
    await d.add([job('m', '1'), job('m', '2')], host);
    final r = await d.add([job('x', '1')], host);
    expect(r['busy'], true);
    expect(r['title'], '漫画m');
    // 同一部可以再加
    expect((await d.add([job('m', '3')], host))['ok'], true);
    gate!.complete();
    await d.idle();
    expect(d.jobs.where((j) => j['status'] == 'done').length, 3);
    expect((await d.add([job('x', '1')], host))['ok'], true);
    await d.idle();
  });

  test('不认识的网站送来的工作不接受', () async {
    final d = mk();
    final r = await d.add([job('m', '1')], 'evil.example');
    expect(r['ok'], false);
    expect(d.jobs, isEmpty);
  });

  test('没有权限：标示失败，不会存进书架', () async {
    listBody = {'ok': false, 'error': 'no_access', 'images': []};
    final d = mk();
    await d.add([job('m', '1')], host);
    await d.idle();
    expect(d.jobs.single['status'], 'failed');
    expect(d.jobs.single['err'], '没有阅读权限');
    expect(store.has('m|1'), false);
  });

  test('图片网址不是 Cloudflare 图片网址：拒绝', () async {
    listBody['images'] = ['https://evil.example/a.webp'];
    final d = mk();
    await d.add([job('m', '1')], host);
    await d.idle();
    expect(d.jobs.single['status'], 'failed');
  });

  test('断网：暂停排队，连上网后接着做完', () async {
    netDown = true;
    final d = mk();
    await d.add([job('m', '1')], host);
    await d.idle();
    expect(d.jobs.single['status'], 'queued');
    expect(d.paused, true);
    netDown = false;
    d.resume();
    await d.idle();
    expect(d.jobs.single['status'], 'done');
  });

  test('图片下载到一半断网：再做时已下载的不重抓', () async {
    imageHandler = (r) async {
      if (r.url.path.endsWith('003.webp')) throw const SocketException('down');
      final n = int.parse(r.url.pathSegments.last.split('.').first);
      final b = img(n);
      return http.Response.bytes(b, 200, headers: {'content-type': 'image/webp'});
    };
    final d = OfflineDownloader(
      store: store,
      userAgent: 'UA',
      cookieFor: (h) async => '',
      retryDelay: Duration.zero,
      concurrency: 1,
      clientFactory: () => MockClient((r) async {
        reqs.add(r);
        if (r.url.path == '/reader.php') return http.Response(jsonEncode(listBody), 200);
        return imageHandler(r);
      }),
    );
    await d.add([job('m', '1')], host);
    await d.idle();
    // 第 3 张重试 3 次都断：当作断网暂停
    expect(d.jobs.single['status'], 'queued');
    final before = reqs.where((q) => q.url.host == 'img.come100.com').length;
    imageHandler = (r) async {
      final n = int.parse(r.url.pathSegments.last.split('.').first);
      return http.Response.bytes(img(n), 200, headers: {'content-type': 'image/webp'});
    };
    d.resume();
    await d.idle();
    expect(d.jobs.single['status'], 'done');
    final after = reqs.where((q) => q.url.host == 'img.come100.com').length;
    expect(after - before, 1); // 只补抓第 3 张
  });

  test('图片 403：失败，不存进书架', () async {
    imageHandler = (r) async => http.Response('no', 403, headers: {'content-type': 'text/html'});
    final d = mk();
    await d.add([job('m', '1')], host);
    await d.idle();
    expect(d.jobs.single['status'], 'failed');
    expect(store.has('m|1'), false);
  });

  test('图片不完整（长度不符）会重试', () async {
    var n3 = 0;
    imageHandler = (r) async {
      final n = int.parse(r.url.pathSegments.last.split('.').first);
      final b = img(n);
      if (n == 3 && n3++ == 0) {
        return http.Response.bytes(b.sublist(0, 10), 200, headers: {'content-type': 'image/webp', 'content-length': '${b.length}'});
      }
      return http.Response.bytes(b, 200, headers: {'content-type': 'image/webp'});
    };
    final d = mk();
    await d.add([job('m', '1')], host);
    await d.idle();
    expect(d.jobs.single['status'], 'done');
    final c = store.chapters['m|1'] as Map;
    expect(await File('${store.chapterDir(c['dir'] as String).path}/003.webp').readAsBytes(), img(3));
  });

  test('取消：清掉做到一半的档案与排队', () async {
    final hold = Completer<void>();
    imageHandler = (r) async {
      await hold.future;
      return http.Response.bytes(img(1), 200, headers: {'content-type': 'image/webp'});
    };
    final d = mk();
    await d.add([job('m', '1'), job('m', '2')], host);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final r = await d.cancel();
    expect(r['removed'], 2);
    hold.complete();
    await d.idle();
    expect(d.jobs, isEmpty);
    expect(store.has('m|1'), false);
    expect(await store.chapterDir(dirIdOf('m|1')).exists(), false);
  });

  test('App 关掉再开：队列还在，接着做', () async {
    gate = Completer();
    final d = mk();
    await d.add([job('m', '1')], host);
    // 模拟 App 被关掉：另一个下载器读同一个队列档
    final d2 = mk();
    await d2.load();
    expect(d2.jobs.single['status'], 'queued');
    gate!.complete();
    await d.idle();
    d2.resume();
    await d2.idle();
    expect(store.has('m|1'), true);
  });

  test('旧缓存搬家：不显示在进度条，使用者新加的排前面', () async {
    gate = Completer();
    final d = mk();
    await d.add([job('old', '1'), job('old2', '1')], host, migrate: true);
    expect(d.snapshot(), isEmpty);
    // 搬家中也能加别部漫画
    final r = await d.add([job('new', '1')], host);
    expect(r['ok'], true);
    gate!.complete();
    await d.idle();
    expect(store.has('new|1') && store.has('old|1') && store.has('old2|1'), true);
    // 搬家做完的从队列拿掉，使用者的留着等网页确认
    expect(d.jobs.map((j) => j['slug']).toList(), ['new']);
  });

  test('DLQ 讯息格式跟网站版一样', () async {
    final d = mk();
    final r = await d.message({'type': 'DLQ_ADD', 'jobs': [job('m', '1')]}, host);
    expect(r['ok'], true);
    await d.idle();
    final st = await d.message({'type': 'DLQ_STATE'}, host);
    final j = (st['jobs'] as List).single as Map;
    for (final k in ['id', 'slug', 'r2', 'chName', 'mangaTitle', 'status', 'got', 'total', 'count', 'chapterKey', 'err', 'at']) {
      expect(j.containsKey(k), true, reason: k);
    }
    await d.message({'type': 'DLQ_ACK', 'ids': [j['id']]}, host);
    expect(d.jobs, isEmpty);
  });

  test('手机空间不够：不开始，告诉使用者需要多少', () async {
    final d = OfflineDownloader(
      store: store,
      userAgent: 'UA',
      cookieFor: (h) async => '',
      freeSpace: () async => 400 * 1024 * 1024, // 只剩 400MB（要留 300MB）
      clientFactory: () => MockClient((r) async => http.Response('', 500)),
    );
    final j = job('m', '1')..['bytes'] = 150 * 1024 * 1024;
    final r = await d.add([j], host);
    expect(r['ok'], false);
    expect(r['nospace'], true);
    expect('${r['msg']}', contains('手机空间不够'));
    expect(d.jobs, isEmpty);
    // 小的可以
    final small = job('m', '2')..['bytes'] = 20 * 1024 * 1024;
    expect((await d.add([small], host))['ok'], true);
  });

  test('下载中空间变不够：这话和后面排队的都停下并说明', () async {
    var free = 2000 * 1024 * 1024;
    listBody['bytes'] = 500 * 1024 * 1024;
    final d = OfflineDownloader(
      store: store,
      userAgent: 'UA',
      cookieFor: (h) async => '',
      retryDelay: Duration.zero,
      freeSpace: () async => free,
      clientFactory: () => MockClient((r) async {
        if (r.url.path == '/reader.php') return http.Response(jsonEncode(listBody), 200);
        return imageHandler(r);
      }),
    );
    await d.add([job('m', '1'), job('m', '2')], host);
    free = 600 * 1024 * 1024; // 别的 App 吃掉空间
    await d.idle();
    expect(d.jobs.every((j) => j['status'] == 'failed'), true);
    expect('${d.jobs.first['err']}', contains('手机空间不够'));
    expect(store.has('m|1'), false);
  });

  test('切到别的 App 暂停，回来接着做，已下载的不重抓', () async {
    final hold = Completer<void>();
    var calls = 0;
    imageHandler = (r) async {
      calls++;
      if (calls == 2) await hold.future;
      final n = int.parse(r.url.pathSegments.last.split('.').first);
      return http.Response.bytes(img(n), 200, headers: {'content-type': 'image/webp'});
    };
    final d = OfflineDownloader(
      store: store,
      userAgent: 'UA',
      cookieFor: (h) async => '',
      retryDelay: Duration.zero,
      concurrency: 1,
      clientFactory: () => MockClient((r) async {
        reqs.add(r);
        if (r.url.path == '/reader.php') return http.Response(jsonEncode(listBody), 200);
        return imageHandler(r);
      }),
    );
    await d.add([job('m', '1')], host);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    d.pauseForBackground();
    hold.complete();
    await d.idle();
    expect(d.jobs.single['status'], 'queued');
    expect(store.has('m|1'), false);
    d.resume(); // 背景中不会自己开始
    await d.idle();
    expect(d.jobs.single['status'], 'queued');
    d.resumeForeground();
    await d.idle();
    expect(d.jobs.single['status'], 'done');
    expect(reqs.where((q) => q.url.host == 'img.come100.com').length, 3);
  });
}
