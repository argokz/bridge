use mostik_core::*;
use std::{
    fs,
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};
use tempfile::TempDir;
use tokio::time::{sleep, timeout};
#[derive(Default)]
struct Log(Mutex<Vec<(String, Event)>>);
impl Events for Log {
    fn on_event(&self, fp: String, e: Event) {
        self.0.lock().unwrap().push((fp, e));
    }
}
struct TestNode {
    dir: TempDir,
    node: Arc<Node>,
    log: Arc<Log>,
}
impl TestNode {
    fn new(name: &str) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let log = Arc::new(Log::default());
        let node = launch(&dir, name, "127.0.0.1:0", log.clone()).unwrap();
        Self { dir, node, log }
    }
    fn id(&self) -> String {
        self.node.fingerprint()
    }
    fn connected(&self, other: &Self) -> bool {
        self.node
            .state()
            .devices
            .iter()
            .any(|d| d.connected && d.id == other.id())
    }
    fn incoming(&self) -> Vec<(String, PathBuf)> {
        self.log
            .0
            .lock()
            .unwrap()
            .iter()
            .filter_map(|(fp, e)| match e {
                Event::FileDone {
                    incoming: true,
                    ok: true,
                    path: Some(p),
                    ..
                } => Some((fp.clone(), p.into())),
                _ => None,
            })
            .collect()
    }
    fn file(&self, dir: &str, byte: u8) -> String {
        let d = self.dir.path().join(dir);
        fs::create_dir_all(&d).unwrap();
        let p = d.join("тест.bin");
        fs::write(&p, vec![byte; 512 * 1024]).unwrap();
        fs::File::open(&p)
            .unwrap()
            .set_modified(std::time::UNIX_EPOCH + Duration::from_secs(1))
            .unwrap();
        p.to_str().unwrap().into()
    }
}
impl Drop for TestNode {
    fn drop(&mut self) {
        self.node.shutdown()
    }
}
fn launch(dir: &TempDir, name: &str, addr: &str, log: Arc<Log>) -> anyhow::Result<Arc<Node>> {
    let path = |p: &str| dir.path().join(p).to_str().unwrap().to_string();
    Node::start(
        Role::Server,
        Config {
            name: name.into(),
            model: "test".into(),
            data_dir: path("data"),
            download_dir: path("down"),
            cache_dir: path("cache"),
            fixed_addr: Some(addr.into()),
            album_dir: Some(path("albums")),
        },
        log,
        Some(tokio::runtime::Handle::current()),
    )
}
async fn wait(f: impl Fn() -> bool) {
    timeout(Duration::from_secs(8), async {
        while !f() {
            sleep(Duration::from_millis(10)).await
        }
    })
    .await
    .expect("Событие не пришло");
}
async fn begin(a: &TestNode, b: &TestNode) {
    assert!(a
        .node
        .connect_to(b.id(), "test".into(), b.node.local_addr().unwrap()));
    wait(|| a.node.state().request_id.is_some() && b.node.state().request_id.is_some()).await;
    assert_eq!(a.node.state().pairing_code, b.node.state().pairing_code);
}
async fn pair(a: &TestNode, b: &TestNode) {
    begin(a, b).await;
    for n in [a, b] {
        assert!(n
            .node
            .pair_respond(n.node.state().request_id.unwrap(), true));
    }
    wait(|| a.connected(b) && b.connected(a)).await;
}
#[tokio::test]
async fn both_must_consent_and_stale_button_fails() {
    let a = TestNode::new("A");
    let b = TestNode::new("B");
    begin(&a, &b).await;
    let old = a.node.state().request_id.unwrap();
    assert!(b
        .node
        .pair_respond(b.node.state().request_id.unwrap(), true));
    sleep(Duration::from_millis(80)).await;
    assert!(!a.connected(&b) && !b.connected(&a));
    a.node.pair_respond(old.clone(), false);
    wait(|| a.node.state().request_id.is_none() && b.node.state().request_id.is_none()).await;
    begin(&a, &b).await;
    assert!(!a.node.pair_respond(old, true));
    assert!(!a.connected(&b));
}
#[tokio::test(flavor = "multi_thread", worker_threads = 3)]
async fn four_devices_six_links_twelve_simultaneous_files() {
    let nodes = ["Linux", "Mac", "Телефон", "Планшет"].map(TestNode::new);
    for i in 0..4 {
        for j in 0..i {
            pair(&nodes[i], &nodes[j]).await;
        }
    }
    let root = nodes[0].dir.path().join("custom");
    let special = root.join("special");
    assert!(nodes[0]
        .node
        .set_folder(String::new(), root.to_string_lossy().into()));
    assert!(nodes[0]
        .node
        .set_folder(nodes[2].id(), special.to_string_lossy().into()));
    for (i, a) in nodes.iter().enumerate() {
        assert_eq!(a.node.state().devices.len(), 3);
        for (j, b) in nodes.iter().enumerate() {
            if i != j {
                assert_ne!(
                    a.node
                        .send_file_path(b.id(), a.file(&j.to_string(), i as u8)),
                    0
                );
            }
        }
    }
    wait(|| nodes.iter().all(|n| n.incoming().len() == 3)).await;
    for (i, a) in nodes.iter().enumerate() {
        for (id, path) in a.incoming() {
            let j = nodes.iter().position(|b| b.id() == id).unwrap();
            assert_ne!(i, j);
            assert_eq!(fs::read(&path).unwrap(), vec![j as u8; 512 * 1024]);
            if i == 0 {
                assert!(path.starts_with(&root));
                assert_eq!(path.starts_with(&special), j == 2);
            }
        }
    }
}
#[tokio::test]
async fn duplicate_names_preserve_both_and_existing_file() {
    let a = TestNode::new("A");
    let b = TestNode::new("B");
    pair(&a, &b).await;
    let dir = PathBuf::from(&b.node.state().devices[0].folder);
    fs::create_dir_all(&dir).unwrap();
    fs::write(dir.join("тест.bin"), b"keep").unwrap();
    for i in 1..=2 {
        a.node.send_file_path(b.id(), a.file(&i.to_string(), i));
    }
    wait(|| b.incoming().len() == 2).await;
    assert_eq!(fs::read(dir.join("тест.bin")).unwrap(), b"keep");
    let mut data = b
        .incoming()
        .iter()
        .map(|(_, p)| fs::read(p).unwrap())
        .collect::<Vec<_>>();
    data.sort();
    assert_eq!(data, vec![vec![1; 524288], vec![2; 524288]]);
}
#[tokio::test]
async fn queue_dies_with_pair() {
    let a = TestNode::new("A");
    let b = TestNode::new("B");
    let c = TestNode::new("C");
    pair(&b, &a).await;
    b.node.shutdown();
    wait(|| !a.connected(&b)).await;
    assert_ne!(a.node.send_file_path(b.id(), a.file("private", 7)), 0);
    assert!(a.node.unpair(b.id()));
    pair(&a, &c).await;
    assert_eq!(a.node.send_file_path(b.id(), a.file("private", 7)), 0);
    sleep(Duration::from_millis(250)).await;
    assert!(c.incoming().is_empty());
    assert!(a
        .log
        .0
        .lock()
        .unwrap()
        .iter()
        .any(|(f, e)| f == &b.id() && matches!(e, Event::FileDone { ok: false, .. })));
}
#[tokio::test]
async fn restart_offline_clip_retry_and_notification_order() {
    let a = TestNode::new("A");
    let mut b = TestNode::new("B");
    pair(&b, &a).await;
    b.node.shutdown();
    wait(|| !a.connected(&b)).await;
    let text = "буфер".repeat(900);
    assert!(!a.node.send_clip(b.id(), text.clone()));
    b.node = launch(&b.dir, "B", "127.0.0.1:0", b.log.clone()).unwrap();
    wait(|| a.connected(&b)).await;
    assert!(a.node.send_clip(b.id(), text.clone()));
    assert!(a.node.notif_post(
        b.id(),
        NotifData {
            key: "K".into(),
            icon_id: "cold".into(),
            pkg: "p".into(),
            app: "A".into(),
            title: "T".into(),
            text: "x".into(),
            actions: vec![],
            icon_path: None
        }
    ));
    a.node.notif_remove(b.id(), "K".into());
    sleep(Duration::from_millis(950)).await;
    let log = b.log.0.lock().unwrap();
    let seq = log
        .iter()
        .filter_map(|(_, e)| match e {
            Event::Clip { text: t } if t == &text => Some("clip"),
            Event::Notif { .. } => Some("post"),
            Event::NotifRm { .. } => Some("remove"),
            _ => None,
        })
        .collect::<Vec<_>>();
    assert_eq!(seq, ["clip", "post", "remove"]);
}
#[tokio::test]
async fn port_in_use_is_an_error() {
    let a = TestNode::new("A");
    assert!(launch(
        &tempfile::tempdir().unwrap(),
        "B",
        &a.node.local_addr().unwrap().to_string(),
        Arc::default()
    )
    .is_err());
}
#[test]
fn safe_unicode_paths() {
    for n in [".", " .. ", "/x/y", "..\\z", "\n", ". .", &"Я".repeat(300)] {
        let s = sanitize(n);
        assert!(
            !s.is_empty() && s.len() <= 190 && s != ".." && s != "." && !s.contains(['/', '\\'])
        );
    }
}

#[tokio::test]
async fn legacy_pair_and_folder_survive_restart() {
    let a = TestNode::new("Linux");
    let mut b = TestNode::new("Android");
    pair(&b, &a).await;
    b.node.shutdown();
    wait(|| !a.connected(&b)).await;
    let old = serde_json::json!({"fp":a.id(),"name":"Linux","addr":a.node.local_addr().unwrap().to_string()});
    fs::write(b.dir.path().join("data/paired.json"), old.to_string()).unwrap();
    let launch_client = || {
        Node::start(
            Role::Client,
            Config {
                name: "Android".into(),
                model: "test".into(),
                data_dir: b.dir.path().join("data").display().to_string(),
                download_dir: b.dir.path().join("down").display().to_string(),
                cache_dir: b.dir.path().join("cache").display().to_string(),
                fixed_addr: Some("127.0.0.1:0".into()),
                album_dir: None,
            },
            b.log.clone(),
            Some(tokio::runtime::Handle::current()),
        )
        .unwrap()
    };
    b.node = launch_client();
    wait(|| b.connected(&a) && a.connected(&b)).await;
    let custom = b.dir.path().join("другой каталог");
    assert!(b.node.set_folder(a.id(), custom.display().to_string()));
    b.node.shutdown();
    wait(|| !a.connected(&b)).await;
    b.node = launch_client();
    wait(|| b.connected(&a)).await;
    assert!(PathBuf::from(&b.node.state().devices[0].folder).starts_with(custom));
}

#[tokio::test]
async fn selected_receiver_only_and_live_unpair() {
    let a = TestNode::new("PC");
    let b = TestNode::new("Phone");
    let c = TestNode::new("Tablet");
    pair(&a, &b).await;
    pair(&a, &c).await;
    assert!(a.node.send_clip(b.id(), "only B".into()));
    assert!(a.node.send_clip(b.id(), "only B".into()));
    wait(|| {
        b.log
            .0
            .lock()
            .unwrap()
            .iter()
            .filter(|(_, e)| matches!(e, Event::Clip { .. }))
            .count()
            == 2
    })
    .await;
    assert!(!c
        .log
        .0
        .lock()
        .unwrap()
        .iter()
        .any(|(_, e)| matches!(e, Event::Clip { .. })));
    assert!(a.node.unpair(b.id()));
    wait(|| !b.node.state().devices.iter().any(|d| d.paired)).await;
    assert!(a.connected(&c) && c.connected(&a));
    assert!(!a.node.send_clip(b.id(), "ignored".into()));
    assert!(a.node.send_clip(c.id(), "active".into()));
    wait(|| {
        c.log
            .0
            .lock()
            .unwrap()
            .iter()
            .any(|(_, e)| matches!(e,Event::Clip{text} if text=="active"))
    })
    .await;
}
#[tokio::test]
async fn offline_job_retries_for_same_device_only() {
    let mut a = TestNode::new("Linux");
    let b = TestNode::new("Android");
    pair(&a, &b).await;
    a.node.shutdown();
    wait(|| !b.connected(&a)).await;
    assert_ne!(b.node.send_file_path(a.id(), b.file("queued", 11)), 0);
    a.node = launch(&a.dir, "Linux", "127.0.0.1:0", a.log.clone()).unwrap();
    wait(|| a.incoming().len() == 1).await;
    assert_eq!(fs::read(&a.incoming()[0].1).unwrap(), vec![11; 524288]);
}

fn shelf(n: &TestNode) -> Vec<serde_json::Value> {
    let s: serde_json::Value = serde_json::from_str(&n.node.shelf_json()).unwrap();
    s["items"].as_array().unwrap().clone()
}

#[tokio::test]
async fn shelf_is_private_to_each_pair_and_does_not_replace_clipboard() {
    let [a, b, c] = ["Linux", "Планшет", "Телефон"].map(TestNode::new);
    pair(&a, &b).await;
    pair(&a, &c).await;
    assert!(a.node.set_favorite(c.id(), true));
    assert_eq!(a.node.state().devices[0].id, c.id());
    assert!(a.node.state().devices.iter().all(|d| d.shelf));
    assert!(!a.node.post_note("unknown".into(), "hello".into()));
    assert!(!a.node.post_note(b.id(), "a".repeat(32769)));
    assert!(a.node.post_note(b.id(), "https://example.org/test".into()));
    assert!(a.node.post_note(c.id(), "Только на телефон".into()));
    wait(|| shelf(&a).iter().all(|x| x["pending"] == false)).await;
    assert_eq!(shelf(&b).len(), 1);
    assert_eq!(shelf(&b)[0]["kind"], "link");
    assert_eq!(shelf(&b)[0]["peer"], a.id());
    assert_eq!(shelf(&c).len(), 1);
    assert_eq!(shelf(&c)[0]["text"], "Только на телефон");
    assert!(!b
        .log
        .0
        .lock()
        .unwrap()
        .iter()
        .any(|(_, e)| matches!(e, Event::Clip { .. } | Event::Url { .. })));
    assert!(a.node.unpair(c.id()));
    assert_eq!(shelf(&a).len(), 1);
    assert!(!a.node.post_note(c.id(), "no".into()));
}

#[tokio::test]
async fn history_opt_in_dedup_pin_and_clear() {
    let [a, b] = ["Linux", "Планшет"].map(TestNode::new);
    pair(&a, &b).await;
    let send = |s: &str| assert!(a.node.send_clip(b.id(), s.into()));
    send("обычный текст");
    assert!(shelf(&a).is_empty());
    assert!(a.node.edit_shelf("history-on".into(), "".into()));
    for s in [
        "123456",
        "Код подтверждения 132445",
        "password: letmein",
        "пароль",
        "123-456",
    ] {
        send(s)
    }
    assert!(shelf(&a).is_empty());
    send("обычный текст");
    send("обычный текст");
    assert_eq!(shelf(&a).len(), 1);
    let id = shelf(&a)[0]["id"].as_str().unwrap().to_string();
    assert!(a.node.edit_shelf("pin".into(), id));
    send("обычный текст");
    assert_eq!(shelf(&a)[0]["pinned"], true);
    assert!(a.node.edit_shelf("history-off".into(), "".into()));
    assert!(shelf(&a).is_empty());
    assert!(!a.node.edit_shelf("ack".into(), "".into()));
}

fn clips(n: &TestNode) -> Vec<String> {
    n.log
        .0
        .lock()
        .unwrap()
        .iter()
        .filter_map(|(_, e)| match e {
            Event::Clip { text } => Some(text.clone()),
            _ => None,
        })
        .collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn autoclip_reaches_only_enabled_devices_skips_secrets_and_echo() {
    let (a, b, c) = (TestNode::new("A"), TestNode::new("B"), TestNode::new("C"));
    pair(&a, &b).await;
    pair(&a, &c).await;
    // Выключено по умолчанию: ничего не уходит.
    assert_eq!(a.node.clip_changed("первое".into()), 0);
    assert!(a.node.set_autoclip(b.id(), true));
    assert!(a.node.state().devices.iter().any(|d| d.id == b.id() && d.autoclip));
    // Тот же текст после включения автобуфера всё-таки уходит.
    assert_eq!(a.node.clip_changed("первое".into()), 1);
    wait(|| clips(&b) == ["первое"]).await;
    assert_eq!(a.node.clip_changed("ссылка https://example.org".into()), 1);
    wait(|| clips(&b) == ["первое", "ссылка https://example.org"]).await;
    assert!(clips(&c).is_empty(), "C не включал автобуфер");
    // Повтор того же текста и похожее на секреты не отправляются.
    assert_eq!(a.node.clip_changed("ссылка https://example.org".into()), 0);
    assert_eq!(a.node.clip_changed("Ваш код подтверждения 4821".into()), 0);
    assert_eq!(a.node.clip_changed("password: hunter2".into()), 0);
    // Эхо: B получил текст, вставил в свой буфер, его наблюдатель сообщил о смене — обратно не шлём.
    assert!(b.node.set_autoclip(a.id(), true));
    assert_eq!(b.node.clip_changed("ссылка https://example.org".into()), 0);
    assert_eq!(b.node.clip_changed("ответ с B".into()), 1);
    wait(|| clips(&a).contains(&"ответ с B".to_string())).await;
    // Флаг переживает перезапуск записи о паре.
    assert!(a.node.set_autoclip(b.id(), false));
    assert_eq!(a.node.clip_changed("после выключения".into()), 0);
}

fn images(n: &TestNode) -> Vec<(String, String)> {
    n.log
        .0
        .lock()
        .unwrap()
        .iter()
        .filter_map(|(_, e)| match e {
            Event::ClipImage { mime, path } => Some((mime.clone(), path.clone())),
            _ => None,
        })
        .collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn clipboard_images_autoclip_history_and_cleanup() {
    let (a, b) = (TestNode::new("A"), TestNode::new("B"));
    pair(&a, &b).await;
    for n in [&a, &b] {
        assert!(n.node.edit_shelf("history-on".into(), String::new()));
    }
    let png: Vec<u8> = [b"\x89PNG\r\n\x1a\n".as_slice(), &[7u8; 5000]].concat();
    // Выключено: не уходит. Подмена типа: не уходит.
    assert_eq!(a.node.clip_image_changed("image/png".into(), png.clone()), 0);
    assert!(a.node.set_autoclip(b.id(), true));
    assert_eq!(a.node.clip_image_changed("application/x-sh".into(), png.clone()), 0);
    assert_eq!(a.node.clip_image_changed("image/png".into(), png.clone()), 1);
    wait(|| images(&b).len() == 1).await;
    let (mime, path) = images(&b)[0].clone();
    assert_eq!(mime, "image/png");
    assert_eq!(fs::read(&path).unwrap(), png, "картинка дошла побайтно");
    // Эхо: B вставил картинку, его наблюдатель сообщил о смене — обратно не шлём.
    assert!(b.node.set_autoclip(a.id(), true));
    assert_eq!(b.node.clip_image_changed("image/png".into(), png.clone()), 0);
    // История: у обоих запись «image» с путём к файлу; путь проверяется ядром.
    let hist = |n: &TestNode| shelf(n).into_iter().filter(|i| i["kind"] == "image").collect::<Vec<_>>();
    wait(|| hist(&a).len() == 1 && hist(&b).len() == 1).await;
    let item = hist(&b)[0].clone();
    assert_eq!(item["path"], path.as_str());
    assert!(b.node.clip_image_path(path.clone()).is_some());
    assert!(b.node.clip_image_path("/etc/passwd".into()).is_none());
    // Подмена содержимого: JPEG-заголовок с типом PNG — отклоняется отправителем.
    let fake = [&[0xffu8, 0xd8, 0xff][..], &[1u8; 100]].concat();
    assert_eq!(a.node.clip_image_changed("image/png".into(), fake), 0);
    // Удаление записи удаляет и файл.
    assert!(b.node.edit_shelf("remove".into(), item["id"].as_str().unwrap().into()));
    assert!(!std::path::Path::new(&path).exists(), "файл картинки удалён вместе с записью");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn smart_folder_album_goes_to_album_dir_and_bad_names_are_rejected() {
    let (a, b) = (TestNode::new("A"), TestNode::new("B"));
    pair(&a, &b).await;
    let src = a.file("dcim", 9);
    let fd = |p: &str| {
        use std::os::fd::IntoRawFd;
        fs::File::open(p).unwrap().into_raw_fd()
    };
    assert_ne!(a.node.send_file_fd_album(b.id(), fd(&src), "IMG_1.jpg".into(), src.clone(), "Камера".into()), 0);
    wait(|| !b.incoming().is_empty()).await;
    let (from, path) = b.incoming()[0].clone();
    assert_eq!(from, a.id());
    let albums = b.dir.path().join("albums");
    assert!(path.starts_with(&albums), "в папке альбомов: {path:?}");
    assert_eq!(path.parent().unwrap().file_name().unwrap(), "Камера");
    assert_eq!(fs::read(&path).unwrap(), fs::read(&src).unwrap());
    // Опасные имена альбомов не принимаются отправителем.
    for bad in ["../etc", "a/b", "", ".hidden", "-x"] {
        assert_eq!(a.node.send_file_fd_album(b.id(), fd(&src), "x.jpg".into(), src.clone(), bad.into()), 0, "{bad:?}");
    }
}

#[derive(Default)]
struct Frames(Mutex<Vec<(Vec<u8>, u64)>>, Mutex<Option<String>>);
impl VideoSink for Frames {
    fn on_frame(&self, data: Vec<u8>, pts_us: u64) {
        self.0.lock().unwrap().push((data, pts_us));
    }
    fn on_end(&self, reason: String) {
        *self.1.lock().unwrap() = Some(reason);
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn desk_video_starts_at_keyframe_touch_goes_back_and_end_is_reported() {
    let (pc, tab) = (TestNode::new("ПК"), TestNode::new("Планшет"));
    pair(&pc, &tab).await;
    let sink = Arc::new(Frames::default());
    assert!(tab.node.desk_start(pc.id(), 0, 1400, 920, 60, 15000, sink.clone()));
    let req = || {
        pc.log.0.lock().unwrap().iter().any(|(_, e)| matches!(e, Event::DeskRequest { mode: 0, width: 1400, height: 920, fps: 60, kbps: 15000 }))
    };
    wait(req).await;
    let p_frame = vec![0, 0, 0, 1, 9, 0xf0, 0, 0, 0, 1, 0x41, 7, 7];
    let key = vec![0, 0, 0, 1, 9, 0xf0, 0, 0, 0, 1, 0x67, 1, 0, 0, 0, 1, 0x65, 2];
    // P-кадр до опорного не уходит: декодер планшета начал бы с мусора.
    assert!(pc.node.desk_frame(tab.id(), p_frame.clone(), 1));
    assert!(pc.node.desk_frame(tab.id(), key.clone(), 2));
    assert!(pc.node.desk_frame(tab.id(), p_frame.clone(), 3));
    wait(|| sink.0.lock().unwrap().len() == 2).await;
    {
        let f = sink.0.lock().unwrap();
        assert_eq!(f[0], (key, 2));
        assert_eq!(f[1], (p_frame, 3));
    }
    // Касание и клавиша идут обратно на ПК.
    assert!(tab.node.desk_touch(pc.id(), 0, 0, 0.25, 0.75));
    assert!(tab.node.desk_key(pc.id(), 0xff0d, true));
    assert!(tab.node.desk_pointer(pc.id(), 12.5, -3.0));
    assert!(tab.node.desk_button(pc.id(), 1, true));
    wait(|| {
        let l = pc.log.0.lock().unwrap();
        l.iter().any(|(_, e)| matches!(e, Event::DeskTouch { slot: 0, phase: 0, x, y } if *x == 0.25 && *y == 0.75))
            && l.iter().any(|(_, e)| matches!(e, Event::DeskKey { keysym: 0xff0d, down: true }))
            && l.iter().any(|(_, e)| matches!(e, Event::DeskPointer { dx, dy } if *dx == 12.5 && *dy == -3.0))
            && l.iter().any(|(_, e)| matches!(e, Event::DeskButton { button: 1, down: true }))
    })
    .await;
    // Окончание показа доходит до планшета с причиной.
    pc.node.desk_end(tab.id(), "Сеанс экрана закрыт на ПК".into());
    wait(|| sink.1.lock().unwrap().is_some()).await;
    // Файлы по-прежнему ходят (поток с байтом вида 0).
    let src = pc.file("f", 3);
    assert_ne!(pc.node.send_file_path(tab.id(), src), 0);
    wait(|| !tab.incoming().is_empty()).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn handoff_activity_reaches_peers_and_rejects_non_web_links() {
    let (pc, tab) = (TestNode::new("ПК"), TestNode::new("Планшет"));
    pair(&pc, &tab).await;
    assert_eq!(pc.node.set_activity("https://example.org/a?t=42s".into(), "Статья".into()), 1);
    assert_eq!(pc.node.set_activity("file:///etc/passwd".into(), "x".into()), 0);
    assert_eq!(pc.node.set_activity("javascript:alert(1)".into(), "x".into()), 0);
    assert_eq!(pc.node.set_activity(String::new(), String::new()), 1);
    let acts = || {
        tab.log.0.lock().unwrap().iter().filter_map(|(_, e)| match e {
            Event::Activity { url, title } => Some((url.clone(), title.clone())),
            _ => None,
        }).collect::<Vec<_>>()
    };
    wait(|| acts().len() == 2).await;
    assert_eq!(acts()[0], ("https://example.org/a?t=42s".to_string(), "Статья".to_string()));
    assert_eq!(acts()[1].0, "");
    // В «Ленте» планшета — одна страница; пустая активность записей не добавляет.
    let feed: serde_json::Value = serde_json::from_str(&tab.node.shelf_json()).unwrap();
    let items = feed["items"].as_array().unwrap();
    assert_eq!(items.len(), 1);
    assert_eq!((items[0]["kind"].as_str(), items[0]["text"].as_str(), items[0]["path"].as_str()),
        (Some("page"), Some("Статья"), Some("https://example.org/a?t=42s")));
    assert!(pc.node.shelf_json().contains("\"items\":[]"), "у отправителя ничего не пишется");
}

#[tokio::test]
async fn restart_restores_desktop_and_expired_android_grant_without_cross_delivery() {
    use std::os::fd::IntoRawFd;
    let mut sender = TestNode::new("sender");
    let mut receiver = TestNode::new("receiver");
    let other = TestNode::new("other");
    pair(&receiver, &sender).await;
    pair(&other, &sender).await;
    receiver.node.shutdown();
    wait(|| !sender.connected(&receiver)).await;
    let path = sender.file("persistent", 63);
    assert_ne!(sender.node.send_file_path(receiver.id(), path.clone()), 0);
    let uri = sender.file("temporary", 71);
    let fd = fs::File::open(&uri).unwrap().into_raw_fd();
    assert_ne!(sender.node.send_file_fd(receiver.id(), fd, "grant.bin".into(), "content://test/file".into()), 0);
    fs::remove_file(uri).unwrap();
    let changed = sender.file("changed", 6);
    assert_ne!(sender.node.send_file_path(receiver.id(), changed.clone()), 0);
    fs::write(changed, vec![77; 524288]).unwrap();
    sender.node.shutdown();
    wait(|| !other.connected(&sender)).await;
    sender.node = launch(&sender.dir, "sender", "127.0.0.1:0", sender.log.clone()).unwrap();
    // The isolated test has no LAN discovery. Point the receiver at the new ephemeral port.
    let book = receiver.dir.path().join("data/paired.json");
    let mut config: serde_json::Value = serde_json::from_slice(&fs::read(&book).unwrap()).unwrap();
    config["records"][sender.id()]["addr"] = sender.node.local_addr().unwrap().to_string().into();
    fs::write(book, serde_json::to_vec(&config).unwrap()).unwrap();
    receiver.node = launch(&receiver.dir, "receiver", "127.0.0.1:0", receiver.log.clone()).unwrap();
    wait(|| receiver.incoming().len() >= 2).await;
    let folder = sender.dir.path().join("data/outbox").join(receiver.id());
    wait(|| fs::read_dir(&folder).unwrap().next().is_none()).await;
    let mut files: Vec<_> = receiver.incoming().iter().map(|(_, p)| fs::read(p).unwrap()).collect();
    files.sort();
    assert_eq!(files, vec![vec![63; 524288], vec![71; 524288]]);
    assert!(other.incoming().is_empty());
    assert!(sender.log.0.lock().unwrap().iter().any(|(_, e)| matches!(e, Event::Error {message} if message.contains("восстановить"))));
}

#[tokio::test]
async fn edge_is_ordered_private_and_not_replayed() {
    let a = TestNode::new("Linux");
    let b = TestNode::new("Tablet");
    let c = TestNode::new("Phone");
    assert!(!a.node.send_edge(b.id(), "enter".into()));
    pair(&a, &b).await;
    pair(&a, &c).await;
    assert!(!a.node.send_edge(b.id(), "x".repeat(257)));
    let packets = ["enter", "move 30 40", "key 5 52 0", "leave"];
    for packet in packets {
        assert!(a.node.send_edge(b.id(), packet.into()));
    }
    let log = |n: &TestNode| {
        n.log.0.lock().unwrap().iter().filter_map(|(fp,e)| match e {
            Event::Edge {packet} if fp == &a.id() => Some(packet.clone()),
            _ => None,
        }).collect::<Vec<_>>()
    };
    wait(|| log(&b).len() == packets.len()).await;
    assert_eq!(log(&b), packets);
    assert!(log(&c).is_empty());
    assert!(a.node.unpair(b.id()));
    assert!(!a.node.send_edge(b.id(), "move 1 1".into()));
    assert!(a.node.send_edge(c.id(), "enter".into()));
    wait(|| !log(&c).is_empty()).await;
    assert_eq!(log(&c), ["enter"]);
}

#[tokio::test]
async fn device_files_are_per_pair_read_only_until_allowed_and_never_escape() {
    use mostik_core::fs::{Fail, READ, WRITE, OFF};
    let owner = TestNode::new("Tablet");
    let pc = TestNode::new("Linux");
    let other = TestNode::new("Phone");
    pair(&owner, &pc).await;
    pair(&owner, &other).await;
    let share = owner.dir.path().join("share");
    fs::create_dir_all(share.join("DCIM")).unwrap();
    let photo: Vec<u8> = (0..700_000u32).map(|i| (i % 251) as u8).collect();
    fs::write(share.join("DCIM/фото 1.jpg"), &photo).unwrap();
    fs::write(owner.dir.path().join("secret.txt"), b"secret").unwrap();
    std::os::unix::fs::symlink(owner.dir.path(), share.join("escape")).unwrap();

    let remote = pc.node.remote_files(&owner.id()).unwrap();
    assert_eq!(remote.mode(), OFF);
    assert_eq!(remote.list("/").await.unwrap_err(), Fail::Off);

    // A pair alone opens nothing without a shared folder.
    assert!(owner.node.set_file_share(pc.id(), READ));
    assert_eq!(remote.list("/").await.unwrap_err(), Fail::Off);
    owner.node.set_share_root(share.to_string_lossy().into());
    wait(|| remote.mode() == READ).await;
    wait(|| pc.node.state().devices.iter().any(|d| d.id == owner.id() && d.remote_files == READ)).await;
    assert_eq!(other.node.remote_files(&owner.id()).unwrap().mode(), OFF);
    assert_eq!(other.node.remote_files(&owner.id()).unwrap().list("/").await.unwrap_err(), Fail::Off);

    let names: Vec<_> = remote.list("/").await.unwrap().into_iter().map(|e| (e.name, e.dir)).collect();
    assert_eq!(names, vec![("DCIM".to_string(), true)], "ссылка наружу скрыта");
    let list = remote.list("/DCIM").await.unwrap();
    assert_eq!((list[0].name.as_str(), list[0].size), ("фото 1.jpg", photo.len() as u64));

    // Ranged read returns exactly the requested slice.
    let mut reader = remote.read("/DCIM/фото 1.jpg", 1000, 300_000).await.unwrap();
    assert_eq!(reader.entry.size, photo.len() as u64);
    let mut got = Vec::new();
    while let Some(c) = reader.chunk(64 << 10).await.unwrap() {
        got.extend_from_slice(&c);
    }
    assert_eq!(got, photo[1000..301_000]);

    for bad in ["/../secret.txt", "/DCIM/../../secret.txt", "/escape/secret.txt"] {
        assert_eq!(remote.read(bad, 0, 10).await.err(), Some(Fail::Forbidden), "{bad}");
    }
    assert_eq!(remote.mkdir("/new").await.unwrap_err(), Fail::Forbidden);
    assert_eq!(remote.write("/x.txt", false).await.unwrap().finish().await.unwrap_err(), Fail::Forbidden);
    assert!(!share.join("x.txt").exists());

    assert!(owner.node.set_file_share(pc.id(), WRITE));
    wait(|| remote.mode() == WRITE).await;
    remote.mkdir("/Документы").await.unwrap();
    let mut w = remote.write("/Документы/отчёт.pdf", true).await.unwrap();
    for part in photo.chunks(100_000) {
        w.write(part).await.unwrap();
    }
    assert_eq!(w.finish().await.unwrap().size, photo.len() as u64);
    assert_eq!(fs::read(share.join("Документы/отчёт.pdf")).unwrap(), photo);
    assert!(fs::read_dir(share.join("Документы")).unwrap().all(|e| !e.unwrap().file_name().to_string_lossy().contains("mostik-part")));
    assert_eq!(remote.write("/Документы/отчёт.pdf", true).await.unwrap().finish().await.unwrap_err(), Fail::Exists);
    remote.copy("/Документы/отчёт.pdf", "/копия.pdf").await.unwrap();
    remote.rename("/копия.pdf", "/Документы/копия.pdf").await.unwrap();
    assert_eq!(remote.stat("/Документы/копия.pdf").await.unwrap().size, photo.len() as u64);
    assert_eq!(remote.remove("/Документы").await.unwrap_err(), Fail::Exists, "непустая папка не удаляется разом");
    remote.remove("/Документы/копия.pdf").await.unwrap();
    assert_eq!(remote.write("/escape/planted.txt", false).await.unwrap().finish().await.unwrap_err(), Fail::Forbidden);
    assert!(!owner.dir.path().join("planted.txt").exists());
    assert_eq!(remote.remove("/").await.unwrap_err(), Fail::Forbidden);
    let changed = owner.log.0.lock().unwrap().iter().filter(|(_, e)| matches!(e, Event::FsChanged { .. })).count();
    assert!(changed >= 5, "медиатека Android узнаёт об изменениях: {changed}");

    assert!(owner.node.set_file_share(pc.id(), OFF));
    wait(|| remote.mode() == OFF).await;
    assert_eq!(remote.list("/").await.unwrap_err(), Fail::Off);
}

/// Сырой HTTP/1.1-запрос к шлюзу: (код, заголовки, тело).
#[cfg(feature = "dav")]
async fn http(addr: std::net::SocketAddr, req: String, body: &[u8]) -> (u16, String, Vec<u8>) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let mut s = tokio::net::TcpStream::connect(addr).await.unwrap();
    s.write_all(req.as_bytes()).await.unwrap();
    s.write_all(body).await.unwrap();
    let mut raw = Vec::new();
    s.read_to_end(&mut raw).await.unwrap();
    let split = raw.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
    let head = String::from_utf8_lossy(&raw[..split]).to_string();
    let mut rest = raw[split + 4..].to_vec();
    if head.to_ascii_lowercase().contains("transfer-encoding: chunked") {
        let mut out = Vec::new();
        loop {
            let eol = rest.windows(2).position(|w| w == b"\r\n").unwrap();
            let n = usize::from_str_radix(std::str::from_utf8(&rest[..eol]).unwrap().trim(), 16).unwrap();
            if n == 0 { break; }
            out.extend_from_slice(&rest[eol + 2..eol + 2 + n]);
            rest.drain(..eol + 2 + n + 2);
        }
        rest = out;
    }
    (head[9..12].parse().unwrap(), head, rest)
}

#[cfg(feature = "dav")]
#[tokio::test]
async fn webdav_gateway_lists_reads_ranges_uploads_and_rejects_strangers() {
    use mostik_core::fs::{READ, WRITE};
    let owner = TestNode::new("Tablet");
    let pc = TestNode::new("Linux");
    pair(&owner, &pc).await;
    let share = owner.dir.path().join("share");
    fs::create_dir_all(share.join("DCIM")).unwrap();
    let photo: Vec<u8> = (0..400_000u32).map(|i| (i % 253) as u8).collect();
    fs::write(share.join("DCIM/снимок 1.jpg"), &photo).unwrap();
    owner.node.set_share_root(share.to_string_lossy().into());
    assert!(owner.node.set_file_share(pc.id(), READ));
    wait(|| pc.node.file_peers().len() == 1).await;

    let token = "test0123456789abcdef".to_string();
    let gw = mostik_core::dav::start(pc.node.clone(), 0, token.clone()).unwrap();
    let host = gw.addr.to_string();
    let dev = &owner.id()[..16];
    let req = |method: &str, path: &str, extra: &str| {
        format!("{method} /{token}{path} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n{extra}\r\n")
    };

    let (code, _, body) = http(gw.addr, req("PROPFIND", "/", "Depth: 1\r\nContent-Length: 0\r\n"), b"").await;
    assert_eq!(code, 207);
    assert!(String::from_utf8_lossy(&body).contains(dev), "устройство в корне");

    let (code, _, body) = http(gw.addr, req("PROPFIND", &format!("/{dev}/DCIM/"), "Depth: 1\r\nContent-Length: 0\r\n"), b"").await;
    assert_eq!(code, 207);
    let listing = String::from_utf8_lossy(&body).to_string();
    assert!(listing.contains("%D1%81%D0%BD%D0%B8%D0%BC%D0%BE%D0%BA%201.jpg") || listing.contains("снимок 1.jpg"), "{listing}");
    assert!(listing.contains("400000"));

    let file = format!("/{dev}/DCIM/%D1%81%D0%BD%D0%B8%D0%BC%D0%BE%D0%BA%201.jpg");
    let (code, _, body) = http(gw.addr, req("GET", &file, "Range: bytes=100000-100099\r\n"), b"").await;
    assert_eq!(code, 206);
    assert_eq!(body, photo[100_000..100_100]);
    let (code, _, body) = http(gw.addr, req("GET", &file, ""), b"").await;
    assert_eq!((code, body.len()), (200, photo.len()));
    assert_eq!(body, photo);

    let upload = b"hello from linux";
    let put = |p: &str| req("PUT", p, &format!("Content-Length: {}\r\n", upload.len()));
    let (code, ..) = http(gw.addr, put(&format!("/{dev}/new.txt")), upload).await;
    assert!(code == 403 || code == 401, "только просмотр: {code}");
    assert!(!share.join("new.txt").exists());
    assert!(owner.node.set_file_share(pc.id(), WRITE));
    wait(|| pc.node.remote_files(&owner.id()).unwrap().mode() == WRITE).await;
    let (code, ..) = http(gw.addr, put(&format!("/{dev}/new.txt")), upload).await;
    assert!(code == 201 || code == 204, "{code}");
    assert_eq!(fs::read(share.join("new.txt")).unwrap(), upload);
    let (code, ..) = http(gw.addr, req("MKCOL", &format!("/{dev}/%D0%9F%D0%B0%D0%BF%D0%BA%D0%B0"), ""), b"").await;
    assert_eq!(code, 201);
    assert!(share.join("Папка").is_dir());

    // Чужой префикс, чужой Host (DNS rebinding) и обход через «..» не проходят.
    let stranger = format!("GET /wrongtoken000000000/{dev}/new.txt HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n");
    assert_eq!(http(gw.addr, stranger, b"").await.0, 404);
    let rebinding = format!("GET /{token}/{dev}/new.txt HTTP/1.1\r\nHost: evil.example:80\r\nConnection: close\r\n\r\n");
    assert_eq!(http(gw.addr, rebinding, b"").await.0, 404);
    let (code, _, body) = http(gw.addr, req("GET", &format!("/{dev}/../../{dev}/new.txt"), ""), b"").await;
    assert!(code != 200 || body == upload, "обход не выходит за папку устройства");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn pc_folders_for_tablet_named_top_level_and_blocking_api() {
    use mostik_core::fs::{READ, WRITE};
    use std::os::fd::IntoRawFd;
    let pc = TestNode::new("Linux");
    let tab = TestNode::new("Tablet");
    pair(&pc, &tab).await;
    let home = pc.dir.path().join("home");
    let disk = pc.dir.path().join("disk");
    let other = pc.dir.path().join("other");
    for d in [&home, &disk, &other] {
        fs::create_dir_all(d).unwrap();
    }
    let video: Vec<u8> = (0..3_000_000u32).map(|i| (i % 241) as u8).collect();
    fs::write(disk.join("видео.mp4"), &video).unwrap();
    fs::write(home.join("note.txt"), b"hi").unwrap();
    pc.node.set_shared_folders(vec![
        SharedFolder { name: "Домашняя".into(), path: home.to_string_lossy().into() },
        SharedFolder { name: "".into(), path: disk.to_string_lossy().into() },
        SharedFolder { name: "Домашняя".into(), path: other.to_string_lossy().into() },
        SharedFolder { name: "нет".into(), path: pc.dir.path().join("missing").to_string_lossy().into() },
    ]);
    assert!(pc.node.set_file_share(tab.id(), READ));
    wait(|| tab.node.remote_files(&pc.id()).unwrap().mode() == READ).await;

    let (node, id, upload) = (tab.node.clone(), pc.id(), tab.file("up", 9));
    tokio::task::spawn_blocking(move || {
        let mut top: Vec<_> = node.fs_list(id.clone(), "/".into()).unwrap().into_iter().map(|e| (e.name, e.dir)).collect();
        top.sort();
        assert_eq!(top, vec![("disk".into(), true), ("Домашняя".into(), true), ("Домашняя (2)".into(), true)]);
        assert!(node.fs_stat(id.clone(), "/".into()).unwrap().dir);
        assert_eq!(node.fs_list(id.clone(), "/Домашняя".into()).unwrap()[0].name, "note.txt");
        assert!(node.fs_list(id.clone(), "/Чужая".into()).is_err());

        // Как proxy-дескриптор Android: подряд, затем прыжок назад, затем хвост.
        let h = node.fs_open(id.clone(), "/disk/видео.mp4".into()).unwrap();
        assert_eq!(node.fs_size(h), video.len() as u64);
        assert_eq!(node.fs_read_at(h, 0, 131072).unwrap(), video[..131072]);
        assert_eq!(node.fs_read_at(h, 131072, 131072).unwrap(), video[131072..262144]);
        assert_eq!(node.fs_read_at(h, 1000, 10).unwrap(), video[1000..1010]);
        assert_eq!(node.fs_read_at(h, video.len() as u64 - 5, 4096).unwrap(), video[video.len() - 5..]);
        assert!(node.fs_read_at(h, video.len() as u64, 10).unwrap().is_empty());
        node.fs_close(h);
        assert!(node.fs_read_at(h, 0, 10).is_err());

        let fd = fs::File::open(&upload).unwrap().into_raw_fd();
        assert!(node.fs_upload(id.clone(), "/disk/up.bin".into(), fd, true).is_err(), "только просмотр");
        assert!(node.fs_mkdir(id.clone(), "/новая".into()).is_err());
    })
    .await
    .unwrap();
    assert!(!disk.join("up.bin").exists());

    assert!(pc.node.set_file_share(tab.id(), WRITE));
    wait(|| tab.node.remote_files(&pc.id()).unwrap().mode() == WRITE).await;
    let (node, id, upload) = (tab.node.clone(), pc.id(), tab.file("up", 9));
    tokio::task::spawn_blocking(move || {
        let fd = fs::File::open(&upload).unwrap().into_raw_fd();
        assert_eq!(node.fs_upload(id.clone(), "/disk/up.bin".into(), fd, true).unwrap().size, 512 * 1024);
        assert!(node.fs_mkdir(id.clone(), "/новая".into()).is_err(), "верх — список папок, не папка");
        assert!(node.fs_remove(id.clone(), "/disk".into()).is_err(), "открытую папку не удалить");
        node.fs_mkdir(id.clone(), "/disk/Папка".into()).unwrap();
        node.fs_rename(id.clone(), "/disk/up.bin".into(), "/disk/Папка/up.bin".into()).unwrap();
        assert!(node.fs_rename(id.clone(), "/disk/Папка/up.bin".into(), "/Домашняя/up.bin".into()).is_ok());
    })
    .await
    .unwrap();
    assert_eq!(fs::read(home.join("up.bin")).unwrap(), vec![9; 512 * 1024]);
}

#[tokio::test]
async fn continue_offers_one_file_by_grant_and_comes_back_with_new_position() {
    let pc = TestNode::new("Linux");
    let tab = TestNode::new("Tablet");
    let phone = TestNode::new("Phone");
    pair(&pc, &tab).await;
    pair(&pc, &phone).await;
    let doc = pc.dir.path().join("private/отчёт.pdf");
    fs::create_dir_all(doc.parent().unwrap()).unwrap();
    let body: Vec<u8> = (0..200_000u32).map(|i| (i % 7) as u8).collect();
    fs::write(&doc, &body).unwrap();
    fs::write(pc.dir.path().join("private/secret.txt"), b"x").unwrap();

    assert_eq!(pc.node.continue_offer(1, doc.to_string_lossy().into(), "Отчёт".into(), 11, false), 2);
    assert_eq!(pc.node.continue_offer(1, pc.dir.path().join("нет.pdf").to_string_lossy().into(), "".into(), 0, false), 0);
    let offer = |n: &TestNode| {
        n.log.0.lock().unwrap().iter().rev().find_map(|(_, e)| match e {
            Event::Continue { kind, name, token, size, position, back, .. } => Some((*kind, name.clone(), token.clone(), *size, *position, *back)),
            _ => None,
        })
    };
    wait(|| offer(&tab).is_some() && offer(&phone).is_some()).await;
    let (kind, name, token, size, position, back) = offer(&tab).unwrap();
    assert_eq!((kind, name.as_str(), size, position, back), (1, "отчёт.pdf", body.len() as u64, 11, false));
    assert_ne!(offer(&phone).unwrap().2, token, "у каждого устройства свой токен");
    // «Лента»: одна запись на документ, новое место обновляет её.
    let open = |n: &TestNode| -> Vec<(String, String)> {
        let v: serde_json::Value = serde_json::from_str(&n.node.shelf_json()).unwrap();
        v["items"].as_array().unwrap().iter().filter(|i| i["kind"] == "open")
            .map(|i| (i["text"].as_str().unwrap().to_string(), i["path"].as_str().unwrap().to_string())).collect()
    };
    assert_eq!(open(&tab), vec![("отчёт.pdf".to_string(), format!("1:11:{token}"))]);
    pc.node.continue_offer(1, doc.to_string_lossy().into(), "Отчёт".into(), 12, false);
    wait(|| open(&tab) == vec![("отчёт.pdf".to_string(), format!("1:12:{token}"))]).await;

    // Только этот файл, только чтение, хотя папки ПК закрыты.
    let remote = tab.node.remote_files(&pc.id()).unwrap();
    let path = format!("{}{token}", mostik_core::fs::GRANT_DIR);
    let mut r = remote.read(&path, 0, u64::MAX).await.unwrap();
    let mut got = Vec::new();
    while let Some(c) = r.chunk(1 << 16).await.unwrap() {
        got.extend_from_slice(&c);
    }
    assert_eq!(got, body);
    assert_eq!(remote.stat(&path).await.unwrap().name, "отчёт.pdf");
    assert!(remote.list("/").await.is_err());
    assert!(remote.read(&format!("{}{}", mostik_core::fs::GRANT_DIR, "0".repeat(32)), 0, 1).await.is_err());
    assert!(remote.read(&format!("{path}/../secret.txt"), 0, 1).await.is_err());
    assert!(match remote.write(&path, false).await { Ok(w) => w.finish().await.is_err(), Err(_) => true }, "только чтение");
    let stolen = phone.node.remote_files(&pc.id()).unwrap();
    assert!(stolen.read(&path, 0, 1).await.is_err(), "чужой токен не работает");

    assert!(tab.node.continue_taken(pc.id(), token.clone()));
    wait(|| pc.log.0.lock().unwrap().iter().any(|(_, e)| matches!(e, Event::ContinueTaken { token: t, .. } if *t == token))).await;
    assert!(tab.node.continue_back(pc.id(), 1, token.clone(), 15, false));
    wait(|| pc.log.0.lock().unwrap().iter().any(|(_, e)| matches!(e,
        Event::Continue { back: true, position: 15, path, .. } if *path == doc.to_string_lossy()))).await;

    assert!(pc.node.continue_offer(0, String::new(), String::new(), 0, false) == 2);
    wait(|| offer(&tab).is_some_and(|o| o.0 == 0)).await;
}

/// Плеер на планшете читает видео по разовому доступу вразнобой: подряд, прыжки, хвост, начало.
/// Каждый байт должен совпасть, иначе декодер видит «битые» кадры.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn continue_grant_survives_player_style_random_reads() {
    let pc = TestNode::new("Linux");
    let tab = TestNode::new("Tablet");
    pair(&pc, &tab).await;
    let video = pc.dir.path().join("фильм.mp4");
    let mut x = 0x2545F491u32;
    let body: Vec<u8> = (0..(8 << 20)).map(|_| { x ^= x << 13; x ^= x >> 17; x ^= x << 5; x as u8 }).collect();
    fs::write(&video, &body).unwrap();
    assert_eq!(pc.node.continue_offer(2, video.to_string_lossy().into(), "Фильм".into(), 15_000, false), 1);
    let token = {
        let tab = &tab;
        wait(|| tab.log.0.lock().unwrap().iter().any(|(_, e)| matches!(e, Event::Continue { kind: 2, .. }))).await;
        tab.log.0.lock().unwrap().iter().rev().find_map(|(_, e)| match e { Event::Continue { token, .. } => Some(token.clone()), _ => None }).unwrap()
    };
    let (node, id) = (tab.node.clone(), pc.id());
    tokio::task::spawn_blocking(move || {
        let path = format!("{}{token}", mostik_core::fs::GRANT_DIR);
        let h = node.fs_open(id.clone(), path.clone()).unwrap();
        let h2 = node.fs_open(id.clone(), path).unwrap();
        assert_eq!(node.fs_size(h), body.len() as u64);
        let mut seed = 7u64;
        let mut rnd = |n: u64| { seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407); (seed >> 33) % n };
        let mut at = 0u64;
        for i in 0..800 {
            if rnd(10) == 0 { at = rnd(body.len() as u64); }
            let len = [4096u64, 65536, 131072, 7][rnd(4) as usize];
            let which = if i % 13 == 0 { h2 } else { h };
            let got = node.fs_read_at(which, at, len as u32).unwrap();
            let end = (at + len).min(body.len() as u64) as usize;
            assert_eq!(got.len(), end - at as usize, "чтение {i} с {at}");
            assert!(got == body[at as usize..end], "байты разошлись: чтение {i} с {at}, {len}");
            at = if end == body.len() { 0 } else { end as u64 };
        }
        node.fs_close(h);
        node.fs_close(h2);
    })
    .await
    .unwrap();
}

#[derive(Default)]
struct Sound(Mutex<Vec<u8>>, Mutex<Option<String>>);
impl AudioSink for Sound {
    fn on_audio(&self, pcm: Vec<u8>) {
        self.0.lock().unwrap().extend_from_slice(&pcm);
    }
    fn on_end(&self, reason: String) {
        *self.1.lock().unwrap() = Some(reason);
    }
}

/// «Звук ПК на устройстве»: пакеты доходят по порядку, остановка с устройства доходит до ПК,
/// разрыв связи тоже — ПК должен вернуть звук на свои колонки.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn pc_sound_plays_on_tablet_in_order_and_comes_back_on_stop_or_disconnect() {
    let (pc, tab) = (TestNode::new("ПК"), TestNode::new("Планшет"));
    let stranger = TestNode::new("Чужой");
    pair(&pc, &tab).await;
    assert!(pc.node.state().devices.iter().any(|d| d.id == tab.id() && d.audio));
    assert!(!pc.node.audio_push(tab.id(), vec![1; 1920]), "без сеанса звук не уходит");
    assert!(!pc.node.audio_start(tab.id(), 48000, 7), "каналов 1 или 2");
    assert!(!pc.node.audio_start(stranger.id(), 48000, 2), "только сопряжённым");

    assert!(pc.node.audio_start(tab.id(), 48000, 2));
    wait(|| tab.log.0.lock().unwrap().iter().any(|(_, e)| matches!(e, Event::AudioStart { rate: 48000, channels: 2 }))).await;
    let sink = Arc::new(Sound::default());
    assert!(tab.node.audio_play(pc.id(), sink.clone()));
    // 1 секунда звука пакетами по 10 мс, с паузами как у настоящего захвата.
    let mut sent = Vec::new();
    for n in 0..100u32 {
        let pcm: Vec<u8> = (0..1920u32).map(|i| (n * 7 + i) as u8).collect();
        sent.extend_from_slice(&pcm);
        assert!(pc.node.audio_push(tab.id(), pcm));
        sleep(Duration::from_millis(2)).await;
    }
    wait(|| sink.0.lock().unwrap().len() == sent.len()).await;
    assert!(*sink.0.lock().unwrap() == sent, "звук по порядку и без потерь при свободной сети");

    // Остановка с планшета: ПК узнаёт и перестаёт слать.
    tab.node.audio_stop(pc.id());
    wait(|| pc.log.0.lock().unwrap().iter().any(|(_, e)| matches!(e, Event::AudioStopped))).await;
    assert!(!pc.node.audio_push(tab.id(), vec![1; 1920]));
    assert!(sink.1.lock().unwrap().is_some());

    // Снова включили — и связь оборвалась: ПК получает AudioStopped, планшет — конец звука.
    pc.log.0.lock().unwrap().clear();
    assert!(pc.node.audio_start(tab.id(), 44100, 1));
    let sink2 = Arc::new(Sound::default());
    wait(|| tab.log.0.lock().unwrap().iter().any(|(_, e)| matches!(e, Event::AudioStart { rate: 44100, channels: 1 }))).await;
    assert!(tab.node.audio_play(pc.id(), sink2.clone()));
    drop(tab);
    wait(|| pc.log.0.lock().unwrap().iter().any(|(_, e)| matches!(e, Event::AudioStopped))).await;
    assert!(sink2.1.lock().unwrap().is_some());
}

/// «Отсканировать»: просьба доходит только до сопряжённого устройства, PDF приходит обычным файлом.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scan_request_reaches_tablet_and_pdf_comes_back_as_file() {
    let (pc, tab) = (TestNode::new("ПК"), TestNode::new("Планшет"));
    let stranger = TestNode::new("Чужой");
    pair(&pc, &tab).await;
    assert!(pc.node.state().devices.iter().any(|d| d.id == tab.id() && d.scan));
    assert!(!pc.node.request_scan(stranger.id()));
    assert!(pc.node.request_scan(tab.id()));
    wait(|| tab.log.0.lock().unwrap().iter().any(|(fp, e)| *fp == pc.id() && matches!(e, Event::ScanRequest))).await;
    let pdf = tab.dir.path().join("Скан.pdf");
    fs::write(&pdf, b"%PDF-1.4\n%%EOF\n").unwrap();
    assert_ne!(tab.node.send_file_path(pc.id(), pdf.to_string_lossy().into()), 0);
    wait(|| pc.incoming().iter().any(|(_, p)| p.file_name().is_some_and(|n| n == "Скан.pdf"))).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn presence_reaches_peer_now_and_after_reconnect() {
    let pc = TestNode::new("ПК");
    let mut tab = TestNode::new("Планшет");
    // Сопряжение начинает планшет: после перезапуска он сам переподключится к ПК.
    pair(&tab, &pc).await;
    let seen = |n: &TestNode, of: &TestNode| n.node.state().devices.iter().find(|d| d.id == of.id()).map(|d| (d.presence, d.active));
    assert_eq!(seen(&pc, &tab), Some((true, false)));
    // Повтор того же состояния не шлётся; смена — сразу всем на связи.
    assert_eq!(tab.node.set_active(false), 0);
    assert_eq!(tab.node.set_active(true), 1);
    wait(|| seen(&pc, &tab) == Some((true, true))).await;
    assert_eq!(tab.node.set_active(false), 1);
    wait(|| seen(&pc, &tab) == Some((true, false))).await;
    // Новое подключение сразу узнаёт текущее состояние, отключившийся — не активен.
    tab.node.set_active(true);
    wait(|| seen(&pc, &tab) == Some((true, true))).await;
    tab.node.shutdown();
    wait(|| seen(&pc, &tab).is_some_and(|s| !s.1) && !pc.connected(&tab)).await;
    tab.node = launch(&tab.dir, "Планшет", "127.0.0.1:0", tab.log.clone()).unwrap();
    assert_eq!(tab.node.set_active(true), 0, "ещё не на связи");
    wait(|| seen(&pc, &tab) == Some((true, true))).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn phone_media_call_and_dnd_reach_peer_controls_come_back_and_state_replays() {
    let pc = TestNode::new("Mac");
    let mut tab = TestNode::new("Телефон");
    pair(&tab, &pc).await;
    let events = |n: &TestNode| n.log.0.lock().unwrap().iter().map(|(_, e)| e.clone()).collect::<Vec<_>>();
    // Что играет — с обложкой при смене трека; дальше без неё.
    assert_eq!(tab.node.media_update(vec![pc.id()], "Музыка".into(), "Песня".into(), "Группа".into(), "Альбом".into(), 200_000, 5_000, true, vec![7; 1000]), 1);
    wait(|| events(&pc).iter().any(|e| matches!(e, Event::Media { title, playing: true, art, .. } if title == "Песня" && art.len() == 1000))).await;
    // Не разрешённому устройству — не уходит.
    assert_eq!(tab.node.media_update(vec![], "Музыка".into(), "Тайная".into(), "".into(), "".into(), 1, 0, true, vec![]), 0);
    // Слишком большая обложка не уходит, а трек — уходит.
    tab.node.media_update(vec![pc.id()], "Музыка".into(), "Другая".into(), "".into(), "".into(), 1, 0, false, vec![0; (256 << 10) + 1]);
    wait(|| events(&pc).iter().any(|e| matches!(e, Event::Media { title, art, .. } if title == "Другая" && art.is_empty()))).await;
    // Управление плеером и звонком — обратно на телефон; неизвестные коды отбрасываются здесь же.
    assert!(pc.node.media_control(tab.id(), media::NEXT, 0));
    assert!(!pc.node.media_control(tab.id(), 99, 0));
    wait(|| events(&tab).iter().any(|e| matches!(e, Event::MediaControl { action, .. } if *action == media::NEXT))).await;
    assert_eq!(tab.node.call_update(vec![], call::RINGING, "1".into(), "".into()), 0, "звонки — только разрешённым");
    assert_eq!(tab.node.call_update(vec![pc.id()], call::RINGING, "+7 (700) 123-45-67".into(), "Мама\u{202e}".into()), 1);
    wait(|| events(&pc).iter().any(|e| matches!(e, Event::Call { state, number, name } if *state == call::RINGING && number == "+77001234567" && name == "Мама"))).await;
    assert!(pc.node.call_control(tab.id(), call::REJECT));
    wait(|| events(&tab).iter().any(|e| matches!(e, Event::CallControl { action } if *action == call::REJECT))).await;
    assert_eq!(pc.node.set_dnd(vec![], true), 0, "«Не беспокоить» — только тем, с кем синхронизация");
    assert_eq!(pc.node.set_dnd(vec![tab.id()], true), 1);
    wait(|| events(&tab).iter().any(|e| matches!(e, Event::Dnd { on: true }))).await;
    // Переподключение: новому соединению — текущая музыка (с обложкой этого трека), звонок и «Не беспокоить».
    tab.node.media_update(vec![pc.id()], "Музыка".into(), "Третья".into(), "".into(), "".into(), 1, 0, true, vec![3; 10]);
    tab.node.media_update(vec![pc.id()], "Музыка".into(), "Третья".into(), "".into(), "".into(), 1, 500, false, vec![]);
    wait(|| events(&pc).iter().any(|e| matches!(e, Event::Media { title, playing: false, .. } if title == "Третья"))).await;
    tab.node.shutdown();
    wait(|| !pc.connected(&tab)).await;
    pc.log.0.lock().unwrap().clear();
    tab.node = launch(&tab.dir, "Телефон", "127.0.0.1:0", tab.log.clone()).unwrap();
    tab.node.media_update(vec![pc.id()], "Музыка".into(), "Третья".into(), "".into(), "".into(), 600_000, 1_000, true, vec![9; 10]);
    sleep(Duration::from_millis(50)).await;
    tab.node.call_update(vec![pc.id()], call::OFFHOOK, "123".into(), "".into());
    wait(|| pc.connected(&tab)).await;
    // Играющий трек при повторе — с позицией, ушедшей вперёд за время до подключения.
    wait(|| events(&pc).iter().any(|e| matches!(e, Event::Media { title, art, position_ms, .. } if title == "Третья" && art == &vec![9u8; 10] && *position_ms > 1_000))
        && events(&pc).iter().any(|e| matches!(e, Event::Call { state, .. } if *state == call::OFFHOOK))).await;
    // Закончившийся звонок новым соседям не повторяется.
    tab.node.call_update(vec![pc.id()], call::IDLE, "".into(), "".into());
    wait(|| events(&pc).iter().any(|e| matches!(e, Event::Call { state, .. } if *state == call::IDLE))).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn device_screen_streams_to_computer_with_input_back_and_both_directions_at_once() {
    let (pc, tab) = (TestNode::new("Mac"), TestNode::new("Телефон"));
    pair(&pc, &tab).await;
    assert!(pc.node.state().devices.iter().any(|d| d.id == tab.id() && d.screen), "mostik/14 виден в состоянии");
    let sink = Arc::new(Frames::default());
    assert!(!pc.node.screen_start("нет такого".into(), 1, 1, 30, 1, sink.clone()));
    assert!(pc.node.screen_start(tab.id(), 1600, 1600, 60, 8000, sink.clone()));
    wait(|| tab.log.0.lock().unwrap().iter().any(|(_, e)| matches!(e, Event::DeskRequest { mode: 2, width: 1600, height: 1600, fps: 60, kbps: 8000 }))).await;
    // Одновременно телефон смотрит экран Mac: потоки и их концы не путаются.
    let back = Arc::new(Frames::default());
    assert!(tab.node.desk_start(pc.id(), 1, 800, 600, 30, 4000, back.clone()));
    wait(|| pc.log.0.lock().unwrap().iter().any(|(_, e)| matches!(e, Event::DeskRequest { mode: 1, .. }))).await;
    let key = vec![0, 0, 0, 1, 0x67, 1, 0, 0, 0, 1, 0x65, 2];
    assert!(tab.node.desk_frame(pc.id(), key.clone(), 5));
    assert!(pc.node.desk_frame(tab.id(), key.clone(), 6));
    wait(|| sink.0.lock().unwrap().len() == 1 && back.0.lock().unwrap().len() == 1).await;
    assert!(pc.node.desk_touch(tab.id(), 0, 1, 0.5, 0.25));
    wait(|| tab.log.0.lock().unwrap().iter().any(|(_, e)| matches!(e, Event::DeskTouch { phase: 1, x, y, .. } if *x == 0.5 && *y == 0.25))).await;
    tab.node.desk_end(pc.id(), "Показ остановлен на телефоне".into());
    wait(|| sink.1.lock().unwrap().is_some()).await;
    assert!(back.1.lock().unwrap().is_none(), "экран Mac на телефоне продолжается");
    assert!(pc.node.desk_frame(tab.id(), key, 7));
    wait(|| back.0.lock().unwrap().len() == 2).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn reopened_screen_ignores_the_end_of_the_previous_one() {
    let (pc, tab) = (TestNode::new("Mac"), TestNode::new("Телефон"));
    pair(&pc, &tab).await;
    let key = vec![0, 0, 0, 1, 0x67, 1, 0, 0, 0, 1, 0x65, 2];
    assert!(!tab.node.desk_frame(pc.id(), key.clone(), 1), "экран не просили — кадры не уходят");
    let asked = |n: usize| tab.log.0.lock().unwrap().iter().filter(|(_, e)| matches!(e, Event::DeskRequest { .. })).count() == n;
    for n in 1..=5 {
        let sink = Arc::new(Frames::default());
        assert!(pc.node.screen_start(tab.id(), 1600, 1600, 60, 8000, sink.clone()));
        wait(|| asked(n)).await;
        assert!(tab.node.desk_frame(pc.id(), key.clone(), n as u64));
        wait(|| sink.0.lock().unwrap().len() == 1).await;
        assert!(sink.1.lock().unwrap().is_none());
        pc.node.desk_stop(tab.id());
    }
    wait(|| tab.log.0.lock().unwrap().iter().filter(|(_, e)| matches!(e, Event::DeskStopped)).count() == 5).await;
    assert!(!tab.node.desk_frame(pc.id(), key, 9));
}

/// Звук к экрану устройства (mostik/15): только к идущему показу, по порядку; выключается и включается,
/// отказ устройства не закрывает экран, «Звук ПК на устройстве» в то же время не задет.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn device_screen_sound_follows_the_show_and_does_not_touch_pc_sound() {
    let (pc, tab) = (TestNode::new("Mac"), TestNode::new("Телефон"));
    pair(&pc, &tab).await;
    assert!(pc.node.state().devices.iter().any(|d| d.id == tab.id() && d.screen_sound));
    let asked = |on: bool| tab.log.0.lock().unwrap().iter().filter(|(_, e)| matches!(e, Event::DeskSound { on: o } if *o == on)).count();
    let heard = |s: &Arc<Sound>| s.0.lock().unwrap().clone();
    let first = Arc::new(Sound::default());
    assert!(!pc.node.screen_sound_start(tab.id(), first.clone()), "экран не открыт");
    assert!(!tab.node.desk_sound(pc.id(), vec![1; 1920]), "звук не просили");

    let video = Arc::new(Frames::default());
    assert!(pc.node.screen_start(tab.id(), 1600, 1600, 60, 8000, video.clone()));
    assert!(pc.node.screen_sound_start(tab.id(), first.clone()));
    wait(|| asked(true) == 1).await;
    // Одновременно Mac шлёт на телефон свой звук.
    assert!(pc.node.audio_start(tab.id(), 48000, 2));
    let speaker = Arc::new(Sound::default());
    assert!(tab.node.audio_play(pc.id(), speaker.clone()));
    for n in 1..=5u8 {
        assert!(tab.node.desk_sound(pc.id(), vec![n; 1920]));
        assert!(pc.node.audio_push(tab.id(), vec![100 + n; 1920]));
        sleep(Duration::from_millis(5)).await;
    }
    wait(|| heard(&first).len() == 5 * 1920 && heard(&speaker).len() == 5 * 1920).await;
    assert!(heard(&first).chunks(1920).zip(1..).all(|(c, n)| c.iter().all(|b| *b == n)));
    tab.node.audio_stop(pc.id());
    assert!(tab.node.desk_sound(pc.id(), vec![6; 1920]), "остановка звука Mac не трогает звук экрана");
    wait(|| heard(&first).len() == 6 * 1920).await;

    pc.node.screen_sound_stop(tab.id());
    wait(|| asked(false) == 1).await;
    assert!(!tab.node.desk_sound(pc.id(), vec![7; 1920]));
    let second = Arc::new(Sound::default());
    assert!(pc.node.screen_sound_start(tab.id(), second.clone()));
    wait(|| asked(true) == 2).await;
    assert!(tab.node.desk_sound(pc.id(), vec![8; 1920]));
    wait(|| heard(&second) == vec![8; 1920]).await;
    assert_eq!(heard(&first).len(), 6 * 1920);

    tab.node.desk_sound_end(pc.id(), "Нет разрешения".into());
    wait(|| second.1.lock().unwrap().as_deref() == Some("Нет разрешения")).await;
    assert!(!tab.node.desk_sound(pc.id(), vec![9; 1920]));
    assert!(video.1.lock().unwrap().is_none(), "экран показывается дальше");

    // Экран закрыли — звук кончился вместе с ним; новый показ начинается без звука.
    assert!(pc.node.screen_sound_start(tab.id(), Arc::new(Sound::default())));
    wait(|| asked(true) == 3).await;
    pc.node.desk_stop(tab.id());
    wait(|| tab.log.0.lock().unwrap().iter().any(|(_, e)| matches!(e, Event::DeskStopped))).await;
    assert!(!tab.node.desk_sound(pc.id(), vec![9; 1920]));
    assert!(pc.node.screen_start(tab.id(), 1600, 1600, 60, 8000, Arc::new(Frames::default())));
    wait(|| tab.log.0.lock().unwrap().iter().filter(|(_, e)| matches!(e, Event::DeskRequest { .. })).count() == 2).await;
    assert!(!tab.node.desk_sound(pc.id(), vec![9; 1920]));
}

/// Качество и поворот экрана устройства (mostik/16): только у открытого показа; отказ в повороте доходит до
/// компьютера и ничего не закрывает.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn device_screen_quality_and_turn_need_an_open_show() {
    let (pc, tab) = (TestNode::new("Mac"), TestNode::new("Телефон"));
    pair(&pc, &tab).await;
    assert!(pc.node.state().devices.iter().any(|d| d.id == tab.id() && d.screen_view));
    assert!(!pc.node.screen_quality(tab.id(), 1280, 1280, 30, 3000), "экран не открыт");
    assert!(!pc.node.screen_turn(tab.id(), 2), "экран не открыт");
    tab.node.desk_turn_failed(pc.id(), 2, "никто не просил".into());

    let video = Arc::new(Frames::default());
    assert!(pc.node.screen_start(tab.id(), 1920, 1920, 60, 12000, video.clone()));
    assert!(pc.node.screen_quality(tab.id(), 9000, 9000, 500, 1));
    assert!(pc.node.screen_turn(tab.id(), 7), "неизвестный поворот отбрасывает устройство");
    assert!(pc.node.screen_turn(tab.id(), 2));
    let turned = || tab.log.0.lock().unwrap().iter().filter_map(|(_, e)| match e { Event::DeskTurn { turn } => Some(*turn), _ => None }).collect::<Vec<_>>();
    wait(|| turned() == [2]).await;
    assert!(tab.log.0.lock().unwrap().iter().any(|(_, e)| matches!(e, Event::DeskQuality { width: 7680, height: 4320, fps: 120, kbps: 1000 })));

    tab.node.desk_turn_failed(pc.id(), 2, "Служба выключена".into());
    let failed = || pc.log.0.lock().unwrap().iter().filter_map(|(_, e)| match e { Event::DeskTurnFailed { turn, reason } => Some((*turn, reason.clone())), _ => None }).collect::<Vec<_>>();
    wait(|| failed() == [(2, "Служба выключена".to_string())]).await;
    assert!(video.1.lock().unwrap().is_none(), "экран показывается дальше");

    pc.node.desk_stop(tab.id());
    assert!(!pc.node.screen_turn(tab.id(), 1));
    wait(|| tab.log.0.lock().unwrap().iter().any(|(_, e)| matches!(e, Event::DeskStopped))).await;
    tab.node.desk_turn_failed(pc.id(), 2, "поздно".into());
    sleep(Duration::from_millis(100)).await;
    assert_eq!(failed().len(), 1);
}

/// Разблокировка показанного устройства (mostik/17): только у открытого показа, в обе стороны.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn device_unlock_needs_an_open_show() {
    let (pc, tab) = (TestNode::new("Mac"), TestNode::new("Телефон"));
    pair(&pc, &tab).await;
    assert!(pc.node.state().devices.iter().any(|d| d.id == tab.id() && d.screen_lock));
    assert!(!pc.node.screen_unlock(tab.id(), "1234".into()), "экран не открыт");
    tab.node.desk_lock(pc.id(), 1, 1, String::new());

    let video = Arc::new(Frames::default());
    assert!(pc.node.screen_start(tab.id(), 1920, 1920, 60, 12000, video.clone()));
    assert!(!pc.node.screen_unlock(tab.id(), "9".repeat(300)), "слишком длинный код");
    assert!(pc.node.screen_unlock(tab.id(), String::new()));
    assert!(pc.node.screen_unlock(tab.id(), "1234".into()));
    let asked = || tab.log.0.lock().unwrap().iter().filter_map(|(_, e)| match e { Event::DeskUnlock { secret } => Some(secret.clone()), _ => None }).collect::<Vec<_>>();
    wait(|| asked() == ["", "1234"]).await;
    tab.node.desk_lock(pc.id(), 9, 0, String::new());
    tab.node.desk_lock(pc.id(), 1, 1, "Код не подошёл".into());
    tab.node.desk_lock(pc.id(), 0, 0, String::new());
    let told = || pc.log.0.lock().unwrap().iter().filter_map(|(_, e)| match e { Event::DeskLock { state, kind, reason } => Some((*state, *kind, reason.clone())), _ => None }).collect::<Vec<_>>();
    wait(|| told() == [(1, 1, "Код не подошёл".to_string()), (0, 0, String::new())]).await;

    pc.node.desk_stop(tab.id());
    assert!(!pc.node.screen_unlock(tab.id(), "1234".into()));
    wait(|| tab.log.0.lock().unwrap().iter().any(|(_, e)| matches!(e, Event::DeskStopped))).await;
    tab.node.desk_lock(pc.id(), 1, 1, "поздно".into());
    sleep(Duration::from_millis(100)).await;
    assert_eq!(told().len(), 2);
}

/// Зритель не успевает показывать: устройство пропускает кадры и снижает битрейт, а потом догоняет с опорного.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn slow_viewer_gets_fresh_frames_not_a_backlog() {
    struct Slow(Frames, std::sync::atomic::AtomicBool);
    impl VideoSink for Slow {
        fn on_frame(&self, data: Vec<u8>, pts_us: u64) {
            if self.1.load(std::sync::atomic::Ordering::SeqCst) {
                std::thread::sleep(Duration::from_millis(60));
            }
            self.0.on_frame(data, pts_us);
        }
        fn on_end(&self, reason: String) {
            self.0.on_end(reason);
        }
    }
    let (pc, tab) = (TestNode::new("Mac"), TestNode::new("Телефон"));
    pair(&pc, &tab).await;
    let video = Arc::new(Slow(Frames::default(), true.into()));
    assert!(pc.node.screen_start(tab.id(), 1920, 1920, 60, 12000, video.clone()));
    wait(|| tab.log.0.lock().unwrap().iter().any(|(_, e)| matches!(e, Event::DeskRequest { .. }))).await;
    let start = std::time::Instant::now();
    let mut worst = 0;
    let send = |n: u64, worst: &mut u64| {
        let key = n == 0 || tab.node.desk_needs_key(pc.id());
        let mut f = vec![0, 0, 0, 1, if key { 0x65 } else { 0x41 }, 7];
        f.resize(20_000, 7);
        assert!(tab.node.desk_frame(pc.id(), f, start.elapsed().as_micros() as u64));
        if let Some((_, pts)) = video.0 .0.lock().unwrap().last() {
            *worst = (*worst).max(start.elapsed().as_micros() as u64 - pts);
        }
    };
    for n in 0..300 {
        send(n, &mut worst);
        sleep(Duration::from_millis(16)).await;
    }
    assert!(tab.node.desk_rate(pc.id()) < 100);
    // Кадр показывают 60 мс, а шлют каждые 16: перегрузка видна через 250 мс, и отправленное к этому времени
    // отстаёт примерно на секунду (на занятой машине — чуть больше). Без учёта кадров набралось бы 3,5 с.
    eprintln!("отставание {worst} мкс");
    assert!(worst < 2_000_000, "отставание {worst} мкс");
    // Экран остановился посреди затора: просьба об опорном кадре не пропадает, иначе осталась бы старая картинка.
    for _ in 0..200 {
        if tab.node.desk_needs_key(pc.id()) {
            break;
        }
        send(1, &mut worst);
        sleep(Duration::from_millis(16)).await;
    }
    assert!(tab.node.desk_needs_key(pc.id()));
    video.1.store(false, std::sync::atomic::Ordering::SeqCst);
    sleep(Duration::from_millis(1200)).await;
    assert!(tab.node.desk_needs_key(pc.id()));
    let before = video.0 .0.lock().unwrap().len();
    for n in 1..30 {
        send(n, &mut worst);
        sleep(Duration::from_millis(16)).await;
    }
    sleep(Duration::from_millis(200)).await;
    let v = video.0 .0.lock().unwrap();
    assert!(v.len() > before + 20, "показ продолжился: {} → {}", before, v.len());
    assert_eq!(v[before].0[4], 0x65, "после пропуска — с опорного");
}
