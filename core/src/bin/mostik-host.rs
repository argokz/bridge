//! Мост между AppKit и ядром. JSON по приватным stdin/stdout дочернего процесса.
use anyhow::{Context, Result};
use mostik_core::*;
use serde_json::{json, Value};
use std::{
    io::{self, BufRead, Read},
    path::PathBuf,
    sync::Arc,
};
/// Наибольший кадр от Swift (как в ядре: 4К I-кадр с запасом).
const MAX_FRAME: usize = 8 << 20;
struct Output;
/// Экран устройства → Swift: строка-заголовок {"from","event":{"screen_frame":длина,"session"}}, за ней байты H.264.
struct ScreenSink {
    fp: String,
    session: u64,
}
/// Заголовок и байты за ним — одной неделимой записью: видео и звук пишут из разных потоков.
fn binary(head: Value, data: &[u8]) {
    use io::Write;
    let mut out = io::stdout().lock();
    let _ = writeln!(out, "{head}").and_then(|_| out.write_all(data)).and_then(|_| out.flush());
}
/// Звук к экрану устройства → Swift: {"screen_sound":длина,"session"} и байты PCM; отказ — {"screen_sound_end":причина}.
impl AudioSink for ScreenSink {
    fn on_audio(&self, pcm: Vec<u8>) {
        binary(json!({"from":self.fp,"event":{"screen_sound":pcm.len(),"session":self.session}}), &pcm);
    }
    fn on_end(&self, reason: String) {
        println!("{}", json!({"from":self.fp,"event":{"screen_sound_end":reason,"session":self.session}}));
    }
}
impl VideoSink for ScreenSink {
    fn on_frame(&self, data: Vec<u8>, _pts_us: u64) {
        binary(json!({"from":self.fp,"event":{"screen_frame":data.len(),"session":self.session}}), &data);
    }
    fn on_end(&self, reason: String) {
        println!("{}", json!({"from":self.fp,"event":{"screen_end":reason,"session":self.session}}));
    }
}
impl Events for Output {
    fn on_event(&self, source: String, e: Event) {
        let event = match e {
            Event::ShelfChanged => json!({"refresh_shelf":true}),
            Event::State { state } => json!({"state":state}),
            Event::Error { message } => json!({"error":message}),
            Event::Clip { text } => json!({"clip":text}),
            Event::ClipImage { path, .. } => json!({"clip_image":path}),
            Event::Activity { url, title } => json!({"handoff":url,"label":title}),
            Event::ClipReq => json!({"request":true}),
            Event::Url { url } => json!({"url":url}),
            Event::Notif { n } => json!({"notif":{
                "key":n.key,"app":n.app,"title":n.title,"text":n.text,"icon":n.icon_path,
                "actions":n.actions.iter().map(|a| json!({"title":a.title,"reply":a.reply})).collect::<Vec<_>>(),
            }}),
            Event::NotifRm { key } => json!({"remove":key}),
            Event::NotifSync { keys } => json!({"notif_sync":keys}),
            Event::FileDone {
                id,
                name,
                path,
                ok,
                error,
                incoming,
            } => json!({"id":id,"incoming":incoming,"name":name,"path":path,"ok":ok,"error":error}),
            Event::FileProgress {
                id,
                name,
                done,
                total,
                incoming,
            } => json!({"progress":id,"name":name,"done":done,"total":total,"incoming":incoming}),
            // «Экран Mac на планшете»: запрос и ввод с планшета, кадры шлёт Swift (команда frame).
            // Режим 2 (экран самого устройства) — просьба к телефону, не к Mac.
            Event::DeskRequest { mode, width, height, fps, kbps } if mode < 2 => {
                json!({"desk":{"mode":mode,"width":width,"height":height,"fps":fps,"kbps":kbps}})
            }
            Event::DeskTurnFailed { turn, reason } => json!({"screen_turn_failed":reason,"turn":turn}),
            Event::DeskLock { state, kind, reason } => json!({"screen_lock":{"state":state,"kind":kind,"reason":reason}}),
            Event::DeskStopped => json!({"desk_stop":true}),
            Event::DeskTouch { slot, phase, x, y } => json!({"desk_touch":[slot, phase, x, y]}),
            Event::DeskKey { keysym, down } => json!({"desk_key":[keysym, down]}),
            Event::DeskScroll { dx, dy } => json!({"desk_scroll":[dx, dy]}),
            Event::DeskPointer { dx, dy } => json!({"desk_pointer":[dx, dy]}),
            Event::DeskButton { button, down } => json!({"desk_button":[button, down]}),
            // «Клавиатура и мышь»: ответы устройства (ready/off) на пакеты перехода через край.
            Event::Edge { packet } => json!({"edge":packet}),
            // Устройство вернуло звук (или связь прервалась): колонки Mac снова звучат.
            Event::AudioStopped => json!({"audio_stop":true}),
            // «Продолжить»: устройство вернуло файл Mac (открыть здесь с той же точки) или открыло предложенное.
            Event::Continue { back: true, kind, path, position, playing, .. } if kind != 0 => {
                json!({"continue_back":{"kind":kind,"path":path,"position":position,"playing":playing}})
            }
            Event::ContinueTaken { path, .. } => json!({"continue_taken":path}),
            // mostik/13: что играет на телефоне (обложка — во временном файле: JSON с картинкой тяжёл), звонок, «Не беспокоить».
            Event::Media { app, title, artist, album, duration_ms, position_ms, playing, art } => {
                let art = if art.is_empty() {
                    String::new()
                } else {
                    static N: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
                    let n = N.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    let path = std::env::temp_dir().join(format!("mostik-art-{}-{n}", std::process::id()));
                    std::fs::write(&path, &art).map(|_| path.to_string_lossy().into_owned()).unwrap_or_default()
                };
                json!({"media":{"app":app,"title":title,"artist":artist,"album":album,"duration_ms":duration_ms,
                                "position_ms":position_ms,"playing":playing,"art":art}})
            }
            Event::Call { state, number, name } => json!({"call":{"state":state,"number":number,"name":name}}),
            Event::Dnd { on } => json!({"dnd":on}),
            _ => return,
        };
        println!("{}", json!({"from":source,"event":event}));
    }
}
/// Секретный префикс путей WebDAV-шлюза. Хранится, чтобы подключённые в Finder папки жили между запусками.
fn dav_token(dir: &std::path::Path) -> Result<String> {
    use std::os::unix::fs::OpenOptionsExt;
    let path = dir.join("dav-token");
    if let Ok(t) = std::fs::read_to_string(&path) {
        let t = t.trim().to_owned();
        if t.len() >= 32 && t.bytes().all(|b| b.is_ascii_alphanumeric()) {
            return Ok(t);
        }
    }
    let mut raw = [0u8; 16];
    getrandom::fill(&mut raw).map_err(|e| anyhow::anyhow!("{e}"))?;
    let token: String = raw.iter().map(|b| format!("{b:02x}")).collect();
    std::fs::create_dir_all(dir)?;
    let mut f = std::fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&path)?;
    std::io::Write::write_all(&mut f, token.as_bytes())?;
    Ok(token)
}
fn command(node: &Arc<Node>, dav: Option<&dav::Gateway>, v: Value) -> Result<bool> {
    let field = |k: &str| v[k].as_str().unwrap_or_default().to_owned();
    let id = field("id");
    let value = field("value");
    let ok = match field("op").as_str() {
        "refresh" => {
            node.refresh();
            true
        }
        "state" => {
            node.emit_state();
            true
        }
        "pair" => node.pair_request(id),
        "consent" => node.pair_respond(id, value == "yes"),
        "forget" => node.unpair(id),
        "folder" => node.set_folder(id, value),
        "clip" => node.send_clip(id, value),
        "request" => node.request_clip(id),
        "ring" => node.ring(id),
        "url" => node.send_url(id, value),
        "shelf" => {
            let shelf: Value = serde_json::from_str(&node.shelf_json())?;
            println!("{}", json!({"from":"","event":{"shelf":shelf}}));
            true
        }
        "favorite" => node.set_favorite(id, value == "yes"),
        "note" => node.post_note(id, value),
        "edit" => node.edit_shelf(value, id),
        "received-clip" => {
            node.remember_item(id, value, String::new(), true);
            true
        }
        "received-file" | "sent-file" => {
            let name = PathBuf::from(&value)
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned();
            node.remember_item(id, name, value, field("op") == "received-file");
            true
        }
        "file" => node.send_file_path(id, value) != 0,
        "autoclip" => node.set_autoclip(id, value == "yes"),
        // Автобуфер: ядро само решает, кому отправить, и отсекает эхо и секреты.
        "clip-changed" => {
            node.clip_changed(value);
            true
        }
        // Картинка из буфера: Swift кладёт её во временный файл, служба читает и удаляет.
        "clip-image" => {
            let data = std::fs::read(&value);
            let _ = std::fs::remove_file(&value);
            let data = data?;
            let mime = field("mime");
            if id.is_empty() {
                node.clip_image_changed(mime, data);
                true
            } else {
                node.send_clip_image(id, mime, data)
            }
        }
        "notif-action" => node.notif_action(id, value, field("index").parse()?),
        "notif-reply" => node.notif_reply(id, value, field("index").parse()?, field("text")),
        "notif-dismiss" => node.notif_dismiss(id, value),
        "file-share" => node.set_file_share(id, value.parse()?),
        "shared-folders" => {
            node.set_shared_folders(serde_json::from_str(&value)?);
            true
        }
        "scan" => node.request_scan(id),
        // Память устройства в Finder: адрес его папки на локальном шлюзе.
        "files-uri" => {
            let gateway = dav.context("Шлюз файлов не запущен")?;
            anyhow::ensure!(
                node.state().devices.iter().any(|d| d.id == id && d.paired && d.remote_files > 0),
                "Устройство не открыло свои файлы"
            );
            println!("{}", json!({"from":id,"event":{"files_uri":gateway.device_uri(&id, "http")}}));
            true
        }
        "active" => {
            node.set_active(value == "yes");
            true
        }
        // Пакеты перехода идут потоком: потерянный (устройство ушло) — не ошибка, следующий ping всё уточнит.
        // «Звук Mac на устройстве»: 48 кГц стерео, пакеты приходят командой pcm.
        "audio-start" => {
            // Не вышло — одно событие с причиной (без общей ошибки): Mac вернёт звук на колонки.
            if !node.audio_start(id.clone(), 48000, 2) {
                println!("{}", json!({"from":id,"event":{"audio_stop":true,"failed":true}}));
            }
            true
        }
        // Предложить устройствам продолжить открытое на Mac (kind 0 — снять предложение).
        "continue-offer" => {
            let num = |k: &str| v[k].as_u64().unwrap_or(0);
            node.continue_offer(num("kind").min(3) as u8, value, field("title"), num("position"), v["playing"] == true);
            true
        }
        // mostik/13: управление плеером и звонком телефона, «Не беспокоить» Mac.
        // Медиаклавиша, нажатая, пока телефон уходит со связи, — не повод для ошибки на экране.
        "media-control" => {
            let _ = node.media_control(id, field("action").parse()?, v["position"].as_u64().unwrap_or(0));
            true
        }
        "call-control" => node.call_control(id, field("action").parse()?),
        // Экран устройства в окне Mac (mostik/14): кадры и конец показа — через ScreenSink.
        "screen-start" => {
            let num = |k: &str| v[k].as_u64().unwrap_or(0);
            let session = num("session");
            let sink = Arc::new(ScreenSink { fp: id.clone(), session });
            if !node.screen_start(id, num("width") as u32, num("height") as u32, num("fps") as u32, num("kbps") as u32, sink.clone()) {
                VideoSink::on_end(&*sink, "Устройство не на связи или его «Мостик» не умеет показывать экран".into());
            }
            true
        }
        "screen-stop" => {
            node.desk_stop(id);
            true
        }
        // Качество и поворот открытого экрана (mostik/16). Окно успели закрыть — не ошибка.
        "screen-quality" => {
            let num = |k: &str| v[k].as_u64().unwrap_or(0) as u32;
            node.screen_quality(id, num("width"), num("height"), num("fps"), num("kbps"));
            true
        }
        "screen-turn" => {
            node.screen_turn(id, v["turn"].as_u64().unwrap_or(0).min(2) as u8);
            true
        }
        // Разблокировать показанное устройство (mostik/17): код только передаётся дальше.
        "screen-unlock" => {
            node.screen_unlock(id, field("secret"));
            true
        }
        // Звук к открытому экрану (mostik/15).
        "screen-sound" => {
            if v["on"] == true {
                let sink = Arc::new(ScreenSink { fp: id.clone(), session: v["session"].as_u64().unwrap_or(0) });
                if !node.screen_sound_start(id, sink.clone()) {
                    AudioSink::on_end(&*sink, "Экран закрыт или «Мостик» на устройстве старый".into());
                }
            } else {
                node.screen_sound_stop(id);
            }
            true
        }
        // Ввод идёт потоком: потерянный (устройство ушло) — не ошибка.
        "screen-touch" => {
            let num = |k: &str| v[k].as_f64().unwrap_or(0.0) as f32;
            node.desk_touch(id, 0, v["phase"].as_u64().unwrap_or(2).min(2) as u8, num("x"), num("y"));
            true
        }
        "screen-key" => {
            node.desk_key(id, v["keysym"].as_u64().unwrap_or(0) as u32, v["down"] == true);
            true
        }
        // Список устройств, с которыми синхронизируется «Не беспокоить», — в поле to (JSON-массив).
        "dnd" => {
            let to: Vec<String> = serde_json::from_str(&field("to")).unwrap_or_default();
            node.set_dnd(to, value == "yes");
            true
        }
        "audio-stop" => {
            node.audio_stop(id);
            true
        }
        // Расширение браузера: открытая вкладка — «Продолжить с Mac» на устройствах (пустая ссылка — снять).
        "activity" => {
            node.set_activity(value, field("title"));
            true
        }
        "edge" => {
            let _ = node.send_edge(id, value);
            true
        }
        // Показ экрана закончен на Mac (закрыли или ошибка): планшет выходит из режима.
        "desk-end" => {
            node.desk_end(id, value);
            true
        }
        "shutdown" => return Ok(false),
        _ => anyhow::bail!("Неизвестная команда"),
    };
    anyhow::ensure!(
        ok,
        "Действие недоступно. Проверьте соединение и доступ к файлу."
    );
    Ok(true)
}
#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() -> Result<()> {
    let home = PathBuf::from(std::env::var_os("HOME").context("HOME")?);
    let data_dir = home.join("Library/Application Support/Mostik");
    let node = Node::start(
        Role::Server,
        Config {
            name: std::env::args().nth(1).unwrap_or_else(|| "Mac".into()),
            model: "macOS".into(),
            data_dir: data_dir.to_string_lossy().into(),
            cache_dir: home.join("Library/Caches/Mostik").to_string_lossy().into(),
            download_dir: home.join("Downloads/Мостик").to_string_lossy().into(),
            fixed_addr: None,
            album_dir: Some(home.join("Pictures/Мостик").to_string_lossy().into()),
        },
        Arc::new(Output),
        Some(tokio::runtime::Handle::current()),
    )?;
    let gateway = dav_token(&data_dir)
        .and_then(|t| dav::start(node.clone(), 47822, t))
        .map_err(|e| eprintln!("файлы устройств: {e:#}"))
        .ok();
    Output.on_event(
        String::new(),
        Event::State {
            state: node.state(),
        },
    );
    let mut stdin = io::stdin().lock();
    let mut line = String::new();
    loop {
        line.clear();
        if stdin.read_line(&mut line)? == 0 {
            break;
        }
        let v: Value = serde_json::from_str(&line)?;
        // Кадр видео (frame) или звук (pcm) для устройства: за строкой-заголовком идут `len` байт.
        if v["op"] == "frame" || v["op"] == "pcm" {
            let len = v["len"].as_u64().unwrap_or(0) as usize;
            if len > MAX_FRAME {
                // Ядро такой кадр всё равно не отправит: пропускаем, не сбивая разбор трубы.
                io::copy(&mut (&mut stdin).take(len as u64), &mut io::sink())?;
                continue;
            }
            let mut data = vec![0u8; len];
            stdin.read_exact(&mut data)?;
            let id = v["id"].as_str().unwrap_or_default().to_owned();
            if v["op"] == "pcm" {
                node.audio_push(id, data);
            } else {
                node.desk_frame(id, data, v["pts"].as_u64().unwrap_or(0));
            }
            continue;
        }
        match command(&node, gateway.as_ref(), v) {
            Ok(false) => break,
            Ok(true) => (),
            Err(e) => Output.on_event(
                String::new(),
                Event::Error {
                    message: e.to_string(),
                },
            ),
        }
    }
    node.shutdown();
    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
    Ok(())
}
