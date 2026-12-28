//! Один QUIC endpoint на устройство. У каждой доверенной пары своё состояние и очередь.
use anyhow::{bail, ensure, Context, Result};
use log::{info, warn};
use quinn::{Connection, Endpoint, RecvStream, SendStream};
use rustls::pki_types::CertificateDer;
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, HashSet},
    fs,
    net::{Ipv4Addr, SocketAddr},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, AtomicU64, AtomicU8, Ordering},
        Arc, Mutex, RwLock,
    },
    time::Duration,
};
use tokio::{
    net::UdpSocket,
    runtime::{Handle, Runtime},
    sync::{mpsc, oneshot, Notify, Semaphore},
    time::timeout,
};

use crate::{
    api::*,
    files::{self, FileState},
    ident::{self, Identity},
    msg::{self, Msg, WireNotif},
    tls,
};
pub const PORT: u16 = 47820;
pub const DISCO_PORT: u16 = 47821;
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Role {
    Server,
    Client,
}

#[derive(Clone, Serialize, Deserialize, Default)]
struct Record {
    fp: String,
    name: String,
    addr: Option<String>,
    #[serde(default)]
    model: String,
    #[serde(default)]
    folder: String,
    #[serde(default)]
    dial: bool,
    #[serde(default)]
    favorite: bool,
    /// Автобуфер: всё, что копируется здесь, сразу уходит этому устройству.
    #[serde(default)]
    autoclip: bool,
    /// Доступ этого устройства к моим файлам (fs::OFF/READ/WRITE).
    #[serde(default)]
    files: u8,
}
#[derive(Default, Serialize, Deserialize)]
struct Book {
    records: BTreeMap<String, Record>,
    root: Option<String>,
}
impl Book {
    fn load(cfg: &Config, role: Role) -> Result<Self> {
        let path = Path::new(&cfg.data_dir).join("paired.json");
        if !path.try_exists()? {
            return Ok(Self::default());
        }
        let data = fs::read(path)?;
        if let Ok(book) = serde_json::from_slice::<Book>(&data) {
            ensure!(
                book.records.iter().all(|(k, r)| k == &r.fp && valid_id(k)),
                "Повреждён список устройств"
            );
            return Ok(book);
        }
        let mut old: Record = serde_json::from_slice(&data)?;
        ensure!(valid_id(&old.fp), "Повреждён отпечаток");
        old.dial = role == Role::Client;
        if let Some(ip) = &old.addr {
            if ip.parse::<Ipv4Addr>().is_ok() {
                old.addr = Some(format!("{ip}:{PORT}"));
            }
        }
        Ok(Self {
            records: BTreeMap::from([(old.fp.clone(), old)]),
            root: None,
        })
    }
    fn save(&self, cfg: &Config) -> Result<()> {
        use std::{io::Write, os::unix::fs::OpenOptionsExt};
        let dir = Path::new(&cfg.data_dir);
        let tmp = dir.join("paired.json.new");
        let mut f = fs::OpenOptions::new()
            .create(true)
            .truncate(true)
            .write(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&tmp)?;
        f.write_all(&serde_json::to_vec(self)?)?;
        f.sync_all()?;
        fs::rename(tmp, dir.join("paired.json"))?;
        Ok(())
    }
    fn root(&self, cfg: &Config) -> String {
        self.root
            .clone()
            .unwrap_or_else(|| cfg.download_dir.clone())
    }
    fn folder(&self, cfg: &Config, r: &Record) -> PathBuf {
        let root = if r.folder.is_empty() {
            self.root(cfg)
        } else {
            r.folder.clone()
        };
        Path::new(&root).join(format!("{} · {}", files::sanitize(&r.name), &r.fp[..10]))
    }
}
impl Node {
    /// Соседям с mostik/13, которых пропускает `to`.
    fn to_phone_peers(&self, m: Msg, to: impl Fn(&str) -> bool) -> u32 {
        let links: Vec<_> = self.h.registry.lock().unwrap().links.values().cloned().collect();
        links
            .iter()
            .filter(|l| to(&l.fp))
            .filter(|l| l.st.lock().unwrap().peer.as_ref().is_some_and(|p| p.phone) && l.send(m.clone()))
            .count() as u32
    }
}
/// Состояние телефона для новых соседей (mostik/13).
#[derive(Default)]
struct PhoneState {
    /// Что играет, когда отправлено и кому можно.
    media: Option<(Msg, std::time::Instant, std::collections::HashSet<String>)>,
    /// Идущий звонок и кому можно о нём знать.
    call: Option<(Msg, std::collections::HashSet<String>)>,
    /// «Не беспокоить» и с кем он синхронизируется.
    dnd: Option<(bool, std::collections::HashSet<String>)>,
}
fn valid_id(id: &str) -> bool {
    id.len() == 64 && id.bytes().all(|c| c.is_ascii_hexdigit())
}
fn label(name: &str) -> String {
    name.chars()
        .filter(|c| !c.is_control() && !matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}'))
        .take(64)
        .collect::<String>()
        .trim()
        .to_owned()
}
pub(crate) struct Peer {
    pub conn_id: u64,
    shelf: bool,
    edge: bool,
    /// Сосед понимает запросы к файлам (протокол mostik/8).
    pub files: bool,
    /// Сосед понимает «Продолжить здесь» (протокол mostik/9).
    pub cont: bool,
    /// Сосед играет звук ПК (протокол mostik/10).
    pub audio: bool,
    /// Сосед сканирует по просьбе (протокол mostik/11).
    pub scan: bool,
    /// Сосед сообщает, работают ли за ним (протокол mostik/12).
    pub presence: bool,
    /// Сосед понимает музыку, звонки и «Не беспокоить» (протокол mostik/13).
    pub phone: bool,
    /// Сосед умеет показать свой экран (протокол mostik/14).
    pub screen: bool,
    /// Сосед шлёт звук вместе со своим экраном (протокол mostik/15).
    pub sound: bool,
    /// Сосед меняет качество показа и поворачивает экран (протокол mostik/16).
    pub view: bool,
    /// Сосед разблокируется с компьютера и считает показанные кадры (протокол mostik/17).
    pub lock: bool,
    /// За соседом сейчас работают.
    active: bool,
    /// Доступ к файлам соседа, который он дал нам.
    pub remote_files: u8,
    pub conn: Connection,
    pub tx: mpsc::Sender<Msg>,
    battery: i32,
    charging: bool,
}
#[derive(Default)]
pub(crate) struct St {
    pub peer: Option<Peer>,
    pub files: FileState,
    pub desk: crate::desk::DeskState,
    pub audio: crate::audio::AudioState,
    pub revoked: bool,
}
pub(crate) struct Inner {
    pub fp: String,
    pub outbox: PathBuf,
    pub dir: RwLock<PathBuf>,
    /// Корень альбомов умных папок для этого отправителя (если задан в Config).
    pub albums: Option<PathBuf>,
    /// Доступ соседа к моим файлам и открытая папка (общая для всех пар).
    pub share: AtomicU8,
    pub share_root: Arc<RwLock<crate::fs::Roots>>,
    /// Разовые доступы «Продолжить»: токен → файл, когда выдан.
    grants: Mutex<Vec<(String, PathBuf, std::time::Instant)>>,
    pub st: Mutex<St>,
    events: Arc<dyn Events>,
    ids: Arc<AtomicU64>,
    pub handle: Handle,
    pub file_sem: Arc<Semaphore>,
    pub receive_sem: Arc<Semaphore>,
    icons: PathBuf,
}
impl Inner {
    fn new(h: &Hub, r: &Record, dir: PathBuf) -> Arc<Self> {
        let albums = h.cfg.album_dir.as_ref().and_then(|a| dir.file_name().map(|n| Path::new(a).join(n)));
        Arc::new(Self {
            fp: r.fp.clone(),
            outbox: Path::new(&h.cfg.data_dir).join("outbox").join(&r.fp),
            albums,
            share: AtomicU8::new(r.files.min(crate::fs::WRITE)),
            share_root: h.share_root.clone(),
            grants: Mutex::default(),
            dir: RwLock::new(dir),
            st: Mutex::default(),
            events: h.events.clone(),
            ids: h.ids.clone(),
            handle: h.handle.clone(),
            file_sem: h.send_slots.clone(),
            receive_sem: h.receive_slots.clone(),
            icons: Path::new(&h.cfg.cache_dir).join("icons").join(&r.fp),
        })
    }
    pub fn next_id(&self) -> u64 {
        self.ids.fetch_add(1, Ordering::Relaxed)
    }
    pub fn emit(&self, e: Event) {
        self.events.on_event(self.fp.clone(), e)
    }
    pub fn send(&self, m: Msg) -> bool {
        self.st
            .lock()
            .unwrap()
            .peer
            .as_ref()
            .is_some_and(|p| p.tx.try_send(m).is_ok())
    }
    /// Файл разового доступа «Продолжить» (живёт 12 часов).
    pub fn granted(&self, token: &str) -> Option<PathBuf> {
        let g = self.grants.lock().unwrap();
        g.iter().find(|(t, _, at)| t == token && at.elapsed().as_secs() < 12 * 3600).map(|(_, p, _)| p.clone())
    }
    /// Токен разового доступа к файлу для этого соседа (тот же файл — тот же токен).
    fn grant(&self, path: &Path) -> String {
        let mut g = self.grants.lock().unwrap();
        g.retain(|(_, _, at)| at.elapsed().as_secs() < 12 * 3600);
        if let Some((t, _, at)) = g.iter_mut().find(|(_, p, _)| p == path) {
            *at = std::time::Instant::now();
            return t.clone();
        }
        let mut raw = [0u8; 16];
        let _ = getrandom::fill(&mut raw);
        let token = blake3::hash(&raw).to_hex()[..32].to_string();
        if g.len() >= 16 {
            g.remove(0);
        }
        g.push((token.clone(), path.to_path_buf(), std::time::Instant::now()));
        token
    }
    /// Сообщить соседу, какой доступ к моим файлам у него сейчас есть.
    pub fn offer_files(&self) {
        let mode = if !self.share_root.read().unwrap().is_empty() { self.share.load(Ordering::Acquire) } else { crate::fs::OFF };
        let st = self.st.lock().unwrap();
        if let Some(p) = st.peer.as_ref().filter(|p| p.files) {
            let _ = p.tx.try_send(Msg::FilesOffer { mode });
        }
    }
    pub fn send_on(&self, cid: u64, m: Msg) -> bool {
        self.st
            .lock()
            .unwrap()
            .peer
            .as_ref()
            .is_some_and(|p| p.conn_id == cid && p.tx.try_send(m).is_ok())
    }
    fn icon_path(&self, id: &str) -> PathBuf {
        self.icons
            .join(format!("{}.png", blake3::hash(id.as_bytes()).to_hex()))
    }
}
struct Pending {
    token: String,
    code: String,
    name: String,
    fp: String,
    reply: Option<oneshot::Sender<bool>>,
}
#[derive(Default)]
struct Registry {
    book: Book,
    links: BTreeMap<String, Arc<Inner>>,
    found: BTreeMap<String, Device>,
    pending: Option<Pending>,
    connecting: HashSet<String>,
    searching: bool,
}
struct Hub {
    shelf: Mutex<crate::shelf::Shelf>,
    /// Хеш последнего текста буфера, пришедшего от соседа или ушедшего соседям (защита от эха).
    clip_seen: Mutex<u64>,
    cfg: Config,
    id: Identity,
    events: Arc<dyn Events>,
    handle: Handle,
    ep: Endpoint,
    registry: Mutex<Registry>,
    ids: Arc<AtomicU64>,
    send_slots: Arc<Semaphore>,
    receive_slots: Arc<Semaphore>,
    /// Папка, которую это устройство открывает соседям (на Android — память устройства).
    share_root: Arc<RwLock<crate::fs::Roots>>,
    /// Открытые на чтение файлы соседей (Android: файл по сети без копирования).
    opened: Mutex<std::collections::HashMap<u64, crate::fs::Open>>,
    kick: Notify,
    stop: AtomicBool,
    scan: AtomicBool,
    /// Работают ли сейчас за этим устройством (сообщаем соседям mostik/12).
    active: AtomicBool,
    /// Последние «что играет», звонок и «Не беспокоить» этого устройства: новый сосед получает их сразу (mostik/13).
    phone_state: Mutex<PhoneState>,
    shutdown: Notify,
}
impl Hub {
    /// Сохранить картинку буфера в каталог истории (имя — хеш содержимого, повтор не дублирует файл).
    fn save_clip_image(&self, mime: &str, data: &[u8]) -> Result<PathBuf> {
        let ext = image_ext(mime).context("неподдерживаемый тип картинки")?;
        ensure!(!data.is_empty() && data.len() <= msg::MAX_IMAGE, "картинка слишком большая");
        ensure!(image_ext(sniff_image(data)) == Some(ext), "содержимое не совпадает с типом");
        let dir = self.shelf.lock().unwrap().images_dir();
        fs::create_dir_all(&dir)?;
        let path = dir.join(format!("{}.{ext}", &blake3::hash(data).to_hex()[..32]));
        if !path.exists() {
            let tmp = path.with_extension("tmp");
            fs::write(&tmp, data)?;
            fs::rename(&tmp, &path)?;
        }
        Ok(path)
    }
    fn remember_image(&self, peer: &str, path: &Path, size: usize, incoming: bool) {
        let text = if size < 1 << 20 {
            format!("Изображение · {} КБ", size.div_ceil(1024))
        } else {
            format!("Изображение · {:.1} МБ", size as f64 / 1_048_576.0)
        };
        let saved = self
            .shelf
            .lock()
            .unwrap()
            .add(peer, "image", &text, &path.to_string_lossy(), incoming, None)
            .unwrap_or(false);
        if saved {
            self.changed()
        }
    }
    fn changed(&self) {
        self.events.on_event(String::new(), Event::ShelfChanged)
    }
    fn flush_notes(&self, l: &Inner) {
        let tx = {
            let st = l.st.lock().unwrap();
            let Some(p) = st.peer.as_ref().filter(|p| p.shelf) else {
                return;
            };
            p.tx.clone()
        };
        let mut shelf = self.shelf.lock().unwrap();
        if shelf.prune().is_err() {
            return;
        }
        for i in shelf
            .items
            .iter()
            .rev()
            .filter(|i| i.peer == l.fp && i.pending)
        {
            if tx
                .try_send(Msg::Note {
                    id: i.id.clone(),
                    text: i.text.clone(),
                })
                .is_err()
            {
                break;
            }
        }
    }
    fn state(&self) -> StateInfo {
        let g = self.registry.lock().unwrap();
        let mut s = StateInfo {
            download_dir: g.book.root(&self.cfg),
            searching: g.searching,
            ..Default::default()
        };
        for (fp, r) in &g.book.records {
            let st = g.links[fp].st.lock().unwrap();
            let p = st.peer.as_ref();
            s.devices.push(Device {
                id: fp.clone(),
                name: r.name.clone(),
                model: r.model.clone(),
                addr: p
                    .map(|p| p.conn.remote_address().ip().to_string())
                    .unwrap_or_default(),
                connected: p.is_some(),
                paired: true,
                favorite: r.favorite,
                autoclip: r.autoclip,
                files: r.files,
                remote_files: p.filter(|p| p.files).map_or(0, |p| p.remote_files),
                audio: p.is_some_and(|p| p.audio),
                scan: p.is_some_and(|p| p.scan),
                presence: p.is_some_and(|p| p.presence),
                screen: p.is_some_and(|p| p.screen),
                screen_sound: p.is_some_and(|p| p.sound),
                screen_view: p.is_some_and(|p| p.view),
                screen_lock: p.is_some_and(|p| p.lock),
                active: p.is_some_and(|p| p.active),
                shelf: p.is_some_and(|p| p.shelf),
                battery: p.map_or(-1, |p| p.battery),
                charging: p.is_some_and(|p| p.charging),
                rtt_ms: p.map_or(0, |p| p.conn.rtt().as_millis() as u32),
                folder: g.book.folder(&self.cfg, r).to_string_lossy().into_owned(),
            });
        }
        s.devices.extend(
            g.found
                .values()
                .filter(|d| !g.links.contains_key(&d.id))
                .cloned(),
        );
        s.devices
            .sort_by_key(|d| (!d.favorite, !d.connected, !d.paired, d.name.to_lowercase()));
        if let Some(p) = &g.pending {
            s.pairing_code = Some(p.code.clone());
            s.pairing_name = Some(p.name.clone());
            s.request_id = Some(p.token.clone());
        }
        s
    }
    fn emit(&self) {
        self.events.on_event(
            String::new(),
            Event::State {
                state: self.state(),
            },
        );
    }
    fn error(&self, msg: impl ToString) {
        self.events.on_event(
            String::new(),
            Event::Error {
                message: msg.to_string(),
            },
        )
    }
    fn link(&self, fp: &str) -> Option<Arc<Inner>> {
        self.registry.lock().unwrap().links.get(fp).cloned()
    }
    fn forget(&self, fp: &str, remote: Option<u64>) -> Result<()> {
        let mut g = self.registry.lock().unwrap();
        let link = g.links.get(fp).context("Устройство не найдено")?.clone();
        let mut st = link.st.lock().unwrap();
        if remote.is_some_and(|id| !st.peer.as_ref().is_some_and(|p| p.conn_id == id)) {
            return Ok(());
        }
        let old = g.book.records.remove(fp).unwrap();
        if let Err(e) = g.book.save(&self.cfg) {
            g.book.records.insert(fp.into(), old);
            return Err(e);
        }
        g.links.remove(fp);
        let _ = self.shelf.lock().unwrap().edit("forget", fp);
        g.found.remove(fp);
        if g.pending.as_ref().is_some_and(|p| p.fp == fp) {
            g.pending = None;
        }
        st.revoked = true;
        let jobs = st.files.cancel();
        files::purge(&link);
        let peer = st.peer.take();
        drop(st);
        drop(g);
        if let Some(p) = peer {
            if remote.is_none() {
                let _ = p.tx.try_send(Msg::Unpair);
            }
            self.handle.spawn(async move {
                tokio::time::sleep(Duration::from_millis(200)).await;
                p.conn.close(0u32.into(), b"unpair");
            });
        }
        self.changed();
        for (id, name) in jobs {
            link.emit(Event::FileDone {
                id,
                name,
                path: None,
                ok: false,
                incoming: false,
                error: Some("Устройство отвязано".into()),
            });
        }
        self.emit();
        Ok(())
    }
}
#[cfg_attr(feature = "ffi", derive(uniffi::Object))]
pub struct Node {
    h: Arc<Hub>,
    rt: Mutex<Option<Runtime>>,
}
impl Node {
    /// Рантайм узла (для служб рядом с ним, например WebDAV-шлюза).
    pub fn runtime_handle(&self) -> Handle {
        self.h.handle.clone()
    }
    fn remote_or_fail(&self, fp: &str) -> Result<crate::fs::Remote, CoreError> {
        self.remote_files(fp).ok_or(CoreError::Failed("Устройство не найдено".into()))
    }
    /// Файлы сопряжённого устройства (для WebDAV-шлюза и тестов).
    pub fn remote_files(&self, fp: &str) -> Option<crate::fs::Remote> {
        self.h.link(fp).map(|l| crate::fs::Remote { l })
    }
    /// Сопряжённые устройства, открывшие мне файлы: (отпечаток, имя).
    pub fn file_peers(&self) -> Vec<(String, String)> {
        self.h.state().devices.into_iter().filter(|d| d.paired && d.remote_files > 0).map(|d| (d.id, d.name)).collect()
    }
    pub fn start(
        role: Role,
        cfg: Config,
        events: Arc<dyn Events>,
        handle: Option<Handle>,
    ) -> Result<Arc<Self>> {
        let (rt, handle) = match handle {
            Some(h) => (None, h),
            None => {
                let rt = tokio::runtime::Builder::new_multi_thread()
                    .worker_threads(2)
                    .thread_name("mostik")
                    .enable_all()
                    .build()?;
                let h = rt.handle().clone();
                (Some(rt), h)
            }
        };
        let _guard = handle.enter();
        let id = Identity::load_or_create(Path::new(&cfg.data_dir), &cfg.name)?;
        let book = Book::load(&cfg, role)?;
        let addr = match &cfg.fixed_addr {
            Some(a) => a.parse()?,
            None => SocketAddr::from((Ipv4Addr::UNSPECIFIED, PORT)),
        };
        let ep = Endpoint::server(tls::server_config(&id)?, addr)
            .with_context(|| format!("Не удалось занять UDP {addr}"))?;
        let disco = if cfg.fixed_addr.is_none() {
            let sock = std::net::UdpSocket::bind((Ipv4Addr::UNSPECIFIED, DISCO_PORT))
                .context("Не удалось занять UDP 47821")?;
            sock.set_nonblocking(true)?;
            Some(UdpSocket::from_std(sock)?)
        } else {
            None
        };
        let h = Arc::new(Hub {
            shelf: Mutex::new(crate::shelf::Shelf::load(&cfg.data_dir)?),
            clip_seen: Mutex::new(0),
            cfg,
            id,
            events,
            handle: handle.clone(),
            ep,
            registry: Mutex::default(),
            ids: Arc::new(AtomicU64::new(1)),
            send_slots: Arc::new(Semaphore::new(4)),
            receive_slots: Arc::new(Semaphore::new(4)),
            share_root: Arc::default(),
            opened: Mutex::default(),
            kick: Notify::new(),
            stop: AtomicBool::new(false),
            scan: AtomicBool::new(true),
            active: AtomicBool::new(false),
            phone_state: Mutex::default(),
            shutdown: Notify::new(),
        });
        {
            let mut g = h.registry.lock().unwrap();
            for (fp, r) in &book.records {
                g.links
                    .insert(fp.clone(), Inner::new(&h, r, book.folder(&h.cfg, r)));
            }
            g.book = book;
        }
        let links: Vec<_> = h.registry.lock().unwrap().links.values().cloned().collect();
        for link in links {
            files::restore(&link);
        }
        handle.spawn(accept(h.clone()));
        if let Some(sock) = disco {
            handle.spawn(responder(h.clone(), sock));
        }
        handle.spawn(reconnect(h.clone()));
        let weak = Arc::downgrade(&h);
        handle.spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_secs(60)).await;
                let Some(h) = weak.upgrade() else { break };
                if h.stop.load(Ordering::Acquire) {
                    break;
                }
                let (changed, pending) = {
                    let mut s = h.shelf.lock().unwrap();
                    (
                        s.prune().unwrap_or(false),
                        s.items
                            .iter()
                            .filter(|i| i.pending)
                            .map(|i| i.peer.clone())
                            .collect::<HashSet<_>>(),
                    )
                };
                if changed {
                    h.changed()
                }
                for fp in pending {
                    if let Some(l) = h.link(&fp) {
                        h.flush_notes(&l)
                    }
                }
            }
        });
        Ok(Arc::new(Self {
            h,
            rt: Mutex::new(rt),
        }))
    }
    /// Устройства на связи с включённым автобуфером.
    fn autoclip_targets(&self) -> Vec<String> {
        let g = self.h.registry.lock().unwrap();
        g.book
            .records
            .values()
            .filter(|r| r.autoclip)
            .filter(|r| g.links.get(&r.fp).is_some_and(|l| l.st.lock().unwrap().peer.is_some()))
            .map(|r| r.fp.clone())
            .collect()
    }
    fn send_image_to(&self, targets: Vec<String>, mime: String, data: Vec<u8>) -> u32 {
        // Проверка типа по содержимому — до отправки: соседу уходит только настоящая картинка.
        let Ok(path) = self.h.save_clip_image(&mime, &data) else {
            return 0;
        };
        let path = Some(path);
        let mut n = 0;
        for fp in targets {
            if self.send(&fp, Msg::ClipImage { mime: mime.clone(), data: data.clone() }) {
                n += 1;
                if let Some(p) = &path {
                    self.h.remember_image(&fp, p, data.len(), false);
                }
            }
        }
        n
    }
    pub fn local_addr(&self) -> Result<SocketAddr> {
        Ok(self.h.ep.local_addr()?)
    }
    pub fn fingerprint(&self) -> String {
        self.h.id.fp.clone()
    }
    pub fn connect_to(&self, fp: String, name: String, addr: SocketAddr) -> bool {
        dial(&self.h, fp, name, addr, true)
    }
    fn send(&self, fp: &str, m: Msg) -> bool {
        self.h.link(fp).is_some_and(|l| l.send(m))
    }
    /// Просьба к открытому здесь экрану устройства (mostik/16).
    fn screen_view(&self, fp: &str, m: Msg) -> bool {
        let Some(l) = self.h.link(fp) else { return false };
        let can = {
            let st = l.st.lock().unwrap();
            st.desk.sink.is_some() && st.peer.as_ref().is_some_and(|p| p.view)
        };
        can && l.send(m)
    }
}
#[cfg_attr(feature = "ffi", uniffi::export)]
impl Node {
    #[cfg_attr(feature = "ffi", uniffi::constructor)]
    pub fn client(cfg: Config, events: Arc<dyn Events>) -> Result<Arc<Node>, CoreError> {
        #[cfg(target_os = "android")]
        android_logger::init_once(
            android_logger::Config::default()
                .with_max_level(log::LevelFilter::Info)
                .with_tag("MostikCore"),
        );
        Ok(Self::start(Role::Client, cfg, events, None)?)
    }
    pub fn local_id(&self) -> String { self.fingerprint() }
    pub fn state(&self) -> StateInfo {
        self.h.state()
    }
    /// Прислать состояние сейчас (свежая задержка), без поиска в сети.
    pub fn emit_state(&self) {
        self.h.emit();
    }
    pub fn refresh(&self) {
        // Проверяем текущий путь без разрыва здоровых сессий и активных передач.
        for link in self.h.registry.lock().unwrap().links.values() {
            let st = link.st.lock().unwrap();
            let Some(peer) = &st.peer else { continue };
            let conn = peer.conn.clone();
            let count = conn.stats().udp_rx.datagrams;
            if conn
                .send_datagram(bytes::Bytes::from_static(b"check"))
                .is_ok()
            {
                self.h.handle.spawn(async move {
                    tokio::time::sleep(Duration::from_secs(4)).await;
                    if conn.stats().udp_rx.datagrams == count {
                        conn.close(0u32.into(), b"stale path");
                    }
                });
            }
        }
        self.h.scan.store(true, Ordering::Release);
        self.h.kick.notify_one();
    }
    pub fn network_changed(&self) {
        self.refresh()
    }
    pub fn wake(&self) {
        if self
            .state()
            .devices
            .iter()
            .any(|d| d.paired && !d.connected)
        {
            self.h.kick.notify_one();
        }
    }
    pub fn pair_request(&self, fp: String) -> bool {
        let d = self.h.registry.lock().unwrap().found.get(&fp).cloned();
        d.is_some_and(|d| d.addr.parse().is_ok_and(|a| self.connect_to(fp, d.name, a)))
    }
    pub fn pair_respond(&self, token: String, accept: bool) -> bool {
        let mut g = self.h.registry.lock().unwrap();
        g.pending
            .as_mut()
            .filter(|p| p.token == token)
            .and_then(|p| p.reply.take())
            .is_some_and(|tx| tx.send(accept).is_ok())
    }
    pub fn unpair(&self, fp: String) -> bool {
        match self.h.forget(&fp, None) {
            Ok(()) => true,
            Err(e) => {
                self.h.error(e);
                false
            }
        }
    }
    pub fn set_folder(&self, fp: String, path: String) -> bool {
        if !path.is_empty()
            && (!Path::new(&path).is_absolute() || fs::create_dir_all(&path).is_err())
        {
            return false;
        }
        let mut g = self.h.registry.lock().unwrap();
        let old = g.book.root.clone();
        let prev = if fp.is_empty() {
            g.book.root = (!path.is_empty()).then_some(path);
            None
        } else if let Some(r) = g.book.records.get_mut(&fp) {
            Some(std::mem::replace(&mut r.folder, path))
        } else {
            return false;
        };
        if g.book.save(&self.h.cfg).is_err() {
            g.book.root = old;
            if let Some(p) = prev {
                g.book.records.get_mut(&fp).unwrap().folder = p;
            }
            return false;
        }
        for (id, r) in &g.book.records {
            *g.links[id].dir.write().unwrap() = g.book.folder(&self.h.cfg, r);
        }
        drop(g);
        self.h.emit();
        true
    }
    pub fn set_favorite(&self, fp: String, value: bool) -> bool {
        let mut g = self.h.registry.lock().unwrap();
        let Some(r) = g.book.records.get_mut(&fp) else {
            return false;
        };
        let old = r.favorite;
        r.favorite = value;
        if g.book.save(&self.h.cfg).is_err() {
            g.book.records.get_mut(&fp).unwrap().favorite = old;
            return false;
        }
        drop(g);
        self.h.emit();
        true
    }
    /// Предложить соседям продолжить открытое здесь: kind 1 — PDF (position — страница с 0),
    /// 2 — видео, 3 — звук (мс); 0 — снять предложение. Каждый сосед получает разовый доступ
    /// только к этому файлу. Возвращает число адресатов.
    pub fn continue_offer(&self, kind: u8, path: String, title: String, position: u64, playing: bool) -> u32 {
        let file = PathBuf::from(&path);
        let meta = fs::metadata(&file).ok().filter(|m| m.is_file());
        if kind > 3 || (kind != 0 && meta.is_none()) {
            return 0;
        }
        let name = file.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        let links: Vec<_> = self.h.registry.lock().unwrap().links.values().cloned().collect();
        links
            .into_iter()
            .filter(|l| l.st.lock().unwrap().peer.as_ref().is_some_and(|p| p.cont))
            .filter(|l| {
                let token = if kind == 0 { String::new() } else { l.grant(&file) };
                l.send(Msg::Continue {
                    kind,
                    title: title.chars().take(200).collect(),
                    name: name.clone(),
                    token,
                    size: meta.as_ref().map_or(0, |m| m.len()),
                    position,
                    playing,
                })
            })
            .count() as u32
    }
    /// Вернуть соседу его файл с новой позиции (кнопка «На ПК»).
    pub fn continue_back(&self, fp: String, kind: u8, token: String, position: u64, playing: bool) -> bool {
        self.h.link(&fp).is_some_and(|l| {
            l.st.lock().unwrap().peer.as_ref().is_some_and(|p| p.cont)
                && l.send(Msg::Continue { kind, title: String::new(), name: String::new(), token, size: 0, position, playing })
        })
    }
    /// Сообщить соседу, что его предложение открыто здесь (он может поставить видео на паузу).
    pub fn continue_taken(&self, fp: String, token: String) -> bool {
        self.h.link(&fp).is_some_and(|l| l.send(Msg::ContinueTaken { token }))
    }
    /// Доступ устройства к моим файлам: 0 — нет, 1 — просмотр, 2 — просмотр и изменение.
    pub fn set_file_share(&self, fp: String, mode: u8) -> bool {
        let mode = mode.min(crate::fs::WRITE);
        let mut g = self.h.registry.lock().unwrap();
        let Some(r) = g.book.records.get_mut(&fp) else {
            return false;
        };
        let old = r.files;
        r.files = mode;
        if g.book.save(&self.h.cfg).is_err() {
            g.book.records.get_mut(&fp).unwrap().files = old;
            return false;
        }
        let link = g.links.get(&fp).cloned();
        drop(g);
        if let Some(l) = link {
            l.share.store(mode, Ordering::Release);
            l.offer_files();
        }
        self.h.emit();
        true
    }
    /// Папка, которую это устройство открывает соседям ("" — ничего не открывать).
    /// На Android — общая память после разрешения «Доступ ко всем файлам».
    pub fn set_share_root(&self, path: String) {
        let folders = if path.is_empty() { vec![] } else { vec![SharedFolder { name: String::new(), path }] };
        self.set_shared_folders(folders);
    }
    /// Несколько открытых папок (ПК: «Домашняя», диски). Сосед видит их списком по именам.
    pub fn set_shared_folders(&self, folders: Vec<SharedFolder>) {
        let mut roots: crate::fs::Roots = Vec::new();
        for f in folders {
            let path = PathBuf::from(&f.path);
            if !path.is_dir() || roots.iter().any(|(_, p)| *p == path) {
                continue;
            }
            let base = Some(f.name.trim().replace('/', "∕"))
                .filter(|n| !n.is_empty() && n != "." && n != "..")
                .or_else(|| path.file_name().map(|n| n.to_string_lossy().into_owned()))
                .unwrap_or_else(|| "Корень".into());
            let mut name = base.clone();
            let mut k = 2;
            while roots.iter().any(|(n, _)| *n == name) {
                name = format!("{base} ({k})");
                k += 1;
            }
            roots.push((name, path));
        }
        *self.h.share_root.write().unwrap() = roots;
        let links: Vec<_> = self.h.registry.lock().unwrap().links.values().cloned().collect();
        for l in links {
            l.offer_files();
        }
        self.h.emit();
    }
    pub fn set_autoclip(&self, fp: String, value: bool) -> bool {
        let mut g = self.h.registry.lock().unwrap();
        let Some(r) = g.book.records.get_mut(&fp) else {
            return false;
        };
        let old = r.autoclip;
        r.autoclip = value;
        if g.book.save(&self.h.cfg).is_err() {
            g.book.records.get_mut(&fp).unwrap().autoclip = old;
            return false;
        }
        drop(g);
        self.h.emit();
        true
    }
    /// Автобуфер: локальный буфер изменился. Рассылает текст всем подключённым устройствам
    /// с включённым автобуфером. Пропускает пустое, огромное, похожее на пароли и коды,
    /// а также то, что само только что пришло от соседа. Возвращает число адресатов.
    pub fn clip_changed(&self, text: String) -> u32 {
        if text.trim().is_empty() || text.len() > 1 << 20 || crate::shelf::sensitive(&text) {
            return 0;
        }
        let h = clip_hash(&text);
        if *self.h.clip_seen.lock().unwrap() == h {
            return 0;
        }
        // «Уже видели» отмечаем, только если есть кому отправить: иначе после включения
        // автобуфера тот же текст не ушёл бы.
        let targets = self.autoclip_targets();
        if targets.is_empty() {
            return 0;
        }
        *self.h.clip_seen.lock().unwrap() = h;
        let sent: Vec<String> = targets.into_iter().filter(|fp| self.send(fp, Msg::clip(text.clone()))).collect();
        for fp in &sent {
            self.remember_item(fp.clone(), text.clone(), String::new(), false);
        }
        sent.len() as u32
    }
    /// Автобуфер для картинок: как clip_changed, но для PNG/JPEG/WebP/GIF до 12 МБ.
    pub fn clip_image_changed(&self, mime: String, data: Vec<u8>) -> u32 {
        if image_ext(&mime).is_none() || data.is_empty() || data.len() > msg::MAX_IMAGE {
            return 0;
        }
        let hash = clip_hash(&data);
        if *self.h.clip_seen.lock().unwrap() == hash {
            return 0;
        }
        let targets = self.autoclip_targets();
        if targets.is_empty() {
            return 0;
        }
        *self.h.clip_seen.lock().unwrap() = hash;
        self.send_image_to(targets, mime, data)
    }
    /// Отправить картинку из буфера одному устройству (кнопка «Буфер →»).
    pub fn send_clip_image(&self, fp: String, mime: String, data: Vec<u8>) -> bool {
        if image_ext(&mime).is_none() || data.is_empty() || data.len() > msg::MAX_IMAGE {
            return false;
        }
        *self.h.clip_seen.lock().unwrap() = clip_hash(&data);
        self.send_image_to(vec![fp], mime, data) == 1
    }
    /// Путь к картинке истории буфера для копирования обратно (проверяет, что она внутри каталога истории).
    pub fn clip_image_path(&self, path: String) -> Option<String> {
        let dir = self.h.shelf.lock().unwrap().images_dir();
        let p = Path::new(&path);
        (p.parent() == Some(dir.as_path()) && p.is_file()).then_some(path)
    }
    pub fn shelf_json(&self) -> String {
        let mut s = self.h.shelf.lock().unwrap();
        let _ = s.prune();
        serde_json::json!({"history":s.history,"items":s.items}).to_string()
    }
    pub fn edit_shelf(&self, op: String, id: String) -> bool {
        if !matches!(
            op.as_str(),
            "pin" | "remove" | "clear" | "history-on" | "history-off" | "clear-history"
        ) {
            return false;
        }
        let ok = self.h.shelf.lock().unwrap().edit(&op, &id).is_ok();
        if ok {
            self.h.changed()
        }
        ok
    }
    pub fn post_note(&self, fp: String, text: String) -> bool {
        let g = self.h.registry.lock().unwrap();
        let Some(l) = g.links.get(&fp).cloned() else {
            return false;
        };
        if l.st.lock().unwrap().peer.as_ref().is_some_and(|p| !p.shelf) {
            return false;
        }
        let kind = if valid_url(&text) { "link" } else { "text" };
        let ok = self
            .h
            .shelf
            .lock()
            .unwrap()
            .add(&fp, kind, &text, "", false, None)
            .unwrap_or(false);
        drop(g);
        if ok {
            self.h.flush_notes(&l);
            self.h.changed()
        }
        ok
    }
    pub fn remember_item(&self, fp: String, text: String, path: String, incoming: bool) -> bool {
        let g = self.h.registry.lock().unwrap();
        if !g.links.contains_key(&fp) {
            return false;
        }
        let kind = if path.is_empty() { "clip" } else { "file" };
        let saved = self
            .h
            .shelf
            .lock()
            .unwrap()
            .add(&fp, kind, &text, &path, incoming, None)
            .unwrap_or(false);
        drop(g);
        if saved {
            self.h.changed()
        }
        saved
    }
    pub fn send_clip(&self, fp: String, text: String) -> bool {
        let ok =
            !text.is_empty() && text.len() <= 8 << 20 && self.send(&fp, Msg::clip(text.clone()));
        if ok {
            self.remember_item(fp, text, String::new(), false);
        }
        ok
    }
    pub fn request_clip(&self, fp: String) -> bool {
        self.send(&fp, Msg::ClipReq)
    }
    pub fn ring(&self, fp: String) -> bool {
        self.send(&fp, Msg::Ring)
    }
    pub fn send_url(&self, fp: String, url: String) -> bool {
        valid_url(&url) && self.send(&fp, Msg::Url { url })
    }
    pub fn battery(&self, fp: String, level: i32, charging: bool) -> bool {
        self.send(
            &fp,
            Msg::Battery {
                level: level.clamp(-1, 100) as i8,
                charging,
            },
        )
    }
    pub fn notif_post(&self, fp: String, n: NotifData) -> bool {
        self.send(
            &fp,
            Msg::Notif(WireNotif {
                key: n.key,
                pkg: n.pkg,
                app: n.app,
                title: n.title,
                text: n.text,
                actions: n.actions.into_iter().map(|a| (a.title, a.reply)).collect(),
                icon_id: n.icon_id,
            }),
        )
    }
    pub fn notif_remove(&self, fp: String, key: String) -> bool {
        self.send(&fp, Msg::NotifRm { key })
    }
    pub fn notif_sync(&self, fp: String, keys: Vec<String>) -> bool {
        self.send(&fp, Msg::NotifSync { keys })
    }
    pub fn notif_action(&self, fp: String, key: String, index: u32) -> bool {
        self.send(&fp, Msg::NotifAction { key, index })
    }
    pub fn notif_reply(&self, fp: String, key: String, index: u32, text: String) -> bool {
        self.send(&fp, Msg::NotifReply { key, index, text })
    }
    pub fn notif_dismiss(&self, fp: String, key: String) -> bool {
        self.send(&fp, Msg::NotifDismiss { key })
    }
    pub fn send_icon(&self, fp: String, id: String, png: Vec<u8>) -> bool {
        self.send(&fp, Msg::Icon { id, png })
    }
    pub fn send_file_path(&self, fp: String, path: String) -> u64 {
        let Some(l) = self.h.link(&fp) else { return 0 };
        let p = Path::new(&path);
        if !p.is_file() {
            return 0;
        }
        match fs::File::open(p) {
            Ok(f) => files::enqueue(
                &l,
                f,
                p.file_name()
                    .unwrap_or_default()
                    .to_string_lossy()
                    .into_owned(),
                path,
            ),
            Err(_) => 0,
        }
    }
    /// Планшет: попросить экран ПК. mode 0 — второй экран, 1 — основной экран. Кадры придут в `sink`.
    #[allow(clippy::too_many_arguments)]
    pub fn desk_start(&self, fp: String, mode: u8, width: u32, height: u32, fps: u32, kbps: u32, sink: Arc<dyn crate::desk::VideoSink>) -> bool {
        let Some(l) = self.h.link(&fp) else { return false };
        {
            let mut st = l.st.lock().unwrap();
            let count = mode == crate::desk::MODE_DEVICE && st.peer.as_ref().is_some_and(|p| p.lock);
            st.desk.watch(Some(sink));
            st.desk.count_frames(count);
        }
        if l.send(Msg::DeskStart { mode, width, height, fps, kbps }) {
            true
        } else {
            l.st.lock().unwrap().desk.watch(None);
            false
        }
    }
    /// Компьютер: попросить устройство показать свой экран (mostik/14). Оно спросит пользователя; кадры придут
    /// в `sink`, отказ или конец показа — в on_end. Ввод — desk_touch и desk_key, закончить — desk_stop.
    pub fn screen_start(&self, fp: String, width: u32, height: u32, fps: u32, kbps: u32, sink: Arc<dyn crate::desk::VideoSink>) -> bool {
        let can = self.h.link(&fp).is_some_and(|l| l.st.lock().unwrap().peer.as_ref().is_some_and(|p| p.screen));
        can && self.desk_start(fp, crate::desk::MODE_DEVICE, width, height, fps, kbps, sink)
    }
    /// Компьютер: звук устройства вместе с его экраном (после screen_start, mostik/15). PCM s16le 48 кГц стерео
    /// придёт в `sink`; отказ устройства — в on_end. false — экран не открыт или устройство так не умеет.
    pub fn screen_sound_start(&self, fp: String, sink: Arc<dyn crate::audio::AudioSink>) -> bool {
        let Some(l) = self.h.link(&fp) else { return false };
        {
            let mut st = l.st.lock().unwrap();
            if !st.peer.as_ref().is_some_and(|p| p.sound) || st.desk.sink.is_none() {
                return false;
            }
            st.desk.listen(Some(sink));
        }
        if l.send(Msg::DeskSound { on: true }) {
            true
        } else {
            l.st.lock().unwrap().desk.listen(None);
            false
        }
    }
    pub fn screen_sound_stop(&self, fp: String) {
        let Some(l) = self.h.link(&fp) else { return };
        let mut st = l.st.lock().unwrap();
        let can = st.desk.listen(None) && st.peer.as_ref().is_some_and(|p| p.sound);
        drop(st);
        if can {
            l.send(Msg::DeskSound { on: false });
        }
    }
    /// Компьютер: другое качество идущего показа, без нового вопроса на устройстве (mostik/16).
    /// false — экран не открыт или устройство так не умеет.
    pub fn screen_quality(&self, fp: String, width: u32, height: u32, fps: u32, kbps: u32) -> bool {
        self.screen_view(&fp, Msg::DeskQuality { width, height, fps, kbps })
    }
    /// Компьютер: повернуть экран устройства на время показа (msg::turn::*, mostik/16).
    pub fn screen_turn(&self, fp: String, turn: u8) -> bool {
        self.screen_view(&fp, Msg::DeskTurn { turn })
    }
    /// Компьютер: разблокировать показываемое устройство (mostik/17). Пусто — разбудить и показать ввод кода;
    /// иначе код, пароль или точки узора. Ответ — Event::DeskLock.
    pub fn screen_unlock(&self, fp: String, secret: String) -> bool {
        let Some(l) = self.h.link(&fp) else { return false };
        let can = {
            let st = l.st.lock().unwrap();
            st.desk.watching() && st.peer.as_ref().is_some_and(|p| p.lock)
        };
        can && secret.len() <= msg::MAX_SECRET && l.send(Msg::DeskUnlock { secret })
    }
    /// Устройство: состояние блокировки — тому, кто смотрит экран (msg::lock::*).
    pub fn desk_lock(&self, fp: String, state: u8, kind: u8, reason: String) {
        let Some(l) = self.h.link(&fp) else { return };
        let can = {
            let st = l.st.lock().unwrap();
            st.desk.watched() && st.peer.as_ref().is_some_and(|p| p.lock)
        };
        if can {
            l.send(Msg::DeskLock { state, kind, reason });
        }
    }
    /// Источник: какую долю обычного битрейта сейчас тянет сеть, в процентах (25–100).
    pub fn desk_rate(&self, fp: String) -> u32 {
        self.h.link(&fp).map_or(100, |l| l.st.lock().unwrap().desk.rate())
    }
    /// Устройство: экран не повернулся.
    pub fn desk_turn_failed(&self, fp: String, turn: u8, reason: String) {
        if self.h.link(&fp).is_some_and(|l| l.st.lock().unwrap().desk.watched()) {
            self.send(&fp, Msg::DeskTurnFailed { turn, reason });
        }
    }
    /// Устройство: пакет звука (10 мс, s16le 48 кГц стерео) к показу экрана. false — звук больше не нужен.
    pub fn desk_sound(&self, fp: String, pcm: Vec<u8>) -> bool {
        self.h.link(&fp).is_some_and(|l| crate::desk::push_sound(&l, pcm))
    }
    /// Устройство: звука не будет (нет разрешения, сбой); экран показывается дальше.
    pub fn desk_sound_end(&self, fp: String, reason: String) {
        if let Some(l) = self.h.link(&fp) {
            if l.st.lock().unwrap().desk.hear(false) {
                l.send(Msg::DeskSoundEnded { reason });
            }
        }
    }
    pub fn desk_stop(&self, fp: String) {
        if let Some(l) = self.h.link(&fp) {
            l.st.lock().unwrap().desk.watch(None);
            l.send(Msg::DeskStop);
        }
    }
    pub fn desk_touch(&self, fp: String, slot: u32, phase: u8, x: f32, y: f32) -> bool {
        self.send(&fp, Msg::DeskTouch { slot, phase, x, y })
    }
    pub fn desk_key(&self, fp: String, keysym: u32, down: bool) -> bool {
        self.send(&fp, Msg::DeskKey { keysym, down })
    }
    pub fn desk_scroll(&self, fp: String, dx: f32, dy: f32) -> bool {
        self.send(&fp, Msg::DeskScroll { dx, dy })
    }
    /// Handoff: сообщить устройствам на связи, что сейчас открыто здесь. Пустая ссылка — снять.
    /// Возвращает число адресатов.
    pub fn set_activity(&self, url: String, title: String) -> u32 {
        if !(url.is_empty() || url.starts_with("https://") || url.starts_with("http://")) || url.len() > 4096 {
            return 0;
        }
        let peers: Vec<String> = self.state().devices.into_iter().filter(|d| d.connected).map(|d| d.id).collect();
        peers
            .into_iter()
            .filter(|fp| self.send(fp, Msg::Activity { url: url.clone(), title: title.chars().take(200).collect() }))
            .count() as u32
    }
    /// Control packets are ephemeral and never enter the durable file queue.
    pub fn send_edge(&self, fp: String, packet: String) -> bool {
        if packet.is_empty() || packet.len() > 256 || !packet.is_ascii() { return false; }
        self.h.link(&fp).is_some_and(|l| {
            l.st.lock().unwrap().peer.as_ref().is_some_and(|p|
                p.edge && p.tx.try_send(Msg::Edge { packet }).is_ok())
        })
    }
    /// Трекпад: сдвиг курсора в пикселях экрана ПК.
    pub fn desk_pointer(&self, fp: String, dx: f32, dy: f32) -> bool {
        self.send(&fp, Msg::DeskPointer { dx, dy })
    }
    /// Кнопка мыши: 0 — левая, 1 — правая, 2 — средняя.
    pub fn desk_button(&self, fp: String, button: u8, down: bool) -> bool {
        self.send(&fp, Msg::DeskButton { button, down })
    }
    /// Сеть отстала, и кадры ждут опорного: кодировщику нужно сделать его сейчас.
    pub fn desk_needs_key(&self, fp: String) -> bool {
        self.h.link(&fp).is_some_and(|l| l.st.lock().unwrap().desk.needs_key())
    }
    /// ПК: кадр H.264 (Annex-B, один кадр) для устройства. false — устройство не на связи.
    pub fn desk_frame(&self, fp: String, data: Vec<u8>, pts_us: u64) -> bool {
        self.h.link(&fp).is_some_and(|l| crate::desk::push_frame(&l, data, pts_us))
    }
    /// ПК: показ окончен (с причиной для устройства).
    pub fn desk_end(&self, fp: String, reason: String) {
        if let Some(l) = self.h.link(&fp) {
            crate::desk::close(&l);
            l.send(Msg::DeskEnded { reason });
        }
    }
    /// ПК: попросить устройство отсканировать документ. PDF придёт обычным файлом.
    /// false — устройство не на связи или не умеет сканировать.
    /// Работают ли сейчас за этим устройством. Соседи с mostik/12 узнают об изменении сразу,
    /// новые — при подключении. Возвращает число уведомлённых.
    pub fn set_active(&self, active: bool) -> u32 {
        if self.h.active.swap(active, Ordering::AcqRel) == active {
            return 0;
        }
        let links: Vec<_> = self.h.registry.lock().unwrap().links.values().cloned().collect();
        links
            .iter()
            .filter(|l| l.st.lock().unwrap().peer.as_ref().is_some_and(|p| p.presence) && l.send(Msg::Active { active }))
            .count() as u32
    }
    /// Устройство: что сейчас играет (пустой app — ничего) — только соседям из `to` (кому пользователь разрешил).
    /// art — обложка; пустая — та же, что уже была у этого трека (та же программа, название и исполнитель).
    #[allow(clippy::too_many_arguments)]
    pub fn media_update(&self, to: Vec<String>, app: String, title: String, artist: String, album: String, duration_ms: u64, position_ms: u64, playing: bool, art: Vec<u8>) -> u32 {
        let cut = |s: String| s.chars().take(300).collect::<String>();
        let art = if art.len() > msg::MAX_ART { Vec::new() } else { art };
        let m = Msg::Media { app: cut(app), title: cut(title), artist: cut(artist), album: cut(album), duration_ms, position_ms, playing, art };
        let to: std::collections::HashSet<String> = to.into_iter().collect();
        let mut st = self.h.phone_state.lock().unwrap();
        // Новому соседу — с обложкой, если она уже была у этого же трека.
        let keep = match (st.media.as_ref().map(|s| &s.0), &m) {
            (Some(Msg::Media { app: pa, title: pt, artist: pr, art: a, .. }), Msg::Media { app, title, artist, art, .. })
                if art.is_empty() && pa == app && pt == title && pr == artist => a.clone(),
            _ => Vec::new(),
        };
        let mut saved = m.clone();
        if let Msg::Media { art, .. } = &mut saved {
            if art.is_empty() {
                *art = keep;
            }
        }
        st.media = Some((saved, std::time::Instant::now(), to.clone()));
        // Рассылка под тем же замком, что и повтор новым соседям: порядок не путается.
        self.to_phone_peers(m, |fp| to.contains(fp))
    }
    /// Компьютер: управление плеером устройства (msg::media::*).
    pub fn media_control(&self, fp: String, action: u8, position_ms: u64) -> bool {
        action <= msg::media::SEEK && self.to_phone_peers(Msg::MediaControl { action, position_ms }, |f| f == fp) > 0
    }
    /// Устройство: состояние звонка (msg::call::IDLE, RINGING, OFFHOOK) — только соседям из `to`.
    pub fn call_update(&self, to: Vec<String>, state: u8, number: String, name: String) -> u32 {
        if state > msg::call::OFFHOOK {
            return 0;
        }
        let m = Msg::Call { state, number: number.chars().take(64).collect(), name: label(&name) };
        let to: std::collections::HashSet<String> = to.into_iter().collect();
        let mut st = self.h.phone_state.lock().unwrap();
        // Закончившийся звонок новым соседям не нужен.
        st.call = (state != msg::call::IDLE).then(|| (m.clone(), to.clone()));
        self.to_phone_peers(m, |fp| to.contains(fp))
    }
    /// Компьютер: ответ на звонок (msg::call::REJECT, SILENCE, ANSWER).
    pub fn call_control(&self, fp: String, action: u8) -> bool {
        action <= msg::call::ANSWER && self.to_phone_peers(Msg::CallControl { action }, |f| f == fp) > 0
    }
    /// «Не беспокоить» здесь включили или выключили: сообщить соседям из `to` (с кем включена синхронизация).
    pub fn set_dnd(&self, to: Vec<String>, on: bool) -> u32 {
        let to: std::collections::HashSet<String> = to.into_iter().collect();
        let mut st = self.h.phone_state.lock().unwrap();
        st.dnd = Some((on, to.clone()));
        self.to_phone_peers(Msg::Dnd { on }, |fp| to.contains(fp))
    }
    pub fn request_scan(&self, fp: String) -> bool {
        self.h.link(&fp).is_some_and(|l| {
            l.st.lock().unwrap().peer.as_ref().is_some_and(|p| p.scan) && l.send(Msg::ScanRequest)
        })
    }
    /// ПК: «Звук ПК на устройстве». Затем шлите пакеты в audio_push.
    /// false — устройство не на связи или не умеет играть звук.
    pub fn audio_start(&self, fp: String, rate: u32, channels: u8) -> bool {
        let Some(l) = self.h.link(&fp) else { return false };
        if !(8000..=96000).contains(&rate) || !(1..=2).contains(&channels) {
            return false;
        }
        {
            let mut st = l.st.lock().unwrap();
            if !st.peer.as_ref().is_some_and(|p| p.audio) {
                return false;
            }
            st.audio.sending = true;
        }
        if l.send(Msg::AudioStart { rate, channels }) {
            true
        } else {
            crate::audio::close(&l);
            false
        }
    }
    /// ПК: пакет PCM s16le (обычно 10 мс). false — сеанс окончен: верните звук на колонки.
    pub fn audio_push(&self, fp: String, pcm: Vec<u8>) -> bool {
        self.h.link(&fp).is_some_and(|l| crate::audio::push(&l, pcm))
    }
    /// Остановить звук с любой стороны: ПК перестаёт слать, устройство — играть.
    pub fn audio_stop(&self, fp: String) {
        if let Some(l) = self.h.link(&fp) {
            let sink = l.st.lock().unwrap().audio.sink.take();
            crate::audio::close(&l);
            if let Some(s) = sink {
                s.on_end("Звук остановлен".into());
            }
            l.send(Msg::AudioStop);
        }
    }
    /// Устройство: играть звук ПК (после Event::AudioStart) через `sink`.
    pub fn audio_play(&self, fp: String, sink: Arc<dyn crate::audio::AudioSink>) -> bool {
        let Some(l) = self.h.link(&fp) else { return false };
        let mut st = l.st.lock().unwrap();
        if !st.peer.as_ref().is_some_and(|p| p.audio) {
            return false;
        }
        st.audio.sink = Some(sink);
        true
    }
    /// Умные папки: отправить файл в альбом получателя («Камера», «Скриншоты»).
    pub fn send_file_fd_album(&self, fp: String, fd: i32, name: String, location: String, album: String) -> u64 {
        use std::os::fd::FromRawFd;
        if fd < 0 {
            return 0;
        }
        // SAFETY: Kotlin передаёт владение через detachFd, включая случай отказа.
        let f = unsafe { fs::File::from_raw_fd(fd) };
        match (files::album(&album), self.h.link(&fp)) {
            (Some(a), Some(l)) => files::enqueue_album(&l, f, name, location, a),
            _ => 0,
        }
    }
    pub fn send_file_fd(&self, fp: String, fd: i32, name: String, location: String) -> u64 {
        use std::os::fd::FromRawFd;
        if fd < 0 {
            return 0;
        }
        // SAFETY: Kotlin передаёт владение через detachFd, включая случай отказа.
        let f = unsafe { fs::File::from_raw_fd(fd) };
        self.h
            .link(&fp)
            .map_or(0, |l| files::enqueue_fd(&l, f, name, location))
    }
    // ───── файлы соседа (блокирующие: вызывать не из потоков рантайма) ─────

    /// Содержимое папки соседа.
    pub fn fs_list(&self, fp: String, path: String) -> Result<Vec<crate::fs::Entry>, CoreError> {
        let r = self.remote_or_fail(&fp)?;
        Ok(self.h.handle.block_on(r.list(&path))?)
    }
    pub fn fs_stat(&self, fp: String, path: String) -> Result<crate::fs::Entry, CoreError> {
        let r = self.remote_or_fail(&fp)?;
        Ok(self.h.handle.block_on(r.stat(&path))?)
    }
    /// Открыть файл соседа на чтение. Возвращает номер для fs_read_at / fs_close.
    pub fn fs_open(&self, fp: String, path: String) -> Result<u64, CoreError> {
        let r = self.remote_or_fail(&fp)?;
        let open = self.h.handle.block_on(crate::fs::Open::new(r, path))?;
        let id = self.h.ids.fetch_add(1, Ordering::Relaxed);
        let mut opened = self.h.opened.lock().unwrap();
        if opened.len() >= 64 {
            return Err(CoreError::Failed("Открыто слишком много файлов".into()));
        }
        opened.insert(id, open);
        Ok(id)
    }
    pub fn fs_size(&self, handle: u64) -> u64 {
        self.h.opened.lock().unwrap().get(&handle).map_or(0, |o| o.size())
    }
    /// Кусок открытого файла (до 4 МиБ). Подряд идущие чтения продолжают один поток.
    pub fn fs_read_at(&self, handle: u64, offset: u64, len: u32) -> Result<Vec<u8>, CoreError> {
        let mut open = self.h.opened.lock().unwrap().remove(&handle).ok_or(CoreError::Failed("Файл закрыт".into()))?;
        let res = self.h.handle.block_on(open.read_at(offset, (len as usize).min(4 << 20)));
        self.h.opened.lock().unwrap().insert(handle, open);
        Ok(res?)
    }
    pub fn fs_close(&self, handle: u64) {
        self.h.opened.lock().unwrap().remove(&handle);
    }
    /// Записать соседу файл из дескриптора (читается до конца, дескриптор закрывается).
    pub fn fs_upload(&self, fp: String, path: String, fd: i32, create_new: bool) -> Result<crate::fs::Entry, CoreError> {
        use std::{io::Read, os::fd::FromRawFd};
        if fd < 0 {
            return Err(CoreError::Failed("Нет данных".into()));
        }
        let mut src = unsafe { fs::File::from_raw_fd(fd) };
        let r = self.remote_or_fail(&fp)?;
        Ok(self.h.handle.block_on(async move {
            let mut w = r.write(&path, create_new).await?;
            let mut buf = vec![0u8; 256 << 10];
            loop {
                let n = src.read(&mut buf).map_err(|_| crate::fs::Fail::Other)?;
                if n == 0 {
                    break;
                }
                w.write(&buf[..n]).await?;
            }
            w.finish().await
        })?)
    }
    pub fn fs_mkdir(&self, fp: String, path: String) -> Result<(), CoreError> {
        let r = self.remote_or_fail(&fp)?;
        Ok(self.h.handle.block_on(r.mkdir(&path))?)
    }
    pub fn fs_remove(&self, fp: String, path: String) -> Result<(), CoreError> {
        let r = self.remote_or_fail(&fp)?;
        Ok(self.h.handle.block_on(r.remove(&path))?)
    }
    pub fn fs_rename(&self, fp: String, from: String, to: String) -> Result<(), CoreError> {
        let r = self.remote_or_fail(&fp)?;
        Ok(self.h.handle.block_on(r.rename(&from, &to))?)
    }
    pub fn shutdown(&self) {
        self.h.stop.store(true, Ordering::Release);
        self.h.kick.notify_one();
        self.h.shutdown.notify_one();
        self.h.ep.close(0u32.into(), b"shutdown");
        if let Some(rt) = self.rt.lock().unwrap().take() {
            std::thread::spawn(move || {
                rt.block_on(async { tokio::time::sleep(Duration::from_millis(200)).await });
                rt.shutdown_background();
            });
        }
    }
}
fn valid_url(url: &str) -> bool {
    url.len() <= 8192
        && !url.chars().any(|c| c.is_control() || c.is_whitespace())
        && url
            .strip_prefix("https://")
            .or_else(|| url.strip_prefix("http://"))
            .is_some_and(|s| !s.is_empty() && !s.starts_with('/'))
}

// Подтверждение относится к конкретной TLS-сессии. Данные до завершения обеих проверок не принимаются.
fn peer_fp(c: &Connection) -> Result<String> {
    let certs = c
        .peer_identity()
        .context("нет сертификата")?
        .downcast::<Vec<CertificateDer<'static>>>()
        .map_err(|_| anyhow::anyhow!("тип сертификата"))?;
    Ok(ident::fp(
        certs.first().context("пустой сертификат")?.as_ref(),
    ))
}
async fn write(s: &mut SendStream, m: Msg) -> Result<()> {
    s.write_all(&msg::encode(&m)?).await?;
    Ok(())
}
async fn consent(
    h: &Hub,
    c: &Connection,
    fp: &str,
    name: &str,
    s: &mut SendStream,
    r: &mut RecvStream,
) -> Result<()> {
    let mut nonce = [0; 32];
    c.export_keying_material(&mut nonce, b"EXPORTER-Mostik-pair-v3", b"")
        .map_err(|_| anyhow::anyhow!("Нет кода TLS"))?;
    let token = blake3::hash(&nonce).to_hex().to_string();
    let code = format!(
        "{:06}",
        u32::from_be_bytes(nonce[..4].try_into()?) % 1_000_000
    );
    let (tx, rx) = oneshot::channel();
    {
        let mut g = h.registry.lock().unwrap();
        ensure!(g.pending.is_none(), "Уже идёт сопряжение");
        g.pending = Some(Pending {
            token: token.clone(),
            code,
            name: name.into(),
            fp: fp.into(),
            reply: Some(tx),
        });
    }
    h.emit();
    let exchange = async {
        let local = async {
            if !rx.await.unwrap_or(false) {
                let _ = write(s, Msg::PairReject).await;
                bail!("Сопряжение отменено")
            }
            write(s, Msg::PairAccept).await
        };
        let remote = async {
            ensure!(
                matches!(msg::read(r).await?, Msg::PairAccept),
                "Сопряжение отклонено"
            );
            Ok::<_, anyhow::Error>(())
        };
        tokio::try_join!(local, remote)?;
        write(s, Msg::PairOk).await?;
        ensure!(
            matches!(msg::read(r).await?, Msg::PairOk),
            "Не получено подтверждение"
        );
        Ok::<_, anyhow::Error>(())
    };
    let res = timeout(Duration::from_secs(90), exchange).await;
    {
        let mut g = h.registry.lock().unwrap();
        ensure!(
            g.pending.as_ref().is_some_and(|p| p.token == token),
            "Запрос устарел"
        );
        g.pending = None;
    }
    h.emit();
    res.context("Время сопряжения истекло")?
}
async fn accept(h: Arc<Hub>) {
    let slots = Arc::new(Semaphore::new(16));
    while let Some(incoming) = h.ep.accept().await {
        let Ok(permit) = slots.clone().try_acquire_owned() else {
            incoming.refuse();
            continue;
        };
        let h = h.clone();
        tokio::spawn(async move {
            let hello = async {
                let c = incoming.await?;
                let fp = peer_fp(&c)?;
                let (mut s, mut r) = c.accept_bi().await?;
                let Msg::Hello {
                    name,
                    model,
                    proto,
                    pair,
                } = msg::read(&mut r).await?
                else {
                    bail!("Ожидался Hello")
                };
                ensure!(
                    proto == msg::PROTO && fp != h.id.fp,
                    "Неверная версия или адрес"
                );
                if !pair && h.link(&fp).is_none() {
                    write(&mut s, Msg::Unpair).await?;
                    s.finish()?;
                    let _ = s.stopped().await;
                    bail!("Пара удалена")
                }
                write(
                    &mut s,
                    Msg::Welcome {
                        name: h.cfg.name.clone(),
                        model: h.cfg.model.clone(),
                    },
                )
                .await?;
                Ok::<_, anyhow::Error>((c, s, r, fp, name, model, pair))
            };
            let Ok(Ok((c, s, r, fp, name, model, pair))) =
                timeout(Duration::from_secs(10), hello).await
            else {
                return;
            };
            drop(permit);
            let record = Record {
                fp,
                name: label(&name),
                model: label(&model),
                ..Default::default()
            };
            if let Err(e) = session(h.clone(), c, s, r, record, pair).await {
                info!("Входящее соединение: {e:#}");
            }
        });
    }
}
fn dial(h: &Arc<Hub>, fp: String, name: String, addr: SocketAddr, pair: bool) -> bool {
    if !valid_id(&fp) || fp == h.id.fp || addr.port() == 0 {
        return false;
    }
    {
        let mut g = h.registry.lock().unwrap();
        if g.links
            .get(&fp)
            .is_some_and(|l| l.st.lock().unwrap().peer.is_some())
            || (!pair && !g.links.contains_key(&fp))
            || !g.connecting.insert(fp.clone())
        {
            return false;
        }
    }
    let h = h.clone();
    h.handle.clone().spawn(async move {
        let result = async {
            let hello = async {
                let config = tls::client_config(&h.id, fp.clone())?;
                let c = h.ep.connect_with(config, addr, "mostik")?.await?;
                ensure!(peer_fp(&c)? == fp, "Отпечаток изменился");
                let (mut s, mut r) = c.open_bi().await?;
                write(
                    &mut s,
                    Msg::Hello {
                        name: h.cfg.name.clone(),
                        model: h.cfg.model.clone(),
                        proto: msg::PROTO,
                        pair,
                    },
                )
                .await?;
                let answer = msg::read(&mut r).await?;
                if matches!(answer, Msg::Unpair) && !pair {
                    h.forget(&fp, None)?;
                    bail!("Пара удалена на другом устройстве")
                }
                let Msg::Welcome { name, model } = answer else {
                    bail!("Сопряжение отклонено")
                };
                Ok::<_, anyhow::Error>((c, s, r, name, model))
            };
            let (c, s, r, remote, model) = timeout(Duration::from_secs(5), hello).await??;
            let record = Record {
                fp: fp.clone(),
                name: label(&remote),
                model: label(&model),
                addr: Some(addr.to_string()),
                dial: true,
                favorite: false,
                autoclip: false,
                files: 0,
                folder: String::new(),
            };
            session(h.clone(), c, s, r, record, pair).await
        }
        .await;
        h.registry.lock().unwrap().connecting.remove(&fp);
        if result.is_ok() {
            h.kick.notify_one();
        }
        if let Err(e) = result {
            if pair {
                h.error(format!("{name}: {e}"))
            } else {
                info!("Повторное подключение: {e:#}");
            }
        }
    });
    true
}
async fn session(
    h: Arc<Hub>,
    c: Connection,
    mut s: SendStream,
    mut r: RecvStream,
    mut rec: Record,
    pair: bool,
) -> Result<()> {
    let fp = rec.fp.clone();
    ensure!(!rec.name.is_empty(), "Пустое имя");
    if pair {
        consent(&h, &c, &fp, &rec.name, &mut s, &mut r).await?;
    }
    let cid = h.ids.fetch_add(1, Ordering::Relaxed);
    let (tx, mut rx) = mpsc::channel::<Msg>(128);
    let (l, audio_ended, desk_ended) = {
        let mut g = h.registry.lock().unwrap();
        ensure!(pair || g.links.contains_key(&fp), "Устройство отвязано");
        if let Some(old) = g.book.records.get(&fp) {
            rec.folder = old.folder.clone();
            rec.favorite = old.favorite;
            rec.autoclip = old.autoclip;
            rec.files = old.files;
            rec.name = old.name.clone();
            if pair && g.links[&fp].st.lock().unwrap().peer.is_some() {
                bail!("Уже подключено")
            }
        }
        let old = g.book.records.insert(fp.clone(), rec.clone());
        if let Err(e) = g.book.save(&h.cfg) {
            if let Some(old) = old {
                g.book.records.insert(fp.clone(), old);
            } else {
                g.book.records.remove(&fp);
            }
            return Err(e);
        }
        let dir = g.book.folder(&h.cfg, &rec);
        let l = g
            .links
            .entry(fp.clone())
            .or_insert_with(|| Inner::new(&h, &rec, dir))
            .clone();
        let mut st = l.st.lock().unwrap();
        let (mut audio_ended, mut desk_ended) = (false, false);
        if let Some(old) = st.peer.take() {
            old.conn.close(0u32.into(), b"replaced");
            st.files.on_disconnect();
            desk_ended = st.desk.on_disconnect();
            audio_ended = st.audio.on_disconnect();
        }
        let negotiated = c.handshake_data()
            .and_then(|v| v.downcast::<quinn::crypto::rustls::HandshakeData>().ok());
        let protocol = negotiated.as_ref().and_then(|d| d.protocol.as_deref());
        st.peer = Some(Peer {
            shelf: tls::at_least(protocol, tls::SHELF),
            edge: tls::at_least(protocol, tls::EDGE),
            files: tls::at_least(protocol, tls::FILES),
            cont: tls::at_least(protocol, tls::CONTINUE),
            audio: tls::at_least(protocol, tls::AUDIO),
            scan: tls::at_least(protocol, tls::SCAN),
            presence: tls::at_least(protocol, tls::PRESENCE),
            phone: tls::at_least(protocol, tls::PHONE),
            screen: tls::at_least(protocol, tls::SCREEN),
            sound: tls::at_least(protocol, tls::SOUND),
            view: tls::at_least(protocol, tls::VIEW),
            lock: tls::at_least(protocol, tls::LOCK),
            active: false,
            remote_files: 0,
            conn_id: cid,
            conn: c.clone(),
            tx,
            battery: -1,
            charging: false,
        });
        drop(st);
        g.found.remove(&fp);
        (l, audio_ended, desk_ended)
    };
    // Старое соединение слало звук: хосту пора вернуть его на свои колонки.
    if audio_ended {
        l.emit(Event::AudioStopped);
    }
    // Старое соединение смотрело экран: по новому его никто не просил.
    if desk_ended {
        l.emit(Event::DeskStopped);
    }
    let wc = c.clone();
    let writer = tokio::spawn(async move {
        let _ = s.set_priority(10);
        while let Some(m) = rx.recv().await {
            if write(&mut s, m).await.is_err() {
                wc.close(0u32.into(), b"write");
                break;
            }
        }
        let _ = s.finish();
    });
    let uni = tokio::spawn(files::accept_loop(l.clone(), c.clone(), cid));
    let fs_serve = tokio::spawn(crate::fs::serve_loop(l.clone(), c.clone(), cid));
    l.offer_files();
    if l.st.lock().unwrap().peer.as_ref().is_some_and(|p| p.presence) {
        l.send(Msg::Active { active: h.active.load(Ordering::Acquire) });
    }
    if l.st.lock().unwrap().peer.as_ref().is_some_and(|p| p.phone) {
        // Под замком: обновление, пришедшее одновременно, не обгонит повтор (порядок для этого соседа сохранится).
        let st = h.phone_state.lock().unwrap();
        if let Some((m, at, to)) = &st.media {
            if to.contains(&l.fp) {
                let mut m = m.clone();
                // Трек играл всё это время: позиция ушла вперёд.
                if let Msg::Media { position_ms, duration_ms, playing: true, .. } = &mut m {
                    *position_ms += at.elapsed().as_millis() as u64;
                    if *duration_ms > 0 {
                        *position_ms = (*position_ms).min(*duration_ms);
                    }
                }
                l.send(m);
            }
        }
        // Звонка нет (или этому соседу о нём знать нельзя) — так и говорим: сосед мог пропустить конец звонка.
        match &st.call {
            Some((m, to)) if to.contains(&l.fp) => l.send(m.clone()),
            _ => l.send(Msg::Call { state: msg::call::IDLE, number: String::new(), name: String::new() }),
        };
        if let Some((on, to)) = &st.dnd {
            if to.contains(&l.fp) {
                l.send(Msg::Dnd { on: *on });
            }
        }
    }
    h.emit();
    h.flush_notes(&l);
    files::resume_jobs(&l);
    let datagrams = c.clone();
    let drain = tokio::spawn(async move { while datagrams.read_datagram().await.is_ok() {} });
    while let Ok(m) = msg::read(&mut r).await {
        if !l
            .st
            .lock()
            .unwrap()
            .peer
            .as_ref()
            .is_some_and(|p| p.conn_id == cid)
        {
            break;
        }
        if matches!(m, Msg::Unpair) {
            if let Err(e) = h.forget(&fp, Some(cid)) {
                h.error(e)
            }
            break;
        }
        dispatch(&h, &l, cid, m);
    }
    drain.abort();
    uni.abort();
    fs_serve.abort();
    writer.abort();
    c.close(0u32.into(), b"done");
    {
        let mut st = l.st.lock().unwrap();
        if st.peer.as_ref().is_some_and(|p| p.conn_id == cid) {
            st.peer = None;
            st.files.on_disconnect();
            let desk = st.desk.on_disconnect();
            let audio = st.audio.on_disconnect();
            drop(st);
            if desk {
                l.emit(Event::DeskStopped);
            }
            if audio {
                l.emit(Event::AudioStopped);
            }
        }
    }
    h.emit();
    h.kick.notify_one();
    Ok(())
}
fn dispatch(h: &Hub, l: &Arc<Inner>, cid: u64, m: Msg) {
    match m {
        Msg::Edge { packet } if !packet.is_empty() && packet.len() <= 256 && packet.is_ascii() => {
            if l.st.lock().unwrap().peer.as_ref().is_some_and(|p| p.edge && p.conn_id == cid) {
                l.emit(Event::Edge { packet });
            }
        }
        Msg::Continue { kind, title, name, token, size, position, playing } => {
            if !l.st.lock().unwrap().peer.as_ref().is_some_and(|p| p.conn_id == cid && p.cont) || kind > 3 || token.len() > 64 {
                return;
            }
            // Вернули мой же файл — путь здесь; иначе — предложение соседа.
            let mine = l.granted(&token);
            // В «Ленту»: что было открыто на соседе и с какого места (свои возвраты не пишем).
            if mine.is_none() && kind != 0 && !token.is_empty() {
                let shown = label(&name);
                let shown = if shown.is_empty() { label(&title) } else { shown };
                let saved = h.shelf.lock().unwrap().upsert(&l.fp, "open", &format!("{shown}\0{size}"), &shown, &format!("{kind}:{position}:{token}"));
                if saved.unwrap_or(false) {
                    h.changed()
                }
            }
            l.emit(Event::Continue {
                kind,
                title: label(&title),
                name: label(&name),
                back: mine.is_some(),
                path: mine.map(|p| p.to_string_lossy().into_owned()).unwrap_or_default(),
                token,
                size,
                position,
                playing,
            });
        }
        Msg::AudioStart { rate, channels } => {
            if l.st.lock().unwrap().peer.as_ref().is_some_and(|p| p.conn_id == cid && p.audio)
                && (8000..=96000).contains(&rate)
                && (1..=2).contains(&channels)
            {
                l.emit(Event::AudioStart { rate, channels })
            }
        }
        Msg::ScanRequest => {
            if l.st.lock().unwrap().peer.as_ref().is_some_and(|p| p.conn_id == cid && p.scan) {
                l.emit(Event::ScanRequest)
            }
        }
        Msg::AudioStop => {
            let sink = l.st.lock().unwrap().audio.sink.take();
            crate::audio::close(l);
            if let Some(s) = sink {
                s.on_end("Звук вернулся на другое устройство".into());
            }
            l.emit(Event::AudioStopped)
        }
        Msg::ContinueTaken { token } => {
            if let Some(path) = l.granted(&token) {
                l.emit(Event::ContinueTaken { token, path: path.to_string_lossy().into_owned() });
            }
        }
        Msg::FilesOffer { mode } => {
            if let Some(p) = l.st.lock().unwrap().peer.as_mut().filter(|p| p.conn_id == cid && p.files) {
                p.remote_files = mode.min(crate::fs::WRITE);
            }
            h.emit();
        }
        Msg::Media { app, title, artist, album, duration_ms, position_ms, playing, art } => {
            if l.st.lock().unwrap().peer.as_ref().is_some_and(|p| p.conn_id == cid && p.phone) && art.len() <= msg::MAX_ART {
                l.emit(Event::Media { app: label(&app), title: label(&title), artist: label(&artist), album: label(&album), duration_ms, position_ms, playing, art });
            }
        }
        Msg::MediaControl { action, position_ms } => {
            if l.st.lock().unwrap().peer.as_ref().is_some_and(|p| p.conn_id == cid && p.phone) && action <= msg::media::SEEK {
                l.emit(Event::MediaControl { action, position_ms });
            }
        }
        Msg::Call { state, number, name } => {
            if l.st.lock().unwrap().peer.as_ref().is_some_and(|p| p.conn_id == cid && p.phone) && state <= msg::call::OFFHOOK {
                let number: String = number.chars().filter(|c| c.is_ascii_digit() || matches!(c, '+' | '*' | '#')).take(32).collect();
                l.emit(Event::Call { state, number, name: label(&name) });
            }
        }
        Msg::CallControl { action } => {
            if l.st.lock().unwrap().peer.as_ref().is_some_and(|p| p.conn_id == cid && p.phone) && action <= msg::call::ANSWER {
                l.emit(Event::CallControl { action });
            }
        }
        Msg::Dnd { on } => {
            if l.st.lock().unwrap().peer.as_ref().is_some_and(|p| p.conn_id == cid && p.phone) {
                l.emit(Event::Dnd { on });
            }
        }
        Msg::Active { active } => {
            if let Some(p) = l.st.lock().unwrap().peer.as_mut().filter(|p| p.conn_id == cid && p.presence) {
                p.active = active;
            }
            h.emit();
        }
        Msg::Battery { level, charging } => {
            if let Some(p) = l.st.lock().unwrap().peer.as_mut() {
                p.battery = level as i32;
                p.charging = charging;
            }
            h.emit();
        }
        Msg::Clip { text } => {
            *h.clip_seen.lock().unwrap() = clip_hash(&text);
            l.emit(Event::Clip { text })
        }
        Msg::DeskStart { mode, width, height, fps, kbps } => {
            {
                let mut st = l.st.lock().unwrap();
                let pace = mode == crate::desk::MODE_DEVICE && st.peer.as_ref().is_some_and(|p| p.lock);
                st.desk.want(true);
                st.desk.pace(pace);
            }
            l.emit(Event::DeskRequest {
                mode,
                width: width.clamp(320, 7680),
                height: height.clamp(240, 4320),
                fps: fps.clamp(10, 120),
                kbps: kbps.clamp(1000, 80000),
            })
        }
        Msg::DeskPointer { dx, dy } if dx.is_finite() && dy.is_finite() => l.emit(Event::DeskPointer {
            dx: dx.clamp(-2000.0, 2000.0),
            dy: dy.clamp(-2000.0, 2000.0),
        }),
        Msg::DeskButton { button, down } if button <= 2 => l.emit(Event::DeskButton { button, down }),
        Msg::Activity { url, title } => {
            // Только веб-ссылки и без управляющих символов: открывать будем в браузере.
            let ok = url.is_empty() || (url.len() <= 4096 && (url.starts_with("https://") || url.starts_with("http://")));
            if ok && !url.chars().any(char::is_control) {
                let title: String = title.chars().filter(|c| !c.is_control()).take(200).collect();
                if !url.is_empty() {
                    let shown = if title.trim().is_empty() { url.clone() } else { title.clone() };
                    if h.shelf.lock().unwrap().upsert(&l.fp, "page", &url, &shown, &url).unwrap_or(false) {
                        h.changed()
                    }
                }
                l.emit(Event::Activity { url, title })
            }
        }
        Msg::DeskStop => {
            crate::desk::close(l);
            l.emit(Event::DeskStopped)
        }
        Msg::DeskEnded { reason } => {
            let sink = l.st.lock().unwrap().desk.finish();
            if let Some(s) = sink {
                s.on_end(reason)
            }
        }
        // Звук имеет смысл только к идущему показу.
        Msg::DeskSound { on } => {
            let ok = {
                let mut st = l.st.lock().unwrap();
                st.desk.hear(on) || (on && st.desk.sounding())
            };
            if ok {
                l.emit(Event::DeskSound { on })
            }
        }
        // Качество и поворот — только идущего (или ещё не подтверждённого) показа.
        Msg::DeskQuality { width, height, fps, kbps } => {
            if l.st.lock().unwrap().desk.watched() {
                l.emit(Event::DeskQuality {
                    width: width.clamp(320, 7680),
                    height: height.clamp(240, 4320),
                    fps: fps.clamp(10, 120),
                    kbps: kbps.clamp(1000, 80000),
                })
            }
        }
        Msg::DeskTurn { turn } if turn <= msg::turn::LANDSCAPE => {
            if l.st.lock().unwrap().desk.watched() {
                l.emit(Event::DeskTurn { turn })
            }
        }
        Msg::DeskTurnFailed { turn, reason } => {
            if l.st.lock().unwrap().desk.sink.is_some() {
                l.emit(Event::DeskTurnFailed { turn, reason })
            }
        }
        Msg::DeskSeen { frames } => l.st.lock().unwrap().desk.seen(frames),
        Msg::DeskLock { state, kind, reason } if state <= msg::lock::ASLEEP && kind <= msg::lock::PATTERN => {
            if l.st.lock().unwrap().desk.watching() {
                l.emit(Event::DeskLock { state, kind, reason: reason.chars().take(300).collect() })
            }
        }
        Msg::DeskUnlock { secret } if secret.len() <= msg::MAX_SECRET => {
            if l.st.lock().unwrap().desk.watched() {
                l.emit(Event::DeskUnlock { secret })
            }
        }
        Msg::DeskSoundEnded { reason } => {
            let sink = l.st.lock().unwrap().desk.mute();
            if let Some(s) = sink {
                s.on_end(reason)
            }
        }
        Msg::DeskTouch { slot, phase, x, y } if x.is_finite() && y.is_finite() => l.emit(Event::DeskTouch {
            slot: slot.min(9),
            phase,
            x: x.clamp(0.0, 1.0),
            y: y.clamp(0.0, 1.0),
        }),
        Msg::DeskKey { keysym, down } => l.emit(Event::DeskKey { keysym, down }),
        Msg::DeskScroll { dx, dy } if dx.is_finite() && dy.is_finite() => l.emit(Event::DeskScroll {
            dx: dx.clamp(-50.0, 50.0),
            dy: dy.clamp(-50.0, 50.0),
        }),
        Msg::ClipImage { mime, data } => match h.save_clip_image(&mime, &data) {
            Ok(path) => {
                *h.clip_seen.lock().unwrap() = clip_hash(&data);
                h.remember_image(&l.fp, &path, data.len(), true);
                l.emit(Event::ClipImage { mime, path: path.to_string_lossy().into_owned() })
            }
            Err(e) => warn!("картинка буфера отклонена: {e:#}"),
        },
        Msg::ClipZ { data } => {
            if let Ok(text) = msg::unclip(&data) {
                *h.clip_seen.lock().unwrap() = clip_hash(&text);
                l.emit(Event::Clip { text })
            }
        }
        Msg::Note { id, text } => {
            let g = h.registry.lock().unwrap();
            if !g.links.get(&l.fp).is_some_and(|link| Arc::ptr_eq(link, l))
                || !l
                    .st
                    .lock()
                    .unwrap()
                    .peer
                    .as_ref()
                    .is_some_and(|p| p.shelf && p.conn_id == cid)
            {
                return;
            }
            let kind = if valid_url(&text) { "link" } else { "text" };
            let result = h
                .shelf
                .lock()
                .unwrap()
                .add(&l.fp, kind, &text, "", true, Some(&id));
            drop(g);
            if let Ok(added) = result {
                l.send_on(cid, Msg::NoteAck { id });
                if added {
                    h.changed()
                }
            }
        }
        Msg::NoteAck { id } => {
            let mut s = h.shelf.lock().unwrap();
            if s.items
                .iter()
                .any(|i| i.id == id && i.peer == l.fp && i.pending)
                && s.edit("ack", &id).is_ok()
            {
                drop(s);
                h.changed()
            }
        }
        Msg::ClipReq => l.emit(Event::ClipReq),
        Msg::Ring => l.emit(Event::Ring),
        Msg::Url { url } if valid_url(&url) => l.emit(Event::Url { url }),
        Msg::Notif(n) => {
            // Не откладываем уведомление ради значка: удаление всегда приходит последним.
            let path = l.icon_path(&n.icon_id);
            let icon_path = path.is_file().then(|| path.to_string_lossy().into_owned());
            if icon_path.is_none() && !n.icon_id.is_empty() {
                l.send(Msg::NeedIcon {
                    id: n.icon_id.clone(),
                });
            }
            l.emit(Event::Notif {
                n: NotifData {
                    key: n.key,
                    pkg: n.pkg,
                    app: n.app,
                    title: n.title,
                    text: n.text,
                    actions: n
                        .actions
                        .into_iter()
                        .map(|(title, reply)| NotifAction { title, reply })
                        .collect(),
                    icon_id: n.icon_id,
                    icon_path,
                },
            });
        }
        Msg::NotifRm { key } => l.emit(Event::NotifRm { key }),
        Msg::NotifSync { keys } => l.emit(Event::NotifSync { keys }),
        Msg::NotifAction { key, index } => l.emit(Event::NotifAction { key, index }),
        Msg::NotifReply { key, index, text } => l.emit(Event::NotifReply { key, index, text }),
        Msg::NotifDismiss { key } => l.emit(Event::NotifDismiss { key }),
        Msg::NeedIcon { id } => l.emit(Event::NeedIcon { id }),
        Msg::Icon { id, png }
            if png.len() <= 512 * 1024 && png.starts_with(b"\x89PNG\r\n\x1a\n") =>
        {
            let _ = fs::create_dir_all(&l.icons).and_then(|_| fs::write(l.icon_path(&id), png));
        }
        Msg::FileOffer {
            id,
            name,
            size,
            key,
            album,
        } => files::on_offer(l, cid, id, name, size, key, album),
        Msg::FileAccept { id, offset } => files::on_accept(l, id, Some(offset)),
        Msg::FileReject { id } => files::on_accept(l, id, None),
        Msg::FileDone { id, ok } => files::on_done(l, id, ok),
        _ => {}
    }
}

#[derive(Serialize, Deserialize)]
struct Beacon {
    fp: String,
    name: String,
    model: String,
    proto: u16,
    port: u16,
}
async fn responder(h: Arc<Hub>, sock: UdpSocket) {
    let b = Beacon {
        fp: h.id.fp.clone(),
        name: label(&h.cfg.name),
        model: label(&h.cfg.model),
        proto: msg::PROTO,
        port: PORT,
    };
    let reply = format!("MOSTIK!{}", serde_json::to_string(&b).unwrap());
    let mut buf = [0; 64];
    while !h.stop.load(Ordering::Acquire) {
        tokio::select! {
            _=h.shutdown.notified()=>break,
            got=sock.recv_from(&mut buf)=>match got{
                Ok((n,from)) if &buf[..n]==b"MOSTIK?3"=>{let _=sock.send_to(reply.as_bytes(),from).await;}
                Ok(_)=>(),Err(e)=>{warn!("Обнаружение: {e}");break}
            }
        }
    }
}
async fn scan(h: &Hub) -> Result<BTreeMap<String, Device>> {
    let sock = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0)).await?;
    sock.set_broadcast(true)?;
    let mut targets = HashSet::from([Ipv4Addr::BROADCAST]);
    for i in if_addrs::get_if_addrs()? {
        if !i.is_loopback() {
            if let if_addrs::IfAddr::V4(v) = i.addr {
                if let Some(b) = v.broadcast {
                    targets.insert(b);
                }
            }
        }
    }
    let mut found = BTreeMap::new();
    let mut buf = [0; 1536];
    for _ in 0..2 {
        for ip in &targets {
            let _ = sock.send_to(b"MOSTIK?3", (*ip, DISCO_PORT)).await;
        }
        let end = tokio::time::Instant::now() + Duration::from_millis(450);
        while let Ok(result) = tokio::time::timeout_at(end, sock.recv_from(&mut buf)).await {
            let (n, from) = result?;
            let Some(data) = buf[..n].strip_prefix(b"MOSTIK!") else {
                continue;
            };
            let Ok(b) = serde_json::from_slice::<Beacon>(data) else {
                continue;
            };
            if b.proto != msg::PROTO
                || b.fp == h.id.fp
                || !valid_id(&b.fp)
                || b.port == 0
                || found.len() >= 64
            {
                continue;
            }
            found.insert(
                b.fp.clone(),
                Device {
                    id: b.fp,
                    name: label(&b.name),
                    model: label(&b.model),
                    addr: SocketAddr::new(from.ip(), b.port).to_string(),
                    battery: -1,
                    ..Default::default()
                },
            );
        }
    }
    Ok(found)
}
async fn reconnect(h: Arc<Hub>) {
    let mut delay = 1;
    while !h.stop.load(Ordering::Acquire) {
        let missing = {
            let g = h.registry.lock().unwrap();
            g.book
                .records
                .values()
                .filter(|r| r.dial && g.links[&r.fp].st.lock().unwrap().peer.is_none())
                .cloned()
                .collect::<Vec<_>>()
        };
        let manual = h.scan.swap(false, Ordering::AcqRel);
        if h.cfg.fixed_addr.is_none() && (manual || !missing.is_empty()) {
            h.registry.lock().unwrap().searching = true;
            h.emit();
            let found = scan(&h).await.unwrap_or_default();
            {
                let mut g = h.registry.lock().unwrap();
                g.searching = false;
                g.found = found;
            }
            h.emit();
        }
        let idle = missing.is_empty();
        for r in missing {
            let addr = h
                .registry
                .lock()
                .unwrap()
                .found
                .get(&r.fp)
                .map(|d| d.addr.clone())
                .or(r.addr);
            if let Some(a) = addr.and_then(|a| a.parse().ok()) {
                dial(&h, r.fp, r.name, a, false);
            }
        }
        if idle {
            h.kick.notified().await;
            delay = 1;
            continue;
        }
        tokio::select! {
            _=tokio::time::sleep(Duration::from_secs(delay))=>delay=(delay*2).min(60),
            _=h.kick.notified()=>delay=1,
        }
    }
}

fn clip_hash(data: impl AsRef<[u8]>) -> u64 {
    let h = blake3::hash(data.as_ref());
    u64::from_le_bytes(h.as_bytes()[..8].try_into().unwrap())
}

fn image_ext(mime: &str) -> Option<&'static str> {
    match mime {
        "image/png" => Some("png"),
        "image/jpeg" => Some("jpg"),
        "image/webp" => Some("webp"),
        "image/gif" => Some("gif"),
        _ => None,
    }
}

/// Тип по сигнатуре: не доверяем заявленному mime.
fn sniff_image(d: &[u8]) -> &'static str {
    if d.starts_with(b"\x89PNG\r\n\x1a\n") {
        "image/png"
    } else if d.starts_with(&[0xff, 0xd8, 0xff]) {
        "image/jpeg"
    } else if d.len() > 12 && &d[..4] == b"RIFF" && &d[8..12] == b"WEBP" {
        "image/webp"
    } else if d.starts_with(b"GIF8") {
        "image/gif"
    } else {
        ""
    }
}
