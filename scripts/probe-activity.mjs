// 埋点链路自检探针（零依赖，Node >= 22 自带全局 WebSocket，不用装 ws）
//
// 什么时候用：面板上某实例「只有一条『打开页面』、没有任何点击」，要判定是
//   ① 埋点坏了 / 面板 drain 坏了，还是 ② 页面当时真的没有操作（脚本用 JS 直接改 DOM、或压根不在这个页面）。
//
// 用法（两个模式，必须先 check 再 selftest）：
//   node probe-activity.mjs check <端口>      只读：hook / 队列长度 / iframe 列表 / 当前 URL
//   node probe-activity.mjs selftest <端口>   合成点击：注入屏幕外隐藏按钮点一下，看 8 秒内能否落盘
//   例：node probe-activity.mjs check 18910
//
// 判读（都是实测口径）：
//   check  -> {"hook":"1","queue":0,"iframes":[],"href":"..."}
//             hook=1 = 埋点已装；queue 平时就是 0（面板每 5 秒 drain 一次，走了不等于没记）。
//             iframes 非空 = 点击可能发生在子文档里，主文档埋点记不到（这是已知漏记场景）。
//   selftest -> 8 秒后 logs/activity.jsonl 出现 {"act":"click","text":"__df_probe_click__"} = 链路正常，
//             那么缺记录就是「页面真没点击」；没有该行 = 埋点或 drain 有问题 → 查 farm log status、
//             GET http://127.0.0.1:9410/api/activity?act=drain&name=<实例名>。
//
// ⚠️ selftest 会往真日志写一条假记录；本脚本验完会自动删掉自己写的那一行并报清理条数。
//    若中途被打断，手动清：过滤掉含 "__df_probe_click__" 的整行重写 activity.jsonl。
//
// 注意：本文件是 .mjs（ESM），不能用 require。

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const [mode, portArg] = process.argv.slice(2);
const port = Number(portArg);
if (!['check', 'selftest'].includes(mode) || !port) {
  console.error('用法: node probe-activity.mjs <check|selftest> <端口>');
  process.exit(2);
}

function cdpEval(wsUrl, expression, timeoutMs = 8000) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(wsUrl);
    const timer = setTimeout(() => { try { ws.close(); } catch {} reject(new Error('CDP timeout')); }, timeoutMs);
    ws.onopen = () => ws.send(JSON.stringify({ id: 1, method: 'Runtime.evaluate', params: { expression, returnByValue: true } }));
    ws.onmessage = (e) => {
      const m = JSON.parse(e.data);
      if (m.id !== 1) return;
      clearTimeout(timer);
      try { ws.close(); } catch {}
      if (m.result && m.result.result) resolve(m.result.result.value);
      else reject(new Error(JSON.stringify(m.error || m)));
    };
    ws.onerror = () => { clearTimeout(timer); reject(new Error('ws error')); };
  });
}

const CHECK_JS = `JSON.stringify({
  hook: String(window.__dfHook||0),
  queue: (window.__dfq||[]).length,
  iframes: Array.from(document.querySelectorAll('iframe')).map(f => (f.src||'').slice(0, 90)),
  href: location.href
})`;

const SELFTEST_JS = `(function(){
  var b = document.createElement('button');
  b.textContent = '__df_probe_click__';
  b.style.cssText = 'position:fixed;left:-9999px;top:0;width:1px;height:1px;opacity:0';
  document.body.appendChild(b);
  b.click();
  setTimeout(function(){ b.remove(); }, 500);
  return 'clicked';
})()`;

function logFile() {
  const home = process.env.BROWSER_POOL_HOME || process.env.AGENTBROWSER_HOME || path.join(os.homedir(), 'BrowserPool');
  return path.join(home, 'logs', 'activity.jsonl');
}

function purgeProbeLines() {
  const f = logFile();
  if (!fs.existsSync(f)) return 0;
  const lines = fs.readFileSync(f, 'utf8').split(/\r?\n/).filter(l => l.trim());
  const keep = lines.filter(l => !l.includes('__df_probe_click__'));
  if (keep.length !== lines.length) fs.writeFileSync(f, keep.join('\n') + '\n', 'utf8');
  return lines.length - keep.length;
}

const main = async () => {
  const list = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
  const pages = list.filter(t => t.type === 'page');
  if (!pages.length) { console.error('该端口没有 page 标签页'); process.exit(1); }

  for (const p of pages) {
    const val = await cdpEval(p.webSocketDebuggerUrl, mode === 'selftest' ? SELFTEST_JS : CHECK_JS);
    console.log('页面:', p.url);
    console.log(mode === 'selftest' ? `合成点击 -> ${val}` : val);
  }

  if (mode === 'selftest') {
    console.log('等 8 秒看落盘…（面板每 5 秒 drain 一次）');
    await new Promise(r => setTimeout(r, 8000));
    const f = logFile();
    const hit = fs.existsSync(f)
      ? fs.readFileSync(f, 'utf8').split(/\r?\n/).filter(l => l.includes('__df_probe_click__'))
      : [];
    if (hit.length) {
      console.log('链路正常：activity.jsonl 已出现 click 记录 ->', hit[hit.length - 1].slice(0, 200));
      const n = purgeProbeLines();
      console.log(`已清理合成出来的 ${n} 行测试记录（日志已恢复原样）`);
    } else {
      console.log('没落盘：埋点或面板 drain 有问题。查 farm log status 是否 off、面板是否在跑、页面是否在 iframe 里。');
      process.exit(1);
    }
  }
};

main().catch(e => { console.error('ERR', e.message); process.exit(1); });
