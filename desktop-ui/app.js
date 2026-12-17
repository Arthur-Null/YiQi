// C2, C3, C6, C7: Windows（WebView2）与 Linux（WebKitGTK）共享的一炁设置页。
// 页面只渲染宿主下发的状态快照、只向宿主发送语义动作，不保存任何同步凭据；协议见 BRIDGE.md。
(() => {
  'use strict';

  const $ = (id) => document.getElementById(id);

  const STATUS = {
    unpaired: { label: '未配对', dot: '' },
    connecting: { label: '连接中…', dot: 'warning' },
    connected: { label: '已连接', dot: 'connected' },
    offline: { label: '暂时连不上服务器，稍后自动重试', dot: 'warning' },
    invalid: { label: '这台设备已不在同步组中，请重新加入', dot: 'warning' },
  };

  const DEFAULT_STATE = {
    version: '',
    platform: '',
    scheme: 'flypy',
    hotkeyLabel: 'Ctrl + Shift + 1',
    hotkeyIsDefault: true,
    hotkeyError: '',
    schemeNote: '',
    imReady: true,
    imGuide: null,
    status: 'unpaired',
    statusLabel: '',
    serverHost: '',
    paired: false,
    inviteCode: '',
    inviteSecondsLeft: 0,
    busy: false,
    message: '',
    updateVersion: '',
    updateMessage: '',
    updateBusy: false,
    checkMessage: '',
    betaUpdates: false,
    theme: '',
    airdrop: null,
  };

  let state = { ...DEFAULT_STATE };
  let recording = false;
  let localHotkeyError = '';
  let inviteDeadline = 0;
  let inviteTick = null;
  let view = 'home'; // 'home' 设置首页 / 'airdrop' 隔空传送页

  // ---------- 宿主桥接 ----------

  function createBridge() {
    const wv = window.chrome && window.chrome.webview;
    if (wv) {
      wv.addEventListener('message', (e) => {
        let data = e.data;
        if (typeof data === 'string') {
          try { data = JSON.parse(data); } catch (_) { return; }
        }
        if (data && typeof data === 'object') window.yiqiRender(data.state || data);
      });
      return { kind: 'webview2', send: (m) => wv.postMessage(JSON.stringify(m)) };
    }
    const wk = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.yiqi;
    if (wk) return { kind: 'webkitgtk', send: (m) => wk.postMessage(JSON.stringify(m)) };
    return createMock();
  }

  function send(action, payload) {
    bridge.send({ action, ...(payload || {}) });
  }

  // 宿主调用：window.yiqiRender(快照)。可传完整快照，也可只传变化的字段。
  window.yiqiRender = (patch) => {
    if (!patch || typeof patch !== 'object') return;
    state = { ...state, ...patch };
    if ('inviteSecondsLeft' in patch || 'inviteCode' in patch) {
      inviteDeadline = state.inviteCode ? Date.now() + Math.max(0, Number(state.inviteSecondsLeft) || 0) * 1000 : 0;
    }
    if ('hotkeyLabel' in patch || 'hotkeyError' in patch) localHotkeyError = '';
    if ('airdrop' in patch) onRenameResult(state.airdrop);
    render();
  };

  // ---------- 渲染 ----------

  function show(el, visible) { el.hidden = !visible; }
  function text(el, s) { el.textContent = s || ''; show(el, !!s); }

  function render() {
    const s = state;

    // 宿主可强制浅 / 深色；空串表示跟随系统
    const root = document.documentElement;
    if (s.theme === 'light' || s.theme === 'dark') root.dataset.theme = s.theme;
    else if (bridge.kind !== 'mock') delete root.dataset.theme;

    // 1. 更新提示
    show($('updateCard'), !!s.updateVersion);
    if (s.updateVersion) {
      $('updateTitle').textContent = s.version
        ? `有新版本 ${s.updateVersion}（当前 ${s.version}）`
        : `有新版本 ${s.updateVersion}`;
      text($('updateNote'), s.updateMessage);
      $('installBtn').disabled = !!s.updateBusy;
    }

    // 2. 输入法未就绪引导
    show($('imCard'), s.imReady === false);
    if (s.imReady === false) renderGuide(s.imGuide || {});

    // 3. 输入方式
    for (const b of document.querySelectorAll('.segmented button')) {
      b.setAttribute('aria-checked', String(b.dataset.scheme === s.scheme));
    }
    const hk = $('hotkeyBtn');
    if (!recording) hk.textContent = s.hotkeyLabel || '未设置';
    hk.classList.toggle('recording', recording);
    show($('hotkeyReset'), !recording && !s.hotkeyIsDefault);
    text($('hotkeyError'), localHotkeyError || s.hotkeyError);
    if (s.schemeNote) $('schemeNote').textContent = s.schemeNote;

    // 4. 同步
    const st = STATUS[s.status] || STATUS.unpaired;
    $('statusDot').className = 'dot' + (st.dot ? ' ' + st.dot : '');
    $('statusText').textContent = s.statusLabel || st.label;
    $('serverHost').textContent = s.serverHost || '';

    const inviting = !!(s.paired && s.inviteCode);
    show($('unpairedView'), !s.paired);
    show($('pairedView'), s.paired && !inviting);
    show($('inviteView'), inviting);
    $('joinBtn').disabled = !!s.busy;
    $('registerBtn').disabled = !!s.busy;
    $('inviteBtn').disabled = !!s.busy;
    if (inviting) {
      $('inviteHost').textContent = s.serverHost || '';
      const c = String(s.inviteCode);
      $('inviteCode').textContent = c.length === 6 ? `${c.slice(0, 3)} ${c.slice(3)}` : c;
      startInviteTick();
    } else {
      stopInviteTick();
    }
    text($('syncMessage'), s.message);

    // 5. 底部
    $('versionText').textContent = s.version ? `版本 ${s.version}` : '';
    $('betaCheck').checked = !!s.betaUpdates;
    $('checkMessage').textContent = s.updateVersion ? '' : (s.checkMessage || '');

    // 6. 隔空传送页
    show($('page'), view === 'home');
    show($('airdropPage'), view === 'airdrop');
    if (view === 'airdrop') renderAirdrop();
  }

  function renderGuide(g) {
    $('imTitle').textContent = g.title || '还差一步：启用一炁输入法';
    const ol = $('imSteps');
    ol.replaceChildren(...(g.steps || []).map((step) => {
      const li = document.createElement('li');
      li.textContent = step;
      return li;
    }));
    show(ol, (g.steps || []).length > 0);
    text($('imNote'), g.note);
    const btn = $('imBtn');
    btn.textContent = g.button || '打开输入法设置';
    show(btn, g.button !== '');
  }

  function startInviteTick() {
    updateInviteTimer();
    if (!inviteTick) inviteTick = setInterval(updateInviteTimer, 1000);
  }

  function stopInviteTick() {
    clearInterval(inviteTick);
    inviteTick = null;
  }

  function updateInviteTimer() {
    const left = Math.max(0, Math.round((inviteDeadline - Date.now()) / 1000));
    $('inviteTimer').textContent = left > 0
      ? `${Math.floor(left / 60)}:${String(left % 60).padStart(2, '0')} 内有效，请保持此窗口打开`
      : '已过期，请重新生成';
  }

  // ---------- 快捷键录制 ----------

  const MODIFIER_KEYS = new Set(['Control', 'Alt', 'Shift', 'Meta', 'OS', 'AltGraph']);

  function keyName(e) {
    const c = e.code || '';
    if (/^Key[A-Z]$/.test(c)) return c.slice(3);
    if (/^Digit[0-9]$/.test(c)) return c.slice(5);
    if (/^Numpad[0-9]$/.test(c)) return 'Num ' + c.slice(6);
    if (/^F([1-9]|1[0-2])$/.test(c)) return c;
    const named = {
      Space: 'Space', Backquote: '`', Minus: '-', Equal: '=', BracketLeft: '[', BracketRight: ']',
      Backslash: '\\', Semicolon: ';', Quote: "'", Comma: ',', Period: '.', Slash: '/',
    };
    if (named[c]) return named[c];
    return e.key && e.key.length === 1 ? e.key.toUpperCase() : (e.key || c);
  }

  function modifiersLabel(e) {
    const parts = [];
    if (e.ctrlKey) parts.push('Ctrl');
    if (e.altKey) parts.push('Alt');
    if (e.shiftKey) parts.push('Shift');
    if (e.metaKey) parts.push(state.platform === 'linux' ? 'Super' : 'Win');
    return parts;
  }

  function startRecording() {
    recording = true;
    localHotkeyError = '';
    $('hotkeyBtn').textContent = '请按下新的快捷键…（Esc 取消）';
    send('recordHotkey', { active: true });
    render();
  }

  function stopRecording(notify = true) {
    if (!recording) return;
    recording = false;
    if (notify) send('recordHotkey', { active: false });
    render();
  }

  function onRecordKey(e) {
    if (!recording) return;
    e.preventDefault();
    e.stopPropagation();
    if (e.key === 'Escape' && !e.ctrlKey && !e.altKey && !e.shiftKey && !e.metaKey) {
      localHotkeyError = '';
      stopRecording();
      return;
    }
    const mods = modifiersLabel(e);
    if (MODIFIER_KEYS.has(e.key)) {
      $('hotkeyBtn').textContent = mods.join(' + ') + ' + …';
      return;
    }
    const isFn = /^F([1-9]|1[0-2])$/.test(e.code || e.key);
    if (!isFn && !(e.ctrlKey || e.altKey || e.metaKey)) {
      localHotkeyError = '快捷键需包含 Ctrl 或 Alt（F1–F12 可单独使用），请重新按下。';
      text($('hotkeyError'), localHotkeyError);
      return;
    }
    const label = [...mods, keyName(e)].join(' + ');
    send('setHotkey', {
      ctrl: e.ctrlKey, alt: e.altKey, shift: e.shiftKey, meta: e.metaKey,
      key: e.key, code: e.code, label,
    });
    recording = false;
    localHotkeyError = '';
    $('hotkeyBtn').textContent = label;
    render();
  }

  // ---------- 事件 ----------

  function bind() {
    for (const b of document.querySelectorAll('.segmented button')) {
      b.addEventListener('click', () => {
        if (b.dataset.scheme === state.scheme) return;
        state.scheme = b.dataset.scheme; // 先行高亮，宿主随后下发确认后的快照
        render();
        send('chooseScheme', { scheme: b.dataset.scheme });
      });
    }
    $('hotkeyBtn').addEventListener('click', () => (recording ? stopRecording() : startRecording()));
    $('hotkeyReset').addEventListener('click', () => send('resetHotkey'));
    window.addEventListener('keydown', onRecordKey, true);
    window.addEventListener('blur', () => stopRecording());

    const server = $('serverInput');
    const code = $('codeInput');
    code.addEventListener('input', () => { code.value = code.value.replace(/\D/g, '').slice(0, 6); });
    const pairPayload = () => ({ server: server.value.trim(), code: code.value.trim() });
    $('joinBtn').addEventListener('click', () => send('join', pairPayload()));
    $('registerBtn').addEventListener('click', () => send('register', pairPayload()));
    code.addEventListener('keydown', (e) => { if (e.key === 'Enter' && !state.busy) send('join', pairPayload()); });

    $('inviteBtn').addEventListener('click', () => send('startInvite'));
    $('inviteDone').addEventListener('click', () => send('stopInvite'));
    $('inviteRegen').addEventListener('click', () => send('startInvite'));

    $('leaveBtn').addEventListener('click', openConfirm);
    $('confirmCancel').addEventListener('click', closeConfirm);
    $('confirmOk').addEventListener('click', () => { closeConfirm(); send('leave'); });
    $('confirmLeave').addEventListener('click', (e) => { if (e.target === $('confirmLeave')) closeConfirm(); });
    window.addEventListener('keydown', trapConfirmKeys, true);

    $('installBtn').addEventListener('click', () => send('installUpdate'));
    $('imBtn').addEventListener('click', () => send('openImSettings'));
    $('checkBtn').addEventListener('click', () => send('checkUpdate'));
    $('betaCheck').addEventListener('change', (e) => send('setBetaUpdates', { enabled: e.target.checked }));
    bindAirdrop();

    // 宿主可据此调整窗口高度
    if (window.ResizeObserver) {
      let last = 0;
      const ro = new ResizeObserver(() => {
        const visible = view === 'airdrop' ? $('airdropPage') : $('page');
        const h = Math.ceil(visible.getBoundingClientRect().height);
        if (h && h !== last) { last = h; send('contentSize', { width: 560, height: h }); }
      });
      ro.observe($('page'));
      ro.observe($('airdropPage'));
    }
  }

  // ---------- 隔空传送（BRIDGE.md 第 7 节） ----------
  // 页面只发设备 ID、传送 ID 和展示用的名称；选文件、拖放取路径、读文件、保存与「打开所在文件夹」全部由原生宿主完成。

  const ICONS = {
    desktop: '<svg viewBox="0 0 32 32"><rect x="3" y="5" width="26" height="17" rx="1.5"/><path d="M12 27h8M14 22l-1 5M18 22l1 5"/></svg>',
    mobile: '<svg viewBox="0 0 32 32"><rect x="9" y="3" width="14" height="26" rx="2.5"/><path d="M14 6.5h4"/></svg>',
    tablet: '<svg viewBox="0 0 32 32"><rect x="5" y="3" width="22" height="26" rx="2.5"/><path d="M14 25.5h4"/></svg>',
  };

  const OUT_STATES = {
    sending: ['发送中', ''], waiting: ['等待对方接收', ''], received: ['对方已接收', 'ok'],
    cancelled: ['已取消发送', ''], rejected: ['对方已拒绝', 'warn'], expired: ['已过期', 'warn'], failed: ['发送失败', 'bad'],
  };
  const IN_STATES = {
    ready: ['待接收', ''], receiving: ['接收中', ''], verifying: ['正在校验', ''], savedPending: ['已保存，等待确认', ''],
    saved: ['已保存', 'ok'], cancelled: ['对方已取消发送', ''], rejected: ['已拒绝', 'warn'],
    expired: ['文件已过期，请对方重新发送', 'warn'], failed: ['接收失败', 'bad'],
  };

  const air = {
    localMessage: '',
    localTimer: null,
    editing: false,
    renameInput: null,
    renameSeq: 0,
    pendingShown: '',
    menuDevice: null,
    awaitRename: 0,
  };

  function fmtSize(n) {
    n = Number(n) || 0;
    if (n < 1024) return `${n} B`;
    const units = ['KB', 'MB', 'GB'];
    let v = n / 1024;
    let i = 0;
    while (v >= 1024 && i < units.length - 1) { v /= 1024; i++; }
    return `${v < 10 ? v.toFixed(1) : Math.round(v)} ${units[i]}`;
  }

  function fmtTime(ms) {
    if (!ms) return '';
    const d = new Date(Number(ms));
    const hm = `${String(d.getHours()).padStart(2, '0')}:${String(d.getMinutes()).padStart(2, '0')}`;
    const now = new Date();
    if (d.toDateString() === now.toDateString()) return `今天 ${hm}`;
    if (d.getFullYear() === now.getFullYear()) return `${d.getMonth() + 1}月${d.getDate()}日 ${hm}`;
    return `${d.getFullYear()}/${d.getMonth() + 1}/${d.getDate()} ${hm}`;
  }

  function fmtLastSeen(ms) {
    if (!ms) return '最近活跃 · 未知';
    const d = new Date(Number(ms));
    const hm = `${String(d.getHours()).padStart(2, '0')}:${String(d.getMinutes()).padStart(2, '0')}`;
    return `最近活跃 · ${d.getFullYear()}/${d.getMonth() + 1}/${d.getDate()} ${hm}`;
  }

  function fmtLeft(ms) {
    const left = Math.floor((Number(ms) - Date.now()) / 60000);
    if (!ms || left <= 0) return '即将过期';
    if (left < 60) return `剩余 ${left} 分钟`;
    return `剩余 ${Math.floor(left / 60)} 小时`;
  }

  function el(tag, cls, textContent) {
    const e = document.createElement(tag);
    if (cls) e.className = cls;
    if (textContent != null) e.textContent = textContent;
    return e;
  }

  function iconFor(formFactor) {
    const span = el('span', 'device-icon');
    span.setAttribute('aria-hidden', 'true');
    span.innerHTML = ICONS[formFactor] || ICONS.desktop; // 固定的内置图标，不含任何宿主数据
    return span;
  }

  function btn(label, cls, onClick) {
    const b = el('button', cls, label);
    b.type = 'button';
    b.addEventListener('click', onClick);
    return b;
  }

  function airMessage(textValue) {
    air.localMessage = textValue || '';
    clearTimeout(air.localTimer);
    if (textValue) air.localTimer = setTimeout(() => { air.localMessage = ''; render(); }, 5000);
    render();
  }

  // 宿主原生代码直接给出的提示（例如 WebView2 拖放了多个文件）
  window.yiqiAirNote = (msg) => airMessage(String(msg || ''));

  function openAirdrop() {
    stopRecording();
    view = 'airdrop';
    render();
    send('airdropOpen');
    $('airdropTitle').focus({ preventScroll: true }); // 读屏从页面标题开始，不在返回按钮上画焦点框
    window.scrollTo(0, 0);
  }

  function closeAirdrop(focusId) {
    closeMenu();
    air.editing = false;
    view = 'home';
    render();
    const target = $(focusId || 'airdropEntry');
    if (target) { target.focus(); target.scrollIntoView({ block: 'nearest' }); }
  }

  function renderAirdrop() {
    const a = state.airdrop || { phase: state.paired ? 'checking' : 'unpaired' };
    const phase = state.paired ? (a.phase || 'checking') : 'unpaired';
    const blocked = {
      unpaired: ['请先加入同步组，才能向其他设备传文件', '去关联'],
      checking: ['正在连接中转服务器…', ''],
      upgrade: ['当前中转服务器暂不支持隔空传送，请升级中转服务后重试', '重新检查'],
      auth: ['同步组认证已失效，请检查配对：在设置页退出同步组后重新加入。', '检查配对'],
      network: [`网络异常，暂时无法连接隔空传送${a.message ? `：${a.message}` : ''}`, '重试'],
    }[phase];
    show($('airdropBlocked'), !!blocked);
    if (blocked) {
      $('airdropBlockedText').textContent = blocked[0];
      const b = $('airdropBlockedBtn');
      b.textContent = blocked[1];
      show(b, !!blocked[1]);
      b.dataset.phase = phase;
    }
    const usable = (phase === 'ok' || phase === 'network') && !!a.self;
    show($('airdropMain'), usable);
    text($('airdropMessage'), air.localMessage || (phase === 'ok' ? a.message : ''));
    if (!usable) return;

    renderDevices(a);
    renderTransfers(a);
    maybeConfirmPending(a);
  }

  function renderDevices(a) {
    const list = $('deviceList');
    const hadFocus = air.renameInput && document.activeElement === air.renameInput;
    const rows = [];

    // 本机置顶：「本机」标识 + 改名，不可发给自己
    const self = a.self;
    const me = el('div', 'device-row');
    me.appendChild(iconFor(self.formFactor));
    const meText = el('div', 'device-text');
    if (air.editing) {
      if (!air.renameInput) {
        air.renameInput = el('input');
        air.renameInput.type = 'text';
        air.renameInput.maxLength = 128;
        air.renameInput.setAttribute('aria-label', '本机名称');
        air.renameInput.addEventListener('keydown', (e) => {
          if (e.key === 'Enter') { e.preventDefault(); submitRename(); }
          if (e.key === 'Escape') { e.preventDefault(); e.stopPropagation(); cancelRename(); }
        });
      }
      const form = el('div', 'rename');
      form.appendChild(air.renameInput);
      form.appendChild(btn('保存', 'btn small primary', submitRename));
      form.appendChild(btn('取消', 'btn small', cancelRename));
      meText.appendChild(form);
      if (a.renameSeq === air.renameSeq && a.renameError) meText.appendChild(el('span', 'device-sub error-text', a.renameError));
    } else {
      const name = el('span', 'device-name', self.name || '本机');
      name.appendChild(el('span', 'badge', '本机'));
      meText.appendChild(name);
      meText.appendChild(el('span', 'device-sub', '不能发给自己'));
    }
    me.appendChild(meText);
    if (!air.editing) {
      const edit = btn('编辑名称', 'link-btn', startRename);
      me.appendChild(edit);
    }
    rows.push(me);

    // 其他设备：在线优先、再按最近活跃（宿主已排好序）
    let offline = false;
    for (const d of a.devices || []) {
      const row = el('div', 'device-row');
      row.dataset.deviceId = d.id;
      row.appendChild(iconFor(d.formFactor));
      const t = el('div', 'device-text');
      t.appendChild(el('span', 'device-name', d.valid === false ? '未知设备' : d.name));
      const sub = el('span', 'device-sub');
      const dot = el('span', 'dot' + (d.online ? ' connected' : ''));
      sub.appendChild(dot);
      sub.appendChild(document.createTextNode(d.online ? '在线' : fmtLastSeen(d.lastSeenAt)));
      t.appendChild(sub);
      row.appendChild(t);
      if (!d.online) offline = true;
      const more = btn('⋯', 'icon-btn', (e) => openMenu(e.currentTarget, d));
      more.setAttribute('aria-label', `${d.name || '设备'} 更多操作`);
      more.setAttribute('aria-haspopup', 'menu');
      row.appendChild(more);
      const sendBtn = btn('传文件', 'pill', () => send('airdropPick', { deviceId: d.id }));
      sendBtn.disabled = d.valid === false;
      if (d.valid === false) sendBtn.title = '无法验证这台设备，暂时不能发送';
      sendBtn.setAttribute('aria-label', `传文件给 ${d.name || '设备'}`);
      row.appendChild(sendBtn);
      if (d.valid !== false) bindDrop(row, d);
      rows.push(row);
    }
    list.replaceChildren(...rows);
    if (hadFocus && air.renameInput) air.renameInput.focus();

    const hint = !(a.devices || []).length
      ? '关联另一台设备后即可传文件。'
      : (offline ? '对方离线时也能发送：对方上线后可接收，文件默认保留 24 小时。也可以把单个文件直接拖到设备行上发送。' : '也可以把单个文件直接拖到设备行上发送。');
    text($('deviceHint'), hint);
  }

  function renderTransfers(a) {
    const inbox = a.inbox || [];
    $('inboxList').replaceChildren(...inbox.map((t) => xferRow(t, 'in', true)));
    show($('inboxEmpty'), inbox.length === 0);
    const records = a.records || [];
    $('recordList').replaceChildren(...records.map((t) => xferRow(t, t.dir, false)));
    show($('recordEmpty'), records.length === 0);
  }

  function xferRow(t, dir, isInbox) {
    const row = el('div', 'xfer-row' + (isInbox ? ' fresh' : ''));
    const arrow = el('span', 'xfer-dir', dir === 'out' ? '↑' : '↓');
    arrow.setAttribute('aria-label', dir === 'out' ? '发出' : '收到');
    row.appendChild(arrow);
    const body = el('div', 'xfer-body');
    body.appendChild(el('span', 'xfer-name', t.fileName || '文件'));
    const peer = dir === 'out' ? `发给 ${t.peerName || '未知设备'}` : `来自 ${t.peerName || '未知设备'}`;
    const meta = [peer, t.size != null ? fmtSize(t.size) : '', isInbox ? fmtLeft(t.expiresAt) : fmtTime(t.time)];
    body.appendChild(el('span', 'xfer-meta', meta.filter(Boolean).join(' · ')));

    const [label, tone] = (dir === 'out' ? OUT_STATES : IN_STATES)[t.state] || [t.state || '', ''];
    const moving = t.state === 'sending' || t.state === 'receiving';
    if (moving) {
      const bar = el('div', 'progress');
      const fill = el('span');
      const pct = t.total > 0 ? Math.min(100, Math.round((t.bytes / t.total) * 100)) : 0;
      fill.style.width = `${pct}%`;
      bar.appendChild(fill);
      body.appendChild(bar);
    }
    const foot = el('div', 'xfer-foot');
    let stateText = label;
    if (moving && t.total > 0) stateText += ` ${fmtSize(t.bytes)} / ${fmtSize(t.total)}`;
    if (t.state === 'failed' && t.error) stateText += `：${t.error}`;
    foot.appendChild(el('span', 'xfer-state' + (tone ? ' ' + tone : ''), stateText));
    const actions = el('span', 'xfer-actions');
    if (t.canCancel) {
      actions.appendChild(btn(dir === 'out' ? '取消发送' : '取消下载', 'link-btn', () => confirmCancel(t, dir)));
    }
    if (t.canReject) actions.appendChild(btn('拒绝', 'link-btn danger', () => confirmReject(t)));
    if (t.canRetry) actions.appendChild(btn('重试', 'link-btn', () => send('airdropRetryTransfer', { transferId: t.id })));
    if (t.canReveal) actions.appendChild(btn('打开所在文件夹', 'link-btn', () => send('airdropReveal', { transferId: t.id })));
    if (actions.childNodes.length) foot.appendChild(actions);
    body.appendChild(foot);
    row.appendChild(body);
    return row;
  }

  function confirmCancel(t, dir) {
    if (dir !== 'out') { send('airdropCancel', { transferId: t.id }); return; }
    openAirDialog({
      title: '取消发送？',
      body: `「${t.fileName || '文件'}」将不再发给 ${t.peerName || '对方'}。`,
      ok: '取消发送', danger: true, cancel: '继续发送',
      onOk: () => send('airdropCancel', { transferId: t.id }),
    });
  }

  function confirmReject(t) {
    openAirDialog({
      title: '拒绝接收这个文件？',
      body: `「${t.fileName || '文件'}」会被拒收，中转服务器上的副本随即删除，对方需要重新发送。`,
      ok: '拒绝', danger: true,
      onOk: () => send('airdropReject', { transferId: t.id }),
    });
  }

  function maybeConfirmPending(a) {
    const p = a.pending;
    if (!p || !p.token || p.token === air.pendingShown) return;
    air.pendingShown = p.token;
    openAirDialog({
      title: `发送给 ${p.deviceName || '这台设备'}？`,
      body: `${p.fileName || '文件'}（${fmtSize(p.size)}）`,
      ok: '发送',
      onOk: () => send('airdropConfirmSend', { token: p.token }),
      onCancel: () => send('airdropDismissSend', { token: p.token }),
    });
  }

  // 本机改名：去首尾空白后 1–128 个 UTF-8 字节、无控制字符；保存失败时保留输入供重试
  function startRename() {
    air.editing = true;
    render();
    if (air.renameInput) {
      air.renameInput.value = (state.airdrop && state.airdrop.self && state.airdrop.self.name) || '';
      air.renameInput.focus();
      air.renameInput.select();
    }
  }

  function cancelRename() {
    air.editing = false;
    render();
  }

  function submitRename() {
    const name = (air.renameInput ? air.renameInput.value : '').trim();
    const bytes = new TextEncoder().encode(name).length;
    // eslint-disable-next-line no-control-regex
    if (bytes < 1 || bytes > 128 || /[\u0000-\u001f\u007f-\u009f]/.test(name)) {
      airMessage('名称需为 1–128 个字节，且不能包含控制字符。');
      return;
    }
    air.renameSeq += 1;
    air.awaitRename = air.renameSeq;
    send('airdropRename', { name, seq: air.renameSeq });
  }

  function onRenameResult(a) {
    if (!air.awaitRename || !a || a.renameSeq !== air.awaitRename) return;
    if (!a.renameError) {
      air.awaitRename = 0;
      air.editing = false;
    }
  }

  // 「更多」菜单：只有「从列表移除」
  function openMenu(anchor, device) {
    const menu = $('deviceMenu');
    air.menuDevice = device;
    const r = anchor.getBoundingClientRect();
    menu.style.top = `${Math.round(r.bottom + 4)}px`;
    menu.style.left = `${Math.round(Math.max(8, r.right - 150))}px`;
    show(menu, true);
    $('menuRemove').focus();
  }

  function closeMenu() {
    show($('deviceMenu'), false);
  }

  function confirmRemove() {
    const d = air.menuDevice;
    closeMenu();
    if (!d) return;
    openAirDialog({
      title: `从列表移除「${d.valid === false ? '未知设备' : d.name}」？`,
      body: '仅从设备列表移除。该设备重新上线后会再次出现，仍可同步和接收文件。',
      ok: '从列表移除', danger: true,
      onOk: () => send('airdropRemoveDevice', { deviceId: d.id }),
    });
  }

  // 拖放：悬停高亮，松开后由宿主取得文件、核对是普通文件且不超过 100 MiB，再回来确认设备、文件名和大小
  function bindDrop(row, d) {
    let depth = 0;
    const hasFiles = (e) => e.dataTransfer && Array.from(e.dataTransfer.types || []).includes('Files');
    row.addEventListener('dragenter', (e) => {
      if (!hasFiles(e)) return;
      e.preventDefault();
      depth += 1;
      row.classList.add('drop-target');
    });
    row.addEventListener('dragover', (e) => {
      if (!hasFiles(e)) return;
      e.preventDefault();
      e.dataTransfer.dropEffect = 'copy';
    });
    row.addEventListener('dragleave', () => {
      depth = Math.max(0, depth - 1);
      if (!depth) row.classList.remove('drop-target');
    });
    row.addEventListener('drop', (e) => {
      e.preventDefault();
      e.stopPropagation();
      depth = 0;
      row.classList.remove('drop-target');
      const files = e.dataTransfer ? e.dataTransfer.files : null;
      if (!files || files.length !== 1) { airMessage('一次只能发送一个文件'); return; }
      dropToHost(d, files);
    });
  }

  function dropToHost(d, files) {
    const payload = { action: 'airdropDrop', deviceId: d.id };
    const wv = window.chrome && window.chrome.webview;
    if (bridge.kind === 'webview2') {
      // WebView2 自己把拖入的文件交给宿主（ICoreWebView2File），页面不接触本地路径
      if (wv && typeof wv.postMessageWithAdditionalObjects === 'function') {
        wv.postMessageWithAdditionalObjects(JSON.stringify(payload), files);
      } else {
        airMessage('当前系统组件版本较低，不支持拖放，请点「传文件」选择文件。');
      }
      return;
    }
    // WebKitGTK：宿主在原生拖放事件里记下文件，页面只告诉它目标设备
    bridge.send(payload, files);
  }

  function bindAirdrop() {
    $('airdropEntry').addEventListener('click', openAirdrop);
    $('airdropBack').addEventListener('click', () => closeAirdrop());
    $('airdropBlockedBtn').addEventListener('click', (e) => {
      const phase = e.currentTarget.dataset.phase;
      if (phase === 'unpaired' || phase === 'auth') closeAirdrop(state.paired ? 'leaveBtn' : 'serverInput');
      else send('airdropRetry');
    });
    $('linkBtn').addEventListener('click', () => {
      if (state.paired) {
        send('startInvite');
        closeAirdrop('inviteDone');
      } else {
        closeAirdrop('serverInput');
      }
    });
    $('menuRemove').addEventListener('click', confirmRemove);
    document.addEventListener('mousedown', (e) => {
      if (!$('deviceMenu').hidden && !$('deviceMenu').contains(e.target)) closeMenu();
    });
    window.addEventListener('keydown', (e) => {
      if (e.key === 'Escape' && !$('deviceMenu').hidden) { e.preventDefault(); closeMenu(); }
      else if (e.key === 'Escape' && view === 'airdrop' && $('airDialog').hidden && $('confirmLeave').hidden && !air.editing) closeAirdrop();
    });
    // 落在设备行以外的拖放一律拦下，避免 WebView 把文件当网页打开
    window.addEventListener('dragover', (e) => {
      if (e.defaultPrevented) return;
      e.preventDefault();
      if (e.dataTransfer) e.dataTransfer.dropEffect = 'none';
    });
    window.addEventListener('drop', (e) => e.preventDefault());

    $('airDialogCancel').addEventListener('click', () => closeAirDialog(false));
    $('airDialogOk').addEventListener('click', () => closeAirDialog(true));
    $('airDialog').addEventListener('click', (e) => { if (e.target === $('airDialog')) closeAirDialog(false); });
  }

  let airDialogSpec = null;

  function openAirDialog(spec) {
    if (airDialogSpec) closeAirDialog(false);
    airDialogSpec = spec;
    $('airDialogTitle').textContent = spec.title;
    $('airDialogBody').textContent = spec.body || '';
    $('airDialogCancel').textContent = spec.cancel || '取消';
    const ok = $('airDialogOk');
    ok.textContent = spec.ok;
    ok.className = 'btn ' + (spec.danger ? 'danger-fill' : 'primary');
    openOverlay('airDialog', [$('airDialogCancel'), ok]);
  }

  function closeAirDialog(confirmed) {
    const spec = airDialogSpec;
    airDialogSpec = null;
    closeOverlay();
    if (!spec) return;
    if (confirmed) spec.onOk && spec.onOk();
    else spec.onCancel && spec.onCancel();
  }



  // 同一时刻只开一个弹层（退出同步组 / 隔空传送确认），打开时背景页面不可聚焦、不可操作
  let overlay = null; // { id, items, returnFocus }

  function openOverlay(id, items) {
    stopRecording();
    closeMenu();
    overlay = { id, items, returnFocus: document.activeElement };
    for (const pid of ['page', 'airdropPage']) {
      $(pid).inert = true;
      $(pid).setAttribute('aria-hidden', 'true');
    }
    show($(id), true);
    items[0].focus();
  }

  function closeOverlay() {
    if (!overlay) return;
    const { id, returnFocus } = overlay;
    overlay = null;
    for (const pid of ['page', 'airdropPage']) {
      $(pid).inert = false;
      $(pid).removeAttribute('aria-hidden');
    }
    show($(id), false);
    if (returnFocus && document.contains(returnFocus) && returnFocus.focus) returnFocus.focus();
  }

  function openConfirm() {
    openOverlay('confirmLeave', [$('confirmCancel'), $('confirmOk')]);
  }

  function closeConfirm() {
    if (!overlay || overlay.id !== 'confirmLeave') return;
    closeOverlay();
  }

  // 不支持 inert 的旧 WebKit 也能守住：Tab / Shift+Tab 只在弹层按钮之间循环，Esc 关闭
  function trapConfirmKeys(e) {
    if (!overlay) return;
    if (e.key === 'Escape') {
      e.preventDefault();
      e.stopPropagation();
      if (overlay.id === 'airDialog') closeAirDialog(false);
      else closeConfirm();
      return;
    }
    // WebKitGTK 下 Shift+Tab 的 key 是 "Unidentified"，要同时看 code / keyCode
    if (!(e.key === 'Tab' || e.code === 'Tab' || e.keyCode === 9)) return;
    const items = overlay.items;
    const i = items.indexOf(document.activeElement);
    e.preventDefault();
    const next = i < 0 ? 0 : (i + (e.shiftKey ? items.length - 1 : 1)) % items.length;
    items[next].focus();
  }

  document.addEventListener('focusin', (e) => {
    if (!overlay) return;
    const dlg = $(overlay.id);
    if (!dlg.contains(e.target) && !e.target.closest('.devbar')) overlay.items[0].focus();
  });

  // 系统深浅色变化时显式打标记，强制 WebKitGTK 重新计算样式
  const darkQuery = window.matchMedia ? window.matchMedia('(prefers-color-scheme: dark)') : null;
  function syncSystemTheme() {
    if (darkQuery) document.documentElement.dataset.sys = darkQuery.matches ? 'dark' : 'light';
  }
  syncSystemTheme();
  if (darkQuery) {
    if (darkQuery.addEventListener) darkQuery.addEventListener('change', syncSystemTheme);
    else if (darkQuery.addListener) darkQuery.addListener(syncSystemTheme);
  }

  // ---------- 浏览器预览 Mock ----------
  // 直接用浏览器打开 index.html 时启用；URL 参数 ?state=unpaired|connected|inviting|update|offline|guide&theme=light|dark

  function createMock() {
    const presets = {
      unpaired: { paired: false, status: 'unpaired', serverHost: '', inviteCode: '', message: '' },
      connected: { paired: true, status: 'connected', serverHost: 'yiqi.example.com', inviteCode: '', message: '' },
      inviting: { paired: true, status: 'connected', serverHost: 'yiqi.example.com', inviteCode: '482910', inviteSecondsLeft: 300, message: '' },
      offline: { paired: true, status: 'offline', serverHost: 'yiqi.example.com', inviteCode: '', message: '' },
      update: { updateVersion: '1.5.0', updateMessage: '', updateBusy: false },
      airdrop: { paired: true, status: 'connected', serverHost: 'yiqi.example.com', airdrop: mockAirdrop() },
      airdropUpgrade: { paired: true, status: 'connected', serverHost: 'yiqi.example.com', airdrop: { phase: 'upgrade' } },
      guide: {
        imReady: false,
        imGuide: {
          title: '还差一步：把一炁添加到系统输入法',
          steps: ['点下面的「打开输入法设置」', '在「语言」里找到「中文（简体）」→「语言选项」', '在「键盘」一栏点「添加键盘」，选「一炁输入法」'],
          note: '添加好后这里会自动消失。',
          button: '打开输入法设置',
        },
      },
    };
    const mock = {
      kind: 'mock',
      send(m) {
        console.log('[yiqi mock] →', m);
        const r = (p, delay = 0) => setTimeout(() => window.yiqiRender(p), delay);
        switch (m.action) {
          case 'chooseScheme': r({ scheme: m.scheme }); break;
          case 'setHotkey': r({ hotkeyLabel: m.label, hotkeyIsDefault: m.label === 'Ctrl + Shift + 1', hotkeyError: '' }); break;
          case 'resetHotkey': r({ hotkeyLabel: 'Ctrl + Shift + 1', hotkeyIsDefault: true }); break;
          case 'join':
          case 'register':
            if (!/^\d{6}$/.test(m.code) || !m.server) { r({ message: '请填写服务器地址和 6 位临时密码。' }); break; }
            r({ busy: true, message: m.action === 'join' ? '正在加入…' : '正在注册…' });
            r({ ...presets.connected, busy: false, serverHost: m.server.replace(/^\w+:\/\//, '') }, 700);
            break;
          case 'startInvite': r({ inviteCode: String(Math.floor(100000 + Math.random() * 900000)), inviteSecondsLeft: 300 }); break;
          case 'stopInvite': r({ inviteCode: '' }); break;
          case 'leave': r(presets.unpaired); break;
          case 'checkUpdate': r({ checkMessage: '正在检查…' }); r({ checkMessage: '已是最新版本' }, 600); break;
          case 'installUpdate':
            r({ updateBusy: true, updateMessage: '正在下载… 0%' });
            [25, 60, 100].forEach((p, i) => r({ updateMessage: p < 100 ? `正在下载… ${p}%` : '下载完成，正在安装…' }, 400 * (i + 1)));
            break;
          case 'setBetaUpdates': r({ betaUpdates: m.enabled }); break;
          case 'openImSettings': r({ imReady: true }, 500); break;
          case 'airdropOpen':
          case 'airdropRetry':
            if (state.paired && (!state.airdrop || state.airdrop.phase !== 'ok')) r({ airdrop: mockAirdrop() }, 300);
            break;
          case 'airdropPick':
          case 'airdropDrop': {
            const dev = (state.airdrop.devices || []).find((d) => d.id === m.deviceId) || {};
            if (m.action === 'airdropDrop') {
              r({ airdrop: { ...state.airdrop, pending: { token: 'p' + Date.now(), deviceName: dev.name, fileName: '季度报告.pdf', size: 2457600 } } });
            } else {
              mockSend(dev, '截图 2026-12-17.png', 845000);
            }
            break;
          }
          case 'airdropConfirmSend': {
            const p = state.airdrop.pending || {};
            const dev = (state.airdrop.devices || []).find((d) => d.name === p.deviceName) || {};
            r({ airdrop: { ...state.airdrop, pending: null } });
            setTimeout(() => mockSend(dev, p.fileName, p.size), 10);
            break;
          }
          case 'airdropDismissSend': r({ airdrop: { ...state.airdrop, pending: null } }); break;
          case 'airdropCancel':
          case 'airdropReject':
            r({ airdrop: { ...state.airdrop,
              inbox: state.airdrop.inbox.filter((t) => t.id !== m.transferId),
              records: state.airdrop.records.map((t) => (t.id === m.transferId
                ? { ...t, state: m.action === 'airdropReject' ? 'rejected' : 'cancelled', canCancel: false, canReject: false } : t)) } });
            break;
          case 'airdropRemoveDevice':
            r({ airdrop: { ...state.airdrop, devices: state.airdrop.devices.filter((d) => d.id !== m.deviceId) } });
            break;
          case 'airdropRename':
            r({ airdrop: { ...state.airdrop, self: { ...state.airdrop.self, name: m.name }, renameSeq: m.seq, renameError: '' } }, 300);
            break;
          case 'airdropReveal': console.log('[yiqi mock] reveal', m.transferId); break;
          default: break;
        }
      },
    };

    function mockAirdrop() {
      const now = Date.now();
      return {
        phase: 'ok', message: '', renameSeq: 0, renameError: '', pending: null,
        self: { id: 'self', name: '房宇辰的 ThinkPad', formFactor: 'desktop' },
        devices: [
          { id: 'mac', name: '房宇辰的 MacBook Pro', formFactor: 'desktop', online: true, lastSeenAt: now, valid: true },
          { id: 'iphone', name: 'iPhone 17 Pro', formFactor: 'mobile', online: true, lastSeenAt: now, valid: true },
          { id: 'ipad', name: 'iPad', formFactor: 'tablet', online: false, lastSeenAt: now - 26 * 3600e3, valid: true },
          { id: 'bad', name: '', formFactor: 'desktop', online: false, lastSeenAt: now - 3 * 86400e3, valid: false },
        ],
        inbox: [
          { id: 'in1', peerName: 'iPhone 17 Pro', fileName: 'IMG_2041.HEIC', size: 3145728, expiresAt: now + 23 * 3600e3, state: 'receiving', bytes: 1048576, total: 3145728 },
        ],
        records: [
          { id: 'r1', dir: 'in', peerName: '房宇辰的 MacBook Pro', fileName: '会议纪要.docx', size: 48213, time: now - 600e3, state: 'saved', canReveal: true },
          { id: 'r2', dir: 'out', peerName: 'iPad', fileName: '旅行计划.pdf', size: 1843200, time: now - 3600e3, state: 'waiting', canCancel: true },
          { id: 'r3', dir: 'out', peerName: 'iPhone 17 Pro', fileName: 'design.sketch', size: 9437184, time: now - 7200e3, state: 'failed', error: '网络中断', canRetry: true },
          { id: 'r4', dir: 'out', peerName: 'iPhone 17 Pro', fileName: '照片.zip', size: 52428800, time: now - 86400e3, state: 'received' },
          { id: 'r5', dir: 'in', peerName: '未知设备', fileName: 'notes.txt', size: 1200, time: now - 2 * 86400e3, state: 'expired' },
        ],
      };
    }

    function mockSend(dev, fileName, size) {
      const id = 'm' + Date.now();
      const rec = { id, dir: 'out', peerName: dev.name, fileName, size, time: Date.now(), state: 'sending', bytes: 0, total: size, canCancel: true };
      window.yiqiRender({ airdrop: { ...state.airdrop, records: [rec, ...state.airdrop.records] } });
      [0.3, 0.7, 1].forEach((f, i) => setTimeout(() => {
        const records = state.airdrop.records.map((t) => {
          if (t.id !== id || t.state !== 'sending') return t;
          return f < 1 ? { ...t, bytes: Math.round(size * f) } : { ...t, state: 'waiting', bytes: size };
        });
        window.yiqiRender({ airdrop: { ...state.airdrop, records } });
      }, 500 * (i + 1)));
    }

    const params = new URLSearchParams(location.search);
    const theme = params.get('theme');
    if (theme === 'light' || theme === 'dark') document.documentElement.dataset.theme = theme;
    const initial = { version: '1.4.1', platform: 'windows' };
    for (const name of (params.get('state') || 'unpaired').split(',')) Object.assign(initial, presets[name] || {});
    setTimeout(() => {
      window.yiqiRender(initial);
      if (params.get('view') === 'airdrop') openAirdrop();
    }, 0);

    if (params.get('devbar') !== '0') {
      const mount = () => {
        const bar = document.createElement('div');
        bar.className = 'devbar';
        const add = (label, fn) => {
          const b = document.createElement('button');
          b.className = 'btn';
          b.type = 'button';
          b.textContent = label;
          b.addEventListener('click', fn);
          bar.appendChild(b);
        };
        const base = { ...presets.unpaired, imReady: true, updateVersion: '', updateMessage: '', updateBusy: false };
        for (const name of Object.keys(presets)) add(name, () => window.yiqiRender({ ...base, ...presets[name] }));
        add('浅/深', () => {
          const root = document.documentElement;
          root.dataset.theme = root.dataset.theme === 'dark' ? 'light' : 'dark';
        });
        document.body.appendChild(bar);
      };
      if (document.readyState === 'loading') window.addEventListener('DOMContentLoaded', mount);
      else mount();
    }
    return mock;
  }

  const bridge = createBridge();

  function start() {
    bind();
    render();
    send('ready');
  }

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start);
  else start();
})();
