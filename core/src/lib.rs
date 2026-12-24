//! Общее ядро «Мостика»: один протокол для ПК (Linux/macOS) и телефона (Android через UniFFI).
#[cfg(feature = "ffi")]
uniffi::setup_scaffolding!();

pub mod api;
mod audio;
mod desk;
mod files;
pub mod fs;
#[cfg(feature = "dav")]
pub mod dav;
mod outbox;
mod ident;
mod msg;
/// Коды управления плеером и звонками (mostik/13).
pub use msg::{call, media, turn};
pub mod node;
mod shelf;
mod tls;

pub use api::*;
pub use audio::AudioSink;
pub use desk::VideoSink;
pub use files::{sanitize, unique_path};
pub use node::{Node, Role};
