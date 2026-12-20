//! «Уведомления там, где вы работаете».
//!
//! ПК сообщает соседям, работают ли за ним (экран не заблокирован, ввод за последние 2 минуты),
//! и слушает уведомления других программ ПК, чтобы переслать их на устройство, за которым вы сейчас.

use std::collections::HashMap;

use futures_util::StreamExt;
use zbus::{fdo::MonitoringProxy, message::Type, MatchRule, MessageStream};

/// Без ввода дольше этого — человек отошёл от ПК.
pub const IDLE_MS: u64 = 120_000;

/// Работают ли сейчас за ПК. Нет Mutter (не GNOME) — считаем, что работают: ничего не уводим с ПК.
pub async fn pc_active(dbus: &zbus::Connection) -> bool {
    let idle = dbus
        .call_method(
            Some("org.gnome.Mutter.IdleMonitor"),
            "/org/gnome/Mutter/IdleMonitor/Core",
            Some("org.gnome.Mutter.IdleMonitor"),
            "GetIdletime",
            &(),
        )
        .await
        .ok()
        .and_then(|m| m.body().deserialize::<u64>().ok());
    let locked = dbus
        .call_method(Some("org.gnome.ScreenSaver"), "/org/gnome/ScreenSaver", Some("org.gnome.ScreenSaver"), "GetActive", &())
        .await
        .ok()
        .and_then(|m| m.body().deserialize::<bool>().ok())
        .unwrap_or(false);
    !locked && idle.is_none_or(|ms| ms < IDLE_MS)
}

#[derive(Debug)]
pub struct PcNotif {
    pub id: u32,
    pub app: String,
    pub title: String,
    pub body: String,
}

#[derive(Debug)]
pub enum Seen {
    Posted(PcNotif),
    Closed(u32),
}

/// Текст уведомления без разметки GNOME (<b>, <a href>…) и сущностей.
pub fn plain(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut tag = false;
    for c in s.chars() {
        match c {
            '<' => tag = true,
            '>' if tag => tag = false,
            _ if !tag => out.push(c),
            _ => {}
        }
    }
    out.replace("&lt;", "<").replace("&gt;", ">").replace("&quot;", "\"").replace("&apos;", "'").replace("&#39;", "'").replace("&amp;", "&")
}

#[test]
fn plain_strips_markup() {
    assert_eq!(plain("<b>Анна</b>: привет &amp; пока <a href=\"x\">ссылка</a>"), "Анна: привет & пока ссылка");
    assert_eq!(plain("2 &lt; 3"), "2 < 3");
}

type Notify = (String, u32, String, String, String, Vec<String>, HashMap<String, zbus::zvariant::OwnedValue>, i32);

/// Слушать уведомления программ ПК: вызов Notify, ответ с номером, закрытие.
/// Отдельное соединение-монитор: оно только читает шину.
pub async fn watch(tx: tokio::sync::mpsc::Sender<Seen>) -> anyhow::Result<()> {
    let conn = zbus::connection::Builder::session()?.build().await?;
    let rules = [
        MatchRule::builder().msg_type(Type::MethodCall).interface("org.freedesktop.Notifications")?.member("Notify")?.build(),
        MatchRule::builder().msg_type(Type::MethodReturn).sender("org.freedesktop.Notifications")?.build(),
        MatchRule::builder().msg_type(Type::Signal).interface("org.freedesktop.Notifications")?.member("NotificationClosed")?.build(),
    ];
    MonitoringProxy::new(&conn).await?.become_monitor(&rules, 0).await?;
    let mut stream = MessageStream::from(conn);
    // (кто вызвал, номер вызова) → уведомление, ждущее номер от GNOME
    let mut calls: HashMap<(String, u32), PcNotif> = HashMap::new();
    while let Some(m) = stream.next().await {
        let Ok(m) = m else { continue };
        let h = m.header();
        match m.message_type() {
            Type::MethodCall => {
                let Ok((app, _, _, title, body, _, hints, _)) = m.body().deserialize::<Notify>() else { continue };
                let flag = |k: &str| hints.get(k).and_then(|v| bool::try_from(v).ok()).unwrap_or(false);
                let urgency = hints.get("urgency").and_then(|v| u8::try_from(v).ok()).unwrap_or(1);
                // Свои (Мостик) не пересылаем обратно; тихие и мимолётные — тоже.
                if app == "Мостик" || urgency == 0 || flag("transient") || (title.trim().is_empty() && body.trim().is_empty()) {
                    continue;
                }
                let Some(sender) = h.sender() else { continue };
                if calls.len() > 64 {
                    calls.clear();
                }
                calls.insert(
                    (sender.to_string(), h.primary().serial_num().get()),
                    PcNotif { id: 0, app, title: plain(&title), body: plain(&body) },
                );
            }
            Type::MethodReturn => {
                let (Some(dest), Some(serial)) = (h.destination(), h.reply_serial()) else { continue };
                let Some(mut n) = calls.remove(&(dest.to_string(), serial.get())) else { continue };
                if let Ok(id) = m.body().deserialize::<u32>() {
                    n.id = id;
                    tx.send(Seen::Posted(n)).await?;
                }
            }
            Type::Signal => {
                if let Ok((id, _)) = m.body().deserialize::<(u32, u32)>() {
                    tx.send(Seen::Closed(id)).await?;
                }
            }
            _ => {}
        }
    }
    Ok(())
}
