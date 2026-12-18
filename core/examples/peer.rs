//! Изолированный тестовый узел localhost. Никогда не принимает пару без сверки.
use mostik_core::*;
use std::sync::Arc;
struct Log;
impl Events for Log {
    fn on_event(&self, source: String, e: Event) {
        match e {
            Event::State { state } => println!("Состояние {state:?}"),
            Event::Clip { .. } => println!("Получен текст от {source}"),
            Event::FileDone { name, ok, .. } => println!("{source} · {name} · {ok}"),
            Event::Error { message } => eprintln!("{message}"),
            _ => (),
        }
    }
}
#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let dir = std::env::args().nth(1).expect("peer <папка>");
    let n = Node::start(
        Role::Server,
        Config {
            name: dir.clone(),
            model: "bench".into(),
            data_dir: format!("{dir}/data"),
            download_dir: format!("{dir}/down"),
            cache_dir: format!("{dir}/cache"),
            fixed_addr: Some("127.0.0.1:0".into()),
            album_dir: None,
        },
        Arc::new(Log),
        Some(tokio::runtime::Handle::current()),
    )?;
    println!(
        "pair {} {}\nyes / no / file <id> <path> / quit",
        n.fingerprint(),
        n.local_addr()?
    );
    for line in std::io::stdin().lines() {
        let line = line?;
        let mut args = line.splitn(3, ' ');
        match args.next() {
            Some("yes" | "no") => {
                if let Some(t) = n.state().request_id {
                    n.pair_respond(t, line == "yes");
                }
            }
            Some("pair") => {
                if let (Some(fp), Some(addr)) = (args.next(), args.next()) {
                    n.connect_to(fp.into(), "test".into(), addr.parse()?);
                }
            }
            Some("file") => {
                if let (Some(fp), Some(path)) = (args.next(), args.next()) {
                    n.send_file_path(fp.into(), path.into());
                }
            }
            Some("quit") => break,
            _ => (),
        }
    }
    n.shutdown();
    Ok(())
}
