//! «Экран устройства»: окно scrcpy с управлением мышью и клавиатурой.
//! Legacy video only. Never enable network debugging or connect to another ADB host.
use std::{
    path::PathBuf,
    process::Stdio,
    time::Duration,
};

use anyhow::{bail, Context, Result};
use tokio::{process::Command, time::timeout};

const ADB_PORT: u16 = 5555;

/// adb из PATH или из Android SDK. Тот же adb передаём scrcpy, чтобы не было двух серверов разных версий.
pub fn adb() -> PathBuf {
    if let Ok(p) = std::env::var("MOSTIK_ADB") {
        return p.into();
    }
    let sdk = std::env::var("HOME").map(|h| PathBuf::from(h).join("Android/Sdk/platform-tools/adb"));
    if let Ok(p) = sdk {
        if p.is_file() {
            return p;
        }
    }
    "adb".into()
}

async fn run(args: &[&str], secs: u64) -> Result<String> {
    let out = timeout(
        Duration::from_secs(secs),
        Command::new(adb()).args(args).stdin(Stdio::null()).output(),
    )
    .await
    .context("adb не ответил")?
    .context("adb не найден: установите android-tools-adb или Android SDK")?;
    Ok(String::from_utf8_lossy(&out.stdout).to_string() + &String::from_utf8_lossy(&out.stderr))
}

async fn ready(serial: &str) -> bool {
    run(&["-s", serial, "get-state"], 4).await.is_ok_and(|s| s.trim() == "device")
}

/// Сравнение моделей: «HUAWEI TGR-W09» ↔ «TGR_W09» из `adb devices -l`.
fn norm(s: &str) -> String {
    s.chars().filter(|c| c.is_ascii_alphanumeric()).collect::<String>().to_ascii_uppercase()
}

/// Only an already authorised, connected device can supply video.
pub async fn find(addr: &str, model: &str) -> Result<String> {
    if !addr.is_empty() {
        let serial = format!("{addr}:{ADB_PORT}");
        if ready(&serial).await {
            return Ok(serial);
        }
        // Only reconnects to a device that already trusts this PC's ADB key.
        let _ = run(&["connect", &serial], 5).await;
        if ready(&serial).await {
            return Ok(serial);
        }
    }
    let list = run(&["devices", "-l"], 5).await?;
    let want = norm(model);
    let usb = list.lines().find_map(|l| {
        let mut parts = l.split_whitespace();
        let serial = parts.next()?;
        let rest: Vec<&str> = parts.collect();
        if rest.first() != Some(&"device") || !rest.iter().any(|p| p.starts_with("usb:")) {
            return None;
        }
        let m = rest.iter().find_map(|p| p.strip_prefix("model:"))?;
        (!want.is_empty() && (want.contains(&norm(m)) || norm(m).contains(&want))).then(|| serial.to_string())
    });
    let Some(usb) = usb else {
        if list.lines().any(|l| l.contains("unauthorized")) {
            bail!("Разрешите отладку на экране устройства («Разрешить отладку по USB») и повторите.");
        }
        bail!("Для видео через scrcpy требуется подключённое устройство ADB. Переход через край работает без отладки.");
    };
    Ok(usb)
}

/// Что открыть на устройстве.
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum Mode {
    /// Экран в окне с управлением мышью и клавиатурой.
    Screen,
    /// Камера устройства → виртуальная веб-камера ПК (без окна).
    Camera { front: bool },
}

impl Mode {
    pub fn key(self) -> &'static str {
        match self {
            Mode::Screen => "screen",
            Mode::Camera { .. } => "camera",
        }
    }
}

/// Виртуальная камера «Мостик камера» (v4l2loopback), если загружена.
pub fn camera_sink() -> Option<String> {
    std::fs::read_dir("/sys/class/video4linux").ok()?.flatten().find_map(|e| {
        let name = std::fs::read_to_string(e.path().join("name")).ok()?;
        name.contains("Мостик").then(|| format!("/dev/{}", e.file_name().to_string_lossy()))
    })
}

pub fn launch(serial: &str, title: &str, mode: Mode) -> Result<tokio::process::Child> {
    let mut args: Vec<String> = vec!["-s".into(), serial.into(), "--no-audio".into(), "--shortcut-mod=lalt,ralt".into()];
    match mode {
        // Звук остаётся на устройстве; экран не гаснет, пока окно открыто.
        Mode::Screen => args.extend(
            ["--window-title", title, "--stay-awake", "--max-size=2400", "--video-bit-rate=12M", "--max-fps=60"].map(String::from),
        ),
        Mode::Camera { front } => {
            let sink = camera_sink().context("Нет виртуальной камеры: выполните один раз sudo bash camera-root.sh")?;
            args.extend([
                "--video-source=camera".into(),
                format!("--camera-facing={}", if front { "front" } else { "back" }),
                "--camera-size=1920x1080".into(),
                "--camera-fps=30".into(),
                "--no-control".into(),
                "--no-window".into(),
                format!("--v4l2-sink={sink}"),
            ]);
        }
    }
    Command::new("scrcpy")
        .env("ADB", adb())
        .args(&args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .kill_on_drop(false)
        .spawn()
        .context("scrcpy не установлен: sudo apt install scrcpy")
}
