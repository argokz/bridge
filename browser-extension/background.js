// «Мостик» в браузере: связь с демоном через native messaging (программа mostik-native).
const HOST = 'dev.mostik';
let port = null;
let devices = [];
let lastError = '';
// false — у компьютера нет веб-камеры из устройства (Mac): кнопка «Камера» скрыта.
let camera = true;
let seq = 0;
const waiting = new Map();
// Последняя вкладка, которую устройства получили («Продолжить с ПК», ниже).
let lastActivity = '';
let activityTimer = 0;

function connect() {
  if (port) return port;
  port = chrome.runtime.connectNative(HOST);
  let alive = false;
  port.onMessage.addListener(m => {
    alive = true;
    if (m.devices) {
      const fresh = m.devices.some(d => d.connected && !devices.some(o => o.id === d.id && o.connected));
      devices = m.devices;
      // Устройство появилось на связи: открытую вкладку оно ещё не видело.
      if (fresh) { lastActivity = ''; scheduleActivity(); }
      lastError = m.error || '';
      camera = m.camera !== false;
      rebuildMenus();
    }
    if (m.id != null && waiting.has(m.id)) {
      waiting.get(m.id)(m);
      waiting.delete(m.id);
    }
  });
  port.onDisconnect.addListener(() => {
    lastError = chrome.runtime.lastError?.message || 'Мост «Мостика» не установлен: запустите install.sh';
    port = null;
    devices = [];
    for (const done of waiting.values()) done({ok: false, error: lastError});
    waiting.clear();
    rebuildMenus();
    // «Мостик» закрыли или перезапустили: подключаемся снова, мост дождётся его сам. Мост не установлен — не пробуем.
    lastActivity = '';
    if (alive) setTimeout(refresh, 3000);
  });
  return port;
}

function request(cmd, extra = {}) {
  return new Promise(resolve => {
    const id = ++seq;
    waiting.set(id, resolve);
    try {
      connect().postMessage({id, cmd, ...extra});
    } catch (e) {
      waiting.delete(id);
      resolve({ok: false, error: String(e)});
    }
    setTimeout(() => {
      if (waiting.delete(id)) resolve({ok: false, error: 'Нет ответа от «Мостика»'});
    }, 15000);
  });
}

async function refresh() {
  const r = await request('devices');
  if (r.devices) {
    devices = r.devices;
    lastError = r.error || '';
    camera = r.camera !== false;
    rebuildMenus();
  }
  return {devices, error: lastError, camera};
}

const CONTEXTS = ['page', 'link', 'selection', 'image', 'video'];
let rebuilding = Promise.resolve();
function rebuildMenus() {
  rebuilding = rebuilding.then(() => new Promise(done => chrome.contextMenus.removeAll(() => {
    const online = devices.filter(d => d.connected);
    chrome.contextMenus.create({id: 'root', title: 'Мостик', contexts: CONTEXTS});
    if (!online.length) {
      chrome.contextMenus.create({id: 'none', parentId: 'root', enabled: false, contexts: CONTEXTS,
        title: lastError || 'Нет устройств на связи'});
    }
    for (const d of online) {
      chrome.contextMenus.create({id: 'send:' + d.id, parentId: 'root', contexts: CONTEXTS,
        title: (d.favorite ? '★ ' : '') + d.name});
    }
    done();
  })));
}

// Текущая секунда видео на странице: для YouTube добавляем t=, чтобы продолжить с того же места.
async function pageUrl(tab) {
  let url = tab.url;
  try {
    const [res] = await chrome.scripting.executeScript({
      target: {tabId: tab.id},
      func: () => {
        const v = [...document.querySelectorAll('video')].find(v => v.currentTime > 0);
        return v ? Math.floor(v.currentTime) : null;
      },
    });
    const t = res?.result;
    const u = new URL(url);
    if (t && /(^|\.)youtube\.com$/.test(u.hostname) && u.searchParams.has('v')) {
      u.searchParams.set('t', t + 's');
      url = u.toString();
    } else if (t && u.hostname === 'youtu.be') {
      u.searchParams.set('t', String(t));
      url = u.toString();
    }
  } catch (e) {
    // Служебные страницы браузера недоступны для скриптов — отправляем адрес как есть.
  }
  return url;
}

async function imageMessage(src) {
  const resp = await fetch(src);
  const blob = await resp.blob();
  const mime = blob.type;
  if (!['image/png', 'image/jpeg', 'image/webp', 'image/gif'].includes(mime) || blob.size > 12 << 20) return null;
  const bytes = new Uint8Array(await blob.arrayBuffer());
  let bin = '';
  for (let i = 0; i < bytes.length; i += 0x8000) bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return {mime, data: btoa(bin)};
}

function badge(ok) {
  chrome.action.setBadgeBackgroundColor({color: ok ? '#2e7d32' : '#c62828'});
  chrome.action.setBadgeText({text: ok ? '✓' : '!'});
  setTimeout(() => chrome.action.setBadgeText({text: ''}), 2500);
}

async function sendPage(device, tab) {
  return request('url', {device, url: await pageUrl(tab)});
}

chrome.contextMenus.onClicked.addListener(async (info, tab) => {
  if (!String(info.menuItemId).startsWith('send:')) return;
  const device = String(info.menuItemId).slice(5);
  let r;
  if (info.selectionText) {
    r = await request('text', {device, text: info.selectionText});
  } else if (info.mediaType === 'image' && info.srcUrl) {
    const img = await imageMessage(info.srcUrl).catch(() => null);
    r = img ? await request('image', {device, ...img}) : await request('url', {device, url: info.srcUrl});
  } else if (info.linkUrl) {
    r = await request('url', {device, url: info.linkUrl});
  } else if (info.srcUrl && info.mediaType === 'video') {
    r = await sendPage(device, tab);
  } else {
    r = await sendPage(device, tab);
  }
  badge(r.ok);
});

// Сообщения от всплывающего окна.
chrome.runtime.onMessage.addListener((m, _sender, reply) => {
  (async () => {
    if (m.cmd === 'state') return reply(await refresh());
    if (m.cmd === 'page') {
      const [tab] = await chrome.tabs.query({active: true, currentWindow: true});
      const r = await sendPage(m.device, tab);
      badge(r.ok);
      return reply(r);
    }
    if (m.cmd === 'screen' || m.cmd === 'input' || m.cmd === 'camera') return reply(await request(m.cmd, {device: m.device}));
    reply({ok: false});
  })();
  return true;
});

chrome.runtime.onStartup.addListener(refresh);
chrome.runtime.onInstalled.addListener(refresh);
refresh();

// ───── Handoff: активная вкладка → «Продолжить с ПК» на телефоне/планшете ─────
// Работает, только если пользователь включил это в окне расширения (право «tabs» выдаётся по запросу).
async function handoffEnabled() {
  return chrome.permissions.contains({permissions: ['tabs']});
}
function scheduleActivity() {
  clearTimeout(activityTimer);
  activityTimer = setTimeout(sendActivity, 1500);
}
async function sendActivity() {
  if (!(await handoffEnabled())) return;
  const [tab] = await chrome.tabs.query({active: true, lastFocusedWindow: true});
  if (!tab || !/^https?:/.test(tab.url || '') || tab.incognito) return;
  const key = tab.url + '\n' + tab.title;
  if (key === lastActivity) return;
  const r = await request('activity', {url: tab.url, title: tab.title || tab.url});
  // Не дошло («Мостик» закрыт, устройств нет на связи) — вкладка уйдёт со следующим поводом.
  if (r.ok && r.sent) lastActivity = key;
}
chrome.tabs.onActivated.addListener(scheduleActivity);
chrome.tabs.onUpdated.addListener((_id, change, tab) => {
  if (tab.active && (change.url || change.title || change.status === 'complete')) scheduleActivity();
});
chrome.windows.onFocusChanged.addListener(id => { if (id !== chrome.windows.WINDOW_ID_NONE) scheduleActivity(); });
chrome.permissions.onRemoved.addListener(p => {
  if (p.permissions?.includes('tabs')) { lastActivity = ''; request('activity', {url: '', title: ''}); }
});
