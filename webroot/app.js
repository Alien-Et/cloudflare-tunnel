(function () {
  'use strict';

  var $ = function (s) { return document.querySelector(s); };
  var $$ = function (s) { return Array.prototype.slice.call(document.querySelectorAll(s)); };

  function detectModDir() {
    var m = location.pathname.match(/\/data\/adb\/modules\/([^/]+)/);
    return m ? '/data/adb/modules/' + m[1] : '/data/adb/modules/cloudflare-tunnel';
  }
  var MOD_DIR = detectModDir();
  var CTL = MOD_DIR + '/files/ctl.sh';
  var DATA_DIR = '/data/adb/cloudflared';

  /* ---------- exec：异步回调，不阻塞 UI ---------- */
  var execSeq = 0;
  function exec(cmd, timeoutMs) {
    return new Promise(function (resolve) {
      if (!window.ksu || typeof window.ksu.exec !== 'function') {
        resolve({ out: '', err: 'ksu 不可用', code: -1 });
        return;
      }
      var name = '__ksuCb' + (++execSeq);
      var settled = false;
      window[name] = function (code, stdout, stderr) {
        if (settled) return;
        settled = true;
        try { delete window[name]; } catch (e) {}
        resolve({ out: String(stdout || ''), err: String(stderr || ''), code: Number(code || 0) });
      };
      try {
        window.ksu.exec(cmd, name);
      } catch (e) {
        settled = true;
        resolve({ out: '', err: String(e), code: -1 });
      }
      setTimeout(function () {
        if (settled) return;
        settled = true;
        try { delete window[name]; } catch (e) {}
        resolve({ out: '', err: '执行超时', code: -1 });
      }, timeoutMs || 20000);
    });
  }

  function b64(str) { return btoa(unescape(encodeURIComponent(str))); }
  function pipe(cmd, text) {
    return exec("printf '%s' '" + b64(text) + "' | base64 -d | " + cmd);
  }
  function parseJson(text) {
    try { return JSON.parse(String(text || '').trim()); } catch (e) { return null; }
  }
  function esc(s) {
    return String(s == null ? '' : s).replace(/[&<>"']/g, function (c) {
      return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
    });
  }

  /* 复制文本：KSU WebView 里是 file:// 源，navigator.clipboard 不可用，
     用隐藏 textarea + execCommand('copy') 兜底 */
  function copyText(text) {
    var done = false;
    try {
      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(text).then(function () { toast('已复制 UUID'); }, fallback);
        return;
      }
    } catch (e) {}
    fallback();
    function fallback() {
      if (done) return;
      done = true;
      var ta = document.createElement('textarea');
      ta.value = text;
      ta.style.cssText = 'position:fixed;left:-9999px;top:0;opacity:0';
      document.body.appendChild(ta);
      ta.select();
      try { document.execCommand('copy'); toast('已复制 UUID'); }
      catch (e2) { toast('复制失败，请长按选中', true); }
      document.body.removeChild(ta);
    }
  }

  var toastTimer = null;
  function toast(msg, isErr) {
    var t = $('#toast');
    t.textContent = msg;
    t.className = 'toast' + (isErr ? ' err' : '');
    t.hidden = false;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(function () { t.hidden = true; }, 2600);
  }

  // 连接建立需要 1~3 秒，给个明确倒计时，避免用户以为 502/1033 是故障
  function cooldownToast(seconds) {
    var left = seconds;
    toast('连接建立中，约 ' + left + ' 秒后再访问');
    var t = setInterval(function () {
      left--;
      if (left <= 0) {
        clearInterval(t);
        toast('已就绪，可以访问了');
      } else {
        toast('连接建立中，约 ' + left + ' 秒后再访问');
      }
    }, 1000);
  }

  function modeLabel(m) {
    return m === 'cert' ? '账号证书' : (m === 'config' ? '本地配置' : 'Token');
  }

  /* ---------- 状态 ---------- */
  var state = { running: false, mode: 'token', processes: 0, tunnels: 0 };
  var statusBusy = false;
  // 待应用的选择：轮询刷新时优先用它们，避免被 env 里的旧值刷回去
  var pendingDns = null;

  function renderStatus(s) {
    state = s;
    var on = !!s.running;
    $('#statusDot').className = 'dot ' + (on ? 'on' : 'off');
    $('#statusText').textContent = on ? '运行中' : '已停止';
    $('#statusSub').textContent = on
      ? (s.processes + ' 个进程在跑')
      : '未启动';
    $('#kvMode').textContent = modeLabel(s.mode);
    $('#kvVersion').textContent = s.version || '-';
    $('#kvProcs').textContent = String(s.processes || 0) + ' (' + (s.conns || 0) + ' 连接)';
    $('#kvTunnels').textContent = String(s.tunnels || 0);
    var kz = $('#kvZone');
    if (kz) {
      if (s.zone) zoneVal = s.zone;
      kz.textContent = zoneVal || (s.hasCert ? '读取中…' : '-');
      if (s.hasCert && !zoneVal) ensureZone();
    }
    var dnsNow = pendingDns || s.dnsMode;
    if (dnsNow) {
      $$('[data-dns]').forEach(function (b) { b.classList.toggle('active', b.dataset.dns === dnsNow); });
      var dnsLabels = {auto:'自动',ali:'阿里',tencent:'腾讯',google:'Google',cf:'Cloudflare',custom:'自定义'};
      $('#dnsModeBadge').textContent = (pendingDns ? '待应用: ' : '当前: ') + (dnsLabels[dnsNow] || dnsNow);
      $('#dnsCustom').hidden = dnsNow !== 'custom';
    }
    $('#subtitle').textContent = modeLabel(s.mode) + ' · ' + (on ? '运行中' : '已停止');
    $('#btnStart').hidden = on;
    $('#btnStop').hidden = !on;
    $('#btnRestart').hidden = !on;
    var cs = $('#certState');
    if (s.hasCert) { cs.textContent = '已授权'; cs.className = 'badge ok'; }
    else { cs.textContent = '未授权'; cs.className = 'badge'; }
    var rl = $('#btnRelogin');
    if (rl) rl.hidden = !s.hasCert;
    setModeUI(s.mode, false);
  }

  // 主域名：cert.pem 里只有 zoneID，名字由 ctl.sh 问 CF API 并缓存到 zone.txt。
  // status 直接带缓存值；缓存缺失时前端只补问一次，结果留在 zoneVal 里，
  // 避免 3 秒轮询反复打 API。
  var zoneVal = '', zoneAsked = false, zoneBusy = false;
  async function ensureZone() {
    if (zoneAsked || zoneBusy) return;
    zoneAsked = true;
    zoneBusy = true;
    try {
      var r = await exec(CTL + ' zone-info', 20000);
      var j = parseJson(r.out);
      var kz = $('#kvZone');
      if (j && j.ok) zoneVal = j.zone || ('zone ' + String(j.zoneId || '').slice(0, 8));
      else zoneVal = (j && j.msg) || '读取失败';
      if (kz) kz.textContent = zoneVal;
    } finally {
      zoneBusy = false;
    }
  }

  async function refreshStatus() {
    if (statusBusy) return;
    statusBusy = true;
    try {
      var r = await exec(CTL + ' status');
      var s = parseJson(r.out);
      if (s && s.ok) renderStatus(s);
      else {
        $('#statusText').textContent = '状态读取失败';
        $('#statusSub').textContent = r.err || r.out || 'ctl.sh 无响应';
        $('#statusDot').className = 'dot off';
      }
    } finally {
      statusBusy = false;
    }
  }

  /* ---------- 模式 ---------- */
  function setModeUI(mode, persist) {
    $$('[data-mode].seg').forEach(function (b) { b.classList.toggle('active', b.dataset.mode === mode); });
    $$('.mode-pane').forEach(function (p) { p.hidden = p.dataset.modePane !== mode; });
    if (!persist) return;
    exec(CTL + ' set-mode ' + mode).then(function (r) {
      var j = parseJson(r.out);
      if (j && j.ok) toast('已切换到' + modeLabel(mode) + '，需重启生效');
      else toast('切换失败', true);
    });
  }
  $$('[data-mode].seg').forEach(function (btn) {
    btn.addEventListener('click', function () { setModeUI(btn.dataset.mode, true); });
  });

  /* ---------- 启动 / 停止 / 重启 ---------- */
  async function doAction(cmd, label) {
    toast(label + '中…');
    var r = await exec(CTL + ' ' + cmd, 30000);
    var j = parseJson(r.out);
    if (j && j.ok) {
      if (cmd === 'start' || cmd === 'restart') cooldownToast(4);
      else toast(label + '成功');
    }
    else toast((j && j.msg) || r.err || (label + '失败'), true);
    await refreshAll();
  }
  // 统一重启逻辑：所有需要重启才生效的操作都走这里，保证和「重启」按钮行为一致
  async function restartAll() {
    toast('重启中…');
    var r = await exec(CTL + ' restart', 30000);
    var j = parseJson(r.out);
    if (j && j.ok) cooldownToast(4);
    else toast((j && j.msg) || r.err || '重启失败', true);
    await refreshAll();
  }

  $('#btnStart').addEventListener('click', function () { doAction('start', '启动'); });
  $('#btnStop').addEventListener('click', function () { doAction('stop', '停止'); });
  $('#btnRestart').addEventListener('click', function () { restartAll(); });

  /* ---------- 隧道列表 ---------- */
  var tunnelsBusy = false;
  var expandedTunnels = {};   // 隧道名 -> 1，记住哪些卡片是展开的，轮询重绘后保持
  var lastTunnelSig = '';

  function renderTunnels(list) {
    var box = $('#tunnelList');
    var sig = JSON.stringify(list);
    if (sig === lastTunnelSig) return;
    lastTunnelSig = sig;
    if (!list.length) {
      box.innerHTML = '<p class="empty">还没有隧道，先在下面创建一个</p>';
      return;
    }
    box.innerHTML = '';
    list.forEach(function (t) { box.appendChild(tunnelCard(t)); });
  }

  function tunnelCard(t) {
    var el = document.createElement('div');
    var opened = !!expandedTunnels[t.name];
    el.className = 'tunnel' + (t.running ? ' running' : '') + (opened ? ' open' : '');

    var head = document.createElement('div');
    head.className = 'tunnel-head';

    var dot = document.createElement('span');
    dot.className = 'dot small ' + (t.running ? 'on' : 'off');
    head.appendChild(dot);

    var title = document.createElement('div');
    title.className = 'tunnel-title';
    var h = document.createElement('h4');
    h.textContent = t.name;
    title.appendChild(h);
    head.appendChild(title);

    var btn = document.createElement('button');
    btn.className = 'ghost small';
    btn.textContent = t.running ? '停止' : '启动';
    btn.addEventListener('click', function () { toggleTunnel(t); });
    head.appendChild(btn);

    var del = document.createElement('button');
    del.className = 'ghost small danger';
    del.textContent = '删除';
    del.addEventListener('click', function () { openDelSheet(t); });
    head.appendChild(del);

    el.appendChild(head);

    var chips = document.createElement('div');
    chips.className = 'chips';
    var hs = (t.hosts || '').trim();
    if (hs) {
      hs.split(/\s+/).forEach(function (host) {
        if (!host) return;
        var c = document.createElement('span');
        c.className = 'chip';
        c.appendChild(document.createTextNode(host));
        var x = document.createElement('button');
        x.className = 'chip-x';
        x.textContent = '×';
        x.title = '移除域名';
        x.addEventListener('click', function () { removeHost(t.name, host); });
        c.appendChild(x);
        chips.appendChild(c);
      });
    }
    if (!hs) {
      var nw = document.createElement('span');
      nw.className = 'chip warn';
      nw.textContent = '未绑定域名，外部无法访问';
      chips.appendChild(nw);
    }
    var add = document.createElement('button');
    add.className = 'chip add';
    add.textContent = '+ 域名';
    chips.appendChild(add);
    el.appendChild(chips);

    var row = document.createElement('div');
    row.className = 'host-add';
    row.hidden = true;
    var inp = document.createElement('input');
    inp.placeholder = 'cf.example.com';
    inp.autocomplete = 'off';
    inp.autocorrect = 'off';
    inp.autocapitalize = 'off';
    inp.spellcheck = false;
    var ok = document.createElement('button');
    ok.className = 'primary small';
    ok.textContent = '添加';
    ok.addEventListener('click', function () { addHost(t.name, inp.value.trim()); });
    inp.addEventListener('keydown', function (e) {
      if (e.key === 'Enter') { e.preventDefault(); addHost(t.name, inp.value.trim()); }
    });
    row.appendChild(inp);
    row.appendChild(ok);
    el.appendChild(row);

    add.addEventListener('click', function () {
      row.hidden = !row.hidden;
      if (!row.hidden) { try { inp.focus(); } catch (e) {} }
    });

    // 详情折叠：默认收起，展开后显示 UUID / 目标 / 配置 / PID
    var tgl = document.createElement('button');
    tgl.className = 'acc-tgl';
    tgl.innerHTML = '<span>详情</span><span class="arw">▾</span>';
    tgl.addEventListener('click', function () {
      var on = el.classList.toggle('open');
      if (on) expandedTunnels[t.name] = 1; else delete expandedTunnels[t.name];
    });
    el.appendChild(tgl);

    var panel = document.createElement('div');
    panel.className = 'panel';
    var uuid = (t.uuid || '').trim();

    function kv(k, v, copyable) {
      var rowEl = document.createElement('div');
      rowEl.className = 'drow';
      var kk = document.createElement('span');
      kk.className = 'k';
      kk.textContent = k;
      var vv = document.createElement('span');
      vv.className = 'v';
      vv.textContent = v;
      rowEl.appendChild(kk);
      rowEl.appendChild(vv);
      if (copyable && v && v !== '-') {
        var cp = document.createElement('span');
        cp.className = 'cp';
        cp.textContent = '⧉';
        cp.title = '复制';
        cp.addEventListener('click', function () { copyText(v); });
        rowEl.appendChild(cp);
      }
      return rowEl;
    }

    panel.appendChild(kv('UUID', uuid || '无 UUID', !!uuid));
    panel.appendChild(kv('目标', t.target || '-', true));
    panel.appendChild(kv('配置', 'tunnels/' + t.name + '.yml', true));
    panel.appendChild(kv('PID', t.pid ? String(t.pid) : '-', false));
    if (t.hostHeader) panel.appendChild(kv('Host', String(t.hostHeader), true));
    el.appendChild(panel);

    return el;
  }

  async function refreshTunnels() {
    if (tunnelsBusy) return;
    tunnelsBusy = true;
    try {
      var r = await exec(CTL + ' tunnel-status');
      var arr = parseJson(r.out);
      if (Array.isArray(arr)) renderTunnels(arr);
    } finally {
      tunnelsBusy = false;
    }
  }

  /* ---------- 云端对账 ---------- */
  var reconBusy = false;
  var RECON_LABEL = { ok: '一致', orphan: '云端孤儿', dead: '本地死记录', mismatch: 'UUID 不一致' };

  function renderRecon(items) {
    var list = $('#reconList');
    var sum = $('#reconSummary');
    if (!list) return;
    if (!Array.isArray(items)) {
      list.innerHTML = '<p class="empty">读取失败</p>';
      if (sum) sum.innerHTML = '';
      return;
    }

    var count = { ok: 0, orphan: 0, dead: 0, mismatch: 0 };
    items.forEach(function (it) { if (count[it.status] != null) count[it.status]++; });

    if (sum) {
      sum.innerHTML = '';
      [['ok', 'ok'], ['orphan', 'warn'], ['dead', ''], ['mismatch', 'err']].forEach(function (pair) {
        var k = pair[0];
        if (!count[k]) return;
        var b = document.createElement('span');
        b.className = 'badge' + (pair[1] ? ' ' + pair[1] : '');
        b.textContent = RECON_LABEL[k] + ' ' + count[k];
        sum.appendChild(b);
      });
    }

    list.innerHTML = '';
    if (!items.length) { list.innerHTML = '<p class="empty">云端和本地都没有隧道</p>'; return; }

    // 有问题的排前面
    var order = { orphan: 0, mismatch: 1, dead: 2, ok: 3 };
    items.slice().sort(function (a, b) { return (order[a.status] || 9) - (order[b.status] || 9); })
      .forEach(function (it) {
        var row = document.createElement('div');
        row.className = 'recon-row ' +
          (it.status === 'ok' ? 'ok-row' : it.status === 'dead' ? 'dead' : 'orphan');

        var icon = document.createElement('span');
        icon.className = 'recon-icon ' + (it.status === 'ok' ? 'ok' : it.status === 'dead' ? 'dead' : 'orphan');
        icon.textContent = it.status === 'ok' ? '✓' : (it.status === 'dead' ? '?' : '!');
        row.appendChild(icon);

        var body = document.createElement('div');
        body.className = 'recon-body';
        var nm = document.createElement('div');
        nm.className = 'recon-name';
        nm.appendChild(document.createTextNode(it.name));
        if (it.status !== 'ok') {
          var tag = document.createElement('span');
          tag.className = 'badge' + (it.status === 'dead' ? '' : ' warn');
          tag.textContent = RECON_LABEL[it.status] || it.status;
          nm.appendChild(tag);
        }
        body.appendChild(nm);

        var sub = document.createElement('div');
        sub.className = 'recon-sub';
        var extra = it.status === 'dead' ? ' · 云端已不存在'
          : it.status === 'orphan' ? ' · 本地无记录'
          : it.status === 'mismatch' ? ' · 与本地配置不一致'
          : ' · ' + (it.conns || 0) + ' 连接';
        sub.textContent = (it.uuid || '无 UUID') + extra;
        body.appendChild(sub);
        row.appendChild(body);

        var act = document.createElement('div');
        act.className = 'recon-act';
        if (it.status === 'orphan' || it.status === 'mismatch') {
          var b1 = document.createElement('button');
          b1.className = 'ghost';
          b1.style.color = 'var(--warn)';
          b1.style.borderColor = 'rgba(210,153,34,.45)';
          b1.textContent = '清理';
          b1.addEventListener('click', function () { purgeCloud(it.name); });
          act.appendChild(b1);
        } else if (it.status === 'dead') {
          var b2 = document.createElement('button');
          b2.className = 'ghost';
          b2.textContent = '清理';
          b2.addEventListener('click', function () { forgetLocal(it.name); });
          act.appendChild(b2);
        } else if (it.uuid) {
          var b3 = document.createElement('button');
          b3.className = 'ghost icon-only';
          b3.title = '复制 UUID';
          b3.textContent = '⧉';
          b3.addEventListener('click', function () { copyText(it.uuid); });
          act.appendChild(b3);
        }
        row.appendChild(act);
        list.appendChild(row);
      });
  }

  async function refreshRecon() {
    if (reconBusy) return;
    reconBusy = true;
    var list = $('#reconList');
    if (list) list.innerHTML = '<p class="empty">读取云端隧道…</p>';
    try {
      var r = await exec(CTL + ' tunnel-recon', 60000);
      var j = parseJson(r.out);
      renderRecon(j && j.ok ? (j.items || []) : null);
    } finally {
      reconBusy = false;
    }
  }

  async function purgeCloud(name) {
    toast('正在删除云端隧道 ' + name + '…');
    var r = await exec(CTL + ' tunnel-delete ' + name, 90000);
    var j = parseJson(r.out);
    if (j && j.ok) toast('已清理云端 ' + name);
    else toast((j && j.msg) || '清理失败', true);
    await refreshRecon();
    await refreshTunnels();
  }

  async function forgetLocal(name) {
    toast('正在清理本地记录 ' + name + '…');
    var r = await exec(CTL + ' tunnel-forget ' + name, 30000);
    var j = parseJson(r.out);
    if (j && j.ok) toast('已清理本地 ' + name);
    else toast((j && j.msg) || '清理失败', true);
    await refreshRecon();
    await refreshTunnels();
  }

  async function refreshAll() {
    await refreshStatus();
    await refreshTunnels();
  }

  async function toggleTunnel(t) {
    var act = t.running ? 'tunnel-stop' : 'tunnel-start';
    toast((t.running ? '停止 ' : '启动 ') + t.name + '…');
    var r = await exec(CTL + ' ' + act + ' ' + t.name, 30000);
    var j = parseJson(r.out);
    if (j && j.ok) { if (t.running) toast('已停止 ' + t.name); else cooldownToast(3); }
    else toast((j && j.msg) || '操作失败', true);
    lastTunnelSig = '';
    await refreshAll();
  }

  /* ---------- 删除确认层 ---------- */
  var delTarget = null;
  function openDelSheet(t) {
    delTarget = t;
    var hosts = (t.hosts || '').trim().split(/\s+/).filter(Boolean);
    $('#delTitle').textContent = '删除 ' + t.name + '？';
    $('#delUuid').textContent = 'UUID ' + (t.uuid || '-');
    $('#delLocal').textContent = 'tunnels/' + t.name + '.yml / .json';
    $('#delDns').textContent = hosts.length ? hosts.join('、') : '无绑定域名';
    $('#delMask').hidden = false;
    $('#delSheet').hidden = false;
  }
  function closeDelSheet() {
    delTarget = null;
    $('#delMask').hidden = true;
    $('#delSheet').hidden = true;
  }
  $('#delCancel').addEventListener('click', closeDelSheet);
  $('#delMask').addEventListener('click', closeDelSheet);
  $('#delOk').addEventListener('click', function () {
    var t = delTarget;
    closeDelSheet();
    if (t) deleteTunnel(t.name);
  });

  async function deleteTunnel(name) {
    toast('删除 ' + name + '…');
    // 后端会重试 3 次（CF 连接释放有延迟），最长约 60 秒
    var r = await exec(CTL + ' tunnel-delete ' + name, 90000);
    var j = parseJson(r.out);
    if (j && j.ok) {
      toast('已删除 ' + name);
    } else {
      // 删除失败时本地文件仍在，卡片不会消失，这里把原因说清楚
      toast((j && j.msg) || '删除失败', true);
    }
    lastTunnelSig = '';
    delete expandedTunnels[name];
    await refreshAll();
  }

  async function addHost(name, host) {
    if (!host) return toast('域名不能为空', true);
    if (!/^[A-Za-z0-9.-]{1,128}$/.test(host)) return toast('域名不合法', true);
    if (host.indexOf('.') === -1) return toast('请填完整域名，如 ' + host + '.example.com', true);
    toast('添加 ' + host + '…');
    var r = await exec(CTL + ' route-add ' + name + ' ' + host, 40000);
    var j = parseJson(r.out);
    if (j && j.ok) { toast('已添加 ' + host + (j.restarted ? '，隧道已重启' : '，需启动生效')); if (j.restarted) cooldownToast(3); }
    else toast((j && j.msg) || '添加失败', true);
    lastTunnelSig = '';
    await refreshAll();
  }

  async function removeHost(name, host) {
    if (!confirm('确定删除域名 ' + host + '？\n会同时删除本地配置和 Cloudflare 上的 DNS 记录。')) return;
    toast('正在删除 ' + host + '…');
    var r = await exec(CTL + ' route-del ' + name + ' ' + host, 40000);
    var j = parseJson(r.out);
    if (j && j.ok) {
      var extra = j.restarted ? '，隧道已重启' : '';
      if (j.dnsDeleted) toast('已删除本地配置和 CF 记录' + extra);
      else { toast('本地已删，云端 DNS 删除失败' + extra); if (j.note) setTimeout(function () { toast(j.note); }, 2600); }
      if (j.restarted) cooldownToast(3);
    } else {
      toast((j && j.msg) || '移除失败', true);
    }
    lastTunnelSig = '';
    await refreshAll();
  }

  $('#btnTunnelRefresh').addEventListener('click', function () {
    lastTunnelSig = '';
    refreshTunnels();
    toast('已刷新');
  });

  /* ---------- 局域网扫描 ---------- */
  var scanBusy = false;
  function showScanPanel() { $('#scanPanel').hidden = false; }
  function hideScanPanel() { $('#scanPanel').hidden = true; }

  $('#btnScanClose').addEventListener('click', hideScanPanel);

  function renderHosts(hosts) {
    var box = $('#scanHosts');
    box.innerHTML = '';
    if (!hosts.length) { box.innerHTML = '<p class="empty">未发现在线设备</p>'; return; }
    hosts.forEach(function (ip) {
      var b = document.createElement('button');
      b.className = 'scan-item';
      b.textContent = ip;
      b.addEventListener('click', function () {
        Array.prototype.forEach.call(box.children, function (c) { c.classList.remove('active'); });
        b.classList.add('active');
        scanPorts(ip);
      });
      box.appendChild(b);
    });
  }

  function renderPorts(ip, ports) {
    var box = $('#scanPorts');
    $('#scanTitle').textContent = ip + ' 的开放端口';
    box.innerHTML = '';
    if (!ports.length) {
      // 没扫到常用端口：直接填 IP，端口留空让用户手写
      box.innerHTML = '<p class="empty">没扫到常用端口。可点下面按钮填入 IP，再手动补端口号：</p>';
      var b0 = document.createElement('button');
      b0.className = 'scan-item';
      b0.textContent = '用 ' + ip;
      b0.addEventListener('click', function () {
        $('#newTarget').value = ip + ':';
        hideScanPanel();
        var inp = $('#newTarget');
        try { inp.focus(); inp.setSelectionRange(inp.value.length, inp.value.length); } catch (e) {}
        toast('请补上端口号，如 ' + ip + ':8080');
      });
      box.appendChild(b0);
      return;
    }
    ports.forEach(function (item) {
      var p = item.port, svc = item.service || '';
      var b = document.createElement('button');
      b.className = 'scan-item port';
      b.innerHTML = '<b>:' + p + '</b>' + (svc ? '<i>' + esc(svc) + '</i>' : '');
      b.addEventListener('click', function () {
        $('#newTarget').value = ip + ':' + p;
        hideScanPanel();
        toast('已填入 ' + ip + ':' + p + (svc ? ' (' + svc + ')' : ''));
      });
      box.appendChild(b);
    });
  }

  async function scanPorts(ip) {
    $('#scanPorts').innerHTML = '<p class="empty">扫描端口…</p>';
    var r = await exec(CTL + ' scan-port ' + ip, 30000);
    var j = parseJson(r.out);
    if (j && j.ok) renderPorts(ip, j.ports || []);
    else { $('#scanPorts').innerHTML = '<p class="empty">端口扫描失败</p>'; }
  }

  $('#btnScan').addEventListener('click', async function () {
    if (scanBusy) return;
    scanBusy = true;
    showScanPanel();
    $('#scanTitle').textContent = '扫描局域网…（约 10 秒）';
    $('#scanHosts').innerHTML = '<p class="empty">扫描中…</p>';
    $('#scanPorts').innerHTML = '';
    try {
      var r = await exec(CTL + ' scan-lan', 60000);
      var j = parseJson(r.out);
      if (j && j.ok) {
        $('#scanTitle').textContent = '局域网 ' + (j.subnet || '') + ' 在线设备（点选后扫描端口）';
        renderHosts(j.hosts || []);
      } else {
        $('#scanHosts').innerHTML = '<p class="empty">' + esc((j && j.msg) || '扫描失败') + '</p>';
      }
    } finally {
      scanBusy = false;
    }
  });

  $('#btnCreateTunnel').addEventListener('click', async function () {
    var name = $('#newName').value.trim();
    var target = $('#newTarget').value.trim() || '127.0.0.1:5244';
    var host = $('#newHost').value.trim();
    var hostHdr = ($('#newHostHdr') || {}).value ? $('#newHostHdr').value.trim() : '';
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(name)) return toast('隧道名只能包含字母、数字、-、_', true);
    if (!/^[A-Za-z0-9.:_-]{1,64}$/.test(target)) return toast('目标地址不合法', true);
    var tp = target.indexOf(':') >= 0 ? target.split(':').pop() : target;
    if (!/^[0-9]{1,5}$/.test(tp)) return toast('端口不合法', true);
    if (host && !/^[A-Za-z0-9.-]{1,128}$/.test(host)) return toast('域名不合法', true);
    if (host && host.indexOf('.') === -1) return toast('请填完整域名，如 ' + host + '.example.com', true);
    if (hostHdr && !/^[A-Za-z0-9.:_-]{1,64}$/.test(hostHdr)) return toast('源站 Host 不合法', true);
    toast('创建中，请稍候…');
    var cmd = CTL + ' tunnel-create ' + name + ' ' + target + ' ' + (host || '-') +
              (hostHdr ? ' ' + hostHdr : '');
    var r = await exec(cmd, 60000);
    var j = parseJson(r.out);
    if (j && j.ok) {
      toast('已创建 ' + name);
      $('#newName').value = '';
      $('#newHost').value = '';
      if ($('#newHostHdr')) $('#newHostHdr').value = '';
      lastTunnelSig = '';
      await refreshAll();
    } else {
      toast((j && j.msg) || r.err || '创建失败，查看日志', true);
    }
  });

  /* ---------- 日志 ---------- */
  var logsBusy = false;
  var autoScroll = true;
  async function refreshLogs() {
    if (logsBusy) return;
    logsBusy = true;
    try {
      var box = $('#logFull');
      var r = await exec(CTL + ' logs 400');
      var text = r.out || '暂无日志';
      var atBottom = box.scrollHeight - box.scrollTop - box.clientHeight < 40;
      if (box.textContent !== text) {
        box.textContent = text;
        if (autoScroll && atBottom) box.scrollTop = box.scrollHeight;
      }
      var lines = text === '暂无日志' ? 0 : text.split('\n').length;
      $('#logMeta').textContent = '共 ' + lines + ' 行 · 2 秒自动刷新';
    } finally {
      logsBusy = false;
    }
  }
  $('#btnLogsRefresh').addEventListener('click', refreshLogs);
  $('#btnLogsClear').addEventListener('click', async function () {
    await exec(': > ' + DATA_DIR + '/cloudflared.log');
    refreshLogs();
    toast('日志已清空');
  });
  $('#logFull').addEventListener('scroll', function () {
    var box = $('#logFull');
    autoScroll = box.scrollHeight - box.scrollTop - box.clientHeight < 40;
  });

  /* ---------- 保存凭据 ---------- */
  $('#btnSaveToken').addEventListener('click', async function () {
    var v = $('#tokenInput').value.trim();
    if (!v) return toast('token 为空', true);
    var r = await pipe(CTL + ' set-token', v);
    var j = parseJson(r.out);
    if (j && j.ok) { toast('Token 已保存，需重启生效'); refreshStatus(); }
    else toast('保存失败', true);
  });
  $('#btnShowToken').addEventListener('click', async function () {
    var r = await exec(CTL + ' get-file token.txt');
    $('#tokenInput').value = r.out.trim();
    toast(r.out ? '已读取' : '还没有保存过 token', !r.out);
  });

  $('#btnSaveConfig').addEventListener('click', async function () {
    var v = $('#configInput').value;
    if (!v.trim()) return toast('config.yml 为空', true);
    var r = await pipe(CTL + ' set-config', v);
    var j = parseJson(r.out);
    if (j && j.ok) { toast('config.yml 已保存，需重启生效'); refreshStatus(); }
    else toast('保存失败', true);
  });
  $('#btnShowConfig').addEventListener('click', async function () {
    var r = await exec(CTL + ' get-file config.yml');
    $('#configInput').value = r.out;
    toast(r.out ? '已读取' : '还没有保存过 config.yml', !r.out);
  });

  $('#btnSaveCred').addEventListener('click', async function () {
    var name = $('#credName').value.trim() || 'credentials.json';
    if (!/^[A-Za-z0-9_.-]{1,64}$/.test(name)) return toast('文件名不合法', true);
    var v = $('#credInput').value.trim();
    if (!v) return toast('内容为空', true);
    var r = await pipe(CTL + ' set-credentials ' + name, v);
    var j = parseJson(r.out);
    if (j && j.ok) toast('已保存 ' + name + '，需重启生效');
    else toast('保存失败', true);
  });

  /* ---------- 授权 ---------- */
  var loginPoll = null;
  function stopLoginPoll() {
    if (loginPoll) { clearInterval(loginPoll); loginPoll = null; }
    $('#btnLoginCancel').hidden = true;
  }

  // 拿到链接前的轮询：首次授权 / 重新授权共用
  function watchLoginUrl() {
    toast('正在获取授权链接…');
    $('#loginBox').hidden = true;
    $('#btnLoginCancel').hidden = false;
    var tries = 0;
    stopLoginPoll();
    loginPoll = setInterval(async function () {
      tries++;
      var u = await exec(CTL + ' login-url');
      var uj = parseJson(u.out);
      if (uj && uj.url) {
        clearInterval(loginPoll);
        loginPoll = null;
        $('#loginUrl').href = uj.url;
        $('#loginUrl').textContent = uj.url;
        $('#loginBox').hidden = false;
        exec("am start -a android.intent.action.VIEW -d '" + uj.url + "'");
        toast('已调起浏览器，完成后点「检查授权结果」');
      } else if (tries > 25) {
        clearInterval(loginPoll);
        loginPoll = null;
        toast('获取链接超时，请查看日志', true);
      }
    }, 1000);
  }

  $('#btnLogin').addEventListener('click', async function () {
    // 已经授权过就不再起 login 进程：cloudflared 会因为 cert.pem 已存在
    // 直接退出（"which login would overwrite"），页面只会白等到超时。
    var st = await exec(CTL + ' login-status');
    var sj = parseJson(st.out);
    if (sj && sj.done) {
      return toast('已授权，无需重新登录；要换账号请点「重新授权」');
    }
    var r = await exec(CTL + ' login-start');
    var j = parseJson(r.out);
    if (!j || !j.ok) return toast((j && j.msg) || '启动授权失败', true);
    watchLoginUrl();
  });

  var reloginArmed = false, reloginTimer = null;
  function resetRelogin() {
    reloginArmed = false;
    var b = $('#btnRelogin');
    if (b) { b.textContent = '重新授权'; b.classList.remove('armed'); }
    if (reloginTimer) { clearTimeout(reloginTimer); reloginTimer = null; }
  }
  $('#btnRelogin').addEventListener('click', async function () {
    if (!reloginArmed) {
      reloginArmed = true;
      this.textContent = '确认清证书?';
      this.classList.add('armed');
      reloginTimer = setTimeout(resetRelogin, 3000);
      return;
    }
    resetRelogin();
    var r = await exec(CTL + ' login-relogin');
    var j = parseJson(r.out);
    if (!j || !j.ok) return toast((j && j.msg) || '启动授权失败', true);
    watchLoginUrl();
  });

  $('#btnLoginStatus').addEventListener('click', async function () {
    var r = await exec(CTL + ' login-status');
    var j = parseJson(r.out);
    if (j && j.done) {
      toast('授权成功，cert.pem 已就位');
      $('#loginBox').hidden = true;
      stopLoginPoll();
      await refreshAll();
    } else {
      toast('还没完成授权', true);
    }
  });

  $('#btnLoginCancel').addEventListener('click', async function () {
    await exec(CTL + ' login-cancel');
    stopLoginPoll();
    $('#loginBox').hidden = true;
    toast('已取消授权');
  });

  /* ---------- 协议 / DNS ---------- */
  async function refreshDns() {
    var r = await exec('cat ' + DATA_DIR + '/resolv.conf');
    var box = $('#dnsPreview');
    if (box) box.textContent = (r.out && r.out.trim()) || '（空）';
    var md = $('#infoModDir');
    if (md) md.textContent = MOD_DIR;
  }

  $$('[data-dns]').forEach(function (btn) {
    btn.addEventListener('click', function () {
      pendingDns = btn.dataset.dns;
      $$('[data-dns]').forEach(function (b) { b.classList.toggle('active', b === btn); });
      $('#dnsCustom').hidden = pendingDns !== 'custom';
      var dnsLabels = {auto:'自动',ali:'阿里',tencent:'腾讯',google:'Google',cf:'Cloudflare',custom:'自定义'};
      $('#dnsModeBadge').textContent = '待应用: ' + (dnsLabels[pendingDns] || pendingDns);
    });
  });

  $('#btnDnsProbe').addEventListener('click', async function () {
    toast('正在测速 8 个 DNS…');
    var box = $('#dnsProbe');
    box.hidden = false;
    box.innerHTML = '<div class="probe-row">测速中…</div>';
    var r = await exec(CTL + ' dns-probe', 45000);
    var arr = parseJson(r.out);
    if (!Array.isArray(arr)) { box.innerHTML = '<div class="probe-row err">测速失败</div>'; return toast('测速失败', true); }
    arr.sort(function (a, b) { return a.ms - b.ms; });
    var labels = {ali:'阿里 223.5.5.5',ali2:'阿里 223.6.6.6',tencent:'腾讯 119.29',tencent2:'腾讯 182.254',google:'Google 8.8.8.8',google2:'Google 8.8.4.4',cf:'CF 1.1.1.1',cf2:'CF 1.0.0.1'};
    box.innerHTML = '';
    arr.forEach(function (d) {
      var row = document.createElement('div');
      row.className = 'probe-row';
      row.innerHTML = '<span>' + esc(labels[d.name] || d.name) + '</span><b class="' + (d.ok ? 'ok' : 'err') + '">' + (d.ok ? d.ms + ' ms' : '不通') + '</b>';
      box.appendChild(row);
    });
    toast('测速完成');
  });

  $('#btnDnsApply').addEventListener('click', async function () {
    var m = pendingDns || 'auto';
    var args = m;
    if (m === 'custom') {
      var d1 = $('#dns1Input').value.trim();
      var d2 = $('#dns2Input').value.trim();
      if (!d1) return toast('请填 DNS1', true);
      args = m + ' ' + d1 + (d2 ? ' ' + d2 : '');
    }
    toast('正在应用 DNS…');
    var r = await exec(CTL + ' set-dns ' + args, 45000);
    var j = parseJson(r.out);
    if (j && j.ok) {
      pendingDns = null;
      await refreshDns();
      await restartAll();
    } else toast((j && j.msg) || '应用失败', true);
  });

  $('#btnInfoRefresh').addEventListener('click', refreshDns);
  var rb = $('#btnRecon');
  if (rb) rb.addEventListener('click', refreshRecon);

  /* ---------- tab ---------- */
  function switchTab(tab) {
    document.body.dataset.tab = tab;
    $$('.tabbar button').forEach(function (b) { b.classList.toggle('active', b.dataset.tab === tab); });
    $$('[data-pane]').forEach(function (p) { p.hidden = p.dataset.pane !== tab; });
    localStorage.setItem('cf-tab', tab);
    if (tab === 'logs') refreshLogs();
    if (tab === 'tunnels') { refreshAll(); refreshRecon(); }
    if (tab === 'more' || tab === 'overview') refreshDns();
  }
  $$('.tabbar button').forEach(function (btn) {
    btn.addEventListener('click', function () { switchTab(btn.dataset.tab); });
  });

  /* ---------- 主题 ---------- */
  function applyTheme(t) {
    document.body.dataset.theme = t;
    // color-scheme 必须落在 html 上：只写在 body 或 meta 里，
    // 手机浏览器的夜间模式仍会把整页压暗，看起来白天模式没生效。
    document.documentElement.style.colorScheme = t === 'light' ? 'light only' : 'dark';
  }
  var savedTheme = localStorage.getItem('cf-theme') || 'dark';
  applyTheme(savedTheme);
  $('#themeBtn').addEventListener('click', function () {
    var next = document.body.dataset.theme === 'light' ? 'dark' : 'light';
    applyTheme(next);
    localStorage.setItem('cf-theme', next);
  });

  /* ---------- 输入框聚焦滚动 ---------- */
  document.addEventListener('focusin', function (e) {
    var t = e.target;
    if (t && (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA')) {
      setTimeout(function () {
        try { t.scrollIntoView({ block: 'center', behavior: 'smooth' }); } catch (err) {}
      }, 350);
    }
  });

  /* ---------- 初始化 ---------- */
  async function loadSaved() {
    var t = await exec(CTL + ' get-file token.txt');
    if (t.out) $('#tokenInput').value = t.out.trim();
    var g = await exec(CTL + ' get-file config.yml');
    if (g.out) $('#configInput').value = g.out;
  }

  if (!window.ksu) {
    var warn = document.createElement('div');
    warn.className = 'toast err';
    warn.style.position = 'fixed';
    warn.style.top = 'calc(16px + env(safe-area-inset-top))';
    warn.style.zIndex = '200';
    warn.textContent = '未检测到 ksu 接口，请从 KernelSU 管理器打开';
    document.body.appendChild(warn);
  }

  (async function init() {
    var tab = localStorage.getItem('cf-tab') || 'overview';
    switchTab(tab);
    await refreshAll();
    await loadSaved();
    if (tab === 'logs') refreshLogs();
    if (tab === 'tunnels') { refreshAll(); refreshRecon(); }
    if (tab === 'more' || tab === 'overview') refreshDns();

    setInterval(function () {
      var t = document.body.dataset.tab;
      if (t === 'overview' || t === 'tunnels') refreshAll();
    }, 3000);
    setInterval(function () {
      if (document.body.dataset.tab === 'logs') refreshLogs();
    }, 2000);
  })();
})();
