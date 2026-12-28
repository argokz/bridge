//! «Экран компьютера» на планшете: ПК шлёт видео H.264 (готовые кадры от кодировщика хоста)
//! отдельным однонаправленным QUIC-потоком, планшет — касания, клавиши и прокрутку управляющими сообщениями.
//!
//! Поток видео: байт вида (1), затем кадры: u32 BE длина, u64 BE метка времени (мкс), данные (Annex-B, один кадр).
//! При перегрузке сети кадры отбрасываются до следующего опорного (IDR), чтобы задержка не копилась.
use std::{
    collections::VecDeque,
    sync::Arc,
    time::{Duration, Instant},
};

use anyhow::{bail, Result};
use log::info;
use tokio::sync::mpsc;

use crate::{audio::AudioSink, msg::Msg, node::Inner};

pub const STREAM_VIDEO: u8 = 1;
/// Звук к экрану устройства (mostik/15): пакеты как у «Звука ПК на устройстве».
pub const STREAM_SOUND: u8 = 4;
/// DeskStart.mode: экран самого устройства (просит компьютер, mostik/14); 0 и 1 просит планшет у компьютера.
pub const MODE_DEVICE: u8 = 2;
/// Наибольший кадр (4К I-кадр с запасом).
const MAX_FRAME: usize = 8 << 20;
/// Очередь отправки: больше — растёт задержка, меньше — лишние пропуски.
const QUEUE: usize = 6;
/// Показ устройства: кадр в пути дольше этого (сверх двух оборотов сети) — сеть не успевает. Сетевой буфер
/// вмещает десятки мегабайт, поэтому без подтверждений зрителя отставание росло бы незаметно.
const LATE: Duration = Duration::from_millis(250);
/// Подтверждений нет так долго — больше их не ждём: иначе показ замер бы навсегда.
const LOST: Duration = Duration::from_secs(3);
/// Битрейт: наименьшая доля и как часто пробовать больше.
const MIN_RATE: u32 = 25;
const RATE_STEP: Duration = Duration::from_secs(2);

/// Кадры, которые зритель ещё не показал, и посильный сети битрейт.
#[derive(Default)]
struct Pace {
    /// Отправлено в этот видеопоток.
    sent: u32,
    /// Номер кадра и когда он ушёл.
    flying: VecDeque<(u32, Instant)>,
    /// Не успеваем: пока всё отправленное не показано, новое не шлём.
    late: bool,
    /// На сколько процентов битрейт снижен и когда менялся.
    cut: u32,
    changed: Option<Instant>,
}

impl Pace {
    fn slower(&mut self, now: Instant) {
        self.cut = 100 - ((100 - self.cut) * 7 / 10).max(MIN_RATE);
        self.changed = Some(now);
    }
    /// Перед отправкой кадра. false — кадр лишний: сеть ещё везёт прежние.
    fn ready(&mut self, now: Instant, rtt: Duration) -> bool {
        let age = self.flying.front().map_or(Duration::ZERO, |(_, at)| now.saturating_duration_since(*at));
        if age > LOST {
            self.flying.clear();
        } else if !self.late && self.flying.len() > 2 && age > LATE + 2 * rtt {
            self.late = true;
            self.slower(now);
        }
        if self.flying.is_empty() {
            self.late = false;
        }
        if !self.late && self.cut > 0 && self.changed.is_none_or(|t| now.saturating_duration_since(t) > RATE_STEP) {
            self.cut = self.cut.saturating_sub(5);
            self.changed = Some(now);
        }
        !self.late
    }
    fn sent(&mut self, now: Instant) {
        self.sent = self.sent.wrapping_add(1);
        self.flying.push_back((self.sent, now));
    }
    fn seen(&mut self, frames: u32) {
        // Подтверждение от прежнего потока (больше, чем отправлено в этот) ничего не значит.
        if frames <= self.sent {
            while self.flying.front().is_some_and(|(n, _)| *n <= frames) {
                self.flying.pop_front();
            }
        }
    }
    /// Новый видеопоток: счёт кадров заново, битрейт прежний.
    fn restart(&mut self) {
        *self = Pace { cut: self.cut, changed: self.changed, ..Pace::default() };
    }
}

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
    /// Источник: зритель подтверждает кадры (mostik/17).
    pace: Option<Pace>,
    /// Зритель: подтверждать показанные кадры.
    counts: bool,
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
        self.pace = None;
    }
    /// Источник: зритель подтверждает кадры — следить за отставанием.
    pub fn pace(&mut self, on: bool) {
        self.pace = on.then(Pace::default);
    }
    pub fn seen(&mut self, frames: u32) {
        if let Some(p) = &mut self.pace {
            p.seen(frames)
        }
    }
    pub fn rate(&self) -> u32 {
        100 - self.pace.as_ref().map_or(0, |p| p.cut)
    }
    /// Зритель: новый получатель кадров или никакого.
    pub fn watch(&mut self, sink: Option<Arc<dyn VideoSink>>) {
        self.listen(None);
        self.generation += 1;
        self.sink = sink;
        self.counts = false;
    }
    /// Зритель: подтверждать кадры этого показа.
    pub fn count_frames(&mut self, on: bool) {
        self.counts = on;
    }
    /// Зритель: экран соседа открыт здесь.
    pub fn watching(&self) -> bool {
        self.sink.is_some()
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
        // И пока сеть везёт прежние кадры — тоже: экран мог остановиться, и без просьб кодировщик замолчал бы
        // навсегда со старой картинкой у зрителя. Лишний опорный кадр push_frame сам не пропустит.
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
    let rtt = conn.rtt();
    if st.desk.out.as_ref().is_none_or(|tx| tx.is_closed()) {
        let (tx, rx) = mpsc::channel(QUEUE);
        st.desk.out = Some(tx);
        st.desk.waiting_key = true;
        if let Some(p) = &mut st.desk.pace {
            p.restart();
        }
        inner.handle.spawn(async move {
            if let Err(e) = write_video(conn, rx).await {
                info!("видеопоток: {e:#}");
            }
        });
    }
    let now = Instant::now();
    if st.desk.pace.as_mut().is_some_and(|p| !p.ready(now, rtt)) {
        st.desk.waiting_key = true;
        return true;
    }
    if st.desk.waiting_key && !key {
        return true;
    }
    let tx = st.desk.out.clone().unwrap();
    match tx.try_send((data, pts_us)) {
        Ok(()) => {
            st.desk.waiting_key = false;
            if let Some(p) = &mut st.desk.pace {
                p.sent(now);
            }
        }
        // Сеть не успевает: не копим задержку, ждём следующий опорный кадр.
        Err(mpsc::error::TrySendError::Full(_)) => {
            st.desk.waiting_key = true;
            if let Some(p) = &mut st.desk.pace {
                p.slower(now);
            }
        }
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
    let mut shown = 0u32;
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
            Some(s) => {
                s.on_frame(data, pts);
                shown = shown.wrapping_add(1);
                let counts = inner.st.lock().unwrap().desk.counts;
                // Очередь сообщений полна — не страшно: следующее подтверждение включает и этот кадр.
                if counts {
                    inner.send(Msg::DeskSeen { frames: shown });
                }
            }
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
    use super::*;
    #[test]
    fn late_frames_stop_the_show_until_seen_and_lower_the_rate() {
        let (t, rtt) = (Instant::now(), Duration::from_millis(10));
        let ms = |n| t + Duration::from_millis(n);
        let mut p = Pace::default();
        for n in 0..4 {
            assert!(p.ready(ms(n * 16), rtt));
            p.sent(ms(n * 16));
        }
        p.seen(9); // прежний поток
        assert_eq!(p.flying.len(), 4);
        assert!(!p.ready(ms(300), rtt));
        assert_eq!(p.cut, 30);
        p.seen(3);
        assert!(!p.ready(ms(310), rtt), "один кадр ещё в пути");
        p.seen(4);
        assert!(p.ready(ms(320), rtt));
        assert_eq!(p.cut, 30);
        assert!(p.ready(ms(2400), rtt) && p.cut == 25);
        // Подтверждения пропали: показ не замирает навсегда.
        for n in 0..4 {
            p.sent(ms(2400 + n));
        }
        assert!(!p.ready(ms(3000), rtt));
        assert!(p.ready(ms(5500), rtt));
        for _ in 0..20 {
            p.slower(ms(5500));
        }
        assert_eq!(p.cut, 100 - MIN_RATE);
        p.restart();
        assert_eq!((p.sent, p.cut), (0, 75));
    }
    #[test]
    fn keyframe_detection() {
        assert!(is_keyframe(&[0, 0, 0, 1, 9, 0xf0, 0, 0, 0, 1, 0x67, 1, 2]));
        assert!(is_keyframe(&[0, 0, 1, 0x65, 0x88]));
        assert!(!is_keyframe(&[0, 0, 0, 1, 9, 0xf0, 0, 0, 0, 1, 0x41, 1, 2]));
    }
}
