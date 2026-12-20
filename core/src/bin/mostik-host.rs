//! Мост между AppKit и ядром. JSON по приватным stdin/stdout дочернего процесса.
use anyhow::{Context, Result};
use mostik_core::*;
use serde_json::{json, Value};
use std::{
    io::{self, BufRead},
    path::PathBuf,
    sync::Arc,
};
struct Output;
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
                name,
                path,
                ok,
                error,
                incoming,
                ..
            } => json!({"incoming":incoming,"name":name,"path":path,"ok":ok,"error":error}),
            Event::FileProgress {
                id,
                name,
                done,
                total,
                incoming,
            } => json!({"progress":id,"name":name,"done":done,"total":total,"incoming":incoming}),
            _ => return,
        };
        println!("{}", json!({"from":source,"event":event}));
    }
}
fn command(node: &Node, v: Value) -> Result<bool> {
    let field = |k: &str| v[k].as_str().unwrap_or_default().to_owned();
    let id = field("id");
    let value = field("value");
    let ok = match field("op").as_str() {
        "refresh" => {
            node.refresh();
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
        "active" => {
            node.set_active(value == "yes");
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
    let node = Node::start(
        Role::Server,
        Config {
            name: std::env::args().nth(1).unwrap_or_else(|| "Mac".into()),
            model: "macOS".into(),
            data_dir: home
                .join("Library/Application Support/Mostik")
                .to_string_lossy()
                .into(),
            cache_dir: home.join("Library/Caches/Mostik").to_string_lossy().into(),
            download_dir: home.join("Downloads/Мостик").to_string_lossy().into(),
            fixed_addr: None,
            album_dir: Some(home.join("Pictures/Мостик").to_string_lossy().into()),
        },
        Arc::new(Output),
        Some(tokio::runtime::Handle::current()),
    )?;
    Output.on_event(
        String::new(),
        Event::State {
            state: node.state(),
        },
    );
    for line in io::stdin().lock().lines() {
        match command(&node, serde_json::from_str(&line?)?) {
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
