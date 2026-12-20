import Gio from 'gi://Gio';
import Meta from 'gi://Meta';
import GLib from 'gi://GLib';
import GObject from 'gi://GObject';
import St from 'gi://St';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PanelMenu from 'resource:///org/gnome/shell/ui/panelMenu.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';
import {Workspace} from './workspace.js';

const proxyFactory = Gio.DBusProxy.makeProxyWrapper(`<node><interface name="dev.mostik.Daemon1">
  <method name="GetState"><arg type="s" direction="out"/></method>
  <method name="Refresh"/>
  <method name="PairRequest"><arg type="s" direction="in"/><arg type="b" direction="out"/></method>
  <method name="PairRespond"><arg type="s" direction="in"/><arg type="b" direction="in"/><arg type="b" direction="out"/></method>
  <method name="ShowWindow"><arg type="s" direction="in"/><arg type="s" direction="in"/></method>
  <method name="ShowScreen"><arg type="s" direction="in"/></method>
  <method name="OpenFiles"><arg type="s" direction="in"/><arg type="b" direction="out"/></method>
  <method name="OpenHandoff"/>
  <method name="Scan"><arg type="s" direction="in"/><arg type="b" direction="out"/></method>
  <method name="SetAudio"><arg type="s" direction="in"/><arg type="b" direction="in"/><arg type="b" direction="out"/></method>
  <method name="SetHandoff"><arg type="s" direction="in"/><arg type="b" direction="in"/><arg type="b" direction="out"/></method>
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
        const line = (text, parent = this.menu) => {
            const it = new PopupMenu.PopupMenuItem(text, {reactive: false});
            it.label.add_style_class_name('dim-label');
            parent.addMenuItem(it);
        };
        const sep = (parent = this.menu) => parent.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());
        if (!s) {
            line('Мостик · служба недоступна');
            return;
        }
        const proxy = this.proxy;
        const paired = s.devices.filter(d => d.paired);
        line(online.length ? `Мостик · на связи ${online.length} из ${paired.length}` : 'Мостик · нет устройств на связи');
        if (s.handoff) {
            const t = s.handoff.title.length > 44 ? s.handoff.title.slice(0, 43) + '…' : s.handoff.title;
            this.menu.addAction(`Продолжить с «${s.handoff.device}»: ${t}`, () => proxy.OpenHandoffRemote(), 'web-browser-symbolic');
        }
        if (s.pending) {
            const p = s.pending;
            sep();
            line(`Подключить «${p.name}»? Код ${p.code.slice(0, 3)} ${p.code.slice(3)}`);
            this.menu.addAction('Код совпадает', () => proxy.PairRespondRemote(p.token, true), 'emblem-ok-symbolic');
            this.menu.addAction('Отклонить', () => proxy.PairRespondRemote(p.token, false), 'window-close-symbolic');
        }
        sep();
        for (const d of paired) {
            let status = 'не в сети';
            if (d.connected)
                status = d.battery >= 0 ? `${d.battery}%${d.charging ? ' ⚡' : ''}` : 'на связи';
            const item = new PopupMenu.PopupSubMenuMenuItem(`${d.favorite ? '★ ' : ''}${d.name} · ${status}`, true);
            item.icon.icon_name = d.connected ? 'phone-symbolic' : 'phone-disabled-symbolic';
            this.menu.addMenuItem(item);
            const m = item.menu;
            if (d.connected) {
                m.addAction('Отправить файлы…', () => proxy.ShowWindowRemote(d.id, 'files'), 'document-send-symbolic');
                m.addAction('Отправить буфер', () => St.Clipboard.get_default().get_text(St.ClipboardType.CLIPBOARD, (_c, t) => {
                    if (t) proxy.PcClipboardRemote(d.id, t);
                    else Main.notify('Мостик', 'В буфере нет текста');
                }), 'edit-paste-symbolic');
                m.addAction('Забрать буфер устройства', () => proxy.RequestPhoneClipboardRemote(d.id), 'edit-copy-symbolic');
                sep(m);
                if (d.remote_files > 0)
                    m.addAction('Файлы устройства', () => proxy.OpenFilesRemote(d.id), 'folder-remote-symbolic');
                if (d.scan)
                    m.addAction('Отсканировать документ', () => {
                        proxy.ScanRemote(d.id);
                        Main.notify('Мостик', `Нажмите уведомление на «${d.name}» и снимите страницы`);
                    }, 'scanner-symbolic');
                if (s.audio === d.id)
                    m.addAction('Вернуть звук на ПК', () => proxy.SetAudioRemote(d.id, false), 'audio-speakers-symbolic');
                else if (d.audio)
                    m.addAction('Звук ПК на устройстве', () => proxy.SetAudioRemote(d.id, true), 'audio-speakers-symbolic');
                m.addAction('Экран устройства', () => proxy.ShowScreenRemote(d.id), 'video-display-symbolic');
                m.addAction('Клавиатура и мышь', () => proxy.ShowInputRemote(d.id), 'input-keyboard-symbolic');
                if ((s.cameras ?? []).includes(d.id)) {
                    m.addAction('Выключить веб-камеру', () => proxy.ToggleCameraRemote(d.id, false), 'camera-disabled-symbolic');
                } else if (s.camera_ready) {
                    m.addAction('Веб-камера: основная', () => proxy.ToggleCameraRemote(d.id, false), 'camera-web-symbolic');
                    m.addAction('Веб-камера: фронтальная', () => proxy.ToggleCameraRemote(d.id, true), 'camera-web-symbolic');
                }
                m.addAction('Найти устройство', () => proxy.RingRemote(d.id), 'find-location-symbolic');
                sep(m);
            } else {
                line('Подключится автоматически, когда появится в сети', m);
            }
            const sync = new PopupMenu.PopupSwitchMenuItem('Автобуфер', d.autoclip);
            sync.connect('toggled', (_row, on) => proxy.SetAutoclipRemote(d.id, on));
            m.addMenuItem(sync);
            const hand = new PopupMenu.PopupSwitchMenuItem('Продолжить с устройства', !(s.handoff_off ?? []).includes(d.id));
            hand.connect('toggled', (_row, on) => proxy.SetHandoffRemote(d.id, on));
            m.addMenuItem(hand);
            m.addAction('Папка приёма…', () => proxy.ShowWindowRemote(d.id, 'folder'), 'folder-symbolic');
        }
        for (const d of s.devices.filter(x => !x.paired))
            this.menu.addAction(`Подключить «${d.name}»`, () => proxy.PairRequestRemote(d.id), 'list-add-symbolic');
        if (s.transfers.length) {
            sep();
            for (const t of s.transfers)
                line(`${t.incoming ? '↓' : '↑'} ${t.name} · ${Math.floor(100 * t.done / Math.max(t.total, 1))}%`);
        }
        sep();
        this.menu.addAction('Открыть Мостик', () => proxy.ShowWindowRemote('', 'main'), 'phone-symbolic');
        this.menu.addAction('Полка', () => proxy.ShowWindowRemote('', 'shelf'), 'view-list-symbolic');
        this.menu.addAction('История буфера', () => proxy.ShowWindowRemote('', 'history'), 'edit-paste-symbolic');
        this.menu.addAction(s.searching ? 'Поиск устройств…' : 'Найти устройства', () => proxy.RefreshRemote(), 'view-refresh-symbolic');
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
                this.workspace?.update(this.deskRects);
                if (this.indicator === indicator) indicator.render(s);
            };
            // «Второй экран» на планшете: GNOME не перерисовывает виртуальный монитор, когда по нему
            // движется только курсор, и курсор на планшете «замирает». Пока курсор над таким монитором —
            // просим перерисовку на каждое движение: кадр с курсором уходит на планшет сразу.
            this.deskRects = [];
            // Окна «Второго экрана» возвращаются на планшет, когда его монитор появляется снова.
            this.workspace = new Workspace();
            this.monitorsId = Main.layoutManager.connect('monitors-changed', () => this.workspace?.update(this.deskRects));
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
        if (this.monitorsId) Main.layoutManager.disconnect(this.monitorsId);
        this.monitorsId = 0;
        this.workspace?.destroy();
        this.workspace = null;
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
