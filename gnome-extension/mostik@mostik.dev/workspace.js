// Рабочее место «Второго экрана»: какие окна стояли на мониторе планшета и где.
// Пока монитор есть — раз в 2 секунды запоминаем окна на нём (в ~/.config/mostik/workspace.json).
// Монитор пропал (планшет ушёл, экран погас) — GNOME сам переносит окна на основной, список остаётся.
// Монитор снова появился — возвращаем окна на него с теми же размерами и положением.

import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import Meta from 'gi://Meta';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';

const FILE = GLib.build_filenamev([GLib.get_user_config_dir(), 'mostik', 'workspace.json']);
const SNAPSHOT_MS = 2000;
// Монитору нужно время, чтобы GNOME расставил рабочие области.
const RESTORE_DELAY_MS = 1200;
// Старше — не восстанавливаем: окна давно живут своей жизнью.
const MAX_AGE_S = 7 * 24 * 3600;

const maximized = w => (w.is_maximized ? w.is_maximized() : w.get_maximized() === Meta.MaximizeFlags.BOTH);

function maximize(w) {
    try {
        w.maximize();
    } catch {
        w.maximize(Meta.MaximizeFlags.BOTH);
    }
}

function unmaximize(w) {
    try {
        w.unmaximize();
    } catch {
        w.unmaximize(Meta.MaximizeFlags.BOTH);
    }
}

function appOf(w) {
    return w.get_gtk_application_id() || w.get_sandboxed_app_id() || w.get_wm_class() || '';
}

function load() {
    try {
        const [, bytes] = GLib.file_get_contents(FILE);
        const data = JSON.parse(new TextDecoder().decode(bytes));
        return Array.isArray(data.windows) ? data : {windows: []};
    } catch {
        return {windows: []};
    }
}

function save(data) {
    try {
        GLib.mkdir_with_parents(GLib.path_get_dirname(FILE), 0o700);
        const f = Gio.File.new_for_path(FILE);
        f.replace_contents(new TextEncoder().encode(JSON.stringify(data)), null, false,
            Gio.FileCreateFlags.PRIVATE | Gio.FileCreateFlags.REPLACE_DESTINATION, null);
    } catch (e) {
        logError(e, 'Мостик: рабочее место');
    }
}

export class Workspace {
    constructor() {
        this.rects = [];
        this.present = false;
        this.data = load();
        this.timer = 0;
        this.restoreTimer = 0;
    }

    /** Номера мониторов «Второго экрана» (совпадают с прямоугольниками из демона). */
    deskMonitors() {
        const d = global.display;
        const out = [];
        for (let i = 0; i < d.get_n_monitors(); i++) {
            const g = d.get_monitor_geometry(i);
            if (this.rects.some(([x, y, w, h]) => g.x === x && g.y === y && g.width === w && g.height === h))
                out.push(i);
        }
        return out;
    }

    /** Новые прямоугольники мониторов «Второго экрана» от демона. */
    update(rects) {
        this.rects = rects ?? [];
        const now = this.deskMonitors().length > 0;
        if (now === this.present) return;
        this.present = now;
        if (now) {
            if (this.restoreTimer) GLib.source_remove(this.restoreTimer);
            this.restoreTimer = GLib.timeout_add(GLib.PRIORITY_DEFAULT, RESTORE_DELAY_MS, () => {
                this.restoreTimer = 0;
                this.restore();
                this.startSnapshots();
                return GLib.SOURCE_REMOVE;
            });
        } else {
            this.stopSnapshots();
        }
    }

    startSnapshots() {
        this.stopSnapshots();
        this.timer = GLib.timeout_add(GLib.PRIORITY_DEFAULT, SNAPSHOT_MS, () => {
            this.snapshot();
            return GLib.SOURCE_CONTINUE;
        });
    }

    stopSnapshots() {
        if (this.timer) GLib.source_remove(this.timer);
        this.timer = 0;
    }

    snapshot() {
        const mons = this.deskMonitors();
        // Монитора уже нет: окна GNOME перенёс на основной — последний снимок не трогаем.
        if (!mons.length) return;
        const windows = [];
        for (const actor of global.get_window_actors()) {
            const w = actor.meta_window;
            if (!w || w.get_window_type() !== Meta.WindowType.NORMAL || w.is_skip_taskbar()) continue;
            const m = w.get_monitor();
            if (!mons.includes(m)) continue;
            const area = w.get_work_area_for_monitor(m);
            const r = w.get_frame_rect();
            windows.push({
                seq: w.get_stable_sequence(),
                app: appOf(w),
                title: w.get_title() ?? '',
                x: r.x - area.x, y: r.y - area.y, w: r.width, h: r.height,
                max: maximized(w),
                full: w.is_fullscreen(),
            });
        }
        const key = JSON.stringify(windows);
        if (key === this.lastKey) return;
        this.lastKey = key;
        this.data = {time: Math.floor(Date.now() / 1000), windows};
        save(this.data);
    }

    /** Вернуть запомненные окна на появившийся монитор. Возвращает число перенесённых. */
    restore() {
        const mons = this.deskMonitors();
        if (!mons.length || !this.data.windows.length) return 0;
        if (Math.floor(Date.now() / 1000) - (this.data.time ?? 0) > MAX_AGE_S) return 0;
        const target = mons[0];
        const area = global.workspace_manager.get_active_workspace().get_work_area_for_monitor(target);
        const free = global.get_window_actors().map(a => a.meta_window)
            .filter(w => w && w.get_window_type() === Meta.WindowType.NORMAL && !w.is_skip_taskbar() && !mons.includes(w.get_monitor()));
        // Тот же сеанс GNOME — то же окно по номеру; после перезапуска — по программе и заголовку, затем по программе.
        const take = pred => {
            const i = free.findIndex(pred);
            return i < 0 ? null : free.splice(i, 1)[0];
        };
        let moved = 0;
        for (const s of this.data.windows) {
            const w = take(x => x.get_stable_sequence() === s.seq && appOf(x) === s.app)
                ?? take(x => appOf(x) === s.app && (x.get_title() ?? '') === s.title)
                ?? take(x => s.app && appOf(x) === s.app);
            if (!w) continue;
            if (maximized(w)) unmaximize(w);
            w.move_to_monitor(target);
            if (s.full) {
                w.make_fullscreen();
            } else if (s.max) {
                maximize(w);
            } else {
                const width = Math.min(s.w, area.width);
                const height = Math.min(s.h, area.height);
                const x = area.x + Math.max(0, Math.min(s.x, area.width - width));
                const y = area.y + Math.max(0, Math.min(s.y, area.height - height));
                w.move_resize_frame(true, x, y, width, height);
            }
            moved++;
        }
        if (moved) Main.notify('Мостик', `Второй экран: окна возвращены на планшет (${moved})`);
        return moved;
    }

    destroy() {
        this.stopSnapshots();
        if (this.restoreTimer) GLib.source_remove(this.restoreTimer);
        this.restoreTimer = 0;
    }
}
