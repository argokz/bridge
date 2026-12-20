//! Файлы устройства для соседа: список, чтение и запись папки, которую владелец открыл этой паре.
//! Каждый запрос — отдельный двунаправленный QUIC-поток: запросы идут параллельно и не мешают
//! управляющему каналу. Пути проверяются строго: выйти выше открытой папки нельзя ни через «..»,
//! ни через символические ссылки. Запись идёт во временный файл и становится видимой целиком.
use std::{
    path::{Component, Path, PathBuf},
    sync::{atomic::Ordering, Arc},
    time::{Duration, UNIX_EPOCH},
};

use log::debug;
use quinn::{Connection, RecvStream, SendStream};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use tokio::{
    io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt},
    sync::Semaphore,
    time::timeout,
};

use crate::{api::Event, node::Inner};

/// Первый байт двунаправленного потока: запрос к файлам.
pub const STREAM_FS: u8 = 2;
/// Режимы доступа, которые владелец даёт паре.
pub const OFF: u8 = 0;
pub const READ: u8 = 1;
pub const WRITE: u8 = 2;

const MAX_FRAME: usize = 8 << 20;
const MAX_ENTRIES: usize = 50_000;
const CHUNK: usize = 256 << 10;
const HEAD_TIMEOUT: Duration = Duration::from_secs(15);

#[derive(Serialize, Deserialize, Debug, Clone)]
pub enum Req {
    List { path: String },
    Stat { path: String },
    Read { path: String, offset: u64, len: u64 },
    /// Тело файла идёт следом до конца потока.
    Write { path: String, create_new: bool },
    Mkdir { path: String },
    Remove { path: String },
    Rename { from: String, to: String },
    Copy { from: String, to: String },
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
#[cfg_attr(feature = "ffi", derive(uniffi::Record))]
pub struct Entry {
    pub name: String,
    pub dir: bool,
    pub size: u64,
    /// Время изменения, мс от эпохи Unix.
    pub mtime: u64,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
pub enum Fail {
    NotFound,
    Forbidden,
    Exists,
    /// Владелец не открыл файлы этой паре (или нет связи с поддержкой файлов).
    Off,
    Other,
}

#[derive(Serialize, Deserialize, Debug)]
enum Resp {
    Ok,
    Entry(Entry),
    Entries(Vec<Entry>),
    Err(Fail, String),
}

type Res<T> = std::result::Result<T, (Fail, String)>;

fn fail<T>(f: Fail, text: &str) -> Res<T> {
    Err((f, text.to_owned()))
}

fn io(e: std::io::Error) -> (Fail, String) {
    use std::io::ErrorKind::*;
    let f = match e.kind() {
        NotFound => Fail::NotFound,
        PermissionDenied => Fail::Forbidden,
        AlreadyExists => Fail::Exists,
        _ => match e.raw_os_error() {
            Some(libc::ENOTEMPTY) | Some(libc::EEXIST) => Fail::Exists,
            Some(libc::EACCES) | Some(libc::EPERM) | Some(libc::EROFS) => Fail::Forbidden,
            _ => Fail::Other,
        },
    };
    (f, e.to_string())
}

async fn write_frame<T: Serialize>(s: &mut SendStream, v: &T) -> anyhow::Result<()> {
    let body = postcard::to_allocvec(v)?;
    anyhow::ensure!(body.len() <= MAX_FRAME, "слишком большой ответ");
    s.write_all(&(body.len() as u32).to_be_bytes()).await?;
    s.write_all(&body).await?;
    Ok(())
}

async fn read_frame<T: DeserializeOwned>(r: &mut RecvStream) -> anyhow::Result<T> {
    let mut len = [0u8; 4];
    r.read_exact(&mut len).await?;
    let n = u32::from_be_bytes(len) as usize;
    anyhow::ensure!(n <= MAX_FRAME, "слишком большой кадр: {n}");
    let mut b = vec![0u8; n];
    r.read_exact(&mut b).await?;
    Ok(postcard::from_bytes(&b)?)
}

fn entry(name: String, m: &std::fs::Metadata) -> Entry {
    Entry {
        name,
        dir: m.is_dir(),
        size: if m.is_dir() { 0 } else { m.len() },
        mtime: m
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map_or(0, |d| d.as_millis() as u64),
    }
}

/// Путь внутри открытой папки. «..», NUL и выход через символические ссылки запрещены.
pub(crate) fn resolve(root: &Path, path: &str) -> Res<PathBuf> {
    let mut out = root.to_path_buf();
    for c in path.split('/') {
        match c {
            "" | "." => {}
            ".." => return fail(Fail::Forbidden, "Путь выходит за пределы папки"),
            c if c.contains('\0') || c.len() > 255 => return fail(Fail::Forbidden, "Недопустимое имя"),
            c => {
                // Одна обычная компонента: никаких «C:» и корней.
                if !matches!(Path::new(c).components().next(), Some(Component::Normal(_))) {
                    return fail(Fail::Forbidden, "Недопустимое имя");
                }
                out.push(c)
            }
        }
    }
    let real_root = std::fs::canonicalize(root).map_err(io)?;
    // Ближайший существующий предок (или сам путь) обязан лежать внутри корня.
    let mut probe = out.as_path();
    loop {
        match std::fs::canonicalize(probe) {
            Ok(real) => {
                if !real.starts_with(&real_root) {
                    return fail(Fail::Forbidden, "Ссылка ведёт за пределы папки");
                }
                break;
            }
            Err(_) => match probe.parent() {
                Some(p) if p.starts_with(root) => probe = p,
                _ => return fail(Fail::Forbidden, "Путь выходит за пределы папки"),
            },
        }
    }
    Ok(out)
}

/// Открытые папки: (имя, путь). Одна папка — сама корень; несколько — сверху их список.
pub(crate) type Roots = Vec<(String, PathBuf)>;

/// Где путь соседа: виртуальный верх со списком папок или настоящий путь внутри одной из них.
enum Loc {
    Top,
    Real(PathBuf, PathBuf),
}

fn locate(roots: &Roots, path: &str) -> Res<Loc> {
    match roots.as_slice() {
        [] => fail(Fail::Off, "Доступ к файлам на устройстве выключен"),
        [(_, root)] => Ok(Loc::Real(root.clone(), resolve(root, path)?)),
        many => {
            let trimmed = path.trim_start_matches('/');
            if trimmed.is_empty() {
                return Ok(Loc::Top);
            }
            let (first, rest) = trimmed.split_once('/').unwrap_or((trimmed, ""));
            let (_, root) = many.iter().find(|(n, _)| n == first).ok_or((Fail::NotFound, "Нет такой папки".to_owned()))?;
            Ok(Loc::Real(root.clone(), resolve(root, rest)?))
        }
    }
}

/// Настоящий путь, который можно менять: не верх и не сама открытая папка.
fn inner_path(roots: &Roots, path: &str) -> Res<PathBuf> {
    match locate(roots, path)? {
        Loc::Real(root, p) if p != root => Ok(p),
        _ => fail(Fail::Forbidden, "Недопустимое имя"),
    }
}

fn real_path(roots: &Roots, path: &str) -> Res<(PathBuf, PathBuf)> {
    match locate(roots, path)? {
        Loc::Real(root, p) => Ok((root, p)),
        Loc::Top => fail(Fail::Forbidden, "Это список папок"),
    }
}

fn top(roots: &Roots) -> Vec<Entry> {
    roots
        .iter()
        .filter_map(|(n, p)| std::fs::metadata(p).ok().map(|m| entry(n.clone(), &m)))
        .collect()
}

// ───── сервер: отвечает соседу ─────

pub(crate) async fn serve_loop(l: Arc<Inner>, conn: Connection, cid: u64) {
    let slots = Arc::new(Semaphore::new(16));
    while let Ok((s, mut r)) = conn.accept_bi().await {
        let (l, slots) = (l.clone(), slots.clone());
        l.handle.clone().spawn(async move {
            let Ok(_slot) = slots.acquire_owned().await else { return };
            let mut kind = [0u8; 1];
            if !matches!(timeout(HEAD_TIMEOUT, r.read_exact(&mut kind)).await, Ok(Ok(_))) || kind[0] != STREAM_FS {
                return;
            }
            if let Err(e) = serve(&l, cid, s, r).await {
                debug!("файлы: {e:#}");
            }
        });
    }
}

async fn serve(l: &Inner, cid: u64, mut s: SendStream, mut r: RecvStream) -> anyhow::Result<()> {
    let req: Req = timeout(HEAD_TIMEOUT, read_frame(&mut r)).await??;
    let current = l.st.lock().unwrap().peer.as_ref().is_some_and(|p| p.conn_id == cid);
    let mode = if current { l.share.load(Ordering::Acquire) } else { OFF };
    // Разовый доступ «Продолжить»: только чтение одного файла, даже если папки не открыты.
    if let Some(file) = grant(l, current, &req) {
        let req = match req {
            Req::Read { offset, len, .. } => Req::Read { path: "/".into(), offset, len },
            _ => Req::Stat { path: "/".into() },
        };
        let res = handle(l, READ, &vec![(String::new(), file)], req, &mut s, &mut r).await;
        return finish(s, res).await;
    }
    let roots = l.share_root.read().unwrap().clone();
    let res = if mode != OFF && !roots.is_empty() {
        handle(l, mode, &roots, req, &mut s, &mut r).await
    } else {
        fail(Fail::Off, "Доступ к файлам на устройстве выключен")
    };
    finish(s, res).await
}

/// Путь разового доступа: "/.mostik-continue/<token>".
pub const GRANT_DIR: &str = "/.mostik-continue/";

fn grant(l: &Inner, current: bool, req: &Req) -> Option<PathBuf> {
    let path = match req {
        Req::Read { path, .. } | Req::Stat { path } => path,
        _ => return None,
    };
    let token = path.strip_prefix(GRANT_DIR)?;
    current.then(|| l.granted(token)).flatten()
}

async fn finish(mut s: SendStream, res: Res<Option<Resp>>) -> anyhow::Result<()> {
    match res {
        Ok(Some(resp)) => write_frame(&mut s, &resp).await?,
        Ok(None) => {}
        Err((f, text)) => write_frame(&mut s, &Resp::Err(f, text)).await?,
    }
    let _ = s.finish();
    // Дождаться, пока сосед прочтёт ответ.
    let _ = timeout(HEAD_TIMEOUT, s.stopped()).await;
    Ok(())
}

async fn blocking<T: Send + 'static>(f: impl FnOnce() -> Res<T> + Send + 'static) -> Res<T> {
    tokio::task::spawn_blocking(f).await.unwrap_or_else(|_| fail(Fail::Other, "Сбой чтения"))
}

async fn handle(l: &Inner, mode: u8, roots: &Roots, req: Req, s: &mut SendStream, r: &mut RecvStream) -> Res<Option<Resp>> {
    let writes = !matches!(req, Req::List { .. } | Req::Stat { .. } | Req::Read { .. });
    if writes && mode < WRITE {
        return fail(Fail::Forbidden, "Устройство разрешило только просмотр");
    }
    match req {
        Req::List { path } => {
            let (root, dir) = match locate(roots, &path)? {
                Loc::Top => return Ok(Some(Resp::Entries(top(roots)))),
                Loc::Real(root, dir) => (root, dir),
            };
            let real_root = std::fs::canonicalize(&root).map_err(io)?;
            let list = blocking(move || {
                let mut out = Vec::new();
                for e in std::fs::read_dir(&dir).map_err(io)?.flatten() {
                    if out.len() >= MAX_ENTRIES {
                        break;
                    }
                    let Some(name) = e.file_name().to_str().map(str::to_owned) else { continue };
                    // Ссылки показываем по цели; висячие и ведущие наружу пропускаем.
                    if e.file_type().is_ok_and(|t| t.is_symlink())
                        && !std::fs::canonicalize(e.path()).is_ok_and(|real| real.starts_with(&real_root))
                    {
                        continue;
                    }
                    if let Ok(m) = std::fs::metadata(e.path()) {
                        out.push(entry(name, &m));
                    }
                }
                Ok(out)
            })
            .await?;
            Ok(Some(Resp::Entries(list)))
        }
        Req::Stat { path } => {
            let p = match locate(roots, &path)? {
                Loc::Top => return Ok(Some(Resp::Entry(Entry { name: String::new(), dir: true, size: 0, mtime: 0 }))),
                Loc::Real(_, p) => p,
            };
            let m = tokio::fs::metadata(&p).await.map_err(io)?;
            Ok(Some(Resp::Entry(entry(name_of(&p), &m))))
        }
        Req::Read { path, offset, len } => {
            let (_, p) = real_path(roots, &path)?;
            let mut f = tokio::fs::File::open(&p).await.map_err(io)?;
            let m = f.metadata().await.map_err(io)?;
            if !m.is_file() {
                return fail(Fail::Forbidden, "Это папка");
            }
            let offset = offset.min(m.len());
            let mut left = len.min(m.len() - offset);
            write_frame(s, &Resp::Entry(entry(name_of(&p), &m))).await.map_err(|e| (Fail::Other, e.to_string()))?;
            f.seek(std::io::SeekFrom::Start(offset)).await.map_err(io)?;
            let mut buf = vec![0u8; CHUNK];
            while left > 0 {
                let n = f.read(&mut buf[..CHUNK.min(left as usize)]).await.map_err(io)?;
                if n == 0 {
                    break;
                }
                if s.write_all(&buf[..n]).await.is_err() {
                    break; // сосед закрыл поток (перемотка, отмена)
                }
                left -= n as u64;
            }
            Ok(None)
        }
        Req::Write { path, create_new } => {
            let p = inner_path(roots, &path)?;
            if create_new && tokio::fs::try_exists(&p).await.unwrap_or(false) {
                return fail(Fail::Exists, "Файл уже есть");
            }
            if tokio::fs::metadata(&p).await.is_ok_and(|m| m.is_dir()) {
                return fail(Fail::Forbidden, "Это папка");
            }
            let tmp = p.with_file_name(format!(".{}.mostik-part", name_of(&p)));
            let result = async {
                let mut f = tokio::fs::File::create(&tmp).await.map_err(io)?;
                let mut buf = vec![0u8; CHUNK];
                loop {
                    match r.read(&mut buf).await {
                        Ok(Some(n)) => f.write_all(&buf[..n]).await.map_err(io)?,
                        Ok(None) => break,
                        Err(e) => return fail(Fail::Other, &format!("Передача прервана: {e}")),
                    }
                }
                f.sync_all().await.map_err(io)?;
                drop(f);
                tokio::fs::rename(&tmp, &p).await.map_err(io)
            }
            .await;
            if result.is_err() {
                let _ = tokio::fs::remove_file(&tmp).await;
            }
            result?;
            changed(l, &p);
            let m = tokio::fs::metadata(&p).await.map_err(io)?;
            Ok(Some(Resp::Entry(entry(name_of(&p), &m))))
        }
        Req::Mkdir { path } => {
            let p = inner_path(roots, &path)?;
            tokio::fs::create_dir(&p).await.map_err(io)?;
            changed(l, &p);
            Ok(Some(Resp::Ok))
        }
        Req::Remove { path } => {
            let p = inner_path(roots, &path)?;
            // Папку — только пустую: обход и удаление по одному делает WebDAV-сторона.
            let m = tokio::fs::symlink_metadata(&p).await.map_err(io)?;
            if m.is_dir() { tokio::fs::remove_dir(&p).await } else { tokio::fs::remove_file(&p).await }.map_err(io)?;
            changed(l, &p);
            Ok(Some(Resp::Ok))
        }
        Req::Rename { from, to } => {
            let (a, b) = (inner_path(roots, &from)?, inner_path(roots, &to)?);
            tokio::fs::rename(&a, &b).await.map_err(io)?;
            changed(l, &a);
            changed(l, &b);
            Ok(Some(Resp::Ok))
        }
        Req::Copy { from, to } => {
            let (a, b) = (real_path(roots, &from)?.1, inner_path(roots, &to)?);
            let dest = b.clone();
            blocking(move || std::fs::copy(&a, &dest).map(|_| ()).map_err(io)).await?;
            changed(l, &b);
            Ok(Some(Resp::Ok))
        }
    }
}

fn name_of(p: &Path) -> String {
    p.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()
}

/// Сообщить приложению, что файл изменился (Android: медиатека должна увидеть новые снимки).
fn changed(l: &Inner, p: &Path) {
    l.emit(Event::FsChanged { path: p.to_string_lossy().into_owned() });
}

impl Fail {
    pub fn text(self) -> &'static str {
        match self {
            Fail::NotFound => "Файл не найден",
            Fail::Forbidden => "Нет доступа",
            Fail::Exists => "Уже существует",
            Fail::Off => "Доступ к файлам выключен",
            Fail::Other => "Нет связи с устройством",
        }
    }
}

impl From<Fail> for crate::api::CoreError {
    fn from(f: Fail) -> Self {
        crate::api::CoreError::Failed(f.text().into())
    }
}

/// Открытый на чтение файл соседа: поток продолжается, пока чтение идёт подряд.
pub(crate) struct Open {
    remote: Remote,
    path: String,
    size: u64,
    reader: Option<(u64, Reader)>,
}

impl Open {
    pub(crate) async fn new(remote: Remote, path: String) -> Result<Self, Fail> {
        let e = remote.stat(&path).await?;
        if e.dir {
            return Err(Fail::Forbidden);
        }
        Ok(Self { remote, path, size: e.size, reader: None })
    }
    pub(crate) fn size(&self) -> u64 {
        self.size
    }
    pub(crate) async fn read_at(&mut self, offset: u64, len: usize) -> Result<Vec<u8>, Fail> {
        if offset >= self.size || len == 0 {
            return Ok(Vec::new());
        }
        if !self.reader.as_ref().is_some_and(|(at, _)| *at == offset) {
            let r = self.remote.read(&self.path, offset, self.size - offset).await?;
            self.reader = Some((offset, r));
        }
        let (at, r) = self.reader.as_mut().unwrap();
        let mut out = Vec::with_capacity(len.min(4 << 20));
        while out.len() < len {
            match r.chunk(len - out.len()).await? {
                Some(c) => out.extend_from_slice(&c),
                None => break,
            }
        }
        *at += out.len() as u64;
        Ok(out)
    }
}

// ───── клиент: файлы соседа ─────

/// Доступ к файлам одного сопряжённого устройства.
#[derive(Clone)]
pub struct Remote {
    pub(crate) l: Arc<Inner>,
}

/// Чтение файла соседа: заголовок и поток данных.
pub struct Reader {
    pub entry: Entry,
    r: RecvStream,
}

impl Reader {
    /// Следующий кусок данных (не больше max байт); None — конец.
    pub async fn chunk(&mut self, max: usize) -> Result<Option<bytes::Bytes>, Fail> {
        match self.r.read_chunk(max, true).await {
            Ok(c) => Ok(c.map(|c| c.bytes)),
            Err(_) => Err(Fail::Other),
        }
    }
}

/// Запись файла соседу: данные потоком, итог — после finish.
pub struct Writer {
    s: SendStream,
    r: RecvStream,
}

impl Writer {
    pub async fn write(&mut self, data: &[u8]) -> Result<(), Fail> {
        self.s.write_all(data).await.map_err(|_| Fail::Other)
    }
    pub async fn finish(mut self) -> Result<Entry, Fail> {
        self.s.finish().map_err(|_| Fail::Other)?;
        match read_frame::<Resp>(&mut self.r).await {
            Ok(Resp::Entry(e)) => Ok(e),
            Ok(Resp::Err(f, _)) => Err(f),
            _ => Err(Fail::Other),
        }
    }
}

impl Remote {
    /// Какой доступ сосед дал этому устройству (0 — никакого).
    pub fn mode(&self) -> u8 {
        self.l.st.lock().unwrap().peer.as_ref().filter(|p| p.files).map_or(OFF, |p| p.remote_files)
    }

    async fn open(&self, req: &Req) -> Result<(SendStream, RecvStream), Fail> {
        // Разовый доступ «Продолжить» не зависит от открытых папок.
        let granted = matches!(req, Req::Read { path, .. } | Req::Stat { path } if path.starts_with(GRANT_DIR));
        let conn = {
            let st = self.l.st.lock().unwrap();
            match st.peer.as_ref() {
                Some(p) if p.files && (p.remote_files != OFF || (granted && p.cont)) => p.conn.clone(),
                Some(_) => return Err(Fail::Off),
                None => return Err(Fail::Other),
            }
        };
        let (mut s, r) = timeout(HEAD_TIMEOUT, conn.open_bi()).await.map_err(|_| Fail::Other)?.map_err(|_| Fail::Other)?;
        s.write_all(&[STREAM_FS]).await.map_err(|_| Fail::Other)?;
        write_frame(&mut s, req).await.map_err(|_| Fail::Other)?;
        Ok((s, r))
    }

    async fn ask(&self, req: Req) -> Result<Resp, Fail> {
        let (mut s, mut r) = self.open(&req).await?;
        let _ = s.finish();
        let resp: Resp = timeout(HEAD_TIMEOUT, read_frame(&mut r)).await.map_err(|_| Fail::Other)?.map_err(|_| Fail::Other)?;
        match resp {
            Resp::Err(f, text) => {
                debug!("файлы соседа: {text}");
                Err(f)
            }
            other => Ok(other),
        }
    }

    pub async fn list(&self, path: &str) -> Result<Vec<Entry>, Fail> {
        match self.ask(Req::List { path: path.into() }).await? {
            Resp::Entries(v) => Ok(v),
            _ => Err(Fail::Other),
        }
    }
    pub async fn stat(&self, path: &str) -> Result<Entry, Fail> {
        match self.ask(Req::Stat { path: path.into() }).await? {
            Resp::Entry(e) => Ok(e),
            _ => Err(Fail::Other),
        }
    }
    pub async fn read(&self, path: &str, offset: u64, len: u64) -> Result<Reader, Fail> {
        let (mut s, mut r) = self.open(&Req::Read { path: path.into(), offset, len }).await?;
        let _ = s.finish();
        match timeout(HEAD_TIMEOUT, read_frame(&mut r)).await.map_err(|_| Fail::Other)?.map_err(|_| Fail::Other)? {
            Resp::Entry(entry) => Ok(Reader { entry, r }),
            Resp::Err(f, _) => Err(f),
            _ => Err(Fail::Other),
        }
    }
    pub async fn write(&self, path: &str, create_new: bool) -> Result<Writer, Fail> {
        let (s, r) = self.open(&Req::Write { path: path.into(), create_new }).await?;
        Ok(Writer { s, r })
    }
    pub async fn mkdir(&self, path: &str) -> Result<(), Fail> {
        self.ask(Req::Mkdir { path: path.into() }).await.map(|_| ())
    }
    pub async fn remove(&self, path: &str) -> Result<(), Fail> {
        self.ask(Req::Remove { path: path.into() }).await.map(|_| ())
    }
    pub async fn rename(&self, from: &str, to: &str) -> Result<(), Fail> {
        self.ask(Req::Rename { from: from.into(), to: to.into() }).await.map(|_| ())
    }
    pub async fn copy(&self, from: &str, to: &str) -> Result<(), Fail> {
        self.ask(Req::Copy { from: from.into(), to: to.into() }).await.map(|_| ())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolve_stays_inside_root() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("share");
        std::fs::create_dir_all(root.join("a")).unwrap();
        std::fs::write(dir.path().join("secret"), b"x").unwrap();
        assert_eq!(resolve(&root, "/a/b.txt").unwrap(), root.join("a/b.txt"));
        assert_eq!(resolve(&root, "").unwrap(), root);
        assert_eq!(resolve(&root, "/a/../../secret").unwrap_err().0, Fail::Forbidden);
        assert_eq!(resolve(&root, "/a\0b").unwrap_err().0, Fail::Forbidden);
        std::os::unix::fs::symlink(dir.path(), root.join("out")).unwrap();
        assert_eq!(resolve(&root, "/out/secret").unwrap_err().0, Fail::Forbidden);
        assert_eq!(resolve(&root, "/out/new.txt").unwrap_err().0, Fail::Forbidden);
        std::os::unix::fs::symlink(root.join("a"), root.join("in")).unwrap();
        assert!(resolve(&root, "/in/x").is_ok());
    }
}
