//! Сообщения управляющего потока. Кадр: u32 BE длина + postcard.
use anyhow::{bail, Result};
use serde::{Deserialize, Serialize};

/// 4: картинки в буфере (ClipImage). 5: альбом в FileOffer (умные папки).
/// 6: «Экран компьютера» (Desk*), байт вида в начале однонаправленных потоков.
/// 7: курсор (DeskPointer/DeskButton) и битрейт в DeskStart.
/// 8: Activity — «продолжить на другом устройстве».
pub const PROTO: u16 = 8;
/// Наибольшая картинка буфера (сообщение целиком должно влезть в MAX_MSG).
pub const MAX_IMAGE: usize = 12 << 20;
const MAX_MSG: usize = 16 << 20;
/// Текст буфера длиннее этого сжимается LZ4.
const CLIP_COMPRESS_FROM: usize = 2048;

#[derive(Serialize, Deserialize, Debug, Clone)]
pub struct WireNotif {
    pub key: String,
    pub pkg: String,
    pub app: String,
    pub title: String,
    pub text: String,
    pub actions: Vec<(String, bool)>,
    pub icon_id: String,
}

#[derive(Serialize, Deserialize, Debug, Clone)]
pub enum Msg {
    Hello {
        name: String,
        model: String,
        proto: u16,
        pair: bool,
    },
    Welcome {
        name: String,
        model: String,
    },
    PairAccept,
    PairOk,
    PairReject,
    Unpair,
    Battery {
        level: i8,
        charging: bool,
    },
    Clip {
        text: String,
    },
    ClipZ {
        data: Vec<u8>,
    },
    ClipReq,
    Notif(WireNotif),
    NotifRm {
        key: String,
    },
    NotifSync {
        keys: Vec<String>,
    },
    NeedIcon {
        id: String,
    },
    Icon {
        id: String,
        png: Vec<u8>,
    },
    NotifAction {
        key: String,
        index: u32,
    },
    NotifReply {
        key: String,
        index: u32,
        text: String,
    },
    NotifDismiss {
        key: String,
    },
    Ring,
    Url {
        url: String,
    },
    FileOffer {
        id: u64,
        name: String,
        size: u64,
        key: String,
        /// Умные папки: подпапка у получателя («Камера», «Скриншоты»); пусто — обычный приём.
        album: String,
    },
    FileAccept {
        id: u64,
        offset: u64,
    },
    FileReject {
        id: u64,
    },
    FileDone {
        id: u64,
        ok: bool,
    },
    Note {
        id: String,
        text: String,
    },
    NoteAck {
        id: String,
    },
    /// Картинка из буфера (PNG/JPEG/WebP/GIF), до MAX_IMAGE.
    ClipImage {
        mime: String,
        data: Vec<u8>,
    },
    /// Планшет просит экран ПК: mode 0 — второй экран (новый монитор), 1 — основной экран.
    DeskStart {
        mode: u8,
        width: u32,
        height: u32,
        fps: u32,
        /// Битрейт видео, кбит/с.
        kbps: u32,
    },
    DeskStop,
    /// ПК закончил показ (ошибка или остановка).
    DeskEnded {
        reason: String,
    },
    /// Касание: phase 0 — нажатие, 1 — движение, 2 — отпускание; x, y — доли кадра 0..1.
    DeskTouch {
        slot: u32,
        phase: u8,
        x: f32,
        y: f32,
    },
    DeskKey {
        keysym: u32,
        down: bool,
    },
    DeskScroll {
        dx: f32,
        dy: f32,
    },
    /// Режим трекпада: относительное движение курсора (пиксели экрана ПК).
    DeskPointer {
        dx: f32,
        dy: f32,
    },
    /// Кнопка мыши: 0 — левая, 1 — правая, 2 — средняя.
    DeskButton {
        button: u8,
        down: bool,
    },
    /// Что сейчас открыто на устройстве (Handoff): ссылка и заголовок; пустая ссылка — ничего.
    Activity {
        url: String,
        title: String,
    },
    Edge { packet: String },
    /// Какой доступ к своим файлам отправитель даёт получателю (fs::OFF/READ/WRITE).
    FilesOffer { mode: u8 },
    /// «Продолжить здесь»: что открыто у отправителя и с какого места (протокол mostik/9).
    /// token — разовый доступ к этому файлу у отправителя; kind 0 — предложение снято.
    Continue { kind: u8, title: String, name: String, token: String, size: u64, position: u64, playing: bool },
    /// Получатель открыл предложенное: отправитель может поставить видео на паузу.
    ContinueTaken { token: String },
    /// 10: ПК шлёт свой звук (PCM s16le) этому устройству отдельным потоком.
    AudioStart { rate: u32, channels: u8 },
    /// 10: звук остановлен (любая сторона): ПК возвращает звук на свои колонки.
    AudioStop,
    /// 11: ПК просит отсканировать документ; устройство пришлёт PDF обычным файлом.
    ScanRequest,
    /// Человек сейчас за этим устройством (или ушёл от него).
    Active {
        active: bool,
    },
    /// 13: что играет на устройстве (пустой app — ничего). art — обложка (JPEG/PNG до MAX_ART),
    /// пустая — та же, что была у этого трека.
    Media {
        app: String,
        title: String,
        artist: String,
        album: String,
        duration_ms: u64,
        position_ms: u64,
        playing: bool,
        art: Vec<u8>,
    },
    /// 13: управление плеером устройства (media::PLAY_PAUSE …); position_ms — для SEEK.
    MediaControl { action: u8, position_ms: u64 },
    /// 13: звонок на устройстве: call::IDLE (закончился), RINGING, OFFHOOK.
    Call { state: u8, number: String, name: String },
    /// 13: ответ на звонок с компьютера: call::REJECT, SILENCE, ANSWER.
    CallControl { action: u8 },
    /// 13: «Не беспокоить» у отправителя включили или выключили.
    Dnd { on: bool },
    /// 15: компьютер просит (или больше не хочет) звук вместе с экраном устройства: PCM отдельным потоком.
    DeskSound { on: bool },
    /// 15: звука к экрану не будет, показ продолжается.
    DeskSoundEnded { reason: String },
    /// 16: компьютер меняет качество идущего показа экрана устройства (поля — как в DeskStart).
    DeskQuality { width: u32, height: u32, fps: u32, kbps: u32 },
    /// 16: повернуть экран устройства на время показа: turn::AUTO, PORTRAIT, LANDSCAPE.
    DeskTurn { turn: u8 },
    /// 16: устройство не повернуло экран и вернулось к AUTO.
    DeskTurnFailed { turn: u8, reason: String },
    /// 17: зритель показал столько кадров этого видеопотока: источник видит, сколько ещё в пути.
    DeskSeen { frames: u32 },
    /// 17: экран показываемого устройства: lock::OPEN, LOCKED, ASLEEP; kind — чем открывается (lock::PIN …),
    /// reason — почему отсюда не открыть или почему не вышло.
    DeskLock { state: u8, kind: u8, reason: String },
    /// 17: разблокировать показываемое устройство. Пусто — разбудить и показать ввод кода; иначе код,
    /// пароль или точки узора (1–9, по порядку). Нигде не хранится.
    DeskUnlock { secret: String },
}

/// Наибольшая обложка трека.
pub const MAX_ART: usize = 256 << 10;

/// Управление плеером (Msg::MediaControl).
pub mod media {
    pub const PLAY_PAUSE: u8 = 0;
    pub const PLAY: u8 = 1;
    pub const PAUSE: u8 = 2;
    pub const NEXT: u8 = 3;
    pub const PREVIOUS: u8 = 4;
    pub const SEEK: u8 = 5;
}

/// Поворот экрана устройства (Msg::DeskTurn).
pub mod turn {
    /// Как решит само устройство.
    pub const AUTO: u8 = 0;
    pub const PORTRAIT: u8 = 1;
    pub const LANDSCAPE: u8 = 2;
}

/// Блокировка показываемого устройства (Msg::DeskLock). Значения выбирает само устройство.
#[allow(dead_code)]
pub mod lock {
    pub const OPEN: u8 = 0;
    pub const LOCKED: u8 = 1;
    /// Экран погашен.
    pub const ASLEEP: u8 = 2;
    /// Чем открывается: пока неизвестно.
    pub const UNKNOWN: u8 = 0;
    pub const PIN: u8 = 1;
    pub const PASSWORD: u8 = 2;
    pub const PATTERN: u8 = 3;
}
/// Самый длинный код разблокировки.
pub const MAX_SECRET: usize = 256;

/// Звонки (Msg::Call и Msg::CallControl).
pub mod call {
    pub const IDLE: u8 = 0;
    pub const RINGING: u8 = 1;
    pub const OFFHOOK: u8 = 2;
    pub const REJECT: u8 = 0;
    pub const SILENCE: u8 = 1;
    pub const ANSWER: u8 = 2;
}

impl Msg {
    pub fn clip(text: String) -> Msg {
        if text.len() >= CLIP_COMPRESS_FROM {
            Msg::ClipZ {
                data: lz4_flex::compress_prepend_size(text.as_bytes()),
            }
        } else {
            Msg::Clip { text }
        }
    }
}

pub fn unclip(data: &[u8]) -> Result<String> {
    if data.len() >= 4
        && u32::from_le_bytes([data[0], data[1], data[2], data[3]]) as usize > MAX_MSG
    {
        bail!("clip too large");
    }
    Ok(String::from_utf8(lz4_flex::decompress_size_prepended(
        data,
    )?)?)
}

pub fn encode(m: &Msg) -> Result<Vec<u8>> {
    let body = postcard::to_allocvec(m)?;
    if body.len() > MAX_MSG {
        bail!("message too large")
    }
    let mut out = Vec::with_capacity(body.len() + 4);
    out.extend_from_slice(&(body.len() as u32).to_be_bytes());
    out.extend_from_slice(&body);
    Ok(out)
}

pub async fn read(r: &mut quinn::RecvStream) -> Result<Msg> {
    let mut len = [0u8; 4];
    r.read_exact(&mut len).await?;
    let n = u32::from_be_bytes(len) as usize;
    if n > MAX_MSG {
        bail!("message too large: {n}");
    }
    let mut b = vec![0u8; n];
    r.read_exact(&mut b).await?;
    Ok(postcard::from_bytes(&b)?)
}
