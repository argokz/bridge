import Gio from 'gi://Gio';
import Meta from 'gi://Meta';
import GLib from 'gi://GLib';
import GObject from 'gi://GObject';
import St from 'gi://St';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PanelMenu from 'resource:///org/gnome/shell/ui/panelMenu.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';

const proxyFactory = Gio.DBusProxy.makeProxyWrapper(`<node><interface name="dev.mostik.Daemon1">
  <method name="GetState"><arg type="s" direction="out"/></method>
  <method name="Refresh"/>
  <method name="PairRequest"><arg type="s" direction="in"/><arg type="b" direction="out"/></method>
  <method name="PairRespond"><arg type="s" direction="in"/><arg type="b" direction="in"/><arg type="b" direction="out"/></method>
  <method name="ShowWindow"><arg type="s" direction="in"/><arg type="s" direction="in"/></method>
  <method name="ShowScreen"><arg type="s" direction="in"/></method>
  <method name="OpenHandoff"/>
  <method name="ShowInput"><arg type="s" direction="in"/></method>
  <method name="ToggleCamera"><arg type="s" direction="in"/><arg type="b" direction="in"/></method>
  <method name="ClipImageChanged"><arg type="s" direction="in"/><arg type="ay" direction="in"/><arg type="u" direction="out"/></method>
  <method name="ClipChanged"><arg type="s" direction="in"/><arg type="u" direction="out"/></method>
  <method name="SetAutoclip"><arg type="s" direction="in"/><arg type="b" direction="in"/><arg type="b" direction="out"/></method>
  <method name="PcClipboard"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="b" direction="out"/></method>
  <method name="RequestPhoneClipboard"><arg type="s" direction="in"/><arg type="b" direction="out"/></method>
  <method name="Ring"><arg type="s" direction="in"/><arg type="b" direction="out"/></method>
  <signal name="StateChanged"><arg type="s"/></signal>
  <signal name="ClipboardFromPhone"><arg type="s"/></signal>
  <signal name="ClipboardImageFromPhone"><arg type="s"/><arg type="s"/></signal>
</interface></node>`);

const Indicator = GObject.registerClass(class MostikIndicator extends PanelMenu.Button {
    _init() {
        super._init(0, 'Мостик');
        const box = new St.BoxLayout({style_class: 'panel-status-menu-box'});
        this.icon = new St.Icon({icon_name: 'phone-symbolic', style_class: 'system-status-icon'});
        this.label = new St.Label({y_align: 2});
        box.add_child(this.icon);
        box.add_child(this.label);
        this.add_child(box);
        this.render(null);
    }
    render(s) {
        this.menu.removeAll();
        const online = s?.devices.filter(d => d.connected) ?? [];
        this.icon.opacity = online.length ? 255 : 120;
        this.autoclip = online.some(d => d.autoclip);
        const battery = online.length === 1 && online[0].battery >= 0 ? ` ${online[0].battery}%${online[0].charging ? '⚡' : ''}` : '';
        this.label.text = online.length > 1 ? ` ${online.length}` : battery;
        const line = text => this.menu.addMenuItem(new PopupMenu.PopupMenuItem(text, {reactive: false}));
        if (!s) {
            line('Мостик · служба недоступна');
            return;
        }
        const proxy = this.proxy;
        if (s.handoff) {
            const t = s.handoff.title.length > 48 ? s.handoff.title.slice(0, 47) + '…' : s.handoff.title;
            this.menu.addAction(`↪ Продолжить с «${s.handoff.device}»: ${t}`, () => proxy.OpenHandoffRemote());
            this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());
        }
        this.menu.addAction('Открыть Мостик', () => proxy.ShowWindowRemote('', 'main'));
        if (s.pending) {
            const p = s.pending;
            line(`${p.name} · код ${p.code}`);
            this.menu.addAction('Код совпадает', () => proxy.PairRespondRemote(p.token, true));
            this.menu.addAction('Отклонить', () => proxy.PairRespondRemote(p.token, false));
        }
        this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());
        this.menu.addAction('Общая полка', () => proxy.ShowWindowRemote('', 'shelf'));
        this.menu.addAction('История буфера', () => proxy.ShowWindowRemote('', 'history'));
        for (const d of s.devices) {
            const title = `${d.favorite ? '★ ' : ''}${d.name} · ${d.id.slice(0, 6)}`;
            if (!d.paired) {
                this.menu.addAction(`Подключить · ${title}`, () => proxy.PairRequestRemote(d.id));
                continue;
            }
            const status = d.connected ? (d.battery >= 0 ? `${d.battery}%` : 'на связи') : 'не в сети';
            const item = new PopupMenu.PopupSubMenuMenuItem(`${title} · ${status}`);
            this.menu.addMenuItem(item);
            if (d.connected) {
                item.menu.addAction('Экран устройства', () => proxy.ShowScreenRemote(d.id));
                item.menu.addAction('Клавиатура и мышь', () => proxy.ShowInputRemote(d.id));
                const cam = (s.cameras ?? []).includes(d.id);
                if (cam) {
                    item.menu.addAction('Выключить веб-камеру', () => proxy.ToggleCameraRemote(d.id, false));
                } else {
                    item.menu.addAction('Веб-камера: основная', () => proxy.ToggleCameraRemote(d.id, false));
                    item.menu.addAction('Веб-камера: фронтальная', () => proxy.ToggleCameraRemote(d.id, true));
                }
                item.menu.addAction('Отправить файлы…', () => proxy.ShowWindowRemote(d.id, 'files'));
                item.menu.addAction('Отправить буфер', () => St.Clipboard.get_default().get_text(
                    St.ClipboardType.CLIPBOARD, (_c, t) => {
                        if (t) proxy.PcClipboardRemote(d.id, t);
                        else Main.notify('Мостик', 'Нет текста в буфере');
                    }));
                const sync = new PopupMenu.PopupSwitchMenuItem('Автобуфер', d.autoclip);
                sync.connect('toggled', (_row, enabled) => proxy.SetAutoclipRemote(d.id, enabled));
                item.menu.addMenuItem(sync);
                item.menu.addAction('Запросить буфер', () => proxy.RequestPhoneClipboardRemote(d.id));
                item.menu.addAction('Найти устройство', () => proxy.RingRemote(d.id));
            }
            item.menu.addAction('Папка приёма…', () => proxy.ShowWindowRemote(d.id, 'folder'));
        }
        for (const t of s.transfers)
            line(`${t.incoming ? '↓' : '↑'} ${t.name} · ${Math.floor(100 * t.done / Math.max(t.total, 1))}%`);
        this.menu.addAction(s.searching ? 'Поиск…' : 'Обновить', () => proxy.RefreshRemote());
    }
});

export default class MostikExtension extends Extension {
    enable() {
        const indicator = this.indicator = new Indicator();
        Main.panel.addToStatusArea(this.uuid, indicator);
        new proxyFactory(Gio.DBus.session, 'dev.mostik.Daemon', '/dev/mostik/Daemon', (p, err) => {
            if (err || this.indicator !== indicator) return;
            indicator.proxy = this.proxy = p;
            const change = json => {
                const s = JSON.parse(json);
                this.deskRects = s.desk_rects ?? [];
                if (this.indicator === indicator) indicator.render(s);
            };
            // «Второй экран» на планшете: GNOME не перерисовывает виртуальный монитор, когда по нему
            // движется только курсор, и курсор на планшете «замирает». Пока курсор над таким монитором —
            // просим перерисовку на каждое движение: кадр с курсором уходит на планшет сразу.
            this.deskRects = [];
            this.cursorTracker = global.backend.get_cursor_tracker();
            this.cursorId = this.cursorTracker.connect('position-invalidated', () => {
                if (!this.deskRects.length) return;
                const [x, y] = global.get_pointer();
                if (this.deskRects.some(([rx, ry, rw, rh]) => x >= rx && y >= ry && x < rx + rw && y < ry + rh))
                    global.stage.queue_redraw();
            });
            this.stateId = p.connectSignal('StateChanged', (_p, _s, [json]) => change(json));
            this.clipId = p.connectSignal('ClipboardFromPhone', (_p, _s, [text]) => {
                this.received = text;
                St.Clipboard.get_default().set_text(St.ClipboardType.CLIPBOARD, text);
            });
            this.imageId = p.connectSignal('ClipboardImageFromPhone', (_p, _s, [mime, path]) => {
                try {
                    const [, bytes] = GLib.file_get_contents(path);
                    St.Clipboard.get_default().set_content(St.ClipboardType.CLIPBOARD, mime, new GLib.Bytes(bytes));
                } catch (e) {
                    logError(e, 'Мостик: картинка из буфера');
                }
            });
            this.selection = global.display.get_selection();
            this.selectionId = this.selection.connect('owner-changed', (_selection, kind) => {
                // Только если хоть одно устройство на связи с включённым автобуфером: иначе буфер не читаем.
                if (!indicator.autoclip || kind !== Meta.SelectionType.SELECTION_CLIPBOARD) return;
                if (this.timer) GLib.source_remove(this.timer);
                this.timer = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 200, () => {
                    this.timer = 0;
                    const cb = St.Clipboard.get_default();
                    const types = cb.get_mimetypes(St.ClipboardType.CLIPBOARD);
                    const image = ['image/png', 'image/jpeg', 'image/webp', 'image/gif'].find(t => types.includes(t));
                    // Картинка без текста (скриншот, «Копировать изображение»): отдаём байты ядру.
                    if (image && !types.includes('text/plain') && !types.includes('text/plain;charset=utf-8')) {
                        cb.get_content(St.ClipboardType.CLIPBOARD, image, (_c, bytes) => {
                            const data = bytes?.get_data();
                            if (data?.length && this.indicator === indicator) p.ClipImageChangedRemote(image, data);
                        });
                        return GLib.SOURCE_REMOVE;
                    }
                    cb.get_text(St.ClipboardType.CLIPBOARD, (_cb, text) => {
                        if (!text || this.indicator !== indicator) return;
                        if (text !== this.received) p.ClipChangedRemote(text);
                        this.received = null;
                    });
                    return GLib.SOURCE_REMOVE;
                });
            });
            const refresh = () => {
                if (!p.g_name_owner) indicator.render(null);
                else p.GetStateRemote((reply, error) => { if (!error) change(reply[0]); });
            };
            this.ownerId = p.connect('notify::g-name-owner', refresh);
            refresh();
        }, null, Gio.DBusProxyFlags.DO_NOT_AUTO_START);
    }
    disable() {
        if (this.cursorId) this.cursorTracker.disconnect(this.cursorId);
        this.cursorId = 0;
        this.deskRects = [];
        if (this.timer) GLib.source_remove(this.timer);
        if (this.selectionId) this.selection.disconnect(this.selectionId);
        this.timer = this.selectionId = 0;
        this.received = this.selection = null;
        if (this.proxy) {
            this.proxy.disconnectSignal(this.stateId);
            this.proxy.disconnectSignal(this.clipId);
            this.proxy.disconnectSignal(this.imageId);
            this.proxy.disconnect(this.ownerId);
        }
        this.indicator?.destroy();
        this.proxy = this.indicator = null;
    }
}
