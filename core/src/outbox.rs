//! Durable manual transfers. A record becomes visible only after its payload is durable.
//! Desktop paths are reopened only if they still identify the original file.
//! Android content grants may expire, so take a private copy while the descriptor is valid.
use crate::node::Inner;
use anyhow::{ensure, Result};
use std::{
    fs::{self, File, OpenOptions},
    io::{Read, Write},
    os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
};

#[derive(serde::Serialize, serde::Deserialize)]
pub(crate) struct Record {
    pub name: String,
    pub location: String,
    pub size: u64,
    original: Option<(PathBuf, u64, u64, i64, i64, i64, i64)>,
}

fn stamp(path: PathBuf, m: &fs::Metadata) -> (PathBuf, u64, u64, i64, i64, i64, i64) {
    (
        path,
        m.dev(),
        m.ino(),
        m.mtime(),
        m.mtime_nsec(),
        m.ctime(),
        m.ctime_nsec(),
    )
}
fn create(path: &Path) -> Result<File> {
    Ok(OpenOptions::new()
        .create_new(true)
        .read(true)
        .write(true)
        .mode(0o600)
        .open(path)?)
}

pub(crate) fn persist(
    l: &Inner,
    key: &str,
    mut f: File,
    name: &str,
    location: &str,
    size: u64,
    copy: bool,
) -> Result<File> {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&l.outbox)?;
    let dir = l.outbox.join(key);
    fs::DirBuilder::new().mode(0o700).create(&dir)?;
    let result = (|| {
        let original = if copy {
            use std::io::Seek;
            f.rewind()?;
            let mut dest = create(&dir.join("data"))?;
            ensure!(
                std::io::copy(&mut f.take(size), &mut dest)? == size,
                "Файл изменился"
            );
            dest.sync_all()?;
            f = dest;
            None
        } else {
            Some(stamp(std::path::absolute(location)?, &f.metadata()?))
        };
        let record = Record {
            name: name.to_owned(),
            location: location.to_owned(),
            size,
            original,
        };
        let mut tmp = create(&dir.join("pending"))?;
        tmp.write_all(&serde_json::to_vec(&record)?)?;
        tmp.sync_all()?;
        fs::rename(dir.join("pending"), dir.join("record"))?;
        File::open(&dir)?.sync_all()?;
        File::open(&l.outbox)?.sync_all()?;
        Ok(f)
    })();
    if result.is_err() {
        remove(l, key)
    }
    result
}

pub(crate) fn load(dir: &Path) -> Result<(Record, File)> {
    let record: Record = serde_json::from_reader(File::open(dir.join("record"))?)?;
    let path = record
        .original
        .as_ref()
        .map(|s| s.0.clone())
        .unwrap_or_else(|| dir.join("data"));
    let f = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(&path)?;
    let m = f.metadata()?;
    ensure!(
        m.is_file() && m.len() == record.size,
        "Размер файла изменился"
    );
    if let Some(expected) = &record.original {
        ensure!(&stamp(path, &m) == expected, "Оригинал заменён или изменён");
    }
    Ok((record, f))
}

pub(crate) fn remove(l: &Inner, key: &str) {
    let dir = l.outbox.join(key);
    if let Err(e) = fs::remove_dir_all(&dir) {
        if e.kind() != std::io::ErrorKind::NotFound {
            log::warn!("Удаление записи очереди: {e}")
        }
    }
}
