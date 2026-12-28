//! Типы, видимые хосту (демон ПК напрямую, Android — через UniFFI).

#[derive(Clone, Debug)]
#[cfg_attr(feature = "ffi", derive(uniffi::Record))]
pub struct Config {
    /// Имя этого устройства, которое увидит собеседник.
    pub name: String,
    pub model: String,
    /// Ключи и сопряжение (приватный каталог).
    pub data_dir: String,
    /// Куда класть принятые файлы.
    pub download_dir: String,
    /// Кэш значков уведомлений.
    pub cache_dir: String,
    /// Для стенда: локальный адрес прослушивания без широковещательного обнаружения.
    pub fixed_addr: Option<String>,
    /// Куда складывать файлы умных папок (альбомы): <album_dir>/<устройство>/<альбом>.
    /// None — внутрь обычной папки отправителя.
    pub album_dir: Option<String>,
}

#[derive(Clone, Debug, Default, serde::Serialize)]
#[cfg_attr(feature = "ffi", derive(uniffi::Record))]
pub struct Device {
    pub id: String,
    pub name: String,
    pub model: String,
    pub addr: String,
    pub connected: bool,
    pub paired: bool,
    pub favorite: bool,
    pub autoclip: bool,
    pub shelf: bool,
    pub battery: i32,
    pub charging: bool,
    pub rtt_ms: u32,
    pub folder: String,
    /// Доступ к моим файлам, который я дал этому устройству: 0 — нет, 1 — просмотр, 2 — изменение.
    pub files: u8,
    /// Доступ к файлам этого устройства, который оно дало мне.
    pub remote_files: u8,
    /// Устройство умеет играть звук ПК (протокол mostik/10).
    pub audio: bool,
    /// Устройство сканирует документы по просьбе ПК (протокол mostik/11).
    pub scan: bool,
    /// Устройство сообщает, работают ли за ним сейчас (протокол mostik/12).
    pub presence: bool,
    /// Устройство может показать свой экран без отладки (протокол mostik/14).
    pub screen: bool,
    /// Устройство может слать звук вместе с экраном (протокол mostik/15).
    pub screen_sound: bool,
    /// Устройство меняет качество показа на ходу и поворачивает экран по просьбе (протокол mostik/16).
    pub screen_view: bool,
    /// Показанное устройство можно разблокировать с компьютера (протокол mostik/17).
    pub screen_lock: bool,
    /// За устройством сейчас работают (экран включён и разблокирован, недавний ввод).
    pub active: bool,
}
/// Папка, открытая соседям: имя, которое они увидят, и путь здесь.
#[derive(Clone, Debug, Default, serde::Serialize, serde::Deserialize)]
#[cfg_attr(feature = "ffi", derive(uniffi::Record))]
pub struct SharedFolder {
    pub name: String,
    pub path: String,
}
#[derive(Clone, Debug, Default, serde::Serialize)]
#[cfg_attr(feature = "ffi", derive(uniffi::Record))]
pub struct StateInfo {
    pub devices: Vec<Device>,
    pub pairing_code: Option<String>,
    pub pairing_name: Option<String>,
    pub request_id: Option<String>,
    pub searching: bool,
    pub download_dir: String,
}

#[derive(Clone, Debug)]
#[cfg_attr(feature = "ffi", derive(uniffi::Record))]
pub struct NotifAction {
    pub title: String,
    pub reply: bool,
}

#[derive(Clone, Debug)]
#[cfg_attr(feature = "ffi", derive(uniffi::Record))]
pub struct NotifData {
    pub key: String,
    pub pkg: String,
    pub app: String,
    pub title: String,
    pub text: String,
    pub actions: Vec<NotifAction>,
    /// «пакет@версия»: значок кэшируется по нему и запрашивается один раз.
    pub icon_id: String,
    /// Только во входящих: путь к закэшированному значку.
    pub icon_path: Option<String>,
}

#[derive(Clone, Debug)]
#[cfg_attr(feature = "ffi", derive(uniffi::Enum))]
pub enum Event {
    Edge { packet: String },
    /// Сосед изменил файл в открытой ему папке (путь на этом устройстве).
    FsChanged { path: String },
    /// Сосед предлагает продолжить у себя открытое: kind 1 — PDF (position — страница с 0),
    /// 2 — видео, 3 — звук (position — мс). Файл читается как "/.mostik-continue/<token>".
    /// back — сосед вернул мой же файл: path — путь здесь.
    Continue { kind: u8, title: String, name: String, token: String, size: u64, position: u64, playing: bool, back: bool, path: String },
    /// Сосед открыл то, что я предложил; path — какой это файл здесь.
    ContinueTaken { token: String, path: String },
    ShelfChanged,
    State {
        state: StateInfo,
    },
    Error {
        message: String,
    },
    Clip {
        text: String,
    },
    /// Картинка из буфера соседа сохранена во внутренней папке; хост кладёт её в системный буфер.
    ClipImage {
        mime: String,
        path: String,
    },
    ClipReq,
    /// Сосед просит показать экран: планшет у ПК (mode 0 — второй экран, 1 — основной)
    /// или компьютер у устройства (2 — экран самого устройства, mostik/14).
    DeskRequest {
        mode: u8,
        width: u32,
        height: u32,
        fps: u32,
        kbps: u32,
    },
    DeskStopped,
    /// Устройство: компьютер хочет звук к идущему показу экрана (или больше не хочет). Пакеты — в desk_sound.
    DeskSound { on: bool },
    /// Устройство: компьютер меняет качество идущего показа (mostik/16).
    DeskQuality { width: u32, height: u32, fps: u32, kbps: u32 },
    /// Устройство: компьютер просит повернуть экран (msg::turn::*); не вышло — ответить desk_turn_failed.
    DeskTurn { turn: u8 },
    /// Компьютер: устройство не повернуло экран.
    DeskTurnFailed { turn: u8, reason: String },
    /// Компьютер: экран показываемого устройства заблокировали, погасили или открыли (msg::lock::*, mostik/17).
    DeskLock { state: u8, kind: u8, reason: String },
    /// Устройство: компьютер просит разблокировать (пусто — разбудить и показать ввод кода). Ответ — desk_lock.
    DeskUnlock { secret: String },
    /// Устройство: ПК начинает слать свой звук — подготовить выход и вызвать audio_play.
    AudioStart {
        rate: u32,
        channels: u8,
    },
    /// Звук остановлен: соседом, связь прервалась или здесь.
    AudioStopped,
    /// mostik/13: на соседе играет (пустой app — ничего). art — обложка; пустая — та же, что была у этого трека.
    Media { app: String, title: String, artist: String, album: String, duration_ms: u64, position_ms: u64, playing: bool, art: Vec<u8> },
    /// mostik/13: сосед просит управлять моим плеером (msg::media::*).
    MediaControl { action: u8, position_ms: u64 },
    /// mostik/13: звонок на соседе (msg::call::IDLE, RINGING, OFFHOOK).
    Call { state: u8, number: String, name: String },
    /// mostik/13: сосед отвечает на мой звонок (msg::call::REJECT, SILENCE, ANSWER).
    CallControl { action: u8 },
    /// mostik/13: у соседа включили или выключили «Не беспокоить».
    Dnd { on: bool },
    /// Устройство: ПК просит отсканировать документ и прислать PDF.
    ScanRequest,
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
    DeskPointer {
        dx: f32,
        dy: f32,
    },
    DeskButton {
        button: u8,
        down: bool,
    },
    /// Сосед сообщил, что у него открыто (продолжить здесь). Пустая ссылка — снято.
    Activity {
        url: String,
        title: String,
    },
    Ring,
    Url {
        url: String,
    },
    Notif {
        n: NotifData,
    },
    NotifRm {
        key: String,
    },
    /// После переподключения: всё, чего нет в списке, уже снято на телефоне.
    NotifSync {
        keys: Vec<String>,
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
    /// Собеседник просит значок приложения (icon_id = «пакет@версия»).
    NeedIcon {
        id: String,
    },
    FileProgress {
        id: u64,
        name: String,
        done: u64,
        total: u64,
        incoming: bool,
    },
    FileDone {
        id: u64,
        name: String,
        path: Option<String>,
        ok: bool,
        incoming: bool,
        error: Option<String>,
    },
}

#[cfg_attr(feature = "ffi", uniffi::export(with_foreign))]
pub trait Events: Send + Sync {
    fn on_event(&self, source: String, e: Event);
}

#[derive(Debug, thiserror::Error)]
#[cfg_attr(feature = "ffi", derive(uniffi::Error))]
#[cfg_attr(feature = "ffi", uniffi(flat_error))]
pub enum CoreError {
    #[error("{0}")]
    Failed(String),
}

impl From<anyhow::Error> for CoreError {
    fn from(e: anyhow::Error) -> Self {
        CoreError::Failed(format!("{e:#}"))
    }
}
