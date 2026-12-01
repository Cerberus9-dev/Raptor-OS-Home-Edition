//! Concrete provider adapters. Provider response JSON is normalized here;
//! the UI and queue only receive raptor_core::models::UnifiedTrack.

pub mod ytdlp;

mod bandcamp;
mod soundcloud;
mod spotify;
mod youtube;

pub use bandcamp::BandcampAdapter;
pub use soundcloud::SoundCloudAdapter;
pub use spotify::SpotifyAdapter;
pub use youtube::YouTubeAdapter;
