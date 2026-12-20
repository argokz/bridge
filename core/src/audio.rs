//! «Звук ПК на устройстве»: ПК шлёт PCM (s16le, чередование каналов) отдельным однонаправленным
//! QUIC-потоком, устройство играет его через свой выход (динамик, наушники).
//!
//! Поток звука: байт вида (3), затем пакеты: u16 BE длина, данные (обычно 10 мс).
//! Отставать звуку нельзя: если сеть не успевает, пакеты выбрасываются, а не копятся.
use std::sync::Arc;

use anyhow::{bail, Result};
use log::info;
use tokio::sync::mpsc;

use crate::node::Inner;

pub const STREAM_AUDIO: u8 = 3;
/// Наибольший пакет: 100 мс стерео 48 кГц с запасом.
pub const MAX_PACKET: usize = 32 << 10;
/// Очередь отправки в пакетах (по 10 мс): больше — растёт задержка.
const QUEUE: usize = 12;

/// Куда устройство отдаёт звук (реализует хост: AudioTrack на Android).
#[cfg_attr(feature = "ffi", uniffi::export(with_foreign))]
pub trait AudioSink: Send + Sync {
    fn on_audio(&self, pcm: Vec<u8>);
    fn on_end(&self, reason: String);
}

#[derive(Default)]
pub(crate) struct AudioState {
    /// ПК: очередь пакетов в открытый поток звука.
    out: Option<mpsc::Sender<Vec<u8>>>,
    /// ПК: звук идёт на это устройство (до AudioStop или разрыва).
    pub sending: bool,
    /// Устройство: получатель звука.
    pub sink: Option<Arc<dyn AudioSink>>,
}

impl AudioState {
    /// Разрыв связи. true — ПК слал звук сюда: хосту пора вернуть звук на свои колонки.
    pub fn on_disconnect(&mut self) -> bool {
        self.out = None;
        if let Some(s) = self.sink.take() {
            s.on_end("Соединение прервано".into());
        }
        std::mem::take(&mut self.sending)
    }
}

/// ПК: отдать пакет PCM. false — сеанса нет (устройство остановило звук или не на связи).
pub(crate) fn push(inner: &Arc<Inner>, pcm: Vec<u8>) -> bool {
    let mut st = inner.st.lock().unwrap();
    if !st.audio.sending {
        return false;
    }
    if pcm.is_empty() || pcm.len() > MAX_PACKET {
        return true;
    }
    let Some(conn) = st.peer.as_ref().map(|p| p.conn.clone()) else {
        st.audio.out = None;
        return false;
    };
    if st.audio.out.as_ref().is_none_or(|tx| tx.is_closed()) {
        let (tx, rx) = mpsc::channel(QUEUE);
        st.audio.out = Some(tx);
        inner.handle.spawn(async move {
            if let Err(e) = write_audio(conn, rx).await {
                info!("поток звука: {e:#}");
            }
        });
    }
    match st.audio.out.as_ref().unwrap().try_send(pcm) {
        // Full: сеть не успевает — этот пакет пропадёт, задержка не вырастет.
        Ok(()) | Err(mpsc::error::TrySendError::Full(_)) => {}
        Err(mpsc::error::TrySendError::Closed(_)) => st.audio.out = None,
    }
    true
}

/// ПК: закрыть поток звука.
pub(crate) fn close(inner: &Inner) {
    let mut st = inner.st.lock().unwrap();
    st.audio.out = None;
    st.audio.sending = false;
}

async fn write_audio(conn: quinn::Connection, mut rx: mpsc::Receiver<Vec<u8>>) -> Result<()> {
    let mut s = conn.open_uni().await?;
    // Звук важнее видео и файлов: его задержку слышно сразу.
    s.set_priority(6)?;
    s.write_all(&[STREAM_AUDIO]).await?;
    while let Some(pcm) = rx.recv().await {
        s.write_all(&(pcm.len() as u16).to_be_bytes()).await?;
        s.write_all(&pcm).await?;
    }
    s.finish()?;
    Ok(())
}

/// Устройство: читать поток звука и отдавать пакеты получателю.
pub(crate) async fn recv_audio(inner: Arc<Inner>, mut r: quinn::RecvStream) -> Result<()> {
    let mut len = [0u8; 2];
    loop {
        match r.read_exact(&mut len).await {
            Ok(()) => {}
            Err(quinn::ReadExactError::FinishedEarly(0)) => break,
            Err(e) => bail!(e),
        }
        let n = u16::from_be_bytes(len) as usize;
        if n > MAX_PACKET {
            bail!("пакет звука слишком большой: {n}");
        }
        let mut pcm = vec![0u8; n];
        r.read_exact(&mut pcm).await?;
        // Получателя ещё нет (хост готовит выход) или уже нет — пакет пропадает.
        let sink = inner.st.lock().unwrap().audio.sink.clone();
        if let Some(s) = sink {
            s.on_audio(pcm);
        }
    }
    Ok(())
}
