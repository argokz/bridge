//! «Экран компьютера» для планшета: сеанс GNOME (Mutter RemoteDesktop + ScreenCast).
//! Режим 0 — новый виртуальный монитор (второй экран), 1 — основной монитор (управление ПК).
//! Кадры кодирует GStreamer на видеокарте (NVENC → VA-API → x264), ядро отправляет их по QUIC,
//! касания/клавиши/прокрутка с планшета вводятся в тот же сеанс.
use std::{collections::HashMap, process::Stdio, sync::Arc, time::Duration};

use anyhow::{bail, Context, Result};
use futures_util::StreamExt;
use mostik_core::Node;
use tokio::{
    io::AsyncReadExt,
    process::{Child, Command},
    time::timeout,
};
use zbus::zvariant::{OwnedObjectPath, Value};

const RD: &str = "org.gnome.Mutter.RemoteDesktop";
const SC: &str = "org.gnome.Mutter.ScreenCast";

pub struct Session {
    rd: zbus::Proxy<'static>,
    stream: OwnedObjectPath,
    pub width: u32,
    pub height: u32,
    child: Child,
}

/// Лучший доступный кодировщик H.264 с минимальной задержкой: без B-кадров и упреждения,
/// буфер VBV на один кадр, AUD в каждом кадре. NVENC берёт BGRx от GNOME сам — без перевода цвета на CPU.
async fn encoder(kbps: u32, fps: u32) -> String {
    let has = |name: &'static str| async move {
        Command::new("gst-inspect-1.0").arg(name).stdout(Stdio::null()).stderr(Stdio::null()).status().await.is_ok_and(|s| s.success())
    };
    let gop = fps * 2;
    let vbv = (kbps / fps.max(1)).max(100);
    if has("nvh264enc").await {
        format!("nvh264enc preset=p1 tune=ultra-low-latency rc-mode=cbr bitrate={kbps} vbv-buffer-size={vbv} gop-size={gop} zerolatency=true bframes=0 rc-lookahead=0 aud=true")
    } else if has("vah264enc").await {
        format!("videoconvert ! video/x-raw,format=NV12 ! vah264enc rate-control=cbr bitrate={kbps} cpb-size={vbv} key-int-max={gop} b-frames=0 aud=true")
    } else {
        format!("videoconvert ! video/x-raw,format=NV12 ! x264enc tune=zerolatency speed-preset=ultrafast bitrate={kbps} vbv-buf-capacity={} key-int-max={gop} aud=true", 1000 / fps.max(1))
    }
}

impl Session {
    #[allow(clippy::too_many_arguments)]
    pub async fn start(dbus: &zbus::Connection, node: Arc<Node>, fp: String, mode: u8, width: u32, height: u32, fps: u32, kbps: u32) -> Result<Session> {
        let rd_mgr = zbus::Proxy::new(dbus, RD, "/org/gnome/Mutter/RemoteDesktop", RD).await?;
        let rd_path: OwnedObjectPath = rd_mgr.call("CreateSession", &()).await.context("GNOME не дал создать сеанс удалённого рабочего стола")?;
        let rd = zbus::Proxy::new(dbus, RD, rd_path.clone(), "org.gnome.Mutter.RemoteDesktop.Session").await?;
        let rd_id: String = rd.get_property("SessionId").await?;

        let sc_mgr = zbus::Proxy::new(dbus, SC, "/org/gnome/Mutter/ScreenCast", SC).await?;
        let opts: HashMap<&str, Value> = HashMap::from([("remote-desktop-session-id", Value::from(rd_id))]);
        let sc_path: OwnedObjectPath = sc_mgr.call("CreateSession", &(opts,)).await?;
        let sc = zbus::Proxy::new(dbus, SC, sc_path, "org.gnome.Mutter.ScreenCast.Session").await?;
        // Курсор встраиваем в кадр: на планшете он виден, когда ПК управляют мышью.
        let stream: OwnedObjectPath = if mode == 0 {
            let p: HashMap<&str, Value> = HashMap::from([("cursor-mode", Value::U32(1)), ("is-platform", Value::Bool(true))]);
            sc.call("RecordVirtual", &(p,)).await.context("Виртуальный монитор не создан")?
        } else {
            let p: HashMap<&str, Value> = HashMap::from([("cursor-mode", Value::U32(1))]);
            sc.call("RecordMonitor", &("", p)).await.context("Основной монитор недоступен")?
        };
        let st = zbus::Proxy::new(dbus, SC, stream.clone(), "org.gnome.Mutter.ScreenCast.Stream").await?;
        let mut added = st.receive_signal("PipeWireStreamAdded").await?;
        rd.call_method("Start", &()).await?;
        let msg = timeout(Duration::from_secs(5), added.next()).await?.context("нет потока PipeWire")?;
        let (node_id,): (u32,) = msg.body().deserialize()?;

        // Второй экран — размер планшета (Mutter создаёт монитор под запрошенный формат); основной — как есть.
        let caps = if mode == 0 {
            format!("video/x-raw,width={width},height={height},max-framerate={fps}/1")
        } else {
            format!("video/x-raw,max-framerate={fps}/1")
        };
        let pipe = format!(
            // keepalive: GNOME шлёт кадр только при изменении, а аппаратный декодер планшета держит последние кадры,
            // пока не придёт следующий. Повтор кадра каждые 50 мс выталкивает их сразу (повтор весит байты).
            "pipewiresrc path={node_id} do-timestamp=true keepalive-time=50 ! {caps} ! {} \
             ! h264parse config-interval=-1 ! video/x-h264,stream-format=byte-stream,alignment=au ! fdsink fd=1 sync=false",
            encoder(kbps, fps).await
        );
        let mut child = Command::new("gst-launch-1.0")
            .arg("-q")
            .args(pipe.split_whitespace())
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .context("GStreamer не найден")?;
        let out = child.stdout.take().context("нет вывода кодировщика")?;
        let (w, h) = if mode == 0 { (width, height) } else { primary_size(dbus).await.unwrap_or((1920, 1080)) };
        tokio::spawn(pump(out, node, fp));
        Ok(Session { rd, stream, width: w, height: h, child })
    }

    /// Касание: phase 0 — нажатие, 1 — движение, 2 — отпускание; x, y — доли кадра.
    pub async fn touch(&self, slot: u32, phase: u8, x: f32, y: f32) {
        let (px, py) = (x as f64 * self.width as f64, y as f64 * self.height as f64);
        let s = self.stream.as_str();
        let _ = match phase {
            0 => self.rd.call_method("NotifyTouchDown", &(s, slot, px, py)).await,
            1 => self.rd.call_method("NotifyTouchMotion", &(s, slot, px, py)).await,
            _ => self.rd.call_method("NotifyTouchUp", &(slot,)).await,
        };
    }

    /// Трекпад: относительное движение курсора.
    pub async fn pointer(&self, dx: f32, dy: f32) {
        let _ = self.rd.call_method("NotifyPointerMotionRelative", &(dx as f64, dy as f64)).await;
    }

    /// Кнопка мыши (коды Linux: BTN_LEFT, BTN_RIGHT, BTN_MIDDLE).
    pub async fn button(&self, button: u8, down: bool) {
        let code: i32 = match button {
            1 => 0x111,
            2 => 0x112,
            _ => 0x110,
        };
        let _ = self.rd.call_method("NotifyPointerButton", &(code, down)).await;
    }

    pub async fn key(&self, keysym: u32, down: bool) {
        let _ = self.rd.call_method("NotifyKeyboardKeysym", &(keysym, down)).await;
    }

    /// Прокрутка двумя пальцами: плавная (как тачпад), флаг 1 — источник «палец».
    pub async fn scroll(&self, dx: f32, dy: f32) {
        let _ = self.rd.call_method("NotifyPointerAxis", &(dx as f64, dy as f64, 1u32)).await;
    }

    pub async fn stop(mut self) {
        let _ = self.child.start_kill();
        let _ = self.rd.call_method("Stop", &()).await;
    }

    /// Кодировщик завершился сам (ошибка) — причина из его вывода.
    pub fn failed(&mut self) -> Option<String> {
        match self.child.try_wait() {
            Ok(Some(_)) => Some("Кодировщик видео остановился".into()),
            _ => None,
        }
    }
}

/// Виртуальные мониторы «Мостика» (разъёмы Meta-*) в координатах рабочего стола: x, y, ширина, высота.
pub async fn virtual_rects(dbus: &zbus::Connection) -> Vec<(i32, i32, i32, i32)> {
    async fn get(dbus: &zbus::Connection) -> Result<Vec<(i32, i32, i32, i32)>> {
        type Mode = (String, i32, i32, f64, f64, Vec<f64>, HashMap<String, zbus::zvariant::OwnedValue>);
        type Mon = ((String, String, String, String), Vec<Mode>, HashMap<String, zbus::zvariant::OwnedValue>);
        type Logical = (i32, i32, f64, u32, bool, Vec<(String, String, String, String)>, HashMap<String, zbus::zvariant::OwnedValue>);
        let p = zbus::Proxy::new(dbus, "org.gnome.Mutter.DisplayConfig", "/org/gnome/Mutter/DisplayConfig", "org.gnome.Mutter.DisplayConfig").await?;
        let (_s, monitors, logical, _p): (u32, Vec<Mon>, Vec<Logical>, HashMap<String, zbus::zvariant::OwnedValue>) =
            p.call("GetCurrentState", &()).await?;
        Ok(logical
            .iter()
            .filter_map(|l| {
                let conn = &l.5.first()?.0;
                if !conn.starts_with("Meta-") {
                    return None;
                }
                let mon = monitors.iter().find(|m| &m.0 .0 == conn)?;
                let cur = mon.1.iter().find(|m| m.6.get("is-current").is_some_and(|v| bool::try_from(v).unwrap_or(false)))?;
                let scale = if l.2 > 0.0 { l.2 } else { 1.0 };
                Some((l.0, l.1, (cur.1 as f64 / scale) as i32, (cur.2 as f64 / scale) as i32))
            })
            .collect())
    }
    get(dbus).await.unwrap_or_default()
}

async fn primary_size(dbus: &zbus::Connection) -> Result<(u32, u32)> {
    // Ответ DisplayConfig громоздкий; размер основного монитора берём из логической раскладки.
    type Mode = (String, i32, i32, f64, f64, Vec<f64>, HashMap<String, zbus::zvariant::OwnedValue>);
    type Mon = ((String, String, String, String), Vec<Mode>, HashMap<String, zbus::zvariant::OwnedValue>);
    type Logical = (i32, i32, f64, u32, bool, Vec<(String, String, String, String)>, HashMap<String, zbus::zvariant::OwnedValue>);
    let p = zbus::Proxy::new(dbus, "org.gnome.Mutter.DisplayConfig", "/org/gnome/Mutter/DisplayConfig", "org.gnome.Mutter.DisplayConfig").await?;
    let (_serial, monitors, logical, _props): (u32, Vec<Mon>, Vec<Logical>, HashMap<String, zbus::zvariant::OwnedValue>) =
        p.call("GetCurrentState", &()).await?;
    let primary = logical.iter().find(|l| l.4).context("нет основного монитора")?;
    let conn = &primary.5.first().context("пусто")?.0;
    let mon = monitors.iter().find(|m| &m.0 .0 == conn).context("монитор не найден")?;
    let cur = mon.1.iter().find(|m| m.6.get("is-current").is_some_and(|v| bool::try_from(v).unwrap_or(false))).context("нет режима")?;
    Ok((cur.1 as u32, cur.2 as u32))
}

/// Вывод кодировщика (Annex-B) → отдельные кадры. Кадр начинается с AUD (NAL 9); последний кадр
/// отдаём, когда данных больше нет 4 мс (экран не меняется — новых кадров может не быть долго).
async fn pump(mut out: tokio::process::ChildStdout, node: Arc<Node>, fp: String) {
    let start = std::time::Instant::now();
    let mut buf: Vec<u8> = Vec::with_capacity(1 << 20);
    let mut chunk = vec![0u8; 1 << 18];
    loop {
        let n = if buf.is_empty() {
            out.read(&mut chunk).await
        } else {
            match timeout(Duration::from_millis(4), out.read(&mut chunk)).await {
                Ok(r) => r,
                Err(_) => {
                    // Тишина: всё накопленное — один кадр.
                    if !node.desk_frame(fp.clone(), std::mem::take(&mut buf), start.elapsed().as_micros() as u64) {
                        return;
                    }
                    continue;
                }
            }
        };
        let Ok(n) = n else { return };
        if n == 0 {
            return;
        }
        buf.extend_from_slice(&chunk[..n]);
        // Отдаём все полные кадры: от начала до следующего AUD.
        while let Some(next) = next_aud(&buf, 4) {
            let frame: Vec<u8> = buf.drain(..next).collect();
            if !node.desk_frame(fp.clone(), frame, start.elapsed().as_micros() as u64) {
                return;
            }
        }
    }
}

/// Позиция следующего начала AUD (00 00 00 01 09) не раньше `from`.
fn next_aud(b: &[u8], from: usize) -> Option<usize> {
    if b.len() < from + 5 {
        return None;
    }
    (from..b.len() - 4).find(|&i| b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 0 && b[i + 3] == 1 && b[i + 4] & 0x1f == 9)
}

pub fn check_mode(mode: u8) -> Result<()> {
    if mode > 1 {
        bail!("неизвестный режим")
    }
    Ok(())
}
