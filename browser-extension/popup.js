const list = document.getElementById('list');

function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text != null) e.textContent = text;
  return e;
}

async function render() {
  const s = await chrome.runtime.sendMessage({cmd: 'state'});
  list.replaceChildren();
  if (!s.devices.length) {
    list.append(el('div', 'empty', s.error || 'Нет сопряжённых устройств. Сопрягите их в приложении «Мостик».'));
    return;
  }
  for (const d of s.devices) {
    const row = el('div', 'dev');
    row.append(el('div', 'name', (d.favorite ? '★ ' : '') + d.name));
    const meta = d.connected ? 'на связи' + (d.battery >= 0 ? ` · ${d.battery}%` : '') : 'не в сети';
    row.append(el('div', 'meta', meta));
    const page = el('button', 'main', 'Эта страница →');
    const screen = el('button', '', 'Экран');
    const camera = el('button', '', 'Камера');
    camera.title = 'Камера устройства как веб-камера ПК (повторно — выключить)';
    camera.hidden = s.camera === false;
    page.disabled = screen.disabled = camera.disabled = !d.connected;
    const status = el('span');
    page.onclick = async () => {
      const r = await chrome.runtime.sendMessage({cmd: 'page', device: d.id});
      status.className = r.ok ? 'ok' : 'err';
      status.textContent = r.ok ? ' Отправлено' : ' ' + (r.error || 'Не отправлено');
    };
    screen.onclick = () => chrome.runtime.sendMessage({cmd: 'screen', device: d.id}).then(() => window.close());
    camera.onclick = () => chrome.runtime.sendMessage({cmd: 'camera', device: d.id}).then(() => window.close());
    row.append(page, screen, camera, status);
    list.append(row);
  }
}
render();

// Handoff: включение просит у Chrome право видеть адреса вкладок; выключение его отзывает.
const handoff = document.getElementById('handoff');
chrome.permissions.contains({permissions: ['tabs']}).then(v => { handoff.checked = v; });
handoff.onchange = async () => {
  if (handoff.checked) handoff.checked = await chrome.permissions.request({permissions: ['tabs']});
  else await chrome.permissions.remove({permissions: ['tabs']});
};
