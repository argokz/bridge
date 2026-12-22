//! Передача файлов: отдельный QUIC-поток на файл (до 4 параллельно), конвейер
//! «чтение+хеш на блокирующем потоке → сеть», докачка с места обрыва, проверка BLAKE3,
//! повтор после переподключения.
use std::{
    collections::{HashMap, HashSet},
    fs::File,
    os::unix::fs::{FileExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant},
};

use anyhow::{bail, Context, Result};
use bytes::Bytes;
use log::{info, warn};
use quinn::Connection;
use tokio::{
    sync::{mpsc, oneshot},
    time::timeout,
};

use crate::{api::Event, msg::Msg, node::Inner, outbox};

const CHUNK: usize = 1 << 20;
const STREAM_FILE: u8 = 0;
const MAX_ATTEMPTS: u32 = 4;
const PROGRESS_EVERY: Duration = Duration::from_millis(300);

struct Job {
    location: String,
    album: String,
    src: Arc<File>,
    name: String,
    size: u64,
    key: String,
    attempts: u32,
    running: bool,
}

struct In {
    name: String,
    size: u64,
    part: PathBuf,
    offset: u64,
}

#[derive(Default)]
pub(crate) struct FileState {
    jobs: HashMap<u64, Job>,
    accept_wait: HashMap<u64, oneshot::Sender<Option<u64>>>,
    done_wait: HashMap<u64, oneshot::Sender<bool>>,
    incoming: HashMap<u64, In>,
    writing: HashSet<PathBuf>,
}

impl FileState {
    pub fn cancel(&mut self) -> Vec<(u64, String)> {
        self.on_disconnect();
        self.jobs.drain().map(|(id, j)| (id, j.name)).collect()
    }
    pub fn on_disconnect(&mut self) {
        // Отбрасываем ожидания: задачи увидят обрыв и останутся в очереди на повтор.
        self.accept_wait.clear();
        self.done_wait.clear();
        self.incoming.clear();
    }
}

pub(crate) fn enqueue(inner: &Arc<Inner>, f: File, name: String, location: String) -> u64 {
    enqueue_inner(inner, f, name, location, String::new(), false)
}

pub(crate) fn enqueue_fd(inner: &Arc<Inner>, f: File, name: String, location: String) -> u64 {
    enqueue_inner(inner, f, name, location, String::new(), true)
}

pub(crate) fn purge(inner: &Inner) {
    if let Err(e) = std::fs::remove_dir_all(&inner.outbox) {
        if e.kind() != std::io::ErrorKind::NotFound {
            warn!("Очистка очереди: {e}");
        }
    }
}

pub(crate) fn restore(inner: &Arc<Inner>) {
    let Ok(entries) = std::fs::read_dir(&inner.outbox) else { return };
    for entry in entries.flatten() {
        let key = entry.file_name().to_string_lossy().into_owned();
        if key.len() != 32 || !key.bytes().all(|b| b.is_ascii_hexdigit()) || !entry.file_type().is_ok_and(|t| t.is_dir()) {
            continue;
        }
        match outbox::load(&entry.path()) {
            Ok((r, file)) => {
                insert(inner, file, r.name, r.location, String::new(), key, r.size);
            }
            Err(e) => {
                outbox::remove(inner, &key);
                inner.emit(Event::Error { message: format!("Не удалось восстановить передачу: {e}") });
            }
        }
    }
}

/// Имя альбома умной папки: одна безопасная подпапка (буквы, цифры, пробел, - _), до 40 символов.
pub fn album(name: &str) -> Option<String> {
    let a: String = name.trim().chars().take(40).collect();
    let ok = !a.is_empty()
        && a.chars().all(|c| c.is_alphanumeric() || " -_".contains(c))
        && !a.starts_with(['-', ' ']);
    ok.then_some(a)
}

pub(crate) fn enqueue_album(inner: &Arc<Inner>, f: File, name: String, location: String, album: String) -> u64 {
    // MediaStore rules already retry unacknowledged items; a second queue would duplicate them.
    enqueue_inner(inner, f, name, location, album, false)
}

fn enqueue_inner(inner: &Arc<Inner>, f: File, name: String, location: String, album: String, copy: bool) -> u64 {
    let meta = match f.metadata() {
        Ok(m) if m.is_file() => m,
        _ => return 0,
    };
    let size = meta.len();
    let mut random = [0; 16];
    if getrandom::fill(&mut random).is_err() {
        return 0;
    }
    let key = blake3::hash(&random).to_hex()[..32].to_string();
    let name = sanitize(&name);
    let f = if album.is_empty() {
        match outbox::persist(inner, &key, f, &name, &location, size, copy) {
            Ok(f) => f,
            Err(e) => {
                inner.emit(Event::Error { message: format!("Не удалось сохранить в очереди «{name}»: {e}") });
                return 0;
            }
        }
    } else { f };
    insert(inner, f, name, location, album, key, size)
}

fn insert(inner: &Arc<Inner>, f: File, name: String, location: String, album: String, key: String, size: u64) -> u64 {
    let id = inner.next_id();
    let mut st = inner.st.lock().unwrap();
    if st.revoked || st.files.jobs.len() >= 128 {
        if album.is_empty() { outbox::remove(inner, &key); }
        return 0;
    }
    st.files.jobs.insert(
        id,
        Job {
            src: Arc::new(f),
            location,
            album,
            name: name.clone(),
            size,
            key,
            attempts: 0,
            running: false,
        },
    );
    drop(st);
    inner.emit(Event::FileProgress {
        id,
        name,
        done: 0,
        total: size,
        incoming: false,
    });
    resume_jobs(inner);
    id
}

/// Запустить все ожидающие отправки (после подключения или постановки в очередь).
pub(crate) fn resume_jobs(inner: &Arc<Inner>) {
    let ids: Vec<u64> = {
        let mut st = inner.st.lock().unwrap();
        if st.peer.is_none() {
            return;
        }
        let ids: Vec<u64> = st
            .files
            .jobs
            .iter()
            .filter(|(_, j)| !j.running)
            .map(|(id, _)| *id)
            .collect();
        for id in &ids {
            st.files.jobs.get_mut(id).unwrap().running = true;
        }
        ids
    };
    for id in ids {
        let i = inner.clone();
        inner.handle.spawn(async move { run_job(i, id).await });
    }
}

async fn run_job(inner: Arc<Inner>, id: u64) {
    let _permit = inner.file_sem.acquire().await;
    let res = send_one(&inner, id).await;
    let location;
    let (name, finished, err) = {
        let mut st = inner.st.lock().unwrap();
        st.files.accept_wait.remove(&id);
        st.files.done_wait.remove(&id);
        let Some(job) = st.files.jobs.get_mut(&id) else {
            return;
        };
        location = job.location.clone();
        job.running = false;
        if res.is_err() && st.peer.is_none() {
            return;
        }
        let job = st.files.jobs.get_mut(&id).unwrap();
        job.attempts += 1;
        if job.album.is_empty() && (res.is_ok() || job.attempts >= MAX_ATTEMPTS) {
            outbox::remove(&inner, &job.key);
        }
        let name = job.name.clone();
        match &res {
            Ok(true) => {
                st.files.jobs.remove(&id);
                (name, true, None)
            }
            Ok(false) => {
                st.files.jobs.remove(&id);
                (name, true, Some("отклонено или повреждено".to_string()))
            }
            Err(e) if job.attempts >= MAX_ATTEMPTS => {
                st.files.jobs.remove(&id);
                (name, true, Some(format!("{e:#}")))
            }
            Err(e) => {
                info!("файл {name}: {e:#}, повторю после переподключения");
                (name, false, None)
            }
        }
    };
    if finished {
        inner.emit(Event::FileDone {
            id,
            name,
            path: err.is_none().then_some(location),
            ok: err.is_none(),
            incoming: false,
            error: err,
        });
    } else if inner.st.lock().unwrap().peer.is_some() {
        // Соединение живо, а передача упала — пробуем ещё раз чуть позже.
        tokio::time::sleep(Duration::from_secs(2)).await;
        resume_jobs(&inner);
    }
}

/// Ok(true) — доставлен и проверен; Ok(false) — отклонён/хеш не сошёлся; Err — обрыв (повторяем).
async fn send_one(inner: &Arc<Inner>, id: u64) -> Result<bool> {
    let (src, name, size, key, album, conn, cid) = {
        let st = inner.st.lock().unwrap();
        let job = st.files.jobs.get(&id).context("нет задачи")?;
        let peer = st.peer.as_ref().context("нет соединения")?;
        (
            job.src.clone(),
            job.name.clone(),
            job.size,
            job.key.clone(),
            job.album.clone(),
            peer.conn.clone(),
            peer.conn_id,
        )
    };
    let (atx, arx) = oneshot::channel();
    inner.st.lock().unwrap().files.accept_wait.insert(id, atx);
    if !inner.send_on(
        cid,
        Msg::FileOffer {
            id,
            name: name.clone(),
            size,
            key,
            album,
        },
    ) {
        bail!("нет соединения");
    }
    let offset = match timeout(Duration::from_secs(30), arx).await {
        Ok(Ok(Some(o))) if o <= size => o,
        Ok(Ok(_)) => return Ok(false),
        _ => bail!("нет ответа на предложение файла"),
    };
    let (dtx, drx) = oneshot::channel();
    inner.st.lock().unwrap().files.done_wait.insert(id, dtx);

    let mut s = conn.open_uni().await?;
    s.set_priority(-1)?; // управление и буфер всегда впереди файлов
    s.write_all(&[STREAM_FILE]).await?;
    let mut hdr = [0u8; 16];
    hdr[..8].copy_from_slice(&id.to_be_bytes());
    hdr[8..].copy_from_slice(&offset.to_be_bytes());
    s.write_all(&hdr).await?;

    // Чтение и хеширование — на блокирующем потоке, параллельно с отправкой.
    let (ctx, mut crx) = mpsc::channel::<Bytes>(8);
    let reader = tokio::task::spawn_blocking(move || -> Result<[u8; 32]> {
        let mut h = blake3::Hasher::new();
        let mut pos = 0u64;
        while pos < size {
            let n = CHUNK.min((size - pos) as usize);
            let mut buf = vec![0u8; n];
            src.read_exact_at(&mut buf, pos)?;
            h.update(&buf);
            let end = pos + n as u64;
            if end > offset {
                let start = offset.saturating_sub(pos) as usize;
                if ctx.blocking_send(Bytes::from(buf).slice(start..)).is_err() {
                    bail!("отправка прервана");
                }
            }
            pos = end;
        }
        Ok(*h.finalize().as_bytes())
    });

    let mut sent = offset;
    let mut last = Instant::now();
    while let Some(b) = crx.recv().await {
        sent += b.len() as u64;
        s.write_chunk(b).await?;
        if last.elapsed() >= PROGRESS_EVERY {
            last = Instant::now();
            inner.emit(Event::FileProgress {
                id,
                name: name.clone(),
                done: sent,
                total: size,
                incoming: false,
            });
        }
    }
    let hash = reader.await??;
    s.write_all(&hash).await?;
    s.finish()?;
    inner.emit(Event::FileProgress {
        id,
        name,
        done: size,
        total: size,
        incoming: false,
    });
    match timeout(Duration::from_secs(120), drx).await {
        Ok(Ok(ok)) => Ok(ok),
        _ => bail!("нет подтверждения"),
    }
}

pub(crate) fn on_accept(inner: &Inner, id: u64, offset: Option<u64>) {
    if let Some(tx) = inner.st.lock().unwrap().files.accept_wait.remove(&id) {
        let _ = tx.send(offset);
    }
}

pub(crate) fn on_done(inner: &Inner, id: u64, ok: bool) {
    if let Some(tx) = inner.st.lock().unwrap().files.done_wait.remove(&id) {
        let _ = tx.send(ok);
    }
}

// ───── приём ─────

pub(crate) fn on_offer(inner: &Inner, cid: u64, id: u64, name: String, size: u64, key: String, album_name: String) {
    let reject = || {
        inner.send_on(cid, Msg::FileReject { id });
    };
    let dir = if album_name.is_empty() {
        inner.dir.read().unwrap().clone()
    } else {
        let Some(a) = album(&album_name) else { return reject() };
        inner.albums.clone().unwrap_or_else(|| inner.dir.read().unwrap().clone()).join(a)
    };
    if key.len() != 32 || !key.bytes().all(|b| b.is_ascii_hexdigit()) || size > i64::MAX as u64 {
        return reject();
    }
    if let Err(e) = std::fs::create_dir_all(&dir) {
        warn!("каталог загрузок: {e}");
        return reject();
    }
    if !std::fs::symlink_metadata(&dir).is_ok_and(|m| m.is_dir()) {
        return reject();
    }
    let part = dir.join(format!(".mostik-{key}.part"));
    let offset = std::fs::symlink_metadata(&part)
        .ok()
        .filter(|m| m.is_file() && m.len() <= size)
        .map_or(0, |m| m.len());
    let mut st = inner.st.lock().unwrap();
    if st.revoked
        || st.files.incoming.len() >= 16
        || st.files.incoming.contains_key(&id)
        || st.files.writing.contains(&part)
        || st.files.incoming.values().any(|i| i.part == part)
    {
        drop(st);
        return reject();
    }
    st.files.incoming.insert(
        id,
        In {
            name: sanitize(&name),
            size,
            part,
            offset,
        },
    );
    drop(st);
    inner.send_on(cid, Msg::FileAccept { id, offset });
}

pub(crate) async fn accept_loop(inner: Arc<Inner>, conn: Connection, cid: u64) {
    while let Ok(mut r) = conn.accept_uni().await {
        let i = inner.clone();
        inner.handle.spawn(async move {
            // Первый байт — вид потока: файл или видео «Экрана компьютера».
            let mut kind = [0u8; 1];
            if !matches!(timeout(Duration::from_secs(15), r.read_exact(&mut kind)).await, Ok(Ok(_))) {
                return;
            }
            if kind[0] == crate::desk::STREAM_VIDEO {
                if let Err(e) = crate::desk::recv_video(i, r).await {
                    info!("видео: {e:#}");
                }
                return;
            }
            if kind[0] == crate::audio::STREAM_AUDIO {
                if let Err(e) = crate::audio::recv_audio(i, r).await {
                    info!("звук: {e:#}");
                }
                return;
            }
            if kind[0] == crate::desk::STREAM_SOUND {
                if let Err(e) = crate::desk::recv_sound(i, r).await {
                    info!("звук экрана: {e:#}");
                }
                return;
            }
            if kind[0] != STREAM_FILE {
                return;
            }
            let Ok(_slot) = i.receive_sem.clone().acquire_owned().await else {
                return;
            };
            let mut hdr = [0; 16];
            if !matches!(
                timeout(Duration::from_secs(15), r.read_exact(&mut hdr)).await,
                Ok(Ok(_))
            ) {
                return;
            }
            let wire = u64::from_be_bytes(hdr[..8].try_into().unwrap());
            let offset = u64::from_be_bytes(hdr[8..].try_into().unwrap());
            let inc = {
                let mut st = i.st.lock().unwrap();
                if !st.peer.as_ref().is_some_and(|p| p.conn_id == cid) {
                    return;
                }
                let Some(inc) = st.files.incoming.remove(&wire) else {
                    return;
                };
                st.files.writing.insert(inc.part.clone());
                inc
            };
            let id = i.next_id();
            let res = recv_one(&i, r, id, &inc, offset, cid).await;
            i.st.lock().unwrap().files.writing.remove(&inc.part);
            i.send_on(
                cid,
                Msg::FileDone {
                    id: wire,
                    ok: res.is_ok(),
                },
            );
            let (path, error) = match res {
                Ok(p) => (Some(p.to_string_lossy().into_owned()), None),
                Err(e) => (None, Some(format!("{e:#}"))),
            };
            i.emit(Event::FileDone {
                id,
                name: inc.name,
                path,
                ok: error.is_none(),
                incoming: true,
                error,
            });
        });
    }
}

async fn recv_one(
    inner: &Arc<Inner>,
    mut r: quinn::RecvStream,
    id: u64,
    inc: &In,
    offset: u64,
    cid: u64,
) -> Result<PathBuf> {
    if inc.offset != offset {
        bail!("Смещение не совпало")
    }
    let size = inc.size;
    inner.emit(Event::FileProgress {
        id,
        name: inc.name.clone(),
        done: offset,
        total: size,
        incoming: true,
    });
    // Запись и хеширование — на блокирующем потоке, параллельно с приёмом из сети.
    let (wtx, mut wrx) = mpsc::channel::<Bytes>(16);
    let part = inc.part.clone();
    let writer = tokio::task::spawn_blocking(move || -> Result<[u8; 32]> {
        let f = std::fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&part)?;
        f.set_len(offset)?;
        let mut h = blake3::Hasher::new();
        if offset > 0 {
            let mut buf = vec![0u8; CHUNK];
            let mut pos = 0u64;
            while pos < offset {
                let n = CHUNK.min((offset - pos) as usize);
                f.read_exact_at(&mut buf[..n], pos)?;
                h.update(&buf[..n]);
                pos += n as u64;
            }
        }
        let mut pos = offset;
        while let Some(b) = wrx.blocking_recv() {
            f.write_all_at(&b, pos)?;
            h.update(&b);
            pos += b.len() as u64;
        }
        f.sync_data()?;
        Ok(*h.finalize().as_bytes())
    });

    let mut remaining = size - offset;
    let mut tail: Vec<u8> = Vec::with_capacity(32);
    let mut last = Instant::now();
    while remaining > 0 {
        let Some(chunk) = timeout(Duration::from_secs(120), r.read_chunk(CHUNK, true)).await??
        else {
            bail!("поток оборвался")
        };
        let mut b = chunk.bytes;
        if b.len() as u64 > remaining {
            tail.extend_from_slice(&b[remaining as usize..]);
            b.truncate(remaining as usize);
        }
        remaining -= b.len() as u64;
        if wtx.send(b).await.is_err() {
            bail!("запись на диск прервалась");
        }
        if last.elapsed() >= PROGRESS_EVERY {
            last = Instant::now();
            inner.emit(Event::FileProgress {
                id,
                name: inc.name.clone(),
                done: size - remaining,
                total: size,
                incoming: true,
            });
        }
    }
    drop(wtx);
    while tail.len() < 32 {
        match timeout(
            Duration::from_secs(120),
            r.read_chunk(32 - tail.len(), true),
        )
        .await??
        {
            Some(c) => tail.extend_from_slice(&c.bytes),
            None => bail!("нет контрольной суммы"),
        }
    }
    let got = writer.await??;
    if got[..] != tail[..32] {
        let _ = std::fs::remove_file(&inc.part);
        bail!("Контрольная сумма не совпала")
    }
    let guard = inner.st.lock().unwrap();
    if !guard.peer.as_ref().is_some_and(|p| p.conn_id == cid) {
        bail!("Соединение прервано")
    }
    let dir = inc.part.parent().context("Нет папки")?;
    loop {
        let dest = unique_path(dir, &inc.name);
        // Резервирование через O_EXCL: конкурирующие отправки не заменяют чужие файлы.
        match File::create_new(&dest) {
            Ok(_) => {
                if let Err(e) = std::fs::rename(&inc.part, &dest) {
                    let _ = std::fs::remove_file(&dest);
                    return Err(e.into());
                }
                return Ok(dest);
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e.into()),
        }
    }
}

pub fn sanitize(name: &str) -> String {
    let mut n = String::new();
    for c in name.trim().trim_start_matches('.').trim().chars() {
        if n.len() + c.len_utf8() > 190 {
            break;
        }
        n.push(
            if c.is_control()
                || matches!(c, '/' | '\\' | ':' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
            {
                '_'
            } else {
                c
            },
        );
    }
    if n.trim_matches(['.', ' ']).is_empty() {
        "file".into()
    } else {
        n
    }
}

pub fn unique_path(dir: &Path, name: &str) -> PathBuf {
    let p = dir.join(name);
    if p.symlink_metadata().is_err() {
        return p;
    }
    let (stem, ext) = match name.rfind('.') {
        Some(i) if i > 0 => (&name[..i], &name[i..]),
        _ => (name, ""),
    };
    (1..)
        .map(|i| dir.join(format!("{stem} ({i}){ext}")))
        .find(|p| p.symlink_metadata().is_err())
        .unwrap()
}
