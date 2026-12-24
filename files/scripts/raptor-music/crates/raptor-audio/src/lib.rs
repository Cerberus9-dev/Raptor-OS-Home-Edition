//! Raptor Music audio backend.
//!
//! Layers, from top to bottom:
//! - [`providers`]: search, metadata, and source resolution (never playback).
//! - [`source`]: local files, direct HTTP streams, and resolved online audio.
//! - [`engine`]: decoding, processing, bounded buffering, output, and state.
//! - [`player`]: the facade the desktop integration calls.

pub mod cancel;
pub mod engine;
pub mod error;
pub mod http;
pub mod player;
pub mod providers;
pub mod source;

pub use http::public_http_client_builder;
