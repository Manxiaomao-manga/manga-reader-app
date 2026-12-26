import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:manga_xiaomao/offline/store.dart';

void main() {
  late Directory tmp;
  late DateTime now;
  OfflineStore mk() => OfflineStore(Directory('${tmp.path}/offline'), clock: () => now);

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('mxm_store_');
    now = DateTime.utc(2027, 1, 10);
  });
  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Map<String, dynamic> ch(List grants, {int uid = 7, String slug = 'a', String r2 = '1', int order = 0}) => {
        'slug': slug,
        'r2': r2,
        'name': '第$r2话',
        'mangaTitle': '测试',
        'cover': '',
        'coverFile': '',
        'order': order,
        'dir': dirIdOf(chapterKeyOf(slug, r2)),
        'files': ['001.webp'],
        'urls': ['https://img.come100.com/a/$r2/001.webp'],
        'bytes': 10,
        'at': now.millisecondsSinceEpoch,
        'grants': grants,
        'uid': uid,
      };

  test('免费、已购买永久可看', () async {
    final s = mk();
    await s.load();
    expect(s.lockReason(ch([{'t': 'free'}])), isNull);
    expect(s.lockReason(ch([{'t': 'purchased'}])), isNull);
    now = DateTime.utc(2035);
    expect(s.lockReason(ch([{'t': 'purchased'}])), isNull);
  });

  test('VIP 到期就锁住，续费后连网验证又能看，档案不删', () async {
    final s = mk();
    await s.load();
    s.vip['7'] = DateTime.utc(2027, 1, 11).millisecondsSinceEpoch;
    final c = ch([{'t': 'vip'}]);
    await s.putChapter('a|1', c);
    expect(s.lockReason(c), isNull);
    now = DateTime.utc(2027, 1, 12); // 过期
    expect(s.lockReason(c), 'vip');
    expect(s.localMap('a', '1'), isNull);
    expect(s.chapterView('a|1')['locked'], true);
    expect(s.has('a|1'), true);
    // 续费：网站回传新的到期日
    await s.applyCheck(
        uid: 7,
        vipExp: DateTime.utc(2027, 2, 12).millisecondsSinceEpoch,
        serverNow: now.millisecondsSinceEpoch,
        grants: {'a|1': [{'t': 'vip'}]});
    expect(s.lockReason(Map<String, dynamic>.from(s.chapters['a|1'])), isNull);
    expect(s.localMap('a', '1'), isNotNull);
  });

  test('续费前改买了这一话：验证后变永久', () async {
    final s = mk();
    await s.load();
    s.vip['7'] = 0;
    await s.putChapter('a|1', ch([{'t': 'vip'}]));
    expect(s.lockReason(Map<String, dynamic>.from(s.chapters['a|1'])), 'vip');
    await s.applyCheck(uid: 7, vipExp: 0, serverNow: now.millisecondsSinceEpoch, grants: {'a|1': [{'t': 'purchased'}]});
    expect(s.lockReason(Map<String, dynamic>.from(s.chapters['a|1'])), isNull);
  });

  test('把手机时间调回去也不能延长 VIP', () async {
    final s = mk();
    await s.load();
    s.vip['7'] = DateTime.utc(2027, 1, 11).millisecondsSinceEpoch;
    s.seeTime(DateTime.utc(2027, 1, 15).millisecondsSinceEpoch); // 网站时间已过到期日
    now = DateTime.utc(2027, 1, 5); // 手机调回去
    expect(s.lockReason(ch([{'t': 'vip'}])), 'vip');
  });

  test('限时免费到期后锁住；有 VIP 仍可看', () async {
    final s = mk();
    await s.load();
    final until = DateTime.utc(2027, 1, 11).millisecondsSinceEpoch;
    expect(s.lockReason(ch([{'t': 'until', 'u': until}])), isNull);
    now = DateTime.utc(2027, 1, 12);
    expect(s.lockReason(ch([{'t': 'until', 'u': until}])), 'until');
    s.vip['7'] = DateTime.utc(2027, 3, 1).millisecondsSinceEpoch;
    expect(s.lockReason(ch([{'t': 'until', 'u': until}, {'t': 'vip'}])), isNull);
  });

  test('换账号：别人的 VIP 不算', () async {
    final s = mk();
    await s.load();
    s.vip['7'] = DateTime.utc(2030).millisecondsSinceEpoch;
    expect(s.lockReason(ch([{'t': 'vip'}], uid: 8)), 'vip');
  });

  test('存档读回来一样；删除会删掉档案', () async {
    final s = mk();
    await s.load();
    final c = ch([{'t': 'free'}]);
    final d = s.chapterDir(c['dir'] as String);
    await d.create(recursive: true);
    await File('${d.path}/001.webp').writeAsBytes([1, 2, 3]);
    await s.putChapter('a|1', c);
    final s2 = mk();
    await s2.load();
    expect(s2.has('a|1'), true);
    expect(s2.totalBytes, 10);
    expect(await s2.deleteKeys(['a|1']), 1);
    expect(await d.exists(), false);
    final s3 = mk();
    await s3.load();
    expect(s3.has('a|1'), false);
  });

  test('目录档坏掉不会闪退', () async {
    final root = Directory('${tmp.path}/offline');
    await root.create(recursive: true);
    await File('${root.path}/index.json').writeAsString('{坏掉');
    final s = mk();
    await s.load();
    expect(s.chapters, isEmpty);
  });

  test('图片网址统一成原始网址', () {
    expect(canonicalImageUrl('https://img-2.come100.com/i/%E9%A3%8E/1/001.webp'),
        'https://img.come100.com/%E9%A3%8E/1/001.webp');
    expect(canonicalImageUrl('https://img-cn.come100.com/c/x/001.jpg'), 'https://connect.come100.com/x/001.jpg');
    expect(canonicalImageUrl('https://img.come100.com/a/b.webp?x=1'), 'https://img.come100.com/a/b.webp');
    expect(isAllowedImageHost('https://img.come100.com/a.webp'), true);
    expect(isAllowedImageHost('https://evil.com/a.webp'), false);
  });

  test('书架与阅读器：依话数排序、上一话下一话', () async {
    final s = mk();
    await s.load();
    await s.putChapter('a|2', ch([{'t': 'free'}], r2: '2', order: 2));
    await s.putChapter('a|1', ch([{'t': 'free'}], r2: '1', order: 1));
    await s.putChapter('a|3', ch([{'t': 'free'}], r2: '3', order: 3));
    final lib = s.libraryView();
    final chs = ((lib['mangas'] as List).first as Map)['chapters'] as List;
    expect(chs.map((c) => (c as Map)['key']).toList(), ['a|1', 'a|2', 'a|3']);
    final v = s.chapterView('a|2');
    expect(v['prev'], 'a|1');
    expect(v['next'], 'a|3');
    expect((v['images'] as List).first, startsWith('https://appassets.androidplatform.net/offline/c/'));
  });

  test('服务器验证后回空阵列＝锁住；没有 grants 的旧资料才放行', () async {
    final s = mk();
    await s.load();
    expect(s.lockReason(ch([])), 'none');
    final legacy = ch([{'t': 'free'}])..remove('grants');
    expect(s.lockReason(legacy), isNull);
  });

  test('VIP 到期后服务器仍标 vip → 锁住；续费后解锁；登出时锁住', () async {
    final s = mk();
    await s.load();
    await s.putChapter('a|1', ch([{'t': 'vip'}]));
    final t = now.millisecondsSinceEpoch;
    await s.applyCheck(uid: 7, vipExp: t - 86400000, serverNow: t, grants: {'a|1': [{'t': 'vip'}]});
    expect(s.lockReason(Map<String, dynamic>.from(s.chapters['a|1'])), 'vip');
    await s.applyCheck(uid: 7, vipExp: t + 86400000, serverNow: t, grants: {'a|1': [{'t': 'vip'}]});
    expect(s.lockReason(Map<String, dynamic>.from(s.chapters['a|1'])), isNull);
    await s.applyCheck(uid: 0, vipExp: 0, serverNow: t, grants: {'a|1': [{'t': 'vip'}]});
    expect(s.lockReason(Map<String, dynamic>.from(s.chapters['a|1'])), 'none');
  });
}
