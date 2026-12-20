//! Private local shelf. Only explicitly addressed notes enter the wire queue.
//! File locations and clipboard history never leave the host via this module.
use anyhow::{ensure, Result};
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::Write,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    time::SystemTime,
};

const DAY: u64 = 86_400;
const LIMIT: usize = 40;
pub fn now() -> u64 {
    SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}
pub(crate) fn sensitive(text: &str) -> bool {
    let s = text.trim().to_lowercase();
    let digits = s.chars().filter(|c| c.is_ascii_digit()).count();
    (digits >= 3 && s.chars().all(|c| c.is_ascii_digit() || " -".contains(c)))
        || [
            "password",
            "passwd",
            "парол",
            "одноразов",
            "verification code",
            "код подтверж",
            "private key",
            "bearer ",
            "otp",
            "секрет",
            "token=",
            "api_key",
            "sk-",
            "код:",
        ]
        .iter()
        .any(|p| s.contains(p))
        || (digits >= 4 && (s.contains("код") || s.contains("code")))
        || (s.len() >= 10
            && !s.contains(char::is_whitespace)
            && digits > 0
            && text.contains(char::is_uppercase))
}
/// Записи истории буфера: текст и картинки.
pub(crate) fn is_clip(kind: &str) -> bool {
    kind == "clip" || kind == "image"
}
#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Item {
    pub id: String,
    pub peer: String,
    pub incoming: bool,
    pub kind: String,
    pub text: String,
    pub path: String,
    pub time: u64,
    pub pinned: bool,
    pub pending: bool,
}
#[derive(Default, Serialize, Deserialize, Clone)]
pub struct Shelf {
    pub history: bool,
    pub items: Vec<Item>,
    #[serde(skip)]
    file: PathBuf,
    #[serde(default)]
    seen: Vec<(String, u64)>,
}
impl Shelf {
    pub fn load(dir: &str) -> Result<Self> {
        let file = PathBuf::from(dir).join("shelf.json");
        let mut s: Self = if file.exists() {
            serde_json::from_slice(&fs::read(&file)?)?
        } else {
            Self::default()
        };
        s.file = file;
        s.prune()?;
        Ok(s)
    }
    fn save(&self) -> Result<()> {
        let tmp = self.file.with_extension("tmp");
        let mut f = fs::OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .mode(0o600)
            .open(&tmp)?;
        f.write_all(&serde_json::to_vec(self)?)?;
        f.sync_all()?;
        fs::rename(tmp, &self.file)?;
        self.gc();
        Ok(())
    }
    /// Каталог картинок истории буфера (рядом с shelf.json).
    pub fn images_dir(&self) -> PathBuf {
        self.file.with_file_name("clips")
    }
    /// Удалить картинки, на которые больше не ссылается ни одна запись.
    fn gc(&self) {
        let dir = self.images_dir();
        let Ok(rd) = fs::read_dir(&dir) else { return };
        for e in rd.flatten() {
            let p = e.path();
            if !self.items.iter().any(|i| Path::new(&i.path) == p) {
                let _ = fs::remove_file(p);
            }
        }
    }
    pub fn prune(&mut self) -> Result<bool> {
        let time = now();
        if !self
            .items
            .iter()
            .any(|i| !i.pinned && time.saturating_sub(i.time) >= DAY)
            && !self
                .seen
                .iter()
                .any(|(_, t)| time.saturating_sub(*t) >= DAY)
        {
            return Ok(false);
        }
        let mut next = self.clone();
        next.items
            .retain(|i| i.pinned || time.saturating_sub(i.time) < DAY);
        next.seen.retain(|(_, t)| time.saturating_sub(*t) < DAY);
        next.save()?;
        *self = next;
        Ok(true)
    }
    pub fn edit(&mut self, op: &str, id: &str) -> Result<()> {
        let mut s = self.clone();
        match op {
            "history-on" => s.history = true,
            "history-off" | "clear-history" => {
                if op == "history-off" {
                    s.history = false;
                }
                s.items.retain(|i| !is_clip(&i.kind));
            }
            "clear" => s
                .items
                .retain(|i| is_clip(&i.kind) || i.pinned || i.pending),
            "forget" => {
                s.items.retain(|i| i.peer != id);
                s.seen.retain(|(k, _)| !k.starts_with(id));
            }
            "pin" | "remove" | "ack" => {
                let pos = s
                    .items
                    .iter()
                    .position(|i| i.id == id)
                    .ok_or_else(|| anyhow::anyhow!("Запись не найдена"))?;
                if op == "remove" {
                    s.items.remove(pos);
                } else if op == "ack" {
                    s.items[pos].pending = false;
                } else {
                    let i = &mut s.items[pos];
                    ensure!(!i.pending, "Ожидание доставки");
                    i.pinned = !i.pinned;
                }
            }
            _ => anyhow::bail!("Неизвестное действие"),
        }
        s.save()?;
        *self = s;
        Ok(())
    }
    /// Освободить место под запись этого рода: буфер и остальное считаются отдельно.
    fn make_room(&mut self, kind: &str) -> Result<()> {
        let same = |i: &&Item| is_clip(&i.kind) == is_clip(kind);
        if self.items.iter().filter(same).count() >= LIMIT {
            let n = self
                .items
                .iter()
                .enumerate()
                .rev()
                .find(|(_, i)| same(i) && !i.pinned && !i.pending)
                .map(|(n, _)| n)
                .ok_or_else(|| anyhow::anyhow!("Полка заполнена"))?;
            self.items.remove(n);
        }
        Ok(())
    }
    /// Открытое на соседе — страница браузера («page») или файл для «Продолжить» («open»).
    /// Одна запись на адрес: новое место в том же документе обновляет её и поднимает наверх.
    pub fn upsert(&mut self, peer: &str, kind: &str, key: &str, text: &str, path: &str) -> Result<bool> {
        ensure!(matches!(kind, "page" | "open"), "Неизвестный вид записи");
        ensure!(
            !key.is_empty() && !text.trim().is_empty() && text.len() <= 1024 && path.len() <= 4096,
            "Некорректная запись"
        );
        self.prune()?;
        let id = blake3::hash(format!("{peer}\0{kind}\0{key}").as_bytes()).to_hex()[..32].to_string();
        let mut s = self.clone();
        let mut pinned = false;
        if let Some(n) = s.items.iter().position(|i| i.id == id) {
            if n == 0 && s.items[0].text == text && s.items[0].path == path {
                return Ok(false);
            }
            pinned = s.items.remove(n).pinned;
        }
        s.make_room(kind)?;
        s.items.insert(
            0,
            Item { id, peer: peer.into(), incoming: true, kind: kind.into(), text: text.into(), path: path.into(), time: now(), pinned, pending: false },
        );
        s.save()?;
        *self = s;
        Ok(true)
    }
    pub fn add(
        &mut self,
        peer: &str,
        kind: &str,
        text: &str,
        path: &str,
        incoming: bool,
        remote: Option<&str>,
    ) -> Result<bool> {
        ensure!(
            !text.trim().is_empty() && text.len() <= 32768 && !text.contains('\0'),
            "Допустимо от 1 до 32768 байт"
        );
        if is_clip(kind) && !self.history || kind == "clip" && sensitive(text) {
            return Ok(false);
        }
        self.prune()?;
        let id = if let Some(key) = remote {
            ensure!(
                key.len() == 32 && key.bytes().all(|b| b.is_ascii_hexdigit()),
                "Некорректный ID"
            );
            let id = format!("{peer}:{key}");
            if self.seen.iter().any(|(k, _)| k == &id) || self.items.iter().any(|i| i.id == id) {
                return Ok(false);
            }
            id
        } else {
            let mut bytes = [0; 16];
            getrandom::fill(&mut bytes).map_err(|_| anyhow::anyhow!("Нет случайных данных"))?;
            blake3::hash(&bytes).to_hex()[..32].to_string()
        };
        let mut s = self.clone();
        let mut pinned = false;
        if is_clip(kind) {
            if let Some(n) = s
                .items
                .iter()
                .position(|i| i.peer == peer && i.kind == kind && i.text == text && i.path == path)
            {
                pinned = s.items.remove(n).pinned;
            }
        }
        s.make_room(kind)?;
        if remote.is_some() {
            s.seen.insert(0, (id.clone(), now()));
            s.seen.truncate(256);
        }
        s.items.insert(
            0,
            Item {
                id,
                peer: peer.into(),
                incoming,
                kind: kind.into(),
                text: text.into(),
                path: path.into(),
                time: now(),
                pinned,
                pending: !incoming && matches!(kind, "text" | "link"),
            },
        );
        s.save()?;
        *self = s;
        Ok(true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn persistent_queue_expiry_replay_and_limits() {
        let d = tempfile::tempdir().unwrap();
        let dir = d.path().to_str().unwrap();
        let mut s = Shelf::load(dir).unwrap();
        let key = "a".repeat(32);
        assert!(s.add("bob", "text", "once", "", true, Some(&key)).unwrap());
        s.edit("remove", &s.items[0].id.clone()).unwrap();
        assert!(!s.add("bob", "text", "once", "", true, Some(&key)).unwrap());
        assert!(s.add("bob", "text", "queued", "", false, None).unwrap());
        let mut s = Shelf::load(dir).unwrap();
        assert!(s.items[0].pending);
        s.items[0].time = 1;
        s.prune().unwrap();
        assert!(s.items.is_empty());
        for i in 0..45 {
            s.add("a", "file", &format!("file{i}"), "local", true, None)
                .unwrap();
            if i == 0 {
                s.edit("pin", &s.items[0].id.clone()).unwrap();
            }
        }
        assert_eq!(s.items.len(), LIMIT);
        assert_eq!(s.items.last().unwrap().text, "file0");
        s.edit("clear", "").unwrap();
        assert_eq!(s.items.len(), 1);
        assert!(s.items[0].pinned);
    }
    #[test]
    fn opened_elsewhere_is_one_entry_per_document() {
        let d = tempfile::tempdir().unwrap();
        let mut s = Shelf::load(d.path().to_str().unwrap()).unwrap();
        assert!(s.upsert("pc", "open", "отчёт.pdf\x001000", "отчёт.pdf", "1:2:tok").unwrap());
        assert!(s.add("pc", "file", "фото.jpg", "/x", true, None).unwrap());
        assert!(!s.upsert("bob", "file", "k", "t", "").is_ok_and(|v| v));
        // Новая страница того же документа: та же запись, наверху, закрепление сохраняется.
        let id = s.items[1].id.clone();
        s.edit("pin", &id).unwrap();
        assert!(s.upsert("pc", "open", "отчёт.pdf\x001000", "отчёт.pdf", "1:7:tok").unwrap());
        assert_eq!(s.items.len(), 2);
        assert_eq!((s.items[0].id.as_str(), s.items[0].path.as_str(), s.items[0].pinned), (id.as_str(), "1:7:tok", true));
        assert!(!s.upsert("pc", "open", "отчёт.pdf\x001000", "отчёт.pdf", "1:7:tok").unwrap(), "без изменений не пишем");
        assert!(s.upsert("pc", "page", "https://a.org/", "Статья", "https://a.org/").unwrap());
        assert_eq!(s.items.len(), 3);
        assert!(Shelf::load(d.path().to_str().unwrap()).unwrap().items[0].kind == "page");
    }
}
