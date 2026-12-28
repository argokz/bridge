//! mostikd — демон «Мостика» для Linux: ядро mostik-core в роли сервера + интеграция с рабочим столом
//! (уведомления, D-Bus для панели GNOME, открытие ссылок и файлов).
mod audio;
mod cont;
mod desk;
mod presence;
mod screen;
mod share;

use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
};

use anyhow::Result;
use futures_util::StreamExt;
use mostik_core::{Config, Event, Events, Node, NotifData, Role, StateInfo};
use serde_json::{json, Value};
use tokio::sync::mpsc;
use zbus::{object_server::SignalEmitter, zvariant};

const PATH: &str = "/dev/mostik/Daemon";

struct Transfer {
    source: String,
    name: String,
    done: u64,
    total: u64,
    incoming: bool,
}

#[derive(Default)]
struct Desk {
    state: StateInfo,
    pair_notif: u32,
    /// Уведомление «Продолжить с …» (одно, обновляется).
    handoff_notif: u32,
    /// Устройства, от которых не предлагать «Продолжить с …» (сохраняется в desktop.json).
    handoff_off: std::collections::BTreeSet<String>,
    edges: HashMap<String, String>,
    edge_input: bool,
    /// Компьютеры, которым разрешено управлять этим ПК своей мышью и клавиатурой.
    edge_accept: std::collections::BTreeSet<String>,
    /// Папки ПК, открытые устройствам (доступ включается для каждого отдельно).
    shared_folders: Vec<mostik_core::SharedFolder>,
    /// ключ уведомления телефона → (id на рабочем столе, хеш содержимого)
    notifs: HashMap<String, (u32, u64)>,
    notifs_rev: HashMap<u32, (String, Vec<usize>)>,
    /// Уведомление о принятых файлах → их пути (одно уведомление на пачку).
    file_notifs: HashMap<u32, Vec<PathBuf>>,
    /// Текущая пачка приёма: (id уведомления, отправитель, когда пришёл последний файл).
    recv_batch: Option<(u32, String, std::time::Instant)>,
    /// Корень альбомов умных папок: снимки с камеры и скриншоты.
    albums: PathBuf,
    /// Текущая пачка свежих снимков: (id уведомления, отправитель, когда пришёл последний).
    photo_batch: Option<(u32, String, std::time::Instant)>,
    transfers: HashMap<u64, Transfer>,
    /// Открытые окна экрана: id устройства → pid scrcpy.
    screens: HashMap<String, u32>,
    /// Виртуальные мониторы «Второго экрана» (для расширения GNOME: перерисовка при движении курсора).
    desk_rects: Vec<(i32, i32, i32, i32)>,
    /// Устройства, которые сейчас показывают экран ПК: общая мышь на них выключена (mostik-edges).
    desk_peers: std::collections::HashSet<String>,
    /// Handoff: что открыто на устройстве (устройство, ссылка, заголовок, когда).
    handoff: Option<(String, String, String, std::time::Instant)>,
    /// Куда сейчас идёт звук ПК (id устройства).
    audio: Option<String>,
    /// «Отсканировать»: какое устройство и когда попросили. Пришедший от него PDF откроется сам.
    scan: Option<(String, std::time::Instant)>,
    /// Работают ли сейчас за ПК (ввод за последние 2 минуты, экран не заблокирован).
    pc_active: bool,
    /// Устройства, на которые не пересылать уведомления ПК.
    pc_notif_off: std::collections::BTreeSet<String>,
    /// Пересланные уведомления ПК: номер в GNOME → на какие устройства ушло.
    forwarded: HashMap<u32, Vec<String>>,
}

struct App {
    node: Arc<Node>,
    dbus: zbus::Connection,
    notif: desk::NotificationsProxy<'static>,
    d: Mutex<Desk>,
    /// «Экран компьютера» на устройствах: id устройства → сеанс GNOME.
    shares: tokio::sync::Mutex<HashMap<String, share::Session>>,
    /// Локальный WebDAV-шлюз: файлы устройств в Nautilus.
    dav: Option<mostik_core::dav::Gateway>,
    /// Что сейчас предложено продолжить на устройствах (для паузы видео, когда его открыли там).
    cont: Arc<Mutex<Option<PathBuf>>>,
    /// «Звук ПК на устройстве»: идущий сеанс.
    audio: tokio::sync::Mutex<Option<audio::Session>>,
    /// Имя mostik-edges на шине: ему, а не всем, идут клавиши соседнего компьютера.
    edge_helper: Mutex<Option<zbus::names::OwnedUniqueName>>,
}

struct Fwd(mpsc::Sender<(String, Event)>);

impl Events for Fwd {
    fn on_event(&self, source: String, e: Event) {
        if self.0.try_send((source, e)).is_err() {
            log::warn!("Очередь событий заполнена");
        }
    }
}

// ───────────────────────────── D-Bus ─────────────────────────────

struct Daemon {
    app: Arc<App>,
}

/// Пакет общей мыши соседу: туда, где он стоит у края, или тому, кто управляет этим ПК.
fn send_edge(app: &App, id: String, packet: String) -> bool {
    let d = app.d.lock().unwrap();
    let ours = d.edge_input && d.edges.values().any(|fp| fp == &id);
    // Отказ («off») можно ответить любому: сосед перестанет ждать.
    (ours || d.edge_accept.contains(&id) || packet.starts_with("off ")) && app.node.send_edge(id, packet)
}

/// Канал mostik-edges. spawn = false: вызовы выполняются строго по порядку — отпускание клавиши не обгонит нажатие.
struct EdgeLink {
    app: Arc<App>,
}

#[zbus::interface(name = "dev.mostik.Edge1", spawn = false)]
impl EdgeLink {
    /// mostik-edges запустился: команды соседних компьютеров — ему.
    async fn register(&self, #[zbus(header)] h: zbus::message::Header<'_>) {
        *self.app.edge_helper.lock().unwrap() = h.sender().map(|s| s.to_owned().into());
    }
    async fn send(&self, id: String, packet: String) -> bool {
        send_edge(&self.app, id, packet)
    }
}

#[zbus::interface(name = "dev.mostik.Daemon1")]
impl Daemon {
    async fn get_shelf(&self) -> String {
        self.app.node.shelf_json()
    }
    async fn post_note(&self, id: String, text: String) -> bool {
        self.app.node.post_note(id, text)
    }
    async fn edit_shelf(&self, op: String, id: String) -> bool {
        self.app.node.edit_shelf(op, id)
    }
    async fn set_favorite(&self, id: String, value: bool) -> bool {
        self.app.node.set_favorite(id, value)
    }
    #[zbus(signal)]
    async fn shelf_changed(emitter: &SignalEmitter<'_>) -> zbus::Result<()>;
    async fn get_state(&self) -> String {
        state_json(&self.app).to_string()
    }
    async fn refresh(&self) {
        self.app.node.refresh();
    }
    async fn pair_request(&self, id: String) -> bool {
        self.app.node.pair_request(id)
    }
    async fn send_files(&self, id: String, paths: Vec<String>) -> u32 {
        paths
            .into_iter()
            .filter(|p| self.app.node.send_file_path(id.clone(), p.clone()) != 0)
            .count() as u32
    }
    /// Автобуфер: буфер ПК изменился. Ядро разошлёт устройствам с включённым автобуфером.
    async fn clip_changed(&self, text: String) -> u32 {
        self.app.node.clip_changed(text)
    }
    /// Автобуфер для картинок (PNG/JPEG/WebP/GIF до 12 МБ).
    async fn clip_image_changed(&self, mime: String, data: Vec<u8>) -> u32 {
        self.app.node.clip_image_changed(mime, data)
    }
    async fn send_clip_image(&self, id: String, mime: String, data: Vec<u8>) -> bool {
        self.app.node.send_clip_image(id, mime, data)
    }
    /// Открыть файлы устройства в Nautilus (WebDAV через gvfs).
    async fn open_files(&self, id: String) -> bool {
        let Some(uri) = files_uri(&self.app, &id) else {
            return false;
        };
        spawn_detached("gio", &["open", &uri]);
        true
    }
    /// Открыть экран устройства в окне (scrcpy). Ошибки показываются уведомлением.
    async fn show_screen(&self, id: String) {
        let app = self.app.clone();
        tokio::spawn(async move { open_mode(app, id, screen::Mode::Screen).await });
    }
    /// The panel and the main window use the same paired, persistent input path.
    async fn show_input(&self, id: String) {
        let placed = self.app.d.lock().unwrap().edges.values().any(|fp| *fp == id);
        if placed { self.enable_edges(true).await; }
        self.show_window(id, "settings".into()).await;
    }
    /// Камера устройства как веб-камера ПК; повторный вызов выключает.
    async fn toggle_camera(&self, id: String, front: bool) {
        let app = self.app.clone();
        tokio::spawn(async move { open_mode(app, id, screen::Mode::Camera { front }).await });
    }
    /// Handoff: что сейчас открыто на ПК (активная вкладка браузера). Уходит на устройства на связи.
    async fn set_activity(&self, url: String, title: String) -> u32 {
        self.app.node.set_activity(url, title)
    }
    /// Положение устройства относительно экрана ПК: left/right/top/bottom или "" (убрать).
    async fn place_device(&self, id: String, edge: String) -> bool {
        {
            let mut d = self.app.d.lock().unwrap();
            if !d.state.devices.iter().any(|x| x.paired && x.id == id)
                || !matches!(edge.as_str(), "" | "left" | "right" | "top" | "bottom") {
                return false;
            }
            let previous = d.edges.clone();
            place(&mut d.edges, id, edge);
            let enabled = d.edge_input;
            d.edge_input &= !d.edges.is_empty();
            if !save_desktop(&d) {
                d.edge_input = enabled;
                d.edges = previous;
                return false;
            }
        }
        emit_state(&self.app).await;
        true
    }
    async fn enable_edges(&self, enabled: bool) -> bool {
        {
            let mut d = self.app.d.lock().unwrap();
            if enabled && d.edges.is_empty() { return false; }
            let previous = d.edge_input;
            d.edge_input = enabled;
            if !save_desktop(&d) {
                d.edge_input = previous;
                return false;
            }
        }
        emit_state(&self.app).await;
        true
    }
    async fn edge_send(&self, id: String, packet: String) -> bool {
        send_edge(&self.app, id, packet)
    }
    /// Разрешить соседнему компьютеру управлять этим ПК (общая мышь и клавиатура в обратную сторону).
    async fn accept_input(&self, id: String, on: bool) -> bool {
        {
            let mut d = self.app.d.lock().unwrap();
            if on && !d.state.devices.iter().any(|x| x.paired && x.id == id) { return false; }
            let changed = if on { d.edge_accept.insert(id.clone()) } else { d.edge_accept.remove(&id) };
            if changed && !save_desktop(&d) {
                if on { d.edge_accept.remove(&id); } else { d.edge_accept.insert(id); }
                return false;
            }
        }
        emit_state(&self.app).await;
        true
    }
    #[zbus(signal)]
    async fn edge_reply(emitter: &SignalEmitter<'_>, id: &str, packet: &str) -> zbus::Result<()>;
    // Kept for pre-0.6 GNOME extensions. The dedicated InputCapture helper owns the boundary.
    async fn cross_edge(&self, _edge: String, _id: String) {}
    /// Звук ПК на устройстве: включить (колонки ПК молчат) или вернуть на ПК.
    async fn set_audio(&self, id: String, on: bool) -> bool {
        let ok = set_audio(&self.app, &id, on).await;
        emit_state(&self.app).await;
        ok
    }
    /// Доступ устройства к папкам ПК: 0 — нет, 1 — просмотр, 2 — просмотр и изменение.
    async fn set_file_share(&self, id: String, mode: u8) -> bool {
        let ok = self.app.node.set_file_share(id, mode);
        emit_state(&self.app).await;
        ok
    }
    /// Какие папки ПК видят устройства: JSON [{"name","path"}].
    async fn set_shared_folders(&self, folders: String) -> bool {
        let Ok(list) = serde_json::from_str::<Vec<mostik_core::SharedFolder>>(&folders) else {
            return false;
        };
        let list: Vec<_> = list.into_iter().filter(|f| Path::new(&f.path).is_absolute() && Path::new(&f.path).is_dir()).take(32).collect();
        self.app.node.set_shared_folders(list.clone());
        let saved = {
            let mut d = self.app.d.lock().unwrap();
            d.shared_folders = list;
            save_desktop(&d)
        };
        emit_state(&self.app).await;
        saved
    }
    /// Предлагать ли на ПК «Продолжить с …» для ссылок с этого устройства.
    /// Пересылать ли уведомления ПК на устройство, пока вы за ним, а ПК без дела.
    async fn set_pc_notifs(&self, id: String, on: bool) -> bool {
        let saved = {
            let mut d = self.app.d.lock().unwrap();
            if on {
                d.pc_notif_off.remove(&id);
            } else {
                d.pc_notif_off.insert(id.clone());
            }
            save_desktop(&d)
        };
        if !on {
            clear_forwarded(&self.app, Some(&id));
        }
        emit_state(&self.app).await;
        saved
    }
    async fn set_handoff(&self, id: String, on: bool) -> bool {
        let saved = {
            let mut d = self.app.d.lock().unwrap();
            if on {
                d.handoff_off.remove(&id);
            } else {
                d.handoff_off.insert(id.clone());
                if d.handoff.as_ref().is_some_and(|h| h.0 == id) {
                    d.handoff = None;
                }
            }
            save_desktop(&d)
        };
        emit_state(&self.app).await;
        saved
    }
    /// Открыть на ПК то, что открыто на устройстве (пункт «Продолжить с …»).
    async fn open_handoff(&self) {
        let h = self.app.d.lock().unwrap().handoff.take();
        if let Some((_, url, _, _)) = h {
            spawn_detached("xdg-open", &[&url]);
        }
        emit_state(&self.app).await;
    }
    async fn set_autoclip(&self, id: String, value: bool) -> bool {
        self.app.node.set_autoclip(id, value)
    }
    async fn pc_clipboard(&self, id: String, text: String) -> bool {
        self.app.node.send_clip(id, text)
    }
    async fn request_phone_clipboard(&self, id: String) -> bool {
        self.app.node.request_clip(id)
    }
    /// Попросить устройство отсканировать документ: PDF придёт и откроется сам.
    async fn scan(&self, id: String) -> bool {
        let ok = self.app.node.request_scan(id.clone());
        if ok {
            self.app.d.lock().unwrap().scan = Some((id, std::time::Instant::now()));
        }
        ok
    }
    async fn ring(&self, id: String) -> bool {
        self.app.node.ring(id)
    }
    async fn send_url(&self, id: String, url: String) -> bool {
        self.app.node.send_url(id, url)
    }
    async fn pair_respond(&self, token: String, accept: bool) -> bool {
        self.app.node.pair_respond(token, accept)
    }
    async fn unpair(&self, id: String) -> bool {
        self.app.node.unpair(id)
    }
    async fn set_folder(&self, id: String, path: String) -> bool {
        self.app.node.set_folder(id, path)
    }
    async fn show_window(&self, id: String, action: String) {
        if !matches!(
            action.as_str(),
            "files" | "settings" | "folder" | "clipboard" | "url" | "main" | "shelf" | "history"
        ) {
            return;
        }
        let Ok(exe) = std::env::current_exe() else {
            return;
        };
        let bin = exe.with_file_name("mostik");
        spawn_detached(
            &bin.to_string_lossy(),
            &["--action", &action, "--device", &id],
        );
    }

    #[zbus(signal)]
    async fn state_changed(emitter: &SignalEmitter<'_>, state: &str) -> zbus::Result<()>;
    #[zbus(signal)]
    async fn clipboard_from_phone(emitter: &SignalEmitter<'_>, text: &str) -> zbus::Result<()>;
    /// Картинка из буфера соседа: файл во внутренней папке истории.
    #[zbus(signal)]
    async fn clipboard_image_from_phone(emitter: &SignalEmitter<'_>, mime: &str, path: &str) -> zbus::Result<()>;
    #[zbus(signal)]
    async fn clipboard_requested(emitter: &SignalEmitter<'_>, id: &str) -> zbus::Result<()>;
}

fn state_json(app: &App) -> Value {
    let d = app.d.lock().unwrap();
    let s = &d.state;
    json!({
        "local_id":app.node.fingerprint(), "devices":s.devices,
        "files": s.devices.iter().filter(|x| x.remote_files > 0).filter_map(|x| files_uri(app, &x.id).map(|u| (x.id.clone(), u))).collect::<HashMap<_, _>>(),"searching":s.searching,"folder":s.download_dir,
        "pending":s.pairing_code.as_ref().map(|c|json!({"name":s.pairing_name,"code":c,"token":s.request_id})),
        "cameras": d.screens.iter().filter(|(k, p)| k.starts_with("camera:") && alive(**p)).map(|(k, _)| &k[7..]).collect::<Vec<_>>(),
        "camera_ready": screen::camera_sink().is_some(),
        "desk_rects": d.desk_rects.iter().map(|r| [r.0, r.1, r.2, r.3]).collect::<Vec<_>>(),
        "desk_peers": d.desk_peers.iter().collect::<Vec<_>>(),
        "edges": d.edges, "edge_input": d.edge_input, "edge_accept": d.edge_accept, "shared_folders": d.shared_folders,
        "handoff_off": d.handoff_off.iter().collect::<Vec<_>>(),
        "audio": d.audio,
        "albums": d.albums,
        "pc_active": d.pc_active,
        "pc_notif_off": d.pc_notif_off.iter().collect::<Vec<_>>(),
        // Предложение продолжить живёт 15 минут.
        "handoff": d.handoff.as_ref().filter(|h| h.3.elapsed().as_secs() < 900).map(|(dev, url, title, _)| json!({
            "device": s.devices.iter().find(|x| &x.id == dev).map(|x| x.name.clone()).unwrap_or_default(),
            "url": url, "title": title,
        })),
        "transfers": d.transfers.values().map(|t| json!({
            "source":t.source,"name": t.name, "done": t.done, "total": t.total, "incoming": t.incoming,
        })).collect::<Vec<_>>(),
    })
}

async fn emit_state(app: &App) {
    let s = state_json(app).to_string();
    if let Ok(em) = SignalEmitter::new(&app.dbus, PATH) {
        let _ = Daemon::state_changed(&em, &s).await;
    }
}

// ───────────────────────────── События ядра ─────────────────────────────

async fn notify(
    app: &App,
    replaces: u32,
    icon: &str,
    title: &str,
    body: &str,
    actions: &[&str],
    urgent: bool,
) -> u32 {
    notify_image(app, replaces, icon, title, body, actions, if urgent { 2 } else { 1 }, None).await
}

/// То же, с картинкой вместо значка (превью снимка) и выбором срочности.
#[allow(clippy::too_many_arguments)]
async fn notify_image(
    app: &App,
    replaces: u32,
    icon: &str,
    title: &str,
    body: &str,
    actions: &[&str],
    // 0 — тихо, только в списке уведомлений; 1 — обычное; 2 — остаётся на экране.
    urgency: u8,
    image: Option<&Path>,
) -> u32 {
    let mut hints: HashMap<&str, zvariant::Value> = HashMap::new();
    hints.insert("desktop-entry", zvariant::Value::from("dev.mostik"));
    if urgency != 1 {
        hints.insert("urgency", zvariant::Value::U8(urgency.min(2)));
    }
    if let Some(p) = image {
        hints.insert("image-path", zvariant::Value::from(file_uri(p)));
    }
    app.notif
        .notify(
            "Мостик",
            replaces,
            icon,
            title,
            &desk::escape(body),
            actions,
            hints,
            -1,
        )
        .await
        .unwrap_or(0)
}

async fn on_event(app: &Arc<App>, source: String, e: Event) {
    if let Event::Edge { packet } = &e {
        let reply = packet.starts_with("ready ") || packet.starts_with("off ");
        if let Ok(mut em) = SignalEmitter::new(&app.dbus, PATH) {
            if !reply {
                // Команды соседнего компьютера — это нажатые клавиши: только своему mostik-edges, а не всей шине.
                let Some(helper) = app.edge_helper.lock().unwrap().clone() else { return };
                em = em.set_destination(helper.into());
            }
            let _ = Daemon::edge_reply(&em, &source, packet).await;
        }
        return;
    }
    let name_of = |fp: &str| {
        app.node
            .state()
            .devices
            .into_iter()
            .find(|d| d.id == fp)
            .map(|d| format!("{} · {}", d.name, &d.id[..6]))
            .unwrap_or_else(|| fp.chars().take(6).collect())
    };
    let sender = name_of(&source);
    let prefix = format!("{source}/");
    match e {
        Event::DeskRequest { mode, width, height, fps, kbps } => {
            let a = app.clone();
            tokio::spawn(async move { share_start(a, source, mode, width, height, fps, kbps).await });
        }
        Event::DeskPointer { dx, dy } => {
            if let Some(s) = app.shares.lock().await.get(&source) {
                s.pointer(dx, dy).await;
            }
        }
        Event::DeskButton { button, down } => {
            if let Some(s) = app.shares.lock().await.get(&source) {
                s.button(button, down).await;
            }
        }
        // Звук устройства на ПК пока не играем: ПК только отдаёт свой звук.
        Event::AudioStart { .. } => {}
        // Звук к экрану, качество и поворот просят у телефона, не у ПК.
        Event::DeskSound { .. } | Event::DeskQuality { .. } | Event::DeskTurn { .. } | Event::DeskTurnFailed { .. }
        | Event::DeskLock { .. } | Event::DeskUnlock { .. } => {}
        // Сканирует устройство, ПК только просит.
        Event::ScanRequest => {}
        Event::AudioStopped => {
            // Устройство вернуло звук или пропало со связи: звук снова на колонках ПК.
            let mut cur = app.audio.lock().await;
            if cur.as_ref().is_some_and(|s| s.fp == source) {
                audio::stop(cur.take().unwrap()).await;
                app.d.lock().unwrap().audio = None;
                drop(cur);
                emit_state(app).await;
            }
        }
        Event::DeskStopped => {
            if let Some(s) = app.shares.lock().await.remove(&source) {
                s.stop().await;
            }
            app.d.lock().unwrap().desk_peers.remove(&source);
            refresh_desk_rects(app).await;
        }
        Event::DeskTouch { slot, phase, x, y } => {
            if let Some(s) = app.shares.lock().await.get(&source) {
                s.touch(slot, phase, x, y).await;
            }
        }
        Event::DeskKey { keysym, down } => {
            if let Some(s) = app.shares.lock().await.get(&source) {
                s.key(keysym, down).await;
            }
        }
        Event::DeskScroll { dx, dy } => {
            if let Some(s) = app.shares.lock().await.get(&source) {
                s.scroll(dx, dy).await;
            }
        }
        Event::State { .. } => {
            let state = app.node.state();
            let (code_now, old_notif) = {
                let mut d = app.d.lock().unwrap();
                let had_code = d.state.request_id == state.request_id;
                let code_now = state
                    .pairing_code
                    .clone()
                    .filter(|_| !had_code)
                    .map(|c| (c, state.pairing_name.clone()));
                let old = if !had_code && d.pair_notif != 0 {
                    std::mem::take(&mut d.pair_notif)
                } else {
                    0
                };
                d.transfers.retain(|_, t| {
                    state
                        .devices
                        .iter()
                        .any(|dev| dev.id == t.source && dev.connected)
                });
                let before = d.edges.len();
                d.edges.retain(|_, id| state.devices.iter().any(|x| x.paired && x.id == *id));
                // Забыли устройство — забываем и разрешение: после нового сопряжения его дают заново.
                let accepted = d.edge_accept.len();
                d.edge_accept.retain(|id| state.devices.iter().any(|x| x.paired && x.id == *id));
                if accepted != d.edge_accept.len() {
                    save_desktop(&d);
                }
                if before != d.edges.len() {
                    d.edge_input = false;
                    save_desktop(&d);
                }
                d.state = state;
                (code_now, old)
            };
            sync_bookmarks(app);
            if old_notif != 0 {
                let _ = app.notif.close_notification(old_notif).await;
            }
            if let Some((code, name)) = code_now {
                let id = notify(
                    app,
                    0,
                    "phone-symbolic",
                    &format!("Сопряжение: {}", name.unwrap_or_default()),
                    &format!("Код {code}. Совпадает с кодом на телефоне?"),
                    &["accept", "Принять", "reject", "Отклонить"],
                    true,
                )
                .await;
                app.d.lock().unwrap().pair_notif = id;
            }
            emit_state(app).await;
        }
        Event::Error { message } => {
            notify(
                app,
                0,
                "dialog-warning-symbolic",
                "Мостик",
                &message,
                &[],
                false,
            )
            .await;
        }
        Event::ShelfChanged => {
            if let Ok(em) = SignalEmitter::new(&app.dbus, PATH) {
                let _ = Daemon::shelf_changed(&em).await;
            }
        }
        Event::Activity { url, title } => {
            if url.is_empty() {
                app.d.lock().unwrap().handoff = None;
                emit_state(app).await;
            } else {
                offer_handoff(app, &source, url, title).await;
            }
        }
        Event::Clip { text } => {
            // Скопированная на устройстве ссылка — тоже повод продолжить на ПК.
            let t = text.trim();
            if (t.starts_with("https://") || t.starts_with("http://")) && !t.contains(char::is_whitespace) && t.len() <= 4096 {
                let title = t.split('/').nth(2).unwrap_or(t).to_string();
                offer_handoff(app, &source, t.to_string(), title).await;
            }
            app.node
                .remember_item(source.clone(), text.clone(), String::new(), true);
            if let Ok(em) = SignalEmitter::new(&app.dbus, PATH) {
                let _ = Daemon::clipboard_from_phone(&em, &text).await;
            }
        }
        Event::ClipImage { mime, path } => {
            if let Ok(em) = SignalEmitter::new(&app.dbus, PATH) {
                let _ = Daemon::clipboard_image_from_phone(&em, &mime, &path).await;
            }
        }
        Event::ClipReq => {
            if let Ok(em) = SignalEmitter::new(&app.dbus, PATH) {
                let _ = Daemon::clipboard_requested(&em, &source).await;
            }
        }
        Event::Url { url } => {
            tokio::spawn(async move {
                if tokio::process::Command::new("zenity")
                    .args([
                        "--question",
                        "--no-markup",
                        &format!("--text=Открыть ссылку от {sender}?\n{url}"),
                    ])
                    .status()
                    .await
                    .is_ok_and(|s| s.success())
                {
                    spawn_detached("xdg-open", &[&url]);
                }
            });
        }
        Event::Ring => {}
        Event::Notif { mut n } => {
            n.key = format!("{prefix}{}", n.key);
            n.app = format!("{} · {sender}", n.app);
            // Вы сейчас за этим устройством, а не за ПК: уведомление уже перед глазами — на ПК тихо, в списке.
            let quiet = {
                let d = app.d.lock().unwrap();
                !d.pc_active && !d.pc_notif_off.contains(&source)
            } && app.node.state().devices.iter().any(|d| d.id == source && d.active);
            phone_notif(app, n, quiet).await;
        }
        Event::NotifRm { key } => {
            let key = format!("{prefix}{key}");
            let id = {
                let mut d = app.d.lock().unwrap();
                let id = d.notifs.remove(&key).map(|v| v.0);
                if let Some(id) = id {
                    d.notifs_rev.remove(&id);
                }
                id
            };
            if let Some(id) = id {
                let _ = app.notif.close_notification(id).await;
            }
        }
        Event::NotifSync { keys } => {
            let stale: Vec<u32> = {
                let mut d = app.d.lock().unwrap();
                let gone: Vec<String> = d
                    .notifs
                    .keys()
                    .filter(|k| {
                        k.strip_prefix(&prefix)
                            .is_some_and(|suffix| !keys.iter().any(|s| s == suffix))
                    })
                    .cloned()
                    .collect();
                let mut ids = vec![];
                for k in gone {
                    if let Some((id, _)) = d.notifs.remove(&k) {
                        d.notifs_rev.remove(&id);
                        ids.push(id);
                    }
                }
                ids
            };
            for id in stale {
                let _ = app.notif.close_notification(id).await;
            }
        }
        Event::FileProgress {
            id,
            name,
            done,
            total,
            incoming,
        } => {
            app.d.lock().unwrap().transfers.insert(
                id,
                Transfer {
                    source,
                    name,
                    done,
                    total,
                    incoming,
                },
            );
            emit_state(app).await;
        }
        Event::FileDone {
            id,
            name,
            path,
            ok,
            incoming,
            error,
        } => {
            app.d.lock().unwrap().transfers.remove(&id);
            emit_state(app).await;
            if ok {
                if let Some(p) = &path {
                    app.node
                        .remember_item(source.clone(), name.clone(), p.clone(), incoming);
                }
            }
            if incoming && ok {
                if let Some(p) = path.as_deref().filter(|p| p.to_lowercase().ends_with(".pdf")) {
                    // Ответ на «Отсканировать» (в течение 15 минут): открыть сразу.
                    let asked = {
                        let mut d = app.d.lock().unwrap();
                        let hit = d.scan.as_ref().is_some_and(|(fp, at)| *fp == source && at.elapsed().as_secs() < 900);
                        if hit {
                            d.scan = None;
                        }
                        hit
                    };
                    if asked {
                        spawn_detached("gio", &["open", p]);
                    }
                }
                if let Some(p) = path {
                    received(app, &source, &sender, PathBuf::from(p)).await;
                }
            } else if ok {
                notify(
                    app,
                    0,
                    "phone-symbolic",
                    &format!("Отправлено · {sender}"),
                    &name,
                    &[],
                    false,
                )
                .await;
            } else {
                notify(
                    app,
                    0,
                    "dialog-warning-symbolic",
                    "Файл не передан",
                    &format!("{name}: {}", error.unwrap_or_default()),
                    &[],
                    false,
                )
                .await;
            }
        }
        // mostik/13 (музыка, звонки, «Не беспокоить» телефона) пока показывает только Mac.
        Event::Media { .. } | Event::MediaControl { .. } | Event::Call { .. } | Event::CallControl { .. } | Event::Dnd { .. } => {}
        // Эти события адресованы телефону.
        Event::NotifAction { .. }
        | Event::NotifReply { .. }
        | Event::NotifDismiss { .. }
        | Event::Edge { .. } | Event::FsChanged { .. } | Event::NeedIcon { .. } => {}
        // Вернули мой файл с устройства — открыть здесь с той же страницы или секунды.
        Event::Continue { back: true, kind, path, position, playing, .. } if kind != 0 => {
            let dbus = app.dbus.clone();
            tokio::spawn(async move { cont::open_back(&dbus, kind, Path::new(&path), position, playing).await });
        }
        Event::Continue { .. } => {}
        // Пауза — тому файлу, который устройство открыло (предложение могло уже смениться).
        Event::ContinueTaken { path, .. } => {
            let dbus = app.dbus.clone();
            tokio::spawn(async move { cont::taken(&dbus, Path::new(&path)).await });
        }
    }
}

async fn phone_notif(app: &Arc<App>, n: NotifData, quiet: bool) {
    let hash = {
        use std::hash::{Hash, Hasher};
        let mut h = std::collections::hash_map::DefaultHasher::new();
        (&n.title, &n.text, &n.app, n.icon_path.is_some()).hash(&mut h);
        h.finish()
    };
    let replaces = {
        let d = app.d.lock().unwrap();
        match d.notifs.get(&n.key) {
            // Тот же текст (например, повтор после переподключения) — не всплываем заново.
            Some((_, h)) if *h == hash => return,
            Some((id, _)) => *id,
            None => 0,
        }
    };
    let icon = n
        .icon_path
        .clone()
        .unwrap_or_else(|| "phone-symbolic".into());
    let summary = if n.title.is_empty() {
        n.app.clone()
    } else {
        format!("{} · {}", n.title, n.app)
    };
    let mut keys = vec![];
    let mut reply = vec![];
    for (i, a) in n.actions.iter().enumerate().take(3) {
        if a.reply {
            reply.push(i);
        }
        keys.push(format!("{}{i}", if a.reply { 'r' } else { 'a' }));
        keys.push(a.title.clone());
    }
    let actions: Vec<&str> = keys.iter().map(String::as_str).collect();
    let id = notify_image(app, replaces, &icon, &summary, &n.text, &actions, if quiet { 0 } else { 1 }, None).await;
    if id != 0 {
        let mut d = app.d.lock().unwrap();
        if replaces != 0 && replaces != id {
            d.notifs_rev.remove(&replaces);
        }
        d.notifs.insert(n.key.clone(), (id, hash));
        d.notifs_rev.insert(id, (n.key, reply));
    }
}

async fn desktop_events(app: Arc<App>) -> Result<()> {
    let mut acts = app.notif.receive_action_invoked().await?;
    let mut closed = app.notif.receive_notification_closed().await?;
    loop {
        tokio::select! {
            Some(s) = acts.next() => {
                let a = s.args()?;
                on_action(&app, a.id, a.action_key.to_string()).await;
            }
            Some(s) = closed.next() => {
                let a = s.args()?;
                on_closed(&app, a.id, a.reason);
            }
            else => anyhow::bail!("поток сигналов уведомлений закончился"),
        }
    }
}

async fn on_action(app: &Arc<App>, id: u32, key: String) {
    let handoff = {
        let mut d = app.d.lock().unwrap();
        if id != 0 && d.handoff_notif == id {
            d.handoff_notif = 0;
            d.handoff.take()
        } else {
            None
        }
    };
    if let Some((_, url, _, _)) = handoff {
        if key == "open" || key == "default" {
            spawn_detached("xdg-open", &[&url]);
        }
        emit_state(app).await;
        return;
    }
    let (is_pair, file, phone) = {
        let d = app.d.lock().unwrap();
        (
            if d.pair_notif == id && id != 0 {
                d.state.request_id.clone()
            } else {
                None
            },
            d.file_notifs.get(&id).cloned(),
            d.notifs_rev.get(&id).cloned(),
        )
    };
    if let Some(token) = is_pair {
        app.node.pair_respond(token, key == "accept");
        return;
    }
    if let Some(paths) = file {
        let photos = {
            let d = app.d.lock().unwrap();
            !d.albums.as_os_str().is_empty() && paths.first().is_some_and(|p| p.starts_with(&d.albums))
        };
        // A click on the body ("default") opens a single file; for a batch it shows them in the folder.
        if key == "copy" {
            if let Some(p) = paths.first() {
                copy_photo(app, p).await;
            }
        } else if key == "photos" || (key == "default" && photos && paths.len() > 1) {
            show_photos(app).await;
        } else if key == "open" || (key == "default" && paths.len() == 1) {
            if let Some(p) = paths.first() {
                spawn_detached("xdg-open", &[p.to_string_lossy().as_ref()]);
            }
        } else {
            show_in_folder(app, &paths).await;
        }
        let mut d = app.d.lock().unwrap();
        d.file_notifs.remove(&id);
        if d.recv_batch.as_ref().is_some_and(|b| b.0 == id) {
            d.recv_batch = None;
        }
        if d.photo_batch.as_ref().is_some_and(|b| b.0 == id) {
            d.photo_batch = None;
        }
        return;
    }
    let Some((phone_key, reply)) = phone else {
        return;
    };
    let Some((source, k)) = phone_key.split_once('/') else {
        return;
    };
    let (source, phone_key) = (source.to_owned(), k.to_owned());
    let Some(idx) = key.get(1..).and_then(|s| s.parse::<u32>().ok()) else {
        return;
    };
    if key.starts_with('r') && reply.contains(&(idx as usize)) {
        let node = app.node.clone();
        tokio::spawn(async move {
            let out = tokio::process::Command::new("zenity")
                .args([
                    "--entry",
                    "--title=Ответ с компьютера",
                    "--text=Текст ответа:",
                    "--width=420",
                ])
                .output()
                .await;
            if let Ok(o) = out {
                let text = String::from_utf8_lossy(&o.stdout)
                    .trim_end_matches('\n')
                    .to_string();
                if o.status.success() && !text.is_empty() {
                    node.notif_reply(source, phone_key, idx, text);
                }
            }
        });
    } else if key.starts_with('a') {
        app.node.notif_action(source, phone_key, idx);
    }
}

/// Принятый файл: одно уведомление на пачку от отправителя, остаётся на экране до действия.
/// Снимки умных папок — отдельной пачкой, с превью (см. `photo_received`).
async fn received(app: &App, source: &str, sender: &str, path: PathBuf) {
    let album = {
        let d = app.d.lock().unwrap();
        !d.albums.as_os_str().is_empty() && path.starts_with(&d.albums)
    };
    if album {
        return photo_received(app, source, sender, path).await;
    }
    let (replaces, paths) = {
        let mut d = app.d.lock().unwrap();
        let current = d
            .recv_batch
            .take()
            .filter(|(nid, src, at)| src == source && at.elapsed().as_secs() < 30 && d.file_notifs.contains_key(nid));
        let (replaces, mut paths) = match current {
            Some((nid, ..)) => (nid, d.file_notifs.remove(&nid).unwrap_or_default()),
            None => (0, Vec::new()),
        };
        paths.push(path);
        (replaces, paths)
    };
    let name = |p: &PathBuf| p.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let dir = paths[0].parent().map(|d| d.display().to_string()).unwrap_or_default();
    let (title, body, actions): (String, String, &[&str]) = if paths.len() == 1 {
        (format!("Получен файл · {sender}"), format!("{}\nПапка: {dir}", name(&paths[0])),
            &["default", "Открыть", "open", "Открыть", "folder", "Показать в папке"])
    } else {
        let mut list: Vec<String> = paths.iter().rev().take(4).map(name).collect();
        if paths.len() > 4 {
            list.push(format!("и ещё {}", paths.len() - 4));
        }
        (format!("Получено файлов: {} · {sender}", paths.len()), format!("{}\nПапка: {dir}", list.join(", ")),
            &["default", "Показать", "folder", "Показать в папке"])
    };
    let nid = notify(app, replaces, "document-save-symbolic", &title, &body, actions, true).await;
    let mut d = app.d.lock().unwrap();
    d.file_notifs.insert(nid, paths);
    d.recv_batch = Some((nid, source.to_owned(), std::time::Instant::now()));
}

fn is_photo(p: &Path) -> bool {
    let ext = p.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
    matches!(ext.as_str(), "jpg" | "jpeg" | "png" | "webp" | "gif" | "heic" | "heif" | "avif")
}

/// «5 снимков», «2 снимка», «1 снимок».
fn shots(n: usize) -> String {
    let word = match (n % 10, n % 100) {
        (1, x) if x != 11 => "снимок",
        (2..=4, x) if !(12..=14).contains(&x) => "снимка",
        _ => "снимков",
    };
    format!("{n} {word}")
}

#[test]
fn shots_plural() {
    assert_eq!(shots(1), "1 снимок");
    assert_eq!(shots(3), "3 снимка");
    assert_eq!(shots(11), "11 снимков");
    assert_eq!(shots(22), "22 снимка");
    assert_eq!(shots(25), "25 снимков");
}

/// Свежий снимок с камеры (или скриншот) из умной папки: уведомление с превью.
/// Пачка подряд пришедших — одно уведомление, превью последнего фото.
async fn photo_received(app: &App, source: &str, sender: &str, path: PathBuf) {
    let (replaces, paths) = {
        let mut d = app.d.lock().unwrap();
        let current = d
            .photo_batch
            .take()
            .filter(|(nid, src, at)| src == source && at.elapsed().as_secs() < 60 && d.file_notifs.contains_key(nid));
        let (replaces, mut paths) = match current {
            Some((nid, ..)) => (nid, d.file_notifs.remove(&nid).unwrap_or_default()),
            None => (0, Vec::new()),
        };
        paths.push(path);
        (replaces, paths)
    };
    let preview = paths.iter().rev().find(|p| is_photo(p)).cloned();
    let album = paths.last().and_then(|p| p.parent()).and_then(|p| p.file_name()).map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let name = paths.last().and_then(|p| p.file_name()).map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let device = sender.split(" · ").next().unwrap_or(sender);
    let (title, body, actions): (String, String, &[&str]) = if paths.len() == 1 && preview.is_some() {
        (format!("Новое фото с «{device}»"), format!("{name} · {album}"),
            &["default", "Открыть", "open", "Открыть", "copy", "Копировать", "photos", "Все фото"])
    } else if paths.len() == 1 {
        (format!("Новое видео с «{device}»"), format!("{name} · {album}"),
            &["default", "Открыть", "open", "Открыть", "folder", "Показать в папке"])
    } else {
        (format!("{} с «{device}»", shots(paths.len())), format!("Последний: {name} · {album}"),
            &["default", "Все фото", "photos", "Все фото", "folder", "Показать в папке"])
    };
    let nid = notify_image(app, replaces, "camera-photo-symbolic", &title, &body, actions, 1, preview.as_deref()).await;
    let mut d = app.d.lock().unwrap();
    d.file_notifs.insert(nid, paths);
    d.photo_batch = Some((nid, source.to_owned(), std::time::Instant::now()));
}

/// JPEG с камеры → PNG с учётом поворота из EXIF: PNG вставляют все программы (браузер, мессенджеры).
const TO_PNG: &str = "import sys, gi
gi.require_version('GdkPixbuf', '2.0')
from gi.repository import GdkPixbuf
GdkPixbuf.Pixbuf.new_from_file(sys.argv[1]).apply_embedded_orientation().savev(sys.argv[2], 'png', [], [])
";

/// «Копировать» снимок: буфер ставит расширение GNOME (сигнал ClipboardImageFromPhone).
async fn copy_photo(app: &App, path: &Path) {
    let dir = PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(".cache/mostik");
    let png = dir.join("photo-clip.png");
    let tmp = dir.join("photo-clip.tmp.png");
    let ok = tokio::process::Command::new("python3")
        .arg("-c").arg(TO_PNG).arg(path).arg(&tmp)
        .kill_on_drop(true)
        .status()
        .await
        .is_ok_and(|s| s.success())
        && std::fs::rename(&tmp, &png).is_ok();
    if !ok {
        notify(app, 0, "dialog-warning-symbolic", "Не удалось скопировать фото", &path.display().to_string(), &[], false).await;
        return;
    }
    if let Ok(em) = SignalEmitter::new(&app.dbus, PATH) {
        let _ = Daemon::clipboard_image_from_phone(&em, "image/png", &png.to_string_lossy()).await;
    }
}

/// Окно «Мостика» на вкладке «Фото»: уже открытому — через действие приложения, иначе запуск.
async fn show_photos(app: &App) {
    let shown = app
        .dbus
        .call_method(
            Some("dev.mostik.App"),
            "/dev/mostik/App",
            Some("org.freedesktop.Application"),
            "ActivateAction",
            &("show-page", vec![zvariant::Value::from("photos")], HashMap::<&str, zvariant::Value>::new()),
        )
        .await
        .is_ok();
    if !shown {
        if let Ok(exe) = std::env::current_exe() {
            spawn_detached(&exe.with_file_name("mostik-app").to_string_lossy(), &["--page", "photos"]);
        }
    }
}

/// Nautilus с выделенными файлами; без FileManager1 — просто папка.
async fn show_in_folder(app: &App, paths: &[PathBuf]) {
    let uris: Vec<String> = paths.iter().map(|p| file_uri(p)).collect();
    let shown = app
        .dbus
        .call_method(
            Some("org.freedesktop.FileManager1"),
            "/org/freedesktop/FileManager1",
            Some("org.freedesktop.FileManager1"),
            "ShowItems",
            &(uris, ""),
        )
        .await
        .is_ok();
    if !shown {
        if let Some(dir) = paths.first().and_then(|p| p.parent()) {
            spawn_detached("xdg-open", &[dir.to_string_lossy().as_ref()]);
        }
    }
}

const DAV_PORT: u16 = 47822;

/// Секретный префикс путей шлюза. Хранится, чтобы закладки Nautilus жили между перезапусками.
fn dav_token() -> anyhow::Result<String> {
    use std::{io::Read, os::unix::fs::OpenOptionsExt};
    let path = desktop_path().with_file_name("dav-token");
    if let Ok(t) = std::fs::read_to_string(&path) {
        let t = t.trim().to_owned();
        if t.len() >= 32 && t.bytes().all(|b| b.is_ascii_alphanumeric()) {
            return Ok(t);
        }
    }
    let mut raw = [0u8; 16];
    std::fs::File::open("/dev/urandom")?.read_exact(&mut raw)?;
    let token: String = raw.iter().map(|b| format!("{b:02x}")).collect();
    let mut f = std::fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&path)?;
    std::io::Write::write_all(&mut f, token.as_bytes())?;
    Ok(token)
}

/// dav://127.0.0.1:порт/префикс/устройство/ — если устройство открыло мне файлы.
fn files_uri(app: &App, id: &str) -> Option<String> {
    let dav = app.dav.as_ref()?;
    app.node.state().devices.iter().find(|d| d.id == id && d.paired && d.remote_files > 0)?;
    Some(dav.device_uri(id, "dav"))
}

/// Закладки Nautilus «Мостик · имя» для устройств, открывших файлы.
/// Отключённое устройство сохраняет закладку; закрывшее доступ или отвязанное — теряет.
fn sync_bookmarks(app: &App) {
    let Some(dav) = app.dav.as_ref() else { return };
    let Some(home) = std::env::var_os("HOME").map(PathBuf::from) else { return };
    let path = home.join(".config/gtk-3.0/bookmarks");
    let old = std::fs::read_to_string(&path).unwrap_or_default();
    let marker = format!("/{}/", dav.token);
    let had: std::collections::HashSet<String> = old
        .lines()
        .filter_map(|l| l.split_once(&marker).map(|(_, rest)| rest.chars().take(16).collect()))
        .collect();
    let mut lines: Vec<String> = old.lines().filter(|l| !l.contains(&marker)).map(str::to_owned).collect();
    for d in app.node.state().devices.iter().filter(|d| d.paired) {
        let short: String = d.id.chars().take(16).collect();
        let keep = if d.connected { d.remote_files > 0 } else { had.contains(&short) };
        if keep {
            lines.push(format!("{} Мостик · {}", dav.device_uri(&d.id, "dav"), d.name.replace('\n', " ")));
        }
    }
    let mut new = lines.join("\n");
    if !new.is_empty() {
        new.push('\n');
    }
    if new != old {
        let _ = std::fs::create_dir_all(path.parent().unwrap());
        let tmp = path.with_extension("mostik-tmp");
        if std::fs::write(&tmp, &new).and_then(|_| std::fs::rename(&tmp, &path)).is_err() {
            eprintln!("закладки Nautilus не обновлены");
        }
    }
}

/// file:// URI with percent-encoding (Cyrillic and spaces in «Загрузки/Мостик/…»).
fn file_uri(path: &Path) -> String {
    use std::os::unix::ffi::OsStrExt;
    let mut out = String::from("file://");
    for &b in path.as_os_str().as_bytes() {
        if b.is_ascii_alphanumeric() || b"/-_.~".contains(&b) {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

#[test]
fn file_uri_encodes_spaces_and_cyrillic() {
    assert_eq!(file_uri(Path::new("/home/a/Мы b.pdf")), "file:///home/a/%D0%9C%D1%8B%20b.pdf");
}

fn on_closed(app: &App, id: u32, reason: u32) {
    let key = {
        let mut d = app.d.lock().unwrap();
        d.file_notifs.remove(&id);
        if d.recv_batch.as_ref().is_some_and(|b| b.0 == id) {
            d.recv_batch = None;
        }
        if d.photo_batch.as_ref().is_some_and(|b| b.0 == id) {
            d.photo_batch = None;
        }
        match d.notifs_rev.remove(&id) {
            Some((k, _)) => {
                d.notifs.remove(&k);
                k
            }
            None => return,
        }
    };
    // 2 = закрыто пользователем: смахиваем и на телефоне.
    if reason == 2 {
        if let Some((fp, k)) = key.split_once('/') {
            app.node.notif_dismiss(fp.to_owned(), k.to_owned());
        }
    }
}

pub(crate) fn spawn_detached(cmd: &str, args: &[&str]) {
    let mut command = tokio::process::Command::new(cmd);
    command.args(args);
    tokio::spawn(async move {
        let _ = command.status().await;
    });
}

/// Папка XDG пользователя («Загрузки», «Изображения») с учётом локализации.
fn xdg_dir(home: &Path, key: &str, fallback: &str) -> PathBuf {
    let dirs = std::fs::read_to_string(home.join(".config/user-dirs.dirs")).unwrap_or_default();
    dirs.lines()
        .find_map(|l| l.strip_prefix(key)?.strip_prefix('='))
        .map(|v| PathBuf::from(v.trim_matches('"').replace("$HOME", &home.to_string_lossy())))
        .unwrap_or_else(|| home.join(fallback))
}

fn downloads_dir(home: &Path) -> PathBuf {
    xdg_dir(home, "XDG_DOWNLOAD_DIR", "Downloads").join("Мостик")
}

struct Log;
impl log::Log for Log {
    fn enabled(&self, m: &log::Metadata) -> bool {
        m.level() <= log::Level::Info && m.target().starts_with("mostik")
    }
    fn log(&self, r: &log::Record) {
        if self.enabled(r.metadata()) {
            eprintln!("{}: {}", r.level(), r.args());
        }
    }
    fn flush(&self) {}
}

#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() -> Result<()> {
    let _ = log::set_logger(&Log).map(|_| log::set_max_level(log::LevelFilter::Info));
    let home = PathBuf::from(std::env::var("HOME")?);
    let host = std::fs::read_to_string("/proc/sys/kernel/hostname")
        .unwrap_or_else(|_| "ПК".into())
        .trim()
        .to_string();
    let cfg = Config {
        name: host,
        model: "Linux".into(),
        data_dir: home.join(".config/mostik").to_string_lossy().into(),
        download_dir: downloads_dir(&home).to_string_lossy().into(),
        cache_dir: home.join(".cache/mostik").to_string_lossy().into(),
        fixed_addr: None,
        // Фото и скриншоты умных папок — в «Изображения/Мостик/<устройство>/<альбом>».
        album_dir: Some(xdg_dir(&home, "XDG_PICTURES_DIR", "Pictures").join("Мостик").to_string_lossy().into()),
    };
    let (tx, mut rx) = mpsc::channel(512);
    let node = Node::start(
        Role::Server,
        cfg,
        Arc::new(Fwd(tx)),
        Some(tokio::runtime::Handle::current()),
    )?;

    let dbus = zbus::connection::Builder::session()?
        .name("dev.mostik.Daemon")?
        .build()
        .await?;
    let notif = desk::NotificationsProxy::new(&dbus).await?;
    let app = Arc::new(App {
        node: node.clone(),
        dbus: dbus.clone(),
        notif,
        d: Mutex::new(Desk {
            state: node.state(),
            handoff_off: load_desktop_set("handoff_off"),
            pc_notif_off: load_desktop_set("pc_notif_off"),
            edge_accept: load_desktop_set("edge_accept"),
            pc_active: true,
            shared_folders: load_shared_folders(&home),
            albums: xdg_dir(&home, "XDG_PICTURES_DIR", "Pictures").join("Мостик"),
            edges: load_edges(&node.state()),
            edge_input: std::fs::read(desktop_path()).ok()
                .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
                .is_some_and(|v| v["edge_input"] == true),
            ..Default::default()
        }),
        edge_helper: Mutex::new(None),
        shares: tokio::sync::Mutex::new(HashMap::new()),
        dav: dav_token()
            .and_then(|t| mostik_core::dav::start(node.clone(), DAV_PORT, t))
            .map_err(|e| eprintln!("файлы устройств: {e:#}"))
            .ok(),
        cont: Arc::default(),
        audio: tokio::sync::Mutex::new(None),
    });
    // После сбоя мог остаться виртуальный выход «Мостик».
    audio::cleanup().await;
    tokio::spawn(cont::watch(node.clone(), dbus.clone(), app.cont.clone()));
    sync_bookmarks(&app);
    let folders = app.d.lock().unwrap().shared_folders.clone();
    node.set_shared_folders(folders);
    let a = app.clone();
    tokio::spawn(async move { share_watch(a).await });
    dbus.object_server()
        .at(PATH, Daemon { app: app.clone() })
        .await?;
    dbus.object_server().at(PATH, EdgeLink { app: app.clone() }).await?;
    let a = app.clone();
    tokio::spawn(async move {
        if let Err(e) = desktop_events(a).await {
            eprintln!("уведомления: {e:#}");
        }
    });
    let a = app.clone();
    tokio::spawn(async move { presence_loop(a).await });
    let a = app.clone();
    tokio::spawn(async move {
        let (tx, mut seen) = tokio::sync::mpsc::channel(64);
        let watcher = tokio::spawn(async move {
            if let Err(e) = presence::watch(tx).await {
                eprintln!("уведомления ПК: {e:#}");
            }
        });
        while let Some(s) = seen.recv().await {
            pc_notif_seen(&a, s);
        }
        let _ = watcher.await;
    });
    eprintln!("mostikd 0.12: отпечаток {}…", &node.fingerprint()[..12]);
    if let Ok(exe) = std::env::current_exe() {
        let edges = exe.with_file_name("mostik-edges");
        if edges.is_file() {
            spawn_detached(&edges.to_string_lossy(), &[]);
        }
        let helper = exe.with_file_name("mostik");
        if helper.exists() {
            spawn_detached(&helper.to_string_lossy(), &["--bridge"]);
        }
    }
    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    loop {
        tokio::select! {
            _ = term.recv() => break,
            _ = tokio::signal::ctrl_c() => break,
            Some((source,e)) = rx.recv() => on_event(&app,source,e).await,
        }
    }
    // Звук — обратно на колонки ПК до выхода.
    if let Some(s) = app.audio.lock().await.take() {
        node.audio_stop(s.fp.clone());
        audio::stop(s).await;
    }
    node.shutdown();
    tokio::time::sleep(std::time::Duration::from_millis(250)).await;
    Ok(())
}

/// Включить или выключить звук ПК на устройстве `id`.
async fn set_audio(app: &Arc<App>, id: &str, on: bool) -> bool {
    let mut cur = app.audio.lock().await;
    if let Some(s) = cur.take() {
        app.node.audio_stop(s.fp.clone());
        audio::stop(s).await;
    }
    app.d.lock().unwrap().audio = None;
    if !on {
        return true;
    }
    let Some(dev) = app.node.state().devices.into_iter().find(|d| d.id == id && d.paired && d.connected && d.audio) else {
        return false;
    };
    if !app.node.audio_start(id.to_owned(), audio::RATE, audio::CHANNELS) {
        return false;
    }
    match audio::start(app.node.clone(), id.to_owned(), &dev.name).await {
        Ok(s) => {
            *cur = Some(s);
            app.d.lock().unwrap().audio = Some(id.to_owned());
            true
        }
        Err(e) => {
            eprintln!("звук на устройстве: {e:#}");
            app.node.audio_stop(id.to_owned());
            false
        }
    }
}

fn alive(pid: u32) -> bool {
    Path::new(&format!("/proc/{pid}")).exists()
}

/// Открыть режим scrcpy для устройства. Повторный вызов для камеры — выключает её.
async fn open_mode(app: Arc<App>, id: String, mode: screen::Mode) {
    let Some(d) = app.node.state().devices.into_iter().find(|d| d.id == id && d.paired) else {
        return;
    };
    let slot = format!("{}:{id}", mode.key());
    let running = app.d.lock().unwrap().screens.get(&slot).copied();
    if let Some(pid) = running.filter(|p| alive(*p)) {
        if matches!(mode, screen::Mode::Camera { .. }) {
            let _ = std::process::Command::new("kill").arg(pid.to_string()).status();
            app.d.lock().unwrap().screens.remove(&slot);
            emit_state(&app).await;
            notify(&app, 0, "camera-web-symbolic", "Камера выключена", &d.name, &[], false).await;
        }
        return;
    }
    let title = format!("{} · Мостик", d.name);
    let res = async {
        let serial = screen::find(&d.addr, &d.model).await?;
        let mut child = screen::launch(&serial, &title, mode)?;
        if let Some(pid) = child.id() {
            app.d.lock().unwrap().screens.insert(slot.clone(), pid);
        }
        // Если scrcpy упал сразу — покажем причину из его вывода.
        match tokio::time::timeout(std::time::Duration::from_secs(5), child.wait()).await {
            Ok(Ok(status)) if !status.success() => {
                let mut err = String::new();
                if let Some(mut e) = child.stderr.take() {
                    use tokio::io::AsyncReadExt;
                    let _ = e.read_to_string(&mut err).await;
                }
                let line = err.lines().rev().find(|l| l.contains("ERROR")).unwrap_or("scrcpy завершился").to_string();
                anyhow::bail!(line)
            }
            _ => {
                let (app2, slot2) = (app.clone(), slot.clone());
                tokio::spawn(async move {
                    let _ = child.wait().await;
                    app2.d.lock().unwrap().screens.remove(&slot2);
                    emit_state(&app2).await;
                });
                Ok(())
            }
        }
    }
    .await;
    match res {
        Ok(()) => {
            emit_state(&app).await;
            match mode {
                screen::Mode::Camera { .. } => {
                    notify(&app, 0, "camera-web-symbolic", &format!("Камера «{}» включена", d.name),
                        "В Zoom, Telegram, браузере выберите камеру «Мостик камера». Выключить — тем же пунктом меню.", &[], false).await;
                }
                screen::Mode::Screen => {}
            }
        }
        Err(e) => {
            app.d.lock().unwrap().screens.remove(&slot);
            notify(&app, 0, "dialog-warning-symbolic", &format!("«{}»: не открыто", d.name), &format!("{e:#}"), &[], false).await;
        }
    }
}

/// Планшет попросил экран ПК: новый сеанс GNOME (прежний для этого устройства закрываем).
async fn share_start(app: Arc<App>, fp: String, mode: u8, width: u32, height: u32, fps: u32, kbps: u32) {
    if let Some(old) = app.shares.lock().await.remove(&fp) {
        old.stop().await;
    }
    let name = app.node.state().devices.into_iter().find(|d| d.id == fp).map(|d| d.name).unwrap_or_default();
    let res = match share::check_mode(mode) {
        Ok(()) => share::Session::start(&app.dbus, app.node.clone(), fp.clone(), mode, width, height, fps, kbps).await,
        Err(e) => Err(e),
    };
    match res {
        Ok(s) => {
            let what = if mode == 0 { "второй экран" } else { "управление ПК" };
            log::info!("экран для {name}: {what}, {}×{}", s.width, s.height);
            app.d.lock().unwrap().desk_peers.insert(fp.clone());
            app.shares.lock().await.insert(fp, s);
            emit_state(&app).await;
            if mode == 0 {
                // Монитор появляется чуть позже начала потока.
                for _ in 0..10 {
                    let r = share::virtual_rects(&app.dbus).await;
                    if !r.is_empty() {
                        app.d.lock().unwrap().desk_rects = r;
                        break;
                    }
                    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
                }
                emit_state(&app).await;
            }
            notify(&app, 0, "video-display-symbolic", &format!("{name}: {what}"),
                "Закрыть — кнопка ✕ на панели устройства.", &[], false).await;
        }
        Err(e) => {
            if app.d.lock().unwrap().desk_peers.remove(&fp) {
                emit_state(&app).await;
            }
            app.node.desk_end(fp, format!("{e:#}"));
            notify(&app, 0, "dialog-warning-symbolic", &format!("{name}: экран не показан"), &format!("{e:#}"), &[], false).await;
        }
    }
}

/// Раз в секунду: закрыть сеансы устройств, которые ушли из сети, и упавшие кодировщики.
async fn share_watch(app: Arc<App>) {
    loop {
        tokio::time::sleep(std::time::Duration::from_secs(1)).await;
        let online: Vec<String> = app.node.state().devices.into_iter().filter(|d| d.connected).map(|d| d.id).collect();
        let mut map = app.shares.lock().await;
        let gone: Vec<(String, Option<String>)> = map
            .iter_mut()
            .filter_map(|(fp, s)| {
                if !online.contains(fp) {
                    Some((fp.clone(), None))
                } else {
                    s.failed().map(|r| (fp.clone(), Some(r)))
                }
            })
            .collect();
        let changed = !gone.is_empty();
        for (fp, reason) in gone {
            if let Some(s) = map.remove(&fp) {
                s.stop().await;
            }
            app.d.lock().unwrap().desk_peers.remove(&fp);
            if let Some(r) = reason {
                app.node.desk_end(fp, r);
            }
        }
        drop(map);
        if changed {
            refresh_desk_rects(&app).await;
        }
    }
}

/// После закрытия сеанса виртуальный монитор исчезает — обновить список для расширения.
async fn refresh_desk_rects(app: &Arc<App>) {
    tokio::time::sleep(std::time::Duration::from_millis(300)).await;
    let r = share::virtual_rects(&app.dbus).await;
    app.d.lock().unwrap().desk_rects = r;
    emit_state(app).await;
}

/// Handoff с устройства: пункт в панели и уведомление с кнопкой «Открыть» (одно, обновляется; повтор той же ссылки не всплывает).
async fn offer_handoff(app: &Arc<App>, source: &str, url: String, title: String) {
    if app.d.lock().unwrap().handoff_off.contains(source) {
        return;
    }
    let (same, replaces) = {
        let d = app.d.lock().unwrap();
        (d.handoff.as_ref().is_some_and(|h| h.1 == url), d.handoff_notif)
    };
    app.d.lock().unwrap().handoff = Some((source.to_string(), url.clone(), title.clone(), std::time::Instant::now()));
    emit_state(app).await;
    if same {
        return;
    }
    let name = app.node.state().devices.into_iter().find(|d| d.id == source).map(|d| d.name).unwrap_or_default();
    let id = notify(app, replaces, "web-browser-symbolic", &format!("Продолжить с «{name}»"), &title, &["default", "Открыть", "open", "Открыть"], false).await;
    app.d.lock().unwrap().handoff_notif = id;
}

/// Каждые 3 секунды: за ПК ли вы. Вернулись — пересланные на устройства уведомления ПК там убираются.
async fn presence_loop(app: Arc<App>) {
    let mut first = true;
    loop {
        let active = presence::pc_active(&app.dbus).await;
        let changed = {
            let mut d = app.d.lock().unwrap();
            std::mem::replace(&mut d.pc_active, active) != active
        };
        if changed || first {
            app.node.set_active(active);
            if active {
                clear_forwarded(&app, None);
            }
            emit_state(&app).await;
        }
        first = false;
        tokio::time::sleep(std::time::Duration::from_secs(3)).await;
    }
}

fn pc_notif_key(id: u32) -> String {
    format!("pc{id}")
}

/// Уведомление программы ПК: если вы не за ПК, а за устройством на связи — туда.
fn pc_notif_seen(app: &App, s: presence::Seen) {
    match s {
        presence::Seen::Posted(n) => {
            let targets: Vec<String> = {
                let d = app.d.lock().unwrap();
                if d.pc_active {
                    return;
                }
                app.node
                    .state()
                    .devices
                    .into_iter()
                    .filter(|x| x.paired && x.connected && x.presence && x.active && !d.pc_notif_off.contains(&x.id))
                    .map(|x| x.id)
                    .collect()
            };
            let sent: Vec<String> = targets
                .into_iter()
                .filter(|fp| {
                    app.node.notif_post(
                        fp.clone(),
                        NotifData {
                            key: pc_notif_key(n.id),
                            pkg: "pc".into(),
                            app: n.app.clone(),
                            title: n.title.chars().take(512).collect(),
                            text: n.body.chars().take(4096).collect(),
                            actions: vec![],
                            icon_id: String::new(),
                            icon_path: None,
                        },
                    )
                })
                .collect();
            if !sent.is_empty() {
                // Только программа и число устройств: текст уведомлений в журнал не пишем.
                eprintln!("уведомление ПК ({}) → на устройство: {}", n.app, sent.len());
                let mut d = app.d.lock().unwrap();
                if d.forwarded.len() > 200 {
                    d.forwarded.clear();
                }
                d.forwarded.insert(n.id, sent);
            }
        }
        presence::Seen::Closed(id) => {
            let Some(fps) = app.d.lock().unwrap().forwarded.remove(&id) else { return };
            for fp in fps {
                app.node.notif_remove(fp, pc_notif_key(id));
            }
        }
    }
}

/// Убрать пересланные уведомления ПК с устройств (все или одного).
fn clear_forwarded(app: &App, only: Option<&str>) {
    let mut targets = std::collections::BTreeSet::new();
    {
        let mut d = app.d.lock().unwrap();
        d.forwarded.retain(|_, fps| {
            fps.retain(|fp| {
                let hit = only.is_none_or(|o| o == fp);
                if hit {
                    targets.insert(fp.clone());
                }
                !hit
            });
            !fps.is_empty()
        });
    }
    for fp in targets {
        app.node.notif_sync(fp, vec![]);
    }
}

/// Настройки рабочего стола (то, что не относится к ядру): ~/.config/mostik/desktop.json.
fn desktop_path() -> PathBuf {
    PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(".config/mostik/desktop.json")
}

fn load_desktop_set(key: &str) -> std::collections::BTreeSet<String> {
    std::fs::read(desktop_path())
        .ok()
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
        .and_then(|v| v[key].as_array().map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect()))
        .unwrap_or_default()
}

/// Открытые устройствам папки ПК. По умолчанию — домашняя (доступ всё равно выключен у каждого устройства).
fn load_shared_folders(home: &Path) -> Vec<mostik_core::SharedFolder> {
    std::fs::read(desktop_path())
        .ok()
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
        .and_then(|v| serde_json::from_value(v["shared_folders"].clone()).ok())
        .unwrap_or_else(|| vec![mostik_core::SharedFolder { name: "Домашняя папка".into(), path: home.to_string_lossy().into() }])
}

fn save_desktop(d: &Desk) -> bool {
    let v = json!({ "handoff_off": d.handoff_off, "pc_notif_off": d.pc_notif_off, "edges": d.edges, "edge_input":d.edge_input, "edge_accept": d.edge_accept, "shared_folders": d.shared_folders });
    let tmp = desktop_path().with_extension("tmp");
    std::fs::write(&tmp, v.to_string()).and_then(|_| std::fs::rename(&tmp, desktop_path())).is_ok()
}

fn place(edges: &mut HashMap<String, String>, id: String, edge: String) {
    let old = edges.iter().find(|(_, v)| **v == id).map(|(k, _)| k.clone());
    edges.retain(|_, v| *v != id);
    if !edge.is_empty() {
        if let (Some(displaced), Some(prev)) = (edges.insert(edge, id), old) {
            edges.insert(prev, displaced);
        }
    }
}

fn load_edges(state: &StateInfo) -> HashMap<String, String> {
    let value = std::fs::read(desktop_path()).ok().and_then(|b| serde_json::from_slice::<Value>(&b).ok()).unwrap_or_default();
    let mut edges = HashMap::new();
    for edge in ["left", "right", "top", "bottom"] {
        if let Some(id) = value["edges"][edge].as_str().filter(|id| state.devices.iter().any(|x| x.paired && x.id == *id)) {
            place(&mut edges, id.into(), edge.into());
        }
    }
    edges
}

#[test]
fn layout_moves_swaps_and_detaches() {
    let mut edges = HashMap::new();
    place(&mut edges, "tablet".into(), "left".into());
    place(&mut edges, "phone".into(), "right".into());
    place(&mut edges, "phone".into(), "left".into());
    assert_eq!(edges["right"], "tablet");
    assert_eq!(edges["left"], "phone");
    place(&mut edges, "phone".into(), "".into());
    assert_eq!(edges.len(), 1);
    place(&mut edges, "tablet".into(), "top".into());
    assert_eq!(edges.len(), 1);
    assert_eq!(edges["top"], "tablet");
}
