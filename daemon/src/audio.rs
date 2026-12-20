//! «Звук ПК на устройстве» на Linux (PipeWire): виртуальный выход «Мостик» становится выходом
//! по умолчанию, поэтому колонки ПК молчат; его звук пишется pw-record и уходит на устройство.
//! Остановка возвращает прежний выход и удаляет виртуальный.
use std::{process::Stdio, sync::Arc, time::Duration};

use anyhow::{bail, Context, Result};
use mostik_core::Node;
use serde_json::Value;
use tokio::{io::AsyncReadExt, process::Command};

pub const RATE: u32 = 48000;
pub const CHANNELS: u8 = 2;
/// 10 мс s16 стерео.
const PACKET: usize = (RATE as usize / 100) * CHANNELS as usize * 2;
const SINK: &str = "mostik_audio";

/// Идущий сеанс: куда шлём и что вернуть при остановке.
pub struct Session {
    pub fp: String,
    previous: Option<String>,
    rec: tokio::process::Child,
}

/// Узлы PipeWire: (id, node.name, media.class).
async fn nodes() -> Vec<(u64, String, String)> {
    let Ok(out) = Command::new("pw-dump").stdin(Stdio::null()).stderr(Stdio::null()).output().await else { return vec![] };
    let Ok(all) = serde_json::from_slice::<Vec<Value>>(&out.stdout) else { return vec![] };
    all.iter()
        .filter_map(|o| {
            let props = o.get("info")?.get("props")?;
            Some((o.get("id")?.as_u64()?, props.get("node.name")?.as_str()?.to_owned(), props.get("media.class")?.as_str().unwrap_or("").to_owned()))
        })
        .collect()
}

async fn run(cmd: &str, args: &[&str]) -> Result<String> {
    let out = Command::new(cmd).args(args).stdin(Stdio::null()).output().await.with_context(|| format!("{cmd} не найден"))?;
    if !out.status.success() {
        bail!("{cmd}: {}", String::from_utf8_lossy(&out.stderr).trim());
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

/// Имя текущего выхода по умолчанию.
async fn default_sink() -> Option<String> {
    let text = run("wpctl", &["inspect", "@DEFAULT_AUDIO_SINK@"]).await.ok()?;
    text.lines()
        .find_map(|l| l.trim().trim_start_matches("* ").strip_prefix("node.name = "))
        .map(|v| v.trim().trim_matches('"').to_owned())
}

async fn set_default(name: &str) -> bool {
    match nodes().await.into_iter().find(|(_, n, c)| n == name && c == "Audio/Sink") {
        Some((id, _, _)) => run("wpctl", &["set-default", &id.to_string()]).await.is_ok(),
        None => false,
    }
}

/// Удалить виртуальный выход (в том числе оставшийся после сбоя).
pub async fn cleanup() {
    for (id, name, _) in nodes().await {
        if name == SINK {
            let _ = run("pw-cli", &["destroy", &id.to_string()]).await;
        }
    }
}

/// Включить: звук ПК уходит на устройство `fp` (оно уже согласилось через audio_start).
pub async fn start(node: Arc<Node>, fp: String, device: &str) -> Result<Session> {
    let previous = default_sink().await.filter(|n| n != SINK);
    cleanup().await;
    let desc = format!("Мостик · {}", device.replace(['"', '\\', '}', '{', '\n'], " "));
    run(
        "pw-cli",
        &[
            "create-node",
            "adapter",
            &format!(
                "{{ factory.name=support.null-audio-sink node.name={SINK} node.description=\"{desc}\" \
                 media.class=Audio/Sink audio.position=[FL FR] audio.rate={RATE} object.linger=true }}"
            ),
        ],
    )
    .await?;
    // Узел появляется не сразу.
    let mut ready = false;
    for _ in 0..20 {
        if set_default(SINK).await {
            ready = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    if !ready {
        cleanup().await;
        bail!("не удалось создать выход «Мостик» в PipeWire");
    }
    let mut rec = Command::new("pw-record")
        .args(["--target", SINK, "-P", "{ stream.capture.sink=true node.latency=480/48000 }"])
        .args(["--rate", &RATE.to_string(), "--channels", &CHANNELS.to_string(), "--format", "s16", "--raw", "-"])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .context("pw-record не найден")?;
    let mut out = rec.stdout.take().context("нет вывода pw-record")?;
    let target = fp.clone();
    tokio::spawn(async move {
        let mut buf = vec![0u8; PACKET];
        // Пакеты ровно по 10 мс: устройство получает их в темпе захвата.
        while out.read_exact(&mut buf).await.is_ok() {
            // audio_push не ждёт сети: пакет в очередь или мимо.
            if !node.audio_push(target.clone(), buf.clone()) {
                break;
            }
        }
    });
    Ok(Session { fp, previous, rec })
}

/// Остановить: вернуть прежний выход и убрать виртуальный.
pub async fn stop(mut s: Session) {
    let _ = s.rec.kill().await;
    if let Some(prev) = s.previous.as_deref() {
        set_default(prev).await;
    }
    cleanup().await;
}
