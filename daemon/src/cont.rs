//! Умный Handoff на ПК: что сейчас открыто и с какого места.
//! PDF — по Papers (открытый файл процесса и страница из его метаданных),
//! видео и звук — по MPRIS (Showtime и другие плееры; браузеры ведёт расширение).
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use mostik_core::Node;
use zbus::{zvariant::OwnedValue, Connection};

pub const PDF: u8 = 1;
pub const VIDEO: u8 = 2;
pub const AUDIO: u8 = 3;

const BROWSERS: [&str; 8] = ["chrom", "firefox", "yandex", "opera", "brave", "vivaldi", "edge", "epiphany"];
const AUDIO_EXT: [&str; 9] = ["mp3", "flac", "ogg", "oga", "opus", "m4a", "aac", "wav", "wma"];

#[derive(Clone, Debug)]
pub struct Player {
    pub name: String,
    pub path: PathBuf,
    pub track: Option<zbus::zvariant::OwnedObjectPath>,
    pub position_ms: u64,
    pub playing: bool,
    pub title: String,
}

/// file:///путь%20с%20пробелами → путь.
pub fn uri_path(uri: &str) -> Option<PathBuf> {
    let raw = uri.strip_prefix("file://")?;
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(b) = u8::from_str_radix(std::str::from_utf8(&bytes[i + 1..i + 3]).ok()?, 16) {
                out.push(b);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    use std::os::unix::ffi::OsStringExt;
    Some(PathBuf::from(std::ffi::OsString::from_vec(out)))
}

fn kind_of(path: &Path) -> u8 {
    let ext = path.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
    if AUDIO_EXT.contains(&ext.as_str()) { AUDIO } else { VIDEO }
}

/// Вызов D-Bus с пределом: зависший плеер не должен останавливать наблюдателя.
const CALL: Duration = Duration::from_millis(1500);

async fn prop<T: TryFrom<OwnedValue>>(c: &Connection, name: &str, prop: &str) -> Option<T> {
    let body = ("org.mpris.MediaPlayer2.Player", prop);
    let call = c.call_method(
            Some(name),
            "/org/mpris/MediaPlayer2",
            Some("org.freedesktop.DBus.Properties"),
            "Get",
        &body,
    );
    let reply = tokio::time::timeout(CALL, call).await.ok()?.ok()?;
    let v: OwnedValue = reply.body().deserialize::<zbus::zvariant::Value>().ok()?.try_into().ok()?;
    T::try_from(v).ok()
}

/// Плееры (кроме браузеров), играющие локальный файл.
pub async fn players(c: &Connection) -> Vec<Player> {
    let list = c.call_method(Some("org.freedesktop.DBus"), "/org/freedesktop/DBus", Some("org.freedesktop.DBus"), "ListNames", &());
    let Ok(Ok(reply)) = tokio::time::timeout(CALL, list).await else {
        return vec![];
    };
    let names: Vec<String> = reply.body().deserialize().unwrap_or_default();
    let mut out = Vec::new();
    for name in names.into_iter().filter(|n| n.starts_with("org.mpris.MediaPlayer2.")) {
        let lower = name.to_lowercase();
        if BROWSERS.iter().any(|b| lower.contains(b)) {
            continue;
        }
        let Some(meta) = prop::<HashMap<String, OwnedValue>>(c, &name, "Metadata").await else { continue };
        let url = meta.get("xesam:url").and_then(|v| String::try_from(v.try_clone().ok()?).ok()).unwrap_or_default();
        let Some(path) = uri_path(&url).filter(|p| p.is_file()) else { continue };
        let title = meta.get("xesam:title").and_then(|v| String::try_from(v.try_clone().ok()?).ok()).unwrap_or_default();
        let track = meta
            .get("mpris:trackid")
            .and_then(|v| zbus::zvariant::OwnedObjectPath::try_from(v.try_clone().ok()?).ok());
        let status: String = prop(c, &name, "PlaybackStatus").await.unwrap_or_default();
        let position: i64 = prop(c, &name, "Position").await.unwrap_or(0);
        // Showtime после перемотки на паузе пишет «Stopped», хотя файл открыт на месте.
        if status.is_empty() || (status == "Stopped" && position <= 0) {
            continue;
        }
        out.push(Player { name, path, track, position_ms: (position.max(0) / 1000) as u64, playing: status == "Playing", title });
    }
    out
}

/// PDF, открытые в Papers (по дескрипторам процесса).
fn papers_documents() -> Vec<PathBuf> {
    let mut out = Vec::new();
    let Ok(procs) = std::fs::read_dir("/proc") else { return out };
    for p in procs.flatten() {
        let pid = p.path();
        if std::fs::read_to_string(pid.join("comm")).map(|c| c.trim() == "papers").unwrap_or(false) {
            for fd in std::fs::read_dir(pid.join("fd")).into_iter().flatten().flatten() {
                if let Ok(target) = std::fs::read_link(fd.path()) {
                    let pdf = target.extension().is_some_and(|e| e.eq_ignore_ascii_case("pdf"));
                    if pdf && target.is_file() && !out.contains(&target) {
                        out.push(target);
                    }
                }
            }
        }
    }
    out
}

/// Текущая страница документа в Papers (с 0); Papers сам пишет её в метаданные файла.
async fn papers_page(path: &Path) -> Option<u64> {
    let run = tokio::process::Command::new("gio").args(["info", "-a", "metadata::papers::page"]).arg(path).kill_on_drop(true).output();
    let out = tokio::time::timeout(Duration::from_secs(3), run).await.ok()?.ok()?;
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .find_map(|l| l.trim().strip_prefix("metadata::papers::page:"))
        .and_then(|v| v.trim().parse().ok())
}

#[derive(Clone, Debug, PartialEq)]
struct Offer {
    kind: u8,
    path: PathBuf,
    title: String,
    position: u64,
    playing: bool,
}

/// Наблюдатель: раз в 2 с решает, что предложить устройствам, и рассылает только изменения.
pub async fn watch(node: Arc<Node>, dbus: Connection, current: Arc<Mutex<Option<PathBuf>>>) {
    // Когда последний раз менялось: путь → (позиция, момент).
    let mut seen: HashMap<PathBuf, (u64, bool, Instant)> = HashMap::new();
    let mut sent: Option<(Offer, Instant)> = None;
    let mut peers = 0usize;
    loop {
        tokio::time::sleep(Duration::from_secs(2)).await;
        let online = node.state().devices.iter().filter(|d| d.paired && d.connected).count();
        let mut candidates: Vec<Offer> = Vec::new();
        for p in players(&dbus).await {
            let title = if p.title.is_empty() { name_of(&p.path) } else { p.title.clone() };
            candidates.push(Offer { kind: kind_of(&p.path), path: p.path, title, position: p.position_ms, playing: p.playing });
        }
        for path in papers_documents() {
            if let Some(page) = papers_page(&path).await {
                candidates.push(Offer { kind: PDF, title: name_of(&path), path, position: page, playing: false });
            }
        }
        let now = Instant::now();
        for o in &candidates {
            let e = seen.entry(o.path.clone()).or_insert((o.position, o.playing, now));
            // Видео во время игры движется само; «изменением» считаем перемотку, паузу и страницы.
            let jumped = if o.playing { false } else { e.0 != o.position };
            if jumped || e.1 != o.playing {
                *e = (o.position, o.playing, now);
            }
            e.0 = o.position;
        }
        seen.retain(|p, _| candidates.iter().any(|o| o.path == *p));
        // Играющее — главное; иначе то, с чем работали последним.
        let best = candidates
            .iter()
            .find(|o| o.playing)
            .or_else(|| candidates.iter().max_by_key(|o| seen.get(&o.path).map(|s| s.2)))
            .cloned();
        let resend = online > peers;
        peers = online;
        match best {
            Some(o) => {
                let due = match &sent {
                    None => true,
                    Some((s, at)) => {
                        let expected = if s.playing { s.position + at.elapsed().as_millis() as u64 } else { s.position };
                        resend
                            || s.kind != o.kind
                            || s.path != o.path
                            || s.playing != o.playing
                            || (o.kind == PDF && s.position != o.position)
                            || (o.kind != PDF && o.position.abs_diff(expected) > 3000)
                            || (o.playing && at.elapsed() > Duration::from_secs(15))
                    }
                };
                if due {
                    if sent.as_ref().is_none_or(|(s, _)| s.path != o.path) {
                        eprintln!("handoff: предлагаю {}", o.path.display());
                    }
                    node.continue_offer(o.kind, o.path.to_string_lossy().into(), o.title.clone(), o.position, o.playing);
                    *current.lock().unwrap() = Some(o.path.clone());
                    sent = Some((o, Instant::now()));
                }
            }
            None if sent.is_some() || resend => {
                if sent.take().is_some() {
                    node.continue_offer(0, String::new(), String::new(), 0, false);
                }
                *current.lock().unwrap() = None;
            }
            None => {}
        }
    }
}

fn name_of(p: &Path) -> String {
    p.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()
}

async fn player_for(c: &Connection, path: &Path) -> Option<Player> {
    players(c).await.into_iter().find(|p| p.path == path)
}

async fn player_call(c: &Connection, name: &str, method: &str, body: &(impl serde::Serialize + zbus::zvariant::DynamicType)) {
    let call = c.call_method(Some(name), "/org/mpris/MediaPlayer2", Some("org.mpris.MediaPlayer2.Player"), method, body);
    let _ = tokio::time::timeout(CALL, call).await;
}

/// Сосед открыл предложенное: видео на ПК — на паузу.
pub async fn taken(c: &Connection, path: &Path) {
    if let Some(p) = player_for(c, path).await.filter(|p| p.playing) {
        player_call(c, &p.name, "Pause", &()).await;
    }
}

/// Вернуть сюда с устройства: открыть на нужной странице или с нужной секунды.
pub async fn open_back(c: &Connection, kind: u8, path: &Path, position: u64, playing: bool) {
    let file = path.to_string_lossy().into_owned();
    if kind == PDF {
        crate::spawn_detached("papers", &[&format!("--page-index={}", position + 1), &file]);
        return;
    }
    if player_for(c, path).await.is_none() {
        if kind == VIDEO {
            crate::spawn_detached("showtime", &["--new-window", &file]);
        } else {
            crate::spawn_detached("xdg-open", &[&file]);
        }
    }
    // Плеер появляется не сразу: ждём его в MPRIS, затем перематываем.
    for _ in 0..40 {
        if let Some(p) = player_for(c, path).await {
            if let Some(track) = p.track.clone() {
                player_call(c, &p.name, "SetPosition", &(track, (position * 1000) as i64)).await;
            }
            player_call(c, &p.name, if playing { "Play" } else { "Pause" }, &()).await;
            return;
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
}

#[test]
fn file_uris_decode_spaces_and_cyrillic() {
    assert_eq!(uri_path("file:///home/a/%D0%9C%D1%8B%20b.mp4").unwrap(), PathBuf::from("/home/a/Мы b.mp4"));
    assert_eq!(uri_path("file:///x%2"), Some(PathBuf::from("/x%2")));
    assert!(uri_path("https://example.org/a.mp4").is_none());
    assert_eq!(kind_of(Path::new("/a/песня.FLAC")), AUDIO);
    assert_eq!(kind_of(Path::new("/a/фильм.mkv")), VIDEO);
}
