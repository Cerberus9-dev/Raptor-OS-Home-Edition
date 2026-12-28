use uuid::Uuid;
use std::path::PathBuf;

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum PlaybackSource {
    LocalFile { path: PathBuf },
    RemoteStream { provider_id: String, provider_track_id: String },
    Unknown { raw_type: String },
}

#[derive(Debug, Clone, PartialEq)]
pub struct Track {
    pub id: Uuid,
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub duration_secs: Option<u64>,
    pub source: PlaybackSource,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PlayerState {
    Idle,
    Loading,
    Playing,
    Paused,
    Buffering,
    Error,
}

#[derive(Debug, Clone, PartialEq)]
pub enum PlayerEvent {
    SessionStarted { session_token: Uuid, track_id: Uuid, queue_entry_id: Uuid },
    Paused { session_token: Uuid },
    Resumed { session_token: Uuid },
    Stopped { session_token: Uuid },
    PlaybackFailed { session_token: Uuid, error_message: String },
    NaturalEof { session_token: Uuid, queue_entry_id: Uuid },
    SessionTerminated { session_token: Uuid },
}


/// Playback permission is explicit metadata, not inferred from a provider's
/// ability to return a search result or preview URL.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CataloguePlayback {
    FullLength,
    PreviewOnly,
    ExternalHandoff,
    Unavailable,
}

/// Provider-neutral recording identity and availability information.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CatalogueCandidate {
    pub provider_id: String,
    pub provider_track_id: String,
    pub title: String,
    pub artist: String,
    pub isrc: Option<String>,
    pub duration_secs: Option<u64>,
    pub playback: CataloguePlayback,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum MatchConfidence {
    NeedsReview,
    ExactMetadata,
    ExactIsrc,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CatalogueMatch {
    pub candidate: CatalogueCandidate,
    pub confidence: MatchConfidence,
}

/// Canonical identity for a playlist occurrence. The occurrence itself is
/// deliberately not deduplicated: two positions may refer to the same track.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrackIdentity {
    pub title: String,
    pub artist: String,
    pub isrc: Option<String>,
    pub duration_secs: Option<u64>,
}

fn normalized_recording_text(value: &str) -> String {
    value.chars()
        .flat_map(char::to_lowercase)
        .filter(|ch| ch.is_alphanumeric())
        .collect()
}

fn normalized_isrc(value: &str) -> String {
    value.chars()
        .filter(|ch| ch.is_ascii_alphanumeric())
        .flat_map(char::to_uppercase)
        .collect()
}

/// Match only recordings with a strong identity signal. A title-only or
/// artist-only hit is never enough to claim a successful playlist match.
pub fn rank_catalogue_candidates(
    target: &TrackIdentity,
    candidates: &[CatalogueCandidate],
) -> Vec<CatalogueMatch> {
    let target_isrc = target.isrc.as_deref()
        .map(normalized_isrc)
        .filter(|value| !value.is_empty());
    let target_title = normalized_recording_text(&target.title);
    let target_artist = normalized_recording_text(&target.artist);

    let mut matches = candidates.iter().filter_map(|candidate| {
        let candidate_isrc = candidate.isrc.as_deref()
            .map(normalized_isrc)
            .filter(|value| !value.is_empty());
        let confidence = if target_isrc.is_some() && candidate_isrc.is_some() && target_isrc != candidate_isrc {
            // Conflicting recording identifiers are stronger evidence than
            // similar titles and must never be overridden by fuzzy metadata.
            return None;
        } else if target_isrc.is_some() && target_isrc == candidate_isrc {
            MatchConfidence::ExactIsrc
        } else if !target_title.is_empty()
            && target_title == normalized_recording_text(&candidate.title)
            && !target_artist.is_empty()
            && target_artist == normalized_recording_text(&candidate.artist)
        {
            match (target.duration_secs, candidate.duration_secs) {
                (Some(left), Some(right)) if left.abs_diff(right) <= 3 => MatchConfidence::ExactMetadata,
                (None, _) | (_, None) => MatchConfidence::NeedsReview,
                _ => return None,
            }
        } else {
            return None;
        };
        Some(CatalogueMatch { candidate: candidate.clone(), confidence })
    }).collect::<Vec<_>>();

    matches.sort_by(|left, right| {
        right.confidence.cmp(&left.confidence)
            .then_with(|| {
                let access_rank = |access: CataloguePlayback| match access {
                    CataloguePlayback::FullLength => 3,
                    CataloguePlayback::PreviewOnly => 2,
                    CataloguePlayback::ExternalHandoff => 1,
                    CataloguePlayback::Unavailable => 0,
                };
                access_rank(right.candidate.playback).cmp(&access_rank(left.candidate.playback))
            })
            .then_with(|| left.candidate.provider_id.cmp(&right.candidate.provider_id))
    });
    matches
}

/// Select a full-length source only when the recording match is strong and
/// unambiguous. Preview and external-handoff results remain visible but can
/// never be promoted to full playback.
pub fn select_unambiguous_full_playback(matches: &[CatalogueMatch]) -> Option<&CatalogueCandidate> {
    let eligible = matches.iter().filter(|item| {
        item.candidate.playback == CataloguePlayback::FullLength
            && item.confidence >= MatchConfidence::ExactMetadata
    }).collect::<Vec<_>>();
    match eligible.as_slice() {
        [only] => Some(&only.candidate),
        [first, rest @ ..] => {
            let first_isrc = first.candidate.isrc.as_deref()
                .map(normalized_isrc)
                .filter(|value| !value.is_empty())?;
            if rest.iter().all(|item| {
                item.candidate.isrc.as_deref()
                    .map(normalized_isrc)
                    .as_deref() == Some(first_isrc.as_str())
            }) {
                Some(&first.candidate)
            } else {
                None
            }
        }
        [] => None,
    }
}

/// Result for one playlist position. Rows are intentionally represented by
/// occurrence index rather than recording ID so repeated songs remain intact.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PlaylistResolutionStatus {
    FullPlaybackAvailable { provider_id: String, provider_track_id: String },
    PreviewOnly,
    ExternalHandoff,
    Unavailable,
    NeedsReview,
    Unmatched,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlaylistOccurrenceResolution {
    pub occurrence_index: usize,
    pub identity: TrackIdentity,
    pub status: PlaylistResolutionStatus,
    pub candidates: Vec<CatalogueMatch>,
}

/// Resolve a catalogue result set against every playlist occurrence. The
/// caller supplies the candidates gathered from provider adapters for each
/// occurrence. This function never removes duplicates and never upgrades a
/// preview or handoff into full playback.
pub fn resolve_playlist_occurrences(
    occurrences: &[TrackIdentity],
    candidates_by_occurrence: &[Vec<CatalogueCandidate>],
) -> Vec<PlaylistOccurrenceResolution> {
    occurrences.iter().enumerate().map(|(index, identity)| {
        let candidates = candidates_by_occurrence.get(index).map(Vec::as_slice).unwrap_or(&[]);
        let ranked = rank_catalogue_candidates(identity, candidates);
        let status = if let Some(candidate) = select_unambiguous_full_playback(&ranked) {
            PlaylistResolutionStatus::FullPlaybackAvailable {
                provider_id: candidate.provider_id.clone(),
                provider_track_id: candidate.provider_track_id.clone(),
            }
        } else if ranked.iter().any(|item| {
            item.confidence == MatchConfidence::NeedsReview
                || (item.confidence >= MatchConfidence::ExactMetadata
                    && item.candidate.playback == CataloguePlayback::FullLength)
        }) {
            // Strong metadata with multiple conflicting full-length recordings
            // is ambiguous, not unmatched. Keep it visible for manual review.
            PlaylistResolutionStatus::NeedsReview
        } else if ranked.iter().any(|item| item.candidate.playback == CataloguePlayback::PreviewOnly) {
            PlaylistResolutionStatus::PreviewOnly
        } else if ranked.iter().any(|item| item.candidate.playback == CataloguePlayback::ExternalHandoff) {
            PlaylistResolutionStatus::ExternalHandoff
        } else if ranked.iter().any(|item| item.candidate.playback == CataloguePlayback::Unavailable) {
            PlaylistResolutionStatus::Unavailable
        } else {
            PlaylistResolutionStatus::Unmatched
        };
        PlaylistOccurrenceResolution {
            occurrence_index: index,
            identity: identity.clone(),
            status,
            candidates: ranked,
        }
    }).collect()
}

/// Provider-neutral source identity used at the Raptor UI and playback boundary.
/// Provider wrapper response types must be converted into this model in adapters.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AudioSourceKind {
    Spotify,
    YouTube,
    Bandcamp,
    AppleMusic,
    Audius,
    Jamendo,
    SoundCloud,
    Tidal,
    MusicBrainz,
    Local,
    Other,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PlaybackAccess {
    DirectStream,
    EmbeddedPlayer,
    ExternalHandoff,
    PreviewOnly,
    Unavailable,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PlaybackTarget {
    Native(PlaybackSource),
    EmbeddedPlayer { provider_id: String, content_id: String },
    ExternalHandoff { url: String },
    Unavailable,
}

/// The normalized track model exposed to the desktop UI and playback queue.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct UnifiedTrack {
    pub id: Uuid,
    pub source: AudioSourceKind,
    pub source_track_id: String,
    pub title: String,
    pub artists: Vec<String>,
    pub album: Option<String>,
    pub artwork_url: Option<String>,
    pub duration_secs: Option<u64>,
    pub isrc: Option<String>,
    pub access: PlaybackAccess,
    pub target: PlaybackTarget,
}

/// Small provider-neutral DTO. Each Spotify/YouTube/Bandcamp adapter maps its
/// own wrapper response into this type; wrapper-specific structs never reach UI.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProviderTrackRecord {
    pub source: AudioSourceKind,
    pub source_track_id: String,
    pub title: String,
    pub artists: Vec<String>,
    pub album: Option<String>,
    pub artwork_url: Option<String>,
    pub duration_secs: Option<u64>,
    pub isrc: Option<String>,
}

impl UnifiedTrack {
    pub fn from_provider(
        record: ProviderTrackRecord,
        access: PlaybackAccess,
        target: PlaybackTarget,
    ) -> Self {
        let id = Uuid::new_v5(
            &Uuid::NAMESPACE_URL,
            format!("{:?}:{}", record.source, record.source_track_id).as_bytes(),
        );
        Self {
            id,
            source: record.source,
            source_track_id: record.source_track_id,
            title: record.title,
            artists: record.artists,
            album: record.album,
            artwork_url: record.artwork_url,
            duration_secs: record.duration_secs,
            isrc: record.isrc,
            access,
            target,
        }
    }
}
