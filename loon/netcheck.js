var params = (typeof $environment !== "undefined" && $environment.params) || {};
var node = params.node || null;
var lines = [];
function get(url, cb, timeout) {
  var o = { url: url, timeout: timeout || 8000, headers: { "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15" } };
  if (node) o.node = node;
  $httpClient.get(o, function (err, resp, data) { cb(err, resp, data); });
}
function finish() {
  var html = '<div style="font-family:-apple-system;font-size:15px;line-height:1.9;text-align:left;padding:4px 8px">' + lines.join("") + '<hr style="border:none;border-top:1px solid #888;opacity:.4"><div style="text-align:center;color:#CD5C5C"><b>节点</b> ➟ ' + (node || "当前节点") + '</div></div>';
  $done({ title: "🩺 网络健康测试", htmlMessage: html });
}
function row(icon,label,value,color){lines.push('<div>'+icon+' <b>'+label+':</b> <font color='+(color||"#4CD964")+'>'+value+'</font></div>');}
function head(t){lines.push('<div style="margin-top:10px;color:#0A84FF"><b>— '+t+' —</b></div>');}
var t0 = Date.now();
get("http://ip-api.com/json/?lang=zh-CN&fields=status,country,regionName,city,isp,org,as,query,proxy,hosting,mobile", function (err, resp, data) {
  if (!err && data) {
    try {
      var j = JSON.parse(data);
      head("出口信息");row("🌐","出口 IP",j.query);
      row("📍","位置",j.country+" "+j.regionName+" "+j.city);
      row("🏢","运营商",j.isp);
      row("🔢","ASN",j.as);
      var type = j.hosting ? "机房 IP" : (j.mobile ? "移动网络" : "住宅/普通宽带");
      row("🏠","IP 类型",type+(j.proxy?" · 疑似代理":""),j.hosting?"#FF9F0A":"#4CD964");
      var score=100; if(j.hosting)score-=35; if(j.proxy)score-=25; if(j.mobile)score-=5;
      var grade=score>=90?"A 极纯净":score>=75?"B 纯净":score>=60?"C 一般":score>=40?"D 较差":"F 很差";
      head("IP 质量");row("✨","纯净度",score+" 分 · "+grade,score>=75?"#4CD964":score>=60?"#FF9F0A":"#FF453A");
      row("🛡️","风险标记",(j.hosting?"机房 ":"")+(j.proxy?"代理/VPN ":"")||"无明显标记",(j.hosting||j.proxy)?"#FF9F0A":"#4CD964");
      row("🎯","原生 IP",j.hosting?"否（机房广播 IP）":"是（本地原生）",j.hosting?"#FF9F0A":"#4CD964");
    } catch (e) { lines.push("出口查询失败"); }
  } else lines.push("出口查询失败");
  head("连通性");row("⏱️","延迟",(Date.now()-t0)+"ms");
  get("https://api64.ipify.org?format=json", function (e6, r6, d6) {
    var v6 = false;
    try { v6 = JSON.parse(d6).ip.indexOf(":") > -1; } catch (e) {}
    row("6️⃣","IPv6",v6?"支持 ✅":"不支持/未启用",v6?"#4CD964":"#FF9F0A");head("服务解锁");
    var checks = [
      ["YouTube", "https://www.youtube.com/generate_204"],
      ["Google", "https://www.google.com/generate_204"],
      ["ChatGPT", "https://chatgpt.com/"],
      ["Claude", "https://claude.ai/"],
      ["Netflix", "https://www.netflix.com/title/81280792"],
      ["Disney+", "https://www.disneyplus.com/"],
      ["TikTok", "https://www.tiktok.com/"],
      ["Spotify", "https://open.spotify.com/"],
      ["Telegram", "https://t.me/"],
      ["GitHub", "https://github.com/"]
    ];
    var i = 0;
    function next() {
      if (i >= checks.length) return speed();
      var c = checks[i++];
      var s = Date.now();
      get(c[1], function (e2, r2) {
        var ok = !e2 && r2 && r2.status < 400;
        row(ok?"✅":"🚫",c[0],ok?"可用 "+(Date.now()-s)+"ms":"不可用/受限",ok?"#4CD964":"#FF453A");
        next();
      }, 6000);
    }
    function speed() {
      var s = Date.now();
      get("https://speed.cloudflare.com/__down?bytes=10000000", function (e3, r3, d3) {
        if (!e3 && d3) {
          var mbps = (d3.length * 8 / 1e6) / ((Date.now() - s) / 1000);
          head("网速");row("⬇️","下载速度","约 "+mbps.toFixed(1)+" Mbps");
        } else { head("网速");row("⬇️","下载速度","测速失败","#FF453A"); }
        finish();
      }, 30000);
    }
    next();
  }, 6000);
});
