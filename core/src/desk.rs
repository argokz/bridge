//! «Экран компьютера» на планшете: ПК шлёт видео H.264 (готовые кадры от кодировщика хоста)
//! отдельным однонаправленным QUIC-потоком, планшет — касания, клавиши и прокрутку управляющими сообщениями.
//!
//! Поток видео: байт вида (1), затем кадры: u32 BE длина, u64 BE метка времени (мкс), данные (Annex-B, один кадр).
//! При перегрузке сети кадры отбрасываются до следующего опорного (IDR), чтобы задержка не копилась.
use std::sync::Arc;

use anyhow::{bail, Result};
use log::info;
use tokio::sync::mpsc;

use crate::{audio::AudioSink, node::Inner};

pub const STREAM_VIDEO: u8 = 1;
/// Звук к экрану устройства (mostik/15): пакеты как у «Звука ПК на устройстве».
pub const STREAM_SOUND: u8 = 4;
/// DeskStart.mode: экран самого устройства (просит компьютер, mostik/14); 0 и 1 просит планшет у компьютера.
pub const MODE_DEVICE: u8 = 2;
/// Наибольший кадр (4К I-кадр с запасом).
const MAX_FRAME: usize = 8 << 20;
/// Очередь отправки: больше — растёт задержка, меньше — лишние пропуски.
const QUEUE: usize = 6;

/// Куда планшет отдаёт кадры (реализует хост: декодер Android).
#[cfg_attr(feature = "ffi", uniffi::export(with_foreign))]
pub trait VideoSink: Send + Sync {
    fn on_frame(&self, data: Vec<u8>, pts_us: u64);
    fn on_end(&self, reason: String);
}

#[derive(Default)]
pub(crate) struct DeskState {
    /// ПК: очередь кадров в открытый видеопоток.
    out: Option<mpsc::Sender<(Vec<u8>, u64)>>,
    /// ПК: пропускаем кадры до опорного (после перегрузки или в начале потока).
    waiting_key: bool,
    /// Сосед просил показать экран и ещё смотрит. Нет — кадры не уходят: поток, открытый прежним показом
    /// уже после его конца, достался бы следующему.
    wanted: bool,
    /// Номер просьбы зрителя: конец прежнего видеопотока не должен закрыть новый показ.
    generation: u64,
    /// Планшет: получатель кадров.
    pub sink: Option<Arc<dyn VideoSink>>,
    /// Источник: зритель хочет слышать показ, и поток звука к нему.
    sound: bool,
    sound_out: Option<mpsc::Sender<Vec<u8>>>,
    /// Зритель: получатель звука и номер просьбы о нём (звук прежней просьбы не попадёт в новую).
    sound_sink: Option<Arc<dyn AudioSink>>,
    sound_generation: u64,
}

impl DeskState {
    /// Соединение пропало или заменено новым. true — отсюда показывали экран: хосту пора остановить показ.
    pub fn on_disconnect(&mut self) -> bool {
        self.hear(false);
        self.listen(None);
        self.out = None;
        self.generation += 1;
        if let Some(s) = self.sink.take() {
            s.on_end("Соединение прервано".into());
        }
        std::mem::take(&mut self.wanted)
    }
    /// Сосед просит показ (true) или закончил смотреть (false).
    pub fn want(&mut self, on: bool) {
        self.hear(false);
        self.out = None;
        self.wanted = on;
    }
    /// Зритель: новый получатель кадров или никакого.
    pub fn watch(&mut self, sink: Option<Arc<dyn VideoSink>>) {
        self.listen(None);
        self.generation += 1;
        self.sink = sink;
    }
    /// Зритель: показ закончился на той стороне.
    pub fn finish(&mut self) -> Option<Arc<dyn VideoSink>> {
        self.listen(None);
        self.sink.take()
    }
    /// Источник: зритель хочет звук (true) или нет. Ответ — изменилось ли что-то.
    pub fn hear(&mut self, on: bool) -> bool {
        let on = on && self.wanted;
        self.sound_out = None;
        std::mem::replace(&mut self.sound, on) != on
    }
    /// Источник: сосед просил показ и ещё смотрит.
    pub fn watched(&self) -> bool {
        self.wanted
    }
    /// Источник: звук сейчас нужен.
    pub fn sounding(&self) -> bool {
        self.sound
    }
    /// Зритель: новый получатель звука или никакого. Ответ — был ли прежний.
    pub fn listen(&mut self, sink: Option<Arc<dyn AudioSink>>) -> bool {
        self.sound_generation += 1;
        std::mem::replace(&mut self.sound_sink, sink).is_some()
    }
    /// Зритель: устройство отказало в звуке.
    pub fn mute(&mut self) -> Option<Arc<dyn AudioSink>> {
        self.sound_generation += 1;
        self.sound_sink.take()
    }
    /// Кадры отбрасываются до опорного: кодировщику пора его сделать (экран стоит — сам он не появится).
    pub fn needs_key(&self) -> bool {
        self.wanted && self.out.is_some() && self.waiting_key
    }
}

/// Опорный кадр: в кадре есть NAL IDR (5) или SPS (7).
pub fn is_keyframe(au: &[u8]) -> bool {
    let mut i = 0;
    while i + 3 < au.len() {
        if au[i] == 0 && au[i + 1] == 0 && au[i + 2] == 1 {
            let t = au[i + 3] & 0x1f;
            if t == 5 || t == 7 {
                return true;
            }
            i += 3;
        } else {
            i += 1;
        }
    }
    false
}

/// ПК: отдать кадр. false — нет соединения или экран больше не смотрят.
pub(crate) fn push_frame(inner: &Arc<Inner>, data: Vec<u8>, pts_us: u64) -> bool {
    if data.is_empty() || data.len() > MAX_FRAME {
        return true;
    }
    let key = is_keyframe(&data);
    let mut st = inner.st.lock().unwrap();
    let Some(conn) = st.peer.as_ref().map(|p| p.conn.clone()) else {
        st.desk.out = None;
        return false;
    };
    if !st.desk.wanted {
        return false;
    }
    if st.desk.out.as_ref().is_none_or(|tx| tx.is_closed()) {
        let (tx, rx) = mpsc::channel(QUEUE);
        st.desk.out = Some(tx);
        st.desk.waiting_key = true;
        inner.handle.spawn(async move {
            if let Err(e) = write_video(conn, rx).await {
                info!("видеопоток: {e:#}");
            }
        });
    }
    if st.desk.waiting_key && !key {
        return true;
    }
    let tx = st.desk.out.clone().unwrap();
    match tx.try_send((data, pts_us)) {
        Ok(()) => st.desk.waiting_key = false,
        // Сеть не успевает: не копим задержку, ждём следующий опорный кадр.
        Err(mpsc::error::TrySendError::Full(_)) => st.desk.waiting_key = true,
        Err(mpsc::error::TrySendError::Closed(_)) => st.desk.out = None,
    }
    true
}

/// Источник: пакет звука к показу. false — показ закончен или звук больше не нужен.
pub(crate) fn push_sound(inner: &Inner, pcm: Vec<u8>) -> bool {
    let mut st = inner.st.lock().unwrap();
    let Some(conn) = st.peer.as_ref().map(|p| p.conn.clone()).filter(|_| st.desk.sound) else { return false };
    if !pcm.is_empty() && pcm.len() <= crate::audio::MAX_PACKET {
        crate::audio::offer(inner, conn, &mut st.desk.sound_out, STREAM_SOUND, pcm);
    }
    true
}

/// Зритель: читать поток звука, пока его просьба не сменилась.
pub(crate) async fn recv_sound(inner: Arc<Inner>, r: quinn::RecvStream) -> Result<()> {
    let generation = inner.st.lock().unwrap().desk.sound_generation;
    crate::audio::read_packets(r, |pcm| {
        let sink = {
            let st = inner.st.lock().unwrap();
            st.desk.sound_sink.clone().filter(|_| st.desk.sound_generation == generation)
        };
        sink.map(|s| s.on_audio(pcm)).is_some()
    })
    .await
}

/// ПК: закрыть видеопоток (сеанс окончен).
pub(crate) fn close(inner: &Inner) {
    inner.st.lock().unwrap().desk.want(false);
}

async fn write_video(conn: quinn::Connection, mut rx: mpsc::Receiver<(Vec<u8>, u64)>) -> Result<()> {
    let mut s = conn.open_uni().await?;
    // Видео важнее файлов, но управление (касания, буфер) всё равно впереди.
    s.set_priority(5)?;
    s.write_all(&[STREAM_VIDEO]).await?;
    while let Some((data, pts)) = rx.recv().await {
        let mut hdr = [0u8; 12];
        hdr[..4].copy_from_slice(&(data.len() as u32).to_be_bytes());
        hdr[4..].copy_from_slice(&pts.to_be_bytes());
        s.write_all(&hdr).await?;
        s.write_all(&data).await?;
    }
    s.finish()?;
    Ok(())
}

/// Планшет: читать видеопоток и отдавать кадры получателю.
pub(crate) async fn recv_video(inner: Arc<Inner>, mut r: quinn::RecvStream) -> Result<()> {
    let generation = inner.st.lock().unwrap().desk.generation;
    let mut hdr = [0u8; 12];
    loop {
        match r.read_exact(&mut hdr).await {
            Ok(()) => {}
            Err(quinn::ReadExactError::FinishedEarly(0)) => break,
            Err(e) => bail!(e),
        }
        let len = u32::from_be_bytes(hdr[..4].try_into()?) as usize;
        let pts = u64::from_be_bytes(hdr[4..].try_into()?);
        if len > MAX_FRAME {
            bail!("кадр слишком большой: {len}");
        }
        let mut data = vec![0u8; len];
        r.read_exact(&mut data).await?;
        let sink = {
            let st = inner.st.lock().unwrap();
            st.desk.sink.clone().filter(|_| st.desk.generation == generation)
        };
        match sink {
            Some(s) => s.on_frame(data, pts),
            None => return Ok(()),
        }
    }
    let sink = {
        let mut st = inner.st.lock().unwrap();
        if st.desk.generation == generation { st.desk.finish() } else { None }
    };
    if let Some(s) = sink {
        s.on_end("Показ экрана завершён".into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::is_keyframe;
    #[test]
    fn keyframe_detection() {
        assert!(is_keyframe(&[0, 0, 0, 1, 9, 0xf0, 0, 0, 0, 1, 0x67, 1, 2]));
        assert!(is_keyframe(&[0, 0, 1, 0x65, 0x88]));
        assert!(!is_keyframe(&[0, 0, 0, 1, 9, 0xf0, 0, 0, 0, 1, 0x41, 1, 2]));
    }
}
