//! Audio sources: local files, direct HTTP streams, and resolved online
//! sources.
//!
//! The source layer turns a normalized [`raptor_core::models::PlaybackSource`]
//! into audio bytes the playback engine can decode. It never touches the
//! output device, the queue, or the UI. Resolution is blocking and runs on the
//! decoder worker thread; the cancellation token lets the engine abandon it
//! as soon as the listener moves on.

pub mod http_stream;
pub mod prefetch;

mod resolver;

pub(crate) use resolver::download_to_temp;
pub use resolver::{
    fallback_download, open_decoder, resolve_source, OpenError, ResolvedAudio,
};
