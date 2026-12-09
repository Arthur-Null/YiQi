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
  };

  let state = { ...DEFAULT_STATE };
  let recording = false;
  let localHotkeyError = '';
  let inviteDeadline = 0;
  let inviteTick = null;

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

    // 宿主可据此调整窗口高度
    if (window.ResizeObserver) {
      let last = 0;
      new ResizeObserver(() => {
        const h = Math.ceil($('page').getBoundingClientRect().height);
        if (h !== last) { last = h; send('contentSize', { width: 560, height: h }); }
      }).observe($('page'));
    }
  }

  // ---------- 退出同步组二次确认：弹层打开时背景不可聚焦、不可操作 ----------

  function openConfirm() {
    stopRecording();
    const page = $('page');
    page.inert = true;
    page.setAttribute('aria-hidden', 'true');
    show($('confirmLeave'), true);
    $('confirmCancel').focus();
  }

  function closeConfirm() {
    if ($('confirmLeave').hidden) return;
    const page = $('page');
    page.inert = false;
    page.removeAttribute('aria-hidden');
    show($('confirmLeave'), false);
    $('leaveBtn').focus();
  }

  // 不支持 inert 的旧 WebKit 也能守住：Tab / Shift+Tab 只在「取消」「退出」之间循环，Esc 关闭
  function trapConfirmKeys(e) {
    if ($('confirmLeave').hidden) return;
    if (e.key === 'Escape') {
      e.preventDefault();
      e.stopPropagation();
      closeConfirm();
      return;
    }
    // WebKitGTK 下 Shift+Tab 的 key 是 "Unidentified"，要同时看 code / keyCode
    if (!(e.key === 'Tab' || e.code === 'Tab' || e.keyCode === 9)) return;
    const items = [$('confirmCancel'), $('confirmOk')];
    const i = items.indexOf(document.activeElement);
    e.preventDefault();
    const next = i < 0 ? 0 : (i + (e.shiftKey ? items.length - 1 : 1)) % items.length;
    items[next].focus();
  }

  document.addEventListener('focusin', (e) => {
    const dlg = $('confirmLeave');
    if (!dlg.hidden && !dlg.contains(e.target) && !e.target.closest('.devbar')) $('confirmCancel').focus();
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
          default: break;
        }
      },
    };

    const params = new URLSearchParams(location.search);
    const theme = params.get('theme');
    if (theme === 'light' || theme === 'dark') document.documentElement.dataset.theme = theme;
    const initial = { version: '1.4.1', platform: 'windows' };
    for (const name of (params.get('state') || 'unpaired').split(',')) Object.assign(initial, presets[name] || {});
    setTimeout(() => window.yiqiRender(initial), 0);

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
