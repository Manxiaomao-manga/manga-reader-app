// 离线书架的本机档案读取（2.4.0）
// 给 https://appassets.androidplatform.net/offline/… 用：只读 offline 资料夹里面的档案，
// 不允许 .. 等方式跑到资料夹外面。
// （套件内建的 InternalStoragePathHandler 在 6.1.5 有无限递回的 bug，会让 App 卡在载入画面，所以自己写）
import 'dart:io';
import 'dart:typed_data';

class OfflineAsset {
  OfflineAsset(this.mime, this.bytes);
  final String mime;
  final Uint8List bytes;
}

String mimeOf(String name) {
  final n = name.toLowerCase();
  if (n.endsWith('.webp')) return 'image/webp';
  if (n.endsWith('.jpg') || n.endsWith('.jpeg')) return 'image/jpeg';
  if (n.endsWith('.png')) return 'image/png';
  if (n.endsWith('.gif')) return 'image/gif';
  if (n.endsWith('.avif')) return 'image/avif';
  if (n.endsWith('.html')) return 'text/html';
  if (n.endsWith('.json')) return 'application/json';
  if (n.endsWith('.js')) return 'application/javascript';
  if (n.endsWith('.css')) return 'text/css';
  return 'application/octet-stream';
}

/// path：网址中 /offline/ 之后的部分（可能有或没有开头的 /，可能带 ?query 或 #hash）
Future<OfflineAsset?> readOfflineAsset(String root, String path) async {
  var p = path;
  final q = p.indexOf(RegExp(r'[?#]'));
  if (q >= 0) p = p.substring(0, q);
  try {
    p = Uri.decodeComponent(p);
  } catch (_) {
    return null;
  }
  while (p.startsWith('/')) {
    p = p.substring(1);
  }
  if (p.isEmpty || p.contains('\\') || p.contains('\u0000')) return null;
  final parts = p.split('/');
  if (parts.any((s) => s.isEmpty || s == '.' || s == '..')) return null;
  final f = File('$root/${parts.join('/')}');
  try {
    if (!await f.exists()) return null;
    return OfflineAsset(mimeOf(p), await f.readAsBytes());
  } catch (_) {
    return null;
  }
}
