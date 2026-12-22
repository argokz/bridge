//! QUIC + TLS 1.3: взаимная аутентификация, доверие по закреплённому отпечатку (BLAKE3 от сертификата).
use std::{sync::Arc, time::Duration};

use anyhow::Result;
use quinn::{
    crypto::rustls::{QuicClientConfig, QuicServerConfig},
    IdleTimeout, TransportConfig, VarInt,
};
use rustls::{
    client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    crypto::{CryptoProvider, WebPkiSupportedAlgorithms},
    pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, ServerName, UnixTime},
    server::danger::{ClientCertVerified, ClientCertVerifier},
    DigitallySignedStruct, DistinguishedName, SignatureScheme,
};

use crate::ident::{fp, Identity};

/// Где сейчас работает человек: уведомления идут туда.
/// Музыка, звонки и «Не беспокоить» телефона (Media, Call, Dnd).
pub const PHONE: &[u8] = b"mostik/13";
/// Устройство показывает свой экран (Desk* в обратную сторону: телефон → компьютер).
pub const SCREEN: &[u8] = b"mostik/14";
pub const PRESENCE: &[u8] = b"mostik/12";
pub const SCAN: &[u8] = b"mostik/11";
pub const AUDIO: &[u8] = b"mostik/10";
pub const CONTINUE: &[u8] = b"mostik/9";
pub const FILES: &[u8] = b"mostik/8";
pub const EDGE: &[u8] = b"mostik/7";
pub const SHELF: &[u8] = b"mostik/4";
pub const ALPN: &[u8] = b"mostik/3";

#[allow(deprecated)]
fn provider() -> Arc<CryptoProvider> {
    Arc::new(rustls::crypto::ring::default_provider())
}

fn cert_key(id: &Identity) -> (Vec<CertificateDer<'static>>, PrivateKeyDer<'static>) {
    (
        vec![CertificateDer::from(id.cert.clone())],
        PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(id.key.clone())),
    )
}

/// Транспорт под домашнюю сеть: большие окна для файлов, BBR, редкий keepalive (батарея).
pub fn transport(client: bool) -> Arc<TransportConfig> {
    let mut t = TransportConfig::default();
    t.max_concurrent_uni_streams(VarInt::from_u32(8));
    // Управляющий канал и параллельные запросы к файлам (Nautilus читает папку с картинками разом).
    t.max_concurrent_bidi_streams(VarInt::from_u32(32));
    t.stream_receive_window(VarInt::from_u32(8 << 20));
    t.receive_window(VarInt::from_u32(32 << 20));
    t.send_window(32 << 20);
    t.max_idle_timeout(Some(
        IdleTimeout::try_from(Duration::from_secs(120)).unwrap(),
    ));
    if client {
        t.keep_alive_interval(Some(Duration::from_secs(40)));
    }
    t.congestion_controller_factory(Arc::new(quinn::congestion::BbrConfig::default()));
    Arc::new(t)
}

// ───── сервер (ПК) ─────

#[derive(Debug)]
struct AnyClient(WebPkiSupportedAlgorithms);

impl ClientCertVerifier for AnyClient {
    fn root_hint_subjects(&self) -> &[DistinguishedName] {
        &[]
    }
    fn verify_client_cert(
        &self,
        _: &CertificateDer<'_>,
        _: &[CertificateDer<'_>],
        _: UnixTime,
    ) -> Result<ClientCertVerified, rustls::Error> {
        Ok(ClientCertVerified::assertion())
    }
    fn verify_tls12_signature(
        &self,
        m: &[u8],
        c: &CertificateDer<'_>,
        d: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(m, c, d, &self.0)
    }
    fn verify_tls13_signature(
        &self,
        m: &[u8],
        c: &CertificateDer<'_>,
        d: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(m, c, d, &self.0)
    }
    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.0.supported_schemes()
    }
}

pub fn server_config(id: &Identity) -> Result<quinn::ServerConfig> {
    let prov = provider();
    let verifier = Arc::new(AnyClient(prov.signature_verification_algorithms));
    let (certs, key) = cert_key(id);
    let mut tls = rustls::ServerConfig::builder_with_provider(prov)
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .with_client_cert_verifier(verifier)
        .with_single_cert(certs, key)?;
    tls.alpn_protocols = vec![SCREEN.to_vec(), PHONE.to_vec(), PRESENCE.to_vec(), SCAN.to_vec(), AUDIO.to_vec(), CONTINUE.to_vec(), FILES.to_vec(), EDGE.to_vec(), SHELF.to_vec(), ALPN.to_vec()];
    let mut cfg = quinn::ServerConfig::with_crypto(Arc::new(QuicServerConfig::try_from(tls)?));
    cfg.transport_config(transport(false));
    Ok(cfg)
}

// ───── клиент (телефон) ─────

#[derive(Debug)]
struct Pinned {
    pin: String,
    algs: WebPkiSupportedAlgorithms,
}

impl ServerCertVerifier for Pinned {
    fn verify_server_cert(
        &self,
        end: &CertificateDer<'_>,
        _: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        _: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        let f = fp(end.as_ref());
        match &self.pin {
            p if *p != f => Err(rustls::Error::General("чужой компьютер".into())),
            _ => Ok(ServerCertVerified::assertion()),
        }
    }
    fn verify_tls12_signature(
        &self,
        m: &[u8],
        c: &CertificateDer<'_>,
        d: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(m, c, d, &self.algs)
    }
    fn verify_tls13_signature(
        &self,
        m: &[u8],
        c: &CertificateDer<'_>,
        d: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(m, c, d, &self.algs)
    }
    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.algs.supported_schemes()
    }
}

/// При первом сопряжении дополнительно сверяем код сессии на обоих экранах.
pub fn client_config(id: &Identity, pin: String) -> Result<quinn::ClientConfig> {
    let prov = provider();
    let verifier = Arc::new(Pinned {
        pin,
        algs: prov.signature_verification_algorithms,
    });
    let (certs, key) = cert_key(id);
    let mut tls = rustls::ClientConfig::builder_with_provider(prov)
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_client_auth_cert(certs, key)?;
    tls.alpn_protocols = vec![SCREEN.to_vec(), PHONE.to_vec(), PRESENCE.to_vec(), SCAN.to_vec(), AUDIO.to_vec(), CONTINUE.to_vec(), FILES.to_vec(), EDGE.to_vec(), SHELF.to_vec(), ALPN.to_vec()];
    tls.resumption = rustls::client::Resumption::disabled();
    let mut cfg = quinn::ClientConfig::new(Arc::new(QuicClientConfig::try_from(tls)?));
    cfg.transport_config(transport(true));
    Ok(cfg)
}
