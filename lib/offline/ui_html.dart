// App 自己的离线书架＋阅读器页面（2.4.0）
// 由 App 写到 <support>/offline/_ui/index.html，网址
// https://appassets.androidplatform.net/offline/_ui/index.html ，完全不用连网。
// 资料向 App 要（mxmNative 的 lib / chapter / delete …），图片是同网址下的本机档案。
const offlineUiHtml = r'''<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>离线书架</title>
<style>
*{box-sizing:border-box;margin:0;padding:0}
body{background:#0f0f23;color:#f0eef8;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,"PingFang SC","Microsoft YaHei",sans-serif;font-size:15px;padding-bottom:84px}
.top{position:sticky;top:0;z-index:5;background:#141428;border-bottom:1px solid #26264a;padding:.75rem 1rem;display:flex;align-items:center;gap:.6rem}
.top h1{font-size:1.05rem;flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.btn{display:inline-block;border:0;border-radius:8px;padding:.45rem .85rem;font-size:.82rem;font-weight:600;color:#fff;background:linear-gradient(135deg,#e8645a,#7c6af7);text-decoration:none;cursor:pointer;font-family:inherit}
.btn.gray{background:#2a2a48;color:#d8d4ee}
.note{margin:.8rem 1rem;padding:.65rem .8rem;border-radius:10px;background:#1a1a33;color:#9f9bb8;font-size:.78rem;line-height:1.6}
.mg{margin:.7rem 1rem;background:#16162c;border:1px solid #23234a;border-radius:12px;overflow:hidden}
.mg-hd{display:flex;gap:.75rem;align-items:center;padding:.7rem;cursor:pointer}
.mg-hd img,.ph{width:52px;height:72px;border-radius:6px;object-fit:cover;flex-shrink:0;background:#22223d;display:flex;align-items:center;justify-content:center;font-size:1.4rem}
.mg-info{flex:1;min-width:0}
.mg-t{font-weight:700;font-size:.95rem;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.mg-s{color:#8f8aa8;font-size:.76rem;margin-top:.25rem}
.del{border:0;background:rgba(232,100,90,.14);color:#ff8a70;border-radius:6px;padding:.3rem .6rem;font-size:.75rem;cursor:pointer;font-family:inherit}
.chs{display:none;border-top:1px solid #23234a}
.mg.open .chs{display:block}
.ch{display:flex;align-items:center;gap:.5rem;padding:.6rem .8rem;border-bottom:1px solid #1d1d38}
.ch:last-child{border-bottom:0}
.ch-n{flex:1;min-width:0}
.ch-t{font-size:.88rem;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.ch-m{color:#8f8aa8;font-size:.72rem;margin-top:.15rem}
.lock{color:#ffb86b}
.empty{text-align:center;color:#8f8aa8;padding:4rem 1.5rem;line-height:1.8}
.empty b{display:block;font-size:2.6rem;margin-bottom:.6rem}
#reader img{display:block;width:100%;height:auto;min-height:40px;background:#111}
.rnav{display:flex;gap:.6rem;justify-content:center;padding:1rem}
.msg{padding:3rem 1.5rem;text-align:center;color:#c9c5e0;line-height:1.8}
/* 阅读时全屏：顶栏平常收起，点一下画面才出现（跟网站阅读页一样） */
body.rd{padding-bottom:0}
body.rd .top{position:fixed;left:0;right:0;top:0;transform:translateY(-100%);transition:transform .2s;background:rgba(20,20,40,.96)}
body.rd.ui .top{transform:none}
body.rd .rbar{position:fixed;left:0;right:0;bottom:0;z-index:5;display:flex;gap:.6rem;justify-content:center;padding:.7rem;background:rgba(20,20,40,.96);border-top:1px solid #26264a;transform:translateY(100%);transition:transform .2s}
body.rd.ui .rbar{transform:none}
.rbar{display:none}
</style></head>
<body>
<div id="app"><div class="empty"><b>📚</b>正在读取离线书架…</div></div>
<script>
(function(){
var app=document.getElementById('app');
function esc(s){return String(s==null?'':s).replace(/[&<>"']/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c];});}
function mb(b){b=b||0;return b>=1073741824?(b/1073741824).toFixed(2)+' GB':(b/1048576).toFixed(1)+' MB';}
var readyP=new Promise(function(res){
  if(window.flutter_inappwebview&&window.flutter_inappwebview.callHandler){res();return;}
  window.addEventListener('flutterInAppWebViewPlatformReady',function(){res();});
  var n=0,t=setInterval(function(){if(window.flutter_inappwebview&&window.flutter_inappwebview.callHandler){clearInterval(t);res();}else if(++n>100)clearInterval(t);},50);
});
function call(op,a){return readyP.then(function(){var o=a||{};o.op=op;return window.flutter_inappwebview.callHandler('mxmNative',o);});}
var openSlug=sessionStorage.getItem('mxmOpenSlug')||'';
function top(title,right){return '<div class="top"><h1>'+title+'</h1>'+(right||'')+'</div>';}
function setRd(on){document.body.classList.toggle('rd',on);document.body.classList.remove('ui');call('readerMode',{on:on});}
function showLib(){
  setRd(false);
  document.title='离线书架';
  call('lib').then(function(d){
    d=d||{};var ms=d.mangas||[];
    var h=top('📚 离线书架','<a class="btn" href="app://retry">🔄 重试连线</a>');
    h+='<div class="note">这里的章节存在这台手机里，线路1、线路2、没网时都看得到。共 '+ms.length+' 部 · '+mb(d.totalBytes)+'</div>';
    if(d.legacyCount>0)h+='<div class="note">还有 '+d.legacyCount+' 话旧版缓存还没搬过来（连上网会自动搬）。<a href="app://legacy-library" style="color:#9d8cff">查看旧版缓存 →</a></div>';
    if(!ms.length){h+='<div class="empty"><b>📭</b>离线书架是空的<br>连上网络后，在漫画详情页点「📥 离线缓存」就能下载</div>';}
    ms.forEach(function(m){
      var cnt=m.chapters.length,img=m.chapters.reduce(function(s,c){return s+c.count;},0),by=m.chapters.reduce(function(s,c){return s+c.bytes;},0);
      h+='<div class="mg'+(m.slug===openSlug?' open':'')+'" data-slug="'+esc(m.slug)+'"><div class="mg-hd" data-tog>'+(m.cover?'<img src="'+esc(m.cover)+'" alt="">':'<div class="ph">📚</div>')+
        '<div class="mg-info"><div class="mg-t">'+esc(m.title)+'</div><div class="mg-s">'+cnt+' 话 · '+img+' 张 · '+mb(by)+'</div></div>'+
        '<button class="del" data-delm="'+esc(m.slug)+'">删除</button></div><div class="chs">';
      m.chapters.forEach(function(c){
        h+='<div class="ch"><div class="ch-n" data-read="'+esc(c.key)+'"><div class="ch-t">'+(c.locked?'🔒 ':'')+esc(c.name)+'</div><div class="ch-m'+(c.locked?' lock':'')+'">'+(c.locked?esc(c.lockText):c.count+' 张 · '+mb(c.bytes))+'</div></div>'+
          (c.locked?'':'<a class="btn" data-read="'+esc(c.key)+'">▶ 阅读</a>')+'<button class="del" data-del="'+esc(c.key)+'">删除</button></div>';
      });
      h+='</div></div>';
    });
    app.innerHTML=h;window.scrollTo(0,0);
  }).catch(function(){app.innerHTML=top('📚 离线书架','<a class="btn" href="app://retry">🔄 重试连线</a>')+'<div class="msg">读取离线书架失败，请关掉 App 再打开</div>';});
}
function showReader(key){
  call('chapter',{key:key}).then(function(d){
    d=d||{};
    if(!d.ok){setRd(false);app.innerHTML=top('离线阅读','<a class="btn gray" href="#">← 书架</a>')+'<div class="msg">'+(d.locked?'🔒 ':'')+esc(d.msg||'打不开这一话')+'</div>';return;}
    document.title=d.name;
    var nav='<div class="rnav">'+(d.prev?'<a class="btn gray" href="#r='+encodeURIComponent(d.prev)+'">← 上一话</a>':'')+'<a class="btn gray" href="#">书架</a>'+(d.next?'<a class="btn" href="#r='+encodeURIComponent(d.next)+'">下一话 →</a>':'')+'</div>';
    var h=top(esc(d.title)+' · '+esc(d.name),'<a class="btn gray" href="#">← 书架</a>')+'<div id="reader">';
    d.images.forEach(function(u,i){h+='<img src="'+esc(u)+'" alt="p'+(i+1)+'"'+(i>2?' loading="lazy"':'')+'>';});
    var bar='<div class="rbar">'+(d.prev?'<a class="btn gray" href="#r='+encodeURIComponent(d.prev)+'">← 上一话</a>':'')+'<a class="btn gray" href="#">书架</a>'+(d.next?'<a class="btn" href="#r='+encodeURIComponent(d.next)+'">下一话 →</a>':'')+'</div>';
    app.innerHTML=h+'</div>'+nav+bar;setRd(true);window.scrollTo(0,0);
    call('read',{key:key});
  });
}
function route(){var m=location.hash.match(/^#r=(.+)$/);if(m)showReader(decodeURIComponent(m[1]));else showLib();}
app.addEventListener('click',function(e){
  var t=e.target.closest('[data-del],[data-delm],[data-read],[data-tog]');if(!t)return;
  if(t.hasAttribute('data-del')){e.stopPropagation();if(!confirm('删除这一话的离线缓存？'))return;call('delete',{keys:[t.getAttribute('data-del')]}).then(showLib);return;}
  if(t.hasAttribute('data-delm')){e.stopPropagation();var s=t.getAttribute('data-delm');if(!confirm('删除这部漫画的全部离线缓存？'))return;call('deleteManga',{slug:s}).then(showLib);return;}
  if(t.hasAttribute('data-read')){var mg=t.closest('.mg');if(mg)sessionStorage.setItem('mxmOpenSlug',mg.getAttribute('data-slug'));location.hash='r='+encodeURIComponent(t.getAttribute('data-read'));return;}
  if(t.hasAttribute('data-tog')){var g=t.closest('.mg');g.classList.toggle('open');openSlug=g.classList.contains('open')?g.getAttribute('data-slug'):'';sessionStorage.setItem('mxmOpenSlug',openSlug);}
});
window.addEventListener('hashchange',route);
// 阅读时点画面＝显示/收起顶栏和上一话/下一话；往下滑自动收起
app.addEventListener('click',function(e){if(!document.body.classList.contains('rd'))return;if(e.target.closest('a,button'))return;if(e.target.closest('#reader'))document.body.classList.toggle('ui');});
var lastY=0;window.addEventListener('scroll',function(){var y=window.scrollY;if(document.body.classList.contains('rd')&&y>lastY+30)document.body.classList.remove('ui');if(Math.abs(y-lastY)>30)lastY=y;},{passive:true});
route();
})();
</script>
</body></html>
''';
