//! Локальный WebDAV-шлюз: файлы сопряжённых устройств для Nautilus (gvfs) и Finder.
//! Слушает только 127.0.0.1, каждый запрос обязан начинаться с секретного префикса.
//! Корень — устройства, открывшие доступ: /<префикс>/<отпечаток[..16]>/путь.
use std::{
    collections::HashMap,
    convert::Infallible,
    io::SeekFrom,
    net::SocketAddr,
    sync::{Arc, Mutex},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result};
use bytes::Bytes;
use dav_server::{
    davpath::DavPath,
    fakels::FakeLs,
    fs::{
        DavDirEntry, DavFile, DavFileSystem, DavMetaData, FsError, FsFuture, FsResult, FsStream,
        OpenOptions, ReadDirMeta,
    },
    DavHandler,
};
use futures_util::{stream, FutureExt};
use hyper::{server::conn::http1, service::service_fn};
use hyper_util::rt::TokioIo;
use log::debug;

use crate::{
    fs::{Entry, Fail, Reader, Remote, Writer},
    node::Node,
};

const ID_LEN: usize = 16;
const META_TTL: Duration = Duration::from_secs(3);

fn err(f: Fail) -> FsError {
    match f {
        Fail::NotFound => FsError::NotFound,
        Fail::Forbidden | Fail::Off => FsError::Forbidden,
        Fail::Exists => FsError::Exists,
        Fail::Other => FsError::GeneralFailure,
    }
}

#[derive(Debug, Clone)]
struct Meta {
    dir: bool,
    size: u64,
    mtime: u64,
}

impl Meta {
    fn of(e: &Entry) -> Self {
        Self { dir: e.dir, size: e.size, mtime: e.mtime }
    }
    fn dir() -> Self {
        Self { dir: true, size: 0, mtime: 0 }
    }
}

impl DavMetaData for Meta {
    fn len(&self) -> u64 {
        self.size
    }
    fn modified(&self) -> FsResult<SystemTime> {
        Ok(UNIX_EPOCH + Duration::from_millis(self.mtime))
    }
    fn is_dir(&self) -> bool {
        self.dir
    }
    fn is_symlink(&self) -> bool {
        false
    }
}

struct DirEntry {
    name: String,
    meta: Meta,
}

impl DavDirEntry for DirEntry {
    fn name(&self) -> Vec<u8> {
        self.name.as_bytes().to_vec()
    }
    fn metadata(&self) -> FsFuture<'_, Box<dyn DavMetaData>> {
        let m = self.meta.clone();
        async move { Ok(Box::new(m) as Box<dyn DavMetaData>) }.boxed()
    }
}

type MetaCache = HashMap<(String, String), (Instant, Meta)>;

/// Устройство и путь внутри него из пути запроса.
enum Target {
    Root,
    Device(Remote, String),
}

#[derive(Clone)]
struct Devices {
    node: Arc<Node>,
    /// (устройство, путь) → сведения: Nautilus спрашивает одно и то же много раз подряд.
    cache: Arc<Mutex<MetaCache>>,
}

impl Devices {
    fn target(&self, path: &DavPath) -> FsResult<(String, Target)> {
        let raw = String::from_utf8(path.as_bytes().to_vec()).map_err(|_| FsError::NotFound)?;
        let trimmed = raw.trim_matches('/');
        if trimmed.is_empty() {
            return Ok((String::new(), Target::Root));
        }
        let (id, rest) = trimmed.split_once('/').unwrap_or((trimmed, ""));
        let fp = self
            .node
            .file_peers()
            .into_iter()
            .map(|(fp, _)| fp)
            .find(|fp| fp.len() > ID_LEN && &fp[..ID_LEN] == id)
            .ok_or(FsError::NotFound)?;
        let remote = self.node.remote_files(&fp).ok_or(FsError::NotFound)?;
        Ok((fp, Target::Device(remote, format!("/{rest}"))))
    }
    fn cached(&self, fp: &str, path: &str) -> Option<Meta> {
        let c = self.cache.lock().unwrap();
        c.get(&(fp.to_owned(), path.to_owned())).filter(|(t, _)| t.elapsed() < META_TTL).map(|(_, m)| m.clone())
    }
    fn remember(&self, fp: &str, path: &str, m: Meta) {
        let mut c = self.cache.lock().unwrap();
        if c.len() > 20_000 {
            c.retain(|_, (t, _)| t.elapsed() < META_TTL);
        }
        c.insert((fp.to_owned(), path.to_owned()), (Instant::now(), m));
    }
    /// После изменения: забыть сведения об этом пути и его папке.
    fn forget(&self, fp: &str, path: &str) {
        let parent = path.rsplit_once('/').map_or("/", |(p, _)| if p.is_empty() { "/" } else { p }).to_owned();
        let mut c = self.cache.lock().unwrap();
        c.retain(|(f, p), _| f != fp || (p != path && *p != parent && !p.starts_with(&format!("{path}/"))));
    }
    async fn meta(&self, path: &DavPath) -> FsResult<Meta> {
        match self.target(path)? {
            (_, Target::Root) => Ok(Meta::dir()),
            (fp, Target::Device(remote, p)) => {
                if p == "/" {
                    return Ok(Meta::dir());
                }
                if let Some(m) = self.cached(&fp, &p) {
                    return Ok(m);
                }
                let m = Meta::of(&remote.stat(&p).await.map_err(err)?);
                self.remember(&fp, &p, m.clone());
                Ok(m)
            }
        }
    }
    async fn change(&self, path: &DavPath, op: impl AsyncFnOnce(&Remote, &str) -> Result<(), Fail>) -> FsResult<()> {
        match self.target(path)? {
            (fp, Target::Device(remote, p)) if p != "/" => {
                let res = op(&remote, &p).await.map_err(err);
                self.forget(&fp, &p);
                res
            }
            _ => Err(FsError::Forbidden),
        }
    }
}

impl DavFileSystem for Devices {
    fn open<'a>(&'a self, path: &'a DavPath, options: OpenOptions) -> FsFuture<'a, Box<dyn DavFile>> {
        async move {
            let (fp, Target::Device(remote, p)) = self.target(path)? else {
                return Err(FsError::Forbidden);
            };
            if options.write || options.append || options.truncate || options.create || options.create_new {
                if options.append {
                    return Err(FsError::NotImplemented);
                }
                let w = remote.write(&p, options.create_new).await.map_err(err)?;
                self.forget(&fp, &p);
                return Ok(Box::new(File::Write(Some(w), 0, self.clone(), fp, p)) as Box<dyn DavFile>);
            }
            let m = self.meta(path).await?;
            if m.dir {
                return Err(FsError::Forbidden);
            }
            Ok(Box::new(File::Read { remote, path: p, meta: m, pos: 0, reader: None }) as Box<dyn DavFile>)
        }
        .boxed()
    }

    fn read_dir<'a>(&'a self, path: &'a DavPath, _meta: ReadDirMeta) -> FsFuture<'a, FsStream<Box<dyn DavDirEntry>>> {
        async move {
            let entries: Vec<DirEntry> = match self.target(path)? {
                (_, Target::Root) => self
                    .node
                    .file_peers()
                    .into_iter()
                    .map(|(fp, _)| DirEntry { name: fp[..ID_LEN].to_owned(), meta: Meta::dir() })
                    .collect(),
                (fp, Target::Device(remote, p)) => {
                    let list = remote.list(&p).await.map_err(err)?;
                    let base = p.trim_end_matches('/');
                    list.into_iter()
                        .map(|e| {
                            let m = Meta::of(&e);
                            self.remember(&fp, &format!("{base}/{}", e.name), m.clone());
                            DirEntry { name: e.name, meta: m }
                        })
                        .collect()
                }
            };
            let items = entries.into_iter().map(|e| Ok(Box::new(e) as Box<dyn DavDirEntry>));
            Ok(Box::pin(stream::iter(items)) as FsStream<Box<dyn DavDirEntry>>)
        }
        .boxed()
    }

    fn metadata<'a>(&'a self, path: &'a DavPath) -> FsFuture<'a, Box<dyn DavMetaData>> {
        async move { Ok(Box::new(self.meta(path).await?) as Box<dyn DavMetaData>) }.boxed()
    }
    // Ссылки устройство уже разрешило само (и не выпустило наружу).
    fn symlink_metadata<'a>(&'a self, path: &'a DavPath) -> FsFuture<'a, Box<dyn DavMetaData>> {
        self.metadata(path)
    }

    fn create_dir<'a>(&'a self, path: &'a DavPath) -> FsFuture<'a, ()> {
        self.change(path, async |r, p| r.mkdir(p).await).boxed()
    }
    fn remove_dir<'a>(&'a self, path: &'a DavPath) -> FsFuture<'a, ()> {
        self.change(path, async |r, p| r.remove(p).await).boxed()
    }
    fn remove_file<'a>(&'a self, path: &'a DavPath) -> FsFuture<'a, ()> {
        self.change(path, async |r, p| r.remove(p).await).boxed()
    }
    fn rename<'a>(&'a self, from: &'a DavPath, to: &'a DavPath) -> FsFuture<'a, ()> {
        async move {
            let (fa, Target::Device(remote, a)) = self.target(from)? else { return Err(FsError::Forbidden) };
            let (fb, Target::Device(_, b)) = self.target(to)? else { return Err(FsError::Forbidden) };
            if fa != fb {
                return Err(FsError::IsRemote); // между устройствами — копированием
            }
            let res = remote.rename(&a, &b).await.map_err(err);
            self.forget(&fa, &a);
            self.forget(&fa, &b);
            res
        }
        .boxed()
    }
    fn copy<'a>(&'a self, from: &'a DavPath, to: &'a DavPath) -> FsFuture<'a, ()> {
        async move {
            let (fa, Target::Device(remote, a)) = self.target(from)? else { return Err(FsError::Forbidden) };
            let (fb, Target::Device(_, b)) = self.target(to)? else { return Err(FsError::Forbidden) };
            if fa != fb {
                return Err(FsError::IsRemote);
            }
            let res = remote.copy(&a, &b).await.map_err(err);
            self.forget(&fa, &b);
            res
        }
        .boxed()
    }
}

/// Открытый файл: чтение потоком с перемоткой или запись потоком.
enum File {
    Read { remote: Remote, path: String, meta: Meta, pos: u64, reader: Option<(u64, Reader)> },
    /// Запись, записано байт, файловая система для сброса кэша, устройство, путь.
    Write(Option<Writer>, u64, Devices, String, String),
}

impl std::fmt::Debug for File {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self { File::Read { .. } => "File::Read", File::Write(..) => "File::Write" })
    }
}

impl DavFile for File {
    fn metadata(&mut self) -> FsFuture<'_, Box<dyn DavMetaData>> {
        let m = match self {
            File::Read { meta, .. } => meta.clone(),
            File::Write(_, n, ..) => Meta {
                dir: false,
                size: *n,
                mtime: SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64),
            },
        };
        async move { Ok(Box::new(m) as Box<dyn DavMetaData>) }.boxed()
    }

    fn write_buf(&mut self, mut buf: Box<dyn bytes::Buf + Send>) -> FsFuture<'_, ()> {
        let data = buf.copy_to_bytes(buf.remaining());
        self.write_bytes(data)
    }

    fn write_bytes(&mut self, data: Bytes) -> FsFuture<'_, ()> {
        async move {
            let File::Write(Some(w), n, ..) = self else { return Err(FsError::Forbidden) };
            w.write(&data).await.map_err(err)?;
            *n += data.len() as u64;
            Ok(())
        }
        .boxed()
    }

    fn read_bytes(&mut self, count: usize) -> FsFuture<'_, Bytes> {
        async move {
            let File::Read { remote, path, meta, pos, reader } = self else { return Err(FsError::Forbidden) };
            if *pos >= meta.size || count == 0 {
                return Ok(Bytes::new());
            }
            // Поток с нужного места: прежний продолжаем, при перемотке открываем новый.
            if !reader.as_ref().is_some_and(|(at, _)| at == pos) {
                *reader = Some((*pos, remote.read(path, *pos, meta.size - *pos).await.map_err(err)?));
            }
            let (at, r) = reader.as_mut().unwrap();
            let mut out = Vec::with_capacity(count.min(1 << 20));
            while out.len() < count {
                match r.chunk(count - out.len()).await.map_err(err)? {
                    Some(c) => out.extend_from_slice(&c),
                    None => break,
                }
            }
            *at += out.len() as u64;
            *pos += out.len() as u64;
            Ok(Bytes::from(out))
        }
        .boxed()
    }

    fn seek(&mut self, to: SeekFrom) -> FsFuture<'_, u64> {
        async move {
            match self {
                File::Read { meta, pos, .. } => {
                    let next = match to {
                        SeekFrom::Start(n) => n as i128,
                        SeekFrom::Current(d) => *pos as i128 + d as i128,
                        SeekFrom::End(d) => meta.size as i128 + d as i128,
                    };
                    if next < 0 {
                        return Err(FsError::GeneralFailure);
                    }
                    *pos = next as u64;
                    Ok(*pos)
                }
                // Запись только целиком с начала.
                File::Write(_, n, ..) if matches!(to, SeekFrom::Start(0)) && *n == 0 => Ok(0),
                File::Write(..) => Err(FsError::NotImplemented),
            }
        }
        .boxed()
    }

    fn flush(&mut self) -> FsFuture<'_, ()> {
        async move {
            match self {
                File::Write(w, _, fs, fp, path) => {
                    if let Some(w) = w.take() {
                        let res = w.finish().await.map_err(err);
                        fs.forget(fp, path);
                        res?;
                    }
                    Ok(())
                }
                File::Read { .. } => Ok(()),
            }
        }
        .boxed()
    }
}

/// Запущенный шлюз.
pub struct Gateway {
    pub addr: SocketAddr,
    pub token: String,
}

impl Gateway {
    /// Адрес папки устройства для gvfs: dav://127.0.0.1:порт/префикс/устройство/
    pub fn device_uri(&self, fp: &str, scheme: &str) -> String {
        format!("{scheme}://{}/{}/{}/", self.addr, self.token, &fp[..ID_LEN.min(fp.len())])
    }
}

/// Поднять шлюз на 127.0.0.1:port (0 — любой свободный). token — секретный префикс путей.
pub fn start(node: Arc<Node>, port: u16, token: String) -> Result<Gateway> {
    anyhow::ensure!(token.len() >= 16 && token.bytes().all(|b| b.is_ascii_alphanumeric()), "Недопустимый префикс");
    let handle = node.runtime_handle();
    let listener = {
        let _g = handle.enter();
        let std = std::net::TcpListener::bind(("127.0.0.1", port))
            .or_else(|_| std::net::TcpListener::bind(("127.0.0.1", 0)))
            .context("WebDAV-шлюз")?;
        std.set_nonblocking(true)?;
        tokio::net::TcpListener::from_std(std)?
    };
    let addr = listener.local_addr()?;
    let prefix = format!("/{token}");
    let dav = DavHandler::builder()
        .filesystem(Box::new(Devices { node, cache: Arc::default() }))
        .locksystem(FakeLs::new())
        .strip_prefix(prefix.clone())
        .build_handler();
    let host = addr.to_string();
    handle.spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            let (dav, prefix, host) = (dav.clone(), prefix.clone(), host.clone());
            tokio::spawn(async move {
                let service = service_fn(move |req: hyper::Request<hyper::body::Incoming>| {
                    let (dav, prefix, host) = (dav.clone(), prefix.clone(), host.clone());
                    async move {
                        // Только свой префикс и свой адрес: защита от чужих страниц в браузере (DNS rebinding).
                        let path = req.uri().path();
                        let ours = (path == prefix || path.starts_with(&format!("{prefix}/")))
                            && req.headers().get(hyper::header::HOST).and_then(|h| h.to_str().ok()) == Some(host.as_str());
                        if !ours {
                            return Ok::<_, Infallible>(
                                hyper::Response::builder().status(404).body(dav_server::body::Body::empty()).unwrap(),
                            );
                        }
                        Ok(dav.handle(req).await)
                    }
                });
                if let Err(e) = http1::Builder::new().serve_connection(TokioIo::new(stream), service).await {
                    debug!("WebDAV: {e}");
                }
            });
        }
    });
    Ok(Gateway { addr, token })
}
