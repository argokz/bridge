//! Идентичность узла (EC P-256, самоподписанный) и код сопряжения.
use std::{fs, io::Write, path::Path};

use anyhow::Result;

pub struct Identity {
    pub cert: Vec<u8>,
    pub key: Vec<u8>,
    pub fp: String,
}

impl Identity {
    pub fn load_or_create(dir: &Path, cn: &str) -> Result<Identity> {
        fs::create_dir_all(dir)?;
        let (c, k) = (dir.join("cert.der"), dir.join("key.der"));
        let (cert, key) = if c.exists() && k.exists() {
            (fs::read(c)?, fs::read(k)?)
        } else {
            let kp = rcgen::KeyPair::generate()?;
            let mut p = rcgen::CertificateParams::new(vec!["mostik".to_string()])?;
            p.distinguished_name
                .push(rcgen::DnType::CommonName, format!("Mostik {cn}"));
            let cert = p.self_signed(&kp)?.der().to_vec();
            let key = kp.serialize_der();
            fs::write(&c, &cert)?;
            let mut o = fs::OpenOptions::new();
            o.create(true).write(true).truncate(true);
            #[cfg(unix)]
            std::os::unix::fs::OpenOptionsExt::mode(&mut o, 0o600);
            o.open(&k)?.write_all(&key)?;
            (cert, key)
        };
        Ok(Identity {
            fp: fp(&cert),
            cert,
            key,
        })
    }
}

pub fn fp(der: &[u8]) -> String {
    blake3::hash(der).to_hex().to_string()
}
