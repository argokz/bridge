//! «Экран устройства»: окно scrcpy с управлением мышью и клавиатурой.
//! Подключение — отладка Android по Wi-Fi (adb tcpip). Если её ещё нет, но устройство
//! подключено кабелем, включаем её один раз через USB (до перезагрузки устройства).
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

/// Найти устройство: сначала по Wi-Fi, иначе по кабелю (и включить Wi-Fi-отладку). Возвращает serial для scrcpy.
pub async fn find(addr: &str, model: &str) -> Result<String> {
    if !addr.is_empty() {
        let serial = format!("{addr}:{ADB_PORT}");
        if ready(&serial).await {
            return Ok(serial);
        }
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
        bail!("Нет отладки по Wi-Fi. Подключите устройство кабелем один раз (с включённой «Отладкой по USB») и повторите — дальше будет работать по Wi-Fi до перезагрузки.");
    };
    if !addr.is_empty() {
        // Wi-Fi-отладка живёт до перезагрузки устройства; доступ всё равно только для доверенных ключей adb.
        let _ = run(&["-s", &usb, "tcpip", &ADB_PORT.to_string()], 8).await;
        for _ in 0..6 {
            tokio::time::sleep(Duration::from_millis(700)).await;
            let serial = format!("{addr}:{ADB_PORT}");
            let _ = run(&["connect", &serial], 4).await;
            if ready(&serial).await {
                return Ok(serial);
            }
        }
    }
    // Не вышло по Wi-Fi — показываем по кабелю.
    Ok(usb)
}

/// Запустить окно. Звук остаётся на устройстве; экран не гаснет, пока окно открыто.
pub fn launch(serial: &str, title: &str) -> Result<tokio::process::Child> {
    Command::new("scrcpy")
        .env("ADB", adb())
        .args([
            "-s",
            serial,
            "--window-title",
            title,
            "--stay-awake",
            "--no-audio",
            "--max-size=2400",
            "--video-bit-rate=12M",
            "--max-fps=60",
            "--shortcut-mod=lalt,ralt",
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .kill_on_drop(false)
        .spawn()
        .context("scrcpy не установлен: sudo apt install scrcpy")
}
