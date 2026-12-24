//! Errors raised by the provider adapters while searching or resolving audio.

/// An error raised while a provider is searching or resolving a source.
/// The user-facing text is kept short and specific so the status line can
/// explain what failed without exposing internals.
#[derive(Debug, Clone, thiserror::Error, PartialEq, Eq)]
pub enum PlaybackError {
    #[error("The provider could not resolve playback: {0}")]
    SourceResolution(String),
}
