//! Provider adapters: search, catalog metadata, and collection loading.
//!
//! A provider turns a user query into normalized [`UnifiedTrack`] rows plus
//! provider-neutral artist, album, and playlist rows. Search never resolves
//! audio; playback resolution lives in the `source` module and runs only when
//! a track is actually played. Provider response JSON never leaves the
//! adapter. Playback access is explicit: metadata-only providers return
//! [`PlaybackAccess::ExternalHandoff`] rows and never claim native playback.

pub mod cache;
pub mod ytdlp;

mod audius;
mod bandcamp;
mod soundcloud;
mod spotify;
mod youtube;

pub use audius::AudiusAdapter;
pub use bandcamp::BandcampAdapter;
pub use cache::PageCache;
pub use soundcloud::SoundCloudAdapter;
pub use spotify::SpotifyAdapter;
pub use youtube::YouTubeAdapter;

use crate::cancel::CancelToken;
use crate::error::PlaybackError;
use raptor_core::models::{AudioSourceKind, PlaybackSource, UnifiedTrack};

/// Sort preference selected by the user. Providers that do not rank by a
/// sort method ignore it; Audius maps it to its public API sort names.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum SearchSort {
    #[default]
    Relevant,
    Popular,
    Recent,
    Independent,
}

impl SearchSort {
    pub fn from_label(value: &str) -> Self {
        match value.trim().to_ascii_lowercase().as_str() {
            "popular" => Self::Popular,
            "recent" => Self::Recent,
            "independent" => Self::Independent,
            _ => Self::Relevant,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Relevant => "relevant",
            Self::Popular => "popular",
            Self::Recent => "recent",
            Self::Independent => "independent",
        }
    }
}

/// What one provider can really do. Metadata availability is kept separate
/// from native audio so a searchable row is never presented as playable.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ProviderCapabilities {
    pub tracks: bool,
    pub artists: bool,
    pub albums: bool,
    pub playlists: bool,
    pub metadata: bool,
    pub artwork: bool,
    pub native_playback: bool,
    pub collection_playback: bool,
    pub recommendations: bool,
}

impl ProviderCapabilities {
    pub const fn tracks_only() -> Self {
        Self {
            tracks: true,
            metadata: true,
            artwork: true,
            artists: false,
            albums: false,
            playlists: false,
            native_playback: false,
            collection_playback: false,
            recommendations: false,
        }
    }
}

/// Provider-neutral artist row used by search and artist profiles.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CatalogArtist {
    pub provider: String,
    pub id: String,
    pub name: String,
    pub handle: String,
    pub artwork_url: Option<String>,
    pub external_url: Option<String>,
    pub followers: Option<u64>,
    pub track_count: Option<u64>,
}

/// Provider-neutral album or playlist row. `kind` is `"Album"` or
/// `"Playlist"` so existing list views need no new model type.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CatalogCollection {
    pub provider: String,
    pub id: String,
    pub title: String,
    pub creator: String,
    pub kind: String,
    pub artwork_url: Option<String>,
    pub external_url: Option<String>,
    pub track_count: Option<u64>,
}

/// One page of provider search results. `next_offset` is `None` when the
/// provider has no further pages for this query.
#[derive(Clone, Debug, Default)]
pub struct ProviderSearchPage {
    pub tracks: Vec<UnifiedTrack>,
    pub artists: Vec<CatalogArtist>,
    pub albums: Vec<CatalogCollection>,
    pub playlists: Vec<CatalogCollection>,
    pub next_offset: Option<u32>,
}

impl ProviderSearchPage {
    pub fn is_empty(&self) -> bool {
        self.tracks.is_empty()
            && self.artists.is_empty()
            && self.albums.is_empty()
            && self.playlists.is_empty()
    }
}

/// Artist profile data loaded inside the app for providers that expose a
/// public catalog endpoint. Providers without one report metadata-only.
#[derive(Clone, Debug, Default)]
pub struct ProviderArtistProfile {
    pub name: String,
    pub handle: String,
    pub bio: String,
    pub follower_count: u64,
    pub track_count: u64,
    pub albums: Vec<CatalogCollection>,
    pub tracks: Vec<UnifiedTrack>,
}

/// Request for one page of provider catalog search.
pub struct SearchRequest<'a> {
    pub query: &'a str,
    pub offset: u32,
    pub limit: u32,
    pub sort: SearchSort,
    pub cancel: Option<&'a CancelToken>,
}

impl<'a> SearchRequest<'a> {
    pub fn new(query: &'a str, offset: u32, limit: u32) -> Self {
        Self {
            query,
            offset,
            limit,
            sort: SearchSort::Relevant,
            cancel: None,
        }
    }

    pub fn with_sort(mut self, sort: SearchSort) -> Self {
        self.sort = sort;
        self
    }

    pub fn with_cancel(mut self, cancel: Option<&'a CancelToken>) -> Self {
        self.cancel = cancel;
        self
    }

    /// Returns a standard cancellation error when the search is obsolete.
    pub fn check_cancelled(&self) -> Result<(), PlaybackError> {
        if self.cancel.is_some_and(CancelToken::is_cancelled) {
            Err(PlaybackError::SourceResolution(cancelled_message()))
        } else {
            Ok(())
        }
    }
}

pub const CANCELLED_SEARCH_MESSAGE: &str = "Search was cancelled";

fn cancelled_message() -> String {
    CANCELLED_SEARCH_MESSAGE.to_string()
}

pub(crate) fn check_cancel(cancel: Option<&CancelToken>) -> Result<(), PlaybackError> {
    if cancel.is_some_and(CancelToken::is_cancelled) {
        Err(PlaybackError::SourceResolution(cancelled_message()))
    } else {
        Ok(())
    }
}

fn provider_display_name(kind: AudioSourceKind) -> String {
    format!("{kind:?}")
}

/// A music catalogue that can search tracks and, where the provider supports
/// it, artists, albums, playlists, collection tracks, profiles, and related
/// music. Search never resolves or downloads audio.
pub trait SearchProvider: Send + Sync {
    fn source_kind(&self) -> AudioSourceKind;

    /// Reports the provider's real capabilities so the desktop layer can
    /// describe metadata-only rows separately from native playback.
    fn capabilities(&self) -> ProviderCapabilities;

    /// Search one page. An empty query returns an empty page; a network or
    /// format failure returns a user-readable error instead of silently
    /// looking like "no results".
    fn search_page(&self, request: &SearchRequest<'_>) -> Result<ProviderSearchPage, PlaybackError>;

    /// Compatibility helper for callers that only need the first track page.
    fn search(&self, query: &str) -> Result<Vec<UnifiedTrack>, PlaybackError> {
        Ok(self.search_page(&SearchRequest::new(query, 0, 20))?.tracks)
    }

    /// Loads the playable tracks of an album or playlist inside the app.
    fn collection_tracks(&self, collection: &CatalogCollection) -> Result<Vec<UnifiedTrack>, PlaybackError> {
        let _ = collection;
        Err(PlaybackError::SourceResolution(format!(
            "{} albums and playlists are not playable inside Raptor Music",
            provider_display_name(self.source_kind())
        )))
    }

    /// Loads a public artist profile and catalog inside the app.
    fn artist_profile(&self, artist: &CatalogArtist) -> Result<ProviderArtistProfile, PlaybackError> {
        let _ = artist;
        Err(PlaybackError::SourceResolution(format!(
            "{} artist profiles are not available inside Raptor Music",
            provider_display_name(self.source_kind())
        )))
    }

    /// Loads related or recommended tracks for a seed from this provider.
    fn related_tracks(&self, seed: &UnifiedTrack, limit: usize) -> Result<Vec<UnifiedTrack>, PlaybackError> {
        let _ = (seed, limit);
        Err(PlaybackError::SourceResolution(format!(
            "{} does not provide related tracks",
            provider_display_name(self.source_kind())
        )))
    }
}

/// Resolves Spotify metadata to playable audio through YouTube, the way
/// Spotube does. This is a search for the track's own title and artist; no
/// listening history leaves the app. It runs on a background worker in the
/// desktop integration, never on the UI thread and never before the user
/// asks to play the track. Spotify rows themselves stay metadata-only
/// (`PlaybackAccess::ExternalHandoff`).
pub fn match_spotify_to_youtube(
    title: &str,
    artist: &str,
) -> Result<Option<PlaybackSource>, PlaybackError> {
    if title.trim().is_empty() && artist.trim().is_empty() {
        return Ok(None);
    }
    let artists: Vec<String> = artist
        .split(',')
        .map(|item| item.trim().to_string())
        .filter(|item| !item.is_empty())
        .collect();
    let title = if title.trim().is_empty() { artist.trim() } else { title.trim() };
    Ok(crate::providers::youtube::search_best_matching_video(title, &artists)?
        .map(|id| PlaybackSource::RemoteStream {
            provider_id: "youtube".into(),
            provider_track_id: id,
        }))
}
