import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:manga_xiaomao/offline/asset_file.dart';

void main() {
  late Directory tmp;
  late String root;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('mxm_asset_');
    root = '${tmp.path}/offline';
    await Directory('$root/c/abc').create(recursive: true);
    await File('$root/c/abc/001.webp').writeAsBytes([1, 2, 3]);
    await Directory('$root/_ui').create(recursive: true);
    await File('$root/_ui/index.html').writeAsString('<h1>x</h1>');
    await File('${tmp.path}/secret.txt').writeAsString('secret');
  });
  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  test('读得到书架里的图片和页面', () async {
    final a = await readOfflineAsset(root, 'c/abc/001.webp');
    expect(a!.mime, 'image/webp');
    expect(a.bytes, [1, 2, 3]);
    final h = await readOfflineAsset(root, '/_ui/index.html?x=1#r=a');
    expect(h!.mime, 'text/html');
  });

  test('不能读到资料夹外面', () async {
    for (final p in ['../secret.txt', 'c/../../secret.txt', '%2E%2E/secret.txt', 'c/abc/../../../secret.txt', '..\\secret.txt', '']) {
      expect(await readOfflineAsset(root, p), isNull, reason: p);
    }
  });

  test('没有的档案回传空', () async {
    expect(await readOfflineAsset(root, 'c/abc/999.webp'), isNull);
  });
}
